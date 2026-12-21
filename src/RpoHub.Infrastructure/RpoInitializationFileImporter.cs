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
        // Hold ownership until file completion, including across chunk commits.
        // Closing the physical session releases the lock even after a crash.
        await using var connection = new SqlConnection(new SqlConnectionStringBuilder(connectionString)
            { Pooling = false, ConnectRetryCount = 0 }.ConnectionString);
        await connection.OpenAsync(cancellationToken);
        var file = await ClaimNextFileAsync(connection, batchId, cancellationToken);
        if (file is null)
            return new InitializationFileImportResult(null, null, 0, 0, "NoPendingFiles", await IsBatchCompleteAsync(batchId, cancellationToken));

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

    private static async Task<ImportFileWorkItem?> ClaimNextFileAsync(SqlConnection connection, Guid batchId, CancellationToken cancellationToken)
    {
        const string acquireLockSql = """
            DECLARE @LockResult int;
            EXEC @LockResult = [sys].[sp_getapplock]
                @Resource = N'RpoHub:RPO:InitializationFileClaim',
                @LockMode = N'Exclusive',
                @LockOwner = N'Session',
                @LockTimeout = 0;
            SELECT @LockResult;
            """;
        const string selectSql = """
            SELECT TOP (1)
                [file].[Id], [file].[RemoteKey], [file].[RemoteUri], [file].[SizeBytes], [file].[ETag], [batch].[SnapshotDate]
            FROM [etl].[ImportFile] AS [file] WITH (UPDLOCK, READPAST, ROWLOCK)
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
            """;

        await using var transaction = (SqlTransaction)await connection.BeginTransactionAsync(IsolationLevel.ReadCommitted, cancellationToken);
        await using (var lockCommand = new SqlCommand(acquireLockSql, connection, transaction))
        {
            var lockResult = Convert.ToInt32(await lockCommand.ExecuteScalarAsync(cancellationToken), CultureInfo.InvariantCulture);
            if (lockResult < 0)
            {
                await transaction.RollbackAsync(cancellationToken);
                return null;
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
            await transaction.CommitAsync(cancellationToken);
            return null;
        }

        await using var claimCommand = new SqlCommand(claimSql, connection, transaction);
        claimCommand.Parameters.AddWithValue("@FileId", item.Id);
        if (await claimCommand.ExecuteNonQueryAsync(cancellationToken) != 1)
        {
            await transaction.RollbackAsync(cancellationToken);
            return null;
        }

        await transaction.CommitAsync(cancellationToken);
        return item;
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

    private async Task<bool> IsBatchCompleteAsync(Guid batchId, CancellationToken cancellationToken)
    {
        const string sql = "SELECT CAST(CASE WHEN [Status] = 'Completed' THEN 1 ELSE 0 END AS bit) FROM [etl].[ImportBatch] WHERE [Id] = @BatchId;";
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken);
        await using var command = new SqlCommand(sql, connection);
        command.Parameters.AddWithValue("@BatchId", batchId);
        return await command.ExecuteScalarAsync(cancellationToken) is true;
    }

    private sealed record ImportFileWorkItem(Guid Id, Guid BatchId, string RemoteKey, Uri RemoteUri, long? SizeBytes, string? ETag, DateOnly SnapshotDate);
}
