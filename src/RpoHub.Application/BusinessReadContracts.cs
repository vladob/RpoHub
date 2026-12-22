namespace RpoHub.Application;

public interface IBusinessRegistryReader
{
    Task<BusinessReadStatus> GetStatusAsync(CancellationToken cancellationToken);
    Task<BusinessSubjectVatRead> GetSubjectVatRegistrationsAsync(
        Guid subjectId, bool includeRegistrationEvidence, CancellationToken cancellationToken);
    Task<BusinessIdentifierResolution> ResolveIdentifiersAsync(
        IReadOnlyList<BusinessIdentifierRequest> requests, DateOnly effectiveOn,
        bool includeRegistrationEvidence, bool verifiedOnly, CancellationToken cancellationToken);
    Task<BusinessSubjectRead> GetSubjectsAsync(
        IReadOnlyList<BusinessSubjectRequest> requests, DateOnly effectiveOn, CancellationToken cancellationToken);
    Task<BusinessRegistrationEvidence> GetFsRegistrationEvidenceAsync(
        long runId, long rawRecordId, CancellationToken cancellationToken);
}

public sealed class BusinessReadChangedException(Exception innerException)
    : InvalidOperationException("The business evidence is changing. Retry after reading current source pins.", innerException);

public sealed class BusinessReadLimitException(Exception innerException)
    : InvalidOperationException("The business read exceeded the permitted request or result size.", innerException);

public sealed record BusinessReadStatus(IReadOnlyList<BusinessSourcePin> Sources);

public sealed record BusinessSubjectVatRead(Guid SubjectId, bool Found, bool IncludesRegistrationEvidence,
    IReadOnlyList<BusinessSourcePin> Sources, IReadOnlyList<BusinessIdentifierAssertion> Assertions,
    IReadOnlyList<BusinessFsRegistration> Registrations);

public sealed record BusinessIdentifierRequest(long RequestId, string IdentifierTypeCode, string IdentifierValue);
public sealed record BusinessSubjectRequest(long RequestId, Guid SubjectId);

// A source-native key is scoped to its register. It can later identify a RegisterUZ record
// without implying that it has been linked to an RPO subject or verified across registers.
public sealed record BusinessSourceKey(string SourceCode, string SourceEntityId);
public sealed record BusinessSourceLink(string SourceCode, string SourceEntityId, Guid? SubjectId,
    long CurrentRawRecordId, bool IsCurrent)
{
    public BusinessSourceKey Key => new(SourceCode, SourceEntityId);
}

public sealed record BusinessSourcePin(
    string SourceCode, string Freshness, Guid? RpoBatchId, DateOnly? RpoDate, bool RpoClean,
    long? LatestPublicationId, DateOnly? LatestListDate, DateTime? LatestAcceptedAtUtc,
    long? LatestEligiblePeerId, long? PublishedRunId, long? PublishedPublicationId, DateOnly? PublishedListDate,
    long? PublishedPeerId, Guid? PublishedRpoBatchId, DateOnly? PublishedRpoDate, string? RuleVersion,
    DateTime? PublishedAtUtc, DateTime? SelectedAcquiredAtUtc, DateTime? SourceModifiedAtUtc,
    Guid? SeatCoveredBatchId, string? SeatProjectionState);

public sealed record BusinessIdentifierAssertion(
    long AssertionId, Guid SubjectId, string IdentifierTypeCode, string IdentifierValue, string SourceCode,
    DateOnly? ValidFrom, DateOnly? ValidTo, DateTime FirstObservedAtUtc, DateTime LastObservedAtUtc,
    bool IsVerified, string AssertionKind, string VerificationScope,
    string? PeriodState, string? LifecycleState, string? Freshness, long? PublishedRunId, bool? IsEligible);

public sealed record BusinessIdentifierResult(
    long RequestId, string IdentifierTypeCode, string InputValue, string NormalizedValue, bool IsValid, string Outcome,
    int EligibleSubjectCount, int AssertionCount, int VerifiedAssertionCount, int RegistrationCount, int GroupCount,
    int HeldCount, int UnresolvedCount, int AmbiguousCount,
    IReadOnlyList<BusinessIdentifierAssertion> Assertions, IReadOnlyList<BusinessFsRegistration> Registrations);

public sealed record BusinessIdentifierResolution(DateOnly EffectiveOn, bool IncludesRegistrationEvidence, bool VerifiedOnly,
    IReadOnlyList<BusinessSourcePin> Sources, IReadOnlyList<BusinessIdentifierResult> Results);

public sealed record BusinessRpoIdentifierPeriod(DateOnly? Start, DateOnly? End);
public sealed record BusinessRpoFormPeriod(int Form, DateOnly? FormStart, DateOnly? FormEnd);
public sealed record BusinessAttributionCandidate(Guid SubjectId, long RawId,
    DateOnly? Established, DateOnly? Terminated, bool Warning,
    IReadOnlyList<BusinessRpoIdentifierPeriod> Identifiers, IReadOnlyList<BusinessRpoFormPeriod> Forms);

