using System.Globalization;
using Microsoft.Data.SqlClient;
using RpoHub.Infrastructure;
using RpoHub.Worker;

if (args.FirstOrDefault()?.StartsWith("fs-", StringComparison.OrdinalIgnoreCase) == true)
{
    try
    {
        if (args[0] != "fs-import" || args.Length is not (5 or 7) ||
            (args.Length == 7 && (args[5] != "--replace" || !long.TryParse(args[6], out var id) || id <= 0)))
            throw new ArgumentException("fs-import <test-database> <DS_DSRDP|DS_DPHS> <zip|--remote> <archive-root> [--replace <publication-id>]");
        var runner = Host.CreateApplicationBuilder();
        runner.Services.AddRpoHubInfrastructure(runner.Configuration);
        using var host = runner.Build();
        using var stop = new CancellationTokenSource();
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; stop.Cancel(); };
        await host.Services.GetRequiredService<FsSnapshotImporter>().ImportAsync(
            args[1], args[2], args[3], args[4], args.Length == 7 ? long.Parse(args[6], CultureInfo.InvariantCulture) : null, stop.Token);
    }
    catch (Exception error)
    {
        Console.Error.WriteLine(error is System.Xml.Schema.XmlSchemaException or System.Xml.XmlException
            ? "Invalid FS XML or schema." : error.Message);
        Environment.ExitCode = 1;
    }
    return;
}

if (args.FirstOrDefault() == "sync")
{
    if (args.Length != 5)
        throw new ArgumentException("sync <database> <yyyy-MM-dd snapshot> <yyyy-MM-dd through|latest> <archive directory|--remote>");
    var snapshot = DateOnly.ParseExact(args[2], "yyyy-MM-dd", CultureInfo.InvariantCulture);
    DateOnly? through = args[3] == "latest" ? null : DateOnly.ParseExact(args[3], "yyyy-MM-dd", CultureInfo.InvariantCulture);
    if (through is null && args[4] != "--remote")
        throw new ArgumentException("latest requires --remote.");
    var runner = Host.CreateApplicationBuilder();
    var connection = new SqlConnectionStringBuilder(runner.Configuration.GetConnectionString("Registers"));
    if (string.IsNullOrWhiteSpace(args[1]) || args[1].Equals("RegistersRpo2", StringComparison.OrdinalIgnoreCase) ||
        !string.Equals(connection.InitialCatalog, args[1], StringComparison.Ordinal))
        throw new InvalidOperationException("Set ConnectionStrings__Registers to the explicit, separate target database.");

    var archive = args[4] == "--remote" ? null : new LocalRpoArchive(args[4]);
    runner.Services.AddRpoHubInfrastructure(runner.Configuration, archive);
    using var host = runner.Build();
    using var stop = new CancellationTokenSource();
    Console.CancelKeyPress += (_, e) => { e.Cancel = true; stop.Cancel(); };
    try
    {
        await host.Services.GetRequiredService<RpoSynchronization>().RunAsync(snapshot, through, stop.Token);
    }
    catch (Exception error)
    {
        Console.Error.WriteLine(error);
        Environment.ExitCode = 1;
    }
    return;
}

var builder = Host.CreateApplicationBuilder(args);
builder.Services.AddRpoHubInfrastructure(builder.Configuration);
builder.Services.AddHostedService<UpdateDiscoveryWorker>();
builder.Services.AddHostedService<InitializationImportWorker>();
builder.Services.AddHostedService<RpoNormalizationWorker>();
builder.Services.AddHostedService<RpoLegalLifecycleNormalizationWorker>();
await builder.Build().RunAsync();
