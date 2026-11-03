<#
.SYNOPSIS
Moves work items between Azure DevOps projects (Change project) with snapshots, a log and rollback.

.DESCRIPTION
Migrate mode: for each item in the config it snapshots the item, checks the guards, then patches
System.TeamProject / AreaPath / IterationPath, verifies the result and logs it.
Rollback mode: restores project, area and iteration from the snapshot.
Dry run is the default. Nothing is written to Azure DevOps without -Execute.
Requires the Azure CLI (`az rest`) and a signed-in session (`az login`). `az devops invoke` is not used because it failed with an internal CLI error on this machine.

.EXAMPLE
.\Move-WorkItems.ps1                       # dry run, snapshots only
.\Move-WorkItems.ps1 -Execute              # move all items in the config
.\Move-WorkItems.ps1 -Execute -Ids 84183   # move one item
.\Move-WorkItems.ps1 -Mode Rollback -Execute -Ids 84183
#>
[CmdletBinding()]
param(
    [ValidateSet('Migrate', 'Rollback')][string]$Mode = 'Migrate',
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'migration-config.json'),
    [string]$OutputDir = (Join-Path $PSScriptRoot 'output'),
    [int[]]$Ids,
    [string]$TargetAreaPath,
    [switch]$Execute
)

$ErrorActionPreference = 'Stop'
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$snapshotDir = Join-Path $OutputDir 'snapshots'
$logPath = Join-Path $OutputDir 'log.csv'
New-Item -ItemType Directory -Force $snapshotDir | Out-Null
if (-not (Test-Path $logPath)) {
    'timestamp,id,operation,mode,before,after,result,error' | Set-Content $logPath
}

function Write-Log($id, $operation, $before, $after, $result, $err = '') {
    $row = @(
        (Get-Date).ToUniversalTime().ToString('s') + 'Z', $id, $operation,
        $(if ($Execute) { 'execute' } else { 'dry-run' }), $before, $after, $result, $err
    ) | ForEach-Object { '"' + ([string]$_ -replace '"', '""') + '"' }
    Add-Content $logPath ($row -join ',')
}

$statusPath = Join-Path $OutputDir 'status.json'
$rerunPath = Join-Path $OutputDir 'rerun-ids.txt'
$status = [ordered]@{}
if (Test-Path $statusPath) {
    (Get-Content $statusPath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $status[$_.Name] = $_.Value }
}

# Latest outcome per item, saved after every item so an interrupted run is still recorded.
# Status values: success, failed, skipped, dry-run, not-attempted.
function Set-Status($id, [string]$state, [string]$err = '') {
    $status["$id"] = [ordered]@{
        status    = $state
        mode      = $Mode
        execute   = [bool]$Execute
        timestamp = (Get-Date).ToUniversalTime().ToString('s') + 'Z'
        error     = $err
    }
    $status | ConvertTo-Json -Depth 5 | Set-Content $statusPath -Encoding utf8
    $retry = @($status.Keys | Where-Object { $status[$_].mode -eq 'Migrate' -and $status[$_].status -in 'failed', 'not-attempted' })
    [System.IO.File]::WriteAllLines($rerunPath, [string[]]$retry)
}

function Invoke-Ado([string]$Method, [int]$Id, [string]$BodyFile) {
    # 499b84ac-... is the Azure DevOps resource ID. az rest handles the auth token.
    $uri = "$($config.apiBase)/_apis/wit/workitems/$Id"
    $azArgs = @('rest', '--method', $Method, '--resource', '499b84ac-1321-427f-aa17-267ca6975798', '-o', 'json', '--uri-parameters', 'api-version=7.1')
    if ($Method -eq 'get') { $azArgs += '$expand=all' }
    else { $azArgs += @('--headers', 'Content-Type=application/json-patch+json', '--body', "@$BodyFile") }
    $azArgs += @('--uri', $uri)
    $out = & az @azArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "az rest $Method failed for work item ${Id}: $($out -join ' ')" }
    ($out -join "`n") | ConvertFrom-Json
}

