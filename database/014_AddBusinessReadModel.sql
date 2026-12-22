-- FS-011. Install explicitly on an isolated SQL Server 2022 catalog after 010 and 011.
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET XACT_ABORT ON;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' AND
    (DB_NAME()<>N'RegistersRpo2_20261220' OR CONVERT(sysname,SERVERPROPERTY('ServerName'))<>N'SRVHPV'
     OR ISNULL(CONVERT(sysname,SESSION_CONTEXT(N'RpoHub.BusinessDevelopmentDdl')),N'')<>DB_NAME())
    THROW 51700, 'Use the guarded development schema script for this catalog.', 1;
IF OBJECT_ID('registry.RpoSeatAddress','U') IS NULL OR OBJECT_ID('etl.vFsAttributionFreshness','V') IS NULL
    THROW 51700, 'Install migrations 010 and operational 011 first.', 1;
IF SCHEMA_ID('business') IS NULL EXEC(N'CREATE SCHEMA business AUTHORIZATION dbo;');
GO

IF TYPE_ID('business.IdentifierLookupInput') IS NULL
    EXEC(N'CREATE TYPE business.IdentifierLookupInput AS TABLE (
        RequestId bigint NOT NULL PRIMARY KEY, IdentifierTypeCode varchar(30) NOT NULL,
        IdentifierValue nvarchar(100) NOT NULL);');
IF TYPE_ID('business.SubjectLookupInput') IS NULL
    EXEC(N'CREATE TYPE business.SubjectLookupInput AS TABLE (
        RequestId bigint NOT NULL PRIMARY KEY, SubjectId uniqueidentifier NOT NULL);');
GO

CREATE OR ALTER FUNCTION business.PeriodState(@StartsOn date,@EndsOn date,@EffectiveOn date)
RETURNS TABLE AS RETURN
(
    SELECT CONVERT(varchar(12),CASE
        WHEN @EndsOn<@StartsOn THEN 'Invalid'
        WHEN @EffectiveOn IS NULL OR @StartsOn IS NULL THEN 'Unknown'
        WHEN @EffectiveOn<@StartsOn OR @EffectiveOn>@EndsOn THEN 'Outside'
        WHEN @EffectiveOn=@EndsOn THEN 'OnBoundary' ELSE 'Effective' END) AS PeriodState
);
GO

CREATE OR ALTER VIEW business.vSubject AS
SELECT Id AS SubjectId,DisplayName AS DisplayNameHint,CreatedAtUtc,UpdatedAtUtc
FROM registry.Subject;
GO

CREATE OR ALTER VIEW business.vSubjectSource AS
SELECT SourceCode,SourceEntityId,SubjectId,CurrentRawRecordId,IsCurrent
FROM registry.SourceRecord;
GO

CREATE OR ALTER VIEW business.vIdentifierAssertion AS
SELECT Id AS AssertionId,SubjectId,IdentifierTypeCode,IdentifierValue,SourceCode,
       ValidFrom,ValidTo,FirstObservedAtUtc,LastObservedAtUtc,IsVerified,
       CASE WHEN SourceCode IN ('FS_DSRDP','FS_DPHS') THEN 'AlgorithmicFs'
            WHEN SourceCode='RPO' AND IdentifierTypeCode='ICO' THEN 'RpoDeclared' ELSE 'RegistryAssertion' END AS AssertionKind,
       CASE WHEN IsVerified=1 THEN 'RegistryFlagOnly' ELSE 'None' END AS VerificationScope
FROM registry.SubjectIdentifier
WHERE IdentifierTypeCode IN ('ICO','TAX_ID','VAT_ID');
GO

CREATE OR ALTER VIEW business.vNameHistory AS
SELECT Id AS NameId,SubjectId,NameValue,SourceCode,ValidFrom,ValidTo,FirstObservedAtUtc,LastObservedAtUtc
FROM registry.SubjectName;
GO

CREATE OR ALTER VIEW business.vLegalFormHistory AS
SELECT Id AS FormId,SubjectId,LegalFormCode,LegalFormName,CodelistCode,SourceCode,
       ValidFrom,ValidTo,FirstObservedAtUtc,LastObservedAtUtc
FROM registry.SubjectLegalForm;
GO

CREATE OR ALTER VIEW business.vLifecycle AS
SELECT SubjectId,SourceCode,EstablishedOn,TerminatedOn,ContainsSourceInconsistency,FirstObservedAtUtc,LastObservedAtUtc
FROM registry.SubjectLifecycle;
GO

CREATE OR ALTER VIEW business.vRegisteredSeatCoverage AS
SELECT s.SubjectId,s.SourceCode,s.SourceEntityId,s.CurrentRawRecordId AS EvidenceRawRecordId,
       p.ProjectionId,ps.CoveredBatchId,
       CASE WHEN ps.Status IS NULL OR ps.Status<>'Ready' THEN 'ProjectionUnavailable'
            WHEN p.ProjectionId IS NULL THEN 'ProjectionMissing'
            WHEN p.ProjectedRawRecordId<>s.CurrentRawRecordId THEN 'PointerMismatch' ELSE 'Covered' END AS Coverage
