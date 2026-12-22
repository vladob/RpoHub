-- Extended root economic and legal collections. Apply after 012.
SET XACT_ABORT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
IF OBJECT_ID('etl.RefreshRpoParty','P') IS NULL
 OR OBJECT_ID('registry.TR_RpoProjection_MaintainParty','TR') IS NULL
    THROW 51500, 'Install RPO party migration 012 first.', 1;
BEGIN TRANSACTION;

IF OBJECT_ID('registry.RpoEconomicCoverage','U') IS NULL
CREATE TABLE registry.RpoEconomicCoverage (
    ProjectionId bigint NOT NULL,
    ProjectedRawRecordId bigint NOT NULL,
    CONSTRAINT PK_RpoEconomicCoverage PRIMARY KEY (ProjectionId),
    CONSTRAINT FK_RpoEconomicCoverage_Projection FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoProjection(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoActivity','U') IS NULL
CREATE TABLE registry.RpoActivity (
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    SuspendedFrom date NULL,
    SuspendedFromInvalid bit NOT NULL,
    SuspendedTo date NULL,
    SuspendedToInvalid bit NOT NULL,
    EconomicActivityDescription nvarchar(max) NULL,
    CONSTRAINT PK_RpoActivity PRIMARY KEY (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoActivity_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoActivity_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoEconomicCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoLegalStatus','U') IS NULL
CREATE TABLE registry.RpoLegalStatus (
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    StatusCode nvarchar(max) NULL,
    StatusListCode nvarchar(max) NULL,
    StatusLabel nvarchar(max) NULL,
    CONSTRAINT PK_RpoLegalStatus PRIMARY KEY (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoLegalStatus_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoLegalStatus_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoEconomicCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoAuthorization','U') IS NULL
CREATE TABLE registry.RpoAuthorization (
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    [Value] nvarchar(max) NULL,
    CONSTRAINT PK_RpoAuthorization PRIMARY KEY (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoAuthorization_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoAuthorization_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoEconomicCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoOtherLegalFact','U') IS NULL
CREATE TABLE registry.RpoOtherLegalFact (
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    [Value] nvarchar(max) NULL,
    CONSTRAINT PK_RpoOtherLegalFact PRIMARY KEY (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoOtherLegalFact_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoOtherLegalFact_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoEconomicCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoEquity','U') IS NULL
CREATE TABLE registry.RpoEquity (
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    ValueText nvarchar(max) NULL,
    ValueTokenType tinyint NULL,
    ValueDecimal decimal(38,10) NULL,
    ValueInvalid bit NOT NULL,
    ValuePaidText nvarchar(max) NULL,
    ValuePaidTokenType tinyint NULL,
    ValuePaidDecimal decimal(38,10) NULL,
    ValuePaidInvalid bit NOT NULL,
    ValueApprovedText nvarchar(max) NULL,
    ValueApprovedTokenType tinyint NULL,
    ValueApprovedDecimal decimal(38,10) NULL,
    ValueApprovedInvalid bit NOT NULL,
    CurrencyCode nvarchar(max) NULL,
    CurrencyListCode nvarchar(max) NULL,
    CurrencyLabel nvarchar(max) NULL,
    CONSTRAINT PK_RpoEquity PRIMARY KEY (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoEquity_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoEquity_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoEconomicCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoDeposit','U') IS NULL
CREATE TABLE registry.RpoDeposit (
    DepositId bigint IDENTITY NOT NULL,
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    AmountText nvarchar(max) NULL,
    AmountTokenType tinyint NULL,
    AmountDecimal decimal(38,10) NULL,
    AmountInvalid bit NOT NULL,
    CurrencyCode nvarchar(max) NULL,
    CurrencyListCode nvarchar(max) NULL,
    CurrencyLabel nvarchar(max) NULL,
    DepositType nvarchar(max) NULL,
    FullName nvarchar(max) NULL,
    HasPersonName bit NOT NULL,
    FormattedPersonName nvarchar(max) NULL,
    CONSTRAINT PK_RpoDeposit PRIMARY KEY (DepositId),
    CONSTRAINT UQ_RpoDeposit_ParentOrdinal UNIQUE (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoDeposit_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoDeposit_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoEconomicCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoDepositNamePart','U') IS NULL
CREATE TABLE registry.RpoDepositNamePart (
    DepositId bigint NOT NULL,
    PartKind tinyint NOT NULL, -- 1 given, 2 family, 3 given-family, 4 prefix, 5 postfix
    Ordinal int NOT NULL,
    [Text] nvarchar(max) NULL,
    Code nvarchar(max) NULL,
    ListCode nvarchar(max) NULL,
    CONSTRAINT PK_RpoDepositNamePart PRIMARY KEY (DepositId,PartKind,Ordinal),
    CONSTRAINT CK_RpoDepositNamePart_KindOrdinal CHECK (PartKind BETWEEN 1 AND 5 AND Ordinal>=0),
    CONSTRAINT FK_RpoDepositNamePart_Deposit FOREIGN KEY (DepositId)
        REFERENCES registry.RpoDeposit(DepositId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoSuccession','U') IS NULL
CREATE TABLE registry.RpoSuccession (
    SuccessionId bigint IDENTITY NOT NULL,
    ProjectionId bigint NOT NULL,
    Direction tinyint NOT NULL, -- 1 successor, 2 predecessor, from the reporting parent
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    RelatedIdentifier nvarchar(max) NULL,
    FullName nvarchar(max) NULL,
    CONSTRAINT PK_RpoSuccession PRIMARY KEY (SuccessionId),
    CONSTRAINT UQ_RpoSuccession_ParentDirectionOrdinal UNIQUE (ProjectionId,Direction,Ordinal),
    CONSTRAINT CK_RpoSuccession_DirectionOrdinal CHECK (Direction IN (1,2) AND Ordinal>=0),
    CONSTRAINT FK_RpoSuccession_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoEconomicCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoSuccessionAddress','U') IS NULL
CREATE TABLE registry.RpoSuccessionAddress (
    SuccessionId bigint NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    FormattedAddress nvarchar(max) NULL,
    Street nvarchar(max) NULL,
    RegNumberText nvarchar(max) NULL,
    BuildingNumber nvarchar(max) NULL,
    BuildingIndex nvarchar(max) NULL,
    MunicipalityCode nvarchar(max) NULL,
    MunicipalityListCode nvarchar(max) NULL,
    MunicipalityLabel nvarchar(max) NULL,
    DistrictCode nvarchar(max) NULL,
    DistrictListCode nvarchar(max) NULL,
    DistrictLabel nvarchar(max) NULL,
    CountryCode nvarchar(max) NULL,
    CountryListCode nvarchar(max) NULL,
    CountryLabel nvarchar(max) NULL,
    CONSTRAINT PK_RpoSuccessionAddress PRIMARY KEY (SuccessionId),
    CONSTRAINT FK_RpoSuccessionAddress_Succession FOREIGN KEY (SuccessionId)
        REFERENCES registry.RpoSuccession(SuccessionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoSuccessionPostalCode','U') IS NULL
CREATE TABLE registry.RpoSuccessionPostalCode (
    SuccessionId bigint NOT NULL,
    Ordinal int NOT NULL,
    PostalCode nvarchar(max) NOT NULL,
    CONSTRAINT PK_RpoSuccessionPostalCode PRIMARY KEY (SuccessionId,Ordinal),
    CONSTRAINT CK_RpoSuccessionPostalCode_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoSuccessionPostalCode_Address FOREIGN KEY (SuccessionId)
        REFERENCES registry.RpoSuccessionAddress(SuccessionId) ON DELETE CASCADE
);

IF OBJECT_ID('etl.RpoEconomicProjectionState','U') IS NULL
BEGIN
    CREATE TABLE etl.RpoEconomicProjectionState (
        SourceCode varchar(30) NOT NULL,
        Status varchar(10) NOT NULL,
        AfterProjectionId bigint NULL,
        UpdatedAtUtc datetime2(3) NOT NULL,
        CONSTRAINT PK_RpoEconomicProjectionState PRIMARY KEY (SourceCode),
        CONSTRAINT CK_RpoEconomicProjectionState_Source CHECK (SourceCode='RPO'),
        CONSTRAINT CK_RpoEconomicProjectionState_Cursor CHECK (
            (Status IN ('Empty','Ready') AND AfterProjectionId IS NULL)
            OR (Status='Building' AND AfterProjectionId IS NOT NULL))
    );
    INSERT etl.RpoEconomicProjectionState VALUES ('RPO','Empty',NULL,SYSUTCDATETIME());
END;
GO
-- Helpers inline into the calling set queries. They never round a source value.
CREATE OR ALTER FUNCTION etl.RpoSourceDate(@Text nvarchar(max))
RETURNS TABLE
AS RETURN
WITH Parsed AS (
    SELECT TRY_CONVERT(date,CASE WHEN DATALENGTH(@Text)=20 THEN CONVERT(nvarchar(10),@Text) END,23) AS Candidate
)
SELECT CASE WHEN CONVERT(nvarchar(10),Candidate,23)=@Text THEN Candidate END AS [Date],
    CONVERT(bit,CASE WHEN @Text IS NULL OR CONVERT(nvarchar(10),Candidate,23)=@Text THEN 0 ELSE 1 END) AS Invalid
FROM Parsed;
GO

CREATE OR ALTER FUNCTION etl.RpoExactAmount(@Text nvarchar(max))
RETURNS TABLE
AS RETURN
WITH Unsigned AS (
    SELECT CASE WHEN LEFT(@Text,1) IN ('+','-') THEN SUBSTRING(@Text,2,2147483647) ELSE @Text END AS Digits
), Split AS (
    SELECT Digits,CHARINDEX('.',Digits) AS Point FROM Unsigned
), Parts AS (
    SELECT Digits,Point,CASE WHEN Point=0 THEN Digits ELSE LEFT(Digits,Point-1) END AS Whole,
        CASE WHEN Point=0 THEN N'' ELSE SUBSTRING(Digits,Point+1,2147483647) END AS Fraction
    FROM Split
), Parsed AS (
    SELECT TRY_CONVERT(decimal(38,10),CASE
        WHEN DATALENGTH(@Text)<=8000 AND DATALENGTH(Whole)>0
          AND Whole COLLATE Latin1_General_100_BIN2 NOT LIKE N'%[^0-9]%'
          AND (Point=0 OR DATALENGTH(Fraction)>0)
          AND Fraction COLLATE Latin1_General_100_BIN2 NOT LIKE N'%[^0-9]%'
          AND SUBSTRING(Fraction,11,2147483647) COLLATE Latin1_General_100_BIN2 NOT LIKE N'%[^0]%'
        THEN CONVERT(nvarchar(4000),@Text) END) AS [Value]
    FROM Parts
)
SELECT [Value],CONVERT(bit,IIF(@Text IS NOT NULL AND [Value] IS NULL,1,0)) AS Invalid
FROM Parsed;
GO
CREATE OR ALTER PROCEDURE etl.RefreshRpoEconomic
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @@TRANCOUNT=0 OR OBJECT_ID('tempdb..#EconomicWork') IS NULL
        THROW 51501, 'Economic extraction requires a transactional work set.', 1;
    IF NOT EXISTS (SELECT 1 FROM #EconomicWork) RETURN;

    SELECT p.ProjectionId,p.ProjectedRawRecordId,CONVERT(nvarchar(max),r.JsonData) AS JsonData
    INTO #EconomicRaw
    FROM #EconomicWork w
    JOIN registry.RpoProjection p ON p.ProjectionId=w.ProjectionId AND p.SourceCode='RPO' AND p.SchemaVersion=1
    JOIN raw.SourceRecord r ON r.Id=p.ProjectedRawRecordId AND r.SourceCode=p.SourceCode AND r.SourceEntityId=p.SourceEntityId
        AND r.NormalizedAtUtc IS NOT NULL AND r.LegalLifecycleNormalizedAtUtc IS NOT NULL
    JOIN etl.ImportFile f ON f.Id=r.ImportFileId AND f.SourceCode='RPO' AND f.Status='Imported';
    IF @@ROWCOUNT<>(SELECT COUNT(*) FROM #EconomicWork) THROW 51502, 'Incomplete economic source observation.', 1;

    CREATE TABLE #EconomicContainers (
        ProjectionId bigint NOT NULL,Kind tinyint NOT NULL,NodeType int NOT NULL,
        Payload nvarchar(max) NOT NULL, PRIMARY KEY (ProjectionId,Kind)
    );
    INSERT #EconomicContainers
    SELECT r.ProjectionId,k.Kind,j.type,j.value
    FROM #EconomicRaw r CROSS APPLY OPENJSON(r.JsonData) j
    JOIN (VALUES ('activities',1),('legalStatuses',2),('authorizations',3),('otherLegalFacts',4),
                 ('equities',5),('deposits',6),('successors',7),('predecessors',8)) k(PropertyName,Kind)
        ON j.[key]=k.PropertyName
    WHERE j.type<>0;
    IF EXISTS (SELECT 1 FROM #EconomicContainers WHERE NodeType<>4)
        THROW 51503, 'Expected a root economic or legal collection array.', 1;

    CREATE TABLE #EconomicEntries (
        ProjectionId bigint NOT NULL,Kind tinyint NOT NULL,Ordinal int NOT NULL,
        NodeType int NOT NULL,Payload nvarchar(max) NULL, PRIMARY KEY (ProjectionId,Kind,Ordinal)
    );
    INSERT #EconomicEntries
    SELECT c.ProjectionId,c.Kind,CONVERT(int,j.[key]),j.type,j.value
    FROM #EconomicContainers c CROSS APPLY OPENJSON(c.Payload) j;
    IF EXISTS (SELECT 1 FROM #EconomicEntries WHERE NodeType<>5)
        THROW 51504, 'Expected an economic or legal occurrence object.', 1;

    IF EXISTS (
        SELECT 1 FROM #EconomicEntries e CROSS APPLY OPENJSON(e.Payload) j
        WHERE j.type<>0 AND (
            (j.[key] IN ('validFrom','validTo') AND j.type<>1)
            OR (e.Kind=1 AND j.[key] IN ('economicActivityDescription','suspendedFrom','suspendedTo') AND j.type<>1)
            OR (e.Kind=2 AND j.[key]='value' AND j.type<>5)
            OR (e.Kind IN (3,4) AND j.[key]='value' AND j.type<>1)
            OR (e.Kind IN (5,6) AND j.[key]='currency' AND j.type<>5)
            OR (e.Kind=5 AND j.[key] IN ('value','valuePaid','valueApproved') AND j.type NOT IN (1,2))
            OR (e.Kind=6 AND ((j.[key]='amount' AND j.type NOT IN (1,2))
                OR (j.[key] IN ('type','fullName') AND j.type<>1)
                OR (j.[key]='personName' AND j.type<>5)))
            OR (e.Kind IN (7,8) AND ((j.[key]='address' AND j.type<>5)
                OR (j.[key] IN ('identifier','fullName') AND j.type<>1))))
    ) THROW 51505, 'Unexpected economic or legal property type.', 1;

    SELECT e.ProjectionId,e.Kind,e.Ordinal,f.[Date] ValidFrom,f.Invalid ValidFromInvalid,
        t.[Date] ValidTo,t.Invalid ValidToInvalid,v.PayloadValue,v.Description,v.SuspendedFrom,v.SuspendedTo,
        v.CodeObject,v.Currency,v.DepositType,v.FullName,v.PersonName,v.RelatedIdentifier,v.Address
    INTO #EconomicFields
    FROM #EconomicEntries e OUTER APPLY OPENJSON(e.Payload) WITH (
        ValidFrom nvarchar(max) '$.validFrom', ValidTo nvarchar(max) '$.validTo',
        PayloadValue nvarchar(max) '$.value', Description nvarchar(max) '$.economicActivityDescription',
        SuspendedFrom nvarchar(max) '$.suspendedFrom', SuspendedTo nvarchar(max) '$.suspendedTo',
        CodeObject nvarchar(max) '$.value' AS JSON, Currency nvarchar(max) '$.currency' AS JSON,
        DepositType nvarchar(max) '$.type', FullName nvarchar(max) '$.fullName',
        PersonName nvarchar(max) '$.personName' AS JSON, RelatedIdentifier nvarchar(max) '$.identifier',
        Address nvarchar(max) '$.address' AS JSON
    ) v
    CROSS APPLY etl.RpoSourceDate(v.ValidFrom) f
    CROSS APPLY etl.RpoSourceDate(v.ValidTo) t;
    CREATE UNIQUE CLUSTERED INDEX CX_EconomicFields_KindParentOrdinal ON #EconomicFields(Kind,ProjectionId,Ordinal);

    CREATE TABLE #EconomicMoney (
        ProjectionId bigint NOT NULL,Kind tinyint NOT NULL,Ordinal int NOT NULL,Field tinyint NOT NULL,
        SourceText nvarchar(max) NULL,TokenType tinyint NOT NULL,
        Amount decimal(38,10) NULL,Invalid bit NOT NULL, PRIMARY KEY (Kind,ProjectionId,Ordinal,Field)
    );
    INSERT #EconomicMoney
    SELECT e.ProjectionId,e.Kind,e.Ordinal,CASE j.[key] WHEN 'valuePaid' THEN 2 WHEN 'valueApproved' THEN 3 ELSE 1 END,
         j.value,j.type,m.[Value],m.Invalid
    FROM #EconomicEntries e CROSS APPLY OPENJSON(e.Payload) j
    CROSS APPLY etl.RpoExactAmount(j.value) m
    WHERE (e.Kind=5 AND j.[key] IN ('value','valuePaid','valueApproved') OR e.Kind=6 AND j.[key]='amount');

    IF EXISTS (
        SELECT 1 FROM #EconomicFields e CROSS APPLY OPENJSON(e.PersonName) j
        WHERE e.Kind=6 AND j.type<>0 AND (
            (j.[key]='formatedName' AND j.type<>1)
            OR (j.[key] IN ('givenNames','familyNames','givenFamilyNames','prefixes','postfixes') AND j.type<>4))
    ) OR EXISTS (
        SELECT 1 FROM #EconomicFields e CROSS APPLY OPENJSON(e.Address) j
        WHERE e.Kind IN (7,8) AND j.type<>0 AND (
            (j.[key] IN ('municipality','district','country') AND j.type<>5)
            OR (j.[key]='postalCodes' AND j.type<>4)
            OR (j.[key] IN ('formatedAddress','street','validFrom','validTo') AND j.type<>1)
            OR (j.[key] IN ('regNumber','buildingNumber','buildingIndex') AND j.type NOT IN (1,2)))
    ) THROW 51506, 'Unexpected deposit name or succession address shape.', 1;

    SELECT e.ProjectionId,e.Ordinal,k.PartKind,CONVERT(int,j.[key]) AS PartOrdinal,j.type AS NodeType,j.value AS Payload
    INTO #DepositParts
    FROM #EconomicFields e CROSS APPLY OPENJSON(e.PersonName) n
    JOIN (VALUES ('givenNames',1),('familyNames',2),('givenFamilyNames',3),('prefixes',4),('postfixes',5))
        k(PropertyName,PartKind) ON n.[key]=k.PropertyName
    CROSS APPLY OPENJSON(CASE WHEN n.type=4 THEN n.value END) j
    WHERE e.Kind=6;
    IF EXISTS (SELECT 1 FROM #DepositParts WHERE NodeType<>CASE WHEN PartKind<4 THEN 1 ELSE 5 END)
        THROW 51507, 'Unexpected deposit name part type.', 1;

    SELECT e.ProjectionId,e.Kind,e.Ordinal,CONVERT(int,j.[key]) AS PostalOrdinal,j.type AS NodeType,j.value AS PostalCode
    INTO #SuccessionPostals
    FROM #EconomicFields e CROSS APPLY OPENJSON(e.Address,'$.postalCodes') j WHERE e.Kind IN (7,8);
    IF EXISTS (SELECT 1 FROM #SuccessionPostals WHERE NodeType<>1) THROW 51508, 'Unexpected succession postal code type.', 1;

    IF EXISTS (
        SELECT 1 FROM (
            SELECT e.CodeObject AS Payload FROM #EconomicFields e WHERE e.Kind=2
            UNION ALL SELECT e.Currency FROM #EconomicFields e WHERE e.Kind IN (5,6)
            UNION ALL
            SELECT p.Payload FROM #EconomicFields e CROSS APPLY (VALUES
                (JSON_QUERY(e.Address,'$.municipality')),(JSON_QUERY(e.Address,'$.district')),
                (JSON_QUERY(e.Address,'$.country'))) p(Payload) WHERE e.Kind IN (7,8)
            UNION ALL SELECT Payload FROM #DepositParts WHERE PartKind>=4
        ) coded CROSS APPLY OPENJSON(coded.Payload) j
        WHERE j.[key] IN ('code','codelistCode','value') AND j.type NOT IN (0,1)
    ) THROW 51509, 'Unexpected economic code-list value.', 1;

    DELETE c FROM registry.RpoEconomicCoverage c JOIN #EconomicWork w ON w.ProjectionId=c.ProjectionId;
    INSERT registry.RpoEconomicCoverage (ProjectionId,ProjectedRawRecordId)
    SELECT ProjectionId,ProjectedRawRecordId FROM #EconomicRaw;

    INSERT registry.RpoActivity (
        ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        SuspendedFrom,SuspendedFromInvalid,SuspendedTo,SuspendedToInvalid,EconomicActivityDescription
    )
    SELECT e.ProjectionId,e.Ordinal,e.ValidFrom,e.ValidFromInvalid,e.ValidTo,e.ValidToInvalid,
        f.[Date],f.Invalid,t.[Date],t.Invalid,e.Description
    FROM #EconomicFields e CROSS APPLY etl.RpoSourceDate(e.SuspendedFrom) f
    CROSS APPLY etl.RpoSourceDate(e.SuspendedTo) t WHERE e.Kind=1;

    INSERT registry.RpoLegalStatus (ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        StatusCode,StatusListCode,StatusLabel)
    SELECT e.ProjectionId,e.Ordinal,e.ValidFrom,e.ValidFromInvalid,e.ValidTo,e.ValidToInvalid,c.Code,c.ListCode,c.Label
    FROM #EconomicFields e OUTER APPLY OPENJSON(e.CodeObject) WITH (
        Code nvarchar(max) '$.code',ListCode nvarchar(max) '$.codelistCode',Label nvarchar(max) '$.value'
    ) c WHERE e.Kind=2;

    INSERT registry.RpoAuthorization (ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,[Value])
    SELECT ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,PayloadValue
    FROM #EconomicFields WHERE Kind=3;
    INSERT registry.RpoOtherLegalFact (ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,[Value])
    SELECT ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,PayloadValue
    FROM #EconomicFields WHERE Kind=4;

    INSERT registry.RpoEquity (ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        ValueText,ValueTokenType,ValueDecimal,ValueInvalid,ValuePaidText,ValuePaidTokenType,ValuePaidDecimal,ValuePaidInvalid,
        ValueApprovedText,ValueApprovedTokenType,ValueApprovedDecimal,ValueApprovedInvalid,CurrencyCode,CurrencyListCode,CurrencyLabel)
    SELECT e.ProjectionId,e.Ordinal,e.ValidFrom,e.ValidFromInvalid,e.ValidTo,e.ValidToInvalid,
        a.SourceText,a.TokenType,a.Amount,ISNULL(a.Invalid,0),b.SourceText,b.TokenType,b.Amount,ISNULL(b.Invalid,0),
        d.SourceText,d.TokenType,d.Amount,ISNULL(d.Invalid,0),c.Code,c.ListCode,c.Label
    FROM #EconomicFields e
    LEFT JOIN #EconomicMoney a ON a.Kind=e.Kind AND a.ProjectionId=e.ProjectionId AND a.Ordinal=e.Ordinal AND a.Field=1
    LEFT JOIN #EconomicMoney b ON b.Kind=e.Kind AND b.ProjectionId=e.ProjectionId AND b.Ordinal=e.Ordinal AND b.Field=2
    LEFT JOIN #EconomicMoney d ON d.Kind=e.Kind AND d.ProjectionId=e.ProjectionId AND d.Ordinal=e.Ordinal AND d.Field=3
    OUTER APPLY OPENJSON(e.Currency) WITH (
        Code nvarchar(max) '$.code',ListCode nvarchar(max) '$.codelistCode',Label nvarchar(max) '$.value'
    ) c WHERE e.Kind=5;

    CREATE TABLE #DepositKeys (ProjectionId bigint,Ordinal int,DepositId bigint,PRIMARY KEY(ProjectionId,Ordinal));
    INSERT registry.RpoDeposit (ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        AmountText,AmountTokenType,AmountDecimal,AmountInvalid,CurrencyCode,CurrencyListCode,CurrencyLabel,
        DepositType,FullName,HasPersonName,FormattedPersonName)
    OUTPUT inserted.ProjectionId,inserted.Ordinal,inserted.DepositId INTO #DepositKeys
    SELECT e.ProjectionId,e.Ordinal,e.ValidFrom,e.ValidFromInvalid,e.ValidTo,e.ValidToInvalid,
        a.SourceText,a.TokenType,a.Amount,ISNULL(a.Invalid,0),c.Code,c.ListCode,c.Label,e.DepositType,e.FullName,
        IIF(e.PersonName IS NULL,0,1),n.FormattedName
    FROM #EconomicFields e
    LEFT JOIN #EconomicMoney a ON a.Kind=e.Kind AND a.ProjectionId=e.ProjectionId AND a.Ordinal=e.Ordinal AND a.Field=1
    OUTER APPLY OPENJSON(e.Currency) WITH (
        Code nvarchar(max) '$.code',ListCode nvarchar(max) '$.codelistCode',Label nvarchar(max) '$.value'
    ) c
    OUTER APPLY OPENJSON(e.PersonName) WITH (FormattedName nvarchar(max) '$.formatedName') n WHERE e.Kind=6;

    INSERT registry.RpoDepositNamePart (DepositId,PartKind,Ordinal,[Text],Code,ListCode)
    SELECT k.DepositId,p.PartKind,p.PartOrdinal,CASE WHEN p.PartKind<4 THEN p.Payload ELSE c.Label END,c.Code,c.ListCode
    FROM #DepositParts p JOIN #DepositKeys k ON k.ProjectionId=p.ProjectionId AND k.Ordinal=p.Ordinal
    OUTER APPLY OPENJSON(CASE WHEN p.PartKind>=4 THEN p.Payload END) WITH (
        Code nvarchar(max) '$.code',ListCode nvarchar(max) '$.codelistCode',Label nvarchar(max) '$.value'
    ) c;

    CREATE TABLE #SuccessionKeys (
        ProjectionId bigint,Direction tinyint,Ordinal int,SuccessionId bigint,PRIMARY KEY(ProjectionId,Direction,Ordinal)
    );
    INSERT registry.RpoSuccession (ProjectionId,Direction,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        RelatedIdentifier,FullName)
    OUTPUT inserted.ProjectionId,inserted.Direction,inserted.Ordinal,inserted.SuccessionId INTO #SuccessionKeys
    SELECT ProjectionId,Kind-6,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,RelatedIdentifier,FullName
    FROM #EconomicFields WHERE Kind IN (7,8);

    INSERT registry.RpoSuccessionAddress (
        SuccessionId,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,FormattedAddress,Street,RegNumberText,
        BuildingNumber,BuildingIndex,MunicipalityCode,MunicipalityListCode,MunicipalityLabel,
        DistrictCode,DistrictListCode,DistrictLabel,CountryCode,CountryListCode,CountryLabel)
    SELECT k.SuccessionId,f.[Date],f.Invalid,t.[Date],t.Invalid,v.FormattedAddress,v.Street,v.RegNumberText,
        v.BuildingNumber,v.BuildingIndex,v.MunicipalityCode,v.MunicipalityListCode,v.MunicipalityLabel,
        v.DistrictCode,v.DistrictListCode,v.DistrictLabel,v.CountryCode,v.CountryListCode,v.CountryLabel
    FROM #EconomicFields e JOIN #SuccessionKeys k
        ON k.ProjectionId=e.ProjectionId AND k.Direction=e.Kind-6 AND k.Ordinal=e.Ordinal
    OUTER APPLY OPENJSON(e.Address) WITH (
        ValidFrom nvarchar(max) '$.validFrom',ValidTo nvarchar(max) '$.validTo',
        FormattedAddress nvarchar(max) '$.formatedAddress',Street nvarchar(max) '$.street',
        RegNumberText nvarchar(max) '$.regNumber',BuildingNumber nvarchar(max) '$.buildingNumber',
        BuildingIndex nvarchar(max) '$.buildingIndex',
        MunicipalityCode nvarchar(max) '$.municipality.code',MunicipalityListCode nvarchar(max) '$.municipality.codelistCode',
        MunicipalityLabel nvarchar(max) '$.municipality.value',
        DistrictCode nvarchar(max) '$.district.code',DistrictListCode nvarchar(max) '$.district.codelistCode',
        DistrictLabel nvarchar(max) '$.district.value',
        CountryCode nvarchar(max) '$.country.code',CountryListCode nvarchar(max) '$.country.codelistCode',
        CountryLabel nvarchar(max) '$.country.value'
    ) v
    CROSS APPLY etl.RpoSourceDate(v.ValidFrom) f CROSS APPLY etl.RpoSourceDate(v.ValidTo) t
    WHERE e.Address IS NOT NULL;

    INSERT registry.RpoSuccessionPostalCode (SuccessionId,Ordinal,PostalCode)
    SELECT k.SuccessionId,p.PostalOrdinal,p.PostalCode FROM #SuccessionPostals p JOIN #SuccessionKeys k
        ON k.ProjectionId=p.ProjectionId AND k.Direction=p.Kind-6 AND k.Ordinal=p.Ordinal;
END;
GO
-- Extend the installed trigger in place so both families share the base transaction.
CREATE OR ALTER TRIGGER registry.TR_RpoProjection_MaintainParty
ON registry.RpoProjection
AFTER INSERT, UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    CREATE TABLE #PartyWork (ProjectionId bigint PRIMARY KEY);
    CREATE TABLE #EconomicWork (ProjectionId bigint PRIMARY KEY);

    INSERT #PartyWork
    SELECT i.ProjectionId FROM inserted i
    LEFT JOIN registry.RpoPartyCoverage c ON c.ProjectionId=i.ProjectionId
    WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>i.ProjectedRawRecordId;
    IF @@ROWCOUNT>0 EXEC etl.RefreshRpoParty;

    INSERT #EconomicWork
    SELECT i.ProjectionId FROM inserted i
    LEFT JOIN registry.RpoEconomicCoverage c ON c.ProjectionId=i.ProjectionId
    WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>i.ProjectedRawRecordId;
    IF @@ROWCOUNT>0 EXEC etl.RefreshRpoEconomic;
END;
GO
CREATE OR ALTER PROCEDURE etl.BackfillRpoEconomicChunk
    @ChunkSize int=250,
    @Projected int OUTPUT,
    @Complete bit OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @@TRANCOUNT<>0 OR @ChunkSize IS NULL OR @ChunkSize NOT BETWEEN 1 AND 1000
        THROW 51510, 'Use standalone RPO economic chunks of 1 to 1000 entities.', 1;
    SET @Projected=0;
    SET @Complete=0;
    DECLARE @lock int,@after bigint,@status varchar(10),@head uniqueidentifier;
    BEGIN TRANSACTION;
    EXEC @lock=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
        @LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
    IF @lock<0 THROW 51511, 'RPO sync is busy. Resume economic backfill later.', 1;

    IF EXISTS (SELECT 1 FROM etl.ImportBatch WHERE SourceCode='RPO' AND BatchKind IN ('Initialization','Daily')
               AND (AppliedAtUtc IS NULL OR Status<>'Completed'))
        THROW 51512, 'Complete outstanding RPO imports first.', 1;
    SELECT TOP(1) @head=Id FROM etl.ImportBatch WHERE SourceCode='RPO'
        AND BatchKind IN ('Initialization','Daily') ORDER BY SnapshotDate DESC;
    IF NOT EXISTS (SELECT 1 FROM etl.RpoProjectionState WHERE SourceCode='RPO'
                   AND Status='Ready' AND SchemaVersion=1 AND CoveredBatchId=@head)
        THROW 51513, 'Complete the base RPO projection first.', 1;

    SELECT @after=AfterProjectionId,@status=Status FROM etl.RpoEconomicProjectionState WITH (UPDLOCK,HOLDLOCK)
    WHERE SourceCode='RPO';
    IF @status IS NULL THROW 51514, 'Missing RPO economic checkpoint.', 1;
    IF @status='Ready'
    BEGIN
        SET @Complete=1;
        COMMIT;
        RETURN;
    END;

    CREATE TABLE #EconomicWork (ProjectionId bigint PRIMARY KEY);
    INSERT #EconomicWork
    SELECT TOP (@ChunkSize) ProjectionId
    FROM registry.RpoProjection WHERE ProjectionId>ISNULL(@after,0)
    ORDER BY ProjectionId;
    IF @@ROWCOUNT=0
    BEGIN
        -- A complete projection has zero mismatches. Force a single hash join
        -- to avoid the repeated scan observed in the original base validator.
        DECLARE @mismatches bigint;
        SELECT @mismatches=COUNT_BIG(*)
        FROM registry.RpoProjection p
        LEFT JOIN registry.RpoEconomicCoverage c ON c.ProjectionId=p.ProjectionId
        WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>p.ProjectedRawRecordId
        OPTION (HASH JOIN, MAXDOP 2);
        IF @mismatches<>0 THROW 51515, 'Incomplete RPO economic projection.', 1;
        UPDATE etl.RpoEconomicProjectionState SET Status='Ready',AfterProjectionId=NULL,UpdatedAtUtc=SYSUTCDATETIME()
        WHERE SourceCode='RPO';
        SET @Complete=1;
        COMMIT;
        RETURN;
    END;

    SELECT @after=MAX(ProjectionId) FROM #EconomicWork;
    DELETE w FROM #EconomicWork w JOIN registry.RpoEconomicCoverage c ON c.ProjectionId=w.ProjectionId
    JOIN registry.RpoProjection p ON p.ProjectionId=w.ProjectionId AND p.ProjectedRawRecordId=c.ProjectedRawRecordId;
    SELECT @Projected=COUNT(*) FROM #EconomicWork;
    IF @Projected>0 EXEC etl.RefreshRpoEconomic;
    UPDATE etl.RpoEconomicProjectionState
    SET Status='Building',AfterProjectionId=@after,UpdatedAtUtc=SYSUTCDATETIME()
    WHERE SourceCode='RPO';
    COMMIT;
END;
GO
COMMIT;
GO
