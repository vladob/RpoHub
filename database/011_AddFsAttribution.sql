-- FS attribution. Apply after 009 using the dedicated deployment script for operational targets.
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET XACT_ABORT ON;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' AND
    (DB_NAME()<>'RegistersRpo2_20261220' OR CONVERT(sysname,SERVERPROPERTY('ServerName'))<>N'SRVHPV'
     OR ISNULL(CONVERT(sysname,SESSION_CONTEXT(N'RpoHub.FsDeploy')),N'')<>DB_NAME())
    THROW 51300, 'Use the FS deployment script on an allowlisted database.', 1;
IF OBJECT_ID('etl.FsPublication','U') IS NULL THROW 51300, 'Apply FS ingestion first.', 1;

BEGIN TRANSACTION;
IF OBJECT_ID('etl.FsOperationalState','U') IS NULL
BEGIN
    CREATE TABLE etl.FsOperationalState (
        Id tinyint NOT NULL PRIMARY KEY CHECK(Id=1),
        Enabled bit NOT NULL
    );
    INSERT etl.FsOperationalState VALUES(1,0);
END;

IF OBJECT_ID('etl.FsMatchRun','U') IS NULL
BEGIN
    CREATE TABLE etl.FsMatchRun (
        RunId bigint IDENTITY PRIMARY KEY,
        SourceCode varchar(30) NOT NULL CHECK (SourceCode IN ('FS_DSRDP','FS_DPHS')),
        PublicationId bigint NOT NULL REFERENCES etl.FsPublication(PublicationId),
        PeerPublicationId bigint NULL REFERENCES etl.FsPublication(PublicationId),
        RpoBatchId uniqueidentifier NOT NULL REFERENCES etl.ImportBatch(Id),
        RuleVersion varchar(40) NOT NULL,
        PreviousRunId bigint NULL REFERENCES etl.FsMatchRun(RunId),
        PublishedAtUtc datetime2(3) NOT NULL,
        IsCurrent bit NOT NULL,
        ItemCount bigint NOT NULL,
        DistinctCount bigint NOT NULL,
        Opened bigint NOT NULL,
        Closed bigint NOT NULL,
        Projected bigint NOT NULL,
        UNIQUE(PublicationId,PeerPublicationId,RpoBatchId,RuleVersion)
    );
    CREATE UNIQUE INDEX UX_FsMatchRun_Current ON etl.FsMatchRun(SourceCode) WHERE IsCurrent=1;
END;

IF OBJECT_ID('registry.FsDecision','U') IS NULL
BEGIN
    CREATE TABLE registry.FsDecision (
        SourceCode varchar(30) NOT NULL CHECK (SourceCode IN ('FS_DSRDP','FS_DPHS')),
        RawRecordId bigint NOT NULL REFERENCES raw.SourceRecord(Id),
        FromRunId bigint NOT NULL REFERENCES etl.FsMatchRun(RunId),
        UntilRunId bigint NULL REFERENCES etl.FsMatchRun(RunId),
        Status varchar(12) NOT NULL CHECK(Status IN ('Reliable','Limited','Review','Conflict','Excluded','Ambiguous','Unmatched')),
        ReasonCode varchar(40) NOT NULL,
        RelationKind varchar(12) NOT NULL CHECK(RelationKind IN ('Individual','GroupMember')),
        Category varchar(16) NOT NULL,
        FormCode int NOT NULL,
        CandidateCount int NOT NULL CHECK(CandidateCount>=0),
        CandidateSubjectId uniqueidentifier NULL REFERENCES registry.Subject(Id),
        RpoRawRecordId bigint NULL REFERENCES raw.SourceRecord(Id),
        SourceWarning bit NOT NULL,
        EvidenceCode varchar(6) NOT NULL,
        CandidatesJson varchar(max) COLLATE Latin1_General_100_BIN2_UTF8 NULL,
        SubjectId AS CASE WHEN Status='Reliable' THEN CandidateSubjectId END,
        IsProjected bit NOT NULL,
        PRIMARY KEY(RawRecordId,FromRunId),
        CHECK(UntilRunId IS NULL OR UntilRunId>FromRunId),
        CHECK((CandidateCount=1 AND CandidateSubjectId IS NOT NULL AND RpoRawRecordId IS NOT NULL)
           OR (CandidateCount<>1 AND CandidateSubjectId IS NULL AND RpoRawRecordId IS NULL)),
        CHECK((CandidateCount>1 AND CandidatesJson IS NOT NULL AND ISJSON(CandidatesJson)=1)
           OR (CandidateCount<=1 AND CandidatesJson IS NULL)),
        CHECK(Status<>'Reliable' OR (CandidateCount=1 AND SourceWarning=0)),
        CHECK(IsProjected=0 OR (Status='Reliable' AND ReasonCode='Corroborated' AND RelationKind='Individual'
          AND Category='Commercial' AND FormCode IN (111,112,113,121,125,205) AND EvidenceCode='++++Y-'))
    );
    CREATE UNIQUE INDEX UX_FsDecision_Open ON registry.FsDecision(SourceCode,RawRecordId)
        INCLUDE(UntilRunId) WHERE UntilRunId IS NULL;
