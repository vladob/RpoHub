using Microsoft.Data.SqlClient;
using System.Data;
using System.Diagnostics;
using System.Security.Cryptography;

namespace RpoHub.Infrastructure;

public sealed class FsSnapshotImporter(HttpClient http, string connectionString)
{
    public async Task ImportAsync(string database, string source, string input, string archiveRoot,
        long? replace, CancellationToken token, bool operational = false)
    {
        var feed = FsFeed.Get(source);
        var target = new SqlConnectionStringBuilder(connectionString) { Pooling = false, ConnectRetryCount = 0 };
        bool test = database.StartsWith("RpoHub_Test_", StringComparison.Ordinal) && target.InitialCatalog == database;
        if (!test && (!operational || !FsOperationalTarget.Allows(target, database)))
            throw new InvalidOperationException("FS ingestion requires an isolated test database or the allowlisted operational target.");

        var time = Stopwatch.StartNew();
        Directory.CreateDirectory(archiveRoot);
        string temporary = Path.Combine(archiveRoot, $"{Guid.NewGuid():N}.part");
        try
        {
            var download = await AcquireAsync(feed, input, temporary, token);
            using var stream = new FileStream(temporary, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            using var snapshot = new FsSnapshotReader(stream, feed);
            string hex = Convert.ToHexString(download.Hash).ToLowerInvariant();
            string key = FormattableString.Invariant($"{feed.Stem}/{snapshot.Date:yyyy-MM-dd}/{hex}.zip");
            await using var db = new SqlConnection(target.ConnectionString);
            await db.OpenAsync(token);
            if (db.Database != database) throw new InvalidOperationException("Wrong database.");
            if (!test) FsOperationalTarget.RequireEnabled(db);
            using var acquireLock = db.CreateCommand();
            acquireLock.CommandText = """
                DECLARE @result int;
                EXEC @result=sys.sp_getapplock @Resource=@resource,@LockMode='Exclusive',
                    @LockOwner='Session',@LockTimeout=0;
                IF @result<0 THROW 51009,'FS feed is already busy.',1;
                """;
            acquireLock.Parameters.AddWithValue("@resource", "RpoHub:FS:" + feed.Code);
            await acquireLock.ExecuteNonQueryAsync(token);

            using var claim = Procedure(db, "etl.ClaimFsFile", download);
            claim.Parameters.AddWithValue("@Source", feed.Code);
            claim.Parameters.Add("@Date", SqlDbType.Date).Value = snapshot.Date.ToDateTime(TimeOnly.MinValue);
            claim.Parameters.AddWithValue("@Key", key);
            claim.Parameters.AddWithValue("@Size", stream.Length);
            claim.Parameters.Add("@Replace", SqlDbType.BigInt).Value = (object?)replace ?? DBNull.Value;
            Guid file;
            long? replay, selected;
            await using (var result = await claim.ExecuteReaderAsync(token))
            {
                if (!await result.ReadAsync(token)) throw new InvalidOperationException("Missing FS claim.");
                file = result.GetGuid(0);
                replay = result.IsDBNull(1) ? null : result.GetInt64(1);
                selected = result.IsDBNull(2) ? null : result.GetInt64(2);
            }

            try
            {
                long count = 0;
                if (replay is null)
                {
                    count = await StageAsync(db, snapshot, token);
                    Console.WriteLine($"staged={count} elapsedMs={time.ElapsedMilliseconds}");
                }
                string destination = Path.Combine(archiveRoot, key);
                Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
                if (File.Exists(destination))
                {
                    using var existing = File.OpenRead(destination);
                    if (!(await SHA256.HashDataAsync(existing, token)).SequenceEqual(download.Hash))
                        throw new InvalidDataException("Archived ZIP digest mismatch.");
                }
                else File.Move(temporary, destination);

                if (replay is null)
                {
                    using var publish = Procedure(db, "etl.PublishFsFile", download);
                    publish.Parameters.AddWithValue("@File", file);
                    publish.Parameters.Add("@Expected", SqlDbType.BigInt).Value = (object?)selected ?? DBNull.Value;
                    publish.Parameters.AddWithValue("@Count", count);
                    publish.Parameters.Add("@Acquired", SqlDbType.DateTime2).Value = download.Acquired;
                    publish.Parameters.AddWithValue("@Archive", download.Hash);
                    publish.Parameters.AddWithValue("@Xml", snapshot.XmlHash);
                    publish.Parameters.AddWithValue("@Schema", snapshot.SchemaHash);
                    selected = (long)(await publish.ExecuteScalarAsync(token))!;
                }

                Console.WriteLine($"feed={source} date={snapshot.Date:yyyy-MM-dd} publication={replay ?? selected} " +
                    $"selected={selected} replay={replay.HasValue} sha256={hex} elapsedMs={time.ElapsedMilliseconds}");
            }
            catch (Exception error)
            {
                if (db.State == ConnectionState.Open)
                {
                    // A cancellation can leave a transaction open. Never downgrade a committed file.
                    using var fail = db.CreateCommand();
                    fail.CommandText = """
                        IF @@TRANCOUNT>0 ROLLBACK;
                        UPDATE etl.ImportFile SET Status='Failed',ErrorMessage=@error
                        WHERE Id=@file AND Status='Importing';
                        """;
                    fail.Parameters.AddWithValue("@file", file);
                    fail.Parameters.AddWithValue("@error", error.GetType().Name);
                    try { await fail.ExecuteNonQueryAsync(CancellationToken.None); }
                    catch (SqlException) { /* An abandoned claim can be retried under the session lock. */ }
                }
                throw;
            }
        }
        finally { File.Delete(temporary); }
    }

    private sealed record Download(string Uri, string? ETag, DateTime? Modified, DateTime Acquired, byte[] Hash);

    private async Task<Download> AcquireAsync(FsFeed feed, string input, string path, CancellationToken token)
    {
        const long limit = 512L << 20;
        var remote = input == "--remote";
        // ResponseHeadersRead ends HttpClient's own timeout when headers arrive.
        using var transfer = CancellationTokenSource.CreateLinkedTokenSource(token);
        if (remote) transfer.CancelAfter(TimeSpan.FromMinutes(10));
        token = transfer.Token;
        var uri = remote ? new Uri($"https://report.financnasprava.sk/{feed.Stem}.zip") : new Uri(Path.GetFullPath(input));
        using var response = remote ? await http.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, token) : null;
        response?.EnsureSuccessStatusCode();
        await using var source = response is null ? File.OpenRead(input) : await response.Content.ReadAsStreamAsync(token);
        long? expected = response is null ? source.Length : response.Content.Headers.ContentLength;
        if (expected > limit) throw new InvalidDataException("Oversized FS archive.");
        await using var output = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        byte[] buffer = new byte[81920];
        int n;
        while ((n = await source.ReadAsync(buffer, token)) != 0)
        {
            if (output.Length + n > limit) throw new InvalidDataException("Oversized FS archive.");
            hash.AppendData(buffer, 0, n);
            await output.WriteAsync(buffer.AsMemory(0, n), token);
        }
        if (expected.HasValue && expected != output.Length) throw new InvalidDataException("Truncated FS archive.");
        output.Flush(flushToDisk: true);
        return new Download(uri.AbsoluteUri, response?.Headers.ETag?.ToString(),
            response?.Content.Headers.LastModified?.UtcDateTime, DateTime.UtcNow, hash.GetHashAndReset());
    }

