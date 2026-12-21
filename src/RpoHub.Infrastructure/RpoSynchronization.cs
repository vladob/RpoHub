using System.Data;
using System.Globalization;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging;
using RpoHub.Application;

namespace RpoHub.Infrastructure;

public sealed class RpoSynchronization(
    string connectionString,
    IRpoExportCatalog catalog,
    StartRpoInitialization start,
    IInitializationFileImporter initialization,
    IRpoCoreNormalizer core,
    IRpoLegalLifecycleNormalizer lifecycle,
    IHttpClientFactory clients,
    ILogger<RpoSynchronization> logger,
    int batchSize)
{
    public async Task RunAsync(DateOnly snapshot, DateOnly? through, CancellationToken ct)
    {
        if (through < snapshot) throw new ArgumentException("Target precedes the snapshot.");
        // Session ownership covers the gap between commits. Never reconnect and
        // continue a run after losing this lock or its private staging table.
        await using var db = new SqlConnection(new SqlConnectionStringBuilder(connectionString)
            { Pooling = false, ConnectRetryCount = 0 }.ConnectionString);
        await db.OpenAsync(ct);
        await using var claim = new SqlCommand("""
            DECLARE @rc int;
            EXEC @rc = sys.sp_getapplock @Resource = 'RpoHub:RPO:Sync',
                @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0;
            IF @rc < 0 THROW 51014, 'Another synchronization is active.', 1;
            IF OBJECT_ID('raw.UQ_RawSourceRecord_Observation','UQ') IS NULL
                THROW 51015, 'Apply incremental schema script 008 first.', 1;
            IF OBJECT_ID('etl.ProjectRpoChunk','P') IS NULL
                THROW 51219, 'Apply RPO projection migration 010 first.', 1;
            """, db);
        await claim.ExecuteNonQueryAsync(ct);

        var history = await ReadHistoryAsync(db, snapshot, through, ct);
        if (through is null && (history.Count == 0 || !history[0].Applied))
            throw new InvalidOperationException("latest requires an already applied initialization.");
        if (history.Count == 0)
        {
            await start.ExecuteAsync(snapshot, ct);
            history = await ReadHistoryAsync(db, snapshot, through, ct);
        }

        var last = history[^1];
        // Never start a daily (or report a no-op) on a stale/partial backfill.
        // On restart the target may already have committed projection chunks.
        if (last.Applied || history.Count > 1)
        {
            await using var check = new SqlCommand("""
                IF NOT EXISTS (SELECT 1 FROM etl.RpoProjectionState
                    WHERE SourceCode='RPO' AND SchemaVersion=1 AND CoveredBatchId=@covered
                    AND (Status='Ready' OR (Status='Building' AND TargetBatchId=@resume)))
                    THROW 51220, 'Projection not current. Resume the RPO projection backfill first.', 1;
                """, db);
            check.Parameters.AddWithValue("@covered", last.Applied ? last.Id : history[^2].Id);
            check.Parameters.Add("@resume", SqlDbType.UniqueIdentifier).Value = last.Applied ? DBNull.Value : last.Id;
            await check.ExecuteNonQueryAsync(ct);
        }
        if (last.Date == snapshot && last.Status == "Started")
        {
            while (true)
            {
                var result = await initialization.ImportNextAsync(last.Id, ct);
                if (result.BatchCompleted) break;
                if (result.FileId is null)
                    throw new InvalidOperationException($"Initialization {last.Id} stopped with {result.Status}.");
            }
        }

        // A staged daily survives process death, even if the source expires.
        if (!last.Applied) await FinishAsync(db, last.Id, last.Date, ct);
        if (through == snapshot) return;

        var files = (await catalog.ListDailyFilesAsync(ct)).ToDictionary(f => f.Key, StringComparer.Ordinal);
        if (through is null)
        {
            foreach (var key in files.Keys)
            {
                if (!DateOnly.TryParseExact(key, "'batch-daily/actual_'yyyy-MM-dd'.json.gz'",
                        CultureInfo.InvariantCulture, DateTimeStyles.None, out var published))
                    throw new InvalidDataException($"Unexpected daily package name {key}.");
                if (through is null || published > through) through = published;
            }
            if (through is null) throw new InvalidDataException("Empty daily catalog.");
            if (through < last.Date)
                throw new InvalidDataException($"Catalog ends {through:yyyy-MM-dd} before checkpoint {last.Date:yyyy-MM-dd}.");
            logger.LogInformation("Applied through {Applied:yyyy-MM-dd}, latest published export {Target:yyyy-MM-dd}.",
                last.Date, through);
            if (through < DateOnly.FromDateTime(DateTime.UtcNow))
                logger.LogWarning("No export dated today (UTC) in the catalog. Check later for delayed publication.");
        }
        foreach (var registered in history.Skip(1))
        {
            if (files.TryGetValue(Key(registered.Date), out var known) &&
                (known.Size != registered.Size || known.ETag != registered.ETag))
                throw new InvalidDataException($"Catalog changed for applied file {known.Key}.");
        }

        if (last.Date == through)
        {
            logger.LogInformation("No new daily exports.");
            return;
        }

        using var client = clients.CreateClient("RpoPayload");
        for (var date = last.Date.AddDays(1); date <= through; date = date.AddDays(1))
        {
            if (!files.TryGetValue(Key(date), out var file))
                throw new InvalidDataException($"Missing consecutive daily export {Key(date)}.");
            var (rows, _) = await RpoPayload.StageAsync(client, file, date, db, null, logger, ct);
            var batchId = await PublishDailyAsync(db, file, date, rows, ct);
            logger.LogInformation("Published {Rows} raw observations for {Date}.", rows, date);
            await FinishAsync(db, batchId, date, ct);
        }
    }

    private static string Key(DateOnly date) =>
        "batch-daily/actual_" + date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + ".json.gz";

    private sealed record Batch(Guid Id, DateOnly Date, string Status, bool Applied, long? Size, string? ETag);

    private static async Task<List<Batch>> ReadHistoryAsync(SqlConnection db, DateOnly snapshot, DateOnly? through, CancellationToken ct)
    {
        const string sql = """
            SELECT b.Id, b.SnapshotDate, b.BatchKind, b.Status, b.AppliedAtUtc,
                   f.RemoteKey, f.SizeBytes, f.ETag, f.Status
            FROM etl.ImportBatch b
            LEFT JOIN etl.ImportFile f ON b.BatchKind = 'Daily' AND f.ImportBatchId = b.Id
            WHERE b.SourceCode = 'RPO' AND b.BatchKind IN ('Initialization','Daily')
            ORDER BY b.SnapshotDate;
            """;
        await using var command = new SqlCommand(sql, db);
        await using var reader = await command.ExecuteReaderAsync(ct);
        var batches = new List<Batch>();
        while (await reader.ReadAsync(ct))
        {
            var date = DateOnly.FromDateTime(reader.GetDateTime(1));
            var status = reader.GetString(3);
            var applied = !reader.IsDBNull(4);
            var first = batches.Count == 0;
            if (date != snapshot.AddDays(batches.Count) || date > through ||
                reader.GetString(2) != (first ? "Initialization" : "Daily") ||
                status is not ("Started" or "Completed") || (applied && status != "Completed") ||
                (!first && (!batches[^1].Applied || reader.IsDBNull(5) ||
                            reader.GetString(5) != Key(date) || reader.GetString(8) != "Imported")))
                throw new InvalidOperationException($"Unexpected RPO history at {date:yyyy-MM-dd}. Check snapshot, target and batch sequence.");

            batches.Add(new Batch(reader.GetGuid(0), date, status, applied,
                reader.IsDBNull(6) ? null : reader.GetInt64(6), reader.IsDBNull(7) ? null : reader.GetString(7)));
        }
        return batches;
    }

    private static async Task<Guid> PublishDailyAsync(SqlConnection db, RemoteFile file, DateOnly date, long rows, CancellationToken ct)
    {
        const string sql = """
            SET XACT_ABORT ON;
            BEGIN TRANSACTION;
            IF NOT EXISTS (SELECT 1 FROM etl.ImportBatch
                WHERE SourceCode = 'RPO' AND BatchKind IN ('Initialization','Daily')
                  AND SnapshotDate = DATEADD(day,-1,@date) AND Status = 'Completed' AND AppliedAtUtc IS NOT NULL)
                THROW 51016, 'Previous export is not applied.', 1;

            DECLARE @batch uniqueidentifier = NEWID(), @file uniqueidentifier;
            INSERT etl.ImportBatch (Id,SourceCode,BatchKind,SnapshotDate,Status)
            VALUES (@batch,'RPO','Daily',@date,'Started');

            SELECT @file = Id FROM etl.ImportFile WITH (UPDLOCK,HOLDLOCK)
            WHERE SourceCode = 'RPO' AND RemoteKey = @key;
            IF @file IS NULL
            BEGIN
                SET @file = NEWID();
                INSERT etl.ImportFile (Id,SourceCode,BatchKind,RemoteKey,RemoteUri,Status)
                VALUES (@file,'RPO','Daily',@key,@uri,'Discovered');
            END;
            UPDATE etl.ImportFile SET ImportBatchId = @batch, RemoteUri = @uri, SizeBytes = @size,
                ETag = @etag, SourceModifiedAtUtc = @modified, AttemptCount = AttemptCount + 1,
                LastAttemptAtUtc = SYSUTCDATETIME(), Status = 'Imported', ImportedAtUtc = SYSUTCDATETIME(),
                [RowCount] = @rows, ErrorMessage = NULL
            WHERE Id = @file AND ImportBatchId IS NULL AND Status = 'Discovered' AND BatchKind = 'Daily';
            IF @@ROWCOUNT <> 1 THROW 51017, 'Daily file already claimed.', 1;

            INSERT raw.SourceRecord (SourceCode,SourceEntityId,JsonData,ContentHash,ImportFileId)
            SELECT 'RPO',SourceEntityId,JsonData,ContentHash,@file FROM #RawSourceRecordBatch;
            IF @@ROWCOUNT <> @rows THROW 51018, 'Incomplete daily staging.', 1;
            DROP TABLE #RawSourceRecordBatch;
            COMMIT TRANSACTION;
            SELECT @batch;
            """;
        await using var command = new SqlCommand(sql, db) { CommandTimeout = 300 };
        command.Parameters.Add("@date", SqlDbType.Date).Value = date.ToDateTime(TimeOnly.MinValue);
        command.Parameters.AddWithValue("@key", file.Key);
        command.Parameters.AddWithValue("@uri", file.DownloadUri.ToString());
        command.Parameters.AddWithValue("@size", (object?)file.Size ?? DBNull.Value);
        command.Parameters.AddWithValue("@etag", (object?)file.ETag ?? DBNull.Value);
        command.Parameters.AddWithValue("@modified", (object?)file.ModifiedAtUtc ?? DBNull.Value);
        command.Parameters.AddWithValue("@rows", rows);
        return (Guid)(await command.ExecuteScalarAsync(ct))!;
    }

    private async Task FinishAsync(SqlConnection db, Guid id, DateOnly date, CancellationToken ct)
    {
        while (true)
        {
            var result = await core.NormalizeNextBatchAsync(batchSize, ct);
            if (result.LockUnavailable) await Task.Delay(500, ct);
            else if (result.NormalizedRecords == 0) break;
        }
        while (true)
        {
            var result = await lifecycle.NormalizeNextBatchAsync(batchSize, ct);
            if (result.LockUnavailable) await Task.Delay(500, ct);
            else if (result.NormalizedRecords == 0) break;
        }
        // Use the lock-owning session. SQL publishes both checkpoints in the
        // final transaction, even if the core repeat shortcut did all prior work.
        await using var project = new SqlCommand("etl.ProjectRpoChunk", db)
            { CommandType = CommandType.StoredProcedure, CommandTimeout = 300 };
        project.Parameters.AddWithValue("@BatchId", id);
        project.Parameters.AddWithValue("@ChunkSize", Math.Min(batchSize, 250));
        var projected = project.Parameters.Add("@Projected", SqlDbType.Int);
        var complete = project.Parameters.Add("@Complete", SqlDbType.Bit);
        projected.Direction = complete.Direction = ParameterDirection.Output;
        long total = 0;
        do
        {
            await project.ExecuteNonQueryAsync(ct);
            total += (int)projected.Value;
        } while (!(bool)complete.Value);
        logger.LogInformation("Applied RPO export {Date}. Projected {Count} records in this run.", date, total);
    }
}
