using System.Data;
using System.Globalization;
using System.IO.Compression;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;
using RpoHub.Application;

namespace RpoHub.Infrastructure;

internal static class RpoPayload
{
    private const int RawBatchSize = 2_000;

    public static async Task<(long Read, long Inserted)> StageAsync(
        HttpClient httpClient, RemoteFile file, DateOnly snapshotDate, SqlConnection sqlConnection,
        Guid? initializationFileId, ILogger logger, CancellationToken cancellationToken)
    {
        long rowsRead = 0, rowsInserted = 0;
        using var response = await httpClient.GetAsync(file.DownloadUri, HttpCompletionOption.ResponseHeadersRead, cancellationToken);
        response.EnsureSuccessStatusCode();
        ValidateResponseMetadata(file, response.Content.Headers.ContentLength, response.Headers.ETag);

        await using var responseStream = await response.Content.ReadAsStreamAsync(cancellationToken);
        await using var gzipStream = new GZipStream(responseStream, CompressionMode.Decompress, leaveOpen: false);
        using var textReader = new StreamReader(gzipStream, new UTF8Encoding(false, true), true, 1024 * 1024, leaveOpen: false);
        using var jsonReader = new JsonTextReader(textReader)
        {
            CloseInput = false,
            DateParseHandling = DateParseHandling.None,
            FloatParseHandling = FloatParseHandling.Decimal
        };

        var exportDate = await MoveToResultsArrayAsync(jsonReader, cancellationToken);
        if (exportDate != snapshotDate)
            throw new InvalidDataException($"File export date {exportDate:yyyy-MM-dd} does not match batch snapshot {snapshotDate:yyyy-MM-dd}.");

        await CreateRawBatchTableAsync(sqlConnection, cancellationToken);
        var batch = new List<RawRecord>(RawBatchSize);
        var settings = new JsonLoadSettings { DuplicatePropertyNameHandling = DuplicatePropertyNameHandling.Error };
        var reachedEndOfResults = false;

        while (await jsonReader.ReadAsync(cancellationToken))
        {
            if (jsonReader.TokenType == JsonToken.EndArray)
            {
                reachedEndOfResults = true;
                break;
            }

            if (jsonReader.TokenType != JsonToken.StartObject)
                throw new InvalidDataException("Expected an organization in results.");

            var organization = await JObject.LoadAsync(jsonReader, settings, cancellationToken);
            if (organization["id"]?.Type != JTokenType.Integer)
                throw new InvalidDataException("Expected an integer entity ID.");
            var sourceEntityId = organization.Value<long?>("id")
                ?? throw new InvalidDataException("An organization in the results array has no numeric id.");
            var json = organization.ToString(Formatting.None);
            batch.Add(new RawRecord(sourceEntityId.ToString(CultureInfo.InvariantCulture), json, SHA256.HashData(Encoding.UTF8.GetBytes(json))));
            rowsRead++;

            if (batch.Count < RawBatchSize)
                continue;

            rowsInserted += await WriteRawBatchAsync(sqlConnection, initializationFileId, batch, cancellationToken);
            batch.Clear();
            logger.LogInformation("Staged {RowsRead} records from {RemoteKey}.", rowsRead, file.Key);
        }

        if (!reachedEndOfResults || !await jsonReader.ReadAsync(cancellationToken) ||
            jsonReader.TokenType != JsonToken.EndObject || await jsonReader.ReadAsync(cancellationToken))
            throw new InvalidDataException("The results array ended unexpectedly.");
        if (batch.Count > 0)
            rowsInserted += await WriteRawBatchAsync(sqlConnection, initializationFileId, batch, cancellationToken);

        return (rowsRead, rowsInserted);
    }

