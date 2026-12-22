-- Run using the approved runtime database identity after the reviewed development grants.
-- This verifies the actual principal's access. It does not create an account or try a write.
SET NOCOUNT ON;
IF CONVERT(sysname,SERVERPROPERTY('ServerName'))<>N'SRVHPV' OR DB_NAME()<>N'RegistersRpo2_20261220'
    THROW 51761,'Unexpected business development reader target.',1;
SELECT DB_NAME() AS Catalog,ORIGINAL_LOGIN() AS OriginalLogin,SUSER_SNAME() AS ServerIdentity,USER_NAME() AS DatabaseUser;
IF ISNULL(IS_MEMBER('business_api_reader'),0)<>1
    THROW 51761,'Expected the dedicated business reader membership.',1;
IF ISNULL(IS_SRVROLEMEMBER('sysadmin'),0)=1
    OR ISNULL(IS_MEMBER('db_owner'),0)=1 OR ISNULL(IS_MEMBER('db_datareader'),0)=1
    OR ISNULL(IS_MEMBER('db_datawriter'),0)=1 OR ISNULL(IS_MEMBER('db_ddladmin'),0)=1
    OR ISNULL(IS_MEMBER('db_securityadmin'),0)=1 OR ISNULL(IS_MEMBER('db_accessadmin'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME(DB_NAME(),'DATABASE','CONTROL'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('registry','SCHEMA','SELECT'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('raw','SCHEMA','SELECT'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('etl','SCHEMA','EXECUTE'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('raw.SourceRecord','OBJECT','SELECT'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','SELECT'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','INSERT'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','UPDATE'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('registry.SubjectIdentifier','OBJECT','DELETE'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('etl.ClaimFsFile','OBJECT','EXECUTE'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('etl.PublishFsDecisions','OBJECT','EXECUTE'),0)=1
    OR ISNULL(HAS_PERMS_BY_NAME('business.GetFsRegistrationEvidence','OBJECT','EXECUTE'),0)=1
    THROW 51761,'Reader has access beyond the approved HTTP read scope.',1;

EXEC business.GetStatus;
DECLARE @inputs business.IdentifierLookupInput;
DECLARE @subjects business.SubjectLookupInput;
DECLARE @effectiveOn date=CONVERT(date,SYSUTCDATETIME());
EXEC business.ResolveIdentifiers @Inputs=@inputs,@EffectiveOn=@effectiveOn;
EXEC business.GetSubjects @Inputs=@subjects,@EffectiveOn=@effectiveOn;
EXEC business.GetSubjectVatRegistrations @SubjectId='00000000-0000-0000-0000-000000000000';
PRINT 'PASS runtime role scope and read procedures';
