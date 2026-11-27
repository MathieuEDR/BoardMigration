# BoardMigration

Moves Azure DevOps work items from `Business Technology Board` to `Brands and Commercial Excellence` using the REST "change project" mechanism. The ID, history, comments and links are kept.

## Prerequisites
- Azure CLI, signed in with `az login` (uses `az rest`; no extension needed).
- Permission to move work items in both projects.

## Usage
```powershell
.\Move-WorkItems.ps1                              # dry run: snapshots only, no writes
.\Move-WorkItems.ps1 -Execute                     # move all items in the config
.\Move-WorkItems.ps1 -Execute -Ids 84183          # move one item
.\Move-WorkItems.ps1 -Mode Rollback -Execute -Ids 84183
```

## Batch from a CSV

`Get-TargetAreaPath.ps1 -CsvPath in.csv -OutPath out.csv` (or `-IterationPath <path>...`) maps source iteration paths to target areas and iterations using `area-mapping.json` (offline, read-only). It keeps the input columns (e.g. `id`) and adds `targetAreaPath`, `targetIterationPath`, `status` (`mapped`, `do-not-migrate`, `unmapped`, `outside-scope`) and `reason`. The iteration is `Sprint N` (62-80) for numbered sprints of the listed team folders, and the project root for everything else. The mapping code is in `Mapping.ps1` and is shared by every script, so they cannot disagree. All comparisons are case-insensitive and nested paths are resolved at any depth (any `z) Archived...` segment is do-not-migrate).

`Test-IterationMapping.ps1 [-TreeJsonPath tree.json] [-OutPath coverage.csv]` walks the whole iteration tree under `Engaged Consumers` (all depths) and checks that every path is either `mapped` (target area + iteration) or explicitly ignored (`do-not-migrate`). Any `unmapped` path fails the check (exit code 1) and is listed. Run it before every migration. Without `-TreeJsonPath` it reads the tree with `az rest`.

`Move-FromCsv.ps1 -CsvPath batch.csv [-Mode Rollback] [-Execute] [-ThrottleLimit 4] [-StopOnFailure]` runs `Move-WorkItems.ps1` once per id, in parallel (PowerShell 7, default 4 at a time; `-ThrottleLimit 1` is sequential). The log and status files are written under a cross-process lock.
Columns: `id` (required); `targetAreaPath`, `targetIterationPath` and `status` (optional). The mover always recomputes the target from the rules for the item's live iteration, so the CSV cannot override them: if the optional columns are present they must match, otherwise the item is skipped (stale CSV), and a `status` other than `mapped` skips the row. Rollback needs only `id`.
Dry run by default. A failed item does not stop the loop unless `-StopOnFailure` is set (then no new item is started after the first failure). Per-item results are in `output\status.json` and `output\rerun-ids.txt`.
All work item types (PBI, Bug, Task, Feature, Epic) are handled; the script has no type filter.

## Safety
- Dry run is the default. Writes need `-Execute`.
- Each move is guarded by a `/rev` test, so it aborts if someone edits the item in between.
- The rules are enforced by the mover itself, on the item's live iteration: only `mapped` items move. Items that are `do-not-migrate` (including `z) Archived` at any depth), `unmapped`, outside `Engaged Consumers`, outside the source project, or whose CSV/config expectation differs from the rules are skipped and logged.
- A guard rejection never stops the run. Only real errors (API failure, failed verification) do.
- Items already in the target project are skipped. Nothing in the target project is deleted or changed for them, and nothing in the legacy board is removed.
- Verifies project, area, iteration, state, title, tags and assignee after each move, and stops at the first failure. There is no automatic rollback.
- If the assignee account is inactive or deleted (or the target rejects the identity), the item is moved unassigned. The original assignee is logged (`log.csv`, operation `assignee`) and recorded in the `status.json` error text, and rollback restores it from the snapshot when possible.

## Output (`output\`, ignored by git)
- `snapshots\<id>.json`: full item (fields, relations) before the move, used for rollback.
- `log.csv`: timestamp, ID, operation, mode, before, after, result, error.
- `status.json`: latest outcome per item (`success`, `failed`, `skipped`, `dry-run`, `not-attempted`) with mode, timestamp and error. Updated after every item and kept across runs.
- `rerun-ids.txt`: IDs from Migrate runs that are `failed` or `not-attempted`. Re-run them with `-Execute -Ids <id>[,<id>]`.

## Config
Edit `migration-config.json` for the project names and the optional default item list (ids only: the target area and iteration always come from `area-mapping.json`).
The items moved by hand in the first pass (87490 and 96943) are not in the list. Their snapshots live in the session folder.

## Rollback
Restores project, area and iteration from the snapshot, then verifies state, assignee and tags. The original iteration path is only available from the snapshot.