FROM registry.SourceRecord s
LEFT JOIN etl.RpoProjectionState ps ON ps.SourceCode=s.SourceCode
LEFT JOIN registry.RpoProjection p ON p.SourceCode=s.SourceCode AND p.SourceEntityId=s.SourceEntityId
WHERE s.SourceCode='RPO' AND s.IsCurrent=1;
GO

CREATE OR ALTER VIEW business.vRegisteredSeat AS
SELECT c.SubjectId,c.SourceCode,c.SourceEntityId,c.EvidenceRawRecordId,c.CoveredBatchId,a.*
FROM business.vRegisteredSeatCoverage c
JOIN registry.RpoSeatAddress a ON a.ProjectionId=c.ProjectionId
WHERE c.Coverage='Covered';
GO

CREATE OR ALTER VIEW business.vSeatPostalCode AS
SELECT c.SubjectId,c.SourceCode,c.SourceEntityId,c.EvidenceRawRecordId,p.*
FROM business.vRegisteredSeatCoverage c
JOIN registry.RpoSeatPostalCode p ON p.ProjectionId=c.ProjectionId
WHERE c.Coverage='Covered';
GO

CREATE OR ALTER VIEW business.vSubjectQuality AS
SELECT SubjectId,SourceCode,SourceEntityId,Id AS ObservationId,RuleCode,
       Severity,'LocalObservation' AS SignalKind,ObservedAtUtc,ResolvedAtUtc
FROM registry.DataQualityObservation
UNION ALL
SELECT SubjectId,SourceCode,NULL,NULL,'RPO_SOURCE_INCONSISTENCY',
       'Warning','SourceFlag',LastObservedAtUtc,NULL
FROM registry.SubjectLifecycle WHERE SourceCode='RPO' AND ContainsSourceInconsistency=1;
GO

CREATE OR ALTER FUNCTION business.SubjectNamesAt(@SubjectId uniqueidentifier,@EffectiveOn date)
RETURNS TABLE AS RETURN
(
    SELECT n.*,d.PeriodState FROM business.vNameHistory n
    CROSS APPLY business.PeriodState(n.ValidFrom,n.ValidTo,@EffectiveOn) d
    WHERE n.SubjectId=@SubjectId AND d.PeriodState<>'Outside'
);
GO

CREATE OR ALTER FUNCTION business.SubjectLegalFormsAt(@SubjectId uniqueidentifier,@EffectiveOn date)
RETURNS TABLE AS RETURN
(
    SELECT f.*,d.PeriodState FROM business.vLegalFormHistory f
    CROSS APPLY business.PeriodState(f.ValidFrom,f.ValidTo,@EffectiveOn) d
    WHERE f.SubjectId=@SubjectId AND d.PeriodState<>'Outside'
);
GO

CREATE OR ALTER FUNCTION business.SubjectLifecycleAt(@SubjectId uniqueidentifier,@EffectiveOn date)
RETURNS TABLE AS RETURN
(
    SELECT l.*,d.PeriodState FROM business.vLifecycle l
    CROSS APPLY business.PeriodState(l.EstablishedOn,l.TerminatedOn,@EffectiveOn) d
    WHERE l.SubjectId=@SubjectId
);
GO

CREATE OR ALTER FUNCTION business.SubjectSeatsAt(@SubjectId uniqueidentifier,@EffectiveOn date)
RETURNS TABLE AS RETURN
(
    SELECT a.*,CASE WHEN a.ValidFromInvalid=1 OR a.ValidToInvalid=1 THEN 'Invalid' ELSE d.PeriodState END AS PeriodState
    FROM business.vRegisteredSeat a
    CROSS APPLY business.PeriodState(a.ValidFrom,a.ValidTo,@EffectiveOn) d
    WHERE a.SubjectId=@SubjectId AND (d.PeriodState<>'Outside' OR a.ValidFromInvalid=1 OR a.ValidToInvalid=1)
);
GO
CREATE OR ALTER VIEW business.vSourceFreshness AS
SELECT f.SourceCode,CONVERT(varchar(20),CASE
           WHEN APPLOCK_TEST('public','RpoHub:RPO:Sync','Shared','Session')<>1 THEN 'Busy'
           ELSE f.Freshness END) AS Freshness,
       f.LatestRpoBatchId AS RpoBatchId,f.LatestRpoDate AS RpoDate,f.RpoClean,
       f.LatestPublicationId,f.LatestListDate,f.LatestAcceptedAtUtc,f.LatestEligiblePeerId,
       f.PublishedRunId,f.PublishedPublicationId,f.PublishedListDate,f.PublishedPeerId,
       f.PublishedRpoBatchId,f.PublishedRpoDate,f.RuleVersion,f.PublishedAtUtc,
       p.AcquiredAtUtc AS SelectedAcquiredAtUtc,p.SourceModifiedAtUtc,
       rp.CoveredBatchId AS SeatCoveredBatchId,rp.Status AS SeatProjectionState
