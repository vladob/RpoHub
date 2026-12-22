using System.Buffers;
using System.Globalization;
using System.Text.Json;
using RpoHub.Application;

namespace RpoHub.Web;

public sealed record BusinessSubjectResponse(DateOnly EffectiveOn, IReadOnlyList<BusinessSourcePin> Sources,
    BusinessSubjectResult Subject);
public sealed record BusinessCollection<T>(Guid SubjectId, DateOnly EffectiveOn, IReadOnlyList<BusinessSourcePin> Sources,
    IReadOnlyList<T> Items);
public sealed record BusinessAddressesResponse(Guid SubjectId, DateOnly EffectiveOn, IReadOnlyList<BusinessSourcePin> Sources,
    IReadOnlyList<BusinessSeat> Items, IReadOnlyList<BusinessSeatCoverage> Coverage);
public sealed record ResolveIdentifierInput(long? RequestId, string? IdentifierTypeCode, string? IdentifierValue);
public sealed record ResolveIdentifiersRequest(IReadOnlyList<ResolveIdentifierInput?>? Inputs, string? EffectiveOn,
    bool IncludeRegistrationEvidence = false, bool VerifiedOnly = false);

public static partial class BusinessApi
{
    private const int MaxBodyBytes = 256 * 1024;
    private static readonly JsonSerializerOptions RequestJson = new(JsonSerializerDefaults.Web);

    private static async Task<IResult> SearchAsync(string? identifierType, string? identifierValue, string? effectiveOn,
        bool? includeRegistrationEvidence, bool? verifiedOnly, IBusinessRegistryReader reader, CancellationToken token)
    {
        ValidateIdentifier(identifierType, identifierValue);
        var date = await EffectiveDateAsync(effectiveOn, reader, token);
        return Results.Ok(await reader.ResolveIdentifiersAsync(
            [new(1, identifierType!, identifierValue!)], date, includeRegistrationEvidence ?? false, verifiedOnly ?? false, token));
    }

    private static async Task<IResult> ResolveAsync(HttpRequest request, IBusinessRegistryReader reader, CancellationToken token)
    {
        if (!request.HasJsonContentType())
            throw new BusinessRequestException(StatusCodes.Status415UnsupportedMediaType, "Use a JSON request body.");
        if (request.ContentLength > MaxBodyBytes)
            throw new BusinessRequestException(StatusCodes.Status413PayloadTooLarge, "Request body exceeds 256 KiB.");

        byte[] buffer = ArrayPool<byte>.Shared.Rent(MaxBodyBytes + 1);
        ResolveIdentifiersRequest? payload;
        try
        {
            // Limit both requests with Content-Length and streamed requests before JSON deserialization.
            int bytes = await request.Body.ReadAtLeastAsync(
                buffer.AsMemory(0, MaxBodyBytes + 1), MaxBodyBytes + 1, false, token);
            if (bytes > MaxBodyBytes)
                throw new BusinessRequestException(StatusCodes.Status413PayloadTooLarge, "Request body exceeds 256 KiB.");
            payload = JsonSerializer.Deserialize<ResolveIdentifiersRequest>(buffer.AsSpan(0, bytes), RequestJson);
        }
        catch (JsonException)
        {
            throw new BusinessRequestException(StatusCodes.Status400BadRequest, "Request body must match the identifier batch contract.");
        }
        finally { ArrayPool<byte>.Shared.Return(buffer, clearArray: true); }

        if (payload?.Inputs is not { Count: > 0 } inputs)
            throw new BusinessRequestException(StatusCodes.Status400BadRequest, "Provide at least one identifier request.");
        int limit = payload.IncludeRegistrationEvidence ? 100 : 1000;
        if (inputs.Count > limit)
            throw new BusinessRequestException(StatusCodes.Status400BadRequest, $"At most {limit} requests are allowed in this mode.");

        var keys = new HashSet<long>();
        var requests = new List<BusinessIdentifierRequest>(inputs.Count);
        foreach (var input in inputs)
        {
            if (input?.RequestId is not long id || !keys.Add(id))
                throw new BusinessRequestException(StatusCodes.Status400BadRequest, "Each input requires a distinct requestId.");
            ValidateIdentifier(input.IdentifierTypeCode, input.IdentifierValue);
            requests.Add(new(id, input.IdentifierTypeCode!, input.IdentifierValue!));
        }

        var date = await EffectiveDateAsync(payload.EffectiveOn, reader, token);
        return Results.Ok(await reader.ResolveIdentifiersAsync(
            requests, date, payload.IncludeRegistrationEvidence, payload.VerifiedOnly, token));
    }

