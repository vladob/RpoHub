-- Prepared role only. Install in the isolated verification catalog after migration 014.
-- Add the approved runtime database user separately. Grant no direct access to source tables.
SET XACT_ABORT ON;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%'
    THROW 51760,'Apply the business reader grants only to an isolated test catalog.',1;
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
