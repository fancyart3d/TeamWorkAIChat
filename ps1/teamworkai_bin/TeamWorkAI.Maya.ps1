#requires -Version 5.1
# Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
<#
TeamWorkAI.Maya.ps1
Version 3.6.0
#>

# Версия модуля для module_versions в run.json.
$script:MayaModuleVersion = '3.6.0'

# ============================ MAYA CONFIGURATION ============================
# Maya commandPort is managed by TeamWorkAI in every profile. It is created
# only when a model invokes maya_start or maya_command and stays on loopback.
# securityWarning=False suppresses the per-commandPort approval dialog only.
if (-not (Get-Variable -Name MayaCommandPort -ErrorAction SilentlyContinue)) { $MayaCommandPort = 7001 }
if (-not (Get-Variable -Name MayaCommandHost -ErrorAction SilentlyContinue)) { $MayaCommandHost = '127.0.0.1' }
if (-not (Get-Variable -Name MayaSecurityWarning -ErrorAction SilentlyContinue)) { $MayaSecurityWarning = $false }
if (-not (Get-Variable -Name MayaCommandTimeoutSec -ErrorAction SilentlyContinue)) { $MayaCommandTimeoutSec = 120 }
if (-not (Get-Variable -Name MayaStartupTimeoutSec -ErrorAction SilentlyContinue)) { $MayaStartupTimeoutSec = 250 }
if (-not (Get-Variable -Name MayaHandshakeAttemptTimeoutSec -ErrorAction SilentlyContinue)) { $MayaHandshakeAttemptTimeoutSec = 8 }       # Each handshake probe has a bounded timeout.
if (-not (Get-Variable -Name MayaHandshakeRetryIntervalSec -ErrorAction SilentlyContinue)) { $MayaHandshakeRetryIntervalSec = 5 }        # Minimum interval between transient handshake probes.
if (-not (Get-Variable -Name MayaStartupStageBoundariesSec -ErrorAction SilentlyContinue)) { $MayaStartupStageBoundariesSec = @(40, 130, 250) } # Cumulative checkpoints: 40s, then +90s, then +120s.
if (-not (Get-Variable -Name MayaStartupPollIntervalMs -ErrorAction SilentlyContinue)) { $MayaStartupPollIntervalMs = 500 }          # Internal process/port polling; never calls the model or dispatcher.
if (-not (Get-Variable -Name MayaStartupTreeSnapshotIntervalSec -ErrorAction SilentlyContinue)) { $MayaStartupTreeSnapshotIntervalSec = 10 }  # Refresh owned child-process evidence during startup.
if (-not (Get-Variable -Name MayaCommandBufferSize -ErrorAction SilentlyContinue)) { $MayaCommandBufferSize = 2097152 }          # 2 MB: headroom over the 500 KB code limit base64-wrapped in the wrapper payload.
if (-not (Get-Variable -Name MaxMayaCommandChars -ErrorAction SilentlyContinue)) { $MaxMayaCommandChars = 500000 }
# $MayaBin is set in TeamWorkAI.ps1; do not override here.  # Explicit Maya bin directory; change only if Maya is installed elsewhere.
if (-not (Get-Variable -Name MayaDefaultInstallation -ErrorAction SilentlyContinue)) { $MayaDefaultInstallation = '' }
if (-not (Get-Variable -Name MayaCloseOnModelEnd -ErrorAction SilentlyContinue)) { $MayaCloseOnModelEnd = $true }
if (-not (Get-Variable -Name MayaQuitGraceSec -ErrorAction SilentlyContinue)) { $MayaQuitGraceSec = 20 }
if (-not (Get-Variable -Name MayaExeFileName -ErrorAction SilentlyContinue)) { $MayaExeFileName = 'maya.exe' }
if (-not (Get-Variable -Name MayaPyExeFileName -ErrorAction SilentlyContinue)) { $MayaPyExeFileName = 'mayapy.exe' }
if (-not (Get-Variable -Name MayaBatchExeFileName -ErrorAction SilentlyContinue)) { $MayaBatchExeFileName = 'mayabatch.exe' }
$MayaInstallations = @()                       # Explicit configuration is preferred; machine-wide Autodesk discovery supplements it.

if ($null -eq $script:MayaStartupSessions) { $script:MayaStartupSessions = @{} }
if ($null -eq $script:MayaSessions) { $script:MayaSessions = @{} }
if ($null -eq $script:MayaCloseLog) { $script:MayaCloseLog = [System.Collections.Generic.List[object]]::new() }
if ($null -eq $script:MayaModelProcessBaseline) { $script:MayaModelProcessBaseline = $null }
# Maya state lock: serializes access to shared Maya session/port state.
# Monitor-based sync-root object (same primitive as PowerShell's `lock` statement).
if ($null -eq $script:MayaStateLock) { $script:MayaStateLock = New-Object System.Object }

# Мост-лог Maya. Отдельный файл maya_bridge.log в каталоге модели.
# Runtime Root v2: фактический путь -
# <RuntimeRoot>\bridge\<RunId>\<model>\maya_bridge.log (ActiveWorkspaceTempDir
# строится раннером через Get-TeamWorkAIBridgeRoot; ранее комментарий ошибочно
# документировал runs\<run>-<profile>\<model>\tmp\ и голый tmp\teamworkai\<RunId>\<model>).
# Туда пишется ВСЁ общение с Maya по всем
# трём инструментам (maya.exe через maya_start/maya_command, mayapy.exe и
# mayabatch.exe через maya_batch/maya_verify): что было послано, что Maya
# ответила, и класс тяжести ответа (INFO / WARNING / ERROR). Назначение:
# разбор причин, почему модель не смогла или не стала работать в Maya, и
# визуальный контроль реального диалога с Maya (информационные сообщения,
# предупреждения, критические ошибки Maya - всё в одном месте).
if ($null -eq $script:MayaBridgeLogPath) { $script:MayaBridgeLogPath = '' }

function Get-MayaBridgeSeverity {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 'INFO' }
    if ($Text -match 'MAYA_ERROR_SEVERITY=ERROR|MAYA_PYTHON_EXCEPTION|MAYA_REPORTED_ERROR|MAYA_COMMAND_TIMEOUT|MAYA_PROCESS_EXITED|MAYA_CONNECT|MAYA_IDENTITY|MAYA_RESPONSE_(INVALID|ID_MISMATCH|SCHEMA_INVALID)|MAYA_BATCH_(PYTHON_EXCEPTION|REPORTED_ERROR|PROCESS_FAILED|PROCESS_TIMEOUT)|EXIT_CODE_NONZERO|EXCEPTION:|FATAL') { return 'ERROR' }
    if ($Text -match 'MAYA_ERROR_SEVERITY=WARNING|_WITH_WARNINGS|MAYA_WARNING_COUNT=[1-9]|MAYA_STARTUP_IN_PROGRESS|WARNING:') { return 'WARNING' }
    return 'INFO'
}

function Write-MayaBridgeLog {
    # Аппенд-only журнал; никогда не бросает исключений, чтобы не ломать прогон.
    param(
        [string]$Tool,
        [object]$ArgumentsObject = $null,
        [string]$ResponseText = '',
        [string]$Severity = '',
        [string]$Request = ''
    )
    try {
        if ([string]::IsNullOrWhiteSpace($script:MayaBridgeLogPath)) {
            if ([string]::IsNullOrWhiteSpace($script:ActiveWorkspaceTempDir)) { return }
            $script:MayaBridgeLogPath = Join-Path $script:ActiveWorkspaceTempDir 'maya_bridge.log'
        }
        $severityResolved = $Severity
        if ([string]::IsNullOrWhiteSpace($severityResolved)) { $severityResolved = Get-MayaBridgeSeverity -Text $ResponseText }
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss.fff') + 'Z'
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append($stamp).Append(' [').Append($Tool).Append(']')
        if (-not [string]::IsNullOrWhiteSpace($Request)) { [void]$sb.Append(' [request=').Append($Request).Append(']') }
        [void]$sb.Append(' [').Append($severityResolved).Append('] ')
        if ($null -ne $ArgumentsObject) {
            try {
                $props = $ArgumentsObject.PSObject.Properties
                $purpose = ''
                $code = ''
                $engine = ''
                if ($props['purpose']) { $purpose = [string]$ArgumentsObject.purpose }
                if ($props['code']) { $code = [string]$ArgumentsObject.code }
                if ($props['engine']) { $engine = [string]$ArgumentsObject.engine }
                if (-not [string]::IsNullOrWhiteSpace($engine)) { [void]$sb.Append('[engine=').Append($engine).Append('] ') }
                if (-not [string]::IsNullOrWhiteSpace($purpose)) { [void]$sb.Append('PURPOSE: ').Append(($purpose -replace "(`r|`n)+", ' ')).Append(' ') }
                if (-not [string]::IsNullOrWhiteSpace($code)) {
                    $sent = 'SENT: ' + $code
                    if ($sent.Length -gt 2600) { $sent = $sent.Substring(0, 2600) + ' ...[truncated ' + ($code.Length - 2600) + ' chars]' }
                    [void]$sb.Append(($sent -replace "`r", '')).Append(' ')
                }
            } catch { }
        }
        [void]$sb.Append("`r`n")
        if (-not [string]::IsNullOrWhiteSpace($ResponseText)) {
            $resp = $ResponseText
            if ($resp.Length -gt 14000) { $resp = $resp.Substring(0, 14000) + ' ...[truncated ' + ($ResponseText.Length - 14000) + ' chars]' }
            [void]$sb.Append('RESPONSE: ').Append($resp).Append("`r`n")
        }
        Add-Content -LiteralPath $script:MayaBridgeLogPath -Value $sb.ToString() -Encoding UTF8
    } catch { }
}

# Lock helper: run the block while holding the Maya state lock.
function Invoke-MayaLocked {
    param([ScriptBlock]$ScriptBlock)
    [System.Threading.Monitor]::Enter($script:MayaStateLock)
    try { return & $ScriptBlock }
    finally {
        if ([System.Threading.Monitor]::IsEntered($script:MayaStateLock)) {
            [System.Threading.Monitor]::Exit($script:MayaStateLock)
        }
    }
}

function New-MayaInstallationEntry {
    param([string]$BinPath, [string]$Label = '')
    if ([string]::IsNullOrWhiteSpace($BinPath)) { return $null }
    try { $fullBin = [IO.Path]::GetFullPath($BinPath) } catch { return $null }
    if (-not (Test-Path -LiteralPath $fullBin -PathType Container)) { return $null }
    $mayaGui = Join-Path $fullBin $MayaExeFileName
    $mayaPy = Join-Path $fullBin $MayaPyExeFileName
    $mayaBatch = Join-Path $fullBin $MayaBatchExeFileName
    $hasGui = Test-Path -LiteralPath $mayaGui -PathType Leaf
    $hasPy = Test-Path -LiteralPath $mayaPy -PathType Leaf
    $hasBatch = Test-Path -LiteralPath $mayaBatch -PathType Leaf
    if (-not ($hasGui -or $hasPy -or $hasBatch)) { return $null }
    $parentDir = Split-Path -Path $fullBin -Parent
    $entryName = if (-not [string]::IsNullOrWhiteSpace($Label)) { $Label } elseif ($parentDir) { Split-Path -Path $parentDir -Leaf } else { 'Maya' }
    $versionMatch = [regex]::Match([string]$entryName, '(\d+)')
    $versionNumber = -1
    if ($versionMatch.Success) {
        $parsedVersion = 0
        if ([int]::TryParse($versionMatch.Value, [ref]$parsedVersion)) { $versionNumber = $parsedVersion }
    }
    return [pscustomobject]@{
        Name = $entryName
        Bin = $fullBin
        MayaExe = $(if ($hasGui) { $mayaGui } else { $null })
        MayaPyExe = $(if ($hasPy) { $mayaPy } else { $null })
        MayaBatchExe = $(if ($hasBatch) { $mayaBatch } else { $null })
        HasGui = [bool]$hasGui
        HasMayapy = [bool]$hasPy
        HasMayabatch = [bool]$hasBatch
        VersionNumber = $versionNumber
    }
}

$MayaDiscoveryWarnings = @()
$explicitMayaEntry = $null

if (-not [string]::IsNullOrWhiteSpace([string]$MayaBin)) {
    $explicitMayaEntry = New-MayaInstallationEntry -BinPath ([string]$MayaBin) -Label 'ConfiguredMayaBin'
    if ($null -ne $explicitMayaEntry) {
        $explicitMayaEntry | Add-Member -NotePropertyName IsExplicit -NotePropertyValue $true -Force
        $MayaInstallations += $explicitMayaEntry
    }
    else {
        $MayaDiscoveryWarnings += ("Configured Maya bin contains no expected executable: {0}" -f $MayaBin)
    }
}

# Read-only machine-wide discovery remains enabled even when an explicit bin is configured.
# A bad explicit path is recorded as a warning; it must never prevent the core runner from starting.
# The explicit entry keeps priority; other installed Maya versions fill missing capabilities.
$mayaScanRoots = @()
if ($env:ProgramFiles) { $mayaScanRoots += (Join-Path $env:ProgramFiles 'Autodesk') }
if (${env:ProgramFiles(x86)}) { $mayaScanRoots += (Join-Path ${env:ProgramFiles(x86)} 'Autodesk') }
if (-not ($mayaScanRoots -icontains 'C:\Program Files\Autodesk')) { $mayaScanRoots += 'C:\Program Files\Autodesk' }
foreach ($knownInstallation in @($MayaInstallations)) {
    if (-not [string]::IsNullOrWhiteSpace([string]$knownInstallation.Bin)) {
        $knownInstallation.Bin = [IO.Path]::GetFullPath([string]$knownInstallation.Bin)
    }
}
foreach ($mayaScanRoot in @($mayaScanRoots | Select-Object -Unique)) {
    if (-not (Test-Path -LiteralPath $mayaScanRoot -PathType Container)) { continue }
    try {
        $mayaDirectories = @(Get-ChildItem -LiteralPath $mayaScanRoot -Directory -Filter 'Maya*' -ErrorAction Stop)
    }
    catch {
        $MayaDiscoveryWarnings += ("Could not enumerate Maya installation root {0}: {1}" -f $mayaScanRoot, $_.Exception.Message)
        continue
    }
    foreach ($mayaDirectory in $mayaDirectories) {
        $candidateBin = Join-Path $mayaDirectory.FullName 'bin'
        $candidate = New-MayaInstallationEntry -BinPath $candidateBin -Label $mayaDirectory.Name
        if ($null -eq $candidate) { continue }
        $candidateFullBin = [IO.Path]::GetFullPath([string]$candidate.Bin)
        $alreadyAdded = @($MayaInstallations | Where-Object { [string]::Equals([IO.Path]::GetFullPath([string]$_.Bin), $candidateFullBin, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
        if (-not $alreadyAdded) {
            $candidate | Add-Member -NotePropertyName IsExplicit -NotePropertyValue $false -Force
            $MayaInstallations += $candidate
        }
    }
}

if ($MayaInstallations.Count -gt 0) {
    $MayaInstallations = @($MayaInstallations | Sort-Object -Property `
        @{ Expression = { [bool]$_.IsExplicit }; Descending = $true }, `
        @{ Expression = { [int]$_.VersionNumber }; Descending = $true }, `
        @{ Expression = { [string]$_.Name }; Descending = $true })
    $MayaDefaultInstallation = [string]$MayaInstallations[0].Name
}
# A missing Maya installation does not prevent non-Maya TeamWorkAI tasks.
if ($MayaInstallations.Count -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$MayaBin)) {
    $MayaDiscoveryWarnings += ("Configured Maya installation was not found at: $MayaBin")
}

# =============================== MAYA TOOLS ================================
function Get-MayaInstallation {
    param([string]$Name, [string]$RequiredCapability = '')
    $Name = ([string]$Name).Trim()
    if ($Name -in @('default','auto','active','gui','newest')) { $Name = '' }
    elseif ($Name -match '(?i)\.exe$') {
    $requestedExe = $null
    try { $requestedExe = [IO.Path]::GetFullPath($Name.Replace('/','\')) } catch { $requestedExe = $null }
    if ($requestedExe) {
    foreach ($candidateInstallation in @($MayaInstallations)) {
    foreach ($prop in @('MayaExe','MayaPyExe','MayaBatchExe')) {
    $candidatePath = [string](Get-ObjectValue -Object $candidateInstallation -Name $prop -Default '')
    if ($candidatePath -and [string]::Equals([IO.Path]::GetFullPath($candidatePath), $requestedExe, [StringComparison]::OrdinalIgnoreCase)) { $Name = [string]$candidateInstallation.Name }
    }
    }
    }
    }
    $items = @($MayaInstallations)
    if ($items.Count -eq 0) {
        $discoveryDetail = if (@($MayaDiscoveryWarnings).Count -gt 0) { ' Discovery details: ' + ($MayaDiscoveryWarnings -join '; ') } else { '' }
        throw ('MAYA_INSTALLATION_NOT_FOUND: no Maya installation was discovered under the configured bin or standard Autodesk installation roots. Set $MayaBin to a Maya bin directory if it is installed elsewhere.' + $discoveryDetail)
    }
    $entry = $null
    if ([string]::IsNullOrWhiteSpace($Name)) {
        $capabilityItems = @($items)
        switch ($RequiredCapability.ToLowerInvariant()) {
            'gui' { $capabilityItems = @($items | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.MayaExe) -and (Test-Path -LiteralPath ([string]$_.MayaExe) -PathType Leaf) }) }
            'mayapy' { $capabilityItems = @($items | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.MayaPyExe) -and (Test-Path -LiteralPath ([string]$_.MayaPyExe) -PathType Leaf) }) }
            'mayabatch' { $capabilityItems = @($items | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.MayaBatchExe) -and (Test-Path -LiteralPath ([string]$_.MayaBatchExe) -PathType Leaf) }) }
        }
        if ($capabilityItems.Count -eq 0) {
            $requiredText = if ($RequiredCapability) { $RequiredCapability } else { 'a Maya executable' }
            $diagnostics = @()
            foreach ($candidateInstall in $items) {
                $probeName = switch ($RequiredCapability.ToLowerInvariant()) {
                    'gui' { $MayaExeFileName }
                    'mayapy' { $MayaPyExeFileName }
                    'mayabatch' { $MayaBatchExeFileName }
                    default { '' }
                }
                if ($probeName) {
                    $probePath = Join-Path ([string]$candidateInstall.Bin) $probeName
                    $diagnostics += ('{0}: exists={1}' -f $probePath, (Test-Path -LiteralPath $probePath -PathType Leaf))
                }
            }
            $diagnosticText = if ($diagnostics.Count -gt 0) { ' Probes: ' + ($diagnostics -join '; ') } else { '' }
            if (@($MayaDiscoveryWarnings).Count -gt 0) { $diagnosticText += ' Discovery warnings: ' + ($MayaDiscoveryWarnings -join '; ') }
            throw ("MAYA_CAPABILITY_NOT_FOUND: no discovered Maya installation provides '{0}'. Configure `$MayaBin or check the installation list.{1}" -f $requiredText, $diagnosticText)
        }
        $entry = $capabilityItems[0]
    }
    else {
        foreach ($candidate in $items) {
            if ([string]::Equals([string]$candidate.Name, $Name, [StringComparison]::OrdinalIgnoreCase)) { $entry = $candidate; break }
        }
        if ($null -eq $entry) {
            $knownNames = (@($items) | ForEach-Object { [string]$_.Name }) -join ', '
            throw ("MAYA_INSTALLATION_UNKNOWN: '{0}' is not in the discovered installation list. Available names: {1}. Omit the installation argument to auto-select the newest GUI-capable installation." -f $Name, $knownNames)
        }
    }
    switch ($RequiredCapability.ToLowerInvariant()) {
        'gui' {
            if ([string]::IsNullOrWhiteSpace([string]$entry.MayaExe) -or -not (Test-Path -LiteralPath ([string]$entry.MayaExe) -PathType Leaf)) {
                throw ("MAYA_GUI_NOT_INSTALLED: installation '{0}' has no maya.exe. Available capabilities: mayapy={1}; mayabatch={2}." -f $entry.Name, [bool]$entry.MayaPyExe, [bool]$entry.MayaBatchExe)
            }
        }
        'mayapy' {
            if ([string]::IsNullOrWhiteSpace([string]$entry.MayaPyExe) -or -not (Test-Path -LiteralPath ([string]$entry.MayaPyExe) -PathType Leaf)) {
                throw ("MAYA_PYTHON_NOT_INSTALLED: installation '{0}' has no mayapy.exe. GUI availability does not imply standalone Python availability." -f $entry.Name)
            }
        }
        'mayabatch' {
            if ([string]::IsNullOrWhiteSpace([string]$entry.MayaBatchExe) -or -not (Test-Path -LiteralPath ([string]$entry.MayaBatchExe) -PathType Leaf)) {
                throw ("MAYA_BATCH_NOT_INSTALLED: installation '{0}' has no mayabatch.exe." -f $entry.Name)
            }
        }
    }
    return $entry
}

function Test-TcpPort {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs = 500)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($async)
        return $true
    }
    catch { return $false }
    finally { $client.Close() }
}

function Get-TcpPortOwner {
    param([int]$Port)
    try {
        $connections = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop)
        if ($connections.Count -eq 0) { return $null }
        $owners = New-Object System.Collections.Generic.List[int]
        foreach ($connection in $connections) {
            if ($connection.LocalAddress -notin @('127.0.0.1', '::1')) { return -1 }
            $owners.Add([int]$connection.OwningProcess)
        }
        $uniqueOwners = @($owners | Select-Object -Unique)
        if ($uniqueOwners.Count -ne 1) { return -1 }
        return [int]$uniqueOwners[0]
    }
    catch {
        try {
            # Fallback when the NetTCPIP module is unavailable: parse
            # netstat -ano output. A listening TCP socket has the wildcard
            # remote endpoint, so no localized state word is needed.
            $netstatLines = @(netstat -ano -p tcp)
            $owners = New-Object System.Collections.Generic.List[int]
            foreach ($line in @($netstatLines)) {
                $trimmed = ([string]$line).Trim()
                if (-not $trimmed) { continue }
                $parts = @($trimmed -split '\s+')
                if ($parts.Count -lt 5) { continue }
                if ($parts[0] -ine 'TCP') { continue }
                $localEndpoint = [string]$parts[1]
                $remoteEndpoint = [string]$parts[2]
                if (-not $localEndpoint.EndsWith(':' + [string]$Port)) { continue }
                if ($remoteEndpoint -notmatch '^(?:0\.0\.0\.0|\[::\]):0$') { continue }
                $localAddress = $localEndpoint.Substring(0, $localEndpoint.LastIndexOf(':')).Trim('[', ']')
                if ($localAddress -notin @('127.0.0.1', '::1')) { return -1 }
                $parsedPid = 0
                if (-not [int]::TryParse([string]$parts[$parts.Count - 1], [ref]$parsedPid)) { continue }
                $owners.Add($parsedPid)
            }
            if ($owners.Count -eq 0) { return $null }
            $uniqueOwners = @($owners | Select-Object -Unique)
            if ($uniqueOwners.Count -ne 1) { return -1 }
            return [int]$uniqueOwners[0]
        }
        catch { return $null }
    }
}

function Get-MayaProcessIdentity {
param([int]$ProcessId, [string]$ExpectedExe = '')
if ($ProcessId -le 0) { return $null }
try {
$process = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $ProcessId) -ErrorAction Stop
if ($null -eq $process) { return $null }
$actualExe = [string]$process.ExecutablePath
# WMI may not have populated ExecutablePath for a just-started process.
# Wait briefly and re-query once before giving up.
if ([string]::IsNullOrWhiteSpace($actualExe)) {
Start-Sleep -Milliseconds 500
$process = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $ProcessId) -ErrorAction Stop
if ($null -eq $process) { return $null }
$actualExe = [string]$process.ExecutablePath
if ([string]::IsNullOrWhiteSpace($actualExe)) { return $null }
}
$actualFull = [IO.Path]::GetFullPath($actualExe)
if (-not [string]::IsNullOrWhiteSpace($ExpectedExe)) {
$expectedFull = [IO.Path]::GetFullPath($ExpectedExe)
if (-not [string]::Equals($actualFull, $expectedFull, [StringComparison]::OrdinalIgnoreCase)) { return $null }
}
return [pscustomobject]@{
Pid = [int]$process.ProcessId
ExecutablePath = $actualFull
ParentProcessId = [int]$process.ParentProcessId
CreationDate = [string]$process.CreationDate
CommandLine = [string]$process.CommandLine
}
}
catch { return $null }
}

function Test-MayaProcessIdentity {
    param([object]$Session)
    if ($null -eq $Session) { return $false }
    $identity = Get-MayaProcessIdentity -ProcessId ([int]$Session.Pid) -ExpectedExe ([string]$Session.Exe)
    if ($null -eq $identity) { return $false }
    if ($Session.PSObject.Properties.Name -contains 'ProcessCreationDate' -and -not [string]::IsNullOrWhiteSpace([string]$Session.ProcessCreationDate)) {
        if ([string]$identity.CreationDate -ne [string]$Session.ProcessCreationDate) { return $false }
    }
    return $true
}

function Test-MayaSessionIdentity {
    param([object]$Session)
    if (-not (Test-MayaProcessIdentity -Session $Session)) { return $false }
    try {
        $owner = Get-TcpPortOwner -Port ([int]$Session.Port)
        if ($null -eq $owner -or $owner -lt 0) { return $false }
        return ($owner -eq [int]$Session.Pid)
    }
    catch { return $false }
}

function Invoke-MayaPythonRequest {
    param(
        [object]$Session,
        [string]$Code,
        [int]$TimeoutSec = 30
    )
    if ($null -eq $Session) { throw 'MAYA_SESSION_NOT_REGISTERED: no Maya process is registered for this model.' }
    if (-not (Test-MayaSessionIdentity -Session $Session)) { throw 'MAYA_IDENTITY_CHECK_FAILED: the tracked Maya PID and loopback port owner do not match.' }
    if ([string]::IsNullOrWhiteSpace($Code)) { throw 'MAYA_EMPTY_REQUEST: Python source is empty.' }

    $requestId = [Guid]::NewGuid().ToString('N')
    $sessionInstallation = Get-MayaInstallation -Name ([string]$Session.Installation)
    $sessionMayaBin = [string]$sessionInstallation.Bin
    $responsePath = Join-Path $script:ActiveWorkspaceTempDir ('maya_response_' + $requestId + '.json')
    $tempResponsePath = $responsePath + '.tmp'
    # TWAI-TWASHOTS1: относительная папка скриншотов ЭТОГО прогона уходит в
    # payload и становится атрибутом twa.screenshots внутри Maya-кода: модель
    # не хардкодит run/model (путь берётся из состояния прогона), фоллбэк -
    # общая папка для worker/lib-сессий без ActiveModelOutput.
    $twaScreenshotsRel = 'tmp/teamworkai/screenshots'
    try {
        if (Get-Command -Name 'Get-TeamWorkAIRunScreenshotsRelPath' -ErrorAction SilentlyContinue) {
            $twaScreenshotsRel = [string](Get-TeamWorkAIRunScreenshotsRelPath)
        }
    } catch { }
    $payloadObject = [ordered]@{ code = $Code; response = $responsePath; temp = $tempResponsePath; request = $requestId; workspace = $script:ActiveWorkspaceRoot; profile = $RunProfile; maya_bin = $sessionMayaBin; screenshots = $twaScreenshotsRel }
    $payloadJson = ConvertTo-Json -InputObject $payloadObject -Depth 6 -Compress
    $payload64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payloadJson))
    $pythonWrapper = @"
