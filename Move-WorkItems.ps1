<#
.SYNOPSIS
Moves work items between Azure DevOps projects (Change project) with snapshots, a log and rollback.

.DESCRIPTION
Migrate mode: for each item it re-applies the mapping rules (area-mapping.json via Mapping.ps1) to the item's live
iteration path, at any depth, then snapshots the item and patches System.TeamProject / AreaPath / IterationPath,
verifies the result and logs it. The target is always computed from the rules. An area or iteration supplied by the
config or the CSV is only an expectation: a mismatch (stale CSV) skips the item.
Guards: items that are already in the target project, outside the source project, not `mapped` (do-not-migrate,
unmapped, outside scope, `z) Archived` at any depth), or whose CSV status is not `mapped`, are skipped and logged.
A skipped item does not stop the run, and nothing in the target project is ever changed or deleted for it.
All path comparisons are case-insensitive. Real errors (API failure, failed verification) stop the run at the first failure.
Rollback mode: restores project, area and iteration from the snapshot (not automatic).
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
    [string]$MappingPath = (Join-Path $PSScriptRoot 'area-mapping.json'),
    [string]$OutputDir = (Join-Path $PSScriptRoot 'output'),
    [int[]]$Ids,
    [string]$ExpectedAreaPath,
    [string]$ExpectedIterationPath,
    [string]$CsvStatus,
    [switch]$Execute
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Mapping.ps1')
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$areaMap = Import-AreaMapping $MappingPath
$snapshotDir = Join-Path $OutputDir 'snapshots'
$logPath = Join-Path $OutputDir 'log.csv'
New-Item -ItemType Directory -Force $snapshotDir | Out-Null

# Several runs can execute in parallel (Move-FromCsv.ps1 -ThrottleLimit), so every write to the shared
# log and status files happens inside this cross-process mutex.
$mutex = [System.Threading.Mutex]::new($false, 'Global\BoardMigrationOutput')
function Use-OutputLock([scriptblock]$Action) {
    [void]$mutex.WaitOne()
    try { & $Action } finally { $mutex.ReleaseMutex() }
}

function Write-Log($id, $operation, $before, $after, $result, $err = '') {
    $row = @(
        ((Get-Date).ToUniversalTime().ToString('s') + 'Z'), $id, $operation,
        $(if ($Execute) { 'execute' } else { 'dry-run' }), $before, $after, $result, $err
    ) | ForEach-Object { '"' + ([string]$_ -replace '"', '""') + '"' }
    Use-OutputLock {
        if (-not (Test-Path $logPath)) { 'timestamp,id,operation,mode,before,after,result,error' | Set-Content $logPath }
        Add-Content $logPath ($row -join ',')
    }
}

$statusPath = Join-Path $OutputDir 'status.json'
$rerunPath = Join-Path $OutputDir 'rerun-ids.txt'

# Latest outcome per item, saved after every item so an interrupted run is still recorded.
# The file is re-read under the lock so parallel runs do not overwrite each other's entries.
# Status values: success, failed, skipped, dry-run, not-attempted.
function Set-Status($id, [string]$state, [string]$err = '') {
    Use-OutputLock {
        $status = [ordered]@{}
        if (Test-Path $statusPath) {
            (Get-Content $statusPath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $status[$_.Name] = $_.Value }
        }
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
}

function Invoke-Ado([string]$Method, [int]$Id, [string]$BodyFile) {
    # 499b84ac-... is the Azure DevOps resource ID. az rest handles the auth token.
    $uri = "$($config.apiBase)/_apis/wit/workitems/$Id"
    $azArgs = @('rest', '--method', $Method, '--resource', '499b84ac-1321-427f-aa17-267ca6975798', '-o', 'json', '--uri-parameters', 'api-version=7.1')
    if ($Method -eq 'get') { $azArgs += '$expand=all' }
    else { $azArgs += @('--headers', 'Content-Type=application/json-patch+json', '--body', "@$BodyFile") }
    $azArgs += @('--uri', $uri)
    # Reads are retried: with several parallel az processes an occasional call returns non-JSON output.
    $attempts = if ($Method -eq 'get') { 3 } else { 1 }
    # az may print warnings (e.g. the cp1252 encoding warning) on stderr. Only stdout is parsed, stderr is kept for error messages.
    $env:PYTHONUTF8 = '1'
    $errFile = New-TemporaryFile
    try {
        for ($try = 1; $try -le $attempts; $try++) {
            $out = & az @azArgs 2>$errFile
            $exit = $LASTEXITCODE
            $text = ($out -join "`n")
            $errText = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue)
            $parseError = $null
            if ($exit -eq 0) {
                try { return ($text | ConvertFrom-Json) } catch { $parseError = $_.Exception.Message }
            }
            if ($try -lt $attempts) { Start-Sleep -Seconds (2 * $try); continue }
            if ($exit -ne 0) { throw "az rest $Method failed for work item ${Id}: $errText $text" }
            throw "az rest $Method returned unreadable output for work item ${Id}: $parseError. Output: $($text.Substring(0, [Math]::Min(300, $text.Length)))"
        }
    }
    finally { Remove-Item $errFile -Force -ErrorAction SilentlyContinue }
}

