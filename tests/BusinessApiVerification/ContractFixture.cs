using System.Text.Json;
using RpoHub.Application;

internal sealed class ContractFixture : IBusinessRegistryReader
{
    internal static readonly Guid SubjectId = Guid.Parse("960ba14d-81df-4bd2-8b05-dddabdcc59fd");
    internal TaskCompletionSource ReadStarted { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal TaskCompletionSource ReadCanceled { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

    private static readonly IReadOnlyList<BusinessSourcePin> Pins = [
        Json<BusinessSourcePin>("""{"SourceCode":"RPO","Freshness":"Fresh","RpoDate":"2026-12-26","RpoClean":true}"""),
        Json<BusinessSourcePin>("""{"SourceCode":"FS_DPHS","Freshness":"Stale","PublishedRunId":4}""")
    ];
    private static readonly BusinessIdentifierAssertion Vat = Json<BusinessIdentifierAssertion>("""
        {"AssertionId":1,"SubjectId":"960ba14d-81df-4bd2-8b05-dddabdcc59fd","IdentifierTypeCode":"VAT_ID",
         "IdentifierValue":"SK0012345678","SourceCode":"FS_DPHS","AssertionKind":"AlgorithmicFs","VerificationScope":"None",
         "IsVerified":false,"Freshness":"Stale","PeriodState":"ObservationOnly","IsEligible":false}
        """);
    private static readonly BusinessFsRegistration Member = Json<BusinessFsRegistration>("""
        {"RunId":4,"SourceCode":"FS_DPHS","PublicationId":4,"ListDate":"2026-12-26","RawRecordId":123,
         "Quantity":1,"AttributionStatus":"Reliable","RelationKind":"GroupMember","WasProjectedInRun":false,
         "RegistrationKind":"§4b","IdentifierTypeCode":"VAT_ID","IdentifierValue":"SK9876543210","EvidenceCode":"++++Y-"}
        """);

    public Task<BusinessReadStatus> GetStatusAsync(CancellationToken token) => Task.FromResult(new BusinessReadStatus(Pins));

    public async Task<BusinessIdentifierResolution> ResolveIdentifiersAsync(IReadOnlyList<BusinessIdentifierRequest> requests,
        DateOnly effectiveOn,bool includeRegistrationEvidence,bool verifiedOnly,CancellationToken token)
    {
        switch (requests[0].IdentifierValue)
        {
            case "busy": throw new BusinessReadChangedException(new InvalidOperationException("fixture"));
            case "size": throw new BusinessReadLimitException(new InvalidOperationException("fixture"));
            case "cancel":
                ReadStarted.TrySetResult();
                try { await Task.Delay(Timeout.Infinite,token); }
                finally
                {
                    if (token.IsCancellationRequested) ReadCanceled.TrySetResult();
                }
                break;
        }

        return new(effectiveOn,includeRegistrationEvidence,verifiedOnly,Pins,
            requests.Select(r => new BusinessIdentifierResult(
                r.RequestId,r.IdentifierTypeCode,r.IdentifierValue,r.IdentifierValue,r.IdentifierValue.Length==8,
                r.IdentifierValue.Length==8 ? "MultipleSubjects" : "InvalidInput",
                r.IdentifierValue.Length==8 ? 2 : 0,0,0,0,0,0,0,0,[],[])).ToArray());
    }

    public Task<BusinessSubjectRead> GetSubjectsAsync(
        IReadOnlyList<BusinessSubjectRequest> requests,DateOnly effectiveOn,CancellationToken token)
        => Task.FromResult(new BusinessSubjectRead(effectiveOn,Pins,
            requests.Select(r => new BusinessSubjectResult(
                r.RequestId,r.SubjectId,r.SubjectId==SubjectId,"Test company",[],[Vat],
                [new(1,r.SubjectId,"RPO","Test company",new DateOnly(2020,1,1),effectiveOn,default,default,"OnBoundary")],
                [],[],[],[new(r.SubjectId,"RPO","1",100,2,null,"PointerMismatch")],[])).ToArray()));

    public Task<BusinessSubjectVatRead> GetSubjectVatRegistrationsAsync(
        Guid subjectId,bool includeRegistrationEvidence,CancellationToken token)
        => Task.FromResult(new BusinessSubjectVatRead(subjectId,subjectId==SubjectId,
            includeRegistrationEvidence,Pins,[Vat],includeRegistrationEvidence ? [Member] : []));

    public Task<BusinessRegistrationEvidence> GetFsRegistrationEvidenceAsync(long runId,long rawRecordId,CancellationToken token)
        => Task.FromResult(new BusinessRegistrationEvidence(runId,rawRecordId,false,null,null));

    private static T Json<T>(string text) => JsonSerializer.Deserialize<T>(text)!;
}