    private static async Task<DateOnly> MoveToResultsArrayAsync(JsonTextReader reader, CancellationToken cancellationToken)
    {
        if (!await reader.ReadAsync(cancellationToken) || reader.TokenType != JsonToken.StartObject)
            throw new InvalidDataException("Expected a JSON object.");
        DateOnly? exportDate = null;
        while (await reader.ReadAsync(cancellationToken))
        {
            if (reader.TokenType != JsonToken.PropertyName || reader.Depth != 1)
                throw new InvalidDataException("Unexpected export header.");

            var propertyName = Convert.ToString(reader.Value, CultureInfo.InvariantCulture);
            if (propertyName == "exportDate" && exportDate is null)
            {
                if (!await reader.ReadAsync(cancellationToken) || reader.TokenType != JsonToken.String ||
                    !DateOnly.TryParseExact(Convert.ToString(reader.Value, CultureInfo.InvariantCulture), "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var parsedDate))
                    throw new InvalidDataException("The exportDate property is missing or invalid.");
                exportDate = parsedDate;
            }
            else if (propertyName == "results")
            {
                if (!await reader.ReadAsync(cancellationToken) || reader.TokenType != JsonToken.StartArray)
                    throw new InvalidDataException("The results property is not a JSON array.");
                return exportDate ?? throw new InvalidDataException("The exportDate property was not found before results.");
            }
            else throw new InvalidDataException("Unexpected or duplicate export property.");
        }

        throw new InvalidDataException("The results array was not found.");
    }

    private static void ValidateResponseMetadata(RemoteFile file, long? contentLength, EntityTagHeaderValue? responseETag)
    {
        if (file.Size.HasValue && file.Size.Value != contentLength)
            throw new InvalidDataException($"Content length {contentLength} does not match catalog size {file.Size.Value}.");
        if (file.ETag is not null && !string.Equals(file.ETag, responseETag?.ToString(), StringComparison.Ordinal))
            throw new InvalidDataException($"Response ETag {responseETag} does not match catalog ETag {file.ETag}.");
    }

    private static async Task CreateRawBatchTableAsync(SqlConnection connection, CancellationToken cancellationToken)
    {
        const string sql = """
            CREATE TABLE [#RawSourceRecordBatch]
            (
                [SourceEntityId] varchar(100) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY,
                [JsonData] varchar(max) COLLATE Latin1_General_100_BIN2_UTF8 NOT NULL,
                [ContentHash] binary(32) NOT NULL
            );
            """;
        await using var command = new SqlCommand(sql, connection);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    private static async Task<int> WriteRawBatchAsync(SqlConnection connection, Guid? fileId, IReadOnlyCollection<RawRecord> records, CancellationToken cancellationToken)
    {
        var table = new DataTable();
        table.Columns.Add("SourceEntityId", typeof(string));
        table.Columns.Add("JsonData", typeof(string));
        table.Columns.Add("ContentHash", typeof(byte[]));
        foreach (var record in records)
            table.Rows.Add(record.SourceEntityId, record.JsonData, record.ContentHash);

        using (var bulkCopy = new SqlBulkCopy(connection, SqlBulkCopyOptions.TableLock, null)
        {
            DestinationTableName = "#RawSourceRecordBatch",
            BatchSize = records.Count,
            BulkCopyTimeout = 0
        })
        {
            bulkCopy.ColumnMappings.Add("SourceEntityId", "SourceEntityId");
            bulkCopy.ColumnMappings.Add("JsonData", "JsonData");
            bulkCopy.ColumnMappings.Add("ContentHash", "ContentHash");
            await bulkCopy.WriteToServerAsync(table, cancellationToken);
        }

        // Daily files stay in the session-local table until the whole document is valid.
        if (fileId is null) return 0;

        const string mergeSql = """
            IF EXISTS (
                SELECT 1 FROM #RawSourceRecordBatch b
                JOIN raw.SourceRecord r ON r.ImportFileId = @ImportFileId
                  AND r.SourceCode = 'RPO' AND r.SourceEntityId = b.SourceEntityId
                WHERE r.ContentHash <> b.ContentHash
            ) THROW 51012, 'Different content on retry of the same file.', 1;

            INSERT INTO [raw].[SourceRecord]
                ([SourceCode], [SourceEntityId], [JsonData], [ContentHash], [SourceModifiedAtUtc], [ImportFileId])
            SELECT
                'RPO', [batch].[SourceEntityId], [batch].[JsonData], [batch].[ContentHash], NULL, @ImportFileId
            FROM [#RawSourceRecordBatch] AS [batch]
            WHERE NOT EXISTS
            (
                SELECT 1
                FROM [raw].[SourceRecord] AS [existing] WITH (UPDLOCK, HOLDLOCK)
                WHERE [existing].[SourceCode] = 'RPO'
                  AND [existing].[SourceEntityId] = [batch].[SourceEntityId]
                  AND [existing].[ImportFileId] = @ImportFileId
            );
            DECLARE @Inserted int = @@ROWCOUNT;
            TRUNCATE TABLE [#RawSourceRecordBatch];
            SELECT @Inserted;
            """;
        await using var command = new SqlCommand(mergeSql, connection) { CommandTimeout = 0 };
        command.Parameters.AddWithValue("@ImportFileId", fileId);
        return Convert.ToInt32(await command.ExecuteScalarAsync(cancellationToken), CultureInfo.InvariantCulture);
    }

    private sealed record RawRecord(string SourceEntityId, string JsonData, byte[] ContentHash);
}
