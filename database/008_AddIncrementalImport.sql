-- Apply after 005 and 007 (including their current procedure definitions).
-- A raw version belongs to a particular export, even when its bytes recur.
SET XACT_ABORT ON;
BEGIN TRANSACTION;

IF COL_LENGTH('etl.ImportBatch', 'AppliedAtUtc') IS NULL
    ALTER TABLE etl.ImportBatch ADD AppliedAtUtc datetime2(3) NULL;

IF OBJECT_ID('raw.UQ_RawSourceRecord_Version', 'UQ') IS NOT NULL
    ALTER TABLE raw.SourceRecord DROP CONSTRAINT UQ_RawSourceRecord_Version;

IF OBJECT_ID('raw.UQ_RawSourceRecord_Observation', 'UQ') IS NULL
    ALTER TABLE raw.SourceRecord ADD CONSTRAINT UQ_RawSourceRecord_Observation
        UNIQUE (ImportFileId, SourceCode, SourceEntityId);

COMMIT TRANSACTION;
