-- Prepare the read role after migration 014 in the guarded development or isolated test catalog.
-- Add the approved runtime database user separately. Grant no direct access to source tables.
SET XACT_ABORT ON;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' AND
    (DB_NAME()<>N'RegistersRpo2_20261220' OR CONVERT(sysname,SERVERPROPERTY('ServerName'))<>N'SRVHPV'
     OR ISNULL(CONVERT(sysname,SESSION_CONTEXT(N'RpoHub.BusinessDevelopmentDdl')),N'')<>DB_NAME())
    THROW 51760, 'Use the guarded development schema script for this catalog.', 1;
IF OBJECT_ID('business.GetSubjectVatRegistrations','P') IS NULL OR OBJECT_ID('business.GetStatus','P') IS NULL
    THROW 51760,'Apply the reviewed business migration first.',1;

BEGIN TRANSACTION;
IF DATABASE_PRINCIPAL_ID('business_api_reader') IS NULL
    CREATE ROLE business_api_reader AUTHORIZATION dbo;
GRANT EXECUTE ON OBJECT::business.GetStatus TO business_api_reader;
GRANT EXECUTE ON OBJECT::business.GetSubjects TO business_api_reader;
GRANT EXECUTE ON OBJECT::business.ResolveIdentifiers TO business_api_reader;
GRANT EXECUTE ON OBJECT::business.GetSubjectVatRegistrations TO business_api_reader;
GRANT EXECUTE, REFERENCES ON TYPE::business.IdentifierLookupInput TO business_api_reader;
GRANT EXECUTE, REFERENCES ON TYPE::business.SubjectLookupInput TO business_api_reader;
COMMIT;
