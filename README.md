# RpoHub

Foundation for importing, normalizing, verifying, and monitoring Slovak public-register data. The first source is RPO, but the model is intentionally source-neutral so RÚZ and Financial Administration data can be added later.

## Architecture

- `RpoHub.Domain` — subjects, identifiers, source records, and data-quality concepts.
- `RpoHub.Application` — use-case contracts and orchestration.
- `RpoHub.Infrastructure` — official RPO HTTP clients and SQL Server persistence.
- `RpoHub.Web` — small ASP.NET Core operational UI/API.
- `RpoHub.Worker` — scheduled discovery/import worker.
- `database` — idempotent SQL Server foundation.

Raw source JSON is retained unchanged in `raw.SourceRecord`. Normalization is a separate, repeatable step. An IČO, DIČ, or IČ DPH is an attributed identifier, not the database primary key. Conflicting identifiers are recorded as data-quality observations and do not silently merge subjects.

The initialization export is treated as a package: a dated manifest plus all consecutively numbered `.json.gz` parts. `GET /api/import/initialization` previews and validates available packages without downloading or changing database state.

After running `database/002_AddInitializationPlanning.sql` on an existing database, `POST /api/import/initialization/{snapshotDate}/start` validates the manifest and atomically records the initialization batch and its files. It does not download the large JSON parts.

After running `database/003_AddImportFileExecutionState.sql`, `POST /api/import/initialization/{batchId}/import-next` claims the smallest pending JSON part, streams its `results` array through GZip, and writes idempotent 2,000-row batches into raw staging.

`database/004_ConvertRawJsonToUtf8.sql` converts raw JSON from UTF-16 `nvarchar(max)` to UTF-8 `varchar(max)`, validates every JSON value, and confirms that stored SHA-256 content hashes remain unchanged.

The Worker automatically resumes a `Started` initialization batch, importing one file at a time. A database application lock plus the persisted `Importing` status prevents concurrent Web and Worker claims.

After running `database/005_AddRpoCoreNormalization.sql`, the Worker normalizes the completed initialization snapshot in bounded, restartable batches. The first normalization slice creates one subject per RPO source entity, records the source entity ID and all IČO validity periods, preserves every historical name in `registry.SubjectName`, and selects the current or latest name for `registry.Subject.DisplayName`. Registry changes and `raw.SourceRecord.NormalizedAtUtc` are committed atomically for each batch.

`database/006_BackfillInitialConflictObservations.sql` idempotently backfills conflicting-`ValidTo` data-quality observations for the first 75,020 records that were normalized before those rules were deployed during development.

After running `database/007_AddLegalFormAndLifecycleNormalization.sql`, a second Worker normalization slice records source-attributed establishment and termination dates in `registry.SubjectLifecycle`, preserves legal-form history in `registry.SubjectLegalForm`, and reports malformed lifecycle dates or reversed lifecycle and legal-form dates without changing the raw source values.

## Official snapshot and daily replay

Use `scripts/New-RpoDatabase.ps1` for a **new** SQL Server database. It applies
001–005, 007 and 008 with quoted identifiers enabled. Script 006 was a backfill
for an older normalization run. For an existing development schema already at
007, the revised 005 and 007 procedure definitions and 008 are required before
using this importer.

Build the solution. Set `ConnectionStrings__Registers` for the separate target,
then use the one-shot Worker command with these positional arguments.

```text
dotnet <path-to-RpoHub.Worker.dll> sync <database> <snapshot-yyyy-MM-dd> <through-yyyy-MM-dd> <archive-directory|--remote>
```

The database name must match the connection. The command refuses the original
`RegistersRpo2` database and runs without hosted services. Use a directory with
`batch-init/`, `batch-daily/` and the acquisition `inventory.csv` (unquoted
`key,bytes,sha256,etag,last_modified_utc,verified_utc,source_url`). Each local
file is checked before use. Local mode has no HTTP fallback. Use `--remote`
for the configured official catalog. A truncated listing stops the run.

Use the same snapshot date on resume. The target is inclusive. Each daily
file must immediately follow the last applied date. Raw identity is per file,
source and entity. A daily file and its observations commit together only
after staging the entire document. Both normalization stages must finish
before `etl.ImportBatch.AppliedAtUtc` is set. Initialization `Completed` alone
only indicates raw completion. After an interruption rerun the command
against the same database. Check failed initialization attempts if the
three-attempt limit is reached.

For a focused SQL test, build Debug and create a fresh local database named
`RpoHub_Test_<suffix>` with the script. Run
`python tests/official_sync.py RpoHub_Test_<suffix>`. Optionally add
`--archive <December-directory>` to exercise real reversal examples from the
December 6–20, 2026 files. Tests write only to the named disposable database
and temporary fixtures. They use Windows authentication and sqlcmd.

## First run

1. Install the .NET 8 SDK and SQL Server.
2. Create a separate development database with the schema script above.
3. Copy `src/RpoHub.Web/appsettings.Development.example.json` to `appsettings.Development.json` in both Web and Worker projects, and set the connection string.
4. From this directory run:

```powershell
dotnet restore
dotnet build RpoHub.sln
dotnet run --project .\src\RpoHub.Web
```

In a second console:

```powershell
dotnet run --project .\src\RpoHub.Worker
```

The default official operational API base URL is configurable and currently set to `https://api.statistics.sk/rpo/v1/`. The official batch object-store URL is also configurable; no endpoint is embedded in business logic.

## Safe initialization rule

The worker never assumes that missing ETL metadata means an empty database. Starting initialization requires both the batch and raw source tables to be empty. This prevents an accidental reload over existing data.

## Next vertical slice

Normalize addresses, activities, and organization-unit relationships. The old `PgDumpImporter` project remains useful as a reference for sequential streaming, progress, cancellation, and bulk-copy patterns—not for its PostgreSQL COPY parser.
