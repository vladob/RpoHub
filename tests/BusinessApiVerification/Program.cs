using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Http.Json;
using System.Security.Claims;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using RpoHub.Application;
using RpoHub.Infrastructure;
using RpoHub.Web;

CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
if (args is ["--development", var samplesPath])
{
    await DevelopmentKestrel.RunChecksAsync(samplesPath);
    return;
}
if (args is ["--serve-development"])
{
    await DevelopmentKestrel.ServeAsync();
    return;
}
if (args is not ([] or ["--sql"]))
    throw new ArgumentException("Expected no arguments, --sql, --development <samples.json>, or --serve-development.");
if (args is ["--sql"])
{
    var connection = $"Server=lpc:{Environment.MachineName};Database=RpoHub_Test_FS011_Business;Integrated Security=True;Encrypt=Optional;";
    await using var sqlHost = await CreateHostAsync(true, new SqlBusinessRegistryReader(connection));
    using var sql = Client(sqlHost, "reader");
    var health = await sql.GetFromJsonAsync<BusinessReadStatus>("api/business/status");
    Check(health!.Sources.Count == 3, "SQL adapter exposes three source pins through HTTP");
    var group = await sql.GetFromJsonAsync<BusinessIdentifierResolution>(
        "api/business/subjects/search?identifierType=VAT_ID&identifierValue=SK9876543210&includeRegistrationEvidence=true&effectiveOn=2026-12-26");
    Check(group!.Results.Single() is { Outcome: "GroupRegistrationOnly", GroupCount: 3 }, "Real SQL group outcome through HTTP");
    var resolved = await sql.GetFromJsonAsync<BusinessIdentifierResolution>(
        "api/business/subjects/search?identifierType=TAX_ID&identifierValue=0062345678");
    var id = resolved!.Results.Single().Assertions.Single().SubjectId;
    var vats = await sql.GetFromJsonAsync<BusinessSubjectVatRead>($"api/business/subjects/{id}/vat-registrations?includeRegistrationEvidence=true");
    Check(vats!.Found && vats.Registrations.Any(r => r.RelationKind == "GroupMember" && !r.WasProjectedInRun),
        "Subject VAT endpoint reads the group relationship without ownership");
    var addresses = await sql.GetFromJsonAsync<BusinessAddressesResponse>($"api/business/subjects/{id}/addresses?effectiveOn=2026-12-26");
    Check(addresses!.Items.Count == 3 && addresses.Items.Any(a => a.PeriodState == "OnBoundary"),
        "SQL effective address boundaries through HTTP");
    var requests = Enumerable.Range(1,100).Select(i => new ResolveIdentifierInput(i, "TAX_ID", i%2==0 ? "0062345678" : "0022345678")).ToArray();
    await MeasureAsync(sql, requests, 5, "isolated-sql");
    return;
}

var fixture = new ContractFixture();
await using (var disabled = await CreateHostAsync(false, fixture))
{
    using var absent = Client(disabled, "reader");
    Check((await absent.GetAsync("api/business/status")).StatusCode == HttpStatusCode.NotFound,
        "Business routes are absent when disabled");
}
await using var app = await CreateHostAsync(true, fixture);
using var user = Client(app, "reader");
using var anonymous = Client(app, null);
using var outsider = Client(app, "outsider");
anonymous.DefaultRequestHeaders.Add("X-Remote-User", "reader");
Check((await anonymous.GetAsync("api/business/status")).StatusCode == HttpStatusCode.Unauthorized &&
      (await outsider.GetAsync("api/business/status")).StatusCode == HttpStatusCode.Forbidden &&
      (await anonymous.GetAsync("legacy-fixture")).StatusCode == HttpStatusCode.OK, "Authentication and group gate are scoped to business routes");

using (var response = await user.GetAsync("api/business/status"))
{
    var status = await response.Content.ReadFromJsonAsync<BusinessReadStatus>();
    Check(response.IsSuccessStatusCode && response.Headers.CacheControl?.NoStore == true &&
          status!.Sources.Any(p => p.SourceCode=="FS_DPHS" && p.Freshness=="Stale"), "Status exposes freshness and disables caching");
}

string subject = $"api/business/subjects/{ContractFixture.SubjectId}";
var details = await user.GetFromJsonAsync<BusinessSubjectResponse>(subject);
var identifiers = await user.GetFromJsonAsync<BusinessCollection<BusinessIdentifierAssertion>>(subject + "/identifiers");
var names = await user.GetFromJsonAsync<BusinessCollection<BusinessName>>(subject + "/names?effectiveOn=2026-12-20");
var addressesResponse = await user.GetFromJsonAsync<BusinessAddressesResponse>(subject + "/addresses");
Check(details!.EffectiveOn == new DateOnly(2026,12,26) && !identifiers!.Items.Single().IsVerified &&
      names!.EffectiveOn == new DateOnly(2026,12,20) && names.Items.Single().PeriodState == "OnBoundary" &&
      addressesResponse!.Coverage.Single().Coverage == "PointerMismatch",
      "Subject endpoints preserve dates, verification, plural fields and coverage");
