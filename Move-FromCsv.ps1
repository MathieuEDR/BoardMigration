<#
.SYNOPSIS
Runs Move-WorkItems.ps1 once per work item listed in a CSV file.

.DESCRIPTION
CSV columns: `id` (required) and `targetAreaPath` (optional).
For Migrate mode each id needs a target area, either from the CSV or from migration-config.json.
Rollback mode only needs the id (it uses the snapshot).
Dry run is the default; pass -Execute to write. Each id is a separate run, so status.json and
rerun-ids.txt in the output folder record the outcome per item. By default a failure does not stop
the loop; use -StopOnFailure to stop at the first one. Exit code is 1 if any item failed.

.EXAMPLE
.\Move-FromCsv.ps1 -CsvPath .\batch.csv                       # dry run
.\Move-FromCsv.ps1 -CsvPath .\batch.csv -Execute
.\Move-FromCsv.ps1 -CsvPath .\batch.csv -Mode Rollback -Execute
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CsvPath,
    [ValidateSet('Migrate', 'Rollback')][string]$Mode = 'Migrate',
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'migration-config.json'),
    [string]$OutputDir = (Join-Path $PSScriptRoot 'output'),
    [switch]$Execute,
    [switch]$StopOnFailure
)

$ErrorActionPreference = 'Stop'
$rows = @(Import-Csv $CsvPath)
if (-not $rows) { throw "No rows in $CsvPath." }
if (-not ($rows[0].PSObject.Properties.Name -contains 'id')) { throw "CSV needs an 'id' column." }

$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$script = Join-Path $PSScriptRoot 'Move-WorkItems.ps1'
$shell = (Get-Process -Id $PID).Path
$failed = @()
$seen = @{}

foreach ($row in $rows) {
    $id = 0
    if (-not [int]::TryParse($row.id.Trim(), [ref]$id)) { Write-Host "Skipping invalid id '$($row.id)'" -ForegroundColor Yellow; continue }
    if ($seen[$id]) { Write-Host "[$id] duplicate in CSV, skipped"; continue }
    $seen[$id] = $true

    $psArgs = @('-NoProfile', '-File', $script, '-Mode', $Mode, '-ConfigPath', $ConfigPath, '-OutputDir', $OutputDir, '-Ids', $id)
    if ($Mode -eq 'Migrate') {
        $area = if ($row.PSObject.Properties.Name -contains 'targetAreaPath') { $row.targetAreaPath } else { $null }
        if (-not $area) { $area = ($config.items | Where-Object { $_.id -eq $id }).targetAreaPath }
        if (-not $area) {
            Write-Host "[$id] no target area in the CSV or config, skipped" -ForegroundColor Red
            $failed += $id; if ($StopOnFailure) { break } else { continue }
        }
        $psArgs += @('-TargetAreaPath', $area)
    }
    if ($Execute) { $psArgs += '-Execute' }

    & $shell @psArgs
    if ($LASTEXITCODE -ne 0) {
        $failed += $id
        if ($StopOnFailure) { Write-Host 'Stopping at first failure.' -ForegroundColor Red; break }
    }
}

Write-Host "Processed $($seen.Count) id(s); failed: $(if ($failed) { $failed -join ', ' } else { 'none' }). See $(Join-Path $OutputDir 'status.json')"
if ($failed) { exit 1 }