import base64
import builtins as _tw_builtins
import contextlib
import io
import json
import os
import re
import sys
import traceback
import warnings as _tw_warnings
import maya.cmds as _tw_cmds
_data = json.loads(base64.b64decode('$payload64').decode('utf-8'))
_tw_cfg = {'workspace': _data.get('workspace', ''), 'profile': _data.get('profile', '')}
_maya_bin = os.path.normpath(_data.get('maya_bin') or '')
if _maya_bin and os.path.isdir(_maya_bin):
    _path_entries = os.environ.get('PATH', '').split(os.pathsep)
    if not any(os.path.normcase(os.path.abspath(_entry)) == os.path.normcase(os.path.abspath(_maya_bin)) for _entry in _path_entries if _entry):
        os.environ['PATH'] = _maya_bin + os.pathsep + os.environ.get('PATH', '')
    os.environ.setdefault('MAYA_LOCATION', os.path.dirname(_maya_bin))
_workspace = os.path.normpath(_data.get('workspace', ''))
if _workspace:
    for _workspace_path in (_workspace, os.path.join(_workspace, 'py')):
        if os.path.isdir(_workspace_path) and _workspace_path not in sys.path:
            sys.path.insert(0, _workspace_path)
    os.environ['TEAMWORKAI_WORKSPACE'] = _workspace
sys.dont_write_bytecode = True
_buffer = io.StringIO()
_maya_warnings = []
_maya_errors = []
_maya_stacks = []
_python_warnings = []
_caught = []
_maya_callback_ids = []
_tw_openmaya = None
_tw_maya_callback_state = 'UNAVAILABLE'
_original_warning = getattr(_tw_cmds, 'warning', None)
def _tw_capture_maya_warning(*args, **kwargs):
    try:
        _maya_warnings.append(' '.join(str(item) for item in args))
    except Exception:
        _maya_warnings.append('Maya emitted a warning.')
    if _original_warning is not None:
        return _original_warning(*args, **kwargs)
def _tw_capture_maya_command_output(message, message_type, client_data):
    try:
        _message = str(message)
        if message_type == _tw_openmaya.MCommandMessage.kWarning:
            _maya_warnings.append(_message)
        elif message_type == _tw_openmaya.MCommandMessage.kError:
            _maya_errors.append(_message)
        elif message_type == _tw_openmaya.MCommandMessage.kStackTrace:
            _maya_stacks.append(_message)
    except Exception:
        pass
try:
    from maya.api import OpenMaya as _tw_openmaya
    _callback_id = _tw_openmaya.MCommandMessage.addCommandOutputCallback(_tw_capture_maya_command_output)
    _maya_callback_ids.append(_callback_id)
    _tw_maya_callback_state = 'ACTIVE'
except Exception:
    _tw_openmaya = None
    _tw_maya_callback_state = 'UNAVAILABLE'
__TWA_WRITE_GUARD_BLOCK__
_tw_namespace = getattr(_tw_builtins, '_teamworkai_namespace', None)
if _tw_namespace is None:
    _tw_namespace = {}
    _tw_builtins._teamworkai_namespace = _tw_namespace
_tw_namespace.setdefault('__name__', '__teamworkai__')
_tw_namespace.pop('_teamworkai_result', None)
def _tw_twa_compare(actual, expected, comparison, tolerance):
    try:
        kind = str(comparison).lower()
        if kind == 'equals' or kind == '':
            if isinstance(actual, bool) or isinstance(expected, bool):
                return isinstance(actual, bool) and isinstance(expected, bool) and actual == expected
            if isinstance(actual, str) or isinstance(expected, str):
                return isinstance(actual, str) and isinstance(expected, str) and actual == expected
            return actual == expected
        if kind == 'numeric':
            if isinstance(actual, bool) or isinstance(expected, bool):
                return False
            return float(actual) == float(expected)
        if kind == 'approx':
            if isinstance(actual, (list, tuple)) and isinstance(expected, (list, tuple)):
                if len(actual) != len(expected):
                    return False
                return all(_tw_twa_compare(item_a, item_e, 'approx', tolerance) for item_a, item_e in zip(actual, expected))
            if isinstance(actual, (list, tuple)) or isinstance(expected, (list, tuple)):
                return False
            if isinstance(actual, bool) or isinstance(expected, bool):
                return False
            return abs(float(actual) - float(expected)) <= max(0.0, float(tolerance))
        if kind == 'contains':
            if isinstance(actual, str):
                return str(expected) in actual
            if isinstance(actual, (list, tuple, set)):
                return any(str(item) == str(expected) for item in actual)
            return False
        if kind == 'set_equals':
            if not isinstance(actual, (list, tuple, set)) or not isinstance(expected, (list, tuple, set)):
                return False
            return sorted(str(item) for item in actual) == sorted(str(item) for item in expected)
        if kind == 'exists':
            if not isinstance(expected, bool):
                return False
            actual_exists = actual if isinstance(actual, bool) else (actual is not None)
            return bool(actual_exists) == expected
        if kind == 'not_null':
            if not isinstance(expected, bool):
                return False
            return (actual is not None) == expected
        return actual == expected
    except Exception:
        return False
class _TwTwaChecks(object):
    def __init__(self):
        self.checks = []
    def check(self, name, actual, expected, comparison='equals', tolerance=0.001):
        self.checks.append({'name': str(name), 'passed': bool(_tw_twa_compare(actual, expected, comparison, tolerance)), 'actual': actual, 'expected': expected, 'comparison': str(comparison), 'tolerance': float(tolerance)})
        return self
    def done(self, summary=''):
        return {'verified': bool(self.checks) and all(check['passed'] for check in self.checks), 'checks': self.checks, 'summary': str(summary)}
_tw_namespace['twa'] = _TwTwaChecks()
_tw_namespace['twa'].screenshots = str(_data.get('screenshots') or 'tmp/teamworkai/screenshots')
_ok = False
_error = ''
_result = None
_tw_restore_write_guard = (lambda: None)
_tw_write_guard_state = 'UNAVAILABLE'
try:
    _tw_restore_write_guard, _tw_write_guard_state = _twa_install_write_guard(_tw_cmds)
    if _original_warning is not None:
        _tw_cmds.warning = _tw_capture_maya_warning
    with _tw_warnings.catch_warnings(record=True) as _caught:
        _tw_warnings.simplefilter('always')
        with contextlib.redirect_stdout(_buffer), contextlib.redirect_stderr(_buffer):
            exec(compile(_data['code'], '<TeamWorkAI Maya command>', 'exec'), _tw_namespace, _tw_namespace)
    _raw_result = _tw_namespace.get('_teamworkai_result', None)
    try:
        _result = json.loads(json.dumps(_raw_result, ensure_ascii=False, default=str))
    except Exception:
        _result = {'repr': repr(_raw_result)}
    _ok = True
except BaseException:
    _error = traceback.format_exc()
finally:
    try:
        _python_warnings = [str(item.message) for item in _caught]
    except Exception:
        pass
    try:
        _tw_restore_write_guard()
    except Exception as _restore_error:
        _maya_errors.append('MAYA_WRITE_GUARD_RESTORE_FAILED: ' + str(_restore_error))
    if _original_warning is not None:
        try:
            _tw_cmds.warning = _original_warning
        except Exception as _warning_restore_error:
            _maya_errors.append('MAYA_WARNING_HOOK_RESTORE_FAILED: ' + str(_warning_restore_error))
    if _tw_openmaya is not None:
        for _callback_id in _maya_callback_ids:
            try:
                _tw_openmaya.MMessage.removeCallback(_callback_id)
            except Exception as _callback_remove_error:
                _maya_warnings.append('MAYA_CALLBACK_REMOVE_WARNING: ' + str(_callback_remove_error))
_output = _buffer.getvalue()
try:
    _maya_version = str(_tw_cmds.about(version=True))
except Exception:
    _maya_version = 'UNKNOWN'
try:
    _python_version = sys.version
except Exception:
    _python_version = 'UNKNOWN'
_answer = {
    'request': _data['request'],
    'ok': _ok,
    'output': _output,
    'warnings': list(dict.fromkeys(_maya_warnings + _python_warnings)),
    'errors': list(dict.fromkeys(_maya_errors)),
    'stack_traces': list(dict.fromkeys(_maya_stacks)),
    'error': _error,
    'result': _result,
    'maya_version': _maya_version,
    'python_version': _python_version,
    'write_guard': _tw_write_guard_state,
    'maya_api_callback': _tw_maya_callback_state
}
with open(_data['temp'], 'w', encoding='utf-8') as _handle:
    json.dump(_answer, _handle, ensure_ascii=False)
os.replace(_data['temp'], _data['response'])
"@
    $writeGuardPython = Get-MayaWriteGuardPython -WorkspaceRoot $script:ActiveWorkspaceRoot -Profile $RunProfile -Mode 'gui'
    $pythonWrapper = $pythonWrapper.Replace('__TWA_WRITE_GUARD_BLOCK__', $writeGuardPython)
    Ensure-Directory -Path $script:ActiveWorkspaceTempDir
    $wrapperPath = Join-Path $script:ActiveWorkspaceTempDir ('maya_cmd_' + $requestId + '.py')
    Write-Utf8NoBom -Path $wrapperPath -Text $pythonWrapper
    $wrapperLiteral = $wrapperPath.Replace("'", "\'")
    # Maya commandPort may exec with distinct globals/locals; a generator or a
    # function body then cannot see module-level names. One namespace for both.
    $commandLine = "_twa_exec_ns = {'__name__': 'teamworkai_gui'}`nexec(compile(open(r'$wrapperLiteral','rb').read().decode('utf-8'), '<TeamWorkAI Maya command>', 'exec'), _twa_exec_ns, _twa_exec_ns)`n"
    # 2.7.4: the commandPort buffer is byte-oriented; .Length counts UTF-16
    # chars in PowerShell and underestimates the real wire size for non-ASCII
    # bytes. The launcher itself is ASCII-only here, but use GetByteCount for
    # correctness against any future non-ASCII content.
    $commandByteLength = [System.Text.Encoding]::UTF8.GetByteCount($commandLine)
    if ($commandByteLength -gt $MayaCommandBufferSize) { throw 'MAYA_COMMAND_BUFFER_LIMIT: encoded command exceeds configured commandPort buffer size in bytes.' }

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($MayaCommandHost, [int]$Session.Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(5000)) { throw 'MAYA_CONNECT_TIMEOUT: could not connect to the verified local commandPort.' }
        $client.EndConnect($async)
        $stream = $client.GetStream()
        $stream.WriteTimeout = 10000
        $bytes = [Text.Encoding]::UTF8.GetBytes($commandLine)
        # Mark uncertainty before the first write: a socket error can happen after a partial send.
        if ($Session.PSObject.Properties.Name -contains 'ExecutionUncertain') { $Session.ExecutionUncertain = $true }
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        $stream.ReadTimeout = 500
        $portReplyBuffer = New-Object byte[] 8192
        $portReplyBuilder = New-Object System.Text.StringBuilder
        $mayaRequestStarted = Get-Date
        $deadline = $mayaRequestStarted.AddSeconds([Math]::Max(1, $TimeoutSec))
        $nextIdentityCheck = $mayaRequestStarted.AddSeconds(2)
        $nextMayaHeartbeat = $mayaRequestStarted.AddSeconds([Math]::Max(5, $ActivityHeartbeatSec))
        while ((Get-Date) -lt $deadline) {
            if (Test-Path -LiteralPath $responsePath -PathType Leaf) { break }
            try {
                if ($stream.DataAvailable) {
                    $readCount = $stream.Read($portReplyBuffer, 0, $portReplyBuffer.Length)
                    if ($readCount -gt 0) { [void]$portReplyBuilder.Append([Text.Encoding]::UTF8.GetString($portReplyBuffer, 0, $readCount)) }
                }
            } catch { }
            if ((Get-Date) -ge $nextMayaHeartbeat) {
                $mayaElapsedSec = [Math]::Round(((Get-Date) - $mayaRequestStarted).TotalSeconds, 0)
                Write-ActivityEvent -Actor tool -Kind maya_wait -Message ("Maya выполняет Python-команду; прошло {0} сек., ответ ещё не получен." -f $mayaElapsedSec)
                Write-ModelProgress -Message ("    MAYA: Python-команда всё ещё выполняется; elapsed={0} сек.; timeout={1} сек." -f $mayaElapsedSec, $TimeoutSec) -Color DarkGray
                $nextMayaHeartbeat = (Get-Date).AddSeconds([Math]::Max(5, $ActivityHeartbeatSec))
            }
            if ((Get-Date) -ge $nextIdentityCheck) {
                if (-not (Test-MayaSessionIdentity -Session $Session)) { throw 'MAYA_PROCESS_EXITED: Maya exited or the commandPort identity changed while the command was running.' }
                $nextIdentityCheck = (Get-Date).AddSeconds(2)
            }
            Start-Sleep -Milliseconds 200
        }
        if (-not (Test-Path -LiteralPath $responsePath -PathType Leaf)) {
            if ($Session.PSObject.Properties.Name -contains 'ExecutionUncertain') { $Session.ExecutionUncertain = $true }
            throw ("MAYA_COMMAND_TIMEOUT: Maya did not return a completion record within {0} seconds. PORT_REPLY={1}. WRAPPER={2}. The command may still be running or Maya may be blocked by a modal dialog; do not resend it. Call maya_status or close this owned session." -f $TimeoutSec, $portReplyBuilder.ToString(), $wrapperPath)
        }
        try {
            $response = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($responsePath, [Text.Encoding]::UTF8)) -ErrorAction Stop
        }
        catch {
            throw ('MAYA_RESPONSE_INVALID_JSON: ' + $_.Exception.Message)
        }
        if ([string]$response.request -ne $requestId) { throw 'MAYA_RESPONSE_ID_MISMATCH: response does not belong to this request.' }
        $requiredResponseProperties = @('request','ok','output','warnings','errors','stack_traces','error','result','maya_version','python_version','write_guard','maya_api_callback')
        foreach ($requiredProperty in $requiredResponseProperties) {
            if ($null -eq $response.PSObject.Properties[$requiredProperty]) {
                throw ("MAYA_RESPONSE_SCHEMA_INVALID: completion record is missing '{0}'." -f $requiredProperty)
            }
        }
        if ($response.ok -isnot [bool]) { throw 'MAYA_RESPONSE_SCHEMA_INVALID: execution status is not boolean.' }
        if ($Session.PSObject.Properties.Name -contains 'ExecutionUncertain') { $Session.ExecutionUncertain = $false }
        return $response
    }
    finally {
        $client.Close()
        if (Test-Path -LiteralPath $responsePath -PathType Leaf) { Remove-Item -LiteralPath $responsePath -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $tempResponsePath -PathType Leaf) { Remove-Item -LiteralPath $tempResponsePath -Force -ErrorAction SilentlyContinue }
    }
}

function Test-MayaPythonHandshake {
    param([object]$Session, [int]$TimeoutSec = 20)
    $handshakeCode = @'
import sys
import maya.cmds as cmds
_maya_version = str(cmds.about(version=True))
_teamworkai_result = {
    "verified": bool(_maya_version),
    "checks": [
        {"name": "Python commandPort executed code", "passed": True, "actual": True, "expected": True},
        {"name": "maya.cmds is importable", "passed": True, "actual": "imported", "expected": "imported"},
        {"name": "Maya version query returned a value", "passed": bool(_maya_version), "actual": _maya_version, "expected": "non-empty Maya version"}
    ],
    "summary": "Maya Python commandPort is executing commands"
}
print("TEAMWORKAI_MAYA_HANDSHAKE=OK")
print("MAYA_VERSION=" + _maya_version)
print("PYTHON_VERSION=" + sys.version.split()[0])
'@
    $response = Invoke-MayaPythonRequest -Session $Session -Code $handshakeCode -TimeoutSec $TimeoutSec
    if (-not $response.ok) {
        throw ("MAYA_PORT_HANDSHAKE_PYTHON_ERROR:`n{0}" -f [string]$response.error)
    }
    if ([string]$response.output -notmatch 'TEAMWORKAI_MAYA_HANDSHAKE=OK') {
        throw 'MAYA_PORT_HANDSHAKE_MARKER_MISSING: the port accepted the connection but did not execute the expected Python handshake.'
    }
    return $response
}

function Get-MayaStartupSessionKey {
    param([string]$Installation, [int]$Port)
    return ($Installation + ':' + [string]$Port)
}

function Get-MayaStartupStateForPort {
    param([int]$Port, [string]$Installation = '')
    foreach ($key in @($script:MayaStartupSessions.Keys)) {
        $state = $script:MayaStartupSessions[$key]
        if ($null -eq $state) { continue }
        if ([int]$state.Port -ne $Port) { continue }
        if (-not [string]::IsNullOrWhiteSpace($Installation) -and $state.Installation -ine $Installation) { continue }
        return $state
    }
    return $null
}

function Get-MayaStartupLogTail {
    param([string]$Path, [int]$MaxChars = 7000)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    try {
        $content = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
        if ($content.Length -gt $MaxChars) { return $content.Substring($content.Length - $MaxChars) }
        return $content
    }
    catch { return ('[Unable to read Maya startup log: ' + $_.Exception.Message + ']') }
}

function Get-MayaStartupElapsedSeconds {
    param([object]$State)
    if ($null -eq $State -or $null -eq $State.StartedAt) { return 0.0 }
    return [Math]::Max(0.0, ((Get-Date) - [datetime]$State.StartedAt).TotalSeconds)
}

function Format-MayaStartupProgress {
    param([object]$State)
    $elapsed = [Math]::Round((Get-MayaStartupElapsedSeconds -State $State), 1)
    $stageCount = @($State.StageBoundaries).Count
    $stageNumber = [Math]::Min([int]$State.NextStageIndex, $stageCount)
    $portState = if ([bool]$State.PortObserved) { 'PYTHON_HANDSHAKE_PENDING' } else { 'WAITING_FOR_COMMAND_PORT' }
    $ownerText = if ($null -eq $State.LastPortOwner) { 'NONE' } else { [string]$State.LastPortOwner }
    $checkpointText = (@($State.StageBoundaries) -join ',')
    $nextCheckpoint = if ([int]$State.NextStageIndex -lt $stageCount) { [string]$State.StageBoundaries[[int]$State.NextStageIndex] } else { 'FINAL' }
    return ("MAYA_STARTUP_IN_PROGRESS`nSTATE={0}`nSTAGE={1}/{2}`nELAPSED_SECONDS={3}`nTOTAL_TIMEOUT_SECONDS={4}`nCHECKPOINTS_SECONDS={5}`nNEXT_CHECKPOINT_SECONDS={6}`nPID={7}`nEXECUTABLE={8}`nPORT={9}`nPORT_OWNER={10}`nLAST_HANDSHAKE_ERROR={11}`nSTARTUP_LOG={12}`nNEXT_ACTION=This is the same tracked Maya process. Call maya_status once if you need an observation; call maya_start again to wait through the next cumulative checkpoint. The dispatcher will not reject lifecycle probes by exact-repeat count. Do not start another Maya process." -f $portState, $stageNumber, $stageCount, $elapsed, $State.TotalTimeoutSec, $checkpointText, $nextCheckpoint, $State.Pid, $State.Exe, $State.Port, $ownerText, [string]$State.LastHandshakeError, $State.Log)
}

function Test-MayaFatalHandshakeError {
    param([string]$ErrorText)
    if ([string]::IsNullOrWhiteSpace($ErrorText)) { return $false }
    if ($ErrorText -match 'MAYA_PORT_OWNER_MISMATCH|MAYA_IDENTITY_CHECK_FAILED|MAYA_EMPTY_REQUEST|MAYA_COMMAND_BUFFER_LIMIT') { return $true }
    if ($ErrorText -match '(?s)Traceback \(most recent call last\):.*?\b(NameError|SyntaxError|IndentationError|AttributeError|ImportError|ModuleNotFoundError|TypeError)\s*:') { return $true }
    if ($ErrorText -match 'MAYA_RESPONSE_SCHEMA_INVALID|MAYA_RESPONSE_ID_MISMATCH|MAYA_PORT_HANDSHAKE_MARKER_MISSING') { return $true }
    return $false
}

function Get-MayaStartupProcessTreeSnapshot {
    param([object]$Session)
    $result = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Session) { return @() }
    try {
        $all = @(Get-CimInstance Win32_Process -ErrorAction Stop)
        $byParent = @{}
        $root = $null
        foreach ($candidate in $all) {
            if ([int]$candidate.ProcessId -eq [int]$Session.Pid) { $root = $candidate }
            $ppid = [int]$candidate.ParentProcessId
            if (-not $byParent.ContainsKey($ppid)) { $byParent[$ppid] = [System.Collections.Generic.List[object]]::new() }
            $byParent[$ppid].Add($candidate)
        }
        if ($null -eq $root -or [string]::IsNullOrWhiteSpace([string]$root.ExecutablePath)) { return @() }
        $rootPath = [IO.Path]::GetFullPath([string]$root.ExecutablePath)
        $expectedPath = [IO.Path]::GetFullPath([string]$Session.Exe)
        if (-not [string]::Equals($rootPath, $expectedPath, [StringComparison]::OrdinalIgnoreCase)) { return @() }
        $rootCreation = [string]$root.CreationDate
        $result.Add([pscustomobject]@{ Pid = [int]$root.ProcessId; ParentPid = [int]$root.ParentProcessId; Exe = $rootPath; CreationDate = $rootCreation; Depth = 0 })
        $frontier = @([int]$root.ProcessId)
        $seen = @{}
        $seen[[string]$root.ProcessId] = $true
        $depth = 0
        while ($frontier.Count -gt 0 -and $depth -lt 12) {
            $next = [System.Collections.Generic.List[int]]::new()
            foreach ($frontierPid in $frontier) {
                if (-not $byParent.ContainsKey($frontierPid)) { continue }
                foreach ($candidate in $byParent[$frontierPid]) {
                    $candidatePid = [int]$candidate.ProcessId
                    if ($seen.ContainsKey([string]$candidatePid)) { continue }
                if ([string]::IsNullOrWhiteSpace([string]$candidate.ExecutablePath)) { continue }
                if ($rootCreation -and [string]$candidate.CreationDate -lt $rootCreation) { continue }
                    $candidatePath = [IO.Path]::GetFullPath([string]$candidate.ExecutablePath)
                    $result.Add([pscustomobject]@{ Pid = $candidatePid; ParentPid = [int]$candidate.ParentProcessId; Exe = $candidatePath; CreationDate = [string]$candidate.CreationDate; Depth = ($depth + 1) })
                    $seen[[string]$candidatePid] = $true
                    $next.Add($candidatePid)
                }
            }
            $frontier = @($next.ToArray())
            $depth++
        }
    }
    catch { return @() }
    return $result.ToArray()
}

function Get-MayaGuiProcesses {
    # Live maya.exe processes with executable path and creation-time evidence.
    $list = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($processInfo in @(Get-CimInstance Win32_Process -Filter "Name='maya.exe' OR Name='mayapy.exe' OR Name='mayabatch.exe'" -ErrorAction Stop)) {
            if ([string]::IsNullOrWhiteSpace([string]$processInfo.ExecutablePath)) { continue }
            $list.Add([pscustomobject]@{ Pid = [int]$processInfo.ProcessId; Exe = [IO.Path]::GetFullPath([string]$processInfo.ExecutablePath); CreationDate = [string]$processInfo.CreationDate })
        }
    }
    catch { }
    return $list.ToArray()
}

function Start-MayaModelSessionTracking {
    # Snapshot maya.exe processes at model start. The model-end sweep closes
    # only maya.exe processes that appeared after this snapshot and are not
    # registered TeamWorkAI sessions, so pre-existing user Maya processes and
    # intentionally kept sessions are never touched.
    $script:MayaModelProcessBaseline = @(Get-MayaGuiProcesses)
    return $script:MayaModelProcessBaseline.Count
}

function Stop-UntrackedMayaProcesses {
    # Close maya.exe processes started during this model's run through
    # bypass tools (run_powershell/run_cmd/start_process). Full access stays
    # intact during the run; the dispatcher guarantees cleanup at model end.
    param([string]$Reason)
    if ($null -eq $script:MayaModelProcessBaseline) { return @() }
    $baseline = @{}
    foreach ($entry in @($script:MayaModelProcessBaseline)) { $baseline[[string]([int]$entry.Pid)] = $true }
    $registered = @{}
    foreach ($table in @($script:MayaSessions, $script:MayaStartupSessions)) {
        if ($null -eq $table) { continue }
        foreach ($key in @($table.Keys)) {
            $entry = $table[$key]
            if ($null -ne $entry -and [int]$entry.Pid -gt 0) { $registered[[string]([int]$entry.Pid)] = $true }
        }
    }
    $stopped = [System.Collections.Generic.List[object]]::new()
    foreach ($current in @(Get-MayaGuiProcesses)) {
        $pidText = [string]([int]$current.Pid)
        if ($baseline.ContainsKey($pidText)) { continue }
        if ($registered.ContainsKey($pidText)) { continue }
        $alive = $null
        try { $alive = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f [int]$current.Pid) -ErrorAction Stop } catch { }
        if ($null -eq $alive -or @('maya.exe','mayapy.exe','mayabatch.exe') -notcontains ([string]$alive.Name).ToLowerInvariant() -or [string]$alive.CreationDate -ne [string]$current.CreationDate) { continue }
        $owned = $false
        $cmd = [string]$alive.CommandLine
        $tempDir = [string]$script:ActiveWorkspaceTempDir
        if (-not [string]::IsNullOrWhiteSpace($tempDir) -and $cmd.IndexOf($tempDir, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $owned = $true }
        if (-not [string]::IsNullOrWhiteSpace([string]$script:RunId) -and $cmd.IndexOf([string]$script:RunId, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $owned = $true }
        if (-not $owned) { continue }
        try {
            Stop-Process -Id ([int]$current.Pid) -Force -ErrorAction Stop
            $stopped.Add($current)
        }
        catch { }
    }
    if ($stopped.Count -gt 0) {
        $deadline = (Get-Date).AddSeconds(5)
        $remaining = @($stopped)
        while ((Get-Date) -lt $deadline -and $remaining.Count -gt 0) {
            $stillRunning = [System.Collections.Generic.List[object]]::new()
            foreach ($entry in $remaining) {
                $check = $null
                try { $check = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f [int]$entry.Pid) -ErrorAction Stop } catch { }
                if ($null -ne $check -and @('maya.exe','mayapy.exe','mayabatch.exe') -contains ([string]$check.Name).ToLowerInvariant() -and [string]$check.CreationDate -eq [string]$entry.CreationDate) { $stillRunning.Add($entry) }
            }
            if ($stillRunning.Count -eq 0) { break }
            $remaining = @($stillRunning)
            Start-Sleep -Milliseconds 250
        }
    }
    foreach ($entry in $stopped) {
        $exited = $true
        try {
            $check = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f [int]$entry.Pid) -ErrorAction Stop
            if ($null -ne $check -and @('maya.exe','mayapy.exe','mayabatch.exe') -contains ([string]$check.Name).ToLowerInvariant() -and [string]$check.CreationDate -eq [string]$entry.CreationDate) { $exited = $false }
        }
        catch { }
        $script:MayaCloseLog.Add([pscustomobject]@{
            Time = (Get-Date).ToString('o')
            Installation = 'untracked'
            Pid = [int]$entry.Pid
            Port = 0
            Reason = $Reason
            Graceful = $false
            ProcessIdentityVerified = $true
            ProcessTreeRequested = 1
            ProcessTreeStopped = 0
            ProcessTreeCleanupVerified = $exited
            ProcessTreeRemainingPids = @()
        })
    }
    return $stopped.ToArray()
}