FROM etl.vFsAttributionFreshness f
LEFT JOIN etl.FsPublication p ON p.PublicationId=f.LatestPublicationId
LEFT JOIN etl.RpoProjectionState rp ON rp.SourceCode='RPO'
UNION ALL
SELECT 'RPO',CASE WHEN APPLOCK_TEST('public','RpoHub:RPO:Sync','Shared','Session')<>1 THEN 'Busy'
                  WHEN f.LatestRpoBatchId IS NULL THEN 'Unpublished'
                  WHEN f.RpoClean=0 THEN 'Pending' ELSE 'Fresh' END,
       f.LatestRpoBatchId,f.LatestRpoDate,f.RpoClean,NULL,NULL,NULL,NULL,
       NULL,NULL,NULL,NULL,NULL,NULL,NULL,b.AppliedAtUtc,NULL,NULL,rp.CoveredBatchId,rp.Status
FROM etl.vFsAttributionFreshness f
LEFT JOIN etl.ImportBatch b ON b.Id=f.LatestRpoBatchId
LEFT JOIN etl.RpoProjectionState rp ON rp.SourceCode='RPO'
WHERE f.SourceCode='FS_DSRDP';
GO

CREATE OR ALTER FUNCTION business.FsRegistrationAtRun(@RunId bigint)
RETURNS TABLE AS RETURN
(
    SELECT run.RunId,run.SourceCode,run.PublicationId,run.PeerPublicationId,run.RpoBatchId,b.SnapshotDate AS RpoDate,
           run.RuleVersion,run.PublishedAtUtc,o.ImportFileId,o.SnapshotDate AS ListDate,o.RevisionNo,o.RawRecordId,o.Quantity,
           o.ContentHash,d.FromRunId,d.UntilRunId,d.Status AS AttributionStatus,d.ReasonCode,d.RelationKind,
           d.Category,d.FormCode,d.CandidateCount,d.CandidateSubjectId,d.SubjectId,d.RpoRawRecordId,
           d.SourceWarning,d.EvidenceCode,d.CandidatesJson,d.IsProjected AS WasProjectedInRun,
           j.ICO,CASE WHEN run.SourceCode='FS_DSRDP' THEN 'TAX_ID' ELSE 'VAT_ID' END AS IdentifierTypeCode,
           TRIM(CASE WHEN run.SourceCode='FS_DSRDP' THEN j.DIC ELSE j.IC_DPH END) AS IdentifierValue,
           j.DRUH_REG_DPH AS RegistrationKind,j.DATUM_REG AS RegisteredRaw,j.PLAT_DPH_OD AS PayerRaw,
           j.DATUM_ZMENY_DRUHU_REG AS CategoryChangedRaw,
           TRY_CONVERT(date,NULLIF(TRIM(j.DATUM_REG),''),104) AS RegisteredOn,
           TRY_CONVERT(date,NULLIF(TRIM(j.PLAT_DPH_OD),''),104) AS PayerFrom,
           TRY_CONVERT(date,NULLIF(TRIM(j.DATUM_ZMENY_DRUHU_REG),''),104) AS CategoryChangedOn
    FROM etl.FsMatchRun run
    JOIN etl.ImportBatch b ON b.Id=run.RpoBatchId
    CROSS APPLY registry.FsObservation(run.PublicationId) o
    JOIN registry.FsDecision d ON d.RawRecordId=o.RawRecordId AND d.SourceCode=run.SourceCode
        AND d.FromRunId<=run.RunId AND (d.UntilRunId IS NULL OR d.UntilRunId>run.RunId)
    CROSS APPLY OPENJSON(o.JsonData) WITH (
        ICO nvarchar(max),DIC nvarchar(max),IC_DPH nvarchar(max),DRUH_REG_DPH nvarchar(max),
        DATUM_REG nvarchar(max),PLAT_DPH_OD nvarchar(max),DATUM_ZMENY_DRUHU_REG nvarchar(max)
    ) j
    WHERE run.RunId=@RunId
);
GO

CREATE OR ALTER VIEW business.vCurrentFsRegistration AS
SELECT a.*,f.Freshness,
       CONVERT(bit,CASE WHEN f.Freshness='Fresh' AND a.WasProjectedInRun=1 THEN 1 ELSE 0 END) AS IsCurrentlyEligibleProjection
FROM business.vSourceFreshness f CROSS APPLY business.FsRegistrationAtRun(f.PublishedRunId) a
WHERE f.SourceCode IN ('FS_DSRDP','FS_DPHS');
GO

