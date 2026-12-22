-- Fixed disposable fixture only. Exercises the procedure-only role under an impersonated user.
SET NOCOUNT ON;
IF DB_NAME()<>'RpoHub_Test_FS011_Business' THROW 51770,'Expected dedicated test catalog.',1;
DECLARE @subjectId uniqueidentifier=(
    SELECT SubjectId FROM registry.SubjectIdentifier
    WHERE SourceCode='FS_DSRDP' AND IdentifierTypeCode='TAX_ID' AND IdentifierValue='0062345678'
);
IF @subjectId IS NULL THROW 51770,'Populate the FS-011 business fixture first.',1;
IF DATABASE_PRINCIPAL_ID('BusinessApiFixture') IS NULL CREATE USER BusinessApiFixture WITHOUT LOGIN;
IF ISNULL(IS_ROLEMEMBER('business_api_reader','BusinessApiFixture'),0)<>1
    ALTER ROLE business_api_reader ADD MEMBER BusinessApiFixture;
EXECUTE AS USER='BusinessApiFixture';
BEGIN TRY
    IF COALESCE(HAS_PERMS_BY_NAME('raw.SourceRecord','OBJECT','SELECT'),0)=1
        OR COALESCE(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','SELECT'),0)=1
        OR COALESCE(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','INSERT'),0)=1
        OR COALESCE(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','UPDATE'),0)=1
        OR COALESCE(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','DELETE'),0)=1
        OR COALESCE(HAS_PERMS_BY_NAME('etl.PublishFsDecisions','OBJECT','EXECUTE'),0)=1
        OR COALESCE(HAS_PERMS_BY_NAME('business.GetFsRegistrationEvidence','OBJECT','EXECUTE'),0)=1
        THROW 51770,'The fixture reader has rights beyond the HTTP call surface.',1;

    DECLARE @output table(ResultJson nvarchar(max));
    INSERT @output EXEC business.GetStatus;
    IF NOT EXISTS(SELECT 1 FROM @output WHERE ISJSON(ResultJson)=1) THROW 51770,'Status was unavailable.',1;
    PRINT 'PASS dedicated reader can obtain status';

    DELETE FROM @output;
    DECLARE @keys business.IdentifierLookupInput;
    INSERT @keys VALUES(1,'TAX_ID','0062345678');
    INSERT @output EXEC business.ResolveIdentifiers @Inputs=@keys,@EffectiveOn='20261226';
    IF NOT EXISTS(SELECT 1 FROM @output WHERE JSON_VALUE(ResultJson,'$.Results[0].Outcome')='UniqueSubject')
        THROW 51770,'Reader could not resolve the fixture identifier.',1;

    DELETE FROM @output;
    DECLARE @subjects business.SubjectLookupInput;
    INSERT @subjects VALUES(1,@subjectId);
    INSERT @output EXEC business.GetSubjects @Inputs=@subjects,@EffectiveOn='20261226';
    IF NOT EXISTS(SELECT 1 FROM @output WHERE JSON_VALUE(ResultJson,'$.Results[0].Found')='true')
        THROW 51770,'Reader could not load subject facts.',1;
    PRINT 'PASS dedicated reader can execute both TVPs';

    DELETE FROM @output;
    INSERT @output EXEC business.GetSubjectVatRegistrations @SubjectId=@subjectId,@IncludeRegistrationEvidence=1;
    IF NOT EXISTS(SELECT 1 FROM @output WHERE JSON_VALUE(ResultJson,'$.Registrations[0].RelationKind')='GroupMember')
        THROW 51770,'Reader could not load subject VAT group evidence.',1;
    PRINT 'PASS dedicated reader can obtain VAT group evidence';
    PRINT 'PASS no direct registry or raw reads, identifier writes, FS publication or diagnostic history procedure access';
END TRY
BEGIN CATCH
    REVERT;
    THROW;
END CATCH;
REVERT;