END;
IF NOT EXISTS(SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID('registry.SubjectIdentifier')
              AND name='IX_SubjectIdentifier_Fs')
    CREATE INDEX IX_SubjectIdentifier_Fs ON registry.SubjectIdentifier(SourceCode,IdentifierTypeCode,SubjectId,IdentifierValue)
        INCLUDE(IsVerified,ValidFrom,ValidTo,LastObservedAtUtc)
        WHERE SourceCode IN ('FS_DSRDP','FS_DPHS');
COMMIT;
GO

CREATE OR ALTER FUNCTION etl.FsOperationalEnabled()
RETURNS bit AS
BEGIN
    RETURN CASE WHEN DB_NAME()='RegistersRpo2_20261220'
        AND CONVERT(sysname,SERVERPROPERTY('ServerName'))=N'SRVHPV'
        AND EXISTS(SELECT 1 FROM etl.FsOperationalState WHERE Id=1 AND Enabled=1)
        THEN 1 ELSE 0 END;
END;
GO

-- Includes nonprojected decisions. The selection is the last fully published result per feed.
CREATE OR ALTER VIEW registry.vFsCurrentRegistration AS
SELECT h.RunId,h.RuleVersion,h.SourceCode,h.PublicationId,h.PeerPublicationId,h.RpoBatchId,b.SnapshotDate AS RpoDate,
       h.PublishedAtUtc,o.ImportFileId,o.SnapshotDate,o.RawRecordId,o.Quantity,o.ContentHash,
       d.Status,d.ReasonCode,d.RelationKind,d.Category,d.FormCode,d.CandidateCount,d.CandidateSubjectId,
       d.SubjectId,d.RpoRawRecordId,d.SourceWarning,d.EvidenceCode,d.CandidatesJson,d.IsProjected,
       j.ICO,CASE WHEN h.SourceCode='FS_DSRDP' THEN 'TAX_ID' ELSE 'VAT_ID' END AS IdentifierTypeCode,
       CASE WHEN h.SourceCode='FS_DSRDP' THEN j.DIC ELSE j.IC_DPH END AS IdentifierValue,
       j.DRUH_REG_DPH AS RegistrationKind,j.DATUM_REG,j.PLAT_DPH_OD,j.DATUM_ZMENY_DRUHU_REG,
       TRY_CONVERT(date,NULLIF(TRIM(j.DATUM_REG),''),104) AS RegisteredOn,
       TRY_CONVERT(date,NULLIF(TRIM(j.PLAT_DPH_OD),''),104) AS PayerFrom,
       TRY_CONVERT(date,NULLIF(TRIM(j.DATUM_ZMENY_DRUHU_REG),''),104) AS KindChangedOn
