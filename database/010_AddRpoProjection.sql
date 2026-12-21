-- Additive, after 008. Does not read the archive or launch a backfill.
SET XACT_ABORT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
IF COL_LENGTH('etl.ImportBatch','AppliedAtUtc') IS NULL
    THROW 51200, 'Install the incremental schema first.', 1;
BEGIN TRANSACTION;

IF OBJECT_ID('registry.RpoProjection','U') IS NULL
CREATE TABLE registry.RpoProjection (
    ProjectionId bigint IDENTITY PRIMARY KEY,
    SourceCode varchar(30) NOT NULL CHECK (SourceCode='RPO'),
    SourceEntityId varchar(100) NOT NULL,
    ProjectedRawRecordId bigint NOT NULL REFERENCES raw.SourceRecord(Id),
    SchemaVersion smallint NOT NULL,
    ProjectedAtUtc datetime2(3) NOT NULL,
    UNIQUE (SourceCode, SourceEntityId),
    FOREIGN KEY (SourceCode, SourceEntityId) REFERENCES registry.SourceRecord(SourceCode, SourceEntityId)
);

IF OBJECT_ID('registry.RpoRegister','U') IS NULL
CREATE TABLE registry.RpoRegister (
    ProjectionId bigint PRIMARY KEY REFERENCES registry.RpoProjection(ProjectionId),
    Code nvarchar(100) NULL, CodelistCode nvarchar(100) NULL, Label nvarchar(max) NULL
);

IF OBJECT_ID('registry.RpoRegistrationOffice','U') IS NULL
CREATE TABLE registry.RpoRegistrationOffice (
    ProjectionId bigint NOT NULL REFERENCES registry.RpoRegister(ProjectionId) ON DELETE CASCADE,
    Ordinal int NOT NULL CHECK (Ordinal >= 0),
    [Value] nvarchar(max) NULL,
    ValidFrom date NULL, ValidTo date NULL,
    ValidFromInvalid bit NOT NULL, ValidToInvalid bit NOT NULL,
    PRIMARY KEY (ProjectionId, Ordinal)
);

IF OBJECT_ID('registry.RpoRegistrationNumber','U') IS NULL
CREATE TABLE registry.RpoRegistrationNumber (
    ProjectionId bigint NOT NULL REFERENCES registry.RpoRegister(ProjectionId) ON DELETE CASCADE,
    Ordinal int NOT NULL CHECK (Ordinal >= 0),
    [Value] nvarchar(max) NULL,
    ValidFrom date NULL, ValidTo date NULL,
    ValidFromInvalid bit NOT NULL, ValidToInvalid bit NOT NULL,
    PRIMARY KEY (ProjectionId, Ordinal)
);

IF OBJECT_ID('registry.RpoSeatAddress','U') IS NULL
CREATE TABLE registry.RpoSeatAddress (
    ProjectionId bigint NOT NULL REFERENCES registry.RpoProjection(ProjectionId),
    AddressOrdinal int NOT NULL CHECK (AddressOrdinal >= 0),
    ValidFrom date NULL, ValidTo date NULL,
    ValidFromInvalid bit NOT NULL, ValidToInvalid bit NOT NULL,
    FormattedAddress nvarchar(max) NULL, Street nvarchar(max) NULL,
    RegNumberText nvarchar(100) NULL, BuildingNumber nvarchar(100) NULL, BuildingIndex nvarchar(100) NULL,
    MunicipalityCode nvarchar(100) NULL, MunicipalityListCode nvarchar(100) NULL, MunicipalityLabel nvarchar(max) NULL,
    DistrictCode nvarchar(100) NULL, DistrictListCode nvarchar(100) NULL, DistrictLabel nvarchar(max) NULL,
    CountryCode nvarchar(100) NULL, CountryListCode nvarchar(100) NULL, CountryLabel nvarchar(max) NULL,
    PRIMARY KEY (ProjectionId, AddressOrdinal)
);

IF OBJECT_ID('registry.RpoSeatPostalCode','U') IS NULL
CREATE TABLE registry.RpoSeatPostalCode (
    ProjectionId bigint NOT NULL, AddressOrdinal int NOT NULL,
    PostalOrdinal int NOT NULL CHECK (PostalOrdinal >= 0),
    PostalCode nvarchar(100) NOT NULL,
    PRIMARY KEY (ProjectionId, AddressOrdinal, PostalOrdinal),
    FOREIGN KEY (ProjectionId, AddressOrdinal)
        REFERENCES registry.RpoSeatAddress(ProjectionId, AddressOrdinal) ON DELETE CASCADE
);

