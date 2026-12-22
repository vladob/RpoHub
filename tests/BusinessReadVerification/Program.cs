using System.Diagnostics;
using System.Globalization;
using Microsoft.Data.SqlClient;
using RpoHub.Application;
using RpoHub.Infrastructure;

CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
if (args is not [var mode, var target] ||
    (mode == "fixture" && target != "RpoHub_Test_FS011_Business") ||
    (mode == "bench" && target != "RpoHub_Test_FS009_Operational") ||
    mode is not ("fixture" or "bench"))
    throw new ArgumentException("Expected fixture or bench and its designated test catalog.");

var connection = $"Server=lpc:{Environment.MachineName};Database={target};Integrated Security=True;Encrypt=Optional;";
IBusinessRegistryReader business = new SqlBusinessRegistryReader(connection);
if (mode == "bench") await BenchmarkAsync();
else await TestAsync();

async Task TestAsync()
{
    var date = new DateOnly(2026, 12, 26);
    BusinessIdentifierRequest[] input = [
        new(1,"ICO","00000001"), new(2,"ICO","1"),
        new(3,"TAX_ID","0062345678"), new(4,"TAX_ID","0022345678"),
        new(5,"VAT_ID"," sk9876543210 "), new(6,"VAT_ID","SK7777777777"),
        new(7,"VAT_ID","SK5555555555"), new(8,"TAX_ID","0062345678"),
        new(9,"TAX_ID","0987654321")
    ];
    var resolved = await business.ResolveIdentifiersAsync(input, date, true, false, default);
    BusinessIdentifierResult Key(long id) => resolved.Results.Single(r => r.RequestId == id);
    Check(Key(1).Outcome == "MultipleSubjects" && Key(1).EligibleSubjectCount == 2 &&
          Key(1).Assertions.Any(a => a.LifecycleState=="Outside" && a.IsEligible==false),
          "Exact IČO ambiguity retains the ended assertion without counting it as currently eligible");
    Check(Key(2).Outcome == "InvalidInput" && Key(2).Assertions.Count == 0, "Leading zero validation");
    Check(Key(3).Outcome == "UniqueSubject" && Key(8).Outcome == "UniqueSubject" &&
          Key(9).Outcome == "NoCurrentProjection", "Independent bulk request IDs, repeated and missing values");
    var tax = Key(3).Assertions.Single();
    Check(!tax.IsVerified && tax.ValidFrom is null && tax.ValidTo is null && tax.PeriodState == "ObservationOnly" &&
          tax.AssertionKind == "AlgorithmicFs", "FS projection and verification are separate from legal validity");
    Check(Key(4).Outcome == "ReviewOnly" &&
          Key(4).Registrations.Single() is { ReasonCode:"ActiveIcoEndConflict", WasProjectedInRun:false,
              IsCurrentlyEligibleProjection:false, LastCorroborated.WasProjectedInRun:true },
          "Current hold preserves earlier corroboration");
    Check(Key(5).Outcome == "GroupRegistrationOnly" && Key(5).GroupCount == 3 &&
          Key(5).Registrations.Count(r => r.SubjectId.HasValue) == 2 &&
          Key(5).Registrations.All(r => r.RelationKind == "GroupMember" && !r.WasProjectedInRun),
          "Multiple and unresolved VAT group registrations do not imply individual ownership");
    Check(Key(6).Outcome == "Unresolved" && Key(6).UnresolvedCount == 1, "Unresolved registration");
    Check(Key(7).Outcome == "AmbiguousAttribution" &&
          Key(7).Registrations.Single().Alternatives?.Count == 2, "All ambiguous candidate identities are returned");

    var verified = await business.ResolveIdentifiersAsync([input[2]], date, false, true, default);
    Check(verified.Results.Single() is { EligibleSubjectCount:0, AssertionCount:1, VerifiedAssertionCount:0 },
          "Verified-only scope preserves evidence counts");
    var omitted = await business.ResolveIdentifiersAsync([input[4]], date, false, false, default);
    Check(omitted.Results.Single().Outcome == "NoCurrentProjection" && !omitted.IncludesRegistrationEvidence,
          "Indexed mode advertises its registration coverage");

    var profile = await business.GetSubjectsAsync([new(1,tax.SubjectId),new(2,Guid.Empty)], date, default);
    var subject = profile.Results.First();
    Check(subject.Names.Count(n=>n.PeriodState=="Effective")==2 && subject.Names.Count(n=>n.PeriodState=="OnBoundary")==1 &&
          subject.Seats.Count(s=>s.PeriodState=="Effective")==2 && subject.Seats.Count(s=>s.PeriodState=="OnBoundary")==1 &&
          subject.Seats.Single(s=>s.AddressOrdinal==1).PostalCodes.Count==2 &&
          subject.SeatCoverage.Single().Coverage=="Covered", "Multiple names, seats, partial endpoints and postal occurrences");
    Check(subject.LegalForms.Count==1 && subject.Lifecycle.Single().PeriodState=="Effective" &&
          subject.Quality.Single().SignalKind=="LocalObservation" && !profile.Results.Last().Found,
          "Typed lifecycle, form, quality and missing subject contracts");
    Check(profile.Sources.Single(p=>p.SourceCode=="FS_DSRDP").Freshness=="Fresh", "Reads carry source coverage");

    await using var control = new SqlConnection(connection);
    await control.OpenAsync();
    using var command = control.CreateCommand();
    command.CommandText = """
        SELECT RawRecordId FROM business.FsRegistrationAtRun(2) WHERE IdentifierValue='SK5555555555';
        """;
    long historicalRaw = (long)(await command.ExecuteScalarAsync())!;
    var historical = await business.GetFsRegistrationEvidenceAsync(2,historicalRaw,default);
    var absent = await business.GetFsRegistrationEvidenceAsync(Key(7).Registrations.Single().RunId,historicalRaw,default);
    Check(historical.RunExists && historical.Registration is { WasProjectedInRun:true, IsCurrentlyEligibleProjection:null }
          && absent.RunExists && absent.Registration is null && absent.LastCorroborated is { WasProjectedInRun:true },
          "Historical registration and prior corroboration survive membership disappearance");

    command.CommandText = """
        DECLARE @result int;
        EXEC @result=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
          @LockMode='Exclusive',@LockOwner='Session',@LockTimeout=0;
        IF @result<0 THROW 51750,'Fixture could not acquire RPO lock.',1;
        """;
    await command.ExecuteNonQueryAsync();
    try
    {
        await business.ResolveIdentifiersAsync([input[0]],date,false,false,default);
        throw new Exception("Expected detection of an in-progress RPO sync");
    }
    catch (BusinessReadChangedException) { Console.WriteLine("PASS typed transient read result for RPO sync lock"); }
    await control.CloseAsync();

    await control.OpenAsync();
    command.CommandText = """
        IF DB_NAME()<>'RpoHub_Test_FS011_Business' THROW 51750,'Unexpected fixture catalog.',1;
        INSERT etl.ImportBatch(Id,SourceCode,BatchKind,SnapshotDate,Status,CompletedAtUtc,AppliedAtUtc)
          VALUES(@batch,'RPO','Daily','20261227','Completed',SYSUTCDATETIME(),SYSUTCDATETIME());
        """;
    command.Parameters.AddWithValue("@batch", Guid.NewGuid());
    await command.ExecuteNonQueryAsync();
    try
    {
        var stale = await business.ResolveIdentifiersAsync([input[2]],date,false,false,default);
        Check(stale.Sources.Single(p=>p.SourceCode=="FS_DSRDP").Freshness=="Stale" &&
              stale.Results.Single() is { Outcome:"NoCurrentProjection", AssertionCount:1 },
              "A newer RPO checkpoint keeps the assertion visible without eligible FS ownership");
    }
    finally
    {
        command.CommandText = "DELETE FROM etl.ImportBatch WHERE DB_NAME()='RpoHub_Test_FS011_Business' AND Id=@batch;";
        await command.ExecuteNonQueryAsync();
    }
}

