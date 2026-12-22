using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Claims;
using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.Data.SqlClient;
using RpoHub.Application;
using RpoHub.Web;

internal static class DevelopmentKestrel
{
    private const string Prefix = "/api/business";
    private const string ReaderGroup = "BusinessDevelopmentFixtureReaders";
    private const int ManualPort = 5187;
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    public static async Task RunChecksAsync(string samplesPath)
    {
        var samples = JsonSerializer.Deserialize<Samples>(await File.ReadAllTextAsync(samplesPath), JsonOptions)
            ?? throw new InvalidOperationException("The development samples file is empty.");
        if (samples.IndexedIcos.Length < 100 || samples.IndexedIcos.Length > 1000 ||
            samples.IndexedIcos.Distinct(StringComparer.Ordinal).Count() != samples.IndexedIcos.Length ||
            samples.Evidence.Length > 5)
            throw new InvalidOperationException("Supply 100 to 1,000 distinct indexed samples and at most five optional evidence samples.");

        var readerToken = NewToken();
        var outsiderToken = NewToken();
        await using var app = await StartAsync(0, readerToken, outsiderToken);
        var address = Address(app);
        Console.WriteLine($"Development Kestrel test URL {address}");

        using var reader = Client(address, readerToken);
        using var outsider = Client(address, outsiderToken);
        using var anonymous = Client(address, null);
        anonymous.DefaultRequestHeaders.Add("X-Contract-Fixture", "reader");
        foreach (var route in new[] { $"{Prefix}/status", $"{Prefix}/openapi.json" })
        {
            using var forbidden = await outsider.GetAsync(route);
            using var unauthorized = await anonymous.GetAsync(route);
            Require(forbidden.StatusCode == HttpStatusCode.Forbidden &&
                unauthorized.StatusCode == HttpStatusCode.Unauthorized,
                "Server-issued test principals give 403 for outsider and 401 without a token");
        }

        var first = await GetAsync<BusinessReadStatus>(reader, $"{Prefix}/status");
        Require(first.Sources.Select(p => p.SourceCode).ToHashSet().SetEquals(["RPO", "FS_DSRDP", "FS_DPHS"]),
            "Status carries the RPO and two FS pins");
        foreach (var pin in first.Sources)
            Console.WriteLine($"Pin {pin.SourceCode} {pin.Freshness} rpo={pin.RpoBatchId}/{pin.RpoDate:yyyy-MM-dd} " +
                $"latestFS={pin.LatestPublicationId}/{pin.LatestListDate:yyyy-MM-dd} " +
                $"publishedFS={pin.PublishedPublicationId}/{pin.PublishedListDate:yyyy-MM-dd} " +
                $"run={pin.PublishedRunId} publishedRpo={pin.PublishedRpoBatchId}/{pin.PublishedRpoDate:yyyy-MM-dd} rules={pin.RuleVersion}");

        using var spec = JsonDocument.Parse(await reader.GetStringAsync($"{Prefix}/openapi.json"));
        Require(spec.RootElement.GetProperty("paths").EnumerateObject().Count() == 8,
            "OpenAPI exposes eight business operations");

        var exact = await GetAsync<BusinessIdentifierResolution>(reader,
            $"{Prefix}/subjects/search?identifierType=ICO&identifierValue={Uri.EscapeDataString(samples.ExactIco)}&effectiveOn={samples.EffectiveOn:yyyy-MM-dd}");
        var result = exact.Results.Single();
        Require(result.Outcome == "UniqueSubject" && result.EligibleSubjectCount == 1 && !exact.IncludesRegistrationEvidence,
            "Search returns one eligible subject using indexed assertions");
        var subjectId = result.Assertions.Where(a => a.IsEligible == true).Select(a => a.SubjectId).Distinct().Single();
        string subjectPath = $"{Prefix}/subjects/{subjectId}";
        string historicalDate = $"?effectiveOn={samples.HistoricalOn:yyyy-MM-dd}";

        var subject = await GetAsync<BusinessSubjectResponse>(reader, subjectPath + historicalDate);
        Require(subject.Subject.SubjectId == subjectId && subject.EffectiveOn == samples.HistoricalOn && subject.Subject.SourceLinks.Count > 0,
            "Subject details use the explicit historical date and preserve source identity");
        var identifiers = await GetAsync<BusinessCollection<BusinessIdentifierAssertion>>(reader,
            $"{subjectPath}/identifiers?effectiveOn={samples.EffectiveOn:yyyy-MM-dd}");
        Require(identifiers.Items.Any(a => a.IdentifierTypeCode == "ICO") &&
            identifiers.Items.Where(a => a.AssertionKind == "AlgorithmicFs").All(a => !a.IsVerified),
            "Identifier assertions preserve type and algorithmic verification state");
        var names = await GetAsync<BusinessCollection<BusinessName>>(reader, subjectPath + "/names" + historicalDate);
        Require(names.EffectiveOn == samples.HistoricalOn && names.Items.Count > 0,
            "Names return effective-date evidence");
        var addresses = await GetAsync<BusinessAddressesResponse>(reader, subjectPath + "/addresses" + historicalDate);
        Require(addresses.EffectiveOn == samples.HistoricalOn && addresses.Coverage.Count > 0,
            "Address coverage is explicit at the requested date");
        var vat = await GetAsync<BusinessSubjectVatRead>(reader, $"{subjectPath}/vat-registrations");
        Require(vat.Found && !vat.IncludesRegistrationEvidence && vat.Registrations.Count == 0,
            "VAT endpoint returns indexed assertions with detailed evidence disabled");

        var cases = new[] { new ResolveIdentifierInput(1, "ICO", samples.ExactIco),
            new ResolveIdentifierInput(2, "ICO", samples.AmbiguousIco),
            new ResolveIdentifierInput(3, "ICO", samples.MissingIco) };
        var outcomes = await ResolveAsync(reader, samples.EffectiveOn, cases);
        Require(outcomes.Results.Select(r => r.Outcome).SequenceEqual(["UniqueSubject", "MultipleSubjects", "NoCurrentProjection"]),
            "Bulk indexed lookup distinguishes exact, ambiguous and missing current assertions");

        await MeasureAsync(reader, samples, 100);
        if (samples.IndexedIcos.Length == 1000) await MeasureAsync(reader, samples, 1000);

        if (samples.Evidence.Length > 0)
        {
            var inputs = samples.Evidence.Select((item, index) =>
                new ResolveIdentifierInput(index + 1, item.IdentifierType, item.IdentifierValue)).ToArray();
            var timer = Stopwatch.StartNew();
            var evidence = await ResolveAsync(reader, samples.EffectiveOn, inputs, true);
            Console.WriteLine($"Opt-in evidence inputs={inputs.Length} elapsedMs={timer.Elapsed.TotalMilliseconds:F1}");
            Require(evidence.IncludesRegistrationEvidence, "Opt-in batch reports full evidence scope");
            foreach (var item in evidence.Results)
            {
                var expected = samples.Evidence[checked((int)item.RequestId - 1)];
                Require(item.Outcome == expected.Outcome && item.Registrations.Count > 0,
                    $"Selected registration evidence returned the expected {expected.Outcome} outcome");
                if (expected.Outcome == "GroupRegistrationOnly")
                    Require(item.Registrations.Any(r => r.RelationKind == "GroupMember" && !r.WasProjectedInRun),
                        "VAT group membership remains separate from individual ownership");
            }
        }
        else
        {
            Console.WriteLine("Opt-in registration evidence deferred for this run.");
        }

        var last = await GetAsync<BusinessReadStatus>(reader, $"{Prefix}/status");
        Require(first.Sources.SequenceEqual(last.Sources), "Source pins stayed consistent throughout the verification run");
    }

