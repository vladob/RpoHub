using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text.RegularExpressions;
using RpoHub.Application;

namespace RpoHub.Infrastructure;

// The acquisition inventory is a fixed, unquoted CSV. Keep the official URI
// in ETL metadata, but never fall back to the network for a missing local file.
public sealed class LocalRpoArchive : IRpoExportCatalog
{
    private readonly Dictionary<Uri, (RemoteFile File, string Path, string Hash)> entries = new();

    public LocalRpoArchive(string directory)
    {
        var lines = File.ReadLines(Path.Combine(directory, "inventory.csv"));
        if (lines.FirstOrDefault() != "key,bytes,sha256,etag,last_modified_utc,verified_utc,source_url")
            throw new InvalidDataException("Unexpected inventory header.");

        foreach (var line in lines.Skip(1))
        {
            var fields = line.Split(',');
            if (fields.Length != 7 || !Regex.IsMatch(fields[0],
                    @"^(batch-init/init_[0-9-]+_(list\.txt|[0-9]{3}\.json\.gz)|batch-daily/actual_[0-9-]+\.json\.gz)$"))
                throw new InvalidDataException("Unexpected inventory entry.");
            var uri = new Uri(fields[6]);
            if (uri.Scheme != "https" || !uri.AbsolutePath.EndsWith("/" + fields[0], StringComparison.Ordinal))
                throw new InvalidDataException($"Invalid inventory URL for {fields[0]}.");
            var file = new RemoteFile(fields[0], uri, long.Parse(fields[1], CultureInfo.InvariantCulture),
                DateTimeOffset.Parse(fields[4], CultureInfo.InvariantCulture), $"\"{fields[3]}\"");
            entries.Add(uri, (file, Path.Combine(directory, file.Key), fields[2]));
        }
    }

    private Task<IReadOnlyList<RemoteFile>> ListAsync(string prefix) =>
        Task.FromResult<IReadOnlyList<RemoteFile>>(entries.Values.Select(e => e.File)
            .Where(f => f.Key.StartsWith(prefix, StringComparison.Ordinal)).ToArray());

    public Task<IReadOnlyList<RemoteFile>> ListInitializationFilesAsync(CancellationToken ct) => ListAsync("batch-init/");
    public Task<IReadOnlyList<RemoteFile>> ListDailyFilesAsync(CancellationToken ct) => ListAsync("batch-daily/");

    public async Task<IReadOnlyList<string>> ReadManifestAsync(RemoteFile manifest, CancellationToken ct)
    {
        using var content = await OpenAsync(manifest.DownloadUri, ct);
        return (await content.ReadAsStringAsync(ct))
            .Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
    }

    private async Task<HttpContent> OpenAsync(Uri uri, CancellationToken ct)
    {
        var (file, path, hash) = entries[uri];
        var stream = File.OpenRead(path);
        try
        {
            if (stream.Length != file.Size ||
                !Convert.ToHexString(await SHA256.HashDataAsync(stream, ct)).Equals(hash, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException($"Inventory mismatch for {file.Key}.");
            stream.Position = 0;
            return new StreamContent(stream);
        }
        catch
        {
            await stream.DisposeAsync();
            throw;
        }
    }

    internal sealed class Handler(LocalRpoArchive archive) : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            var uri = request.RequestUri!;
            var content = await archive.OpenAsync(uri, ct);
            var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = content };
            response.Headers.ETag = EntityTagHeaderValue.Parse(archive.entries[uri].File.ETag!);
            return response;
        }
    }
}
