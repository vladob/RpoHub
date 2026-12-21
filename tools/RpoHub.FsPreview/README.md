# FS attribution preview and isolated publication

This standalone .NET 8 tool is separate from the Worker, scheduled deployment and solution build. It accepts only local `RpoHub_Test_*` catalogs with integrated authentication. The original preview command issues SELECT statements. Only the explicit `--publish-test` command publishes decisions and reconciles unverified individual FS identifiers.

## Read-only comparison

Use stationary test copies with matching restored RPO subject identities for checkpoint comparisons.

```powershell
dotnet build tools/RpoHub.FsPreview -c Release
$preview = 'tools/RpoHub.FsPreview/bin/Release/net8.0/RpoHub.FsPreview.dll'
dotnet $preview --self-test
dotnet $preview RpoHub_Test_FS005_20261221 RpoHub_Test_FS006_20261220 F:\Analysis\H20
dotnet $preview RpoHub_Test_FS005_20261221 RpoHub_Test_FS006_20261221 F:\Analysis\H21
python tools/RpoHub.FsPreview/compare.py F:\Analysis\H20 F:\Analysis\H21
```

Choose new private output directories outside Git. Every run pins the latest selected publication per feed from migration 009 and the latest fully applied RPO checkpoint from migration 008. A missing normalization stamp, unfinished batch, active synchronization at a checkpoint check or changed input invalidates the run. The separate before/after checks assume immutable restored copies. Use the actual shared synchronization lock before any future persistent switch.

Only a directory containing `complete.json` has passed final checks. `DiagnosticLag` means the RPO copy predates the list. Both runs evaluate periods at the FS list date. Keep any result from a lagging RPO copy diagnostic only. The tool evaluates the two tax claims independently. It has no same-day cross-feed dispute resolution.

The `*-totals.tsv` files count source occurrences. The other TSVs contain one diagnostic result per distinct active payload and local record pointers. Do not publish or commit them. `RawId` belongs to the FS catalog. `RpoRawId` and `CandidateSubject` are the unique candidate's evidence, even for excluded or rejected claims. No candidate or more than one has no assigned pointer. Resolve a source value through its pinned publication and FS raw id. Use Quantity when counting occurrences. The six evidence positions are name, municipality, postal code, street and house tokens, one fully supporting seat, and uncertain text period. The first four use + for support, ! for disagreement and - for unavailable. Y means all three address fields agree on one seat. ? means an uncertain period was found. A single dash indicates no text evaluation.

The comparison requires identical FS publication metadata, unchanged membership and quantities, an identical rule version and increasing RPO checkpoint dates. It splits status changes from changed evidence, candidate pointers and provenance-only updates. It cannot detect replacement of one ambiguous candidate set by another of equal size if all emitted fields are unchanged. Re-run the complete preview on any changed checkpoint.

## Persistent test run

Use a single disposable SQL Server 2022 catalog containing applied RPO data and the two official FS lists imported through 009. Apply 011 explicitly using sqlcmd with `-I -b -f 65001`. The normal bootstrap does not enable attribution. Do not copy raw ids between catalogs.

```powershell
dotnet $preview --publish-test RpoHub_Test_Integrated FS_DSRDP
dotnet $preview --publish-test RpoHub_Test_Integrated FS_DPHS
dotnet $preview --publish-test RpoHub_Test_Integrated both
sqlcmd -S lpc:SRVHPV -d RpoHub_Test_Integrated -E -I -b -f 65001 -i tests/verify_fs_attribution.sql
```

The two feeds publish independently in income then VAT order. Each feed commits its own complete run. A second-feed failure leaves the first published. Use the single-feed command when the other list is unavailable or ahead of RPO. Repeat after interruption. A current run with the identical inputs and rules is a no-op. Each changed eligible input causes a full evaluation before comparing decision intervals. A rule change requires matching versions in the publisher and migration. Use a new version when correcting a published result.

The current registration view includes every role and status from the last published run. Check its publication, eligible peer, RPO batch and rule version against current inputs before use. Only the fully corroborated commercial individual subset enters the two FS-owned identifier namespaces. Group links and other supported candidates remain distinguishable in the view. A raw pointer in a decision pins evidence. It is not necessarily the latest RPO record after another synchronization. For a historical run, join its membership to decision intervals using FromRunId inclusive and UntilRunId exclusive as demonstrated in the verification script.

Run `python tests/fs_attribution.py <empty-test-database> <official-zip-directory> <worker-dll> <publisher-dll>` only on a fresh disposable schema with 009 and 011. This fixture intentionally writes synthetic data and injects a rollback trigger in the test catalog.