CREATE OR ALTER FUNCTION business.LastCorroboratedForClaim(@ThroughRunId bigint,@RawRecordId bigint)
RETURNS TABLE AS RETURN
(
    SELECT TOP (1) r.RunId AS LastCorroboratedRunId,r.PublicationId,b.SnapshotDate AS ListDate,
           r.RpoBatchId,r.PublishedAtUtc,d.SubjectId,d.RpoRawRecordId,d.EvidenceCode,
           d.IsProjected AS WasProjectedInRun
    FROM etl.FsMatchRun scope
    JOIN registry.FsDecision d ON d.SourceCode=scope.SourceCode AND d.RawRecordId=@RawRecordId
    JOIN etl.FsMatchRun r ON r.SourceCode=d.SourceCode AND r.RunId BETWEEN d.FromRunId AND scope.RunId
        AND (d.UntilRunId IS NULL OR r.RunId<d.UntilRunId)
    JOIN etl.FsPublication p ON p.PublicationId=r.PublicationId
    JOIN etl.ImportBatch b ON b.Id=p.ImportBatchId
    WHERE scope.RunId=@ThroughRunId AND d.Status='Reliable' AND d.ReasonCode='Corroborated' AND d.SubjectId IS NOT NULL
    ORDER BY r.RunId DESC
);
GO

CREATE OR ALTER PROCEDURE business.GetFsRegistrationEvidence
    @RunId bigint,@RawRecordId bigint
AS
BEGIN
    SET NOCOUNT ON;
    -- Both results use the explicit historical pin. An absent observation can still have a prior corroboration.
    DECLARE @result nvarchar(max)=(
    SELECT @RunId AS RequestedRunId,@RawRecordId AS RequestedRawRecordId,
        CONVERT(bit,CASE WHEN EXISTS(SELECT 1 FROM etl.FsMatchRun WHERE RunId=@RunId) THEN 1 ELSE 0 END) AS RunExists,
        JSON_QUERY((SELECT a.*,JSON_QUERY(a.CandidatesJson) AS Alternatives
            FROM business.FsRegistrationAtRun(@RunId) a WHERE a.RawRecordId=@RawRecordId
            FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES)) AS Registration,
        JSON_QUERY((SELECT * FROM business.LastCorroboratedForClaim(@RunId,@RawRecordId)
            FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES)) AS LastCorroborated
    FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES);
    SELECT @result AS ResultJson;
END;
GO
CREATE OR ALTER PROCEDURE business.AssertReadPins @Pins nvarchar(max)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @now nvarchar(max)=(SELECT * FROM business.vSourceFreshness ORDER BY SourceCode
                                FOR JSON PATH,INCLUDE_NULL_VALUES);
    IF @Pins IS DISTINCT FROM @now
        THROW 51742,'Business evidence changed during the read. Retry with fresh pins.',1;
END;
GO

CREATE OR ALTER PROCEDURE business.ResolveIdentifiers
    @Inputs business.IdentifierLookupInput READONLY,
    @EffectiveOn date,
    @IncludeRegistrationEvidence bit=0,
    @VerifiedOnly bit=0