Check(await ProblemAsync(user, subject + "/names?effectiveOn=2026-13-01", HttpStatusCode.BadRequest) &&
      await ProblemAsync(user, "api/business/subjects/not-a-guid", HttpStatusCode.BadRequest) &&
      await ProblemAsync(user, subject + "/vat-registrations?includeRegistrationEvidence=not-bool", HttpStatusCode.BadRequest) &&
      await ProblemAsync(user, "api/business/subjects/00000000-0000-0000-0000-000000000001", HttpStatusCode.NotFound),
      "Date and subject validation return safe problem details");

var search = await user.GetFromJsonAsync<BusinessIdentifierResolution>(
    "api/business/subjects/search?identifierType=ICO&identifierValue=00000001");
var vatDefault = await user.GetFromJsonAsync<BusinessSubjectVatRead>(subject + "/vat-registrations");
var vatEvidence = await user.GetFromJsonAsync<BusinessSubjectVatRead>(subject + "/vat-registrations?includeRegistrationEvidence=true");
Check(search!.Results.Single().Outcome == "MultipleSubjects" && !search.IncludesRegistrationEvidence &&
      !vatDefault!.IncludesRegistrationEvidence && vatDefault.Registrations.Count == 0 &&
      vatEvidence!.Registrations.Single().RelationKind == "GroupMember" && !vatEvidence.Registrations.Single().WasProjectedInRun,
      "Search keeps ambiguity and VAT evidence requires opt-in");

var inputs = new[] {new ResolveIdentifierInput(1,"ICO","00000001"),new ResolveIdentifierInput(2,"ICO","1")};
using (var response = await user.PostAsJsonAsync("api/business/subjects/resolve-identifiers",
    new ResolveIdentifiersRequest(inputs,"2026-12-21",true,true)))
{
    var read = await response.Content.ReadFromJsonAsync<BusinessIdentifierResolution>();
    Check(response.IsSuccessStatusCode && read!.IncludesRegistrationEvidence && read.VerifiedOnly &&
          read.Results.Count == 2 && read.Results.Last().Outcome == "InvalidInput" &&
          read.EffectiveOn == new DateOnly(2026,12,21), "Batch preserves per-input outcomes and forwards explicit read options");
}

const string batch = "api/business/subjects/resolve-identifiers";
using (var duplicate = await user.PostAsJsonAsync(batch, new ResolveIdentifiersRequest([inputs[0],inputs[0]],null)))
using (var tooMany = await user.PostAsJsonAsync(batch, new ResolveIdentifiersRequest(
    Enumerable.Range(1,101).Select(i => new ResolveIdentifierInput(i,"ICO","00000001")).ToArray(),null,true)))
using (var malformed = await user.PostAsync(batch, new StringContent("{", Encoding.UTF8, "application/json")))
using (var wrongMedia = await user.PostAsync(batch, new StringContent("test")))
using (var tooLarge = await user.PostAsync(batch, new StringContent(new string(' ',256*1024+1),Encoding.UTF8,"application/json")))
Check(duplicate.StatusCode == HttpStatusCode.BadRequest && tooMany.StatusCode == HttpStatusCode.BadRequest &&
      malformed.StatusCode == HttpStatusCode.BadRequest && wrongMedia.StatusCode == HttpStatusCode.UnsupportedMediaType &&
      tooLarge.StatusCode == HttpStatusCode.RequestEntityTooLarge, "Duplicate IDs, evidence limits, malformed bodies, media type and body size");
using (var request = new HttpRequestMessage(HttpMethod.Post,batch)
{
    Content = new StringContent(new string(' ',256*1024+1),Encoding.UTF8,"application/json")
})
{
    request.Headers.TransferEncodingChunked = true;
    using var reply = await user.SendAsync(request);
    Check(reply.StatusCode == HttpStatusCode.RequestEntityTooLarge, "Chunked input is bounded");
}

string searchBase = "api/business/subjects/search?identifierType=ICO&identifierValue=";
Check(await ProblemAsync(user, searchBase+"busy", HttpStatusCode.ServiceUnavailable) &&
      await ProblemAsync(user, searchBase+"size", HttpStatusCode.UnprocessableEntity),
      "Source change and result bound have distinct HTTP errors");