function Set-Location-Fields([int]$Id, [int]$Rev, [string]$Project, [string]$Area, [string]$Iteration, [switch]$ClearAssignee) {
    $patch = @(
        @{ op = 'test'; path = '/rev'; value = $Rev },
        @{ op = 'add'; path = '/fields/System.TeamProject'; value = $Project },
        @{ op = 'add'; path = '/fields/System.AreaPath'; value = $Area },
        @{ op = 'add'; path = '/fields/System.IterationPath'; value = $Iteration }
    )
    if ($ClearAssignee) { $patch += @{ op = 'remove'; path = '/fields/System.AssignedTo' } }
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

$items = @($config.items)
if ($Ids) {
    # In Migrate mode any id is accepted: the target always comes from the mapping rules, never from the caller.
    # The config / CSV area and iteration are only expectations that must match the rules.
    $known = @{}
    foreach ($i in $items) { $known[[int]$i.id] = $i }
    $items = @($Ids | ForEach-Object { if ($known.ContainsKey([int]$_)) { $known[[int]$_] } else { [pscustomobject]@{ id = $_ } } })
    if ($Ids.Count -eq 1 -and ($ExpectedAreaPath -or $ExpectedIterationPath)) {
        $items = @([pscustomobject]@{ id = $Ids[0]; targetAreaPath = $ExpectedAreaPath; targetIterationPath = $ExpectedIterationPath })
    }
}
elseif ($ExpectedAreaPath -or $ExpectedIterationPath) { throw '-ExpectedAreaPath and -ExpectedIterationPath require exactly one id in -Ids.' }
if (-not $items) { throw 'No items: pass -Ids or list items in the config.' }

# A guard rejection is not an error: the item is left where it is, logged as skipped, and the run continues.
function Skip-Item([int]$Id, $Current, [string]$Reason) {
    Write-Log $Id 'move' (Get-Summary $Current) '' 'skipped' $Reason
    Set-Status $Id 'skipped' $Reason
    Write-Host "[$Id] skipped: $Reason" -ForegroundColor Yellow
}

foreach ($item in $items) {
    $id = [int]$item.id
    try {
        $snapPath = Join-Path $snapshotDir "$id.json"
        $current = Invoke-Ado 'get' $id
        $f = $current.fields

        if ($Mode -eq 'Migrate') {
            if ($f.'System.TeamProject' -eq $config.targetProject) {
                # Already moved (or created in the target): never touched, nothing is removed or changed.
                Skip-Item $id $current 'already in target project'; continue
            }
            if ($f.'System.TeamProject' -ne $config.sourceProject) { Skip-Item $id $current "project '$($f.'System.TeamProject')' is not the source project"; continue }
            if ($CsvStatus -and $CsvStatus -ne 'mapped') { Skip-Item $id $current "CSV status is '$CsvStatus'"; continue }

            # The rules are applied to the live iteration of the item, at any depth.
            $iter = $f.'System.IterationPath'
            $target = Resolve-IterationTarget $areaMap $iter
            if ($target.status -ne 'mapped') { Skip-Item $id $current "iteration '$iter' is $($target.status) ($($target.reason))"; continue }
            $targetArea = $target.areaPath
            $targetIteration = $target.iterationPath
            if ($item.targetAreaPath -and $item.targetAreaPath -ne $targetArea) { Skip-Item $id $current "expected area '$($item.targetAreaPath)' differs from the rules ('$targetArea'), stale CSV or config?"; continue }
            if ($item.targetIterationPath -and $item.targetIterationPath -ne $targetIteration) { Skip-Item $id $current "expected iteration '$($item.targetIterationPath)' differs from the rules ('$targetIteration'), stale CSV or config?"; continue }

            $current | ConvertTo-Json -Depth 20 | Set-Content $snapPath -Encoding utf8
            Write-Log $id 'snapshot' (Get-Summary $current) '' 'ok'

            if (-not $Execute) {
                Set-Status $id 'dry-run'
                Write-Host "[$id] DRY RUN: '$($f.'System.Title')' [$($f.'System.State')] -> $targetArea | $targetIteration"
                continue
            }

            # Assignees whose account was removed cannot be carried over: the item is moved unassigned.
            $a = $f.'System.AssignedTo'
            $clearAssignee = [bool]($a -and ($a.inactive -or $a.isDeletedInOrigin))
            if ($clearAssignee) {
                Write-Log $id 'assignee' "$($a.displayName) <$($a.uniqueName)>" '' 'will-clear' 'assignee account is inactive or deleted'
            }

            $moved = $null
            try {
                $moved = Set-Location-Fields $id $current.rev $config.targetProject $targetArea $targetIteration -ClearAssignee:$clearAssignee
            }
            catch {
                # The target project may reject an assignee it cannot resolve. Retry once, unassigned.
                if ($clearAssignee -or -not $a -or $_.Exception.Message -notmatch 'identity|AssignedTo|TF401|VS402') { throw }
                Write-Log $id 'assignee' "$($a.displayName) <$($a.uniqueName)>" '' 'cleared-on-retry' $_.Exception.Message
                $clearAssignee = $true
                $moved = Set-Location-Fields $id $current.rev $config.targetProject $targetArea $targetIteration -ClearAssignee
            }
            $m = $moved.fields
            $problems = @()
            if ($m.'System.TeamProject' -ne $config.targetProject) { $problems += 'project' }
            if ($m.'System.AreaPath' -ne $targetArea) { $problems += 'area' }
            if ($m.'System.IterationPath' -ne $targetIteration) { $problems += 'iteration' }
            foreach ($name in 'System.State', 'System.Title', 'System.Tags') {
                if ($m.$name -ne $f.$name) { $problems += $name }
            }
            $expectedAssignee = if ($clearAssignee) { $null } else { $f.'System.AssignedTo'.uniqueName }
            if ($m.'System.AssignedTo'.uniqueName -ne $expectedAssignee) { $problems += 'assignee' }
            $result = if ($problems) { 'verify-failed' } else { 'ok' }
            Write-Log $id 'move' (Get-Summary $current) (Get-Summary $moved) $result ($problems -join ',')
            Write-Host "[$id] moved$(if ($clearAssignee) { ' (assignee cleared)' }), verify: $result $($problems -join ',')"
            if ($problems) { throw "verification failed: $($problems -join ',')" }
            Set-Status $id 'success' $(if ($clearAssignee) { "assignee cleared (was $($a.displayName) <$($a.uniqueName)>)" } else { '' })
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
            $sa = $s.'System.AssignedTo'
            if ($sa -and $back.fields.'System.AssignedTo'.uniqueName -ne $sa.uniqueName) {
                # The migration may have cleared an unresolvable assignee. Put it back from the snapshot.
                $restore = @(
                    @{ op = 'test'; path = '/rev'; value = $back.rev },
                    @{ op = 'add'; path = '/fields/System.AssignedTo'; value = $(if ($sa.uniqueName) { $sa.uniqueName } else { $sa.displayName }) }
                )
                $tmp = New-TemporaryFile
                try {
                    ConvertTo-Json -InputObject $restore -Depth 5 | Set-Content $tmp -Encoding utf8
                    $back = Invoke-Ado 'patch' $id $tmp
                }
                catch { Write-Host "[$id] could not restore assignee '$($sa.displayName)': $($_.Exception.Message)" -ForegroundColor Yellow }
                finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
            }
            $b = $back.fields
            $assigneeOk = $b.'System.AssignedTo'.uniqueName -eq $s.'System.AssignedTo'.uniqueName -or
                          ($sa -and ($sa.inactive -or $sa.isDeletedInOrigin))
            $ok = $b.'System.TeamProject' -eq $s.'System.TeamProject' -and $b.'System.State' -eq $s.'System.State' -and
                  $assigneeOk -and $b.'System.Tags' -eq $s.'System.Tags'
            Write-Log $id 'rollback' (Get-Summary $current) (Get-Summary $back) $(if ($ok) { 'ok' } else { 'verify-failed' })
            Write-Host "[$id] rolled back, verify: $(if ($ok) { 'ok' } else { 'FAILED' })"
            if (-not $ok) { throw 'rollback verification failed' }
            Set-Status $id 'success'
        }
    }
    catch {
        Write-Log $id $Mode.ToLower() '' '' 'error' "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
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