    private static async Task<IResult> GetSubjectAsync(string subjectId, string? effectiveOn,
        IBusinessRegistryReader reader, CancellationToken token)
    {
        var (subject, result) = await ReadSubjectAsync(subjectId, effectiveOn, reader, token);
        return Results.Ok(new BusinessSubjectResponse(result.EffectiveOn, result.Sources, subject));
    }

    private static async Task<IResult> GetIdentifiersAsync(string subjectId, string? effectiveOn,
        IBusinessRegistryReader reader, CancellationToken token)
    {
        var (subject, result) = await ReadSubjectAsync(subjectId, effectiveOn, reader, token);
        return Results.Ok(new BusinessCollection<BusinessIdentifierAssertion>(subject.SubjectId, result.EffectiveOn,
            result.Sources, subject.Identifiers));
    }

    private static async Task<IResult> GetNamesAsync(string subjectId, string? effectiveOn,
        IBusinessRegistryReader reader, CancellationToken token)
    {
        var (subject, result) = await ReadSubjectAsync(subjectId, effectiveOn, reader, token);
        return Results.Ok(new BusinessCollection<BusinessName>(subject.SubjectId, result.EffectiveOn, result.Sources, subject.Names));
    }

    private static async Task<IResult> GetAddressesAsync(string subjectId, string? effectiveOn,
        IBusinessRegistryReader reader, CancellationToken token)
    {
        var (subject, result) = await ReadSubjectAsync(subjectId, effectiveOn, reader, token);
        return Results.Ok(new BusinessAddressesResponse(subject.SubjectId, result.EffectiveOn,
            result.Sources, subject.Seats, subject.SeatCoverage));
    }

    private static async Task<IResult> GetVatAsync(string subjectId, bool? includeRegistrationEvidence,
        IBusinessRegistryReader reader, CancellationToken token)
    {
        var result = await reader.GetSubjectVatRegistrationsAsync(SubjectId(subjectId), includeRegistrationEvidence ?? false, token);
        return result.Found ? Results.Ok(result) : Results.Problem(statusCode: StatusCodes.Status404NotFound, title: "Subject not found.");
    }

    private static async Task<(BusinessSubjectResult Subject, BusinessSubjectRead Result)> ReadSubjectAsync(
        string subjectId, string? effectiveOn, IBusinessRegistryReader reader, CancellationToken token)
    {
        var id = SubjectId(subjectId);
        var date = await EffectiveDateAsync(effectiveOn, reader, token);
        var result = await reader.GetSubjectsAsync([new(1, id)], date, token);
        var subject = result.Results.Single();
        if (!subject.Found)
            throw new BusinessRequestException(StatusCodes.Status404NotFound, "Subject not found.");
        return (subject, result);
    }

    private static Guid SubjectId(string value)
        => Guid.TryParseExact(value, "D", out var id) ? id
            : throw new BusinessRequestException(StatusCodes.Status400BadRequest, "subjectId must be a GUID.");

    private static async ValueTask<DateOnly> EffectiveDateAsync(
        string? value, IBusinessRegistryReader reader, CancellationToken token)
    {
        if (value is not null)
        {
            if (DateOnly.TryParseExact(value, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var day))
                return day;
            throw new BusinessRequestException(StatusCodes.Status400BadRequest, "effectiveOn must be a date in YYYY-MM-DD format.");
        }

        var status = await reader.GetStatusAsync(token);
        return status.Sources.SingleOrDefault(p => p.SourceCode == "RPO")?.RpoDate
            ?? throw new BusinessRequestException(StatusCodes.Status503ServiceUnavailable, "No applied RPO checkpoint is available.");
    }

    private static void ValidateIdentifier(string? type, string? value)
    {
        // Only transport constraints belong here. SQL returns the typed identifier validity and match outcomes.
        if (string.IsNullOrWhiteSpace(type) || string.IsNullOrWhiteSpace(value) || type.Length > 30 || value.Length > 100)
            throw new BusinessRequestException(StatusCodes.Status400BadRequest,
                "Provide an identifier type of up to 30 characters and a value of up to 100 characters.");
    }

    private sealed class BusinessRequestException(int status, string message) : Exception(message)
    {
        public int Status { get; } = status;
    }
}
