using Microsoft.Extensions.Options;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using RpoHub.Application;

namespace RpoHub.Infrastructure;

public static class ServiceCollectionExtensions
{
    public static IServiceCollection AddRpoHubInfrastructure(this IServiceCollection services, IConfiguration configuration, LocalRpoArchive? archive = null)
    {
        services.Configure<RpoOptions>(configuration.GetSection(RpoOptions.SectionName));
        services.AddHttpClient<IRpoApiClient, RpoApiClient>((provider, client) =>
            client.BaseAddress = provider.GetRequiredService<IOptions<RpoOptions>>().Value.ApiBaseUrl);
        var payload = services.AddHttpClient("RpoPayload", client => client.Timeout = Timeout.InfiniteTimeSpan);
        if (archive is null)
            services.AddHttpClient<IRpoExportCatalog, RpoExportCatalog>((provider, client) =>
                client.BaseAddress = provider.GetRequiredService<IOptions<RpoOptions>>().Value.ExportBaseUrl);
        else
        {
            services.AddSingleton<IRpoExportCatalog>(archive);
            payload.ConfigurePrimaryHttpMessageHandler(() => new LocalRpoArchive.Handler(archive));
        }

        var connectionString = configuration.GetConnectionString("Registers")
            ?? throw new InvalidOperationException("ConnectionStrings:Registers is required.");
        services.AddSingleton<IImportStateStore>(_ => new SqlImportStateStore(connectionString));
        services.AddHttpClient("FsSnapshot", client => client.Timeout = TimeSpan.FromMinutes(5));
        services.AddTransient(provider => new FsSnapshotImporter(
            provider.GetRequiredService<IHttpClientFactory>().CreateClient("FsSnapshot"), connectionString));
        services.AddSingleton<IRawRecordStore>(_ => new SqlRawRecordStore(connectionString));
        services.AddSingleton<IRpoCoreNormalizer>(_ => new SqlRpoCoreNormalizer(connectionString));
        services.AddSingleton<IRpoLegalLifecycleNormalizer>(_ => new SqlRpoLegalLifecycleNormalizer(connectionString));
        services.AddTransient<DiscoverRpoUpdates>();
        services.AddTransient<GetRpoInitializationPreview>();
        services.AddTransient<StartRpoInitialization>();
        services.AddTransient<IInitializationFileImporter>(provider =>
            new RpoInitializationFileImporter(
                provider.GetRequiredService<IHttpClientFactory>().CreateClient("RpoPayload"),
                connectionString,
                provider.GetRequiredService<Microsoft.Extensions.Logging.ILogger<RpoInitializationFileImporter>>()));
        services.AddTransient(provider => ActivatorUtilities.CreateInstance<RpoSynchronization>(
            provider, connectionString, provider.GetRequiredService<IOptions<RpoOptions>>().Value.NormalizationBatchSize));
        return services;
    }
}