FROM etl.FsMatchRun h
JOIN etl.ImportBatch b ON b.Id=h.RpoBatchId
CROSS APPLY registry.FsObservation(h.PublicationId) o
JOIN registry.FsDecision d ON d.RawRecordId=o.RawRecordId AND d.SourceCode=h.SourceCode AND d.UntilRunId IS NULL
CROSS APPLY OPENJSON(o.JsonData) WITH (
    ICO nvarchar(max),DIC nvarchar(max),IC_DPH nvarchar(max),DRUH_REG_DPH nvarchar(max),
    DATUM_REG nvarchar(max),PLAT_DPH_OD nvarchar(max),DATUM_ZMENY_DRUHU_REG nvarchar(max)
) j
WHERE h.IsCurrent=1;
GO

CREATE OR ALTER FUNCTION etl.FsSelected(@Source varchar(30),@Through date)
RETURNS TABLE AS RETURN (
    SELECT TOP (1) p.PublicationId,b.SnapshotDate,p.ItemCount,p.DistinctCount,p.AcceptedAtUtc
    FROM etl.FsPublication p JOIN etl.ImportBatch b ON b.Id=p.ImportBatchId
    WHERE p.SourceCode=@Source AND b.SourceCode=@Source AND p.IsSelected=1
      AND (@Through IS NULL OR b.SnapshotDate<=@Through)
    ORDER BY b.SnapshotDate DESC
);
GO

-- Read with the registration view under READ COMMITTED SNAPSHOT or SNAPSHOT for a coherent result.
-- Freshness compares published inputs with the latest database state, as distinct from upstream availability.
CREATE OR ALTER VIEW etl.vFsAttributionFreshness AS
WITH Rpo AS
(
    SELECT TOP (1) b.Id,b.SnapshotDate,
        CONVERT(bit,CASE WHEN NOT EXISTS (
            SELECT 1 FROM etl.ImportBatch x WHERE x.SourceCode='RPO' AND x.BatchKind IN ('Initialization','Daily')
                AND (x.Status<>'Completed' OR x.AppliedAtUtc IS NULL))
          AND NOT EXISTS(SELECT 1 FROM raw.SourceRecord WHERE SourceCode='RPO' AND NormalizedAtUtc IS NULL)
          AND NOT EXISTS(SELECT 1 FROM raw.SourceRecord WHERE SourceCode='RPO' AND LegalLifecycleNormalizedAtUtc IS NULL)
          THEN 1 ELSE 0 END) AS IsClean
    FROM etl.ImportBatch b
    WHERE b.SourceCode='RPO' AND b.BatchKind IN ('Initialization','Daily')
      AND b.AppliedAtUtc IS NOT NULL AND b.Status='Completed'
    ORDER BY b.SnapshotDate DESC
)
SELECT f.SourceCode, s.PublicationId AS LatestPublicationId, s.SnapshotDate AS LatestListDate,
       s.AcceptedAtUtc AS LatestAcceptedAtUtc, p.PublicationId AS LatestEligiblePeerId,
       r.Id AS LatestRpoBatchId,r.SnapshotDate AS LatestRpoDate,ISNULL(r.IsClean,0) AS RpoClean,
       h.RunId AS PublishedRunId,h.PublicationId AS PublishedPublicationId,hs.SnapshotDate AS PublishedListDate,
       h.PeerPublicationId AS PublishedPeerId,h.RpoBatchId AS PublishedRpoBatchId,
       rb.SnapshotDate AS PublishedRpoDate,h.RuleVersion,h.PublishedAtUtc,
       CASE
         WHEN DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' AND etl.FsOperationalEnabled()=0 THEN 'Disabled'
         WHEN s.PublicationId IS NULL THEN 'NoSource'
         WHEN ISNULL(r.IsClean,0)=0 OR r.SnapshotDate<s.SnapshotDate THEN 'WaitingForRpo'
         WHEN h.RunId IS NULL THEN 'Unpublished'
         WHEN h.PublicationId<>s.PublicationId OR h.PeerPublicationId IS DISTINCT FROM p.PublicationId
           OR h.RpoBatchId<>r.Id OR h.RuleVersion<>'FS-008.1' THEN 'Stale'
         ELSE 'Fresh' END AS Freshness
