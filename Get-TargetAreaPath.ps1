<#
.SYNOPSIS
Maps source iteration paths to target area and iteration paths and writes the result as CSV.

.DESCRIPTION
Input is either -IterationPath (one or more paths) or -CsvPath (a CSV with an `iterationPath` column;
other columns such as `id` are kept). Rules come from area-mapping.json (longest prefix wins), so
sprint folders map to their parent area. The target iteration is `Sprint N` of the target project when
the source is a numbered sprint of a listed team folder with N in the sprint window (62-80); every other
mapped item goes to the root iteration of the target project.
Output columns: the input columns, plus `targetAreaPath`, `targetIterationPath`, `status` and `reason`.
Status: mapped, do-not-migrate, unmapped (inside Engaged Consumers but no rule), outside-scope.
Rows with status `mapped` can be fed straight to Move-FromCsv.ps1 (columns `id`, `targetAreaPath`, `targetIterationPath`, `status`).
The logic lives in Mapping.ps1 and is shared with Move-WorkItems.ps1. Read-only: it makes no calls to Azure DevOps.

.EXAMPLE
.\Get-TargetAreaPath.ps1 -IterationPath 'Business Technology Board\Engaged Consumers\GDT Software Engineering\CRM\CRM Sprint 68'
.\Get-TargetAreaPath.ps1 -CsvPath .\in.csv -OutPath .\out.csv
#>
[CmdletBinding()]
param(
    [string[]]$IterationPath,
    [string]$CsvPath,
    [string]$OutPath,
    [string]$MappingPath = (Join-Path $PSScriptRoot 'area-mapping.json')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Mapping.ps1')
$map = Import-AreaMapping $MappingPath

if ($CsvPath) {
    $rows = @(Import-Csv $CsvPath)
    # The Azure DevOps "Export to CSV" header is "Iteration Path": accept it as well.
    $rows = @($rows | ForEach-Object {
        if (-not ($_.PSObject.Properties.Name -contains 'iterationPath') -and ($_.PSObject.Properties.Name -contains 'Iteration Path')) {
            $_ | Add-Member -NotePropertyName iterationPath -NotePropertyValue $_.'Iteration Path' -PassThru
        } else { $_ }
    })
    if (-not ($rows[0].PSObject.Properties.Name -contains 'iterationPath')) { throw "CSV needs an 'iterationPath' (or 'Iteration Path') column." }
}
elseif ($IterationPath) {
    $rows = @($IterationPath | ForEach-Object { [pscustomobject]@{ iterationPath = $_ } })
}
else { throw 'Provide -IterationPath or -CsvPath.' }

$result = foreach ($row in $rows) {
    $r = Resolve-IterationTarget $map $row.iterationPath
    $row | Select-Object *, @{ n = 'targetAreaPath'; e = { $r.areaPath } }, @{ n = 'targetIterationPath'; e = { $r.iterationPath } }, @{ n = 'status'; e = { $r.status } }, @{ n = 'reason'; e = { $r.reason } }
}

if ($OutPath) { $result | Export-Csv $OutPath -NoTypeInformation -Encoding utf8; Write-Host "Wrote $OutPath" }
else { $result | ConvertTo-Csv -NoTypeInformation }
