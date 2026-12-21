using System.Data;
using System.Globalization;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging;
using RpoHub.Application;

namespace RpoHub.Infrastructure;

public sealed class RpoInitializationFileImporter(
    HttpClient httpClient,
    string connectionString,
    ILogger<RpoInitializationFileImporter> logger) : IInitializationFileImporter
{
    public async Task<InitializationFileImportResult?> ImportNextStartedBatchAsync(CancellationToken cancellationToken)
    {
        const string sql = """
            SELECT TOP (1) [Id]
            FROM [etl].[ImportBatch]
            WHERE [SourceCode] = 'RPO'
              AND [BatchKind] = 'Initialization'
              AND [Status] = 'Started'
            ORDER BY [StartedAtUtc], [Id];
            """;
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken);
        await using var command = new SqlCommand(sql, connection);
        var value = await command.ExecuteScalarAsync(cancellationToken);
        return value is Guid batchId ? await ImportNextAsync(batchId, cancellationToken) : null;
    }

    public async Task<InitializationFileImportResult> ImportNextAsync(Guid batchId, CancellationToken cancellationToken)
    {
        const int maxTries = 4;
        for (var attempt = 1; ; attempt++)
        {
            // The unpooled session owns the claim across chunk commits. Dispose
            // it before waiting so another process can make progress.
            string contention;
            await using (var connection = new SqlConnection(new SqlConnectionStringBuilder(connectionString)
                { Pooling = false, ConnectRetryCount = 0 }.ConnectionString))
            {
                await connection.OpenAsync(cancellationToken);
                Claim claim;
                try
                {
                    claim = await ClaimNextFileAsync(connection, batchId, cancellationToken);
                }
                catch (SqlException error) when (error.Number == 1222)
                {
                    claim = new Claim("ClaimBusy", BusyReason: "SQL lock timeout (1222)");
                }

                if (claim.File is { } file)
                    return await ImportClaimedAsync(connection, file, cancellationToken);
                if (claim.BusyReason is null)
                {
                    logger.LogInformation("Initialization {BatchId}: {Status}.", batchId, claim.Status);
                    return new InitializationFileImportResult(null, null, 0, 0, claim.Status, claim.Status == "Completed");
                }
                contention = claim.BusyReason;
            }

            if (attempt == maxTries)
            {
                logger.LogWarning("Initialization {BatchId}: ClaimBusy after {Count} tries. {Reason}.", batchId, attempt, contention);
                return new InitializationFileImportResult(null, null, 0, 0, "ClaimBusy", false);
            }
            var delay = 250 << (attempt - 1);
            logger.LogWarning("Initialization {BatchId}: {Reason} on claim {Attempt}/{Limit}. Retrying in {Delay} ms.",
                batchId, contention, attempt, maxTries, delay);
            await Task.Delay(delay, cancellationToken);
        }
    }

    private async Task<InitializationFileImportResult> ImportClaimedAsync(
        SqlConnection connection, ImportFileWorkItem file, CancellationToken cancellationToken)
    {
        long rowsRead = 0;
        long rowsInserted = 0;
        try
        {
            var remote = new RemoteFile(file.RemoteKey, file.RemoteUri, file.SizeBytes, null, file.ETag);
            (rowsRead, rowsInserted) = await RpoPayload.StageAsync(httpClient, remote, file.SnapshotDate,
                connection, file.Id, logger, cancellationToken);
            var batchCompleted = await CompleteFileAsync(connection, file, rowsRead, cancellationToken);
            logger.LogInformation("Completed {RemoteKey}: {RowsRead} read, {RowsInserted} newly inserted.", file.RemoteKey, rowsRead, rowsInserted);
            return new InitializationFileImportResult(file.Id, file.RemoteKey, rowsRead, rowsInserted, "Imported", batchCompleted);
        }
        catch (Exception exception)
        {
            if (connection.State == ConnectionState.Open)
                await FailFileAsync(connection, file.Id, exception, CancellationToken.None);
            logger.LogError(exception, "Import failed for {RemoteKey} after {RowsRead} records.", file.RemoteKey, rowsRead);
            throw;
        }
    }

    private sealed record Claim(string Status, ImportFileWorkItem? File = null, string? BusyReason = null);

    private async Task<Claim> ClaimNextFileAsync(SqlConnection connection, Guid batchId, CancellationToken cancellationToken)
    {
        const string acquireLockSql = """
            DECLARE @LockResult int;
            EXEC @LockResult = [sys].[sp_getapplock]
                @Resource = N'RpoHub:RPO:InitializationFileClaim',
                @LockMode = N'Exclusive',
                @LockOwner = N'Session',
                @LockTimeout = 300;
            SET LOCK_TIMEOUT 300;
            SELECT @LockResult;
            """;
        const string selectSql = """
            SELECT TOP (1)
                [file].[Id], [file].[RemoteKey], [file].[RemoteUri], [file].[SizeBytes], [file].[ETag], [batch].[SnapshotDate]
            FROM [etl].[ImportFile] AS [file] WITH (UPDLOCK, ROWLOCK)
            INNER JOIN [etl].[ImportBatch] AS [batch] ON [batch].[Id] = [file].[ImportBatchId]
            WHERE [file].[ImportBatchId] = @BatchId
              AND [batch].[Status] = 'Started'
              AND [file].[BatchKind] = 'Initialization'
              AND (([file].[Status] IN ('Discovered', 'Failed') AND [file].[AttemptCount] < 3)
                   OR [file].[Status] = 'Importing')
              AND [file].[RemoteKey] LIKE '%.json.gz'
            ORDER BY CASE WHEN [file].[Status] = 'Importing' THEN 0 ELSE 1 END, [file].[SizeBytes], [file].[RemoteKey];
            """;
        const string claimSql = """
            UPDATE [etl].[ImportFile]
            SET [Status] = 'Importing',
                [AttemptCount] = [AttemptCount] + 1,
                [LastAttemptAtUtc] = SYSUTCDATETIME(),
                [ErrorMessage] = NULL
            WHERE [Id] = @FileId
              AND [Status] IN ('Discovered', 'Failed', 'Importing');
            SET LOCK_TIMEOUT -1;
            """;

        await using var transaction = (SqlTransaction)await connection.BeginTransactionAsync(IsolationLevel.ReadCommitted, cancellationToken);
        await using (var lockCommand = new SqlCommand(acquireLockSql, connection, transaction))
        {
            var lockResult = Convert.ToInt32(await lockCommand.ExecuteScalarAsync(cancellationToken), CultureInfo.InvariantCulture);
            if (lockResult < 0)
            {
                await transaction.RollbackAsync(cancellationToken);
                if (lockResult == -1) return new Claim("ClaimBusy", BusyReason: "Application lock timeout (-1)");
                throw new InvalidOperationException($"Initialization {batchId} sp_getapplock failed with code {lockResult}.");
            }
        }

        await using var selectCommand = new SqlCommand(selectSql, connection, transaction);
        selectCommand.Parameters.AddWithValue("@BatchId", batchId);
        ImportFileWorkItem? item = null;
        await using (var reader = await selectCommand.ExecuteReaderAsync(cancellationToken))
        {
            if (await reader.ReadAsync(cancellationToken))
            {
                item = new ImportFileWorkItem(
                    reader.GetGuid(0),
                    batchId,
                    reader.GetString(1),
                    new Uri(reader.GetString(2)),
                    reader.IsDBNull(3) ? null : reader.GetInt64(3),
                    reader.IsDBNull(4) ? null : reader.GetString(4),
                    DateOnly.FromDateTime(reader.GetDateTime(5)));
            }
        }

        if (item is null)
        {
            const string diagnoseSql = """
                SELECT b.Status, f.RemoteKey, f.AttemptCount
                FROM etl.ImportBatch b
                OUTER APPLY (
                    SELECT TOP (1) RemoteKey, AttemptCount FROM etl.ImportFile
                    WHERE ImportBatchId = b.Id AND BatchKind = 'Initialization'
                      AND RemoteKey LIKE '%.json.gz' AND Status IN ('Failed','Discovered') AND AttemptCount >= 3
                    ORDER BY RemoteKey
                ) f
                WHERE b.Id = @BatchId;
                """;
            await using var diagnose = new SqlCommand(diagnoseSql, connection, transaction);
            diagnose.Parameters.AddWithValue("@BatchId", batchId);
            var outcome = "NoPendingFiles";
            await using (var reader = await diagnose.ExecuteReaderAsync(cancellationToken))
            {
                if (await reader.ReadAsync(cancellationToken))
                {
                    if (reader.GetString(0) == "Completed") outcome = "Completed";
                    else if (reader.GetString(0) == "Started" && !reader.IsDBNull(1))
                    {
                        logger.LogError("Initialization {BatchId}: {Key} exhausted {Attempts} attempts.",
                            batchId, reader.GetString(1), reader.GetInt32(2));
                        outcome = "AttemptsExhausted";
                    }
                }
            }
            await transaction.CommitAsync(cancellationToken);
            return new Claim(outcome);
        }

        await using var claimCommand = new SqlCommand(claimSql, connection, transaction);
        claimCommand.Parameters.AddWithValue("@FileId", item.Id);
        if (await claimCommand.ExecuteNonQueryAsync(cancellationToken) != 1)
        {
            await transaction.RollbackAsync(cancellationToken);
            throw new InvalidOperationException($"Initialization {batchId} lost claim for {item.RemoteKey}.");
        }

        await transaction.CommitAsync(cancellationToken);
        return new Claim("Claimed", item);
    }

    private static async Task<bool> CompleteFileAsync(SqlConnection connection, ImportFileWorkItem file, long rowCount, CancellationToken cancellationToken)
    {
        const string sql = """
            SET XACT_ABORT ON;
            BEGIN TRANSACTION;
            IF (SELECT COUNT_BIG(*) FROM raw.SourceRecord WHERE ImportFileId = @FileId) <> @RowCount
                THROW 51013, 'Unexpected number of initialization observations.', 1;
            UPDATE [etl].[ImportFile]
            SET [Status] = 'Imported', [ImportedAtUtc] = SYSUTCDATETIME(), [RowCount] = @RowCount, [ErrorMessage] = NULL
            WHERE [Id] = @FileId AND [Status] = 'Importing';

            IF @@ROWCOUNT <> 1 THROW 51021, 'Initialization claim lost.', 1;
            DECLARE @Completed bit = 0;
            IF NOT EXISTS
            (
                SELECT 1 FROM [etl].[ImportFile]
                WHERE [ImportBatchId] = @BatchId
                  AND [RemoteKey] LIKE '%.json.gz'
                  AND [Status] <> 'Imported'
            )
            BEGIN
                UPDATE [etl].[ImportBatch]
                SET [Status] = 'Completed', [CompletedAtUtc] = SYSUTCDATETIME(), [ErrorMessage] = NULL
                WHERE [Id] = @BatchId AND [Status] = 'Started';
                SET @Completed = 1;
            END;
            COMMIT TRANSACTION;
            SELECT @Completed;
            """;
        await using var command = new SqlCommand(sql, connection);
        command.Parameters.AddWithValue("@FileId", file.Id);
        command.Parameters.AddWithValue("@BatchId", file.BatchId);
        command.Parameters.AddWithValue("@RowCount", rowCount);
        return Convert.ToBoolean(await command.ExecuteScalarAsync(cancellationToken), CultureInfo.InvariantCulture);
    }

    private static async Task FailFileAsync(SqlConnection connection, Guid fileId, Exception exception, CancellationToken cancellationToken)
    {
        const string sql = """
            UPDATE [etl].[ImportFile]
            SET [Status] = 'Failed', [ErrorMessage] = LEFT(@ErrorMessage, 4000)
            WHERE [Id] = @FileId AND [Status] = 'Importing';
            """;
        await using var command = new SqlCommand(sql, connection);
        command.Parameters.AddWithValue("@FileId", fileId);
        command.Parameters.AddWithValue("@ErrorMessage", exception.ToString());
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    private sealed record ImportFileWorkItem(Guid Id, Guid BatchId, string RemoteKey, Uri RemoteUri, long? SizeBytes, string? ETag, DateOnly SnapshotDate);
}
