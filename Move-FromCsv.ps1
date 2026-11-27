<#
.SYNOPSIS
Runs Move-WorkItems.ps1 once per work item listed in a CSV file.

.DESCRIPTION
CSV columns: `id` (required); `targetAreaPath`, `targetIterationPath` and `status` (all optional, as written by Get-TargetAreaPath.ps1).
The mover recomputes the target area and iteration from area-mapping.json for each item's live iteration, so the
CSV cannot override the rules. If the optional columns are present they must agree with the rules (a stale CSV is
skipped) and a `status` other than `mapped` skips the row. Skipped items are logged and do not count as failures.
Rollback mode only needs the id (it uses the snapshot).
Dry run is the default; pass -Execute to write. Each id is a separate run, so status.json and
rerun-ids.txt in the output folder record the outcome per item. Runs are parallel: -ThrottleLimit sets
how many items are processed at once (default 4; 1 is sequential). Shared log and status files are
written under a cross-process lock. By default a failure does not stop the loop; with -StopOnFailure
no new item is started after the first failure (items already running finish). Exit code is 1 if any item failed.
Requires PowerShell 7 (ForEach-Object -Parallel).

.EXAMPLE
.\Move-FromCsv.ps1 -CsvPath .\batch.csv                       # dry run
.\Move-FromCsv.ps1 -CsvPath .\batch.csv -Execute -ThrottleLimit 6
.\Move-FromCsv.ps1 -CsvPath .\batch.csv -Mode Rollback -Execute
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CsvPath,
    [ValidateSet('Migrate', 'Rollback')][string]$Mode = 'Migrate',
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'migration-config.json'),
    [string]$OutputDir = (Join-Path $PSScriptRoot 'output'),
    [ValidateRange(1, 16)][int]$ThrottleLimit = 4,
    [switch]$Execute,
    [switch]$StopOnFailure
)

$ErrorActionPreference = 'Stop'
$rows = @(Import-Csv $CsvPath)
if (-not $rows) { throw "No rows in $CsvPath." }
if (-not ($rows[0].PSObject.Properties.Name -contains 'id')) { throw "CSV needs an 'id' column." }

$script = Join-Path $PSScriptRoot 'Move-WorkItems.ps1'
$shell = (Get-Process -Id $PID).Path
$seen = @{}
$jobs = @()
$failed = [System.Collections.Concurrent.ConcurrentBag[int]]::new()

# Resolve every id and target area up front so bad rows are reported before anything runs.
foreach ($row in $rows) {
    $id = 0
    if (-not [int]::TryParse($row.id.Trim(), [ref]$id)) { Write-Host "Skipping invalid id '$($row.id)'" -ForegroundColor Yellow; continue }
    if ($seen[$id]) { Write-Host "[$id] duplicate in CSV, skipped"; continue }
    $seen[$id] = $true

    $area = $null
    $iteration = $null
    $csvStatus = $null
    if ($Mode -eq 'Migrate') {
        # The mover recomputes the target from the rules. These CSV columns are only checked against that result.
        $props = $row.PSObject.Properties.Name
        if ($props -contains 'targetIterationPath') { $iteration = $row.targetIterationPath }
        if ($props -contains 'targetAreaPath') { $area = $row.targetAreaPath }
        if ($props -contains 'status') { $csvStatus = $row.status }
    }
    $jobs += [pscustomobject]@{ id = $id; area = $area; iteration = $iteration; csvStatus = $csvStatus }
}
if ($StopOnFailure -and $failed.Count) { Write-Host 'Stopping: a row is invalid.' -ForegroundColor Red; $jobs = @() }

$abort = [System.Collections.Concurrent.ConcurrentDictionary[string, bool]]::new()
$jobs | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
    $job = $_
    $failedBag = $using:failed
    $abortFlags = $using:abort
    if ($using:StopOnFailure -and $abortFlags.ContainsKey('stop')) { Write-Host "[$($job.id)] not started, an earlier item failed"; return }

    $psArgs = @('-NoProfile', '-File', $using:script, '-Mode', $using:Mode, '-ConfigPath', $using:ConfigPath, '-OutputDir', $using:OutputDir, '-Ids', $job.id)
    if ($using:Mode -eq 'Migrate') {
        if ($job.area) { $psArgs += @('-ExpectedAreaPath', $job.area) }
        if ($job.iteration) { $psArgs += @('-ExpectedIterationPath', $job.iteration) }
        if ($job.csvStatus) { $psArgs += @('-CsvStatus', $job.csvStatus) }
    }
    if ($using:Execute) { $psArgs += '-Execute' }

    & $using:shell @psArgs
    if ($LASTEXITCODE -ne 0) { $failedBag.Add($job.id); [void]$abortFlags.TryAdd('stop', $true) }
}

$failedIds = @($failed | Sort-Object)
Write-Host "Processed $($seen.Count) id(s); failed: $(if ($failedIds) { $failedIds -join ', ' } else { 'none' }). See $(Join-Path $OutputDir 'status.json')"
if ($failedIds) { exit 1 }
