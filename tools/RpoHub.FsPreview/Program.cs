using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using RpoHub.FsPreview;

CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
if (args is ["--self-test"]) { Fixtures.Run(); return; }
if (args is ["--publish-test", var target, var source])
{
    try { Publish(target,source,operational: false); }
    catch (Exception ex) { Console.Error.WriteLine(ex.Message); Environment.ExitCode=1; }
    return;
}
if (args.Length > 0 && args[0] is "--sync-fs" or "--import-fs")
{
    try { Environment.ExitCode = await FsOperations.RunAsync(args, Publish); }
    catch (Exception ex) { Console.Error.WriteLine(ex.Message); Environment.ExitCode = 1; }
    return;
}
if (args.Length != 3 || args[0] == args[1])
    throw new ArgumentException("Expected separate RpoHub_Test_* FS and RPO catalogs and a new local output directory.");
var watch = Stopwatch.StartNew();
using var inputs = new Inputs(args[0],args[1]);
var h = inputs.Watermark();
var pubs = new[] {inputs.Selected("FS_DSRDP"),inputs.Selected("FS_DPHS")};
string output = Path.GetFullPath(args[2]);
if (Directory.Exists(output)) throw new IOException("Use a new preview output directory.");
Directory.CreateDirectory(output);
void Log(string message) => Console.WriteLine($"{watch.Elapsed.TotalSeconds:F3}s {message}");
Log($"H={h.Date:yyyy-MM-dd} applied={h.Applied} batch={h.Batch}");
var index = inputs.LoadIndex();
Log("RPO index loaded");
var summaries = new List<object>();

foreach (var p in pubs) Process(p);
if (inputs.Watermark() != h || pubs.Any(p => inputs.Selected(p.Source) != p))
    throw new InvalidOperationException("Checkpoint or selected publication changed. Discard this preview.");
var manifest = new { Version=PublicationWriter.Version, Rpo=args[1], Fs=args[0], Checkpoint=h,
    ElapsedSeconds=watch.Elapsed.TotalSeconds, PeakWorkingSet=ProcessMemory(), Results=summaries };
File.WriteAllText(Path.Combine(output,"complete.json"),JsonSerializer.Serialize(manifest,new JsonSerializerOptions{WriteIndented=true}));
Log("Complete, still pinned");

static long ProcessMemory() => System.Diagnostics.Process.GetCurrentProcess().PeakWorkingSet64;

static int Publish(string database, string source, bool operational)
{
    string[] feeds = source switch
    {
        "both" => ["FS_DSRDP","FS_DPHS"],
        "FS_DSRDP" or "FS_DPHS" => [source],
        _ => throw new ArgumentException("Expected FS_DSRDP, FS_DPHS or both.")
    };
    using var inputs = new Inputs(database,database,operational);
    bool deferred = false;
    var time=Stopwatch.StartNew();
    var h=inputs.Watermark();
    RpoIndex? index=null;
    foreach (string feed in feeds)
    {
        var p=inputs.Selected(feed);
        Console.WriteLine($"{feed} P={p.Id} D={p.Date:yyyy-MM-dd} H={h.Date:yyyy-MM-dd} batch={h.Batch} SHA256={p.Sha}");
        if (p.Date > h.Date)
        {
            if (!operational) throw new InvalidOperationException("WaitingForRpo");
            Console.WriteLine($"{feed} WaitingForRpo list={p.Date:yyyy-MM-dd} checkpoint={h.Date:yyyy-MM-dd}");
            deferred = true;
            continue;
        }
        using var writer = new PublicationWriter(database,p,h,operational);
        if (writer.AlreadyPublished) { Console.WriteLine($"{feed} already published"); continue; }
        if (index is null)
        {
            index=inputs.LoadIndex();
            Console.WriteLine($"indexMs={time.ElapsedMilliseconds}");
        }
        var claims=inputs.Claims(p);
        var set=new ClaimSet(claims);
        long items=0;
        foreach (var chunk in claims.Chunk(4096))
        {
            var candidates=chunk.Select(x => x.Key<0 ? new Candidate(0,default,"NoKey",null)
                : index.Find(x.Key,p.Date)).ToArray();
            var raw=inputs.Evidence(candidates.Where(c=>c.InScope).Select(c=>c.Row.Raw).Distinct().Order().ToArray(),p.Date);
            for (int i=0;i<chunk.Length;i++)
            {
                var row=chunk[i];
                var c=candidates[i];
                var e=c.InScope ? Evidence.Assess(row,raw[c.Row.Raw]) : default;
                writer.Add(row,c,Rules.Decide(row,c,set,p.Date,e),e);
                items+=row.Quantity;
            }
        }
        if (items!=p.Items) throw new InvalidDataException("Stage reconciliation failed.");
        Console.WriteLine($"{feed} staged={items} elapsedMs={time.ElapsedMilliseconds}");
        writer.Publish();
        Console.WriteLine($"{feed} elapsedMs={time.ElapsedMilliseconds}");
    }
    Console.WriteLine($"completeMs={time.ElapsedMilliseconds} peakBytes={ProcessMemory()}");
    return deferred ? 2 : 0;
}

