-- Illustrative reads against the FS-011 isolated fixture.
-- Substitute the effective date and identifiers for another populated catalog.
DECLARE @ids business.IdentifierLookupInput;
INSERT @ids(RequestId,IdentifierTypeCode,IdentifierValue)
VALUES (1,'ICO',N'00000001'),(2,'TAX_ID',N'0062345678'),(3,'VAT_ID',N'SK9876543210');
EXEC business.ResolveIdentifiers @Inputs=@ids,@EffectiveOn='20261226',@IncludeRegistrationEvidence=1;

DECLARE @subjects business.SubjectLookupInput;
INSERT @subjects(RequestId,SubjectId)
SELECT 1,SubjectId FROM business.vIdentifierAssertion
WHERE SourceCode='FS_DSRDP' AND IdentifierTypeCode='TAX_ID' AND IdentifierValue=N'0062345678';
EXEC business.GetSubjects @Inputs=@subjects,@EffectiveOn='20261226';

DECLARE @subjectId uniqueidentifier=(SELECT SubjectId FROM @subjects WHERE RequestId=1);
SELECT NameValue,ValidFrom,ValidTo,PeriodState FROM business.SubjectNamesAt(@subjectId,'20261226');
SELECT Street,BuildingNumber,EvidenceRawRecordId,PeriodState FROM business.SubjectSeatsAt(@subjectId,'20261226');
SELECT SourceCode,Freshness,LatestListDate,PublishedListDate,PublishedRunId,RpoDate,SeatProjectionState
FROM business.vSourceFreshness ORDER BY SourceCode;

-- Resolve the original accepted VAT claim by an explicit history pin.
DECLARE @vatRaw bigint=(
    SELECT RawRecordId FROM business.FsRegistrationAtRun(2) WHERE IdentifierValue=N'SK5555555555'
);
IF @vatRaw IS NOT NULL
    EXEC business.GetFsRegistrationEvidence @RunId=2,@RawRecordId=@vatRaw;
