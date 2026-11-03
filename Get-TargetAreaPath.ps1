<#
.SYNOPSIS
Maps source iteration paths to target area paths and writes the result as CSV.

.DESCRIPTION
Input is either -IterationPath (one or more paths) or -CsvPath (a CSV with an `iterationPath` column;
other columns such as `id` are kept). Rules come from area-mapping.json (longest prefix wins), so
sprint folders map to their parent area.
Output columns: the input columns, plus `targetAreaPath` and `status`.
Status: mapped, do-not-migrate, unmapped (inside Engaged Consumers but no rule), outside-scope.
Rows with status `mapped` can be fed straight to Move-FromCsv.ps1 (columns `id`, `targetAreaPath`).
Read-only: it makes no calls to Azure DevOps.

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
$map = Get-Content $MappingPath -Raw | ConvertFrom-Json
$rules = $map.rules | Sort-Object { $_.source.Length } -Descending

if ($CsvPath) {
    $rows = @(Import-Csv $CsvPath)
    if (-not ($rows[0].PSObject.Properties.Name -contains 'iterationPath')) { throw "CSV needs an 'iterationPath' column." }
}
elseif ($IterationPath) {
    $rows = @($IterationPath | ForEach-Object { [pscustomobject]@{ iterationPath = $_ } })
}
else { throw 'Provide -IterationPath or -CsvPath.' }

$result = foreach ($row in $rows) {
    $path = $row.iterationPath.Trim().TrimEnd('\')
    $area = ''
    $status = 'outside-scope'
    if ($path.StartsWith($map.sourceRoot, [StringComparison]::OrdinalIgnoreCase)) {
        $rel = $path.Substring($map.sourceRoot.Length)
        $status = 'unmapped'
        foreach ($rule in $rules) {
            if ($rel -eq $rule.source -or (-not $rule.exact -and $rel.StartsWith($rule.source + '\', [StringComparison]::OrdinalIgnoreCase))) {
                if ($rule.area) { $area = $map.targetAreaRoot + $rule.area; $status = 'mapped' }
                else { $status = 'do-not-migrate' }
                break
            }
        }
    }
    $row | Select-Object *, @{ n = 'targetAreaPath'; e = { $area } }, @{ n = 'status'; e = { $status } }
}

if ($OutPath) { $result | Export-Csv $OutPath -NoTypeInformation -Encoding utf8; Write-Host "Wrote $OutPath" }
else { $result | ConvertTo-Csv -NoTypeInformation }