    private static SqlCommand Procedure(SqlConnection db, string name, Download download)
    {
        var command = new SqlCommand(name, db) { CommandType = CommandType.StoredProcedure, CommandTimeout = 900 };
        command.Parameters.AddWithValue("@Uri", download.Uri);
        command.Parameters.Add("@ETag", SqlDbType.VarChar, 200).Value = (object?)download.ETag ?? DBNull.Value;
        command.Parameters.Add("@Modified", SqlDbType.DateTime2).Value = (object?)download.Modified ?? DBNull.Value;
        return command;
    }

    private static async Task<long> StageAsync(SqlConnection db, FsSnapshotReader reader, CancellationToken token)
    {
        using var create = db.CreateCommand();
        create.CommandText = """
            CREATE TABLE #FsRaw(Ordinal bigint PRIMARY KEY, ContentHash binary(32) NOT NULL,
                JsonData varchar(max) COLLATE Latin1_General_100_BIN2_UTF8 NOT NULL);
            """;
        await create.ExecuteNonQueryAsync(token);
        using var batch = new DataTable();
        batch.Columns.Add("Ordinal", typeof(long));
        batch.Columns.Add("ContentHash", typeof(byte[]));
        batch.Columns.Add("JsonData", typeof(string));
        using var bulk = new SqlBulkCopy(db, SqlBulkCopyOptions.TableLock, null)
            { DestinationTableName = "#FsRaw", BulkCopyTimeout = 120 };
        long count = 0;
        foreach (var row in reader.Rows())
        {
            token.ThrowIfCancellationRequested();
            batch.Rows.Add(++count, row.Hash, row.Json);
            if (batch.Rows.Count < 2000) continue;
            await bulk.WriteToServerAsync(batch, token);
            batch.Clear();
        }
        if (batch.Rows.Count > 0) await bulk.WriteToServerAsync(batch, token);
        if (count == 0) throw new InvalidDataException("Empty FS list.");
        return count;
    }
}