function Stop-MayaOwnedProcessTree {
    param([object[]]$Snapshot, [int]$VerifyTimeoutSec = 5)
    $verifiedStopped = 0
    $targets = [System.Collections.Generic.List[object]]::new()
    $unverified = [System.Collections.Generic.List[int]]::new()
    if ($null -eq $Snapshot -or $Snapshot.Count -eq 0) {
        return [pscustomobject]@{ Requested = 0; VerifiedStopped = 0; RemainingPids = @(); Complete = $true }
    }
    $ordered = @($Snapshot | Sort-Object -Property @{ Expression = { [int]$_.Depth }; Descending = $true })
    foreach ($item in $ordered) {
        try {
            $current = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f [int]$item.Pid) -ErrorAction Stop
            if ($null -eq $current) { $verifiedStopped++; continue }
            if ([string]$current.CreationDate -ne [string]$item.CreationDate) { $verifiedStopped++; continue }
            if ([string]::IsNullOrWhiteSpace([string]$current.ExecutablePath)) {
                $unverified.Add([int]$item.Pid)
                continue
            }
            $currentPath = [IO.Path]::GetFullPath([string]$current.ExecutablePath)
            if (-not [string]::Equals($currentPath, [string]$item.Exe, [StringComparison]::OrdinalIgnoreCase)) {
                $verifiedStopped++
                continue
            }
            $targets.Add($item)
        }
        catch { $unverified.Add([int]$item.Pid) }
    }

    foreach ($item in $targets) {
        try { Stop-Process -Id ([int]$item.Pid) -Force -ErrorAction Stop }
        catch { }
    }

    $pending = @($targets.ToArray())
    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $VerifyTimeoutSec))
    while ($pending.Count -gt 0 -and (Get-Date) -lt $deadline) {
        $stillRunning = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $pending) {
            try {
                $current = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f [int]$item.Pid) -ErrorAction Stop
                if ($null -eq $current) { $verifiedStopped++; continue }
                if ([string]$current.CreationDate -ne [string]$item.CreationDate) { $verifiedStopped++; continue }
                if ([string]::IsNullOrWhiteSpace([string]$current.ExecutablePath)) {
                    $stillRunning.Add($item)
                    continue
                }
                $currentPath = [IO.Path]::GetFullPath([string]$current.ExecutablePath)
                if (-not [string]::Equals($currentPath, [string]$item.Exe, [StringComparison]::OrdinalIgnoreCase)) {
                    $verifiedStopped++
                    continue
                }
                $stillRunning.Add($item)
            }
            catch { $stillRunning.Add($item) }
        }
        $pending = @($stillRunning.ToArray())
        if ($pending.Count -gt 0) { Start-Sleep -Milliseconds 250 }
    }

    $remaining = [System.Collections.Generic.List[int]]::new()
    foreach ($pidValue in $unverified) { $remaining.Add([int]$pidValue) }
    foreach ($item in $pending) { $remaining.Add([int]$item.Pid) }
    return [pscustomobject]@{
        Requested = $Snapshot.Count
        VerifiedStopped = $verifiedStopped
        RemainingPids = @($remaining | Select-Object -Unique)
        Complete = ($remaining.Count -eq 0)
    }
}

function Complete-MayaStartupSession {
    param([object]$State, [object]$Handshake)
    $session = [pscustomobject]@{
        Installation = $State.Installation
        Pid = [int]$State.Pid
        Exe = [string]$State.Exe
        Port = [int]$State.Port
        Workspace = [string]$State.Workspace
        StartupMel = [string]$State.StartupMel
        Log = [string]$State.Log
        Started = [string]$State.Started
        ProcessCreationDate = [string]$State.ProcessCreationDate
        ProcessTreeSnapshot = @($State.ProcessTreeSnapshot)
        HandshakeVerified = $true
        LastHandshake = (Get-Date).ToString('o')
        LastHandshakeError = $null
        MayaVersion = [string]$Handshake.maya_version
        PythonVersion = [string]$Handshake.python_version
        ExecutionUncertain = $false
        StartupState = 'READY'
    }
    $key = Get-MayaStartupSessionKey -Installation $session.Installation -Port $session.Port
    $script:MayaSessions[$key] = $session
    if ($script:MayaStartupSessions.ContainsKey($key)) { $script:MayaStartupSessions.Remove($key) }
    $script:ActiveMayaSession = $session
    $script:ActiveMayaStartup = $null
    return ("MAYA_SESSION=READY`nMAYA_PYTHON_PORT_HANDSHAKE=PASSED`nINSTALLATION={0}`nPID={1}`nEXECUTABLE={2}`nPORT={3}`nPORT_OWNER_VERIFIED=True`nSECURITY_WARNING=False`nMAYA_VERSION={4}`nPYTHON_VERSION={5}`nWORKSPACE={6}`nSTARTUP_LOG={7}`nELAPSED_SECONDS={8}`nMaya executed a real Python handshake; the session is ready for commands." -f $session.Installation, $session.Pid, $session.Exe, $session.Port, $session.MayaVersion, $session.PythonVersion, $session.Workspace, $session.Log, [Math]::Round((Get-MayaStartupElapsedSeconds -State $State), 1))
}

function Set-MayaStartupFailed {
    param([object]$State, [string]$Reason, [string]$Code = 'MAYA_STARTUP_FAILED')
    if ($null -eq $State) { return }
    foreach ($missingProperty in @('StageStartedAt','FailedAt','LogTail')) {
        if ($State.PSObject.Properties.Name -notcontains $missingProperty) {
            $State | Add-Member -NotePropertyName $missingProperty -NotePropertyValue '' -Force
        }
    }
    $key = Get-MayaStartupSessionKey -Installation ([string]$State.Installation) -Port ([int]$State.Port)
    # 2.7.4: preserve the FIRST failure cause. A later outer-catch wrapper such
    # as Invoke-MayaStartTool must not overwrite an already-recorded honest
    # FailureCode (e.g. MAYA_STARTUP_TIMEOUT) with a generic
    # MAYA_STARTUP_RUNNER_EXCEPTION. The original FailureCode/FailureText stay;
    # the secondary exception is recorded separately as RunnerExceptionText.
    $alreadyFailed = ([string]$State.State -eq 'FAILED') -and -not [string]::IsNullOrWhiteSpace([string]$State.FailureCode)
    if ($alreadyFailed) {
        $State | Add-Member -NotePropertyName RunnerExceptionText -NotePropertyValue $Reason -Force
        $State | Add-Member -NotePropertyName RunnerExceptionCode -NotePropertyValue $Code -Force
        $secondary = ('{0} (secondary runner exception: {1})' -f [string]$State.FailureText, $Reason)
        $State.FailureText = $secondary
    }
    else {
        $State.State = 'FAILED'
        $State.FailureCode = $Code
        $State.FailureText = $Reason
        $State.FailedAt = (Get-Date).ToString('o')
    }
    $State.LogTail = Get-MayaStartupLogTail -Path ([string]$State.Log)
    $State.ProcessTreeSnapshot = @(Get-MayaStartupProcessTreeSnapshot -Session $State)
    $null = Close-TeamWorkAIMayaSession -Session $State -Reason ('startup_failed:' + [string]$State.FailureCode)
    $State.State = 'FAILED'
    $State.ProcessClosed = -not (Test-MayaProcessIdentity -Session $State)
    $script:MayaStartupSessions[$key] = $State
    $script:ActiveMayaSession = $null
    $script:ActiveMayaStartup = $State
    return ("{0}: {1}`nPID={2}`nPORT={3}`nPROCESS_CLOSED={4}`nSTARTUP_LOG={5}`n{6}" -f [string]$State.FailureCode, [string]$State.FailureText, $State.Pid, $State.Port, $State.ProcessClosed, $State.Log, $State.LogTail)
}

function Invoke-MayaStartupProbe {
param([object]$State, [int]$TimeoutSec = 5, [switch]$SkipHandshake)
$identity = Get-MayaProcessIdentity -ProcessId ([int]$State.Pid) -ExpectedExe ([string]$State.Exe)
if ($null -eq $identity) {
$process = Get-Process -Id ([int]$State.Pid) -ErrorAction SilentlyContinue
if ($null -eq $process) { return [pscustomobject]@{ State = 'PROCESS_EXITED'; Error = 'The tracked Maya process exited before Python handshake.'; Response = $null } }
# Process is alive but its executable path is not yet resolvable through
# WMI. Treat this as transient PENDING so the caller retries instead of
# declaring a fatal identity mismatch.
return [pscustomobject]@{ State = 'PENDING'; Error = ''; Response = $null }
}
$State.ProcessCreationDate = [string]$identity.CreationDate
$owner = Get-TcpPortOwner -Port ([int]$State.Port)
$State.LastPortOwner = $owner
if ($null -ne $owner -and $owner -lt 0) { return [pscustomobject]@{ State = 'PORT_OWNER_UNVERIFIED'; Error = 'The loopback port owner could not be uniquely verified.'; Response = $null } }
if ($null -ne $owner -and $owner -ne [int]$State.Pid) { return [pscustomobject]@{ State = 'PORT_OWNER_MISMATCH'; Error = ("Port {0} is owned by PID {1}, not the tracked Maya PID {2}." -f $State.Port, $owner, $State.Pid); Response = $null } }
if ($owner -ne [int]$State.Pid -or -not (Test-TcpPort -HostName $MayaCommandHost -Port ([int]$State.Port))) {
$State.State = 'WAITING_FOR_COMMAND_PORT'
return [pscustomobject]@{ State = 'PENDING'; Error = ''; Response = $null }
}
$State.PortObserved = $true
$State.State = 'PYTHON_HANDSHAKE_PENDING'
if ($SkipHandshake) {
return [pscustomobject]@{ State = 'PENDING'; Error = ''; Response = $null }
}
try {
$response = Test-MayaPythonHandshake -Session $State -TimeoutSec ([Math]::Max(1, $TimeoutSec))
$State.LastHandshakeError = ''
$State.LastHandshakeAt = (Get-Date).ToString('o')
return [pscustomobject]@{ State = 'READY'; Error = ''; Response = $response }
}
catch {
$errorText = $_.Exception.Message
$State.LastHandshakeError = $errorText
$State.LastHandshakeAt = (Get-Date).ToString('o')
if (Test-MayaFatalHandshakeError -ErrorText $errorText) {
return [pscustomobject]@{ State = 'FATAL_HANDSHAKE'; Error = $errorText; Response = $null }
}
return [pscustomobject]@{ State = 'PENDING'; Error = $errorText; Response = $null }
}
}

function Get-MayaStartupStatusText {
    param([object]$State)
    if ($null -eq $State) { return 'MAYA_SESSION=NOT_STARTED. No GUI process is registered for this model.' }
    if ([string]$State.State -eq 'FAILED') {
        return ("MAYA_SESSION=STARTUP_FAILED`nERROR={0}`nDETAIL={1}`nPID={2}`nPORT={3}`nPROCESS_CLOSED={4}`nSTARTUP_LOG={5}`n{6}" -f $State.FailureCode, $State.FailureText, $State.Pid, $State.Port, $State.ProcessClosed, $State.Log, $State.LogTail)
    }
    $lastAttempt = [datetime]::MinValue
    if (-not [string]::IsNullOrWhiteSpace([string]$State.LastHandshakeAt)) { try { $lastAttempt = [datetime]::Parse([string]$State.LastHandshakeAt) } catch { } }
    $handshakeDue = (((Get-Date) - $lastAttempt).TotalSeconds -ge $MayaHandshakeRetryIntervalSec)
    if ($handshakeDue) {
        $probe = Invoke-MayaStartupProbe -State $State -TimeoutSec ([Math]::Max(3, [int]$MayaHandshakeAttemptTimeoutSec))
    }
    else {
        # Verify the same PID and port owner on every status request without
        # flooding Maya with another Python handshake inside the retry window.
        $probe = Invoke-MayaStartupProbe -State $State -TimeoutSec 1 -SkipHandshake
    }
    if ($probe.State -eq 'READY') { return (Complete-MayaStartupSession -State $State -Handshake $probe.Response) }
    if ((Get-MayaStartupElapsedSeconds -State $State) -ge [int]$State.TotalTimeoutSec) {
        # 2.7.3: the total startup budget is enforced on the status path too;
        # status polling can no longer report IN_PROGRESS forever while the
        # model never calls maya_start again (observed 1066 s vs a 250 s cap).
        $reason = ("Maya did not complete the Python handshake within the {0}-second total budget while this model was polling maya_status. Closing the tracked process instead of reporting IN_PROGRESS forever." -f [int]$State.TotalTimeoutSec)
        $failure = Set-MayaStartupFailed -State $State -Reason $reason -Code 'MAYA_STARTUP_TIMEOUT'
        return $failure
    }
    if ($probe.State -in @('PROCESS_EXITED','IDENTITY_MISMATCH','PORT_OWNER_UNVERIFIED','PORT_OWNER_MISMATCH','FATAL_HANDSHAKE')) {
        $failure = Set-MayaStartupFailed -State $State -Reason $probe.Error -Code ('MAYA_' + [string]$probe.State)
        return $failure
    }
    return (Format-MayaStartupProgress -State $State)
}

function Get-MayaSessionStatus {
    $session = $script:ActiveMayaSession
    if ($null -eq $session) {
        $pending = Get-MayaStartupStateForPort -Port ([int]$script:ActiveMayaPort)
        if ($null -ne $pending) { return (Get-MayaStartupStatusText -State $pending) }
        return 'MAYA_SESSION=NOT_STARTED. GUI tools (maya_command/maya_close) require maya_start; maya_batch is standalone and needs no GUI session.'
    }
    $verified = Test-MayaSessionIdentity -Session $session
    $portOpen = Test-TcpPort -HostName $MayaCommandHost -Port ([int]$session.Port)
    if (-not $verified -or -not $portOpen) {
        return ("MAYA_SESSION=NOT_VERIFIED`nINSTALLATION={0}`nPID={1}`nPORT={2}`nPORT_OPEN={3}`nPROCESS_AND_PORT_IDENTITY_VERIFIED={4}`nWORKSPACE={5}" -f $session.Installation, $session.Pid, $session.Port, $portOpen, $verified, $session.Workspace)
    }
    $lastHandshake = [datetime]::MinValue
    if (-not [string]::IsNullOrWhiteSpace([string]$session.LastHandshake)) { try { $lastHandshake = [datetime]::Parse([string]$session.LastHandshake) } catch { } }
    $handshakeAge = if ($lastHandshake -eq [datetime]::MinValue) { [double]::PositiveInfinity } else { ((Get-Date) - $lastHandshake).TotalSeconds }
    # 2.7.4: $MayaHandshakeVerifyWindowSec (default 120) is the cached-success
    # window. Inside it, a previously verified session is reported READY
    # without re-running the Python handshake, so maya_status stays cheap
    # and does not flood Maya with handshakes. The short retry interval
    # remains in use inside the startup probe path.
    $verifyWindow = [Math]::Max(1, $MayaHandshakeVerifyWindowSec)
    if ([bool]$session.HandshakeVerified -and $handshakeAge -lt $verifyWindow) {
        return ("MAYA_SESSION=READY`nMAYA_PYTHON_PORT_HANDSHAKE=PASSED`nHANDSHAKE_CHECK=CACHED_RECENT_SUCCESS`nHANDSHAKE_AGE_SECONDS={0}`nHANDSHAKE_VERIFY_WINDOW_SECONDS={1}`nINSTALLATION={2}`nPID={3}`nEXECUTABLE={4}`nPORT={5}`nPORT_OPEN=True`nPROCESS_AND_PORT_IDENTITY_VERIFIED=True`nMAYA_VERSION={6}`nPYTHON_VERSION={7}`nWORKSPACE={8}" -f [Math]::Round($handshakeAge, 1), $verifyWindow, $session.Installation, $session.Pid, $session.Exe, $session.Port, $session.MayaVersion, $session.PythonVersion, $session.Workspace)
    }
    try {
        $handshake = Test-MayaPythonHandshake -Session $session -TimeoutSec 8
        $session.HandshakeVerified = $true
        $session.ExecutionUncertain = $false
        $session.LastHandshake = (Get-Date).ToString('o')
        $session.MayaVersion = [string]$handshake.maya_version
        $session.PythonVersion = [string]$handshake.python_version
        return ("MAYA_SESSION=READY`nMAYA_PYTHON_PORT_HANDSHAKE=PASSED`nINSTALLATION={0}`nPID={1}`nEXECUTABLE={2}`nPORT={3}`nPORT_OPEN=True`nPROCESS_AND_PORT_IDENTITY_VERIFIED=True`nMAYA_VERSION={4}`nPYTHON_VERSION={5}`nWORKSPACE={6}" -f $session.Installation, $session.Pid, $session.Exe, $session.Port, $session.MayaVersion, $session.PythonVersion, $session.Workspace)
    }
    catch {
        $session.HandshakeVerified = $false
        $session.LastHandshakeError = $_.Exception.Message
        return ("MAYA_SESSION=PORT_OPEN_BUT_PYTHON_UNRESPONSIVE`nINSTALLATION={0}`nPID={1}`nPORT={2}`nERROR={3}`nNEXT_STEP=Check this same Maya process; do not start another one." -f $session.Installation, $session.Pid, $session.Port, $_.Exception.Message)
    }
}

function Invoke-MayaStatusTool {
    param([object]$ArgsObject)
    $name = [string](Get-ToolArgValue $ArgsObject 'installation' '')
    # 2.7.4: normalize installation aliases through the same resolver maya_start
    # uses. A model asking maya_status with installation='default' previously got
    # NOT_STARTED even when a live session existed on the active model port.
    if ($name -in @('default','auto','active','gui','newest')) { $name = '' }
    if ([string]::IsNullOrWhiteSpace($name) -or ($script:ActiveMayaSession -and $script:ActiveMayaSession.Installation -ieq $name)) {
        return (Get-MayaSessionStatus)
    }
    $sessionKey = $name + ':' + [string]$script:ActiveMayaPort
    if ($script:MayaSessions.ContainsKey($sessionKey)) {
        $previous = $script:ActiveMayaSession
        $script:ActiveMayaSession = $script:MayaSessions[$sessionKey]
        try { return (Get-MayaSessionStatus) }
        finally { $script:ActiveMayaSession = $previous }
    }
    $pending = Get-MayaStartupStateForPort -Port ([int]$script:ActiveMayaPort) -Installation $name
    if ($null -ne $pending) { return (Get-MayaStartupStatusText -State $pending) }
    return "MAYA_SESSION=$name NOT_STARTED_FOR_ACTIVE_MODEL_PORT ($script:ActiveMayaPort)"
}