async Task BenchmarkAsync()
{
    var keys = new Dictionary<string,List<string>>();
    await using (var sql = new SqlConnection(connection))
    {
        await sql.OpenAsync();
        foreach (var type in new[] {"ICO","TAX_ID","VAT_ID"})
        {
            using var cmd = new SqlCommand("""
                SELECT DISTINCT TOP (400) IdentifierValue FROM registry.SubjectIdentifier
                WHERE IdentifierTypeCode=@type ORDER BY IdentifierValue OPTION(MAXDOP 1);
                """, sql);
            cmd.Parameters.AddWithValue("@type",type);
            await using var rows = await cmd.ExecuteReaderAsync();
            var values = new List<string>();
            while (await rows.ReadAsync()) values.Add(rows.GetString(0));
            keys.Add(type, values);
        }
    }

    var date = new DateOnly(2026, 12, 21);
    var types = keys.Keys.ToArray();
    foreach (var (count,evidence,repeats) in new[] {(1,false,3),(100,false,3),(1000,false,3),(20,true,2),(100,true,2)})
    {
        var requests = Enumerable.Range(0,count).Select(i =>
            new BusinessIdentifierRequest(i,types[i%types.Length],keys[types[i%types.Length]][i/types.Length])).ToArray();
        for (int repeat=1; repeat<=repeats; repeat++)
        {
            var watch = Stopwatch.StartNew();
            var result = await business.ResolveIdentifiersAsync(requests,date,evidence,false,default);
            watch.Stop();
            if (result.Results.Count!=count || result.Sources.Count!=3) throw new Exception("Benchmark result did not reconcile.");
            Console.WriteLine($"inputs={count} registrationEvidence={evidence} repeat={repeat} ms={watch.Elapsed.TotalMilliseconds:F1} " +
                              $"assertions={result.Results.Sum(r=>r.AssertionCount)} registrations={result.Results.Sum(r=>r.RegistrationCount)}");
        }
    }
}

static void Check(bool success, string description)
{
    if (!success) throw new Exception(description);
    Console.WriteLine($"PASS {description}");
}
