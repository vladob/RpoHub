using Microsoft.AspNetCore.Authorization;
using Microsoft.Data.SqlClient;
using Microsoft.OpenApi.Models;
using RpoHub.Application;
using RpoHub.Infrastructure;

namespace RpoHub.Web;

public static partial class BusinessApi
{
    private const string Prefix = "/api/business";
    private const string Policy = "RpoHubBusinessReaders";
    private const string Document = "business";

    public static IServiceCollection AddBusinessApi(this IServiceCollection services, IConfiguration configuration)
    {
        if (!configuration.GetValue<bool>("BusinessApi:Enabled")) return services;

        string? group = configuration["BusinessApi:ReaderGroup"];
        string? connection = configuration.GetConnectionString("BusinessRead");
        if (string.IsNullOrWhiteSpace(group) || string.IsNullOrWhiteSpace(connection))
            throw new InvalidOperationException("BusinessApi requires a ReaderGroup and a dedicated BusinessRead connection.");
        if (string.Equals(connection, configuration.GetConnectionString("Registers"), StringComparison.Ordinal))
            throw new InvalidOperationException("BusinessRead must be configured separately from the legacy Registers connection.");

        services.AddSingleton<IBusinessRegistryReader>(_ => new SqlBusinessRegistryReader(connection));
        services.AddAuthorizationBuilder().AddPolicy(Policy, policy => policy.RequireAuthenticatedUser().RequireRole(group));
        services.AddEndpointsApiExplorer();
        services.AddSwaggerGen(options =>
        {
            options.SwaggerDoc(Document, new OpenApiInfo
            {
                Title = "RpoHub business read API", Version = "v1",
                Description = "Read-only registry semantics with explicit source pins, uncertainty and evidence scope."
            });
            options.MapType<DateOnly>(() => new OpenApiSchema { Type = "string", Format = "date" });
            options.DocInclusionPredicate((name, description) => name == Document && description.GroupName == Document);
            options.CustomSchemaIds(type => type.Name.Replace("`1", "") +
                (type.IsGenericType ? string.Concat(type.GetGenericArguments().Select(t => t.Name)) : ""));
            options.AddSecurityDefinition("windows", new OpenApiSecurityScheme
            {
                Type = SecuritySchemeType.Http, Scheme = "negotiate",
                Description = "IIS Windows authentication and membership in the approved business reader group."
            });
            options.AddSecurityRequirement(new OpenApiSecurityRequirement
            {
                [new OpenApiSecurityScheme { Reference = new OpenApiReference { Id = "windows", Type = ReferenceType.SecurityScheme } }] = []
            });
        });
        return services;
    }