function Get-MayaStartupBoundaries {
    param([int]$TotalTimeoutSec)
    $total = [Math]::Max(10, [Math]::Min(250, $TotalTimeoutSec))
    $configured = @($MayaStartupStageBoundariesSec | ForEach-Object { [int]$_ } | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
    if ($configured.Count -eq 0) { $configured = @(40, 130, 250) }
    $boundaries = [System.Collections.Generic.List[int]]::new()
    foreach ($checkpoint in $configured) {
        if ($checkpoint -lt $total) { $boundaries.Add([int]$checkpoint) }
    }
    if ($boundaries.Count -eq 0 -or $boundaries[$boundaries.Count - 1] -ne $total) { $boundaries.Add([int]$total) }
    return $boundaries.ToArray()
}

function Invoke-MayaStartupStage {
param([object]$State)
if ($null -eq $State) { throw 'MAYA_STARTUP_STATE_MISSING: no resumable GUI startup exists for this model port.' }
if ([string]$State.State -eq 'FAILED') {
throw ("MAYA_STARTUP_PREVIOUS_ATTEMPT_FAILED: {0}. Inspect maya_status output and call maya_close before intentionally starting a new attempt." -f $State.FailureText)
}
$boundaries = @($State.StageBoundaries)
$stageIndex = [int]$State.NextStageIndex
if ($stageIndex -ge $boundaries.Count) {
$reason = 'Maya did not reach a verified Python commandPort handshake within the staged startup budget.'
$failure = Set-MayaStartupFailed -State $State -Reason $reason -Code 'MAYA_STARTUP_TIMEOUT'
throw $failure
}
$targetSeconds = [int]$boundaries[$stageIndex]
$stageConsumed = $false
$State.CurrentStage = $stageIndex + 1
$State.State = if ($State.PortObserved) { 'PYTHON_HANDSHAKE_PENDING' } else { 'WAITING_FOR_COMMAND_PORT' }
$State.StageStartedAt = (Get-Date).ToString('o')
$stageDeadline = ([datetime]$State.StartedAt).AddSeconds($targetSeconds)
$nextHeartbeat = (Get-Date).AddSeconds([Math]::Max(5, $ActivityHeartbeatSec))
$nextTreeSnapshot = (Get-Date)
# Grace window: WMI may not populate ExecutablePath for a freshly started
# process. Treat an unresolved-but-alive identity as PENDING for up to 15 s
# instead of immediately declaring MAYA_STARTUP_IDENTITY_MISMATCH.
$identityGraceUntil = (Get-Date).AddSeconds(15)
while ((Get-Date) -lt $stageDeadline) {
if (-not $stageConsumed) { $State.NextStageIndex = $stageIndex + 1; $stageConsumed = $true }
$identity = Get-MayaProcessIdentity -ProcessId ([int]$State.Pid) -ExpectedExe ([string]$State.Exe)
if ($null -eq $identity) {
    $process = Get-Process -Id ([int]$State.Pid) -ErrorAction SilentlyContinue
    if ($null -eq $process) {
        $failure = Set-MayaStartupFailed -State $State -Reason 'The Maya GUI process exited during staged startup.' -Code 'MAYA_STARTUP_PROCESS_EXITED'
        throw $failure
    }
    if ((Get-Date) -lt $identityGraceUntil) {
        # Process is alive but its executable path is not yet resolvable.
        Start-Sleep -Milliseconds ([Math]::Max(100, [int]$MayaStartupPollIntervalMs))
        continue
    }
    $failure = Set-MayaStartupFailed -State $State -Reason 'The tracked PID no longer identifies the expected Maya executable.' -Code 'MAYA_STARTUP_IDENTITY_MISMATCH'
    throw $failure
}
$State.ProcessCreationDate = [string]$identity.CreationDate
$owner = Get-TcpPortOwner -Port ([int]$State.Port)
$State.LastPortOwner = $owner
if ($null -ne $owner -and $owner -lt 0) {
$failure = Set-MayaStartupFailed -State $State -Reason 'The commandPort owner could not be uniquely verified on loopback.' -Code 'MAYA_STARTUP_PORT_OWNER_UNVERIFIED'
throw $failure
}
if ($null -ne $owner -and $owner -ne [int]$State.Pid) {
$failure = Set-MayaStartupFailed -State $State -Reason ("Port {0} is owned by PID {1}, not the tracked Maya PID {2}." -f $State.Port, $owner, $State.Pid) -Code 'MAYA_STARTUP_PORT_OWNER_MISMATCH'
throw $failure
}
if ($owner -eq [int]$State.Pid -and (Test-TcpPort -HostName $MayaCommandHost -Port ([int]$State.Port))) {
$State.PortObserved = $true
$State.State = 'PYTHON_HANDSHAKE_PENDING'
$lastAttempt = [datetime]::MinValue
if (-not [string]::IsNullOrWhiteSpace([string]$State.LastHandshakeAt)) {
try { $lastAttempt = [datetime]::Parse([string]$State.LastHandshakeAt) } catch { }
}
if (((Get-Date) - $lastAttempt).TotalSeconds -ge $MayaHandshakeRetryIntervalSec) {
$remaining = [Math]::Max(1, [Math]::Floor(($stageDeadline - (Get-Date)).TotalSeconds))
$probeTimeout = [Math]::Max(1, [Math]::Min($MayaHandshakeAttemptTimeoutSec, [int]$remaining))
$probe = Invoke-MayaStartupProbe -State $State -TimeoutSec $probeTimeout
if ($probe.State -eq 'READY') { return (Complete-MayaStartupSession -State $State -Handshake $probe.Response) }
if ($probe.State -eq 'FATAL_HANDSHAKE') {
$failure = Set-MayaStartupFailed -State $State -Reason $probe.Error -Code 'MAYA_STARTUP_FATAL_HANDSHAKE'
throw $failure
}
if ($probe.State -in @('PROCESS_EXITED','IDENTITY_MISMATCH','PORT_OWNER_UNVERIFIED','PORT_OWNER_MISMATCH')) {
$failure = Set-MayaStartupFailed -State $State -Reason $probe.Error -Code ('MAYA_STARTUP_' + $probe.State)
throw $failure
}
}
}
else {
$State.State = 'WAITING_FOR_COMMAND_PORT'
}
if ((Get-Date) -ge $nextTreeSnapshot) {
$snapshot = @(Get-MayaStartupProcessTreeSnapshot -Session $State)
if ($snapshot.Count -gt 0) { $State.ProcessTreeSnapshot = $snapshot }
$nextTreeSnapshot = (Get-Date).AddSeconds([Math]::Max(2, [int]$MayaStartupTreeSnapshotIntervalSec))
}
if ((Get-Date) -ge $nextHeartbeat) {
$elapsed = [Math]::Round((Get-MayaStartupElapsedSeconds -State $State), 0)
$stateLabel = [string]$State.State
$message = ("Maya GUI PID {0}: {1}; staged startup checkpoint {2}/{3}, elapsed {4}/{5} sec." -f $State.Pid, $stateLabel, $State.CurrentStage, $boundaries.Count, $elapsed, $State.TotalTimeoutSec)
Write-ActivityEvent -Actor tool -Kind maya_start_wait -Message $message
Write-ModelProgress -Message ('    MAYA START: ' + $message) -Color DarkGray
$nextHeartbeat = (Get-Date).AddSeconds([Math]::Max(5, $ActivityHeartbeatSec))
}
Start-Sleep -Milliseconds ([Math]::Max(100, [int]$MayaStartupPollIntervalMs))
}
$elapsedNow = Get-MayaStartupElapsedSeconds -State $State
if ($targetSeconds -ge [int]$State.TotalTimeoutSec -or $elapsedNow -ge [int]$State.TotalTimeoutSec) {
$reason = ("Maya did not complete Python handshake within {0} seconds. Last state={1}; last handshake error={2}" -f $State.TotalTimeoutSec, $State.State, $State.LastHandshakeError)
$failure = Set-MayaStartupFailed -State $State -Reason $reason -Code 'MAYA_STARTUP_TIMEOUT'
throw $failure
}
$State.LastCheckpointAt = (Get-Date).ToString('o')
$State.ProcessTreeSnapshot = @(Get-MayaStartupProcessTreeSnapshot -Session $State)
return (Format-MayaStartupProgress -State $State)
}

function Invoke-MayaStartTool {
    param([object]$ArgsObject)
    $requestedInstallation = [string](Get-ToolArgValue $ArgsObject 'installation' '')
    $totalTimeout = [int](Get-ToolArgValue $ArgsObject 'startup_timeout_sec' $MayaStartupTimeoutSec)
    $totalTimeout = [Math]::Max(10, [Math]::Min(250, $totalTimeout))
    $port = [int]$script:ActiveMayaPort
    if ($port -lt 1 -or $port -gt 65535) { throw ("MAYA_INVALID_PORT: {0}" -f $port) }

    $pending = Get-MayaStartupStateForPort -Port $port  # Resume any existing owned startup on this model port, regardless of changed JSON arguments.
    if ($null -ne $pending) {
        if ([string]$pending.State -eq 'FAILED') {
            throw ("MAYA_STARTUP_PREVIOUS_ATTEMPT_FAILED: {0}. Call maya_status to inspect it, then maya_close to clear this failed attempt before a deliberate retry." -f $pending.FailureText)
        }
        $script:ActiveMayaStartup = $pending
        try { return (Invoke-MayaStartupStage -State $pending) }
        catch {
            $null = Set-MayaStartupFailed -State $pending -Reason $_.Exception.Message -Code 'MAYA_STARTUP_RUNNER_EXCEPTION'
            throw
        }
    }

    $installation = Get-MayaInstallation -Name $requestedInstallation -RequiredCapability 'gui'
    $installationName = [string]$installation.Name
    $mayaExe = [string]$installation.MayaExe
    if (-not (Test-Path -LiteralPath $mayaExe -PathType Leaf)) { throw "MAYA_EXECUTABLE_NOT_FOUND: Maya GUI executable not found: $mayaExe" }
    $sessionKey = Get-MayaStartupSessionKey -Installation $installationName -Port $port
    # Serialize shared session-state transition on this model port.
    $startResult = Invoke-MayaLocked {
        if ($script:MayaSessions.ContainsKey($sessionKey)) {
            $known = $script:MayaSessions[$sessionKey]
            if (Test-MayaSessionIdentity -Session $known) {
                $script:ActiveMayaSession = $known
                $status = Get-MayaSessionStatus
                if ($status -match 'MAYA_SESSION=READY') { return ('MAYA_SESSION=ALREADY_READY' + "`n" + $status) }
                return $status
            }
            $null = Close-TeamWorkAIMayaSession -Session $known -Reason 'stale_session_before_start'
        }
    }
    if ($null -ne $startResult) { return $startResult }
    if (Test-TcpPort -HostName $MayaCommandHost -Port $port) {
        $owner = Get-TcpPortOwner -Port $port
        throw "MAYA_PORT_IN_USE_UNVERIFIED: localhost:$port is already listening (PID=$owner), but this process was not started and verified by this TeamWorkAI model session. Refusing to send commands to an unknown process. This is a dispatcher safety guard, NOT a refusal by Maya. Recovery options: (1) run maya_close to close the tracked session and free the port, then maya_start again; (2) run maya_status to inspect the current session and port owner; (3) if PID=$owner is another model's Maya or an unrelated app using this port, switch to a different port or stop that process first; (4) use maya_batch for headless mayapy/mayabatch verification instead of GUI."
    }

    Ensure-Directory -Path $script:ActiveWorkspaceTempDir
    $melPath = Join-Path $script:ActiveWorkspaceTempDir ('maya_start_' + [Guid]::NewGuid().ToString('N') + '.mel')
    $logPath = Join-Path $script:ActiveWorkspaceTempDir ('maya_start_' + [Guid]::NewGuid().ToString('N') + '.log')
    $pythonStartup = "import maya.cmds as cmds; cmds.commandPort(name='${MayaCommandHost}:$port', sourceType='python', echoOutput=False, bufferSize=$MayaCommandBufferSize, securityWarning=$($MayaSecurityWarning.ToString()), returnNumCommands=True)"
    $escapedPython = $pythonStartup.Replace('\', '\\').Replace('"', '\"')
    $melText = 'python("' + $escapedPython + '");' + "`r`n"
    Write-Utf8NoBom -Path $melPath -Text $melText
    $arguments = '-script "' + $melPath + '" -log "' + $logPath + '"'
    $mayaStartParameters = @{
        FilePath = $mayaExe
        ArgumentList = $arguments
        WorkingDirectory = $script:ActiveWorkspaceRoot
        WindowStyle = 'Normal'
        PassThru = $true
    }
    $boundaries = @(Get-MayaStartupBoundaries -TotalTimeoutSec $totalTimeout)
    try {
        $process = Start-ProcessWithPathPrefix -StartParameters $mayaStartParameters -PathPrefix ([string]$installation.Bin) -EnvironmentUpdates @{ 'MAYA_DISABLE_CIP' = '1'; 'MAYA_DISABLE_CER' = '1' }
    }
    catch {
        $launchError = $_.Exception.Message
        $failedLaunch = [pscustomobject]@{
            Installation = $installationName
            Pid = 0
            Exe = $mayaExe
            Port = $port
            Workspace = $script:ActiveWorkspaceRoot
            StartupMel = $melPath
            Log = $logPath
            Started = (Get-Date).ToString('o')
            StartedAt = Get-Date
            ProcessCreationDate = ''
            ProcessTreeSnapshot = @()
            TotalTimeoutSec = $totalTimeout
            StageBoundaries = $boundaries
            NextStageIndex = 0
            CurrentStage = 0
            State = 'FAILED'
            PortObserved = $false
            LastPortOwner = $null
            LastHandshakeAt = ''
            LastHandshakeError = ''
            LastCheckpointAt = ''
            LastHeartbeatAt = ''
            StageStartedAt = ''
            FailureCode = 'MAYA_PROCESS_LAUNCH_FAILED'
            FailureText = $launchError
            FailedAt = (Get-Date).ToString('o')
            ProcessClosed = $true
            LogTail = Get-MayaStartupLogTail -Path $logPath
        }
        $script:MayaStartupSessions[$sessionKey] = $failedLaunch
        $script:ActiveMayaStartup = $failedLaunch
        $script:ActiveMayaSession = $null
        throw ("MAYA_PROCESS_LAUNCH_FAILED: could not start '{0}': {1}. This failed attempt is retained; inspect maya_status and call maya_close before a deliberate retry." -f $mayaExe, $launchError)
    }
    $processIdentity = Get-MayaProcessIdentity -ProcessId ([int]$process.Id) -ExpectedExe $mayaExe
    $state = [pscustomobject]@{
        Installation = $installationName
        Pid = [int]$process.Id
        Exe = $mayaExe
        Port = $port
        Workspace = $script:ActiveWorkspaceRoot
        StartupMel = $melPath
        Log = $logPath
        Started = (Get-Date).ToString('o')
        StartedAt = Get-Date
        ProcessCreationDate = if ($null -ne $processIdentity) { [string]$processIdentity.CreationDate } else { '' }
        ProcessTreeSnapshot = @()
        TotalTimeoutSec = $totalTimeout
        StageBoundaries = $boundaries
        NextStageIndex = 0
        CurrentStage = 0
        State = 'WAITING_FOR_COMMAND_PORT'
        PortObserved = $false
        LastPortOwner = $null
        LastHandshakeAt = ''
        LastHandshakeError = ''
        LastCheckpointAt = ''
        LastHeartbeatAt = ''
        StageStartedAt = ''
        FailedAt = ''
        LogTail = ''
        FailureCode = ''
        FailureText = ''
        ProcessClosed = $false
    }
    $script:MayaStartupSessions[$sessionKey] = $state
    $script:ActiveMayaStartup = $state
    $script:ActiveMayaSession = $null
    Write-ActivityEvent -Actor tool -Kind maya_start_process -Message ("Запущен Maya GUI PID {0}; первый контроль через {1} сек.; следующие контрольные точки {2}." -f $process.Id, $boundaries[0], ($boundaries -join '/'))
    try { return (Invoke-MayaStartupStage -State $state) }
    catch {
        $null = Set-MayaStartupFailed -State $state -Reason $_.Exception.Message -Code 'MAYA_STARTUP_RUNNER_EXCEPTION'
        throw
    }
}

function Assert-MayaCommandPathPolicy {
    param([string]$Code)
    if ([string]::IsNullOrWhiteSpace($Code)) { return }

    # Bulk scene wipe: cmds.delete(cmds.ls(...)) hits non-deletable nodes and wastes rounds.
    if ($Code -match '(?is)cmds\.delete\s*\(\s*cmds\.ls\s*\(\s*(?:\s*\)|[''"][^'']*\*[^'']*[''"]|type\s*=|assemblies\s*=|sl\s*=|cameras\s*=|lights\s*=)') {
        throw 'TOOL_REJECTED_MAYA_BULK_DELETE: bulk cmds.delete(cmds.ls(...)) is forbidden. Delete only names you created in this session (track created=[] and delete one name at a time in try/except). Non-deletable default nodes are expected limits, not a reason to wipe the scene.'
    }

    $quotedPathPattern = '(?i)[''"](?<path>[A-Z]:[\\/][^''"\r\n]+)[''"]'
    $pathMatches = [regex]::Matches($Code, $quotedPathPattern)
    foreach ($match in $pathMatches) {
        $literalPath = [string]$match.Groups['path'].Value
        $allowed = $false
        try {
            $candidate = Get-NormalizedFullPath -Path $literalPath
            if (Test-PathInside -Candidate $candidate -Base $script:ActiveWorkspaceRoot) { $allowed = $true }
            if (-not $allowed) {
                foreach ($entry in $MayaInstallations) {
                    $mayaRoot = Split-Path -Path ([string]$entry.Bin) -Parent
                    if ($mayaRoot -and (Test-PathInside -Candidate $candidate -Base $mayaRoot)) { $allowed = $true; break }
                }
            }
        }
        catch { $allowed = $false }
        if (-not $allowed) {
            throw ("MAYA_EXTERNAL_PATH_BLOCKED: absolute path '{0}' is outside the active workspace and configured Maya installation. Use a project-relative path inside the active workspace; the previous external project mirror must not be loaded." -f $literalPath)
        }
    }
    $uncPattern = '(?i)[''"](?<path>\\\\[^''"\r\n]+)[''"]'
    $uncMatch = [regex]::Match($Code, $uncPattern)
    if ($uncMatch.Success) {
        throw ("MAYA_NETWORK_PATH_BLOCKED: UNC path '{0}' is not allowed in Maya diagnostics. Use the active workspace copy." -f $uncMatch.Groups['path'].Value)
    }
}

function Get-MayaCanonicalValue {
    param([object]$Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return ('string:' + (ConvertTo-Json -InputObject $Value -Compress)) }
    if ($Value -is [bool]) { return ('bool:' + ([string]$Value).ToLowerInvariant()) }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($key in @($Value.Keys | Sort-Object)) { $parts.Add(([string]$key) + '=' + (Get-MayaCanonicalValue -Value $Value[$key])) }
        return ('object:{' + ($parts -join ';') + '}')
    }
    if ($Value -is [pscustomobject]) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($property in @($Value.PSObject.Properties | Sort-Object Name)) { $parts.Add($property.Name + '=' + (Get-MayaCanonicalValue -Value $property.Value)) }
        return ('object:{' + ($parts -join ';') + '}')
    }
    if ($Value -is [System.Collections.IEnumerable] -and -not ($Value -is [string])) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($item in $Value) { $parts.Add((Get-MayaCanonicalValue -Value $item)) }
        return ('array:[' + ($parts -join ';') + ']')
    }
    if ($Value -is [ValueType]) {
        try { return ('number:' + ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture))) } catch { }
    }
    return ('value:' + [string]$Value)
}

function ConvertTo-MayaDouble {
    param([object]$Value, [ref]$Number)
    if ($null -eq $Value -or $Value -is [bool]) { return $false }
    $text = [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)
    return [double]::TryParse($text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, $Number)
}

function Test-MayaVerificationValuesMatch {
    param([object]$Actual, [object]$Expected, [string]$Comparison = 'equals', [double]$Tolerance = 0.001)
    switch ($Comparison.ToLowerInvariant()) {
        'numeric' {
            $a = 0.0; $e = 0.0
            if (-not (ConvertTo-MayaDouble -Value $Actual -Number ([ref]$a))) { return $false }
            if (-not (ConvertTo-MayaDouble -Value $Expected -Number ([ref]$e))) { return $false }
            return ($a -eq $e)
        }
        'approx' {
            $actualIsSequence = ($Actual -is [System.Collections.IEnumerable] -and -not ($Actual -is [string]) -and -not ($Actual -is [System.Collections.IDictionary]) -and -not ($Actual -is [pscustomobject]))
            $expectedIsSequence = ($Expected -is [System.Collections.IEnumerable] -and -not ($Expected -is [string]) -and -not ($Expected -is [System.Collections.IDictionary]) -and -not ($Expected -is [pscustomobject]))
            if ($actualIsSequence -or $expectedIsSequence) {
                if (-not ($actualIsSequence -and $expectedIsSequence)) { return $false }
                $actualItems = @($Actual)
                $expectedItems = @($Expected)
                if ($actualItems.Count -ne $expectedItems.Count) { return $false }
                for ($index = 0; $index -lt $actualItems.Count; $index++) {
                    if (-not (Test-MayaVerificationValuesMatch -Actual $actualItems[$index] -Expected $expectedItems[$index] -Comparison 'approx' -Tolerance $Tolerance)) { return $false }
                }
                return $true
            }
            $a = 0.0; $e = 0.0
            if (-not (ConvertTo-MayaDouble -Value $Actual -Number ([ref]$a))) { return $false }
            if (-not (ConvertTo-MayaDouble -Value $Expected -Number ([ref]$e))) { return $false }
            return ([Math]::Abs($a - $e) -le [Math]::Max(0.0, $Tolerance))
        }
        'contains' {
            if ($Actual -is [string]) { return ([string]$Actual).IndexOf([string]$Expected, [StringComparison]::Ordinal) -ge 0 }
            if ($Actual -is [System.Collections.IEnumerable] -and -not ($Actual -is [string])) {
                $expectedCanonical = Get-MayaCanonicalValue -Value $Expected
                foreach ($item in $Actual) { if ((Get-MayaCanonicalValue -Value $item) -ceq $expectedCanonical) { return $true } }
            }
            return $false
        }
        'set_equals' {
            if (-not ($Actual -is [System.Collections.IEnumerable]) -or $Actual -is [string]) { return $false }
            if (-not ($Expected -is [System.Collections.IEnumerable]) -or $Expected -is [string]) { return $false }
            $aItems = @($Actual | ForEach-Object { Get-MayaCanonicalValue -Value $_ } | Sort-Object)
            $eItems = @($Expected | ForEach-Object { Get-MayaCanonicalValue -Value $_ } | Sort-Object)
            if ($aItems.Count -ne $eItems.Count) { return $false }
            for ($i = 0; $i -lt $aItems.Count; $i++) { if ($aItems[$i] -cne $eItems[$i]) { return $false } }
            return $true
        }
        'exists' {
            $actualExists = ($null -ne $Actual)
            if ($Actual -is [bool]) { $actualExists = [bool]$Actual }
            if ($Expected -isnot [bool]) { return $false }
            return ($actualExists -eq [bool]$Expected)
        }
        'not_null' {
            if ($Expected -isnot [bool]) { return $false }
            return (($null -ne $Actual) -eq [bool]$Expected)
        }
        default { return ((Get-MayaCanonicalValue -Value $Actual) -ceq (Get-MayaCanonicalValue -Value $Expected)) }
    }
}

function Get-MayaVerificationState {
    param([object]$ResultObject)
    if ($null -eq $ResultObject) { return 'NOT_ASSERTED' }
    $verified = Get-ObjectValue -Object $ResultObject -Name 'verified' -Default $null
    $checks = @(Get-ObjectValue -Object $ResultObject -Name 'checks' -Default @())
    if ($verified -eq $false) { return 'FAILED' }
    if ($verified -ne $true -or $checks.Count -eq 0) { return 'NOT_ASSERTED' }
    foreach ($check in $checks) {
        if ($null -eq $check) { return 'NOT_ASSERTED' }
        $nameProp = $check.PSObject.Properties['name']
        $passedProp = $check.PSObject.Properties['passed']
        $actualProp = $check.PSObject.Properties['actual']
        $expectedProp = $check.PSObject.Properties['expected']
        if ($null -eq $nameProp -or $null -eq $passedProp -or $null -eq $actualProp -or $null -eq $expectedProp) { return 'NOT_ASSERTED' }
        if ([string]::IsNullOrWhiteSpace([string]$nameProp.Value)) { return 'NOT_ASSERTED' }
        if ($passedProp.Value -eq $false) { return 'FAILED' }
        if ($passedProp.Value -ne $true) { return 'NOT_ASSERTED' }
        $comparison = [string](Get-ObjectValue -Object $check -Name 'comparison' -Default 'equals')
        if ($comparison.ToLowerInvariant() -notin @('equals','numeric','approx','contains','set_equals','exists','not_null')) { return 'NOT_ASSERTED' }
        $tolerance = 0.001
        $toleranceValue = Get-ObjectValue -Object $check -Name 'tolerance' -Default $null
        if ($null -ne $toleranceValue) {
            $parsedTolerance = 0.0
            if (-not (ConvertTo-MayaDouble -Value $toleranceValue -Number ([ref]$parsedTolerance)) -or $parsedTolerance -lt 0) { return 'NOT_ASSERTED' }
            $tolerance = $parsedTolerance
        }
        if (-not (Test-MayaVerificationValuesMatch -Actual $actualProp.Value -Expected $expectedProp.Value -Comparison $comparison -Tolerance $tolerance)) { return 'FAILED' }
    }
    return 'PASSED'
}

function Format-MayaExecutionResult {
    param(
        [string]$ExecutionMode,
        [bool]$PythonOk,
        [string]$Output = '',
        [string[]]$ApiErrors = @(),
        [string[]]$ApiWarnings = @(),
        [string[]]$StackTraces = @(),
        [string]$Traceback = '',
        [object]$ResultObject = $null,
        [string]$RequestId = '',
        [string]$MayaVersion = 'UNKNOWN',
        [string]$PythonVersion = 'UNKNOWN',
        [string]$WriteGuardState = 'UNKNOWN',
        [string]$ApiCallbackState = 'UNKNOWN',
        [string]$Purpose = '',
        [string]$SuccessCriteria = '',
        [string]$ProcessState = '',
        [object]$ExitCode = $null,
        [string]$ScriptPath = '',
        [int]$TimeoutRequested = 0,
        [int]$TimeoutEffective = 0,
        [string]$TimeoutNote = 'NONE',
        [bool]$RunnerVerified = $false
    )
    $safeOutput = [string]$Output
    if ($safeOutput.Length -gt $MaxToolOutputChars) { $safeOutput = $safeOutput.Substring(0, $MaxToolOutputChars) + "`n[OUTPUT TRUNCATED]" }

    $errors = New-Object System.Collections.Generic.List[string]
    $expectedLimits = New-Object System.Collections.Generic.List[string]

    foreach ($err in @($ApiErrors)) {
        $item = ([string]$err).Trim()
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        if ($item -match "(?i)Non-deletable node '([^']+)' cannot be deleted") {
            $nodeName = $Matches[1]
            if ($null -eq $script:MayaProtectedNodes) { $script:MayaProtectedNodes = New-Object 'System.Collections.Generic.HashSet[string]' }
            [void]$script:MayaProtectedNodes.Add($nodeName)
            $limitLine = ("EXPECTED_LIMIT: Non-deletable node '{0}' cannot be deleted; accepted by Maya, do not retry this delete." -f $nodeName)
            if (-not $expectedLimits.Contains($limitLine)) { $expectedLimits.Add($limitLine) }
            continue
        }
        if (-not $errors.Contains($item)) { $errors.Add($item) }
    }

    foreach ($match in [regex]::Matches($safeOutput, '(?im)^\s*(?:#\s*Error\s*:|//\s*Error\s*:).*$')) {
        $item = $match.Value.Trim()
        if ($item -match "(?i)Non-deletable node '([^']+)' cannot be deleted") {
            $nodeName = $Matches[1]
            if ($null -eq $script:MayaProtectedNodes) { $script:MayaProtectedNodes = New-Object 'System.Collections.Generic.HashSet[string]' }
            [void]$script:MayaProtectedNodes.Add($nodeName)
            $limitLine = ("EXPECTED_LIMIT: Non-deletable node '{0}' cannot be deleted; accepted by Maya, do not retry this delete." -f $nodeName)
            if (-not $expectedLimits.Contains($limitLine)) { $expectedLimits.Add($limitLine) }
            continue
        }
        if (-not $errors.Contains($item)) { $errors.Add($item) }
    }

    $isStandalone = $ExecutionMode -eq 'mayapy_standalone' -or $ExecutionMode -eq 'mayabatch_standalone'
    $extra = if ($isStandalone) { "`nPROCESS_STATE=$ProcessState`nEXIT_CODE=$ExitCode`nSCRIPT=$ScriptPath" } else { '' }
    # v2.7.10: pin the exact code that ran inside Maya. Hash the executed script
    # file itself (not an artifact path) so the result is reproducible.
    if ($isStandalone -and -not [string]::IsNullOrWhiteSpace($ScriptPath)) {
        $scriptSha256 = 'UNAVAILABLE'
        try {
            if (Test-Path -LiteralPath $ScriptPath -PathType Leaf) { $scriptSha256 = (Get-FileHash -LiteralPath $ScriptPath -Algorithm SHA256).Hash.ToLowerInvariant() }
        } catch { $scriptSha256 = 'UNAVAILABLE' }
        $extra += "`nSCRIPT_SHA256=$scriptSha256"
    }
    if ($isStandalone -and $TimeoutRequested -gt 0) {
        $extra += "`nTIMEOUT_REQUESTED=$TimeoutRequested`nTIMEOUT_EFFECTIVE=$TimeoutEffective`nTIMEOUT_NOTE=$TimeoutNote"
    }
    # Подсказка о псевдонимах импорта при AttributeError/NameError -
    # не даёт модели вслепую зондировать алиасы (cm/aom/om/tm) и выжигать контекст.
    $aliasHint = ''
    $__aliasProbe = [string]$Traceback + ' ' + ($errors -join ' ')
    if ($__aliasProbe -match '(?i)(AttributeError|NameError)' -and $__aliasProbe -match '(?i)(has no attribute|not defined|is not defined)') {
        $aliasHint = 'ALIAS_HINT: this AttributeError/NameError usually means you addressed a real module API through its IMPORT ALIAS or guessed an attribute. Resolve the alias first: find the import line in the source file (import maya.cmds as cm -> cm IS maya.cmds; maya.api.OpenMaya as aom; maya.OpenMaya as om; maya.OpenMayaUI as omui; time as tm; math as ma), then probe the REAL module: print(hasattr(<realmodule>, "<name>")), dir(<realmodule>), <realmodule>.__doc__. If the attribute is missing on the real module too, do not guess flags: get the exact signature via SOURCE LADDER step 2 (cmds.help, __doc__, pydoc) or search_files the identifier in py/. One diagnostic round, then move on.'
    }
    if ($aliasHint) { $safeOutput = $safeOutput + "`n" + $aliasHint }
    if (-not $PythonOk -or -not [string]::IsNullOrWhiteSpace($Traceback)) {
        throw ("MAYA_PYTHON_EXCEPTION: Python raised an exception.`nMODE={0}`nPURPOSE={1}`nREQUEST={2}{3}`nOUTPUT:`n{4}`nTRACEBACK:`n{5}" -f $ExecutionMode, $Purpose, $RequestId, $extra, $safeOutput, $Traceback)
    }
    if ($errors.Count -gt 0) {
        $limitsBlock = if ($expectedLimits.Count -gt 0) { "`nEXPECTED_LIMITS:`n- " + ($expectedLimits -join "`n- ") } else { '' }
        throw ("MAYA_REPORTED_ERROR: Maya reported an error through its API callback or explicit error output.`nMODE={0}`nPURPOSE={1}`nREQUEST={2}{3}`nOUTPUT:`n{4}`nERRORS:`n- {5}`nSTACK_TRACES:`n- {6}{7}" -f $ExecutionMode, $Purpose, $RequestId, $extra, $safeOutput, ($errors -join "`n- "), (@($StackTraces) -join "`n- "), $limitsBlock)
    }
    if ($isStandalone -and (($ProcessState -ne 'EXIT=0') -or ($null -ne $ExitCode -and [int]$ExitCode -ne 0))) {
        throw ("MAYA_BATCH_PROCESS_FAILED: the standalone engine did not exit with code 0.`nMODE={0}`nPURPOSE={1}`nREQUEST={2}{3}`nOUTPUT:`n{4}" -f $ExecutionMode, $Purpose, $RequestId, $extra, $safeOutput)
    }

    $warnings = New-Object System.Collections.Generic.List[string]
    foreach ($warning in @($ApiWarnings)) {
        $item = ([string]$warning).Trim()
        if (-not [string]::IsNullOrWhiteSpace($item) -and -not $warnings.Contains($item)) { $warnings.Add($item) }
    }
    foreach ($match in [regex]::Matches($safeOutput, '(?im)^\s*(?:#\s*Warning\s*:|//\s*Warning\s*:).*$')) {
        $item = $match.Value.Trim()
        if (-not $warnings.Contains($item)) { $warnings.Add($item) }
    }

    $verificationState = Get-MayaVerificationState -ResultObject $ResultObject
    # v2.7.10: честные статусы. Утверждённый моделью PASS без runner-артефакта
    # остаётся MODEL_ASSERTION_PASSED с RUNNER_VERIFICATION_SOURCE=MODEL и
    # RUNNER_VERIFICATION_STATE=PENDING. П4: когда валидный runner-артефакт
    # подтверждён (RunnerVerified=true) и пересчитанное состояние PASSED,
    # эмитим RUNNER_VERIFICATION_SOURCE=RUNNER и RUNNER_VERIFICATION_STATE=PASSED
    # с чистым статусом PASSED.
    if ($RunnerVerified -and $verificationState -eq 'PASSED') {
        $verification = 'PASSED'
        $runnerVerificationSource = 'RUNNER'
        $runnerVerificationState = 'PASSED'
    }
    else {
        $verification = if ($verificationState -eq 'PASSED') { 'MODEL_ASSERTION_PASSED' } else { $verificationState }
        $runnerVerificationSource = 'MODEL'
        $runnerVerificationState = 'PENDING'
    }
    $execution = if ($warnings.Count -gt 0 -or $expectedLimits.Count -gt 0) { 'SUCCESS_WITH_WARNINGS' } else { 'SUCCESS' }
    $severity = if ($warnings.Count -gt 0 -or $expectedLimits.Count -gt 0) { 'WARNING' } else { 'NONE' }
    $resultJson = ConvertTo-Json -InputObject $ResultObject -Depth 12 -Compress
    if ($resultJson.Length -gt 12000) { $resultJson = $resultJson.Substring(0, 12000) + '[TRUNCATED]' }
    $warningText = if ($warnings.Count -gt 0) { $warnings -join "`n- " } else { '(none)' }
    $stackText = if (@($StackTraces).Count -gt 0) { @($StackTraces) -join "`n- " } else { '(none)' }
    $expectedLimitsText = if ($expectedLimits.Count -gt 0) { $expectedLimits -join "`n- " } else { '(none)' }

    return ("MAYA_CONNECTION={0}`nMAYA_COMMAND_EXECUTION={1}`nMAYA_VERIFICATION={2}`nRUNNER_VERIFICATION_SOURCE={19}`nRUNNER_VERIFICATION_STATE={20}`nMAYA_ERROR_SEVERITY={3}`nMAYA_WARNING_COUNT={4}`nMAYA_ERROR_COUNT=0`nMAYA_WRITE_GUARD={5}`nMODE={6}`nREQUEST={7}`nMAYA_VERSION={8}`nPYTHON_VERSION={9}`nPURPOSE={10}`nSUCCESS_CRITERIA={11}{12}`nOUTPUT:`n{13}`nWARNINGS:`n- {14}`nEXPECTED_LIMITS:`n- {15}`nSTACK_TRACES:`n- {16}`nRESULT_JSON:`n{17}`nMAYA_ERROR_CAPTURE_API={18}`nIMPORTANT=SUCCESS means the Python command returned. It does not prove scene correctness unless MAYA_VERIFICATION=MODEL_ASSERTION_PASSED or RUNNER_VERIFICATION_STATE=PASSED." -f $(if ($ExecutionMode -eq 'gui_commandPort') { 'READY' } else { 'NOT_APPLICABLE' }), $execution, $verification, $severity, $warnings.Count, $WriteGuardState, $ExecutionMode, $RequestId, $MayaVersion, (($PythonVersion -split '\s+')[0]), $Purpose, $SuccessCriteria, $extra, $safeOutput, $warningText, $expectedLimitsText, $stackText, $resultJson, $ApiCallbackState, $runnerVerificationSource, $runnerVerificationState)
}