function Set-Location-Fields([int]$Id, [int]$Rev, [string]$Project, [string]$Area, [string]$Iteration) {
    $patch = @(
        @{ op = 'test'; path = '/rev'; value = $Rev },
        @{ op = 'add'; path = '/fields/System.TeamProject'; value = $Project },
        @{ op = 'add'; path = '/fields/System.AreaPath'; value = $Area },
        @{ op = 'add'; path = '/fields/System.IterationPath'; value = $Iteration }
    )
    $tmp = New-TemporaryFile
    try {
        ConvertTo-Json -InputObject $patch -Depth 5 | Set-Content $tmp -Encoding utf8
        Invoke-Ado 'patch' $Id $tmp
    }
    finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

function Get-Summary($wi) {
    $f = $wi.fields
    "rev=$($wi.rev);project=$($f.'System.TeamProject');area=$($f.'System.AreaPath');iter=$($f.'System.IterationPath');state=$($f.'System.State');assignee=$($f.'System.AssignedTo'.uniqueName);tags=$($f.'System.Tags')"
}

$items = $config.items
if ($TargetAreaPath) {
    # Items not in the config: the caller (e.g. Move-FromCsv.ps1) supplies the target area for a single id.
    if ($Ids.Count -ne 1) { throw '-TargetAreaPath requires exactly one id in -Ids.' }
    $items = @([pscustomobject]@{ id = $Ids[0]; targetAreaPath = $TargetAreaPath })
}
elseif ($Ids) {
    $items = $items | Where-Object { $Ids -contains $_.id }
    if ($Mode -eq 'Rollback') {
        # Rollback only needs the snapshot, so ids outside the config are allowed.
        $items = @($Ids | ForEach-Object { [pscustomobject]@{ id = $_; targetAreaPath = $null } })
    }
}
if (-not $items) { throw 'No matching items.' }

foreach ($item in $items) {
    $id = [int]$item.id
    try {
        $snapPath = Join-Path $snapshotDir "$id.json"
        $current = Invoke-Ado 'get' $id
        $f = $current.fields

        if ($Mode -eq 'Migrate') {
            if ($f.'System.TeamProject' -eq $config.targetProject) {
                Write-Log $id 'move' (Get-Summary $current) '' 'skipped' 'already in target project'
                Set-Status $id 'skipped' 'already in target project'
                Write-Host "[$id] already in target, skipped"; continue
            }
            $iter = $f.'System.IterationPath'
            if (-not $iter.StartsWith($config.requiredSourceIterationPrefix)) { throw "iteration '$iter' is outside the Engaged Consumers subtree" }
            foreach ($frag in $config.blockedSourceIterationFragments) {
                if ($iter.Contains($frag)) { throw "iteration '$iter' is a do-not-migrate path" }
            }

            $current | ConvertTo-Json -Depth 20 | Set-Content $snapPath -Encoding utf8
            Write-Log $id 'snapshot' (Get-Summary $current) '' 'ok'

            if (-not $Execute) {
                Set-Status $id 'dry-run'
                Write-Host "[$id] DRY RUN: '$($f.'System.Title')' [$($f.'System.State')] -> $($item.targetAreaPath)"
                continue
            }

            $moved = Set-Location-Fields $id $current.rev $config.targetProject $item.targetAreaPath $config.targetIterationPath
            $m = $moved.fields
            $problems = @()
            if ($m.'System.TeamProject' -ne $config.targetProject) { $problems += 'project' }
            if ($m.'System.AreaPath' -ne $item.targetAreaPath) { $problems += 'area' }
            foreach ($name in 'System.State', 'System.Title', 'System.Tags') {
                if ($m.$name -ne $f.$name) { $problems += $name }
            }
            if ($m.'System.AssignedTo'.uniqueName -ne $f.'System.AssignedTo'.uniqueName) { $problems += 'assignee' }
            $result = if ($problems) { 'verify-failed' } else { 'ok' }
            Write-Log $id 'move' (Get-Summary $current) (Get-Summary $moved) $result ($problems -join ',')
            Write-Host "[$id] moved, verify: $result $($problems -join ',')"
            if ($problems) { throw "verification failed: $($problems -join ',')" }
            Set-Status $id 'success'
        }
        else {
            if (-not (Test-Path $snapPath)) { throw "no snapshot at $snapPath" }
            $snap = Get-Content $snapPath -Raw | ConvertFrom-Json
            $s = $snap.fields
            if (-not $Execute) {
                Set-Status $id 'dry-run'
                Write-Host "[$id] DRY RUN rollback -> $($s.'System.TeamProject') | $($s.'System.AreaPath') | $($s.'System.IterationPath')"
                continue
            }
            $back = Set-Location-Fields $id $current.rev $s.'System.TeamProject' $s.'System.AreaPath' $s.'System.IterationPath'
            $b = $back.fields
            $ok = $b.'System.TeamProject' -eq $s.'System.TeamProject' -and $b.'System.State' -eq $s.'System.State' -and
                  $b.'System.AssignedTo'.uniqueName -eq $s.'System.AssignedTo'.uniqueName -and $b.'System.Tags' -eq $s.'System.Tags'
            Write-Log $id 'rollback' (Get-Summary $current) (Get-Summary $back) $(if ($ok) { 'ok' } else { 'verify-failed' })
            Write-Host "[$id] rolled back, verify: $(if ($ok) { 'ok' } else { 'FAILED' })"
            if (-not $ok) { throw 'rollback verification failed' }
            Set-Status $id 'success'
        }
    }
    catch {
        Write-Log $id $Mode.ToLower() '' '' 'error' $_.Exception.Message
        Set-Status $id 'failed' $_.Exception.Message
        Write-Host "[$id] ERROR: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host 'Stopping at first failure.' -ForegroundColor Red
        $all = @($items)
        $idx = [array]::IndexOf($all, $item)
        for ($i = $idx + 1; $i -lt $all.Count; $i++) {
            Set-Status ([int]$all[$i].id) 'not-attempted' 'run stopped after an earlier failure'
        }
        Write-Host "Status: $statusPath. Re-run list: $rerunPath"
        exit 1
    }
}
Write-Host "Status: $statusPath. Re-run list: $rerunPath"
Write-Host "Done. Log: $logPath"
