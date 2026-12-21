using Microsoft.Data.SqlClient;
using RpoHub.Infrastructure;

namespace RpoHub.FsPreview;

internal static class FsOperations
{
    internal static async Task<int> RunAsync(string[] args, Func<string,string,bool,int> publish)
    {
        bool sync = args[0] == "--sync-fs";
        if (sync ? args.Length is not (3 or 4) : args.Length is not (5 or 6))
            throw new ArgumentException("""
                --sync-fs <catalog> <archive-root> [local-fixture-directory]
                --import-fs <catalog> <DS_DSRDP|DS_DPHS> <zip|--remote> <archive-root> [replace-publication-id]
                """);

        string database = args[1];
        string archive = Path.GetFullPath(sync ? args[2] : args[4]);
        if (sync && args.Length == 4 && !database.StartsWith("RpoHub_Test_", StringComparison.Ordinal))
            throw new ArgumentException("Local synchronization fixtures require a test database.");

        using var guard = Inputs.Open(database, publish: true, operational: true);
        using var lockJob = guard.CreateCommand();
        lockJob.CommandText = """
            DECLARE @result int;
            EXEC @result = sys.sp_getapplock @Resource='RpoHub:FS:Operational',
                @LockMode='Exclusive', @LockOwner='Session', @LockTimeout=0;
            IF @result<0 THROW 51311, 'Another FS job or state change is active.', 1;
            IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' AND etl.FsOperationalEnabled()=0
                THROW 51311, 'FS writes were disabled before the job started.', 1;
            """;
        lockJob.ExecuteNonQuery();

        using var cancellation = new CancellationTokenSource();
        ConsoleCancelEventHandler cancel = (_, e) => { e.Cancel = true; cancellation.Cancel(); };
        Console.CancelKeyPress += cancel;
        try
        {
            using var http = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false });
            var importer = new FsSnapshotImporter(http, guard.ConnectionString);
            if (!sync)
            {
                long? replace = null;
                if (args.Length == 6)
                {
                    if (!long.TryParse(args[5], out long id) || id <= 0)
                        throw new ArgumentException("Replacement requires the current selected publication id.");
                    replace = id;
                }
                await importer.ImportAsync(database, args[2], args[3], archive, replace,
                    cancellation.Token, operational: true);
                return 0;
            }

            bool acquired = true;
            foreach (string feed in new[] { "DS_DSRDP", "DS_DPHS" })
            {
                cancellation.Token.ThrowIfCancellationRequested();
                string input = args.Length == 4
                    ? Path.Combine(args[3], feed.ToLowerInvariant() + ".zip") : "--remote";
                try
                {
                    await importer.ImportAsync(database, feed, input, archive, replace: null,
                        cancellation.Token, operational: true);
                }
                catch (Exception ex) when (!cancellation.IsCancellationRequested)
                {
                    Console.Error.WriteLine($"{feed} ingestion failed: {ex.Message}");
                    acquired = false;
                }
            }

            Console.CancelKeyPress -= cancel;
            int result = 1;
            if (acquired)
            {
                try { result = publish(database, "both", true); }
                catch (RpoNotReadyException ex)
                {
                    Console.Error.WriteLine($"WaitingForRpo: {ex.Message}");
                    result = 2;
                }
            }

            using var status = guard.CreateCommand();
            status.CommandTimeout = 120;
            status.CommandText = """
                SELECT SourceCode, Freshness, LatestListDate, LatestRpoDate, PublishedRunId
                FROM etl.vFsAttributionFreshness ORDER BY SourceCode OPTION(MAXDOP 1);
                """;
            using var rows = status.ExecuteReader();
            while (rows.Read())
                Console.WriteLine($"{rows[0]} freshness={rows[1]} latestList={rows[2]:yyyy-MM-dd} " +
                    $"latestRpo={rows[3]:yyyy-MM-dd} publishedRun={rows[4]}");
            return result;
        }
        finally { Console.CancelKeyPress -= cancel; }
    }
}