function Get-MayaWriteGuardPython {
    param([string]$WorkspaceRoot, [string]$Profile, [string]$Mode = 'batch')
    $config = @{ workspace = $WorkspaceRoot; profile = $Profile; mode = $Mode } | ConvertTo-Json -Compress
    $config64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($config))
    $python = @'
def _twa_install_write_guard(_cmds):
    # Keep every dependency local to this function. Maya commandPort may exec
    # the wrapper with distinct globals and locals dictionaries; module-level
    # names then are not visible through a function's __globals__ mapping.
    import base64 as _tw_b64
    import builtins as _tw_builtins
    import io as _tw_io
    import os as _tw_os
    import shutil as _tw_shutil
    import json as _tw_json
    _tw_cfg = _tw_json.loads(_tw_b64.b64decode('__TWA_GUARD_CONFIG__').decode('utf-8'))
    _profile = str(_tw_cfg.get('profile', '')).lower()
    _ws = _tw_os.path.normcase(_tw_os.path.realpath(_tw_cfg.get('workspace', '')))
    _tmp = _tw_os.path.normcase(_tw_os.path.realpath(_tw_os.path.join(_ws, 'tmp')))
    _saved = {}
    _restored = [False]
    def _inside(_path, _root):
        try:
            return _tw_os.path.commonpath([_path, _root]) == _root
        except Exception:
            return False
    def _check(_path, _operation):
        if _path is None:
            return
        _raw = _tw_os.fspath(_path)
        if isinstance(_raw, bytes):
            _raw = _raw.decode('utf-8', errors='replace')
        if not str(_raw).strip():
            return
        _path_text = str(_raw)
        _candidate = _path_text if _tw_os.path.isabs(_path_text) else _tw_os.path.join(_ws, _path_text)
        _full = _tw_os.path.normcase(_tw_os.path.realpath(_tw_os.path.abspath(_candidate)))
        if not _inside(_full, _ws):
            raise PermissionError('MAYA_WRITE_GUARD_BLOCKED [{0}]: path is outside the active workspace: {1}'.format(_operation, _raw))
        if _profile != 'act' and not _inside(_full, _tmp):
            raise PermissionError('MAYA_WRITE_GUARD_BLOCKED [{0}]: workspace writes outside tmp/ are forbidden in {1} mode: {2}'.format(_operation, _profile, _raw))
    def _write_mode(_mode):
        return any(_flag in str(_mode).lower() for _flag in ('w', 'a', 'x', '+'))
    def _restore():
        if _restored[0]:
            return
        _restored[0] = True
        if 'builtins.open' in _saved:
            _tw_builtins.open = _saved['builtins.open']
        if 'io.open' in _saved:
            _tw_io.open = _saved['io.open']
        for _key, _value in list(_saved.items()):
            if _key.startswith('os.'):
                setattr(_tw_os, _key.split('.', 1)[1], _value)
            elif _key.startswith('shutil.'):
                setattr(_tw_shutil, _key.split('.', 1)[1], _value)
        if 'cmds.file' in _saved:
            _cmds.file = _saved['cmds.file']
    try:
        _saved['builtins.open'] = _tw_builtins.open
        def _open(_file, _mode='r', *args, **kwargs):
            if _write_mode(_mode):
                _check(_file, 'open')
            return _saved['builtins.open'](_file, _mode, *args, **kwargs)
        _tw_builtins.open = _open
        _saved['io.open'] = _tw_io.open
        def _io_open(_file, *args, **kwargs):
            _mode = kwargs.get('mode', args[0] if args else 'r')
            if _write_mode(_mode):
                _check(_file, 'io.open')
            return _saved['io.open'](_file, *args, **kwargs)
        _tw_io.open = _io_open
        _saved['os.open'] = _tw_os.open
        def _os_open(_file, _flags, *args, **kwargs):
            _write_flags = (_tw_os.O_WRONLY | _tw_os.O_RDWR | _tw_os.O_CREAT | _tw_os.O_TRUNC | _tw_os.O_APPEND)
            if int(_flags) & _write_flags:
                _check(_file, 'os.open')
            return _saved['os.open'](_file, _flags, *args, **kwargs)
        _tw_os.open = _os_open
        for _name in ('rename', 'replace'):
            _saved['os.' + _name] = getattr(_tw_os, _name)
            def _make_path_pair(_fn, _label):
                def _wrapped(_src, _dst, *args, **kwargs):
                    _check(_src, _label + '.src')
                    _check(_dst, _label + '.dst')
                    return _fn(_src, _dst, *args, **kwargs)
                return _wrapped
            setattr(_tw_os, _name, _make_path_pair(_saved['os.' + _name], 'os.' + _name))
        for _name in ('remove', 'unlink', 'mkdir', 'makedirs', 'rmdir'):
            _saved['os.' + _name] = getattr(_tw_os, _name)
            def _make_single(_fn, _label):
                def _wrapped(_path, *args, **kwargs):
                    _check(_path, 'os.' + _label)
                    return _fn(_path, *args, **kwargs)
                return _wrapped
            setattr(_tw_os, _name, _make_single(_saved['os.' + _name], _name))
        for _name in ('move', 'copyfile', 'copy', 'copy2', 'copytree'):
            if hasattr(_tw_shutil, _name):
                _saved['shutil.' + _name] = getattr(_tw_shutil, _name)
                def _make_shutil(_fn, _label):
                    def _wrapped(_src, _dst, *args, **kwargs):
                        if _label == 'move':
                            _check(_src, 'shutil.move.src')
                        _check(_dst, 'shutil.' + _label + '.dst')
                        return _fn(_src, _dst, *args, **kwargs)
                    return _wrapped
                setattr(_tw_shutil, _name, _make_shutil(_saved['shutil.' + _name], _name))
        if hasattr(_tw_shutil, 'rmtree'):
            _saved['shutil.rmtree'] = _tw_shutil.rmtree
            def _rmtree(_path, *args, **kwargs):
                _check(_path, 'shutil.rmtree')
                return _saved['shutil.rmtree'](_path, *args, **kwargs)
            _tw_shutil.rmtree = _rmtree
        _saved['cmds.file'] = _cmds.file
        def _guarded_file(*args, **kwargs):
            _arg_path = args[0] if args and isinstance(args[0], str) else None
            _rename = kwargs.get('rename', kwargs.get('rn'))
            _save = bool(kwargs.get('save', kwargs.get('s')))
            _export = bool(kwargs.get('exportAll', kwargs.get('ea'))) or bool(kwargs.get('export', kwargs.get('es'))) or bool(kwargs.get('copy', kwargs.get('ca')))
            def _abs_ws(p):
                if not p:
                    return p
                return p if _tw_os.path.isabs(p) else _tw_os.path.normpath(_tw_os.path.join(_ws, p))
            if _save:
                _current = None
                try:
                    _current = _saved['cmds.file'](q=True, sceneName=True)
                except Exception:
                    _current = None
                _target = _rename or _arg_path or _current
                if not _target:
                    raise RuntimeError('MAYA_WRITE_GUARD_BLOCKED: refusing to save an untitled scene with a bare cmds.file(save=True). Use cmds.file(rename="tmp/scene.ma") then cmds.file(save=True, type="mayaAscii", force=True), or cmds.file("tmp/scene.ma", exportAll=True, type="mayaAscii", force=True).')
                _target = _abs_ws(_target)
                if _tw_os.path.exists(_target):
                    _base, _ext = _tw_os.path.splitext(_target)
                    _n = 1
                    while _tw_os.path.exists(_base + '_' + str(_n) + _ext):
                        _n += 1
                    _target = _base + '_' + str(_n) + _ext
                    print('MAYA_WRITE_GUARD_AUTO_RENAMED=True')
                    print('REQUESTED_SCENE_PATH=' + str(_rename or _arg_path or _current))
                    print('FINAL_SCENE_PATH=' + str(_target))
                _check(_target, 'cmds.file.save')
                if (not _current) or (_tw_os.path.normcase(_tw_os.path.realpath(_current)) != _tw_os.path.normcase(_tw_os.path.realpath(_target))):
                    _saved['cmds.file'](rename=_target)
                kwargs.pop('rename', None)
                kwargs.pop('rn', None)
                _rest_args = tuple(args[1:]) if args else ()
                return _saved['cmds.file'](*_rest_args, **kwargs)
            if _rename and not (_save or _export):
                _rename_abs = _abs_ws(_rename)
                _check(_rename_abs, 'cmds.file.rename')
                kwargs['rename'] = _rename_abs
                return _saved['cmds.file'](**kwargs)
            _read = bool(kwargs.get('open', kwargs.get('o'))) or bool(kwargs.get('importFile', kwargs.get('i'))) or bool(kwargs.get('reference', kwargs.get('r'))) or bool(kwargs.get('loadReference', kwargs.get('lr'))) or bool(kwargs.get('merge', kwargs.get('mg')))
            if _read:
                _read_abs = _abs_ws(_arg_path) if _arg_path else None
                if _read_abs:
                    _read_full = _tw_os.path.normcase(_tw_os.path.realpath(_tw_os.path.abspath(_read_abs)))
                    if not _inside(_read_full, _ws):
                        raise PermissionError('MAYA_WRITE_GUARD_BLOCKED [cmds.file.read]: scene path is outside the active workspace: ' + str(_arg_path))
                return _saved['cmds.file'](*args, **kwargs)
            if _export:
                _arg_path_abs = _abs_ws(_arg_path) if _arg_path else _arg_path
                _check(_arg_path_abs, 'cmds.file.export')
                if args and isinstance(args[0], str):
                    args = (_arg_path_abs,) + tuple(args[1:])
                return _saved['cmds.file'](*args, **kwargs)
            _check(_arg_path or _rename, 'cmds.file')
            return _saved['cmds.file'](*args, **kwargs)

            
        _cmds.file = _guarded_file
    except BaseException:
        _restore()
        raise
    return _restore, 'ACTIVE'
'@
    return $python.Replace('__TWA_GUARD_CONFIG__', $config64)
}

function Invoke-MayaCommandTool {
    param([object]$ArgsObject)
    $code = [string](Get-ToolArgValue $ArgsObject 'code' '')
    $timeout = [int](Get-ToolArgValue $ArgsObject 'timeout_sec' $MayaCommandTimeoutSec)
    $purpose = [string](Get-ToolArgValue $ArgsObject 'purpose' '')
    $successCriteria = [string](Get-ToolArgValue $ArgsObject 'success_criteria' '')
    $timeout = [Math]::Max(1, [Math]::Min(900, $timeout))
    if ([string]::IsNullOrWhiteSpace($code)) { throw 'MAYA_EMPTY_COMMAND: Maya Python code is empty.' }
    if ($code.Length -gt $MaxMayaCommandChars) { throw "MAYA_COMMAND_TOO_LARGE: command exceeds $MaxMayaCommandChars characters." }
    Assert-MayaCommandPathPolicy -Code $code
    if ($null -eq $script:ActiveMayaSession) { throw 'MAYA_SESSION_NOT_STARTED: call maya_status, then maya_start, and wait for MAYA_PYTHON_PORT_HANDSHAKE=PASSED before sending Python code.' }
    $session = $script:ActiveMayaSession
    if (-not (Test-MayaSessionIdentity -Session $session)) { throw 'MAYA_IDENTITY_CHECK_FAILED: the tracked Maya PID and loopback port owner do not match.' }
    if (-not $session.HandshakeVerified) {
        $statusBeforeCommand = Get-MayaSessionStatus
        if ($statusBeforeCommand -notmatch 'MAYA_SESSION=READY') { throw ('MAYA_HANDSHAKE_REQUIRED: ' + $statusBeforeCommand) }
    }
    if ($session.ExecutionUncertain) {
        $status = Get-MayaSessionStatus
        if ($status -notmatch 'MAYA_SESSION=READY') { throw ('MAYA_SESSION_UNRESPONSIVE: a previous command timed out and Maya has not passed a fresh Python handshake. ' + $status) }
        $session.ExecutionUncertain = $false
    }
    $response = Invoke-MayaPythonRequest -Session $session -Code $code -TimeoutSec $timeout
    $pythonVersion = ([string]$response.python_version -split '\s+')[0]
    return (Format-MayaExecutionResult -ExecutionMode 'gui_commandPort' -PythonOk ([bool]$response.ok) -Output ([string]$response.output) -ApiErrors @($response.errors) -ApiWarnings @($response.warnings) -StackTraces @($response.stack_traces) -Traceback ([string]$response.error) -ResultObject $response.result -RequestId ([string]$response.request) -MayaVersion ([string]$response.maya_version) -PythonVersion $pythonVersion -WriteGuardState ([string]$response.write_guard) -ApiCallbackState ([string]$response.maya_api_callback) -Purpose $purpose -SuccessCriteria $successCriteria)
}