FROM (VALUES ('FS_DSRDP','FS_DPHS'),('FS_DPHS','FS_DSRDP')) f(SourceCode,PeerCode)
OUTER APPLY etl.FsSelected(f.SourceCode,NULL) s
OUTER APPLY (
    SELECT * FROM etl.FsSelected(f.PeerCode,s.SnapshotDate) WHERE s.PublicationId IS NOT NULL
) p
LEFT JOIN Rpo r ON 1=1
LEFT JOIN etl.FsMatchRun h ON h.SourceCode=f.SourceCode AND h.IsCurrent=1
LEFT JOIN etl.FsPublication hp ON hp.PublicationId=h.PublicationId
LEFT JOIN etl.ImportBatch hs ON hs.Id=hp.ImportBatchId
LEFT JOIN etl.ImportBatch rb ON rb.Id=h.RpoBatchId;
GO

-- Pin or validate inputs under the same lock order. Session-private #FsStage is built outside the switch.
CREATE OR ALTER PROCEDURE etl.CheckFsInputs
    @Source varchar(30),@Publication bigint,@Peer bigint,@Rpo uniqueidentifier,@Base bigint
AS
BEGIN
    SET NOCOUNT ON;
    IF @@TRANCOUNT=0 OR @Source IS NULL OR @Source NOT IN ('FS_DSRDP','FS_DPHS')
        THROW 51301,'Expected a transaction and an FS feed.',1;
    DECLARE @rc int;
    EXEC @rc=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',@LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
    IF @rc<0 THROW 51302,'RPO synchronization busy.',1;
    EXEC @rc=sys.sp_getapplock @Resource='RpoHub:FS:FS_DPHS',@LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
    IF @rc<0 THROW 51302,'VAT import busy.',1;
    EXEC @rc=sys.sp_getapplock @Resource='RpoHub:FS:FS_DSRDP',@LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
    IF @rc<0 THROW 51302,'Income import busy.',1;
    DECLARE @D date,@Other varchar(30)=IIF(@Source='FS_DPHS','FS_DSRDP','FS_DPHS');
    SELECT @D=SnapshotDate FROM etl.FsSelected(@Source,NULL) WHERE PublicationId=@Publication;
    IF @D IS NULL OR ISNULL(@Peer,0)<>ISNULL((SELECT PublicationId FROM etl.FsSelected(@Other,@D)),0)
       OR ISNULL(@Base,0)<>ISNULL((SELECT RunId FROM etl.FsMatchRun WHERE SourceCode=@Source AND IsCurrent=1),0)
        THROW 51303,'Stale FS publication, peer or previous run.',1;
    IF @Rpo IS NULL OR NOT EXISTS (
        SELECT 1 FROM etl.ImportBatch b WHERE Id=@Rpo AND SourceCode='RPO' AND SnapshotDate>=@D
          AND BatchKind IN ('Initialization','Daily') AND AppliedAtUtc IS NOT NULL AND Status='Completed'
          AND NOT EXISTS(SELECT 1 FROM etl.ImportBatch x WHERE x.SourceCode='RPO'
             AND x.BatchKind IN ('Initialization','Daily')
             AND (x.Status<>'Completed' OR x.AppliedAtUtc IS NULL OR x.SnapshotDate>b.SnapshotDate)))
       OR EXISTS(SELECT 1 FROM raw.SourceRecord WHERE SourceCode='RPO' AND NormalizedAtUtc IS NULL)
       OR EXISTS(SELECT 1 FROM raw.SourceRecord WHERE SourceCode='RPO' AND LegalLifecycleNormalizedAtUtc IS NULL)
        THROW 51304,'Stale, incomplete or lagging RPO checkpoint.',1;
END;
GO