IF OBJECT_ID('etl.RpoProjectionState','U') IS NULL
BEGIN
    CREATE TABLE etl.RpoProjectionState (
        SourceCode varchar(30) PRIMARY KEY CHECK (SourceCode='RPO'),
        SchemaVersion smallint NOT NULL,
        Status varchar(10) NOT NULL CHECK (Status IN ('Empty','Building','Ready')),
        CoveredBatchId uniqueidentifier NULL REFERENCES etl.ImportBatch(Id),
        TargetBatchId uniqueidentifier NULL REFERENCES etl.ImportBatch(Id),
        AfterSourceEntityId varchar(100) NULL,
        UpdatedAtUtc datetime2(3) NOT NULL,
        CHECK ((Status='Ready' AND CoveredBatchId IS NOT NULL AND TargetBatchId IS NULL)
            OR (Status='Building' AND TargetBatchId IS NOT NULL)
            OR (Status='Empty' AND CoveredBatchId IS NULL AND TargetBatchId IS NULL))
    );
    INSERT etl.RpoProjectionState(SourceCode,SchemaVersion,Status,UpdatedAtUtc)
    VALUES('RPO',1,'Empty',SYSUTCDATETIME());
END;
COMMIT;
GO
-- NULL batch: explicit backfill, one short shared lock per chunk.
-- Non-NULL: only the sync owner can apply a new batch, including initialization.
CREATE OR ALTER PROCEDURE etl.ProjectRpoChunk
    @BatchId uniqueidentifier = NULL,
    @ChunkSize int = 250,
    @Projected int OUTPUT,
    @Complete bit OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET ANSI_WARNINGS ON;
    IF @@TRANCOUNT <> 0 OR @ChunkSize IS NULL OR @ChunkSize NOT BETWEEN 1 AND 5000
        THROW 51201, 'Use standalone projection chunks of 1 to 5000 entities.', 1;
    DECLARE @apply bit = IIF(@BatchId IS NULL,0,1), @lock int,
            @covered uniqueidentifier, @target uniqueidentifier, @after varchar(100),
            @date date, @kind varchar(20), @file uniqueidentifier, @expected bigint,
            @now datetime2(3) = SYSUTCDATETIME();
    SELECT @Projected=0, @Complete=0;
    BEGIN TRANSACTION;
    IF @apply=0
    BEGIN
        EXEC @lock=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
            @LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
        IF @lock < 0 THROW 51202, 'Sync busy. Resume backfill after it finishes.', 1;
    END
    ELSE IF ISNULL(APPLOCK_MODE('public','RpoHub:RPO:Sync','Session'),'') <> 'Exclusive'
        THROW 51203, 'Applying an export requires the synchronization session lock.', 1;

    SELECT @covered=CoveredBatchId, @target=TargetBatchId, @after=AfterSourceEntityId
    FROM etl.RpoProjectionState WITH (UPDLOCK,HOLDLOCK)
    WHERE SourceCode='RPO' AND SchemaVersion=1;
    IF @@ROWCOUNT <> 1 THROW 51204, 'Unexpected RPO projection schema version.', 1;

    IF @apply=0
    BEGIN
        IF EXISTS (SELECT 1 FROM etl.ImportBatch WHERE SourceCode='RPO'
                   AND BatchKind IN ('Initialization','Daily') AND (AppliedAtUtc IS NULL OR Status<>'Completed'))
            THROW 51205, 'Finish outstanding RPO imports before backfilling.', 1;
        SELECT TOP (1) @BatchId=Id FROM etl.ImportBatch WHERE SourceCode='RPO'
            AND BatchKind IN ('Initialization','Daily') ORDER BY SnapshotDate DESC;
        IF @BatchId IS NULL THROW 51206, 'No applied RPO baseline.', 1;
        IF @covered=@BatchId AND @target IS NULL
        BEGIN
            SET @Complete=1;
            COMMIT;
            RETURN;
        END;
    END
    ELSE
    BEGIN
        SELECT @date=SnapshotDate,@kind=BatchKind FROM etl.ImportBatch
        WHERE Id=@BatchId AND SourceCode='RPO' AND AppliedAtUtc IS NULL
            AND ((BatchKind='Initialization' AND Status='Completed') OR (BatchKind='Daily' AND Status='Started'));
        IF @date IS NULL THROW 51207, 'Invalid RPO export for projection.', 1;
        IF @kind='Daily'
        BEGIN
            IF NOT EXISTS (SELECT 1 FROM etl.ImportBatch WHERE Id=@covered AND SourceCode='RPO'
                           AND SnapshotDate=DATEADD(day,-1,@date) AND AppliedAtUtc IS NOT NULL)
                THROW 51208, 'Prior RPO projection checkpoint missing. Complete backfill first.', 1;
            SELECT @file=Id,@expected=[RowCount] FROM etl.ImportFile WHERE ImportBatchId=@BatchId
                AND SourceCode='RPO' AND BatchKind='Daily' AND Status='Imported';
            IF @@ROWCOUNT<>1 OR @expected IS NULL THROW 51209, 'Daily import is not complete.', 1;
        END;
    END;

    -- A newer export may have landed between backfill chunks. Restart the key
    -- walk at that boundary, skipping exact pointer/version matches.
    IF @target IS NULL OR @target<>@BatchId
    BEGIN
        SET @after=NULL;
        IF EXISTS(SELECT 1 FROM raw.SourceRecord WHERE SourceCode='RPO' AND NormalizedAtUtc IS NULL)
           OR EXISTS(SELECT 1 FROM raw.SourceRecord WHERE SourceCode='RPO' AND LegalLifecycleNormalizedAtUtc IS NULL)
            THROW 51019, 'Normalization still pending. Resume this export.', 1;
    END;

    CREATE TABLE #Keys (
        Entity varchar(100) COLLATE DATABASE_DEFAULT PRIMARY KEY, RawId bigint NOT NULL
    );
    IF @file IS NULL
        INSERT #Keys
        SELECT TOP (@ChunkSize) SourceEntityId,CurrentRawRecordId
        FROM registry.SourceRecord
        WHERE SourceCode='RPO' AND (@after IS NULL OR SourceEntityId>@after)
        ORDER BY SourceEntityId OPTION(RECOMPILE);
    ELSE
        INSERT #Keys
        SELECT TOP (@ChunkSize) SourceEntityId,Id
        FROM raw.SourceRecord
        WHERE ImportFileId=@file AND SourceCode='RPO' AND (@after IS NULL OR SourceEntityId>@after)
        ORDER BY SourceEntityId OPTION(RECOMPILE);

    IF NOT EXISTS (SELECT 1 FROM #Keys)
    BEGIN
        IF @file IS NULL
        BEGIN
            -- Coverage normally has zero mismatches. A row goal previously
            -- chose a nested loop that scanned the projection for every mapping.
            -- Aggregate over a hash join to read each input once.
            DECLARE @mismatches bigint;
            SELECT @mismatches=COUNT_BIG(*)
            FROM registry.SourceRecord s
            LEFT JOIN registry.RpoProjection p
                ON p.SourceCode=s.SourceCode AND p.SourceEntityId=s.SourceEntityId
            WHERE s.SourceCode='RPO' AND (s.IsCurrent=0 OR s.SubjectId IS NULL OR p.ProjectionId IS NULL
                OR p.ProjectedRawRecordId<>s.CurrentRawRecordId OR p.SchemaVersion<>1)
            OPTION (HASH JOIN, MAXDOP 2);
            IF @mismatches<>0 THROW 51210, 'Incomplete baseline projection.', 1;
        END
        ELSE IF (SELECT COUNT_BIG(*) FROM raw.SourceRecord r
                 JOIN registry.SourceRecord s ON s.SourceCode=r.SourceCode AND s.SourceEntityId=r.SourceEntityId
                     AND s.CurrentRawRecordId=r.Id AND s.IsCurrent=1 AND s.SubjectId IS NOT NULL
                 JOIN registry.RpoProjection p ON p.SourceCode=s.SourceCode AND p.SourceEntityId=s.SourceEntityId
                     AND p.ProjectedRawRecordId=r.Id AND p.SchemaVersion=1
                 WHERE r.ImportFileId=@file AND r.SourceCode='RPO')<>@expected
            THROW 51211, 'Incomplete daily projection.', 1;

        IF @apply=1
        BEGIN
            UPDATE etl.ImportBatch SET AppliedAtUtc=@now, Status='Completed',CompletedAtUtc=COALESCE(CompletedAtUtc,@now)
            WHERE Id=@BatchId AND AppliedAtUtc IS NULL;
            IF @@ROWCOUNT<>1 THROW 51020, 'Unexpected checkpoint state.', 1;
        END;
        UPDATE etl.RpoProjectionState SET Status='Ready',CoveredBatchId=@BatchId,
            TargetBatchId=NULL, AfterSourceEntityId=NULL, UpdatedAtUtc=@now WHERE SourceCode='RPO';
        SET @Complete=1;
        COMMIT;
        RETURN;
    END;

    SELECT @after=MAX(Entity) FROM #Keys;
    DELETE k FROM #Keys k JOIN registry.RpoProjection p ON p.SourceCode='RPO'
        AND p.SourceEntityId=k.Entity AND p.ProjectedRawRecordId=k.RawId AND p.SchemaVersion=1;
    SELECT @Projected=COUNT(*) FROM #Keys;

    CREATE TABLE #Work (
        Entity varchar(100) COLLATE DATABASE_DEFAULT PRIMARY KEY, RawId bigint NOT NULL,
        ProjectionId bigint NULL, JsonData nvarchar(max) NOT NULL
    );
    INSERT #Work
    SELECT k.Entity,k.RawId,p.ProjectionId,CONVERT(nvarchar(max),r.JsonData)
    FROM #Keys k
    JOIN registry.SourceRecord s ON s.SourceCode='RPO' AND s.SourceEntityId=k.Entity
        AND s.IsCurrent=1 AND s.SubjectId IS NOT NULL AND s.CurrentRawRecordId=k.RawId
    JOIN raw.SourceRecord r ON r.Id=k.RawId AND r.SourceCode='RPO' AND r.SourceEntityId=k.Entity
        AND r.NormalizedAtUtc IS NOT NULL AND r.LegalLifecycleNormalizedAtUtc IS NOT NULL
    JOIN etl.ImportFile f ON f.Id=r.ImportFileId AND f.SourceCode='RPO' AND f.Status='Imported'
    LEFT JOIN registry.RpoProjection p ON p.SourceCode='RPO' AND p.SourceEntityId=k.Entity
    OPTION(RECOMPILE);
    IF @@ROWCOUNT<>@Projected THROW 51212, 'Missing current RPO mapping or incomplete normalization.', 1;

    -- Validate collection boundaries before expansion. Optional nulls are absent.
    CREATE TABLE #Containers (RawId bigint, Kind char(1), NodeType int, Payload nvarchar(max),
        PRIMARY KEY(RawId,Kind));
    INSERT #Containers
    SELECT w.RawId,IIF(j.[key]='addresses','A','R'),j.type,j.value
    FROM #Work w CROSS APPLY OPENJSON(w.JsonData) j
    WHERE j.[key] IN ('sourceRegister','addresses') AND j.type<>0;
    IF EXISTS (SELECT 1 FROM #Containers WHERE NodeType<>IIF(Kind='R',5,4))
        THROW 51213, 'Invalid RPO register or address shape.', 1;
    INSERT #Containers
    SELECT c.RawId,IIF(j.[key]='registrationOffices','O','N'),j.type,j.value
    FROM #Containers c CROSS APPLY OPENJSON(c.Payload) j
    WHERE c.Kind='R' AND j.[key] IN ('registrationOffices','registrationNumbers') AND j.type<>0;
    IF EXISTS (SELECT 1 FROM #Containers WHERE Kind IN ('O','N') AND NodeType<>4)
        THROW 51214, 'Invalid registration collection.', 1;

    CREATE TABLE #Entries (RawId bigint, Kind char(1), Ordinal int, NodeType int, Payload nvarchar(max),
        PRIMARY KEY(RawId,Kind,Ordinal));
    INSERT #Entries
    SELECT c.RawId,c.Kind,CONVERT(int,j.[key]),j.type,j.value
    FROM #Containers c CROSS APPLY OPENJSON(c.Payload) j WHERE c.Kind<>'R';
    IF EXISTS (SELECT 1 FROM #Entries WHERE NodeType<>5)
        THROW 51215, 'Expected a registration or address object.', 1;

    -- Keep independent ordinal domains. O and N are not pairs.
    SELECT e.RawId,e.Kind,e.Ordinal,v.[value],
        CASE WHEN d.StartInvalid=0 THEN d.StartDate END AS ValidFrom,
        CASE WHEN d.EndInvalid=0 THEN d.EndDate END AS ValidTo,
        d.StartInvalid,d.EndInvalid
    INTO #Periods
    FROM #Entries e
    CROSS APPLY OPENJSON(e.Payload) WITH
        (validFrom nvarchar(max),validTo nvarchar(max),[value] nvarchar(max)) v
    CROSS APPLY (SELECT TRY_CONVERT(date,v.validFrom,23),TRY_CONVERT(date,v.validTo,23)) t(a,b)
    CROSS APPLY (SELECT t.a,t.b,
        IIF(v.validFrom IS NULL OR (DATALENGTH(v.validFrom)=20 AND CONVERT(nvarchar(10),t.a,23)=v.validFrom),0,1),
        IIF(v.validTo IS NULL OR (DATALENGTH(v.validTo)=20 AND CONVERT(nvarchar(10),t.b,23)=v.validTo),0,1)
    ) d(StartDate,EndDate,StartInvalid,EndInvalid);

    IF EXISTS (SELECT 1 FROM #Entries e CROSS APPLY OPENJSON(e.Payload) j
    WHERE j.type<>0 AND (
        (e.Kind='A' AND j.[key] IN ('postalCodes','municipality','country','district')
            AND j.type<>IIF(j.[key]='postalCodes',4,5))
        OR (j.[key] IN ('validFrom','validTo') AND j.type<>1)
        OR (e.Kind IN ('N','O') AND j.[key]='value' AND j.type<>1)
        OR (e.Kind='A' AND j.[key] IN ('formatedAddress','street','regNumber','buildingNumber','buildingIndex') AND j.type NOT IN (1,2))
        OR (e.Kind='A' AND j.[key] IN ('regNumber','buildingNumber','buildingIndex') AND DATALENGTH(j.value)>200)
    ))
        THROW 51216, 'Unexpected RPO property type.', 1;
    IF EXISTS (SELECT 1 FROM #Containers c CROSS APPLY OPENJSON(c.Payload) j
               WHERE c.Kind='R' AND j.[key]='value' AND j.type NOT IN (0,5))
        THROW 51217, 'Unexpected register value type.', 1;

    -- Lax JSON paths return NULL for a nested object in a scalar slot.
    -- Reject that corruption (and overlength tokens) instead of erasing values.
    IF EXISTS (
        SELECT 1
        FROM (
            SELECT Payload FROM #Entries WHERE Kind='A'
            UNION ALL SELECT Payload FROM #Containers WHERE Kind='R'
        ) s
        CROSS APPLY OPENJSON(s.Payload) x
        CROSS APPLY OPENJSON(CASE WHEN x.type=5 THEN x.value ELSE N'{}' END) v
        WHERE x.[key] IN ('municipality','country','district','value')
          AND ((v.[key] IN ('code','codelistCode','value') AND v.type NOT IN (0,1))
               OR (v.[key] IN ('code','codelistCode') AND DATALENGTH(v.value)>200))
    ) THROW 51221, 'Invalid code-list entry.', 1;

    SELECT e.RawId,e.Ordinal,CONVERT(int,j.[key]) AS PostalOrdinal,j.type,j.value
    INTO #Postal FROM #Entries e CROSS APPLY OPENJSON(e.Payload,'$.postalCodes') j WHERE e.Kind='A';
    IF EXISTS (SELECT 1 FROM #Postal WHERE type<>1 OR DATALENGTH(value)>200)
        THROW 51218, 'Invalid postal code element.', 1;

    -- All replacement writes, raw pointers and the keyset cursor commit together.
    DELETE a FROM registry.RpoSeatAddress a JOIN #Work w ON w.ProjectionId=a.ProjectionId;
    DELETE r FROM registry.RpoRegister r JOIN #Work w ON w.ProjectionId=r.ProjectionId;
    UPDATE p SET ProjectedRawRecordId=w.RawId,SchemaVersion=1,ProjectedAtUtc=@now
    FROM registry.RpoProjection p JOIN #Work w ON w.ProjectionId=p.ProjectionId;
    INSERT registry.RpoProjection(SourceCode,SourceEntityId,ProjectedRawRecordId,SchemaVersion,ProjectedAtUtc)
    SELECT 'RPO',Entity,RawId,1,@now FROM #Work WHERE ProjectionId IS NULL;
    UPDATE w SET ProjectionId=p.ProjectionId
    FROM #Work w JOIN registry.RpoProjection p ON p.SourceCode='RPO' AND p.SourceEntityId=w.Entity
    WHERE w.ProjectionId IS NULL;

    INSERT registry.RpoRegister(ProjectionId,Code,CodelistCode,Label)
    SELECT w.ProjectionId,v.code,v.codelistCode,v.label
    FROM #Containers c JOIN #Work w ON w.RawId=c.RawId
    CROSS APPLY OPENJSON(c.Payload) WITH (code nvarchar(max) '$.value.code',
        codelistCode nvarchar(max) '$.value.codelistCode',label nvarchar(max) '$.value.value') v
    WHERE c.Kind='R';

    INSERT registry.RpoRegistrationOffice(ProjectionId,Ordinal,[Value],ValidFrom,ValidTo,ValidFromInvalid,ValidToInvalid)
    SELECT w.ProjectionId,p.Ordinal,p.[value],p.ValidFrom,p.ValidTo,p.StartInvalid,p.EndInvalid
    FROM #Periods p JOIN #Work w ON w.RawId=p.RawId WHERE p.Kind='O';
    INSERT registry.RpoRegistrationNumber(ProjectionId,Ordinal,[Value],ValidFrom,ValidTo,ValidFromInvalid,ValidToInvalid)
    SELECT w.ProjectionId,p.Ordinal,p.[value],p.ValidFrom,p.ValidTo,p.StartInvalid,p.EndInvalid
    FROM #Periods p JOIN #Work w ON w.RawId=p.RawId WHERE p.Kind='N';
    INSERT registry.RpoSeatAddress(ProjectionId,AddressOrdinal,ValidFrom,ValidTo,ValidFromInvalid,ValidToInvalid,
        FormattedAddress,Street,RegNumberText,BuildingNumber,BuildingIndex,
        MunicipalityCode,MunicipalityListCode,MunicipalityLabel,DistrictCode,DistrictListCode,DistrictLabel,
        CountryCode,CountryListCode,CountryLabel)
    SELECT w.ProjectionId,e.Ordinal,p.ValidFrom,p.ValidTo,p.StartInvalid,p.EndInvalid,
        a.formatedAddress,a.street,a.regNumber,a.buildingNumber,a.buildingIndex,
        a.mCode,a.mList,a.mLabel,a.dCode,a.dList,a.dLabel,a.cCode,a.cList,a.cLabel
    FROM #Entries e JOIN #Work w ON w.RawId=e.RawId
    JOIN #Periods p ON p.RawId=e.RawId AND p.Kind=e.Kind AND p.Ordinal=e.Ordinal
    CROSS APPLY OPENJSON(e.Payload) WITH (
        formatedAddress nvarchar(max),street nvarchar(max),regNumber nvarchar(max),
        buildingNumber nvarchar(max),buildingIndex nvarchar(max),
        mCode nvarchar(max) '$.municipality.code',mList nvarchar(max) '$.municipality.codelistCode',
        mLabel nvarchar(max) '$.municipality.value',
        dCode nvarchar(max) '$.district.code',dList nvarchar(max) '$.district.codelistCode',
        dLabel nvarchar(max) '$.district.value',
        cCode nvarchar(max) '$.country.code',cList nvarchar(max) '$.country.codelistCode',
        cLabel nvarchar(max) '$.country.value'
    ) a WHERE e.Kind='A';
    INSERT registry.RpoSeatPostalCode(ProjectionId,AddressOrdinal,PostalOrdinal,PostalCode)
    SELECT w.ProjectionId,p.Ordinal,p.PostalOrdinal,p.value FROM #Postal p JOIN #Work w ON w.RawId=p.RawId;

    UPDATE etl.RpoProjectionState SET Status='Building',TargetBatchId=@BatchId,
        AfterSourceEntityId=@after,UpdatedAtUtc=@now WHERE SourceCode='RPO';
    COMMIT;
END;
GO