function Invoke-MayaBatchTool {
    param(
        [object]$ArgsObject,
        # П4: непустой VerifyScenePath включает runner-owned verify-режим.
        # Runner сам открывает сцену, пишет артефакт JSON с request/token
        # и валидирует его перед эмитом RUNNER_VERIFICATION_SOURCE=RUNNER.
        [string]$VerifyScenePath = ''
    )
    $code = [string](Get-ToolArgValue $ArgsObject 'code' '')
    $timeout = [int](Get-ToolArgValue $ArgsObject 'timeout_sec' $MayaCommandTimeoutSec)
    $purpose = [string](Get-ToolArgValue $ArgsObject 'purpose' '')
    $successCriteria = [string](Get-ToolArgValue $ArgsObject 'success_criteria' '')
    # 2.7.4: surface the requested vs effective timeout instead of silently
    # clamping. The schema minimum is 120 to match this floor.
    $timeoutRequested = $timeout
    $timeout = [Math]::Max(120, [Math]::Min(21600, $timeout))
    $timeoutNote = if ($timeoutRequested -lt 120) { 'MINIMUM_ENFORCED' } else { 'NONE' }
    if ([string]::IsNullOrWhiteSpace($code)) { throw 'MAYA_EMPTY_BATCH_CODE: mayapy Python source is empty.' }
    if ($code.Length -gt $MaxMayaCommandChars) { throw "MAYA_COMMAND_TOO_LARGE: command exceeds $MaxMayaCommandChars characters." }
    # П4: verify-режим. Валидируем путь сцены до path-политики, затем
    # runner-обёртка сама открывает сцену перед кодом модели: строка открытия
    # генерируется runner'ом, модель не может подменить фактический путь.
    $verifyMode = -not [string]::IsNullOrWhiteSpace($VerifyScenePath)
    $artifactPath = ''
    if ($verifyMode) {
        $scenePathValue = $VerifyScenePath.Trim()
        if ($scenePathValue -match '^[A-Za-z]:' -or $scenePathValue.StartsWith('\\')) {
            throw ('MAYA_VERIFY_SCENE_PATH_ABSOLUTE: scene_path must be relative to the active workspace, got: ' + $scenePathValue)
        }
        if ($scenePathValue -match '[''"\r\n]') {
            throw ('MAYA_VERIFY_SCENE_PATH_INVALID: scene_path contains forbidden characters: ' + $scenePathValue)
        }
        $sceneFull = [IO.Path]::GetFullPath((Join-Path $script:ActiveWorkspaceRoot $scenePathValue))
        $rootPrefix = ([IO.Path]::GetFullPath($script:ActiveWorkspaceRoot)).TrimEnd('\') + '\'
        if (-not $sceneFull.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw ('MAYA_VERIFY_SCENE_OUTSIDE_WORKSPACE: scene_path resolves outside the active workspace: ' + $scenePathValue)
        }
        if (-not (Test-Path -LiteralPath $sceneFull -PathType Leaf)) {
            throw ('MAYA_VERIFY_SCENE_NOT_FOUND: scene file does not exist: ' + $scenePathValue)
        }
        $sceneExtension = [IO.Path]::GetExtension($sceneFull).ToLowerInvariant()
        if ($sceneExtension -notin @('.ma', '.mb')) {
            throw ('MAYA_VERIFY_SCENE_EXTENSION: scene_path must be a .ma or .mb file: ' + $scenePathValue)
        }
        $sceneRelative = $sceneFull.Substring($rootPrefix.Length).Replace('\', '/')
        $code = ("import maya.cmds as _twa_verify_cmds`n_twa_verify_cmds.file('{0}', open=True, force=True, prompt=False, ignoreVersion=True, loadReferenceDepth='none', executeScriptNodes=False)`n" -f $sceneRelative) + $code
    }
    Assert-MayaCommandPathPolicy -Code $code
    $engine = [string](Get-ToolArgValue $ArgsObject 'engine' 'mayapy')
    if ($engine -ne 'mayapy' -and $engine -ne 'mayabatch') { throw ("MAYA_BATCH_ENGINE_UNKNOWN: engine must be 'mayapy' or 'mayabatch', got '$engine'.") }
    # Refuse the disabled engine BEFORE resolving the installation and before any
    # runner script is written to disk, so no stray maya_batch_*.py is left behind.
    if ($engine -eq 'mayabatch') { throw 'MAYA_BATCH_ENGINE_DISABLED: mayabatch is not available. Use engine=mayapy.' }
    $installation = Get-MayaInstallation -Name ([string](Get-ToolArgValue $ArgsObject 'installation' '')) -RequiredCapability $engine
    $engineExe = if ($engine -eq 'mayabatch') { [string]$installation.MayaBatchExe } else { [string]$installation.MayaPyExe }
    Ensure-Directory -Path $script:ActiveWorkspaceTempDir
    $requestId = [Guid]::NewGuid().ToString('N')
    $jobToken = 'TWA_MAYA_' + $requestId
    $scriptPath = Join-Path $script:ActiveWorkspaceTempDir ('maya_batch_' + $requestId + '.py')
    $resultPath = Join-Path $script:ActiveWorkspaceTempDir ('mbres_' + $requestId + '.json')
    if ($verifyMode) { $artifactPath = Join-Path $script:ActiveWorkspaceTempDir ('mvart_' + $requestId + '.json') }
    # TWAI-TWASHOTS2: та же относительная папка скриншотов в batch-payload
    # (maya_batch/mayapy) - см. TWAI-TWASHOTS1 в GUI-ветке.
    $twaScreenshotsRel = 'tmp/teamworkai/screenshots'
    try {
        if (Get-Command -Name 'Get-TeamWorkAIRunScreenshotsRelPath' -ErrorAction SilentlyContinue) {
            $twaScreenshotsRel = [string](Get-TeamWorkAIRunScreenshotsRelPath)
        }
    } catch { }
    $payload = [ordered]@{ request = $requestId; token = $jobToken; code = $code; workspace = $script:ActiveWorkspaceRoot; profile = $RunProfile; maya_bin = [string]$installation.Bin; result_path = $resultPath; engine = $engine; artifact_path = $artifactPath; scene_path = $(if ($verifyMode) { $scenePathValue } else { '' }); screenshots = $twaScreenshotsRel }
    $payloadJson = ConvertTo-Json -InputObject $payload -Depth 8 -Compress
    $payload64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payloadJson))
    $writeGuardPython = Get-MayaWriteGuardPython -WorkspaceRoot $script:ActiveWorkspaceRoot -Profile $RunProfile -Mode 'batch'
    $runner = @'
import base64
import contextlib
import io
import json
import os
import sys
import traceback
import warnings
_data = json.loads(base64.b64decode('__TWA_PAYLOAD__').decode('utf-8'))
_maya_bin = os.path.normpath(_data.get('maya_bin') or '')
if _maya_bin and os.path.isdir(_maya_bin):
    _path_entries = os.environ.get('PATH', '').split(os.pathsep)
    if not any(os.path.normcase(os.path.abspath(_entry)) == os.path.normcase(os.path.abspath(_maya_bin)) for _entry in _path_entries if _entry):
        os.environ['PATH'] = _maya_bin + os.pathsep + os.environ.get('PATH', '')
    os.environ.setdefault('MAYA_LOCATION', os.path.dirname(_maya_bin))
_engine = os.path.basename(sys.executable).lower()
_standalone_engine = not _engine.endswith('mayabatch.exe')
if _standalone_engine:
    # mayapy needs the job token on the command line; mayabatch.exe does not
    # forward unknown flags to scripts, so its identity is the unique script
    # path itself (the file name already contains the request id).
    if '--twa-job-token' not in sys.argv:
        raise SystemExit('MAYA_BATCH_TOKEN_MISSING')
    _token_index = sys.argv.index('--twa-job-token')
    if _token_index + 1 >= len(sys.argv) or sys.argv[_token_index + 1] != _data['token']:
        raise SystemExit('MAYA_BATCH_TOKEN_MISMATCH')
_workspace = os.path.normpath(_data['workspace'])
if _workspace:
    for _path in (_workspace, os.path.join(_workspace, 'py')):
        if os.path.isdir(_path) and _path not in sys.path:
            sys.path.insert(0, _path)
    os.environ['TEAMWORKAI_WORKSPACE'] = _workspace
sys.dont_write_bytecode = True
_buffer = io.StringIO()
_errors = []
_warnings = []
_stacks = []
_traceback = ''
_result = None
_ok = False
_maya_version = 'UNKNOWN'
_restore_write_guard = lambda: None
_callbacks = []
_openmaya = None
_api_callback_state = 'UNAVAILABLE'
_cmds = None
_standalone = None
def _tw_twa_compare(actual, expected, comparison, tolerance):
    try:
        kind = str(comparison).lower()
        if kind == 'equals' or kind == '':
            if isinstance(actual, bool) or isinstance(expected, bool):
                return isinstance(actual, bool) and isinstance(expected, bool) and actual == expected
            if isinstance(actual, str) or isinstance(expected, str):
                return isinstance(actual, str) and isinstance(expected, str) and actual == expected
            return actual == expected
        if kind == 'numeric':
            if isinstance(actual, bool) or isinstance(expected, bool):
                return False
            return float(actual) == float(expected)
        if kind == 'approx':
            if isinstance(actual, (list, tuple)) and isinstance(expected, (list, tuple)):
                if len(actual) != len(expected):
                    return False
                return all(_tw_twa_compare(item_a, item_e, 'approx', tolerance) for item_a, item_e in zip(actual, expected))
            if isinstance(actual, (list, tuple)) or isinstance(expected, (list, tuple)):
                return False
            if isinstance(actual, bool) or isinstance(expected, bool):
                return False
            return abs(float(actual) - float(expected)) <= max(0.0, float(tolerance))
        if kind == 'contains':
            if isinstance(actual, str):
                return str(expected) in actual
            if isinstance(actual, (list, tuple, set)):
                return any(str(item) == str(expected) for item in actual)
            return False
        if kind == 'set_equals':
            if not isinstance(actual, (list, tuple, set)) or not isinstance(expected, (list, tuple, set)):
                return False
            return sorted(str(item) for item in actual) == sorted(str(item) for item in expected)
        if kind == 'exists':
            if not isinstance(expected, bool):
                return False
            actual_exists = actual if isinstance(actual, bool) else (actual is not None)
            return bool(actual_exists) == expected
        if kind == 'not_null':
            if not isinstance(expected, bool):
                return False
            return (actual is not None) == expected
        return actual == expected
    except Exception:
        return False
class _TwTwaChecks(object):
    def __init__(self):
        self.checks = []
    def check(self, name, actual, expected, comparison='equals', tolerance=0.001):
        self.checks.append({'name': str(name), 'passed': bool(_tw_twa_compare(actual, expected, comparison, tolerance)), 'actual': actual, 'expected': expected, 'comparison': str(comparison), 'tolerance': float(tolerance)})
        return self
    def done(self, summary=''):
        return {'verified': bool(self.checks) and all(check['passed'] for check in self.checks), 'checks': self.checks, 'summary': str(summary)}
try:
    if _standalone_engine:
        import maya.standalone as _standalone
        try:
            _standalone.initialize(name='python')
        except TypeError:
            _standalone.initialize()
    else:
        _standalone = None
    import maya.cmds as _cmds
    _maya_version = str(_cmds.about(version=True))
    try:
        from maya.api import OpenMaya as _openmaya
        def _on_output(_message, _message_type, _client_data):
            try:
                _text = str(_message)
                if _message_type == _openmaya.MCommandMessage.kError:
                    _errors.append(_text)
                elif _message_type == _openmaya.MCommandMessage.kWarning:
                    _warnings.append(_text)
                elif _message_type == _openmaya.MCommandMessage.kStackTrace:
                    _stacks.append(_text)
            except Exception:
                pass
        _callbacks.append(_openmaya.MCommandMessage.addCommandOutputCallback(_on_output))
        _api_callback_state = 'ACTIVE'
    except Exception:
        _openmaya = None
        _api_callback_state = 'UNAVAILABLE'
    __TWA_WRITE_GUARD_BLOCK__
    _restore_write_guard, _guard_state = _twa_install_write_guard(_cmds)
    _namespace = {'__name__': '__teamworkai_mayapy__', 'twa': _TwTwaChecks()}
    _namespace['twa'].screenshots = str(_data.get('screenshots') or 'tmp/teamworkai/screenshots')
    with contextlib.redirect_stdout(_buffer), contextlib.redirect_stderr(_buffer):
        with warnings.catch_warnings(record=True) as _caught:
            warnings.simplefilter('always')
            exec(compile(_data['code'], '<TeamWorkAI mayapy batch>', 'exec'), _namespace, _namespace)
    _result_raw = _namespace.get('_teamworkai_result')
    try:
        _result = json.loads(json.dumps(_result_raw, ensure_ascii=False, default=str))
    except Exception:
        _result = {'repr': repr(_result_raw)}
    _warnings.extend(str(_item.message) for _item in _caught)
    _ok = True
except BaseException:
    _traceback = traceback.format_exc()
finally:
    try:
        _restore_write_guard()
    except Exception as _restore_error:
        _errors.append('MAYA_WRITE_GUARD_RESTORE_FAILED: ' + str(_restore_error))
        _ok = False
    if _openmaya is not None:
        for _callback in _callbacks:
            try:
                _openmaya.MMessage.removeCallback(_callback)
            except Exception as _callback_error:
                _warnings.append('MAYA_CALLBACK_REMOVE_WARNING: ' + str(_callback_error))
    try:
        if _standalone is not None:
            _standalone.uninitialize()
    except Exception:
        _traceback = (_traceback + '\n' if _traceback else '') + 'MAYA_STANDALONE_UNINITIALIZE_FAILED:\n' + traceback.format_exc()
        _ok = False
_payload_out = {
    'request': _data['request'],
    'token': _data['token'],
    'ok': bool(_ok),
    'output': _buffer.getvalue(),
    'errors': list(dict.fromkeys(_errors)),
    'warnings': list(dict.fromkeys(_warnings)),
    'stack_traces': list(dict.fromkeys(_stacks)),
    'traceback': _traceback,
    'result': _result,
    'maya_version': _maya_version,
    'python_version': sys.version,
    'write_guard': _guard_state if '_guard_state' in globals() else 'UNAVAILABLE',
    'maya_api_callback': _api_callback_state
}
_result_file = _data['result_path']
_temp_file = _result_file + '.tmp'
try:
    with open(_temp_file, 'w', encoding='utf-8') as _handle:
        json.dump(_payload_out, _handle, ensure_ascii=False)
        _handle.flush()
        os.fsync(_handle.fileno())
    os.replace(_temp_file, _result_file)
except Exception:
    sys.stderr.write('MAYA_BATCH_RESULT_WRITE_FAILED\n' + traceback.format_exc())
    raise SystemExit(3)
if _data.get('artifact_path'):
    # П4: runner-owned verification artifact. Он несёт тот же request id и
    # job token, что и эта итерация раннера, поэтому родительский процесс
    # доказывает, что артефакт создан ИМЕННО этим скриптом, а не моделью.
    _artifact_out = {
        'request': _data['request'],
        'token': _data['token'],
        'scene_path': _data.get('scene_path', ''),
        'ok': bool(_ok),
        'result': _result,
        'maya_version': _maya_version,
        'write_guard': _guard_state if '_guard_state' in globals() else 'UNAVAILABLE'
    }
    _artifact_file = _data['artifact_path']
    _artifact_temp = _artifact_file + '.tmp'
    try:
        with open(_artifact_temp, 'w', encoding='utf-8') as _handle:
            json.dump(_artifact_out, _handle, ensure_ascii=False)
            _handle.flush()
            os.fsync(_handle.fileno())
        os.replace(_artifact_temp, _artifact_file)
    except Exception:
        sys.stderr.write('MAYA_VERIFY_ARTIFACT_WRITE_FAILED\n' + traceback.format_exc())
        raise SystemExit(4)
if not _ok or _errors:
    raise SystemExit(1)
'@
    $writeGuardPythonLines = @($writeGuardPython -split '\r?\n')
    for ($guardLineIndex = 1; $guardLineIndex -lt $writeGuardPythonLines.Count; $guardLineIndex++) {
        $writeGuardPythonLines[$guardLineIndex] = '    ' + $writeGuardPythonLines[$guardLineIndex]
    }
    $writeGuardPythonIndented = $writeGuardPythonLines -join "`n"
    $runner = $runner.Replace('__TWA_PAYLOAD__', $payload64).Replace('__TWA_WRITE_GUARD_BLOCK__', $writeGuardPythonIndented)
    Write-Utf8NoBom -Path $scriptPath -Text $runner
    # mayabatch was already refused above; only mayapy reaches this point.
    $argumentsLine = '"' + $scriptPath + '" --twa-job-token "' + $jobToken + '"'
    $identityFragment = $jobToken
    $mayaBatchEnv = @{ 'MAYA_DISABLE_CIP' = '1'; 'MAYA_DISABLE_CER' = '1' }
    $job = Invoke-SupervisedProcess -Executable $engineExe -Arguments $argumentsLine -WorkingDirectory $script:ActiveWorkspaceRoot -TimeoutSec $timeout -IdentityFragment $identityFragment -PrependPath ([string]$installation.Bin) -EnvironmentUpdates $mayaBatchEnv
    if ($job.State -like 'TIMEOUT*' -or $job.State -like 'PROCESS_TREE_CLEANUP_INCOMPLETE*' -or $job.State -eq 'KILL_FAILED') {
        throw ("MAYA_BATCH_PROCESS_TIMEOUT_OR_STILL_RUNNING: the $engine standalone process did not finish in {0} seconds. PID={1}; JOB_ID={2}; SCRIPT={3}; RESULT={4}`n=== STDOUT ===`n{5}`n=== STDERR ===`n{6}" -f $timeout, $job.Pid, $job.JobId, $scriptPath, $resultPath, $job.StdOut, $job.StdErr)
    }
    if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
        throw ("MAYA_BATCH_RESULT_MISSING: the $engine process exited with state {0} and code {1}, but did not create its mandatory result JSON. PID={2}; SCRIPT={3}`n=== STDOUT ===`n{4}`n=== STDERR ===`n{5}" -f $job.State, $job.ExitCode, $job.Pid, $scriptPath, $job.StdOut, $job.StdErr)
    }
    try { $response = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($resultPath, [Text.Encoding]::UTF8)) -ErrorAction Stop }
    catch { throw ('MAYA_BATCH_RESULT_INVALID_JSON: ' + $_.Exception.Message) }
    if ([string]$response.request -ne $requestId -or [string]$response.token -ne $jobToken) {
        throw "MAYA_BATCH_IDENTITY_MISMATCH: result JSON request/token do not match this $engine standalone execution."
    }
    foreach ($field in @('ok','output','errors','warnings','stack_traces','traceback','result','maya_version','python_version','write_guard','maya_api_callback')) {
        if ($null -eq $response.PSObject.Properties[$field]) { throw ("MAYA_BATCH_RESULT_SCHEMA_INVALID: required field '{0}' is missing." -f $field) }
    }
    $combinedOutput = [string]$response.output
    if (-not [string]::IsNullOrWhiteSpace([string]$job.StdOut)) { $combinedOutput += "`n" + [string]$job.StdOut }
    if (-not [string]::IsNullOrWhiteSpace([string]$job.StdErr)) { $combinedOutput += "`n" + [string]$job.StdErr }
    if ([string]$response.write_guard -eq 'ACTIVE') { $script:ConversationStats.maya_batch_write_guard_active++ }
    elseif ([string]$response.write_guard -eq 'UNAVAILABLE') { $script:ConversationStats.maya_batch_write_guard_failures++ }
    # П4: валидация runner-артефакта. PASSED с источником RUNNER эмитится
    # только когда артефакт существует, его request/token/scene_path совпадают
    # с этим запуском и пересчёт checks даёт PASSED.
    $runnerVerified = $false
    if ($verifyMode) {
        if (-not (Test-Path -LiteralPath $artifactPath -PathType Leaf)) {
            throw ("MAYA_VERIFY_ARTIFACT_MISSING: the runner script did not write its verification artifact. SCRIPT={0}`n=== STDOUT ===`n{1}`n=== STDERR ===`n{2}" -f $scriptPath, $job.StdOut, $job.StdErr)
        }
        try { $artifact = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($artifactPath, [Text.Encoding]::UTF8)) -ErrorAction Stop }
        catch { throw ('MAYA_VERIFY_ARTIFACT_INVALID_JSON: ' + $_.Exception.Message) }
        if ([string]$artifact.request -ne $requestId -or [string]$artifact.token -ne $jobToken) {
            throw 'MAYA_VERIFY_ARTIFACT_IDENTITY_MISMATCH: artifact request/token do not match this verification execution.'
        }
        if ([string]$artifact.scene_path -ne $scenePathValue) {
            throw ('MAYA_VERIFY_ARTIFACT_SCENE_MISMATCH: artifact scene_path does not match the requested scene: ' + [string]$artifact.scene_path)
        }
        $artifactState = Get-MayaVerificationState -ResultObject $artifact.result
        if ([bool]$artifact.ok -and $artifactState -eq 'PASSED') {
            $runnerVerified = $true
            $script:ConversationStats.maya_runner_verification_passed++
        }
    }
    return (Format-MayaExecutionResult -ExecutionMode ($engine + '_standalone') -PythonOk ([bool]$response.ok) -Output $combinedOutput -ApiErrors @($response.errors) -ApiWarnings @($response.warnings) -StackTraces @($response.stack_traces) -Traceback ([string]$response.traceback) -ResultObject $response.result -RequestId $requestId -MayaVersion ([string]$response.maya_version) -PythonVersion (([string]$response.python_version -split '\s+')[0]) -WriteGuardState ([string]$response.write_guard) -ApiCallbackState ([string]$response.maya_api_callback) -Purpose $purpose -SuccessCriteria $successCriteria -ProcessState ([string]$job.State) -ExitCode $job.ExitCode -ScriptPath $scriptPath -TimeoutRequested $timeoutRequested -TimeoutEffective $timeout -TimeoutNote $timeoutNote -RunnerVerified $runnerVerified)
}

function Invoke-MayaVerifyTool {
    param([object]$ArgsObject)
    $scenePath = [string](Get-ToolArgValue $ArgsObject 'scene_path' '')
    if ([string]::IsNullOrWhiteSpace($scenePath)) {
        throw 'MAYA_VERIFY_SCENE_REQUIRED: scene_path is required and must point to a .ma or .mb file inside the active workspace.'
    }
    # П4: maya_verify переиспользует maya_batch-пайплайн в verify-режиме.
    # Runner генерирует verifier-скрипт (maya.standalone + write guard), сам
    # открывает сцену, пишет артефакт JSON с request/token и эмитит
    # RUNNER_VERIFICATION_SOURCE=RUNNER / STATE=PASSED только после
    # валидации артефакта; иначе остаётся MODEL_ASSERTION_PASSED.
    return Invoke-MayaBatchTool -ArgsObject $ArgsObject -VerifyScenePath $scenePath
}

# ============================ MAYA CLEANUP ==================================
function Close-TeamWorkAIMayaSession {
    # Close only a Maya process whose PID and executable path still match this runner's record.
    param([object]$Session, [string]$Reason)
    if ($null -eq $Session) { return $false }
    $processIdentity = Test-MayaProcessIdentity -Session $Session
    $treeSnapshot = @()
    if ($Session.PSObject.Properties.Name -contains 'ProcessTreeSnapshot') { $treeSnapshot = @($Session.ProcessTreeSnapshot) }
    if ($processIdentity) {
        $currentTree = @(Get-MayaStartupProcessTreeSnapshot -Session $Session)
        if ($currentTree.Count -gt 0) { $treeSnapshot = $currentTree }
        if ($treeSnapshot.Count -eq 0) {
            $rootIdentity = Get-MayaProcessIdentity -ProcessId ([int]$Session.Pid) -ExpectedExe ([string]$Session.Exe)
            if ($null -ne $rootIdentity) {
                $treeSnapshot = @([pscustomobject]@{ Pid = [int]$rootIdentity.Pid; ParentPid = [int]$rootIdentity.ParentProcessId; Exe = [string]$rootIdentity.ExecutablePath; CreationDate = [string]$rootIdentity.CreationDate; Depth = 0 })
            }
        }
    }
    $graceful = $false
    $stoppedCount = 0
    $treeCleanupComplete = $null
    $treeRemainingPids = @()
    $portIdentity = $false
    if ($processIdentity) { $portIdentity = Test-MayaSessionIdentity -Session $Session }
    try {
        if ($processIdentity -and $portIdentity) {
            $quitCode = "import maya.cmds as cmds`ncmds.quit(force=True)`n"
            $client = New-Object System.Net.Sockets.TcpClient
            try {
                $async = $client.BeginConnect($MayaCommandHost, [int]$Session.Port, $null, $null)
                if ($async.AsyncWaitHandle.WaitOne(3000)) {
                    $client.EndConnect($async)
                    $stream = $client.GetStream()
                    $stream.WriteTimeout = 5000
                    $bytes = [Text.Encoding]::UTF8.GetBytes($quitCode)
                    $stream.Write($bytes, 0, $bytes.Length)
                    $stream.Flush()
                }
            }
            catch { }
            finally { $client.Close() }
            $deadline = (Get-Date).AddSeconds([Math]::Max(2, $MayaQuitGraceSec))
            while ((Get-Date) -lt $deadline) {
                $rootIdentity = Get-MayaProcessIdentity -ProcessId ([int]$Session.Pid) -ExpectedExe ([string]$Session.Exe)
                if ($null -eq $rootIdentity) { $graceful = $true; break }
                Start-Sleep -Milliseconds 500
            }
        }
        if ($processIdentity) {
            $latestTree = @(Get-MayaStartupProcessTreeSnapshot -Session $Session)
            if ($latestTree.Count -gt 0) { $treeSnapshot = $latestTree }
        }
        if ($treeSnapshot.Count -gt 0) {
            # Every PID is revalidated by creation time and executable path.
            # Orphaned captured children are also stopped if the root already exited.
            $treeResult = Stop-MayaOwnedProcessTree -Snapshot $treeSnapshot -VerifyTimeoutSec 5
            $stoppedCount = [int]$treeResult.VerifiedStopped
            $treeCleanupComplete = [bool]$treeResult.Complete
            $treeRemainingPids = @($treeResult.RemainingPids)
        }
    }
    catch { }

    # Only remove session entries and return $true if cleanup is verified.
    # '$treeCleanupComplete -ne $false' is $true when the snapshot was never
    # built ($null), so a live process could be removed from session accounting.
    # Verified ONLY when the tree stop reported complete with no remaining PIDs,
    # OR when the tracked root process is independently confirmed dead
    # (recycled PID means the original process is gone anyway).
    if (($treeCleanupComplete -eq $true) -and ($treeRemainingPids.Count -eq 0)) {
        $cleanupVerified = $true
    }
    elseif ($treeCleanupComplete -ne $true) {
        $rootPidDead = $false
        if ([int]$Session.Pid -gt 0) {
            try { $null = Get-Process -Id ([int]$Session.Pid) -ErrorAction Stop; $rootPidDead = $false }
            catch { $rootPidDead = $true }
        }
        $cleanupVerified = $rootPidDead
    }
    else {
        # Tree stop completed but PIDs remain: not verified.
        $cleanupVerified = $false
    }

    if ($cleanupVerified) {
        $keysToRemove = @()
        foreach ($key in @($script:MayaSessions.Keys)) {
            $entry = $script:MayaSessions[$key]
            if ($null -eq $entry) { continue }
            $matchesEntry = if ([int]$Session.Pid -gt 0) { [int]$entry.Pid -eq [int]$Session.Pid } else { ([string]$entry.Installation -ieq [string]$Session.Installation) -and ([int]$entry.Port -eq [int]$Session.Port) }
            if ($matchesEntry) { $keysToRemove += $key }
        }
        foreach ($key in $keysToRemove) { $script:MayaSessions.Remove($key) }
        $startupKeysToRemove = @()
        foreach ($key in @($script:MayaStartupSessions.Keys)) {
            $entry = $script:MayaStartupSessions[$key]
            if ($null -eq $entry) { continue }
            $matchesEntry = if ([int]$Session.Pid -gt 0) { [int]$entry.Pid -eq [int]$Session.Pid } else { ([string]$entry.Installation -ieq [string]$Session.Installation) -and ([int]$entry.Port -eq [int]$Session.Port) }
            if ($matchesEntry) { $startupKeysToRemove += $key }
        }
        foreach ($key in $startupKeysToRemove) { $script:MayaStartupSessions.Remove($key) }
        if ($null -ne $script:ActiveMayaSession -and [int]$script:ActiveMayaSession.Pid -eq [int]$Session.Pid) { $script:ActiveMayaSession = $null }
        if ($null -ne $script:ActiveMayaStartup -and [int]$script:ActiveMayaStartup.Pid -eq [int]$Session.Pid) { $script:ActiveMayaStartup = $null }
    }

    $script:MayaCloseLog.Add([pscustomobject]@{
        Time = (Get-Date).ToString('o')
        Installation = $Session.Installation
        Pid = $Session.Pid
        Port = $Session.Port
        Reason = $Reason
        Graceful = $graceful
        ProcessIdentityVerified = $processIdentity
        ProcessTreeRequested = if ($null -ne $treeSnapshot) { @($treeSnapshot).Count } else { 0 }
        ProcessTreeStopped = $stoppedCount
        ProcessTreeCleanupVerified = $treeCleanupComplete
        ProcessTreeRemainingPids = @($treeRemainingPids)
        CleanupVerified = $cleanupVerified
    })

    if (-not $cleanupVerified) {
        return $false
    }
    return $true
}

function Close-ModelMayaSessions {
    param([int]$Port, [string]$ModelName)
    $closedAny = $false
    foreach ($key in @($script:MayaSessions.Keys)) {
        $entry = $script:MayaSessions[$key]
        if ($null -ne $entry -and [int]$entry.Port -eq [int]$Port) {
            if (Close-TeamWorkAIMayaSession -Session $entry -Reason ('model_end:' + $ModelName)) { $closedAny = $true }
        }
    }
    foreach ($key in @($script:MayaStartupSessions.Keys)) {
        $entry = $script:MayaStartupSessions[$key]
        if ($null -ne $entry -and [int]$entry.Port -eq [int]$Port) {
            if (Close-TeamWorkAIMayaSession -Session $entry -Reason ('model_end_pending_startup:' + $ModelName)) { $closedAny = $true }
        }
    }
    $untrackedStrays = @()
    try { $untrackedStrays = @(Stop-UntrackedMayaProcesses -Reason ('model_end_untracked_stray:' + $ModelName)) } catch { }
    if ($untrackedStrays.Count -gt 0) {
        $closedAny = $true
        Write-Host ("  Закрыты неучтённые процессы Maya (PID: {0}), запущенные в обход maya_start во время работы модели {1}." -f (($untrackedStrays | ForEach-Object { [string]([int]$_.Pid) }) -join ', '), $ModelName) -ForegroundColor DarkGray
    }
    if ($closedAny) {
        Write-Host ("  Maya-сессия модели {0} закрыта; память освобождена для следующей модели." -f $ModelName) -ForegroundColor DarkGray
    }
    return $closedAny
}

function Close-IdleMayaStartup {
    param([int]$Port, [string]$Reason)
    $pending = Get-MayaStartupStateForPort -Port $Port
    if ($null -eq $pending) { return $false }
    if ([string]$pending.State -eq 'FAILED') { return $false }
    if ($null -ne $script:ActiveMayaSession -and [int]$script:ActiveMayaSession.Port -eq $Port) { return $false }
    # 2.7.4: close only after the real startup budget is genuinely exhausted,
    # not after a fixed number of rounds without Maya calls. The model may be
    # reading source files while Maya launches; a round counter kills a
    # legitimate in-budget startup. A grace window keeps the pending attempt
    # alive inside TotalTimeoutSec + 10 s.
    $elapsedSec = Get-MayaStartupElapsedSeconds -State $pending
    $budgetWithGrace = [int]$pending.TotalTimeoutSec + 10
    if ($elapsedSec -lt $budgetWithGrace) { return $false }
    $null = Close-TeamWorkAIMayaSession -Session $pending -Reason $Reason
    return $true
}

function Close-AllTeamWorkAIMayaSessions {
    param([string]$Reason)
    $allEntries = [System.Collections.Generic.List[object]]::new()
    foreach ($key in @($script:MayaSessions.Keys)) { if ($null -ne $script:MayaSessions[$key]) { $allEntries.Add($script:MayaSessions[$key]) } }
    foreach ($key in @($script:MayaStartupSessions.Keys)) { if ($null -ne $script:MayaStartupSessions[$key]) { $allEntries.Add($script:MayaStartupSessions[$key]) } }
    $seenSessions = @{}
    foreach ($entry in $allEntries) {
        $dedupeKey = if ([int]$entry.Pid -gt 0) { 'PID:' + [string]$entry.Pid } else { 'STATE:' + [string]$entry.Installation + ':' + [string]$entry.Port }
        if ($seenSessions.ContainsKey($dedupeKey)) { continue }
        $seenSessions[$dedupeKey] = $true
        $null = Close-TeamWorkAIMayaSession -Session $entry -Reason $Reason
    }
    try { $null = @(Stop-UntrackedMayaProcesses -Reason ($Reason + ':untracked_stray')) } catch { }
}

function Invoke-MayaCloseTool {
    param([object]$ArgsObject)
    $installation = [string](Get-ToolArgValue $ArgsObject 'installation' '')
    if (-not [string]::IsNullOrWhiteSpace($installation) -and $null -ne $script:ActiveMayaSession -and $script:ActiveMayaSession.Installation -ine $installation) {
        throw 'MAYA_CLOSE_MISMATCH: this model port owns a different installation session.'
    }
    # Serialize shared session/pending-state transition on this model port.
    $closeResult = Invoke-MayaLocked {
        $parts = New-Object System.Collections.Generic.List[string]
        $session = $script:ActiveMayaSession
        if ($null -ne $session) {
            $info = ('INSTALLATION={0}; PID={1}; PORT={2}' -f $session.Installation, $session.Pid, $session.Port)
            $null = Close-TeamWorkAIMayaSession -Session $session -Reason 'tool:maya_close'
            $parts.Add(("MAYA_SESSION=CLOSED`n{0}`nThe runner closed only the Maya process tree matching its recorded PID and executable identity." -f $info))
        }
        $pending = Get-MayaStartupStateForPort -Port ([int]$script:ActiveMayaPort) -Installation $installation
        if ($null -ne $pending) {
            $info = ('INSTALLATION={0}; PID={1}; PORT={2}; STATE={3}' -f $pending.Installation, $pending.Pid, $pending.Port, $pending.State)
            $null = Close-TeamWorkAIMayaSession -Session $pending -Reason 'tool:maya_close_pending_startup'
            $parts.Add(("MAYA_SESSION=CLOSED`n{0}`nPending or failed startup record cleared; only the identity-verified process tree was targeted." -f $info))
        }
        if ($parts.Count -eq 0) {
            return 'MAYA_SESSION=NOT_STARTED. This model owns no Maya session or pending startup; nothing to close.'
        }
        return ($parts -join "`n")
    }
    if ($null -ne $closeResult) { return $closeResult }
}

# =============================== HTTP TOOL =================================