using (var cancel = new CancellationTokenSource())
{
    var pending = user.GetAsync(searchBase+"cancel", cancel.Token);
    await fixture.ReadStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
    cancel.Cancel();
    try { await pending; }
    catch (OperationCanceledException) { }
    await fixture.ReadCanceled.Task.WaitAsync(TimeSpan.FromSeconds(5));
    Console.WriteLine("PASS RequestAborted reaches the business reader");
}

string openApi = await user.GetStringAsync("api/business/openapi.json");
var evidencePath = Environment.GetEnvironmentVariable("RPOHUB_BUSINESS_OPENAPI_EVIDENCE");
if (!string.IsNullOrEmpty(evidencePath)) await File.WriteAllTextAsync(evidencePath, openApi);
using (var doc = JsonDocument.Parse(openApi))
{
    var paths = doc.RootElement.GetProperty("paths");
    Check(paths.EnumerateObject().Count()==8 &&
          paths.GetProperty("/api/business/subjects/resolve-identifiers").TryGetProperty("post",out _) &&
          doc.RootElement.GetProperty("components").GetProperty("schemas").TryGetProperty("BusinessSubjectVatRead",out _),
          "Generated OpenAPI covers all eight paths and typed responses");
}
var batchPerformance = Enumerable.Range(1,100).Select(i => new ResolveIdentifierInput(i,"ICO","00000001")).ToArray();
await MeasureAsync(user, batchPerformance, 20, "loopback-fixture");

static async Task<WebApplication> CreateHostAsync(bool enabled, IBusinessRegistryReader reader)
{
    var builder = WebApplication.CreateBuilder([]);
    builder.Logging.ClearProviders();
    builder.WebHost.UseUrls("http://127.0.0.1:0");
    builder.Configuration.AddInMemoryCollection(new Dictionary<string,string?>
    {
        ["BusinessApi:Enabled"]=enabled.ToString(),["BusinessApi:ReaderGroup"]="ContractReaders",
        ["ConnectionStrings:BusinessRead"]="Server=localhost;Database=RpoHub_Test_FS011_Business;Integrated Security=true"
    });
    builder.Services.AddBusinessApi(builder.Configuration);
    builder.Services.AddSingleton(reader);
    var app = builder.Build();
    // This identity injection is local to the test host. The deployed Web application has no header-based authentication.
    app.Use(async (context,next) =>
    {
        string role = context.Request.Headers["X-Contract-Fixture"].ToString();
        if (role != "")
            context.User = new ClaimsPrincipal(new ClaimsIdentity(
                [new Claim(ClaimTypes.Name,"fixture"),new Claim(ClaimTypes.Role,role == "reader" ? "ContractReaders" : "Other")],"Fixture"));
        await next(context);
    });
    app.MapGet("/legacy-fixture", () => Results.Ok());
    app.MapBusinessApi();
    await app.StartAsync();
    return app;
}

static HttpClient Client(WebApplication app,string? role)
{
    var addresses = app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()!;
    var result = new HttpClient { BaseAddress = new Uri(addresses.Addresses.Single()) };
    if (role is not null) result.DefaultRequestHeaders.Add("X-Contract-Fixture",role);
    return result;
}

static async Task<bool> ProblemAsync(HttpClient client,string path,HttpStatusCode code)
{
    using var reply = await client.GetAsync(path);
    return reply.StatusCode == code && reply.Content.Headers.ContentType?.MediaType == "application/problem+json";
}

static async Task MeasureAsync(HttpClient client, ResolveIdentifierInput[] inputs, int repeats, string label)
{
    var samples = new List<double>();
    for (int i=0; i<=repeats; i++)
    {
        var time=Stopwatch.StartNew();
        using var response = await client.PostAsJsonAsync("api/business/subjects/resolve-identifiers",
            new ResolveIdentifiersRequest(inputs,"2026-12-26"));
        var result = await response.Content.ReadFromJsonAsync<BusinessIdentifierResolution>();
        response.EnsureSuccessStatusCode();
        if (result!.Results.Count != inputs.Length) throw new Exception("Performance response did not reconcile.");
        if (i>0) samples.Add(time.Elapsed.TotalMilliseconds);
    }
    samples.Sort();
    Console.WriteLine($"{label} requests={repeats} identifiersPerRequest={inputs.Length} warmMedianMs={samples[samples.Count/2]:F1} maxMs={samples[^1]:F1}");
}

static void Check(bool success, string description)
{
    if (!success) throw new Exception(description);
    Console.WriteLine("PASS " + description);
}
