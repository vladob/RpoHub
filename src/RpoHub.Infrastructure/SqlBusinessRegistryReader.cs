using System.Data;
using System.Text.Json;
using Microsoft.Data.SqlClient;
using RpoHub.Application;

namespace RpoHub.Infrastructure;

public sealed class SqlBusinessRegistryReader(string connectionString) : IBusinessRegistryReader
{
    private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNameCaseInsensitive = true };

    public Task<BusinessReadStatus> GetStatusAsync(CancellationToken cancellationToken)
        => ReadAsync<BusinessReadStatus>("business.GetStatus", _ => { }, cancellationToken);

    public Task<BusinessSubjectVatRead> GetSubjectVatRegistrationsAsync(
        Guid subjectId, bool includeRegistrationEvidence, CancellationToken cancellationToken)
        => ReadAsync<BusinessSubjectVatRead>("business.GetSubjectVatRegistrations", parameters =>
        {
            parameters.Add("@SubjectId", SqlDbType.UniqueIdentifier).Value = subjectId;
            parameters.Add("@IncludeRegistrationEvidence", SqlDbType.Bit).Value = includeRegistrationEvidence;
        }, cancellationToken);

    public async Task<BusinessIdentifierResolution> ResolveIdentifiersAsync(
        IReadOnlyList<BusinessIdentifierRequest> requests, DateOnly effectiveOn,
        bool includeRegistrationEvidence, bool verifiedOnly, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(requests);
        if (requests.Count > (includeRegistrationEvidence ? 100 : 1000))
            throw new ArgumentOutOfRangeException(nameof(requests), "Too many identifier requests for the selected scope.");

        using var rows = new DataTable();
        rows.Columns.Add("RequestId", typeof(long));
        rows.Columns.Add("IdentifierTypeCode", typeof(string)).MaxLength = 30;
        rows.Columns.Add("IdentifierValue", typeof(string)).MaxLength = 100;
        rows.PrimaryKey = [rows.Columns["RequestId"]!];
        foreach (var request in requests)
        {
            ArgumentNullException.ThrowIfNull(request.IdentifierTypeCode);
            ArgumentNullException.ThrowIfNull(request.IdentifierValue);
            rows.Rows.Add(request.RequestId, request.IdentifierTypeCode, request.IdentifierValue);
        }

        return await ReadAsync<BusinessIdentifierResolution>("business.ResolveIdentifiers", parameters =>
        {
            parameters.Add(new SqlParameter("@Inputs", SqlDbType.Structured)
                { TypeName = "business.IdentifierLookupInput", Value = rows });
            parameters.Add("@EffectiveOn", SqlDbType.Date).Value = effectiveOn.ToDateTime(TimeOnly.MinValue);
            parameters.Add("@IncludeRegistrationEvidence", SqlDbType.Bit).Value = includeRegistrationEvidence;
            parameters.Add("@VerifiedOnly", SqlDbType.Bit).Value = verifiedOnly;
        }, cancellationToken);
    }

    public async Task<BusinessSubjectRead> GetSubjectsAsync(
        IReadOnlyList<BusinessSubjectRequest> requests, DateOnly effectiveOn, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(requests);
        if (requests.Count > 100)
            throw new ArgumentOutOfRangeException(nameof(requests), "At most 100 subject requests are supported.");

        using var rows = new DataTable();
        rows.Columns.Add("RequestId", typeof(long));
        rows.Columns.Add("SubjectId", typeof(Guid));
        rows.PrimaryKey = [rows.Columns["RequestId"]!];
        foreach (var request in requests) rows.Rows.Add(request.RequestId, request.SubjectId);

        return await ReadAsync<BusinessSubjectRead>("business.GetSubjects", parameters =>
        {
            parameters.Add(new SqlParameter("@Inputs", SqlDbType.Structured)
                { TypeName = "business.SubjectLookupInput", Value = rows });
            parameters.Add("@EffectiveOn", SqlDbType.Date).Value = effectiveOn.ToDateTime(TimeOnly.MinValue);
        }, cancellationToken);
    }

    public Task<BusinessRegistrationEvidence> GetFsRegistrationEvidenceAsync(
        long runId, long rawRecordId, CancellationToken cancellationToken)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(runId);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(rawRecordId);
        return ReadAsync<BusinessRegistrationEvidence>("business.GetFsRegistrationEvidence", parameters =>
        {
            parameters.Add("@RunId", SqlDbType.BigInt).Value = runId;
            parameters.Add("@RawRecordId", SqlDbType.BigInt).Value = rawRecordId;
        }, cancellationToken);
    }

    private async Task<T> ReadAsync<T>(string procedure,
        Action<SqlParameterCollection> configure, CancellationToken cancellationToken) where T : class
    {
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken);
        using var command = new SqlCommand(procedure, connection)
            { CommandType = CommandType.StoredProcedure, CommandTimeout = 120 };
        configure(command.Parameters);
        try
        {
            if (await command.ExecuteScalarAsync(cancellationToken) is not string json)
                throw new DataException("The business read procedure returned no result envelope.");
            return JsonSerializer.Deserialize<T>(json, JsonOptions)
                ?? throw new DataException("The business read procedure returned an empty result envelope.");
        }
        catch (SqlException error) when (error.Number == 51742)
        {
            throw new BusinessReadChangedException(error);
        }
        catch (SqlException error) when (error.Number is 51740 or 51741)
        {
            throw new BusinessReadLimitException(error);
        }
    }
}