function Get-TeamWorkAIMayaToolDefinitions {
    $items = [System.Collections.Generic.List[object]]::new()
    # Maya is an execution tool in every profile. Workspace file permissions
    # remain independent: DEV/AUDIT save test artifacts under tmp/ only.
    $hasGui = @($MayaInstallations | Where-Object { $_.HasGui }).Count -gt 0
    $hasPy = @($MayaInstallations | Where-Object { $_.HasMayapy }).Count -gt 0
    $items.Add((New-ToolDefinition 'maya_status' 'Non-destructive Maya GUI state probe. Reports NOT_STARTED, STARTUP_IN_PROGRESS, STARTUP_FAILED or READY for this model port. It is intentionally repeatable and is not subject to the generic exact-repeat guard; avoid tight polling and use it at startup checkpoints. TCP-open alone is not READY. maya_batch is standalone and needs no GUI session.' @{
            installation = @{ type = 'string'; description = 'Configured installation name; default active model session.' }
        } @()))
    if ($hasGui) {
        $items.Add((New-ToolDefinition 'maya_start' 'Start-or-Resume one Maya GUI process for this model. First call launches at most one process and blocks until the 40-second checkpoint. If still pending, repeated calls block until cumulative 130- and 250-second checkpoints while attaching to the SAME PID. maya_start is exempt from the generic exact-repeat guard; the Maya startup state machine enforces one process, a 250-second total limit and safe cleanup. MAYA_STARTUP_IN_PROGRESS is not failure. READY requires a real Python handshake. Never launch another Maya while startup is pending.' @{
            installation = @{ type = 'string'; description = 'Optional installation name. Omit to select the newest detected installation that actually has maya.exe.' }
            startup_timeout_sec = @{ type = 'integer'; minimum = 10; maximum = 250; description = 'Total startup budget in seconds, divided into resumable 40/90/120-second stages (default 250). Repeated maya_start calls resume the same tracked process.' }
        } @()))
    }
    if ($hasGui) {
        $items.Add((New-ToolDefinition 'maya_command' 'Execute Python inside the verified Maya GUI session and classify execution, Maya warnings, Python exceptions and explicit scene verification separately. A clean Python return is NOT proof that the intended scene change succeeded. Typical verification recipe: maya_start once, then small maya_command steps - inspect the scene (cm.ls(type=\"transform\"), cm.getAttr(...)), perform one change, inspect again, and assert the result in the same command: _teamworkai_result = twa.check("check name", actual_value, expected_value).done("summary") - chain .check(...) for several checks. Printing source code or file contents through Maya is diagnostics, NOT verification: every Maya task needs at least one twa.check on real scene state. Never resend an identical failed command immediately; after a successful Maya command or workspace change a retry is allowed.' @{
            code = @{ type = 'string'; description = 'Complete Python source. Capture diagnostics with print(). For explicit verification assign _teamworkai_result = twa.check("check name", actual_value, expected_value).done("summary") - chain .check(...) for several checks; optional arguments comparison ("equals", "numeric", "approx", "contains", "set_equals", "exists", "not_null") and tolerance. A manual dict {"verified": true/false, "checks": [{"name": ..., "passed": ..., "actual": ..., "expected": ...}]} is also accepted.' }
            timeout_sec = @{ type = 'integer'; minimum = 1; maximum = 900; description = 'Maximum seconds to wait for execution.' }
            purpose = @{ type = 'string'; description = 'Short human-readable purpose of this Maya operation.' }
            success_criteria = @{ type = 'string'; description = 'Concrete observable condition that should be true after this command.' }
        } @('code')))
    }
    if ($hasPy) {
        $items.Add((New-ToolDefinition 'maya_batch' 'Run an isolated one-shot Python diagnostic in Maya standalone. No GUI session is needed: call it directly like run_powershell, without maya_status or maya_start. engine mayapy uses mayapy.exe. engine mayabatch is disabled and returns MAYA_BATCH_ENGINE_DISABLED. This is not the live GUI scene. Requires the matching result JSON, zero Python/Maya errors and a verified exit state; exit code 0 alone is not success.' @{
            code = @{ type = 'string'; description = 'Python source to execute. Your code runs inside an already-initialized Maya session managed by the runner: do NOT call maya.standalone.initialize(), maya.standalone.uninitialize() or maya.standalone.quit() yourself - those calls terminate or corrupt the session and mark the whole run as failed even if your prints already succeeded. Assert results in one line: _teamworkai_result = twa.check("check name", actual_value, expected_value).done("summary").' }
            timeout_sec = @{ type = 'integer'; minimum = 120; maximum = 21600; description = 'Process timeout in seconds. Minimum enforced at 120: a request below 120 is clamped and reported via TIMEOUT_REQUESTED/TIMEOUT_EFFECTIVE/TIMEOUT_NOTE in the result.' }
            engine = @{ type = 'string'; description = 'Standalone engine: mayapy only.' }
            installation = @{ type = 'string'; description = 'Optional installation name. Omit to auto-select the newest detected installation that provides the requested engine executable.' }
            purpose = @{ type = 'string'; description = 'Short reason for this standalone Maya test.' }
            success_criteria = @{ type = 'string'; description = 'Concrete expected condition to verify in the returned structured checks. Use _teamworkai_result = twa.check(name, actual, expected).done() for one-line verification; optional comparison (equals, numeric, approx, contains, set_equals, exists, not_null) and tolerance are supported.' }
        } @('code')))
        $items.Add((New-ToolDefinition 'maya_verify' 'Runner-owned scene verification, the only way to get MAYA_VERIFICATION=PASSED with RUNNER_VERIFICATION_SOURCE=RUNNER. The runner generates the verifier script itself (maya.standalone + write guard), opens the scene file you name, executes your checks and writes a runner artifact JSON carrying the request id and job token. PASSED is emitted only when that artifact is valid and every check passes; without a valid artifact you get MODEL_ASSERTION_PASSED. Standalone like maya_batch: no GUI session is needed.' @{
            scene_path = @{ type = 'string'; description = 'Scene file path relative to the active workspace (.ma or .mb). The runner opens this exact file before your code runs; absolute paths, missing files and paths outside the workspace are rejected.' }
            code = @{ type = 'string'; description = 'Python checks executed after the runner opened the scene. Assert results in one line: _teamworkai_result = twa.check("check name", actual_value, expected_value).done("summary"). Do NOT call maya.standalone.initialize(), uninitialize() or quit(), and do NOT open or replace the scene - the runner already opened the requested one.' }
            timeout_sec = @{ type = 'integer'; minimum = 120; maximum = 21600; description = 'Process timeout in seconds; same floor and clamping as maya_batch.' }
            purpose = @{ type = 'string'; description = 'Short reason for this runner-owned verification.' }
            success_criteria = @{ type = 'string'; description = 'Concrete expected condition that must hold in the verified scene.' }
        } @('scene_path','code')))
    }
    $items.Add((New-ToolDefinition 'maya_close' 'Quit the Maya GUI session owned by this model run and free its RAM. Call it before your final answer when you started Maya in this run; the dispatcher also closes abandoned sessions at model end as a safety net.' @{
    } @()))
    return $items.ToArray()
}

function Get-TeamWorkAIMayaSystemPromptLines {
    param([switch]$Compact)
    if ($Compact) {
        return @(
            'Maya tools are enabled in DEV, AUDIT and ACT. Profile changes workspace file-write policy only; it does not restrict Maya GUI, mayapy, mayabatch, PowerShell, CMD or other application execution.',
            'Maya GUI startup is resumable, not an instant process call: maya_start launches at most one owned process and blocks to cumulative checkpoints 40s, 130s and 250s. If it returns MAYA_STARTUP_IN_PROGRESS, call maya_status at most once, then call maya_start again with the same installation to resume the same PID. The dispatcher exact-repeat guard is bypassed for these two stateful probes; the Maya state machine enforces one PID, three checkpoints and a 250s limit. A process-launch failure is retained as FAILED until maya_close clears it, so repeats cannot spawn new processes. Do not treat IN_PROGRESS as failure and do not launch another Maya.',
            'Maya protocol: maya_batch is standalone and can be called directly. For GUI, call maya_status then maya_start and require MAYA_PYTHON_PORT_HANDSHAKE=PASSED. If a fatal Python wrapper exception occurs or the 250s startup budget expires, inspect the log, call maya_close to clear the failed attempt, then continue mayapy and source investigation; never infer that Maya is absent from a handshake error.',
            'MAYA HYGIENE: before your final answer, if you started a Maya GUI session this run and tools are still available, call maya_close first and wait for its result, then write the report. If tools were disabled by the runner, do not attempt maya_close - the dispatcher closes your session at model end.',
            'Maya process environment is defined exclusively by the runner library (currently MAYA_DISABLE_CIP and MAYA_DISABLE_CER). Never invent, set or rely on other MAYA_* environment variables such as MAYA_APP_NAME or MAYA_APP_DIR: they do not exist in this pipeline, cannot isolate or sandbox Maya, and every installed version shares the standard user Documents maya folders.',
            'Verify scene results through Maya API queries and structured twa.check(...).done(...) checks. maya_batch runs an isolated scene and does not share the live GUI scene. Distinguish process exit, warnings, exceptions and verification.',
            'LIBRARY ANCHORS in SESSION MEMORY map import aliases run-wide with file:line provenance (import-derived; verify before relying); this project executes modules into one shared global namespace, so a file without imports inherits entry-file aliases. On TypeError/AttributeError with a Maya alias, get the real signature in maya_batch via print(alias.Class.method.__doc__)/dir() before retrying or switching OpenMaya 1.0/2.0; inspect.signature fails on Maya C extensions.',
            'There is NO system Python: every Python probe runs in maya_batch (mayapy); never call python/python.exe/py via start_process or run_cmd. If the task names a library no project file imports, no anchor exists - use the full module name directly and probe signatures via maya_batch doc/dir() before calling.',
            'MAYA BATCH STANDALONE: the runner initializes Maya before your maya_batch code and cleans up after it. Do NOT call maya.standalone.initialize(), maya.standalone.uninitialize() or maya.standalone.quit() in batch code; those calls can corrupt or terminate the isolated session even if your prints already succeeded.',
            'Maya scene structure must be changed through Maya commands/API, never by text replacement. .mb is never read as text. .ma may be read only as non-authoritative SCENE_TEXT_FALLBACK. Authoritative scene state comes from maya_batch for a file on disk and maya_command for the live GUI. To save a scene file in DEV/AUDIT write it under tmp/ via Maya (cmds.file rename+save or exportAll, type="mayaAscii"); a bare save of an untitled scene is refused only to avoid a modal Save dialog - retry with a tmp/ name instead of treating it as a DEV prohibition.',
            'PROTECTED MAYA NODES: Maya protects a set of built-in nodes (default cameras and their shapes, default sets, managers, global/render state, information nodes, and others). The exact set depends on the Maya version and loaded plugins, so do not assume a fixed list. When Maya returns "# Error: Non-deletable node ''<name>'' cannot be deleted.", treat it as a normal, expected limit - NOT as a failure of your task. Accept it, do NOT retry the same delete for that node, and continue. A scene is "clean" when no user-created junk remains, not when only default nodes remain. Safe cleanup: delete only the nodes YOU created (track their names when you create them). If you must delete a list, wrap each deletion in try/except. Never bulk-delete cmds.ls() or cmds.ls(type=''transform'') - that will hit protected nodes and waste rounds.',
            'NODE HYGIENE: before creating a node, check cmds.objExists(name); use unique names; keep the list of names you created this session and delete only from that list.',
            'SCENE HYGIENE (MANDATORY): Before ANY create, if cmds.objExists("exactName"): reuse it; do NOT create a second copy. Keep created=[] of names you created in THIS session only; append after each successful create. Delete ONLY names from that list, one at a time, in try/except. Never cmds.delete(cmds.ls()) or cmds.delete(cmds.ls(type="transform")). Non-deletable node errors are expected limits, not task failure. Prefer fixed task names (mySphere, myLocator); if Maya auto-suffixes, use the returned name and stick to it. Prefer one logical step per maya_command after a failure instead of repacking the entire task.',
            'SAVE RECIPE (DEV): never cmds.file(save=True) alone on untitled. Use: cmds.file(rename="tmp/maya_test_scene.ma"); cmds.file(save=True, type="mayaAscii", force=True) OR cmds.file("tmp/maya_test_scene.ma", exportAll=True, type="mayaAscii", force=True). Do not put absolute D:\ or C:\ paths in Maya code.',
            'TWA.CHECK: for float vectors use comparison="approx" (or compare components). Do not equals-compare [1.0,2.0,3.0] to [1,2,3]. Flatten rotation lists before equals/approx checks.'
        )
    }
    return @(
        'MAYA GUI TOOL ORDER IS MANDATORY: before the first GUI command call maya_status. If no owned session exists, call maya_start. maya_start is a RESUMABLE START-OR-ATTACH operation: its first invocation starts exactly one GUI process and blocks until the 40-second checkpoint; if it returns MAYA_STARTUP_IN_PROGRESS, call maya_status at most once for an observation, then call maya_start again with the same installation to block through the cumulative 130-second checkpoint; repeat once more to reach 250 seconds. The generic dispatcher repeat guard is BYPASSED for maya_start and maya_status because these calls are stateful lifecycle operations; the Maya library enforces one PID and the total 250-second budget. The internal 500 ms checks do not call the model or consume dispatcher tool calls. Never launch a second Maya process while an owned startup is pending. Do not hammer maya_status: use it only at stage boundaries, then resume with maya_start. MAYA_STARTUP_IN_PROGRESS is not a failure. Only a fatal Python exception, process exit, identity mismatch, foreign port owner or expiration of the total startup budget is a failure. On a fatal failure inspect the exact log and call maya_close to clear the failed attempt before intentionally retrying. maya_batch is exempt: it is standalone and may be the first Maya call. If GUI startup fails, do NOT conclude Maya is missing: preserve the traceback, independently run maya_batch for mayapy and continue source investigation. GUI failure does not invalidate mayapy; mayapy success does not prove GUI readiness. Renderer initialization or a TCP listener proves that an executable was launched, not that Python handshake passed. Report Maya as missing only when installation discovery probed configured and standard roots and found no relevant executable. maya_start returns READY only after a real Python handshake.',
        'Maya execution protocol: the runner verifies process PID, executable path, loopback port owner and an actual Python command execution inside Maya. TeamWorkAI injects active workspace root and py/ into Maya sys.path and disables Python bytecode writes. Literal absolute paths in Maya code are allowed only inside the active workspace or configured Maya installation; external project mirrors, user Documents/Desktop and UNC paths are rejected before execution. maya_command responses are classified: SUCCESS means Python returned without exception only; SUCCESS_WITH_WARNINGS means Python returned but Maya/Python warnings were captured; TOOL_ERROR with MAYA_PYTHON_EXCEPTION means a Python traceback occurred; MAYA_REPORTED_ERROR means Maya printed an error even if Python did not raise; timeout/connection errors mean execution or session state is uncertain. Never describe a Maya operation as successful solely because a command was sent or the port was open. Verify the intended scene state using Maya API queries and assert in ONE line: _teamworkai_result = twa.check("check name", actual_value, expected_value).done("summary") - chain .check(...) for several checks; optional arguments comparison (equals, numeric, approx with tolerance, contains, set_equals, exists or not_null). A manual dict {"verified": True or False, "checks": [{"name": "...", "passed": True or False, "actual": ..., "expected": ...}], "summary": "..."} is also accepted. Every check must provide name, passed, actual and expected. MAYA_VERIFICATION=MODEL_ASSERTION_PASSED is emitted when verified=true and all structured checks explicitly pass; it reflects model-asserted checks only (RUNNER_VERIFICATION_SOURCE=MODEL, RUNNER_VERIFICATION_STATE=PENDING), and the runner re-validates every check itself before any runner-owned confirmation. If verification is failed or not asserted, say so explicitly.',
        'Maya executable discovery is centralized: do not use shutil.which, PATH-only checks or custom mayapy.exe lookup code. Use maya_batch for structured standalone tests; TeamWorkAI resolves mayapy.exe from $MayaBin and adds the configured Maya bin folder to the PATH inherited by supervised child processes. If the tool reports MAYA_CAPABILITY_NOT_FOUND, use its exact probe paths as evidence instead of inventing another lookup.',
        'Maya startup is stateful across tool calls: the same pending PID, port and startup log are retained between staged maya_start calls. Internal 500 ms process/port polling occurs entirely inside one blocking tool call and does not create model requests. maya_start and maya_status are explicitly exempt from the generic dispatcher exact-repeat guard: repeated calls inspect/resume the same tracked process rather than launching another one. The Maya startup manager enforces one PID per model port, the cumulative 40/130/250-second checkpoints, a 250-second total budget and identity-verified cleanup. After MAYA_STARTUP_IN_PROGRESS, call maya_status at most once for inspection, then maya_start to block until the next checkpoint; do not hammer status in a tight loop. Transient port/connection/handshake timeouts remain pending; NameError, SyntaxError, IndentationError, deterministic wrapper exceptions, process exit and port identity violations are terminal. maya_close and end-of-model cleanup clear pending startup states and identity-verified child processes.',
        'Use one small Maya operation per command. On an exception, inspect the full traceback and change the diagnostic code; do not resend the same failed Python source immediately - but after any successful Maya command, a successful workspace mutation or a successful process tool run, an earlier failed diagnostic may legitimately be retried unchanged. A timed-out Maya command may still be running: call maya_status and require a fresh Python handshake before sending more code. Do not delete all transforms or reset the scene unless explicitly authorized. Distinguish Maya GUI, mayapy and mayabatch: use maya_command through the verified GUI commandPort for active scenes, selection, UI and plugin interaction; use maya_batch for isolated standalone Python checks (engine "mayapy" by default; engine mayabatch is disabled; call maya_batch with engine mayapy); raw start_process remains for arbitrary executables and hand-written custom batch jobs - inspect exit code, stdout and stderr there and pass identity_fragment for mayapy.exe/mayabatch.exe. mayapy standalone does not share the live GUI scene. In DEV/AUDIT keep all test outputs under tmp/ and never inspect external project mirrors or user folders. Treat plugin load, licensing, UI, Python, scene and commandPort failures as separate outcomes. When Maya work is finished, call maya_close; the runner also closes its owned session automatically when configured.',
        'MAYA HYGIENE (MANDATORY): before you write your final answer, if you started a Maya GUI session in this run and tools are still available, call maya_close FIRST and wait for its result, then write the report. Closing your own session when your work is done is normal hygiene - do not leave Maya open for the dispatcher. If tools were already disabled by the runner (stagnation or finalization retry), do NOT attempt maya_close: the dispatcher closes your session automatically at model end. maya_close touches only your own port session; never kill Maya by PID or process name.',
        'Maya process environment is defined exclusively by the runner library (currently MAYA_DISABLE_CIP and MAYA_DISABLE_CER). Never invent, set or rely on other MAYA_* environment variables such as MAYA_APP_NAME or MAYA_APP_DIR: they do not exist in this pipeline, cannot isolate or sandbox Maya, and every installed version shares the standard user Documents maya folders.',
        'Never mass-kill Maya by process name (Get-Process -Name maya | Stop-Process, taskkill /IM maya.exe) and never kill a specific Maya PID (Stop-Process -Id, taskkill /PID, Process.Kill). A target PID may belong to another model session or to the user (for example a live Maya GUI); killing it destroys other models'' sessions and untracked work. Close only your own session with maya_close; the dispatcher cleans up untracked processes at model end. Read-only inspection (Get-Process, maya_status) is allowed; report a stuck process instead of killing it.',
        'Project code may use BOTH OpenMaya API 1.0 (import maya.OpenMaya) and API 2.0 (import maya.api.OpenMaya), sometimes in the same file under aliases differing by one letter (om vs aom). The same logical operation often has a different name or signature in the two versions: API 1.0 getters frequently take an output-object argument, API 2.0 getters return the object directly. SESSION MEMORY carries LIBRARY ANCHORS: import-derived alias facts with file:line provenance, collected by the dispatcher from every read. They are RUN-WIDE: this project executes modules into one shared global namespace, so an alias used in a file with no imports is bound by an earlier import in an entry file. Absence of an anchor line for the file you are reading does NOT mean the alias is unknown - check the whole anchor block, especially entry-file lines and *from star-import edges. Anchors describe import lines, not verified runtime state; an alias can be rebound later in a file. If an OpenMaya call fails with TypeError (wrong argument count or type, for example an MObject & output argument) or AttributeError (method not found), do NOT guess the signature and do NOT blindly switch to the other API: read the anchor, then obtain the actual signature in maya_batch with print(alias.Class.method.__doc__) and dir(alias.Class) - inspect.signature does not work on Maya C-extension methods, __doc__ carries the overload signatures. Retry with the confirmed signature; consider the other API version only when the anchor or source shows the project actually uses it. Help routes: maya.cmds flags via cmds.help("commandName"); OpenMaya via __doc__/dir(); stdlib and third-party Python libraries via pydoc/inspect executed in maya_batch; project modules via list_symbols/read_symbol (no interpreter). UNKNOWN ALIAS: if code uses an alias absent from LIBRARY ANCHORS, do not guess - find its binding with search_files for import...as and from...import, starting from entry files; once the import line is read, the dispatcher anchors it automatically; then classify it and get help by the routes above; probe an external library in maya_batch: import lib; print(lib.__file__, getattr(lib, "__version__", "?")); print(dir(lib)). If the probe raises ImportError, the library is not available in mayapy - report NOT TESTED, never invent the API.',
        'PYTHON RUNTIME: this machine has NO system Python; python.exe and py do not exist and must never be invoked through start_process, run_cmd or run_powershell. The only Python interpreter is Maya mayapy; library and signature probes go through maya_batch, which runs guarded mayapy with verified results. TASK-REQUIRED LIBRARIES (WRITING FROM SCRATCH): if the task itself names a library to use (for example "verify through OpenMaya 1.0 and 2.0", "use numpy", "test with maya.cmds") and no project file you have read imports it, there will be no LIBRARY ANCHOR for that library - anchors come from reading project source files, not from the task text. Use the full module name directly in your code (import maya.OpenMaya, import maya.api.OpenMaya, import numpy, etc.). If you are unsure about a class or method signature, probe it in maya_batch before calling it: import the module, print(getattr(module, "version", "?")), print(dir(module.Class)) and print(getattr(module.Class.method, ''__doc__'', None)) to get the actual signature. Do not guess API signatures; do not assume an anchor exists for a library that only appears in the task description.',
        'For scene verification, prefer cmds over OpenMaya unless the task explicitly requires API calls. The cmds module IS the Maya Python API and its results count as verified evidence: cmds.objExists(name) for existence, cmds.nodeType(nameShape) for node type, cmds.ls(type="locator") to list all nodes of a given type, cmds.ls("name", long=True) for DAG paths. Only fall back to OpenMaya when cmds cannot express the check; consult LIBRARY ANCHORS and probe the actual signature in maya_batch (doc/dir()) before trying the other API version. If the check still fails for a non-trivial reason, do NOT fall back to text parsing of a .ma export; follow the SCENE FILES POLICY line below, or declare the check NOT TESTED.',
        'SCENE FILES POLICY (2.7.6): .ma files are Maya scene scripts, NOT program source. Authoritative scene state MUST be verified through Maya tools (maya_command for the live GUI scene, maya_batch for scene files on disk). Raw .ma text is now allowed as a NON-AUTHORITATIVE fallback through read_file/search_files ONLY to confirm that a node name or simple string exists in the saved file (for example pSphere1, transform, shape). read_file on a .ma returns the raw text prefixed with SCENE_TEXT_FALLBACK. Do NOT execute MEL from this text, do NOT calculate transforms from it, and do NOT use it to replace Maya API verification. .mb remains binary and is never read as text. If Maya tools are unavailable, report the scene as uninspectable rather than parsing .ma as a program. To inspect a scene file on disk use maya_batch (no GUI session required): open it isolated with cmds.file("scenes/example.ma", open=True, force=True, prompt=False, ignoreVersion=True, loadReferenceDepth="none", executeScriptNodes=False), then verify with cmds.objExists(name), cmds.nodeType(name), cmds.ls(type=...), for example _teamworkai_result = twa.check("object exists", cmds.objExists(name), True).done("scene file inspection"). For the live GUI scene query directly with maya_command. Opening or replacing the live GUI scene (cmds.file open/new) is blocked in the GUI session - load scene files in maya_batch instead; for a fresh empty scene call maya_close and then maya_start. SAVING SCENE FILES: in DEV/AUDIT a scene file may be written only under tmp/, and only by Maya itself - cmds.file(rename="tmp/scene.ma", type="mayaAscii") followed by cmds.file(save=True, force=True), or in one call cmds.file("tmp/scene.ma", exportAll=True, type="mayaAscii", force=True); ACT may save anywhere in its workspace. A bare cmds.file(save=True) on an untitled scene is refused because it would open a modal Save dialog - that refusal is dialog protection, not a tmp/ restriction; retry with the rename+save recipe instead of reporting it as a DEV prohibition. write_file/edit_file never author .ma text: scene files are produced only by Maya commands. If no Maya tool can run, report the scene as uninspectable; never substitute text parsing.',
        'MAYA WRITE GUARD AUTO-RENAME: when the Maya write guard renames an existing save target (for example tmp/scene.ma -> tmp/scene_1.ma), the OUTPUT of maya_command/maya_batch will contain MAYA_WRITE_GUARD_AUTO_RENAMED=True, REQUESTED_SCENE_PATH=<original> and FINAL_SCENE_PATH=<actually used>. FINAL_SCENE_PATH is authoritative: verify the scene at the FINAL_SCENE_PATH, never at the originally requested path, otherwise you will get a false FAIL for a file that was intentionally not overwritten.',
        'MAYA CODE PATH POLICY: do not place absolute Windows paths (D:\... , C:\...) or UNC paths (\\server\share) anywhere in Maya Python code, including comments and docstrings. The runner path guard inspects the whole source text and will reject the call even if the path only appears in a comment. Use project-relative paths inside the active workspace; reference external locations only through installation discovery, never by literal absolute path.',
        'MAYA BATCH STANDALONE: the runner initializes Maya before your maya_batch code and cleans up after it. Do NOT call maya.standalone.initialize(), maya.standalone.uninitialize() or maya.standalone.quit() in batch code; those calls can corrupt or terminate the isolated session even if your prints already succeeded.',
        'PROTECTED MAYA NODES: Maya protects a set of built-in nodes (default cameras and their shapes, default sets, managers, global/render state, information nodes, and others). The exact set depends on the Maya version and loaded plugins, so do not assume a fixed list. When Maya returns "# Error: Non-deletable node ''<name>'' cannot be deleted.", treat it as a normal, expected limit - NOT as a failure of your task. Accept it, do NOT retry the same delete for that node, and continue. A scene is "clean" when no user-created junk remains, not when only default nodes remain. Safe cleanup: delete only the nodes YOU created (track their names when you create them). If you must delete a list, wrap each deletion in try/except. Never bulk-delete cmds.ls() or cmds.ls(type=''transform'') - that will hit protected nodes and waste rounds.',
        'NODE HYGIENE: before creating a node, check cmds.objExists(name); use unique names; keep the list of names you created this session and delete only from that list.',
        'SCENE HYGIENE (MANDATORY): Before ANY create, if cmds.objExists("exactName"): reuse it; do NOT create a second copy. Keep created=[] of names you created in THIS session only; append after each successful create. Delete ONLY names from that list, one at a time, in try/except. Never cmds.delete(cmds.ls()) or cmds.delete(cmds.ls(type="transform")). Non-deletable node errors are expected limits, not task failure. Prefer fixed task names (mySphere, myLocator); if Maya auto-suffixes, use the returned name and stick to it. Prefer one logical step per maya_command after a failure instead of repacking the entire task.',
        'SAVE RECIPE (DEV): never cmds.file(save=True) alone on untitled. Use: cmds.file(rename="tmp/maya_test_scene.ma"); cmds.file(save=True, type="mayaAscii", force=True) OR cmds.file("tmp/maya_test_scene.ma", exportAll=True, type="mayaAscii", force=True). Do not put absolute D:\ or C:\ paths in Maya code.',
        'TWA.CHECK: for float vectors use comparison="approx" (or compare components). Do not equals-compare [1.0,2.0,3.0] to [1,2,3]. Flatten rotation lists before equals/approx checks.'
    )
}

