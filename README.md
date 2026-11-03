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

`Get-TargetAreaPath.ps1 -CsvPath in.csv -OutPath out.csv` (or `-IterationPath <path>...`) maps source iteration paths to target areas using `area-mapping.json` (offline, read-only). It keeps the input columns (e.g. `id`) and adds `targetAreaPath` and `status` (`mapped`, `do-not-migrate`, `unmapped`, `outside-scope`).

`Move-FromCsv.ps1 -CsvPath batch.csv [-Mode Rollback] [-Execute] [-StopOnFailure]` runs `Move-WorkItems.ps1` once per id.
Columns: `id` (required), `targetAreaPath` (optional; falls back to `migration-config.json`). Rollback needs only `id`.
Dry run by default. A failed item does not stop the loop unless `-StopOnFailure` is set. Per-item results are in `output\status.json` and `output\rerun-ids.txt`.

## Safety
- Dry run is the default. Writes need `-Execute`.
- Each move is guarded by a `/rev` test, so it aborts if someone edits the item in between.
- Refuses items outside `Engaged Consumers` and items under `z) Archived`.
- Skips items already in the target project.
- Verifies project, area, state, title, tags and assignee after each move, and stops at the first failure.

## Output (`output\`, ignored by git)
- `snapshots\<id>.json`: full item (fields, relations) before the move, used for rollback.
- `log.csv`: timestamp, ID, operation, mode, before, after, result, error.
- `status.json`: latest outcome per item (`success`, `failed`, `skipped`, `dry-run`, `not-attempted`) with mode, timestamp and error. Updated after every item and kept across runs.
- `rerun-ids.txt`: IDs from Migrate runs that are `failed` or `not-attempted`. Re-run them with `-Execute -Ids <id>[,<id>]`.

## Config
Edit `migration-config.json` for the project names, the target iteration (project root) and the item list with each item's target area.
The items moved by hand in the first pass (87490 and 96943) are not in the list. Their snapshots live in the session folder.

## Rollback
Restores project, area and iteration from the snapshot, then verifies state, assignee and tags. The original iteration path is only available from the snapshot.