AS
BEGIN
    SET NOCOUNT ON;
    IF @EffectiveOn IS NULL OR @IncludeRegistrationEvidence IS NULL OR @VerifiedOnly IS NULL
        THROW 51740,'An effective date and explicit scope are required.',1;
    IF (SELECT COUNT(*) FROM @Inputs)>CASE WHEN @IncludeRegistrationEvidence=1 THEN 100 ELSE 1000 END
        THROW 51740,'Too many business identifier requests for the selected scope.',1;

    SELECT * INTO #Pins FROM business.vSourceFreshness;
    IF EXISTS(SELECT 1 FROM #Pins WHERE SourceCode='RPO' AND Freshness IN ('Busy','Pending'))
        THROW 51742,'RPO projection is changing. Retry after the applied checkpoint is clean.',1;
    DECLARE @pinsJson nvarchar(max)=(SELECT * FROM #Pins ORDER BY SourceCode FOR JSON PATH,INCLUDE_NULL_VALUES);

    SELECT i.RequestId,UPPER(TRIM(i.IdentifierTypeCode)) COLLATE DATABASE_DEFAULT AS IdentifierTypeCode,
           i.IdentifierValue AS InputValue,
           CASE WHEN UPPER(TRIM(i.IdentifierTypeCode))='VAT_ID' THEN UPPER(TRIM(i.IdentifierValue))
                ELSE TRIM(i.IdentifierValue) END COLLATE DATABASE_DEFAULT AS NormalizedValue,
           CONVERT(bit,0) AS IsValid
    INTO #Input FROM @Inputs i;
    UPDATE #Input SET IsValid=1
    WHERE (IdentifierTypeCode='ICO' AND LEN(NormalizedValue)=8 OR IdentifierTypeCode='TAX_ID' AND LEN(NormalizedValue)=10)
          AND NormalizedValue COLLATE Latin1_General_100_BIN2 NOT LIKE '%[^0-9]%'
       OR IdentifierTypeCode='VAT_ID' AND LEN(NormalizedValue)=12 AND LEFT(NormalizedValue,2) COLLATE Latin1_General_100_BIN2='SK'
          AND RIGHT(NormalizedValue,10) COLLATE Latin1_General_100_BIN2 NOT LIKE '%[^0-9]%';
    CREATE UNIQUE CLUSTERED INDEX CX_Input ON #Input(RequestId);
    SELECT DISTINCT IdentifierTypeCode,NormalizedValue INTO #Wanted FROM #Input WHERE IsValid=1;
    CREATE UNIQUE CLUSTERED INDEX CX_Wanted ON #Wanted(IdentifierTypeCode,NormalizedValue);

    SELECT TOP (10001) a.*,d.PeriodState,lifecycle.PeriodState AS LifecycleState,f.Freshness,f.PublishedRunId,
           CONVERT(bit,CASE WHEN (@VerifiedOnly=0 OR a.IsVerified=1) AND
             ((a.AssertionKind='AlgorithmicFs' AND f.Freshness='Fresh') OR
              (a.AssertionKind='RpoDeclared' AND f.Freshness='Fresh' AND d.PeriodState='Effective'
               AND lifecycle.PeriodState='Effective' AND @EffectiveOn<=f.RpoDate)) THEN 1 ELSE 0 END) AS IsEligible
    INTO #Assertion
    FROM #Wanted w JOIN business.vIdentifierAssertion a
      ON a.IdentifierTypeCode=w.IdentifierTypeCode AND a.IdentifierValue=w.NormalizedValue
         AND a.IdentifierValue COLLATE Latin1_General_100_BIN2=w.NormalizedValue COLLATE Latin1_General_100_BIN2
    LEFT JOIN #Pins f ON f.SourceCode=a.SourceCode
    LEFT JOIN registry.SubjectLifecycle life ON a.AssertionKind='RpoDeclared'
        AND life.SubjectId=a.SubjectId AND life.SourceCode=a.SourceCode
    OUTER APPLY (SELECT p.PeriodState FROM business.PeriodState(life.EstablishedOn,life.TerminatedOn,@EffectiveOn) p
                WHERE a.AssertionKind='RpoDeclared') lifecycle
    CROSS APPLY (
        SELECT CASE WHEN a.AssertionKind='AlgorithmicFs' THEN 'ObservationOnly' ELSE p.PeriodState END AS PeriodState
        FROM business.PeriodState(a.ValidFrom,a.ValidTo,@EffectiveOn) p
    ) d
    OPTION(MAXDOP 1,RECOMPILE);
    IF (SELECT COUNT(*) FROM #Assertion)>10000
        THROW 51741,'Identifier results exceed the bounded response. Submit fewer identifiers.',1;
    CREATE INDEX IX_RequestAssertion ON #Assertion(IdentifierTypeCode,IdentifierValue);

    -- In evidence mode visit each selected feed once for the wanted keys. There is no per-input scan.
    SELECT TOP (0) a.* INTO #Registration FROM business.vCurrentFsRegistration a;
    IF @IncludeRegistrationEvidence=1 AND EXISTS(SELECT 1 FROM #Wanted WHERE IdentifierTypeCode IN ('TAX_ID','VAT_ID'))
    BEGIN
        -- Compare the input keys to the snapshot before expanding any decision, evidence or registration JSON.
        SELECT TOP (2001) f.PublishedRunId AS RunId,m.RawRecordId,f.Freshness
        INTO #MatchedRegistration
        FROM #Pins f
        JOIN raw.FsMembership m ON m.SourceCode=f.SourceCode AND m.FromPublicationId<=f.PublishedPublicationId
            AND (m.UntilPublicationId IS NULL OR m.UntilPublicationId>f.PublishedPublicationId)
        JOIN raw.SourceRecord r ON r.Id=m.RawRecordId AND r.SourceCode=m.SourceCode
        CROSS APPLY (VALUES(
          CASE f.SourceCode WHEN 'FS_DSRDP' THEN 'TAX_ID' ELSE 'VAT_ID' END,
          TRIM(CASE f.SourceCode WHEN 'FS_DSRDP' THEN JSON_VALUE(r.JsonData,'$.DIC') ELSE JSON_VALUE(r.JsonData,'$.IC_DPH') END)
        )) keyvalue(IdentifierTypeCode,IdentifierValue)
        INNER HASH JOIN #Wanted w ON w.IdentifierTypeCode=keyvalue.IdentifierTypeCode
            AND w.NormalizedValue COLLATE Latin1_General_100_BIN2=keyvalue.IdentifierValue COLLATE Latin1_General_100_BIN2
        WHERE f.SourceCode IN ('FS_DSRDP','FS_DPHS') AND f.PublishedRunId IS NOT NULL
        OPTION(MAXDOP 1,RECOMPILE);
        IF (SELECT COUNT(*) FROM #MatchedRegistration)>2000
            THROW 51741,'Registration evidence exceeds the bounded response. Submit fewer identifiers.',1;
        INSERT #Registration
        SELECT a.*,m.Freshness,CONVERT(bit,CASE WHEN m.Freshness='Fresh' AND a.WasProjectedInRun=1 THEN 1 ELSE 0 END)
        FROM #MatchedRegistration m
        CROSS APPLY business.FsRegistrationAtRun(m.RunId) a
        WHERE a.RawRecordId=m.RawRecordId
        OPTION(MAXDOP 1,RECOMPILE);
    END;

    DECLARE @result nvarchar(max)=(
        SELECT @EffectiveOn AS EffectiveOn,@IncludeRegistrationEvidence AS IncludesRegistrationEvidence,
               @VerifiedOnly AS VerifiedOnly,JSON_QUERY(@pinsJson) AS Sources,
               JSON_QUERY(COALESCE((
            SELECT q.RequestId,q.IdentifierTypeCode,q.InputValue,q.NormalizedValue,q.IsValid,
                   c.EligibleSubjectCount,c.AssertionCount,c.VerifiedAssertionCount,
                   o.RegistrationCount,o.GroupCount,o.HeldCount,o.UnresolvedCount,o.AmbiguousCount,
                   CASE WHEN q.IsValid=0 THEN 'InvalidInput'
                        WHEN c.EligibleSubjectCount>1 THEN 'MultipleSubjects'
                        WHEN c.EligibleSubjectCount=1 THEN 'UniqueSubject'
                        WHEN o.AmbiguousCount>0 THEN 'AmbiguousAttribution'
                        WHEN o.GroupCount>0 AND o.IndividualCount=0 THEN 'GroupRegistrationOnly'
                        WHEN o.UnresolvedCount>0 THEN 'Unresolved'
                        WHEN o.HeldCount>0 OR o.IndividualCount>0 THEN 'ReviewOnly'
                        ELSE 'NoCurrentProjection' END AS Outcome,
                   JSON_QUERY(COALESCE((
                       SELECT a.* FROM #Assertion a
                       WHERE a.IdentifierTypeCode=q.IdentifierTypeCode AND a.IdentifierValue=q.NormalizedValue AND q.IsValid=1
                       ORDER BY a.IsEligible DESC,a.SubjectId,a.SourceCode,a.AssertionId FOR JSON PATH,INCLUDE_NULL_VALUES
                   ),N'[]')) AS Assertions,
                   JSON_QUERY(COALESCE((
                       SELECT e.*,JSON_QUERY(e.CandidatesJson) AS Alternatives,
                              JSON_QUERY((SELECT * FROM business.LastCorroboratedForClaim(e.RunId,e.RawRecordId)
                                          FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES)) AS LastCorroborated
                       FROM #Registration e
                       WHERE e.IdentifierTypeCode=q.IdentifierTypeCode AND e.IdentifierValue COLLATE DATABASE_DEFAULT=q.NormalizedValue AND q.IsValid=1
                       ORDER BY e.SourceCode,e.RawRecordId FOR JSON PATH,INCLUDE_NULL_VALUES
                   ),N'[]')) AS Registrations
            FROM #Input q
            CROSS APPLY (
                SELECT COUNT(DISTINCT CASE WHEN a.IsEligible=1 THEN a.SubjectId END) AS EligibleSubjectCount,
                       COUNT(*) AS AssertionCount,COUNT(CASE WHEN a.IsVerified=1 THEN 1 END) AS VerifiedAssertionCount
                FROM #Assertion a WHERE a.IdentifierTypeCode=q.IdentifierTypeCode AND a.IdentifierValue=q.NormalizedValue AND q.IsValid=1
            ) c
            CROSS APPLY (
                SELECT COUNT(*) AS RegistrationCount,
                       COUNT(CASE WHEN e.RelationKind='GroupMember' THEN 1 END) AS GroupCount,
                       COUNT(CASE WHEN e.RelationKind='Individual' THEN 1 END) AS IndividualCount,
                       COUNT(CASE WHEN e.AttributionStatus IN ('Limited','Review','Conflict','Excluded')
                                 OR e.AttributionStatus='Reliable' AND e.RelationKind='Individual' AND e.IsCurrentlyEligibleProjection=0 THEN 1 END) AS HeldCount,
                       COUNT(CASE WHEN e.AttributionStatus='Unmatched' THEN 1 END) AS UnresolvedCount,
                       COUNT(CASE WHEN e.AttributionStatus='Ambiguous' THEN 1 END) AS AmbiguousCount
                FROM #Registration e
                WHERE e.IdentifierTypeCode=q.IdentifierTypeCode AND e.IdentifierValue COLLATE DATABASE_DEFAULT=q.NormalizedValue AND q.IsValid=1
            ) o ORDER BY q.RequestId FOR JSON PATH,INCLUDE_NULL_VALUES
        ),N'[]')) AS Results FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES);
    IF DATALENGTH(@result)>16777216 THROW 51741,'Response exceeds the bounded result size.',1;
    EXEC business.AssertReadPins @pinsJson;
    SELECT @result AS ResultJson;
END;
GO
CREATE OR ALTER PROCEDURE business.GetSubjects
    @Inputs business.SubjectLookupInput READONLY,
    @EffectiveOn date
AS
BEGIN
    SET NOCOUNT ON;
    IF @EffectiveOn IS NULL OR (SELECT COUNT(*) FROM @Inputs)>100
        THROW 51740,'An effective date and at most 100 subject requests are required.',1;
    SELECT * INTO #Pins FROM business.vSourceFreshness;
    IF EXISTS(SELECT 1 FROM #Pins WHERE SourceCode='RPO' AND Freshness IN ('Busy','Pending'))
        THROW 51742,'RPO projection is changing. Retry after the applied checkpoint is clean.',1;
    DECLARE @pinsJson nvarchar(max)=(SELECT * FROM #Pins ORDER BY SourceCode FOR JSON PATH,INCLUDE_NULL_VALUES);
    DECLARE @result nvarchar(max)=(
        SELECT @EffectiveOn AS EffectiveOn,JSON_QUERY(@pinsJson) AS Sources,JSON_QUERY(COALESCE((
            SELECT q.RequestId,q.SubjectId,
                CONVERT(bit,CASE WHEN s.SubjectId IS NULL THEN 0 ELSE 1 END) AS Found,s.DisplayNameHint,
                JSON_QUERY(COALESCE((SELECT v.* FROM business.vSubjectSource v WHERE v.SubjectId=s.SubjectId
                            ORDER BY v.SourceCode,v.SourceEntityId FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS SourceLinks,
                JSON_QUERY(COALESCE((SELECT i.*,
                            CASE WHEN i.AssertionKind='AlgorithmicFs' THEN 'ObservationOnly' ELSE period.PeriodState END AS PeriodState,
                            f.Freshness,f.PublishedRunId
                            FROM business.vIdentifierAssertion i LEFT JOIN #Pins f ON f.SourceCode=i.SourceCode
                            CROSS APPLY business.PeriodState(i.ValidFrom,i.ValidTo,@EffectiveOn) period
                            WHERE i.SubjectId=s.SubjectId
                            ORDER BY i.IdentifierTypeCode,i.IdentifierValue,i.AssertionId FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS Identifiers,
                JSON_QUERY(COALESCE((SELECT n.* FROM business.SubjectNamesAt(s.SubjectId,@EffectiveOn) n
                            ORDER BY n.SourceCode,n.ValidFrom,n.NameId FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS Names,
                JSON_QUERY(COALESCE((SELECT n.* FROM business.SubjectLegalFormsAt(s.SubjectId,@EffectiveOn) n
                            ORDER BY n.SourceCode,n.ValidFrom,n.FormId FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS LegalForms,
                JSON_QUERY(COALESCE((SELECT n.* FROM business.SubjectLifecycleAt(s.SubjectId,@EffectiveOn) n
                            ORDER BY n.SourceCode FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS Lifecycle,
                JSON_QUERY(COALESCE((SELECT a.*,
                    JSON_QUERY(COALESCE((SELECT p.PostalOrdinal,p.PostalCode FROM business.vSeatPostalCode p
                                WHERE p.ProjectionId=a.ProjectionId AND p.AddressOrdinal=a.AddressOrdinal
                                ORDER BY p.PostalOrdinal FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS PostalCodes
                    FROM business.SubjectSeatsAt(s.SubjectId,@EffectiveOn) a
                    ORDER BY a.SourceCode,a.SourceEntityId,a.AddressOrdinal FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS Seats,
                JSON_QUERY(COALESCE((SELECT c.* FROM business.vRegisteredSeatCoverage c WHERE c.SubjectId=s.SubjectId
                            ORDER BY c.SourceCode,c.SourceEntityId FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS SeatCoverage,
                JSON_QUERY(COALESCE((SELECT z.* FROM business.vSubjectQuality z WHERE z.SubjectId=s.SubjectId
                            ORDER BY z.SourceCode,z.SignalKind,z.ObservationId FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS Quality
            FROM @Inputs q LEFT JOIN business.vSubject s ON q.SubjectId=s.SubjectId
            ORDER BY q.RequestId FOR JSON PATH,INCLUDE_NULL_VALUES
        ),N'[]')) AS Results FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES);
    IF DATALENGTH(@result)>16777216 THROW 51741,'Response exceeds the bounded result size.',1;
    EXEC business.AssertReadPins @pinsJson;
    SELECT @result AS ResultJson;
END;
GO
CREATE OR ALTER PROCEDURE business.GetStatus
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @result nvarchar(max)=(
        SELECT JSON_QUERY(COALESCE((SELECT * FROM business.vSourceFreshness ORDER BY SourceCode
                                    FOR JSON PATH,INCLUDE_NULL_VALUES),N'[]')) AS Sources
        FOR JSON PATH,WITHOUT_ARRAY_WRAPPER
    );
    SELECT @result AS ResultJson;
END;
GO

CREATE OR ALTER PROCEDURE business.GetSubjectVatRegistrations
    @SubjectId uniqueidentifier,
    @IncludeRegistrationEvidence bit=0
AS
BEGIN
    SET NOCOUNT ON;
    IF @SubjectId IS NULL OR @IncludeRegistrationEvidence IS NULL
        THROW 51740,'A subject ID and evidence scope are required.',1;
    SELECT * INTO #Pins FROM business.vSourceFreshness;
    IF EXISTS(SELECT 1 FROM #Pins WHERE SourceCode='RPO' AND Freshness IN ('Busy','Pending'))
        THROW 51742,'RPO projection is changing. Retry after the applied checkpoint is clean.',1;
    DECLARE @pinsJson nvarchar(max)=(SELECT * FROM #Pins ORDER BY SourceCode FOR JSON PATH,INCLUDE_NULL_VALUES);
    DECLARE @found bit=CASE WHEN EXISTS(SELECT 1 FROM business.vSubject WHERE SubjectId=@SubjectId) THEN 1 ELSE 0 END;
    SELECT TOP (0) a.* INTO #Registration FROM business.vCurrentFsRegistration a;
    IF @found=1 AND @IncludeRegistrationEvidence=1
    BEGIN
        DECLARE @run bigint,@freshness varchar(20);
        SELECT @run=PublishedRunId,@freshness=Freshness FROM #Pins WHERE SourceCode='FS_DPHS';

        -- Filter on the pinned decision before reading registration payload fields.
        SELECT TOP (2001) d.RawRecordId
        INTO #Matched
        FROM registry.FsDecision d
        WHERE d.SourceCode='FS_DPHS' AND d.FromRunId<=@run AND (d.UntilRunId IS NULL OR d.UntilRunId>@run)
          AND (d.CandidateSubjectId=@SubjectId OR EXISTS(
               SELECT 1 FROM OPENJSON(d.CandidatesJson) WITH(SubjectId uniqueidentifier) c WHERE c.SubjectId=@SubjectId))
        OPTION(MAXDOP 1,RECOMPILE);
        IF (SELECT COUNT(*) FROM #Matched)>2000
            THROW 51741,'Registration evidence exceeds the bounded response.',1;
        INSERT #Registration
        SELECT a.*,@freshness,CONVERT(bit,CASE WHEN @freshness='Fresh' AND a.WasProjectedInRun=1 THEN 1 ELSE 0 END)
        FROM #Matched m JOIN business.FsRegistrationAtRun(@run) a ON a.RawRecordId=m.RawRecordId
        OPTION(MAXDOP 1,RECOMPILE);
    END;

    DECLARE @result nvarchar(max)=(
        SELECT @SubjectId AS SubjectId,@found AS Found,@IncludeRegistrationEvidence AS IncludesRegistrationEvidence,
            JSON_QUERY(@pinsJson) AS Sources,
            JSON_QUERY(COALESCE((
                SELECT i.*,f.Freshness,f.PublishedRunId,
                       CONVERT(bit,CASE WHEN i.AssertionKind='AlgorithmicFs' AND f.Freshness='Fresh' THEN 1 ELSE 0 END) IsEligible
                FROM business.vIdentifierAssertion i LEFT JOIN #Pins f ON f.SourceCode=i.SourceCode
                WHERE @found=1 AND i.SubjectId=@SubjectId AND i.IdentifierTypeCode='VAT_ID'
                ORDER BY i.SourceCode,i.IdentifierValue,i.AssertionId FOR JSON PATH,INCLUDE_NULL_VALUES
            ),N'[]')) AS Assertions,
            JSON_QUERY(COALESCE((
                SELECT e.*,JSON_QUERY(e.CandidatesJson) AS Alternatives,
                       JSON_QUERY((SELECT * FROM business.LastCorroboratedForClaim(e.RunId,e.RawRecordId)
                                   FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES)) AS LastCorroborated
                FROM #Registration e ORDER BY e.RawRecordId FOR JSON PATH,INCLUDE_NULL_VALUES
            ),N'[]')) AS Registrations
        FOR JSON PATH,WITHOUT_ARRAY_WRAPPER,INCLUDE_NULL_VALUES
    );
    IF DATALENGTH(@result)>16777216 THROW 51741,'Response exceeds the bounded result size.',1;
    EXEC business.AssertReadPins @pinsJson;
    SELECT @result AS ResultJson;
END;
GO
