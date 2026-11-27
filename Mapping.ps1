# Shared mapping logic (dot-sourced by Get-TargetAreaPath.ps1, Move-WorkItems.ps1 and Test-IterationMapping.ps1).
# One implementation so the mapper, the mover and the coverage check can never disagree.

function Import-AreaMapping([string]$Path) {
    $map = Get-Content $Path -Raw | ConvertFrom-Json
    # Longest source prefix wins.
    $map | Add-Member -NotePropertyName sortedRules -NotePropertyValue @($map.rules | Sort-Object { $_.source.Length } -Descending) -Force
    $map
}

function Test-SprintLeaf([string]$Name) { $Name -match '(^|\s)Sprint \d{1,3}$' }

<#
Resolves one source iteration path to its target.
Returns: status (mapped | do-not-migrate | unmapped | outside-scope), areaPath, iterationPath, reason.
All comparisons are case-insensitive. Nested paths are resolved at any depth.
#>
function Resolve-IterationTarget($Map, [string]$IterationPath) {
    $result = [ordered]@{ status = 'outside-scope'; areaPath = ''; iterationPath = ''; reason = 'not under the source root' }
    $path = $IterationPath.Trim().TrimEnd('\')
    $rootBare = $Map.sourceRoot.TrimEnd('\')
    if (-not ($path -eq $rootBare -or $path.StartsWith($Map.sourceRoot, [StringComparison]::OrdinalIgnoreCase))) { return [pscustomobject]$result }

    $rel = if ($path.Length -gt $rootBare.Length) { $path.Substring($Map.sourceRoot.Length) } else { '' }
    $segments = if ($rel) { $rel -split '\\' } else { @() }

    # Archived folders are never migrated, whatever the depth.
    foreach ($seg in $segments) {
        if ($seg.StartsWith('z) Archived', [StringComparison]::OrdinalIgnoreCase)) {
            $result.status = 'do-not-migrate'; $result.reason = "archived folder '$seg'"
            return [pscustomobject]$result
        }
    }

    $result.status = 'unmapped'; $result.reason = 'no rule matches this path'
    foreach ($rule in $Map.sortedRules) {
        $isMatch = $rel -eq $rule.source -or (-not $rule.exact -and $rule.source -and $rel.StartsWith($rule.source + '\', [StringComparison]::OrdinalIgnoreCase))
        if (-not $isMatch) { continue }
        if ($null -eq $rule.area) {
            $result.status = 'do-not-migrate'; $result.reason = "rule '$($rule.source)'"
            return [pscustomobject]$result
        }
        $ruleArea = $rule.area
        # sprintArea: the first level below the rule folder is a numbered sprint, so it takes that area instead.
        if ($rule.PSObject.Properties.Name -contains 'sprintArea' -and $rel.Length -gt $rule.source.Length) {
            $firstBelow = ($rel.Substring($rule.source.Length + 1) -split '\\')[0]
            if (Test-SprintLeaf $firstBelow) { $ruleArea = $rule.sprintArea }
        }
        $result.areaPath = if ($ruleArea) { $Map.targetAreaRoot + $ruleArea } else { $Map.targetAreaRoot.TrimEnd('\') }
        $result.status = 'mapped'; $result.reason = "rule '$($rule.source)'"
        break
    }
    if ($result.status -ne 'mapped') { return [pscustomobject]$result }

    # Numbered sprint of a listed team folder inside the window -> Sprint N, otherwise the target iteration root.
    $result.iterationPath = $Map.targetIterationRoot
    if ($segments.Count -gt 1) {
        $parent = $segments[0..($segments.Count - 2)] -join '\'
        $leaf = $segments[-1]
        if (($Map.sprintFolders -contains $parent) -and (Test-SprintLeaf $leaf)) {
            $n = [int]($leaf -replace '^.*Sprint (\d{1,3})$', '$1')
            if ($n -ge $Map.sprintWindow.min -and $n -le $Map.sprintWindow.max) { $result.iterationPath = "$($Map.targetIterationRoot)\Sprint $n" }
        }
    }
    [pscustomobject]$result
}