    public static async Task ServeAsync()
    {
        var readerToken = NewToken();
        await using var app = await StartAsync(ManualPort, readerToken, NewToken());
        Console.WriteLine($"Loopback demonstration {Address(app)}");
        Console.WriteLine($"One-session test bearer token {readerToken}");
        Console.WriteLine("Press Ctrl+C to stop the demonstration.");
        await app.WaitForShutdownAsync();
    }

    private static async Task<WebApplication> StartAsync(int port, string readerToken, string outsiderToken)
    {
        var text = Environment.GetEnvironmentVariable("ConnectionStrings__BusinessRead")
            ?? throw new InvalidOperationException("Set ConnectionStrings__BusinessRead for the approved development reader.");
        var expectedLogin = Environment.GetEnvironmentVariable("RPOHUB_BUSINESS_EXPECTED_LOGIN");
        if (string.IsNullOrWhiteSpace(expectedLogin))
            throw new InvalidOperationException("Set RPOHUB_BUSINESS_EXPECTED_LOGIN to the approved SQL login name.");
        var connection = new SqlConnectionStringBuilder(text);
        if (connection.InitialCatalog != "RegistersRpo2_20261220" ||
            connection.DataSource is not ("lpc:SRVHPV" or "SRVHPV"))
            throw new InvalidOperationException("The local deployment test is pinned to SRVHPV / RegistersRpo2_20261220.");

        try
        {
            await using var db = new SqlConnection(connection.ConnectionString);
            await db.OpenAsync();
            await using var command = db.CreateCommand();
            command.CommandText = await File.ReadAllTextAsync(Path.Combine(AppContext.BaseDirectory, "Verify-BusinessDevelopmentReader.sql"));
            await using var results = await command.ExecuteReaderAsync();
            if (!await results.ReadAsync() ||
                !string.Equals(results.GetString(1), expectedLogin, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The SQL session does not match the authorized runtime login.");
            string user = results.GetString(3);
            // Consume all results so any permission check or procedure failure is observed before enabling the host.
            while (await results.NextResultAsync())
                while (await results.ReadAsync()) { }
            Console.WriteLine($"PASS actual SQL runtime reader identity {expectedLogin} / {user} and least-privilege checks");
        }
        catch (SqlException error)
        {
            throw new InvalidOperationException($"Development SQL reader verification failed with SQL error {error.Number}.");
        }

        var builder = WebApplication.CreateBuilder([]);
        builder.Logging.ClearProviders();
        builder.Configuration.Sources.Clear();
        builder.WebHost.ConfigureKestrel(kestrel => kestrel.Listen(IPAddress.Loopback, port));
        builder.Configuration.AddInMemoryCollection(new Dictionary<string, string?>
        {
            ["BusinessApi:Enabled"] = "true",
            ["BusinessApi:ReaderGroup"] = ReaderGroup,
            ["ConnectionStrings:BusinessRead"] = connection.ConnectionString
        });
        builder.Services.AddBusinessApi(builder.Configuration);
        var app = builder.Build();
        app.Use(async (context, next) =>
        {
            // Credentials are generated by this fixture. A request cannot assert a user name or a role.
            string credential = context.Request.Headers.Authorization.ToString();
            string? role = credential == "Bearer " + readerToken ? ReaderGroup :
                credential == "Bearer " + outsiderToken ? "FixtureOutsiders" : null;
            if (role is not null)
                context.User = new ClaimsPrincipal(new ClaimsIdentity(
                    [new Claim(ClaimTypes.Name, "local-test-principal"), new Claim(ClaimTypes.Role, role)], "LocalVerification"));
            await next(context);
        });
        app.MapBusinessApi();
        try
        {
            await app.StartAsync();
            return app;
        }
        catch
        {
            await app.DisposeAsync();
            throw;
        }
    }

    private static async Task MeasureAsync(HttpClient client, Samples samples, int size)
    {
        var inputs = samples.IndexedIcos.Take(size).Select((ico, index) =>
            new ResolveIdentifierInput(index + 1, "ICO", ico)).ToArray();
        var times = new double[3];
        for (int i = 0; i <= times.Length; i++)
        {
            var timer = Stopwatch.StartNew();
            var result = await ResolveAsync(client, samples.EffectiveOn, inputs);
            if (result.IncludesRegistrationEvidence || result.Results.Count != size)
                throw new InvalidOperationException("Indexed timing request did not reconcile.");
            if (i > 0) times[i - 1] = timer.Elapsed.TotalMilliseconds;
        }
        Array.Sort(times);
        Console.WriteLine($"Development indexed inputs={size} warmRequests={times.Length} medianMs={times[1]:F1} maxMs={times[^1]:F1}");
    }

    private static async Task<BusinessIdentifierResolution> ResolveAsync(HttpClient client, DateOnly effectiveOn,
        ResolveIdentifierInput[] inputs, bool evidence = false)
    {
        using var response = await client.PostAsJsonAsync($"{Prefix}/subjects/resolve-identifiers",
            new ResolveIdentifiersRequest(inputs, effectiveOn.ToString("yyyy-MM-dd"), evidence));
        response.EnsureSuccessStatusCode();
        return await response.Content.ReadFromJsonAsync<BusinessIdentifierResolution>()
            ?? throw new InvalidOperationException("Bulk resolution returned no body.");
    }

    private static async Task<T> GetAsync<T>(HttpClient client, string path) =>
        await client.GetFromJsonAsync<T>(path) ?? throw new InvalidOperationException("Business read returned no body.");

    private static Uri Address(WebApplication app)
    {
        var server = app.Services.GetRequiredService<IServer>();
        var address = new Uri(server.Features.Get<IServerAddressesFeature>()!.Addresses.Single());
        if (!IPAddress.TryParse(address.Host, out var host) || !IPAddress.Loopback.Equals(host))
            throw new InvalidOperationException("The verification host must bind only to IPv4 loopback.");
        return address;
    }

    private static HttpClient Client(Uri address, string? token)
    {
        var client = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = address };
        if (token is not null) client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return client;
    }

    private static string NewToken() => Convert.ToHexString(RandomNumberGenerator.GetBytes(32));

    private static void Require(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException(description);
        Console.WriteLine($"PASS {description}");
    }

    private sealed record Samples(DateOnly EffectiveOn, DateOnly HistoricalOn, string ExactIco, string AmbiguousIco,
        string MissingIco, string[] IndexedIcos, EvidenceSample[] Evidence);
    private sealed record EvidenceSample(string IdentifierType, string IdentifierValue, string Outcome);
}