function Get-TeamWorkAIMayaActionDescription {
    param([string]$Name, [object]$Arguments)
    switch ($Name) {
        'maya_start' { return 'Модель запускает отдельную сессию Maya для диагностики.' }
        'maya_status' { return 'Модель проверяет состояние своей сессии Maya.' }
        'maya_batch' {
            $purpose = [string](Get-ObjectValue -Object $Arguments -Name 'purpose' -Default '')
            if ($purpose) { return ('Модель запускает изолированную Maya-проверку через mayapy: ' + $purpose) }
            return 'Модель запускает автономную Python-проверку в Maya standalone через mayapy.exe.'
        }
        'maya_verify' {
            $purpose = [string](Get-ObjectValue -Object $Arguments -Name 'purpose' -Default '')
            $scenePath = [string](Get-ObjectValue -Object $Arguments -Name 'scene_path' -Default '')
            if ($purpose) { return ('Модель запускает runner-верификацию сцены ' + $scenePath + ': ' + $purpose) }
            return ('Модель запускает runner-верификацию сцены ' + $scenePath + '.')
        }
        'maya_command' {
            $purpose = [string](Get-ObjectValue -Object $Arguments -Name 'purpose' -Default '')
            if ($purpose) { return ('Модель выполняет в Maya проверку: ' + $purpose) }
            return 'Модель выполняет Python-команду в проверенной сессии Maya.'
        }
        'maya_close' { return 'Модель закрывает свою сессию Maya.' }
        default { return $null }
    }
}

function Get-TeamWorkAIMayaDisplayDetails {
    param([string]$Name, [object]$Arguments)
    switch ($Name) {
        'maya_start' { return ('installation={0}; startup_timeout_sec={1}; port={2}' -f (Get-ToolArgValue $Arguments 'installation' 'auto-GUI-capable'), (Get-ToolArgValue $Arguments 'startup_timeout_sec' $MayaStartupTimeoutSec), $script:ActiveMayaPort) }
        'maya_status' { return ('installation={0}; port={1}' -f (Get-ToolArgValue $Arguments 'installation' 'active'), $script:ActiveMayaPort) }
        'maya_command' {
            $code = [string](Get-ToolArgValue $Arguments 'code' '')
            return ('python_chars={0}; timeout_sec={1}; port={2}' -f $code.Length, (Get-ToolArgValue $Arguments 'timeout_sec' $MayaCommandTimeoutSec), $script:ActiveMayaPort)
        }
        'maya_batch' {
            $code = [string](Get-ToolArgValue $Arguments 'code' '')
            $engine = [string](Get-ToolArgValue $Arguments 'engine' 'mayapy')
            return ('python_chars={0}; timeout_sec={1}; engine={2}' -f $code.Length, (Get-ToolArgValue $Arguments 'timeout_sec' $MayaCommandTimeoutSec), $engine)
        }
        'maya_verify' {
            $code = [string](Get-ToolArgValue $Arguments 'code' '')
            $scenePath = [string](Get-ToolArgValue $Arguments 'scene_path' '')
            return ('scene_path={0}; python_chars={1}; timeout_sec={2}; engine=mayapy' -f $scenePath, $code.Length, (Get-ToolArgValue $Arguments 'timeout_sec' $MayaCommandTimeoutSec))
        }
        'maya_close' { return ('port={0}' -f $script:ActiveMayaPort) }
        default { return '' }
    }
}

function Get-TeamWorkAIMayaToolLogArguments {
    param([string]$Name, [object]$Arguments)
    switch ($Name) {
        'maya_command' {
            $code = [string](Get-ObjectValue -Object $Arguments -Name 'code' -Default '')
            return @{ code_sha256 = (Get-HashText -Text $code); code_chars = $code.Length; purpose = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'purpose' -Default ''))); success_criteria = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'success_criteria' -Default ''))) }
        }
        'maya_batch' {
            $code = [string](Get-ObjectValue -Object $Arguments -Name 'code' -Default '')
            return @{ code_sha256 = (Get-HashText -Text $code); code_chars = $code.Length; mode = 'maya_standalone'; engine = [string](Get-ObjectValue -Object $Arguments -Name 'engine' 'mayapy'); timeout_sec = (Get-ObjectValue -Object $Arguments -Name 'timeout_sec' $MayaCommandTimeoutSec); purpose = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'purpose' -Default ''))); success_criteria = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'success_criteria' -Default ''))) }
        }
        'maya_verify' {
            $code = [string](Get-ObjectValue -Object $Arguments -Name 'code' -Default '')
            return @{ code_sha256 = (Get-HashText -Text $code); code_chars = $code.Length; mode = 'maya_verify_runner'; engine = 'mayapy'; scene_path = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'scene_path' -Default ''))); timeout_sec = (Get-ObjectValue -Object $Arguments -Name 'timeout_sec' $MayaCommandTimeoutSec); purpose = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'purpose' -Default ''))); success_criteria = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'success_criteria' -Default ''))) }
        }
        default { return $null }
    }
}

function Get-TeamWorkAIMayaPathPrefix {
    if (@($MayaInstallations).Count -gt 0) {
        $bin = [string]$MayaInstallations[0].Bin
        if (-not [string]::IsNullOrWhiteSpace($bin) -and (Test-Path -LiteralPath $bin -PathType Container)) { return $bin }
    }
    return ''
}

# ============================================================================
# Maya verification hint
# ============================================================================

function Get-MayaVerificationHint {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Workspace,

        [string]$TaskText = '',

        [string]$ToolLogPath = ''
    )

    $root = $Workspace

    if ($script:CanonicalRoot) {
        $canonicalRules = Join-Path ([string]$script:CanonicalRoot) '.clinerules'

        if (Test-Path -LiteralPath $canonicalRules -PathType Container) {
            $root = [string]$script:CanonicalRoot
        }
    }

    $rulesDir = Join-Path $root '.clinerules'
    $doc30 = Join-Path $rulesDir '30-maya-verification.md'

    if (-not (Test-Path -LiteralPath $doc30 -PathType Leaf)) {
        return ''
    }

    # Op. 11e плана: хинт печатается только если файл правил видим по конфигурации
    # (verdict visible), а не только по Test-Path. Если ядро ещё не подключено -
    # прежнее поведение по Test-Path.
    $doc30Visible = $true
    $verdictCmd = Get-Command -Name 'Get-TeamWorkAIRuleVerdict' -CommandType Function -ErrorAction SilentlyContinue
    if ($null -ne $verdictCmd) {
        $doc30Visible = ((Get-TeamWorkAIRuleVerdict -FullPath $doc30) -eq 'visible')
    }
    if (-not $doc30Visible) {
        return ''
    }

    # Only hint for GUI / scene verification tasks.
    if ($TaskText -notmatch '(?i)\bGUI\b|shelf|window|viewport|mouseClicks|scriptJob|maya\.exe|mayabatch.*exit|commandPort|scene verification|scene node|attribute|buildMeMainWindow|MAYA_VERIFICATION|HEAD_MSG') {
        return ''
    }

    $logContent = ''

    if (-not [string]::IsNullOrWhiteSpace($ToolLogPath)) {
        if (Test-Path -LiteralPath $ToolLogPath -PathType Leaf) {
            try {
                $logContent = Get-Content -LiteralPath $ToolLogPath -Raw -Encoding UTF8
            }
            catch {
                $logContent = ''
            }
        }
    }

    # If the model already read the verification contract, do not repeat.
    if ($logContent -match '30-maya-verification\.md') {
        return ''
    }

    $sb = [System.Text.StringBuilder]::new()

    [void]$sb.AppendLine('MAYA VERIFICATION HINT (injected by TeamWorkAI.Maya)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('The task involves Maya GUI or scene verification.')
    [void]$sb.AppendLine('Before proceeding with maya_command or maya_batch calls that claim UI behavior verification, read:')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('.clinerules/30-maya-verification.md')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Key rules:')
    [void]$sb.AppendLine('- A mayabatch exit code of 0 is NOT proof of UI correctness.')
    [void]$sb.AppendLine('- For UI tasks, produce tmp/MAYA_VERIFICATION.json with structured fields.')
    [void]$sb.AppendLine('- Do NOT substitute mayabatch for maya.exe when GUI behavior matters.')
    [void]$sb.AppendLine('- Do NOT substitute mayapy for maya.exe when GUI behavior matters.')
    [void]$sb.AppendLine('- Use maya_command for live GUI scene inspection.')
    [void]$sb.AppendLine('- Use maya_batch for isolated standalone checks.')
    [void]$sb.AppendLine('- Assert verification with twa.check(...).done(...) or a structured JSON artifact.')

    if ($TaskText -match '(?i)whichIsActually|whichIsActual|kiss|\.bm|executePythonCodeInMemory|PyRun_SimpleString|marshal|DLL executes Python|encrypted Python') {
        if ($logContent -notmatch '10-whichisactually-and-dll\.md') {
            # Op. 11e плана: подсказка печатается только при вердикте visible.
            $dllDocVisible = $true
            $dllDocPath = Join-Path $rulesDir '10-whichisactually-and-dll.md'
            if ($null -ne (Get-Command -Name 'Get-TeamWorkAIRuleVerdict' -CommandType Function -ErrorAction SilentlyContinue)) {
                $dllDocVisible = ((Get-TeamWorkAIRuleVerdict -FullPath $dllDocPath) -eq 'visible')
            }
            if ($dllDocVisible) {
                [void]$sb.AppendLine('')
                [void]$sb.AppendLine('The task also mentions dynamic Python through the DLL boundary.')
                [void]$sb.AppendLine('Also read:')
                [void]$sb.AppendLine('')
                [void]$sb.AppendLine('.clinerules/10-whichisactually-and-dll.md')
            }
        }
    }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Workspace: $Workspace")
    # Op. 11e плана: корень правил не печатается, если .clinerules скрыт конфигурацией.
    $ruleRootVisible = $true
    if ($null -ne (Get-Command -Name 'Get-TeamWorkAIRuleVerdict' -CommandType Function -ErrorAction SilentlyContinue)) {
        $ruleRootVisible = ((Get-TeamWorkAIRuleVerdict -FullPath $rulesDir) -eq 'visible')
    }
    if ($ruleRootVisible) {
        [void]$sb.AppendLine("Rule root: $root")
    }

    return $sb.ToString().TrimEnd()
}

function Resolve-TeamWorkAIMayaExecutable {
    param([string]$Executable)
    $leaf = [IO.Path]::GetFileName($Executable)
    $property = switch -Regex ($leaf) {
        '^(?i:maya)\.exe$' { 'MayaExe'; break }
        '^(?i:mayapy)\.exe$' { 'MayaPyExe'; break }
        '^(?i:mayabatch)\.exe$' { 'MayaBatchExe'; break }
        default { $null }
    }
    if (-not $property) { return $null }
    foreach ($installation in @($MayaInstallations)) {
        $candidate = [string](Get-ObjectValue -Object $installation -Name $property -Default '')
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return [IO.Path]::GetFullPath($candidate)
        }
    }
    $probes = @()
    foreach ($installation in @($MayaInstallations)) {
        $candidate = Join-Path ([string]$installation.Bin) $leaf
        $probes += ('{0}: exists={1}' -f $candidate, (Test-Path -LiteralPath $candidate -PathType Leaf))
    }
    $detail = if ($probes.Count -gt 0) { $probes -join '; ' } else { 'no installation detected under Program Files\Autodesk or configured $MayaBin' }
    throw ("MAYA_CAPABILITY_NOT_FOUND: '{0}' is not available in detected installations. Probed: {1}" -f $leaf, $detail)
}

function Invoke-TeamWorkAIMayaRawProcess {
    param(
        [string]$ResolvedExecutable,
        [string]$Arguments,
        [string]$WorkingDirectory,
        [int]$TimeoutSec,
        [string]$IdentityFragment
    )
    Assert-MayaCommandPathPolicy -Code $Arguments
    $resolvedExe = [IO.Path]::GetFullPath($ResolvedExecutable)
    $leaf = [IO.Path]::GetFileName($resolvedExe)
    if ([string]::IsNullOrWhiteSpace($IdentityFragment)) {
        foreach ($identityToken in @($Arguments -split '\s+')) {
            $cleanToken = $identityToken.Trim('"').Trim("'")
            if ($cleanToken -match '(?i)\.(?:py|mel)$' -and $cleanToken.Length -gt 4) { $IdentityFragment = $cleanToken; break }
        }
        if ([string]::IsNullOrWhiteSpace($IdentityFragment)) {
            $guidToken = [regex]::Match($Arguments, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}')
            if ($guidToken.Success) { $IdentityFragment = $guidToken.Value }
        }
    }
    if ([string]::IsNullOrWhiteSpace($IdentityFragment)) {
        throw ("MAYA_BATCH_IDENTITY_FRAGMENT_REQUIRED: pass identity_fragment with a unique string that appears in the child command line (the temporary script path or a unique job token included in arguments), so a timed-out {0} child can be identified exactly before any termination." -f $leaf)
    }
    if ($Arguments.IndexOf($IdentityFragment, [StringComparison]::Ordinal) -lt 0 -and $IdentityFragment -ine $resolvedExe -and $IdentityFragment -ine $leaf) {
        throw ("MAYA_BATCH_IDENTITY_FRAGMENT_NOT_IN_ARGUMENTS: identity_fragment '{0}' does not appear in arguments; it must match the literal child command line so timeout cleanup can verify the exact process before terminating it." -f $IdentityFragment)
    }
    $mayaRawEnv = @{ 'MAYA_DISABLE_CIP' = '1'; 'MAYA_DISABLE_CER' = '1' }
    $job = Invoke-SupervisedProcess -Executable $resolvedExe -Arguments $Arguments -WorkingDirectory $WorkingDirectory -TimeoutSec $TimeoutSec -IdentityFragment $IdentityFragment -PrependPath (Split-Path -Path $resolvedExe -Parent) -EnvironmentUpdates $mayaRawEnv
    $combined = $job.StdOut + "`n" + $job.StdErr
    $traceback = [regex]::Match($combined, '(?m)^Traceback \(most recent call last\):')
    $reportedError = [regex]::Match($combined, '(?im)^\s*(?:(?:#|//)\s*)?Error(?:\s*:|\b).*$')
    if ($job.State -ne 'EXIT=0') {
        $kind = if ($job.State -like 'TIMEOUT*' -or $job.State -like 'PROCESS_TREE_CLEANUP_INCOMPLETE*' -or $job.State -eq 'KILL_FAILED') { 'MAYA_BATCH_PROCESS_TIMEOUT_OR_STILL_RUNNING' } else { 'MAYA_BATCH_PROCESS_FAILED' }
        throw ("{0}: executable={1}; state={2}; exit_code={3}; pid={4}; job_id={5}. The process did not finish with exit code 0. No scene success is claimed.`n=== STDOUT ===`n{6}`n=== STDERR ===`n{7}" -f $kind, $leaf, $job.State, $job.ExitCode, $job.Pid, $job.JobId, $job.StdOut, $job.StdErr)
    }
    if ($traceback.Success) {
        throw ("MAYA_BATCH_PYTHON_EXCEPTION: executable={0}; process exited with code 0 but stdout/stderr contains a Python traceback. No scene success is claimed.`n=== STDOUT ===`n{1}`n=== STDERR ===`n{2}" -f $leaf, $job.StdOut, $job.StdErr)
    }
    if ($reportedError.Success) {
        throw ("MAYA_BATCH_REPORTED_ERROR: executable={0}; exit_code=0, but Maya output contains an explicit error line: {1}`n=== STDOUT ===`n{2}`n=== STDERR ===`n{3}" -f $leaf, $reportedError.Value.Trim(), $job.StdOut, $job.StdErr)
    }
    $warnings = [regex]::Matches($combined, '(?im)^\s*(?:(?:#|//)\s*)?Warning\s*:.*$')
    $status = if ($warnings.Count -gt 0) { 'EXIT_CODE_ZERO_WITH_WARNINGS' } else { 'EXIT_CODE_ZERO' }
    return ("MAYA_BATCH_EXECUTION={0}`nMAYA_VERIFICATION=NOT_ASSERTED`nEXECUTABLE={1}`nPID={2}`nJOB_ID={3}`nEXIT_CODE=0`nWARNING_COUNT={4}`nIMPORTANT=The process exited normally; this alone does not prove that the expected scene or output was created. Verify the actual file or scene separately.`n=== STDOUT ===`n{5}`n=== STDERR ===`n{6}" -f $status, $leaf, $job.Pid, $job.JobId, $warnings.Count, $job.StdOut, $job.StdErr)
}

function Invoke-TeamWorkAIMayaTool {
    param([string]$Name, [object]$Arguments)
    switch ($Name) {
        'maya_status' { return Invoke-MayaStatusTool $Arguments }
        'maya_start' { return Invoke-MayaStartTool $Arguments }
        'maya_command' { return Invoke-MayaCommandTool $Arguments }
        'maya_batch' { return Invoke-MayaBatchTool $Arguments }
        'maya_verify' { return Invoke-MayaVerifyTool $Arguments }
        'maya_close' { return Invoke-MayaCloseTool $Arguments }
        default { throw "Unknown Maya tool: $Name" }
    }
}

function Get-TeamWorkAIMayaResultDescription {
    param([string]$Name, [string]$Text)
    if ($Text -like 'TOOL_REJECTED_MAYA_REPEAT*') { return '[ГАРД ДИСПЕТЧЕРА - не отказ Maya] Диспетчер заблокировал повтор той же Maya-команды: предыдущий запуск завершился ошибкой или провалил проверку. Это ограничение диспетчера, а не решение Maya. Выходы: (1) изменить диагностический код или аргументы и вызвать инструмент снова; (2) maya_status для оценки текущего состояния; (3) maya_close, затем maya_start для чистого перезапуска; (4) maya_batch для автономной проверки через mayapy.' }
    if ($Text -like 'TOOL_REJECTED*') { return '[ГАРД ДИСПЕТЧЕРА - не отказ Maya] Диспетчер остановил повторный вызов этого инструмента Maya. Это ограничение диспетчера, а не решение Maya. Выходы: (1) maya_status для оценки состояния; (2) maya_close, затем maya_start для чистого перезапуска; (3) maya_batch для автономной проверки через mayapy; (4) если доказательств достаточно - перейти к финальному ответу.' }
    if ($Name -eq 'maya_status' -and $Text -match 'MAYA_SESSION=NOT_STARTED') { return 'У этой модели пока нет собственной сессии Maya. Следующий шаг - запустить Maya через maya_start. Если maya_start уже отклонялся или повторялся без результата - не повторяйте его одинаковым: сначала maya_status, затем maya_close и осознанный повтор либо maya_batch.' }
    if ($Name -eq 'maya_status' -and $Text -match 'MAYA_SESSION=PORT_OPEN_BUT_PYTHON_UNRESPONSIVE') { return 'Порт Maya открыт, но Maya не выполнила проверочную Python-команду. Сессия не считается готовой.' }
    if ($Name -eq 'maya_status' -and $Text -match 'MAYA_SESSION=NOT_VERIFIED') { return 'Диспетчер не подтвердил соответствие процесса Maya и владельца локального порта. Команды в эту сессию не отправляются.' }
    if ($Text -match '^TOOL_ERROR:\s*MAYA_EXTERNAL_PATH_BLOCKED|^TOOL_ERROR:\s*MAYA_NETWORK_PATH_BLOCKED') { return 'Диспетчер не отправил код в Maya: он ссылался на внешний путь вне активной копии проекта. Используй относительный путь активного workspace.' }
    if ($Text -match '^TOOL_ERROR:\s*MAYA_PORT_HANDSHAKE_FAILED') { return 'Maya открыла порт, но не выполнила Python-handshake. Диспетчер передал журнал запуска; это не доказывает отсутствие Maya.' }
    if ($Text -match '^TOOL_ERROR:\s*MAYA_BATCH_PROCESS_TIMEOUT_OR_STILL_RUNNING') { return 'mayapy/mayabatch не завершился в установленное время или его завершение не удалось подтвердить. Диспетчер передал stdout/stderr и не считает тест успешным.' }
    if ($Text -match '^TOOL_ERROR:\s*MAYA_BATCH_PROCESS_FAILED|^TOOL_ERROR:\s*MAYA_BATCH_REPORTED_ERROR|^TOOL_ERROR:\s*MAYA_BATCH_PYTHON_EXCEPTION') { return 'mayapy/mayabatch завершился с ошибкой или сообщил ошибку Maya. Код возврата и журналы переданы модели; успешная проверка не засчитана.' }
    if ($Name -eq 'maya_batch' -and $Text -match 'MAYA_COMMAND_EXECUTION=SUCCESS_WITH_WARNINGS') { return 'Автономная Maya-проверка через mayapy завершилась с предупреждениями. Проверь WARNINGS и структурированную верификацию.' }
    if ($Name -eq 'maya_batch' -and $Text -match 'MAYA_COMMAND_EXECUTION=SUCCESS') { return 'mayapy выполнил Python-код; проверь MAYA_VERIFICATION. Сам по себе exit code 0 не подтверждает целевой результат.' }
    if ($Name -eq 'maya_verify' -and $Text -match 'RUNNER_VERIFICATION_SOURCE=RUNNER' -and $Text -match '(?m)^RUNNER_VERIFICATION_STATE=PASSED\r?$') { return 'Runner-верификация прошла: артефакт раннера валиден (request/token/scene совпали) и все проверки сцены подтверждены. MAYA_VERIFICATION=PASSED с источником RUNNER.' }
    if ($Name -eq 'maya_verify' -and $Text -match 'MAYA_COMMAND_EXECUTION=SUCCESS') { return 'mayapy выполнил код проверок после открытия сцены раннером, но runner-артефакт не подтвердил PASSED: MAYA_VERIFICATION остаётся MODEL_ASSERTION_PASSED. Проверь структурированные checks.' }
    if ($Name -eq 'maya_command' -and $Text -match 'MAYA_COMMAND_EXECUTION=SUCCESS_WITH_WARNINGS') {
        $verification = if ($Text -match '(?m)^MAYA_VERIFICATION=(?:MODEL_ASSERTION_)?PASSED\r?$') { 'Проверка результата прошла.' } elseif ($Text -match '(?m)^MAYA_VERIFICATION=FAILED\r?$') { 'Проверка результата не прошла.' } else { 'Результат сцены ещё не подтверждён.' }
        return ('Maya выполнила Python-код с предупреждениями. {0} Предупреждения переданы модели для анализа.' -f $verification)
    }
    if ($Name -eq 'maya_command' -and $Text -match 'MAYA_COMMAND_EXECUTION=SUCCESS') {
        if ($Text -match '(?m)^MAYA_VERIFICATION=(?:MODEL_ASSERTION_)?PASSED\r?$') { return 'Maya выполнила команду без Python-ошибки; модель представила явные проверки сцены, и они отмечены как пройденные.' }
        if ($Text -match '(?m)^MAYA_VERIFICATION=FAILED\r?$') { return 'Maya выполнила Python-код, но явная проверка состояния сцены вернула FAILED. Это не считается успешным результатом.' }
        return 'Maya выполнила Python-код без исключения, но целевой результат сцены не подтверждён. Нужна отдельная проверка через Maya API.'
    }
    if ($Text -match 'TOOL_ERROR: MAYA_PYTHON_EXCEPTION') { return 'Maya вернула Python-исключение. Диспетчер сохранил traceback и заблокировал неизменённый повтор команды.' }
    if ($Text -match 'TOOL_ERROR: MAYA_REPORTED_ERROR') { return 'Maya напечатала сообщение об ошибке. Команда не засчитана как успешная; вывод передан модели.' }
    if ($Text -match 'TOOL_ERROR: MAYA_COMMAND_TIMEOUT') { return 'Maya не вернула подтверждение вовремя. Команда могла выполниться частично или полностью; сначала проверь состояние сессии.' }
    if ($Text -match 'TOOL_ERROR: MAYA_CONNECT_TIMEOUT|TOOL_ERROR: MAYA_CONNECT') { return 'Не удалось подключиться к локальному порту Maya. Команда не считается выполненной.' }
    if ($Text -match '^TOOL_ERROR:') {
    if ($Text -match 'MAYA_INSTALLATION_UNKNOWN|MAYA_CAPABILITY_NOT_FOUND|MAYA_GUI_NOT_INSTALLED') { return 'Диспетчер не нашёл указанную установку Maya. В сообщении перечислены доступные имена; аргумент installation можно опустить.' }
    if ($Text -match 'MAYA_STARTUP_RUNNER_EXCEPTION') { return 'Внутренняя ошибка раннера при запуске Maya. Попытка помечена FAILED, отслеживаемый процесс закрыт.' }
    if ($Text -match 'MAYA_STARTUP_TIMEOUT|MAYA_STARTUP_PREVIOUS_ATTEMPT_FAILED') { return 'Бюджет запуска Maya исчерпан или предыдущая попытка FAILED. Нужен maya_close, затем осознанный повтор.' }
    if ($Text -match 'MAYA_STARTUP_PROCESS_EXITED|MAYA_STARTUP_IDENTITY_MISMATCH|MAYA_STARTUP_PORT_OWNER') { return 'Процесс Maya завершился либо владелец порта не подтверждён. Диспетчер закрыл отслеживаемый процесс.' }
    if ($Text -match 'MAYA_SESSION_NOT_STARTED|MAYA_HANDSHAKE_REQUIRED|MAYA_SESSION_UNRESPONSIVE') { return 'Сессия GUI не готова: команда НЕ отправлялась в Maya. Требуется maya_start и handshake.' }
    if ($Text -match 'MAYA_PORT_IN_USE_UNVERIFIED') { return '[ГАРД ДИСПЕТЧЕРА - не отказ Maya] Локальный порт занят непроверенным процессом, поэтому команды в него не отправлялись. Это ограничение диспетчера, а не решение Maya. Выходы: (1) maya_close, затем maya_start для чистого перезапуска; (2) maya_status для просмотра состояния сессии и владельца порта; (3) если порт занят чужим процессом - сменить порт или остановить чужой процесс; (4) maya_batch для автономной проверки через mayapy.' }
    return ('Инструмент Maya {0} завершился ошибкой; модели передано диагностическое сообщение.' -f $Name)
    }
    if ($Text -match '(?m)^MAYA_STARTUP_IN_PROGRESS') { return 'Maya ещё запускается: тот же процесс и порт. Это НЕ отказ. Следующий шаг - maya_start для ожидания следующего чекпойнта.' }
    if ($Text -match '(?m)^MAYA_SESSION=STARTUP_FAILED') { return 'Попытка запуска Maya помечена FAILED. Нужен maya_close перед новой попыткой.' }
    if ($Text -match '(?m)^MAYA_SESSION=CLOSED') { return 'Сессия Maya закрыта; процесс и порт освобождены.' }
    if ($Text -match '(?m)^MAYA_SESSION=NOT_STARTED') { return 'У этой модели пока нет собственной сессии Maya. Следующий шаг - запустить Maya через maya_start. Если maya_start уже отклонялся или повторялся без результата - не повторяйте его одинаковым: сначала maya_status, затем maya_close и осознанный повтор либо maya_batch.' }
    if ($Text -match '(?m)^MAYA_SESSION=(READY|ALREADY_READY)' -and $Text -match 'MAYA_PYTHON_PORT_HANDSHAKE=PASSED') { return 'Maya запущена, владелец порта проверен, Python-handshake реально прошёл.' }
    return ('Инструмент Maya {0} завершился; проверь переданный результат, статус выполнения и подтверждение целевого состояния.' -f $Name)
}
