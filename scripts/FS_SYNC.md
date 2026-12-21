# Financial Administration synchronization

Build and stage the standalone .NET 8 publisher from `tools/RpoHub.FsPreview` with `dotnet publish -c Release`. Deploy the complete publish directory. Run the scripts from the same revision. The publisher uses Windows integrated authentication and local SQL transport. The operational allowlist is `lpc:SRVHPV / RegistersRpo2_20261220`. Its database switch starts disabled. `RpoHub_Test_*` catalogs support fixture runs independently of that switch.

## Deployment sequence

1. Confirm the Git revision, migration allocation, approved identity policy, and SQL Server 2022 compatibility. Verify an existing 008 schema, clean RPO core normalization and a current verified backup. During a coordinated maintenance window, install 009 and 011 with `Install-FsSyncSchema.ps1 -Database <catalog>`. The script takes the FS job and RPO sync locks. Existing 010 RPO projection is compatible and attribution reads pinned raw JSON.
2. Restore and rehearse the initial projection and a subsequent full FS day using production settings. Measure log, tempdb, assertion queries and transaction time. Review identifier deltas, all candidate classes and the active IČO endpoint rule. Test existing consumers against a staging copy containing the new identifiers. Keep access gated through acceptance.
3. On production approval, run `Install-FsSyncSchema.ps1 -Database <catalog> -Action Enable` under the deployment identity. Run the first sync manually with the dedicated runtime identity and reviewed archive and log directories. Verify both feed checkpoints, dates, projection counts, unchanged link types and null legal validity. Use a maintenance window for the first switch. Run the same command again and verify it replays. Register schedules only after first-run acceptance.

```powershell
.\scripts\Invoke-FsDailySync.ps1 -Database <catalog> -PublisherDirectory <publish> -ArchiveDirectory <archive> -LogDirectory <logs>
```

The job downloads both official ZIPs through the FS-005 importer. The archive path contains feed, list date and digest. Back up the immutable ZIPs alongside the database publication metadata, and retain access to operational logs. The publisher stages and reevaluates each eligible feed independently. Both imports must succeed before attribution starts. A committed first feed survives a failure in the second. The evidence and projection for each feed switch atomically. The job reports elapsed times, publications, published decision deltas and input freshness. Log files are unique per launch.

- **Exit 0** indicates that eligible attribution completed or replayed. Compare the selected list dates to the expected source cadence.
- **Exit 2** indicates that RPO has yet to reach one or both FS dates or lacks a clean checkpoint. The next invocation replays accepted ZIPs and retries attribution.
- **Exit 1** indicates acquisition, setup, input validation or publication failure. Check the stage and error in the log. Use a controlled retry after resolving the cause. The locks prevent overlap and final checks reject stale pins.

For an FS same-date correction or explicit restoration, check the exact ZIP, current selected publication ID and hash before invoking the import command. The new selection is a distinct acceptance. The next sync reevaluates it through the latest eligible RPO checkpoint. An older ZIP served again is an idempotent replay. When the publisher offers a differing same-date ZIP, routine synchronization fails pending deliberate correction review.

```powershell
dotnet <publish>\RpoHub.FsPreview.dll --import-fs <catalog> DS_DSRDP <zip> <archive> <selected-publication-id>
```

## Freshness contract

Read `etl.vFsAttributionFreshness` for both feeds. The view relates source selection, eligible peer, applied and clean RPO checkpoint, rules version and last published run. It reports `Disabled`, `NoSource`, `WaitingForRpo`, `Unpublished`, `Stale` or `Fresh`. Evaluate an approved maximum list age independently. The DB may be caught up to its latest download while the publisher serves an older list or acquisition fails.

Read freshness and `registry.vFsCurrentRegistration` in one consistent database snapshot, or join a Fresh result on both SourceCode and PublishedRunId in a statement under READ COMMITTED SNAPSHOT. Projected identifiers are derived FS assertions and remain unverified. Pair them with the feed freshness result. VAT group links are registrations with member roles.

## Pause, withdraw and resume

Stop automatic launches and let active work finish. Run `Install-FsSyncSchema.ps1 -Database <catalog> -Action Disable`. Consumers using the freshness contract see Disabled. Disable keeps projections and evidence for a reversible pause.

If a committed projection must be withdrawn, coordinate a maintenance window and back up the target. Then use `-Action Withdraw`. The transaction disables FS and removes only FS_DSRDP / TAX_ID and FS_DPHS / VAT_ID. It rejects verified or legally dated rows. Raw archives, observations, decisions, RPO and other identifier sources are retained. The deletion itself requires log and lock capacity. Consumers must treat the last published registration result as historical while Disabled.

For a simple pause, use Enable and sync again after review. After withdrawal, Enable rejects an incomplete projection for the current rules. Rehearse a corrected rules revision with a new version, deploy while disabled, and re-enable to replay against current inputs. Update the version checks in the SQL and CLI together. A narrowly restored projection from a verified backup also requires reconciliation against precisely the same run inputs and the derived set before Enable. Leave the RPO database and its daily checkpoints intact during FS recovery.