CREATE OR ALTER PROCEDURE etl.PublishFsDecisions
    @Source varchar(30),@Publication bigint,@Peer bigint,@Rpo uniqueidentifier,@Base bigint,@Version varchar(40)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @@TRANCOUNT<>0 OR (DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' AND etl.FsOperationalEnabled()=0)
        THROW 51300,'Expected an enabled FS target and no ambient transaction.',1;
    IF @Version IS NULL OR @Version<>'FS-008.1'
        THROW 51300,'Attribution publisher version differs from the deployed rules.',1;
    DECLARE @Resource nvarchar(255)=CONCAT('RpoHub:FS:Match:',@Source);
    IF ISNULL(APPLOCK_MODE('public',@Resource,'Session'),'')<>'Exclusive'
        THROW 51305,'Missing attribution lock.',1;

    DECLARE @Type varchar(30)=IIF(@Source='FS_DPHS','VAT_ID','TAX_ID'),
            @Items bigint,@Distinct bigint,@At datetime2(3),@Run bigint,@OldPublication bigint;
    SELECT @Items=ItemCount,@Distinct=DistinctCount,@At=AcceptedAtUtc
    FROM etl.FsPublication WHERE PublicationId=@Publication AND SourceCode=@Source;
    SELECT @OldPublication=PublicationId FROM etl.FsMatchRun WHERE RunId=@Base;

    -- Each staged row is a decision on one canonical payload, not one duplicate occurrence.
    IF @Items IS NULL OR NOT EXISTS (
        SELECT COUNT_BIG(*) FROM #FsStage HAVING COUNT_BIG(*)=@Distinct AND SUM(CONVERT(bigint,Quantity))=@Items)
       OR EXISTS (
        SELECT 1 FROM raw.FsMembership m LEFT JOIN #FsStage n ON n.RawRecordId=m.RawRecordId
        WHERE m.SourceCode=@Source AND m.FromPublicationId<=@Publication
          AND (m.UntilPublicationId IS NULL OR m.UntilPublicationId>@Publication)
          AND (n.RawRecordId IS NULL OR n.Quantity<>m.Quantity))
       OR (SELECT COUNT_BIG(*) FROM raw.FsMembership m WHERE m.SourceCode=@Source AND m.FromPublicationId<=@Publication
              AND (m.UntilPublicationId IS NULL OR m.UntilPublicationId>@Publication))<>@Distinct
        THROW 51306,'FS stage does not cover the pinned membership.',1;

    IF EXISTS (
        SELECT 1 FROM #FsStage n CROSS APPLY (
            SELECT COUNT(*) AS N,COUNT(DISTINCT j.SubjectId) AS Subjects,COUNT(j.RawId) AS Pointers
            FROM OPENJSON(n.CandidatesJson) WITH(SubjectId uniqueidentifier,RawId bigint) j
        ) c WHERE n.CandidateCount>1 AND (n.CandidateCount<>c.N OR n.CandidateCount<>c.Subjects OR n.CandidateCount<>c.Pointers))
        THROW 51307,'Incomplete candidate evidence.',1;

    -- Projection is a strict, source-owned subset. Resolve values from authoritative JSON.
    CREATE TABLE #Wanted(SubjectId uniqueidentifier NOT NULL,IdentifierValue nvarchar(100) COLLATE DATABASE_DEFAULT NOT NULL,
                         PRIMARY KEY(SubjectId,IdentifierValue));
    SELECT n.RawRecordId,n.CandidateSubjectId AS SubjectId,
           TRIM(CASE WHEN @Source='FS_DPHS' THEN JSON_VALUE(r.JsonData,'$.IC_DPH') ELSE JSON_VALUE(r.JsonData,'$.DIC') END)
              COLLATE DATABASE_DEFAULT AS Tax,
           JSON_VALUE(r.JsonData,'$.DRUH_REG_DPH') AS Kind
    INTO #Qualified
    FROM #FsStage n JOIN raw.SourceRecord r ON r.Id=n.RawRecordId AND r.SourceCode=@Source
    WHERE n.IsProjected=1
    OPTION(MAXDOP 1,RECOMPILE);
    IF EXISTS(SELECT 1 FROM #Qualified WHERE Tax IS NULL OR
       (@Source='FS_DSRDP' AND (LEN(Tax)<>10 OR Tax COLLATE Latin1_General_100_BIN2 LIKE '%[^0-9]%')) OR
       (@Source='FS_DPHS' AND (Kind IS NULL OR TRIM(Kind) NOT IN (N'§4',N'§5',N'§7',N'§7a')
           OR LEN(Tax)<>12 OR LEFT(Tax,2) COLLATE Latin1_General_100_BIN2<>'SK'
           OR RIGHT(Tax,10) COLLATE Latin1_General_100_BIN2 LIKE '%[^0-9]%')))
        THROW 51308,'Invalid individual identifier or group VAT projection.',1;
    INSERT #Wanted SELECT DISTINCT SubjectId,Tax FROM #Qualified OPTION(MAXDOP 1);
    DECLARE @Projected bigint=ROWCOUNT_BIG();

    -- Compare nullable evidence as a tuple, including the complete sorted competitor list.
    CREATE TABLE #Delta(RawRecordId bigint PRIMARY KEY,DoClose bit NOT NULL,DoOpen bit NOT NULL);
    INSERT #Delta
    SELECT COALESCE(d.RawRecordId,n.RawRecordId),IIF(d.RawRecordId IS NULL,0,1),IIF(n.RawRecordId IS NULL,0,1)
    FROM (SELECT * FROM registry.FsDecision WHERE SourceCode=@Source AND UntilRunId IS NULL) d
    FULL JOIN #FsStage n ON n.RawRecordId=d.RawRecordId
    WHERE d.RawRecordId IS NULL OR n.RawRecordId IS NULL OR
       d.Status<>n.Status OR d.ReasonCode<>n.ReasonCode OR d.RelationKind<>n.RelationKind OR
       d.Category<>n.Category OR d.FormCode<>n.FormCode OR d.CandidateCount<>n.CandidateCount OR
       d.CandidateSubjectId IS DISTINCT FROM n.CandidateSubjectId OR
       d.RpoRawRecordId IS DISTINCT FROM n.RpoRawRecordId OR d.SourceWarning<>n.SourceWarning OR
       d.EvidenceCode<>n.EvidenceCode OR d.CandidatesJson IS DISTINCT FROM n.CandidatesJson OR d.IsProjected<>n.IsProjected
    OPTION(MAXDOP 1,RECOMPILE);

    DECLARE @Opened bigint,@Closed bigint,@Inserted bigint,@Removed bigint,@Refreshed bigint=0;
    SELECT @Opened=COUNT_BIG(CASE WHEN DoOpen=1 THEN 1 END),@Closed=COUNT_BIG(CASE WHEN DoClose=1 THEN 1 END) FROM #Delta;

    DECLARE @Start datetime2(7)=SYSUTCDATETIME();
    BEGIN TRANSACTION;
    EXEC etl.CheckFsInputs @Source,@Publication,@Peer,@Rpo,@Base;
    IF EXISTS(SELECT 1 FROM registry.SubjectIdentifier WHERE SourceCode=@Source AND IdentifierTypeCode=@Type
         AND (IsVerified=1 OR ValidFrom IS NOT NULL OR ValidTo IS NOT NULL))
        THROW 51309,'Protected identifiers in FS projection namespace.',1;
    UPDATE etl.FsMatchRun SET IsCurrent=0 WHERE RunId=@Base;
    INSERT etl.FsMatchRun(SourceCode,PublicationId,PeerPublicationId,RpoBatchId,RuleVersion,
        PreviousRunId,PublishedAtUtc,IsCurrent,ItemCount,DistinctCount,Opened,Closed,Projected)
    VALUES(@Source,@Publication,@Peer,@Rpo,@Version,@Base,SYSUTCDATETIME(),1,@Items,@Distinct,@Opened,@Closed,@Projected);
    SET @Run=SCOPE_IDENTITY();

    UPDATE d SET UntilRunId=@Run FROM registry.FsDecision d JOIN #Delta c ON c.RawRecordId=d.RawRecordId
    WHERE c.DoClose=1 AND d.SourceCode=@Source AND d.UntilRunId IS NULL OPTION(MAXDOP 1,RECOMPILE);
    IF ROWCOUNT_BIG()<>@Closed THROW 51310,'Closure count mismatch.',1;
    INSERT registry.FsDecision(SourceCode,RawRecordId,FromRunId,Status,ReasonCode,RelationKind,Category,FormCode,
        CandidateCount,CandidateSubjectId,RpoRawRecordId,SourceWarning,EvidenceCode,CandidatesJson,IsProjected)
    SELECT @Source,n.RawRecordId,@Run,n.Status,n.ReasonCode,n.RelationKind,n.Category,n.FormCode,
        n.CandidateCount,n.CandidateSubjectId,n.RpoRawRecordId,n.SourceWarning,n.EvidenceCode,n.CandidatesJson,n.IsProjected
    FROM #FsStage n JOIN #Delta c ON c.RawRecordId=n.RawRecordId WHERE c.DoOpen=1 OPTION(MAXDOP 1,RECOMPILE);
    IF ROWCOUNT_BIG()<>@Opened THROW 51310,'Opening count mismatch.',1;
    IF (SELECT COUNT_BIG(*) FROM registry.FsDecision WHERE SourceCode=@Source AND UntilRunId IS NULL)<>@Distinct
        THROW 51310,'Current decision count mismatch.',1;

    DELETE i FROM registry.SubjectIdentifier i
    WHERE i.SourceCode=@Source AND i.IdentifierTypeCode=@Type
      AND NOT EXISTS(SELECT 1 FROM #Wanted w WHERE w.SubjectId=i.SubjectId AND w.IdentifierValue=i.IdentifierValue)
    OPTION(MAXDOP 1,RECOMPILE);
    SET @Removed=ROWCOUNT_BIG();
    IF @OldPublication<>@Publication
    BEGIN
        UPDATE registry.SubjectIdentifier SET LastObservedAtUtc=@At
        WHERE SourceCode=@Source AND IdentifierTypeCode=@Type AND LastObservedAtUtc<@At
        OPTION(MAXDOP 1,RECOMPILE);
        SET @Refreshed=ROWCOUNT_BIG();
    END;
    INSERT registry.SubjectIdentifier(SubjectId,IdentifierTypeCode,IdentifierValue,SourceCode,
        IsVerified,FirstObservedAtUtc,LastObservedAtUtc,ValidFrom,ValidTo)
    SELECT w.SubjectId,@Type,w.IdentifierValue,@Source,0,@At,@At,NULL,NULL FROM #Wanted w
    WHERE NOT EXISTS(SELECT 1 FROM registry.SubjectIdentifier i WHERE i.SubjectId=w.SubjectId
          AND i.IdentifierTypeCode=@Type AND i.SourceCode=@Source AND i.IdentifierValue=w.IdentifierValue)
    OPTION(MAXDOP 1,RECOMPILE);
    SET @Inserted=ROWCOUNT_BIG();
    IF (SELECT COUNT_BIG(*) FROM registry.SubjectIdentifier WHERE SourceCode=@Source AND IdentifierTypeCode=@Type)<>@Projected
        THROW 51310,'Projection count mismatch.',1;
    UPDATE etl.FsMatchRun SET PublishedAtUtc=SYSUTCDATETIME() WHERE RunId=@Run;
    COMMIT;
    SELECT @Run AS RunId,@Opened AS Opened,@Closed AS Closed,@Projected AS Projected,
           @Inserted AS Added,@Removed AS Removed,@Refreshed AS Refreshed,
           DATEDIFF_BIG(millisecond,@Start,SYSUTCDATETIME()) AS TransactionMs;
END;
GO