void Process(Publication p)
{
    var timer = Stopwatch.StartNew();
    var claims = inputs.Claims(p);
    var set = new ClaimSet(claims);
    Log($"{p.Source} P{p.Id} D={p.Date:yyyy-MM-dd} H<D={h.Date < p.Date} items={p.Items}");
    var groups = new Dictionary<(string Category,string Status,string Reason,string Role),long>();
    long weighted = 0, fetched = 0;
    using var detail = new StreamWriter(Path.Combine(output,p.Source+".tsv"));
    detail.WriteLine("RawId\tQuantity\tCategory\tForm\tCandidates\tStatus\tReason\tRole\tEvidence\tWarning\tCandidateSubject\tRpoRawId\tKind");
    foreach (var chunk in claims.Chunk(4096))
    {
        var candidates = chunk.Select(x => x.Key < 0 ? new Candidate(0,default,"NoKey",null)
                                                    : index.Find(x.Key,p.Date)).ToArray();
        long[] ids = candidates.Where(c => c.InScope).Select(c => c.Row.Raw).Distinct().Order().ToArray();
        var raw = inputs.Evidence(ids,p.Date);
        fetched += ids.Length;
        for (int i = 0; i < chunk.Length; i++)
        {
            Claim row = chunk[i];
            Candidate c = candidates[i];
            var e = c.InScope ? Evidence.Assess(row,raw[c.Row.Raw]) : default;
            var decision = Rules.Decide(row,c,set,p.Date,e);
            string role = row.Group ? "Member" : "Individual";
            var key = (c.Category,decision.Status,decision.Reason,role);
            groups[key] = groups.GetValueOrDefault(key) + row.Quantity;
            weighted += row.Quantity;
            // Pointers are diagnostic candidates only. Do not copy profiles or tax numbers.
            string subject = c.Count == 1 ? c.Row.Subject.ToString("N") : "-";
            string code = c.InScope ? e.Code : "-";
            string kind = row.Kind is "Income" or "§4" or "§4b" or "§5" or "§7" or "§7a" ? row.Kind : "Unknown";
            detail.WriteLine($"{row.Id}\t{row.Quantity}\t{c.Category}\t{c.Row.Form}\t{c.Count}\t{decision.Status}\t{decision.Reason}\t{role}\t{code}\t{(c.Row.Warning?1:0)}\t{subject}\t{c.Row.Raw}\t{kind}");
        }
    }

    if (weighted != p.Items || groups.Values.Sum() != p.Items) throw new InvalidDataException("Outcome reconciliation failed.");
    using var totals = new StreamWriter(Path.Combine(output,p.Source+"-totals.tsv"));
    totals.WriteLine("Category\tStatus\tReason\tRole\tItems");
    foreach (var (k,n) in groups.OrderBy(x => x.Key))
        totals.WriteLine($"{k.Category}\t{k.Status}\t{k.Reason}\t{k.Role}\t{n}");
    summaries.Add(new { Publication=p, DiagnosticLag=h.Date<p.Date, Weighted=weighted,
        EvidenceReads=fetched, Seconds=timer.Elapsed.TotalSeconds });
    Log($"{p.Source} reconciled={weighted} rawReads={fetched}");
}