public sealed record BusinessLastCorroborated(
    long LastCorroboratedRunId, long PublicationId, DateOnly ListDate, Guid RpoBatchId, DateTime PublishedAtUtc,
    Guid SubjectId, long? RpoRawRecordId, string EvidenceCode, bool WasProjectedInRun);

public sealed record BusinessFsRegistration(
    long RunId, string SourceCode, long PublicationId, long? PeerPublicationId, Guid RpoBatchId, DateOnly RpoDate,
    string RuleVersion, DateTime PublishedAtUtc, Guid ImportFileId, DateOnly ListDate, int RevisionNo,
    long RawRecordId, int Quantity, byte[] ContentHash, long FromRunId, long? UntilRunId,
    string AttributionStatus, string ReasonCode, string RelationKind, string Category, int FormCode,
    int CandidateCount, Guid? CandidateSubjectId, Guid? SubjectId, long? RpoRawRecordId,
    bool SourceWarning, string EvidenceCode, bool WasProjectedInRun, string? ICO,
    string IdentifierTypeCode, string? IdentifierValue, string? RegistrationKind,
    string? RegisteredRaw, string? PayerRaw, string? CategoryChangedRaw,
    DateOnly? RegisteredOn, DateOnly? PayerFrom, DateOnly? CategoryChangedOn,
    string? Freshness, bool? IsCurrentlyEligibleProjection,
    IReadOnlyList<BusinessAttributionCandidate>? Alternatives, BusinessLastCorroborated? LastCorroborated);

public sealed record BusinessRegistrationEvidence(long RequestedRunId, long RequestedRawRecordId, bool RunExists,
    BusinessFsRegistration? Registration, BusinessLastCorroborated? LastCorroborated);

public sealed record BusinessName(long NameId, Guid SubjectId, string SourceCode, string NameValue,
    DateOnly? ValidFrom, DateOnly? ValidTo, DateTime FirstObservedAtUtc, DateTime LastObservedAtUtc, string PeriodState);

public sealed record BusinessLegalForm(long FormId, Guid SubjectId, string SourceCode, string? LegalFormCode,
    string? LegalFormName, string? CodelistCode, DateOnly? ValidFrom, DateOnly? ValidTo,
    DateTime FirstObservedAtUtc, DateTime LastObservedAtUtc, string PeriodState);

public sealed record BusinessLifecycle(Guid SubjectId, string SourceCode, DateOnly? EstablishedOn, DateOnly? TerminatedOn,
    bool? ContainsSourceInconsistency, DateTime FirstObservedAtUtc, DateTime LastObservedAtUtc, string PeriodState);

public sealed record BusinessPostalCode(int PostalOrdinal, string PostalCode);
public sealed record BusinessSeat(Guid SubjectId, string SourceCode, string SourceEntityId,
    long EvidenceRawRecordId, Guid? CoveredBatchId, long ProjectionId, int AddressOrdinal,
    DateOnly? ValidFrom, DateOnly? ValidTo, bool ValidFromInvalid, bool ValidToInvalid, string PeriodState,
    string? FormattedAddress, string? Street, string? RegNumberText, string? BuildingNumber, string? BuildingIndex,
    string? MunicipalityCode, string? MunicipalityListCode, string? MunicipalityLabel,
    string? DistrictCode, string? DistrictListCode, string? DistrictLabel,
    string? CountryCode, string? CountryListCode, string? CountryLabel, IReadOnlyList<BusinessPostalCode> PostalCodes);

public sealed record BusinessSeatCoverage(Guid SubjectId, string SourceCode, string SourceEntityId,
    long EvidenceRawRecordId, long? ProjectionId, Guid? CoveredBatchId, string Coverage);

public sealed record BusinessQuality(Guid? SubjectId, string SourceCode, string? SourceEntityId,
    long? ObservationId, string RuleCode, string Severity, string SignalKind,
    DateTime ObservedAtUtc, DateTime? ResolvedAtUtc);

public sealed record BusinessSubjectResult(
    long RequestId, Guid SubjectId, bool Found, string? DisplayNameHint, IReadOnlyList<BusinessSourceLink> SourceLinks,
    IReadOnlyList<BusinessIdentifierAssertion> Identifiers, IReadOnlyList<BusinessName> Names,
    IReadOnlyList<BusinessLegalForm> LegalForms, IReadOnlyList<BusinessLifecycle> Lifecycle,
    IReadOnlyList<BusinessSeat> Seats, IReadOnlyList<BusinessSeatCoverage> SeatCoverage, IReadOnlyList<BusinessQuality> Quality);

public sealed record BusinessSubjectRead(DateOnly EffectiveOn, IReadOnlyList<BusinessSourcePin> Sources,
    IReadOnlyList<BusinessSubjectResult> Results);