    public static void MapBusinessApi(this WebApplication app)
    {
        if (!app.Configuration.GetValue<bool>("BusinessApi:Enabled")) return;

        // IIS populates the principal. This middleware scopes access to the new route prefix.
        // It runs before business request binding and uses no caller-supplied identity headers.
        app.UseWhen(context => context.Request.Path.StartsWithSegments(Prefix), branch =>
        {
            branch.Use(async (context, next) =>
            {
                context.Response.Headers.CacheControl = "no-store";
                if (context.User.Identity?.IsAuthenticated != true)
                {
                    await Results.Problem(statusCode: StatusCodes.Status401Unauthorized,
                        title: "Windows authentication required").ExecuteAsync(context);
                    return;
                }
                var authorization = context.RequestServices.GetRequiredService<IAuthorizationService>();
                if (!(await authorization.AuthorizeAsync(context.User, Policy)).Succeeded)
                {
                    await Results.Problem(statusCode: StatusCodes.Status403Forbidden,
                        title: "Business reader access required").ExecuteAsync(context);
                    return;
                }

                try
                {
                    await next(context);
                    if (!context.Response.HasStarted && context.Response.StatusCode == StatusCodes.Status400BadRequest)
                        await Results.Problem(statusCode: StatusCodes.Status400BadRequest,
                            title: "Request parameters or body are invalid").ExecuteAsync(context);
                }
                catch (BusinessRequestException error) when (!context.Response.HasStarted)
                {
                    await Results.Problem(statusCode: error.Status, title: error.Message).ExecuteAsync(context);
                }
                catch (BadHttpRequestException error) when (!context.Response.HasStarted)
                {
                    string title = error.StatusCode == StatusCodes.Status413PayloadTooLarge
                        ? "Request body exceeds the allowed size" : "Request parameters or body are invalid";
                    await Results.Problem(statusCode: error.StatusCode, title: title).ExecuteAsync(context);
                }
                catch (BusinessReadLimitException) when (!context.Response.HasStarted)
                {
                    await Results.Problem(statusCode: StatusCodes.Status422UnprocessableEntity,
                        title: "Result exceeds the supported scope. Submit fewer identifiers or omit registration evidence.")
                        .ExecuteAsync(context);
                }
                catch (BusinessReadChangedException) when (!context.Response.HasStarted)
                {
                    await Results.Problem(statusCode: StatusCodes.Status503ServiceUnavailable,
                        title: "Source evidence is changing. Retry after the applied checkpoint is ready.")
                        .ExecuteAsync(context);
                }
                catch (SqlException error) when (!context.Response.HasStarted && !context.RequestAborted.IsCancellationRequested)
                {
                    app.Logger.LogWarning("Business read database request failed with SQL error {Number}.", error.Number);
                    await Results.Problem(statusCode: StatusCodes.Status503ServiceUnavailable,
                        title: "Business read storage is unavailable or has not been installed.").ExecuteAsync(context);
                }
                catch (Exception error) when (!context.Response.HasStarted && !context.RequestAborted.IsCancellationRequested)
                {
                    app.Logger.LogError("Business read failed with {ErrorType}.", error.GetType().Name);
                    await Results.Problem(statusCode: StatusCodes.Status500InternalServerError,
                        title: "Business read failed.").ExecuteAsync(context);
                }
            });
        });

        var routes = app.MapGroup(Prefix).WithGroupName(Document);
        routes.MapGet("/openapi.json", (Swashbuckle.AspNetCore.Swagger.ISwaggerProvider provider) =>
        {
            var output = new StringWriter();
            var writer = new Microsoft.OpenApi.Writers.OpenApiJsonWriter(output);
            provider.GetSwagger(Document).SerializeAsV3(writer);
            writer.Flush();
            return Results.Text(output.ToString(), "application/json");
        }).ExcludeFromDescription();

        Describe<BusinessReadStatus>(routes.MapGet("/status",
            (IBusinessRegistryReader reader, CancellationToken token) => reader.GetStatusAsync(token)),
            "BusinessStatus", "Read the RPO and FS source pins, coverage and freshness.");
        Describe<BusinessIdentifierResolution>(routes.MapGet("/subjects/search", SearchAsync),
            "SearchBusinessSubjects", "Resolve one exact typed identifier and include ambiguity in the result.");
        Describe<BusinessIdentifierResolution>(routes.MapPost("/subjects/resolve-identifiers", ResolveAsync)
            .Accepts<ResolveIdentifiersRequest>("application/json")
            .ProducesProblem(StatusCodes.Status413PayloadTooLarge)
            .ProducesProblem(StatusCodes.Status415UnsupportedMediaType),
            "ResolveBusinessIdentifiers", "Resolve a batch of exact identifiers. Registration evidence is opt-in.");
        Describe<BusinessSubjectResponse>(routes.MapGet("/subjects/{subjectId}", GetSubjectAsync),
            "GetBusinessSubject", "Read the subject and its effective-date facts.", subjectLookup: true);
        Describe<BusinessCollection<BusinessIdentifierAssertion>>(routes.MapGet("/subjects/{subjectId}/identifiers", GetIdentifiersAsync),
            "GetBusinessIdentifiers", "Read identifier assertions and their provenance.", subjectLookup: true);
        Describe<BusinessCollection<BusinessName>>(routes.MapGet("/subjects/{subjectId}/names", GetNamesAsync),
            "GetBusinessNames", "Read the names and relevant boundaries on an effective date.", subjectLookup: true);
        Describe<BusinessAddressesResponse>(routes.MapGet("/subjects/{subjectId}/addresses", GetAddressesAsync),
            "GetBusinessAddresses", "Read the registered seats, postal occurrences and coverage.", subjectLookup: true);
        Describe<BusinessSubjectVatRead>(routes.MapGet("/subjects/{subjectId}/vat-registrations", GetVatAsync),
            "GetBusinessVatRegistrations", "Read current VAT assertions. Detailed registration evidence is opt-in.", subjectLookup: true);
    }

    private static void Describe<T>(RouteHandlerBuilder handler, string operation, string description, bool subjectLookup = false)
    {
        handler.WithName(operation).WithSummary(description)
            .Produces<T>().ProducesProblem(StatusCodes.Status400BadRequest)
            .ProducesProblem(StatusCodes.Status401Unauthorized).ProducesProblem(StatusCodes.Status403Forbidden)
            .ProducesProblem(StatusCodes.Status422UnprocessableEntity).ProducesProblem(StatusCodes.Status503ServiceUnavailable)
            .ProducesProblem(StatusCodes.Status500InternalServerError);
        if (subjectLookup) handler.ProducesProblem(StatusCodes.Status404NotFound);
    }
}
