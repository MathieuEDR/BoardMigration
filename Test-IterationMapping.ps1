<#
.SYNOPSIS
Checks that every iteration path of the source tree (all depths) has a known mapping.

.DESCRIPTION
Walks the iteration tree of the source project below the source root (Engaged Consumers) and resolves each
node with the same rules the mover uses (Mapping.ps1). Every node must be either
  mapped          -> a target area and iteration, or
  do-not-migrate  -> explicitly ignored (rule or z) Archived at any depth).
Any `unmapped` node makes the script exit with code 1 and list the paths that still need a decision.
Source of the tree: -TreeJsonPath (JSON of the project's iteration classification tree, as returned by the
Azure DevOps API or MCP `work list_iterations` with a large depth), otherwise fetched with `az rest`.

.EXAMPLE
.\Test-IterationMapping.ps1
.\Test-IterationMapping.ps1 -TreeJsonPath .\tree.json -OutPath .\coverage.csv
#>
[CmdletBinding()]
param(
    [string]$TreeJsonPath,
    [string]$OutPath,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'migration-config.json'),
    [string]$MappingPath = (Join-Path $PSScriptRoot 'area-mapping.json')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Mapping.ps1')
$map = Import-AreaMapping $MappingPath
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json

if ($TreeJsonPath) { $tree = Get-Content $TreeJsonPath -Raw | ConvertFrom-Json }
else {
    $uri = "$($config.apiBase)/$([uri]::EscapeDataString($config.sourceProject))/_apis/wit/classificationnodes/iterations"
    $text = (& az rest --method get --resource 499b84ac-1321-427f-aa17-267ca6975798 --uri $uri --uri-parameters 'api-version=7.1' '$depth=20' -o json 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "az rest failed: $text" }
    $tree = $text | ConvertFrom-Json
}

$rows = [System.Collections.Generic.List[object]]::new()
function Walk($node, [string]$parentPath) {
    $path = if ($parentPath) { "$parentPath\$($node.name)" } else { $node.name }
    $r = Resolve-IterationTarget $map $path
    $rows.Add([pscustomobject]@{ iterationPath = $path; status = $r.status; targetAreaPath = $r.areaPath; targetIterationPath = $r.iterationPath; reason = $r.reason })
    foreach ($child in @($node.children)) { if ($child) { Walk $child $path } }
}
foreach ($root in @($tree)) { Walk $root '' }

$scoped = @($rows | Where-Object status -ne 'outside-scope')
if (-not $scoped) { throw "No iteration found under '$($map.sourceRoot)'. Is this the right tree?" }
if ($OutPath) { $scoped | Export-Csv $OutPath -NoTypeInformation -Encoding utf8; Write-Host "Wrote $OutPath" }

$scoped | Group-Object status | ForEach-Object { Write-Host ("{0,-15} {1}" -f $_.Name, $_.Count) }
$unmapped = @($scoped | Where-Object status -eq 'unmapped')
if ($unmapped) {
    Write-Host "`nFAILED: $($unmapped.Count) iteration path(s) have no mapping and no 'ignore':" -ForegroundColor Red
    $unmapped | ForEach-Object { Write-Host "  $($_.iterationPath)" }
    exit 1
}
Write-Host "`nOK: all $($scoped.Count) iteration paths under '$($map.sourceRoot)' are mapped or explicitly ignored." -ForegroundColor Green
