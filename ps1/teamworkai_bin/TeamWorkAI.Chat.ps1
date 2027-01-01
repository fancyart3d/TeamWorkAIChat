#requires -Version 5.1
# Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root

<#
.SYNOPSIS
    Local browser chat for TeamWorkAI.
.DESCRIPTION
    - Reads the active run's live_transcript.txt (viewer).
    - Writes USER messages to user_chat.txt AND chat_inbox.jsonl.
    - Reads chat_delivery.jsonl and chat_run_state.json from the bridge.
    - TEAMWORKAI-CHAT-HIST1: archives finished sessions to
      chat\chat_prior_sessions.log (Runtime Root v2) and keeps the whole conversation
      visible across session switches and page reloads.
    - TEAMWORKAI-CHAT-PORT2: /api/version probe; an outdated chat process on
      the same port is replaced automatically; the browser window is always
      (re)opened; port conflicts are reported clearly.
    - TEAMWORKAI-CHAT-CFG2: $Root / $EntryPoint prefills survive switching to
      a run without chat_session.json (served cached and read-only) and F5.
    - TEAMWORKAI-CHAT-SEND2: every USER send echoes the destination inbox path
      to the console and the page; the page warns when the runner looks silent
      for an awaiting session.
    - Loopback only, session token, Origin check.
#>

[CmdletBinding()]
param(
    [string]$TranscriptPath = '',
    [string]$WorkspaceRoot = '',
    [ValidateRange(1, 65535)]
    [int]$Port = 8090,
    [string]$Prefix = '',
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'

$script:ChatVersion = '3.6.0'
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:MaxFirstReadBytes = 10485760
$script:MaxDeltaBytes = 8388608
# TWAI-CHAT-PRIORCAP1: предел строк архива для свежего клиента (F5).
# TWAI-CHAT-PRIORCAP2: стартовое значение; реальный лимит берётся из
# chat_rules_config.json (prior_lines, переключатель "Архив беседы" в окне
# настроек) через Get-ChatPriorLinesLimit перед каждым чтением архива.
$script:MaxPriorLines = 10000
$script:AliveSeconds = 30
$script:DiscoveryIntervalSeconds = 3
$script:MaxUserMessageChars = 20000
$script:MaxRequestBytes = 262144
$script:MaxViewFileBytes = 4194304
$script:MaxFinalBodyChars = 2097152
$script:SessionToken = [Guid]::NewGuid().ToString('N')

# ==================== CONSOLE TEE (TWAI-CHAT-TELEMETRY1) ======================
# План PLAN-Telemetry-in-Chat: телеметрия бат-файлов внутри чата. Чат-сервер и
# раннер (TeamWorkAI.ps1, см. Enable-TeamWorkAIConsoleTee) пишут свои
# консольные строки в общий лог <RuntimeRoot>\logs\console_live.log. Вкладки
# "Console Live" (весь лог) и "Диспетчер" (отфильтрованные строки) читают
# его через /api/telemetry?src=console|dispatcher (tail по байтовому
# смещению через Read-ChatTailDelta). Прокси Write-Host ниже
# перехватывает все консольные строки этого процесса: оригинальный cmdlet
# печатает как обычно, строка ДОПОЛНИТЕЛЬНО уходит в лог. Ошибки записи
# молча глотаются; лог не должен ломать работу чата ни при каких условиях.
$script:ConsoleTeePath = ''
$script:ConsoleTeeWorkspace = ''
$script:ConsoleTeeFailed = $false

function Get-ChatConsoleTeePath {
    # Путь к общему консольному логу; ленивая инициализация плюс кеш ПО
    # WORKSPACE: переключение workspace (TWAI-CHAT-WSPACE1) меняет
    # $script:State.WorkspaceRoot на лету - лог должен следовать за активным
    # root'ом, иначе вкладка "Диспетчер" читает лог старого workspace.
    # Ранний сбой (State ещё не создан) НЕ отключает tee навсегда: ключ кеша
    # отличается, следующая строка попробует снова.
    $teeWorkspaceNow = ''
    if ($null -ne $script:State -and -not [string]::IsNullOrWhiteSpace([string]$script:State.WorkspaceRoot)) {
        $teeWorkspaceNow = [string]$script:State.WorkspaceRoot
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$script:ConsoleTeePath) -and
        [string]::Equals([string]$script:ConsoleTeeWorkspace, $teeWorkspaceNow, [StringComparison]::OrdinalIgnoreCase)) { return [string]$script:ConsoleTeePath }
    if ($script:ConsoleTeeFailed -and [string]::Equals([string]$script:ConsoleTeeWorkspace, $teeWorkspaceNow, [StringComparison]::OrdinalIgnoreCase)) { return '' }
    try {
        $teeRuntime = Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $teeWorkspaceNow
        if ([string]::IsNullOrWhiteSpace([string]$teeRuntime)) { return '' }
        $teeLogsDir = Join-Path ([string]$teeRuntime) 'logs'
        if (-not (Test-Path -LiteralPath $teeLogsDir -PathType Container)) { [void][System.IO.Directory]::CreateDirectory($teeLogsDir) }
        $script:ConsoleTeePath = Join-Path $teeLogsDir 'console_live.log'
        $script:ConsoleTeeWorkspace = $teeWorkspaceNow
    }
    catch {
        if (-not [string]::IsNullOrWhiteSpace($teeWorkspaceNow)) { $script:ConsoleTeeFailed = $true }
        return ''
    }
    return [string]$script:ConsoleTeePath
}

function Write-ChatConsoleTee {
    # Одна строка в общий лог. Только AppendAllText - никаких Write-Host
    # внутри (иначе прокси уходит в рекурсию), ошибку молча глотаем.
    param([string]$Line)
    try {
        $teePath = Get-ChatConsoleTeePath
        if ([string]::IsNullOrWhiteSpace($teePath)) { return }
        $teeStamp = (Get-Date).ToString('HH:mm:ss')
        [System.IO.File]::AppendAllText($teePath, ('[' + $teeStamp + '] ' + $Line + "`r`n"), $script:Utf8NoBom)
    }
    catch { }
}

function Initialize-ChatConsoleTee {
    # Стартовая обрезка лога (>20 МБ -> последние ~2 МБ), чтобы файл не рос
    # бесконечно; клиент всё равно читает только хвост (256 КБ за опрос).
    try {
        $teePath = Get-ChatConsoleTeePath
        if ([string]::IsNullOrWhiteSpace($teePath) -or -not (Test-Path -LiteralPath $teePath -PathType Leaf)) { return }
        $teeInfo = Get-Item -LiteralPath $teePath -ErrorAction Stop
        if ($teeInfo.Length -le 20971520) { return }
        $teeKeep = 2097152
        $teeShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $teeStream = [System.IO.File]::Open($teePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $teeShare)
        try {
            [void]$teeStream.Seek(-$teeKeep, [System.IO.SeekOrigin]::End)
            $teeBuffer = New-Object byte[] ($teeKeep)
            $teeRead = 0
            while ($teeRead -lt $teeKeep) {
                $teeNow = $teeStream.Read($teeBuffer, $teeRead, $teeKeep - $teeRead)
                if ($teeNow -le 0) { break }
                $teeRead += $teeNow
            }
        }
        finally { $teeStream.Dispose() }
        $teeText = [System.Text.Encoding]::UTF8.GetString($teeBuffer, 0, $teeRead)
        $teeNewline = $teeText.IndexOf("`n")
        if ($teeNewline -ge 0) { $teeText = $teeText.Substring($teeNewline + 1) }
        [System.IO.File]::WriteAllText($teePath, $teeText, $script:Utf8NoBom)
    }
    catch { }
}

function Write-Host {
    # TWAI-CHAT-TELEMETRY1: прокси консоли чат-сервера. Сигнатура повторяет
    # Write-Host 5.1; вызов оригинального cmdlet по полному имени отключает
    # рекурсию. Строка в лог пишется целиком (без Foreground-цветов).
    param(
        [Parameter(Position = 0)][AllowNull()][AllowEmptyString()][System.Object]$Object,
        [switch]$NoNewline,
        [System.Object]$Separator = ' ',
        [System.Object]$ForegroundColor,
        [System.Object]$BackgroundColor
    )
    try {
        if (-not $NoNewline) {
            $teeLine = ''
            if ($null -ne $Object) {
                if ($Object -is [System.Array]) { $teeLine = (@($Object) -join ([string]$Separator)) }
                else { $teeLine = [string]$Object }
            }
            Write-ChatConsoleTee -Line $teeLine
        }
    }
    catch { }
    Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
}

# TEAMWORKAI-CHAT-RULES1: путь к файлу конфигурации правил загрузки вычисляется
# ниже, после разрешения WorkspaceRoot и миграции layout v2, через конструктор
# Get-TeamWorkAIChatStateRoot (Runtime Root v2, шаг S0b плана).

if ([string]::IsNullOrWhiteSpace($WorkspaceRoot)) {
    $binDirectory = $PSScriptRoot
    $ps1Directory = Split-Path -Parent $binDirectory
    $WorkspaceRoot = Split-Path -Parent $ps1Directory
}

try {
    $WorkspaceRoot = [System.IO.Path]::GetFullPath($WorkspaceRoot)
}
catch {
    throw ('Invalid WorkspaceRoot: {0}' -f $_.Exception.Message)
}

# ======================= RUNTIME ROOT v2 (TWAI-RUNTIME-ROOT1) =================
# PLAN-ChatSessionLifecycle, шаг S0b. Локальная копия конструкторов путей
# выполнения (чат - отдельный процесс, ядро не dot-source): <RuntimeRoot> =
# env TEAMWORKAI_RUNTIME_ROOT (валидированный) ИЛИ <WorkspaceRoot>\tmp\teamworkai.
# Схема v2: runs\ (дерево A), bridge\ (дерево B, maya_bridge.log), recycle\
# (корзина внутри namespace), chat\ (состояние чата), lib\, backups\.
function Get-TeamWorkAIRuntimeRoot {
    param([string]$WorkspaceRootPath = '')
    $envOverride = ''
    try { $envOverride = [string]$env:TEAMWORKAI_RUNTIME_ROOT } catch { $envOverride = '' }
    if (-not [string]::IsNullOrWhiteSpace($envOverride)) {
        $overrideAccepted = $false
        $fullOverride = ''
        try {
            # IsPathRooted проверяем по СЫРОМУ значению env (см. комментарий в ядре).
            $fullOverride = [System.IO.Path]::GetFullPath($envOverride).TrimEnd('\')
            if ([System.IO.Path]::IsPathRooted($envOverride)) {
                if (-not (Test-Path -LiteralPath $fullOverride -PathType Container)) {
                    try { New-Item -ItemType Directory -Path $fullOverride -Force | Out-Null } catch { }
                }
                if (Test-Path -LiteralPath $fullOverride -PathType Container) {
                    $overrideRejected = $false
                    $baseForCheck = $WorkspaceRootPath
                    if ([string]::IsNullOrWhiteSpace($baseForCheck)) { $baseForCheck = [string]$script:State.WorkspaceRoot }
                    if (-not [string]::IsNullOrWhiteSpace($baseForCheck)) {
                        try {
                            $baseFull = [System.IO.Path]::GetFullPath($baseForCheck).TrimEnd('\')
                            if ($fullOverride.Equals($baseFull, [StringComparison]::OrdinalIgnoreCase)) { $overrideRejected = $true }
                        } catch { }
                    }
                    try {
                        $scriptsFull = [System.IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
                        if (-not [string]::IsNullOrWhiteSpace($scriptsFull)) {
                            $twaiSep = [string][System.IO.Path]::DirectorySeparatorChar
                            if ($fullOverride.Equals($scriptsFull, [StringComparison]::OrdinalIgnoreCase) -or
                                $fullOverride.StartsWith($scriptsFull + $twaiSep, [StringComparison]::OrdinalIgnoreCase)) { $overrideRejected = $true }
                        }
                    } catch { }
                    if (-not $overrideRejected) { $overrideAccepted = $true }
                }
            }
        } catch { }
        if ($overrideAccepted) { return $fullOverride }
        Write-Warning ('TWAI-RUNTIME-ROOT1: TEAMWORKAI_RUNTIME_ROOT отклонён; используется дефолт: ' + $envOverride)
    }
    $base = $WorkspaceRootPath
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [string]$script:State.WorkspaceRoot }
    if ([string]::IsNullOrWhiteSpace($base)) { $base = (Get-Location).Path }
    return ([System.IO.Path]::GetFullPath((Join-Path $base 'tmp\teamworkai')).TrimEnd('\'))
}

function Get-TeamWorkAIRunsRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'runs').TrimEnd('\')) }
function Get-TeamWorkAIBridgeRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'bridge').TrimEnd('\')) }
function Get-TeamWorkAIRecycleRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'recycle').TrimEnd('\')) }
function Get-TeamWorkAIChatStateRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'chat').TrimEnd('\')) }

function Invoke-ChatRuntimeLayoutMigration {
    # TWAI-RUNTIME-MIGRATE1: идемпотентная миграция layout v1 -> v2 на старте
    # чата ДО первого чтения/записи. layout.json {schema:2} - коммит-метка.
    # Ошибки отдельных ходов не фатальны; ходы "уже перемещено" - успех.
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRootPath,
        [string]$ActiveRunId = ''
    )
    try {
        $runtimeRoot = Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath
        if ([string]::IsNullOrWhiteSpace($runtimeRoot)) { return $false }
        $layoutPath = Join-Path $runtimeRoot 'layout.json'
        if (Test-Path -LiteralPath $layoutPath -PathType Leaf) {
            try {
                $layoutData = [System.IO.File]::ReadAllText($layoutPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($null -ne $layoutData -and $null -ne $layoutData.PSObject.Properties['schema'] -and [int]$layoutData.schema -ge 2) { return $false }
            } catch { }
        }
        if (-not (Test-Path -LiteralPath $runtimeRoot -PathType Container)) {
            New-Item -ItemType Directory -Path $runtimeRoot -Force | Out-Null
        }
        Write-Host ('[RUNTIME-MIGRATE] layout v1 -> v2 (chat): {0}' -f $runtimeRoot)
        $reservedNames = @('runs', 'bridge', 'recycle', 'chat', 'lib', 'backups')
        foreach ($subName in @('bridge', 'recycle', 'chat')) {
            $subPath = Join-Path $runtimeRoot $subName
            if (-not (Test-Path -LiteralPath $subPath -PathType Container)) { New-Item -ItemType Directory -Path $subPath -Force | Out-Null }
        }
        $runIdPattern = '^(TASKWAIT-)?\d{8}-\d{6}-\d{3}-[0-9a-fA-F]{6}$'
        $movedBridgeCount = 0
        foreach ($childDir in (Get-ChildItem -LiteralPath $runtimeRoot -Directory -ErrorAction SilentlyContinue)) {
            $childName = [string]$childDir.Name
            if ($reservedNames -contains $childName.ToLowerInvariant()) { continue }
            if ($childName -notmatch $runIdPattern) { continue }
            if (-not [string]::IsNullOrWhiteSpace($ActiveRunId) -and $childName -ieq $ActiveRunId) { continue }
            $bridgeDest = Join-Path (Join-Path $runtimeRoot 'bridge') $childName
            if (Test-Path -LiteralPath $bridgeDest) { $movedBridgeCount++; continue }
            try { Move-Item -LiteralPath $childDir.FullName -Destination $bridgeDest -ErrorAction Stop; $movedBridgeCount++ }
            catch { Write-Host ('[RUNTIME-MIGRATE] пропуск {0}: {1}' -f $childName, $_.Exception.Message) }
        }
        $movedRecycleCount = 0
        $legacyRecycleRoot = ''
        try {
            if ([string]::IsNullOrWhiteSpace([string]$env:TEAMWORKAI_RUNTIME_ROOT)) {
                $workspaceFull = [System.IO.Path]::GetFullPath($WorkspaceRootPath).TrimEnd('\')
                $legacyRecycleRoot = Join-Path (Join-Path $workspaceFull 'tmp') 'recycle'
            }
        } catch { }
        if (-not [string]::IsNullOrWhiteSpace($legacyRecycleRoot) -and (Test-Path -LiteralPath $legacyRecycleRoot -PathType Container)) {
            $recycleTargetDir = Join-Path $runtimeRoot 'recycle'
            foreach ($binItem in (Get-ChildItem -LiteralPath $legacyRecycleRoot -Force -ErrorAction SilentlyContinue)) {
                $binDest = Join-Path $recycleTargetDir ([string]$binItem.Name)
                if (Test-Path -LiteralPath $binDest) {
                    try { Remove-Item -LiteralPath $binItem.FullName -Recurse -Force -ErrorAction SilentlyContinue } catch { }
                    $movedRecycleCount++
                    continue
                }
                try { Move-Item -LiteralPath $binItem.FullName -Destination $binDest -ErrorAction Stop; $movedRecycleCount++ }
                catch { Write-Host ('[RUNTIME-MIGRATE] пропуск корзины {0}: {1}' -f $binItem.Name, $_.Exception.Message) }
            }
            try {
                if ((Get-ChildItem -LiteralPath $legacyRecycleRoot -Force -ErrorAction SilentlyContinue | Measure-Object).Count -eq 0) {
                    Remove-Item -LiteralPath $legacyRecycleRoot -Force -ErrorAction SilentlyContinue
                }
            } catch { }
        }
        $movedChatCount = 0
        $chatStateDir = Join-Path $runtimeRoot 'chat'
        foreach ($stateFileName in @('chat_rules_config.json', 'chat_models.json', 'chat_network_config.json', 'chat_prior_sessions.log', 'chat_prior_sessions.log.old')) {
            $stateSrc = Join-Path $runtimeRoot $stateFileName
            if (-not (Test-Path -LiteralPath $stateSrc -PathType Leaf)) { continue }
            $stateDest = Join-Path $chatStateDir $stateFileName
            if (Test-Path -LiteralPath $stateDest -PathType Leaf) {
                try { Remove-Item -LiteralPath $stateSrc -Force -ErrorAction SilentlyContinue } catch { }
                continue
            }
            try { Move-Item -LiteralPath $stateSrc -Destination $stateDest -ErrorAction Stop; $movedChatCount++ }
            catch { Write-Host ('[RUNTIME-MIGRATE] пропуск {0}: {1}' -f $stateFileName, $_.Exception.Message) }
        }
        try {
            $layoutRecord = [ordered]@{ schema = 2; migrated_utc = [DateTime]::UtcNow.ToString('o') }
            [System.IO.File]::WriteAllText($layoutPath, (ConvertTo-Json -InputObject $layoutRecord -Depth 3 -Compress), (New-Object System.Text.UTF8Encoding($false)))
        } catch { Write-Host ('[RUNTIME-MIGRATE] layout.json не записан: {0}' -f $_.Exception.Message) }
        Write-Host ('[RUNTIME-MIGRATE] миграция завершена: bridge={0}, recycle={1}, chat={2}' -f $movedBridgeCount, $movedRecycleCount, $movedChatCount)
        return $true
    }
    catch {
        Write-Host ('[RUNTIME-MIGRATE] миграция пропущена: {0}' -f $_.Exception.Message)
        return $false
    }
}


# ================== WORKSPACE POINTER (TWAI-CHAT-WSPACE1) ====================
# Шаг S4 плана PLAN-ChatSessionLifecycle: привязка чата к активному workspace.
# Раннер пишет <RuntimeRoot>\chat\chat_workspace.json {workspace_root, run_id,
# ts_utc} при старте и при override root; чат сверяет pointer при discovery.
function Get-ChatWorkspacePointer {
    param([string]$WorkspaceRootPath)
    try {
        $wspacePointerPath = Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath $WorkspaceRootPath) 'chat_workspace.json'
        if (-not (Test-Path -LiteralPath $wspacePointerPath -PathType Leaf)) { return $null }
        $wspaceRaw = [System.IO.File]::ReadAllText($wspacePointerPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($wspaceRaw)) { return $null }
        return ($wspaceRaw | ConvertFrom-Json)
    }
    catch { return $null }
}

function Invoke-ChatWorkspacePointerCheck {
    # S4.2: root в pointer изменился -> чат переключается на новый workspace
    # БЕЗ перезапуска процесса: миграция layout, пересчёт канонических путей,
    # сброс сессии и реестров; клиент получает workspaceChanged -> баннер.
    try {
        $wspacePointerData = Get-ChatWorkspacePointer -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
        if ($null -eq $wspacePointerData) { return }
        $wspacePointerRoot = ''
        $wspaceRootProp = $wspacePointerData.PSObject.Properties['workspace_root']
        if ($null -ne $wspaceRootProp) { $wspacePointerRoot = ([string]$wspaceRootProp.Value).Trim() }
        if ([string]::IsNullOrWhiteSpace($wspacePointerRoot)) { return }
        try { $wspacePointerRoot = [System.IO.Path]::GetFullPath($wspacePointerRoot).TrimEnd('\') } catch { return }
        if (-not (Test-Path -LiteralPath $wspacePointerRoot -PathType Container)) { return }
        $wspaceCurrentRoot = ''
        try { $wspaceCurrentRoot = [System.IO.Path]::GetFullPath([string]$script:State.WorkspaceRoot).TrimEnd('\') } catch { }
        if ([string]::Equals($wspacePointerRoot, $wspaceCurrentRoot, [StringComparison]::OrdinalIgnoreCase)) { return }
        Write-Host ('[CHAT] WSPACE: workspace переключён на {0} (pointer раннера).' -f $wspacePointerRoot)
        $script:State.WorkspaceRoot = $wspacePointerRoot
        Invoke-ChatRuntimeLayoutMigration -WorkspaceRootPath $wspacePointerRoot -ActiveRunId ''
        $script:RulesConfigPath = Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath $wspacePointerRoot) 'chat_rules_config.json'
        $script:State.PriorLogPath = Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath $wspacePointerRoot) 'chat_prior_sessions.log'
        $script:State.TranscriptPath = ''
        $script:State.RunDir = ''
        $script:State.RunId = ''
        $script:State.Model = ''
        $script:State.RunFinished = $false
        $script:State.LastSwitch = $null
        $script:State.LastSessionConfig = $null
        $script:State.RunState = $null
        $script:State.LastDiscoveryUtc = [DateTime]::MinValue
        try {
            $script:Ledger = @{
                Messages         = @{}
                Deletes          = @{}
                Deliveries       = @{}
                Sessions         = @{}
                SeenDeliveryKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            }
            Initialize-ChatLedger
        } catch { }
        try {
            $script:Investigations.Items = Read-ChatInvestigationsManifest
            $script:Investigations.Order = [System.Collections.Generic.List[string]]::new()
            foreach ($wspaceManifestKey in $script:Investigations.Items.Keys) { $script:Investigations.Order.Add([string]$wspaceManifestKey) }
        } catch { }
        $script:State.WorkspaceChangedUtc = [DateTime]::UtcNow
        $script:State.WorkspaceBanner = ('Чат переподключён к workspace {0} (по pointer раннера).' -f $wspacePointerRoot)
    }
    catch {
        Write-Host ('[CHAT] WSPACE: проверка pointer не выполнена: {0}' -f $_.Exception.Message)
    }
}

# TWAI-RUNTIME-MIGRATE1: миграция layout v1 -> v2 ДО первого чтения/записи
# путей выполнения (идемпотентно; уже мигрированный workspace пропускается).
Invoke-ChatRuntimeLayoutMigration -WorkspaceRootPath $WorkspaceRoot -ActiveRunId ''

# TEAMWORKAI-CHAT-RULES1 (Runtime Root v2): конфиг правил - в chat\.
$script:RulesConfigPath = Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath $WorkspaceRoot) 'chat_rules_config.json'

$script:PinnedTranscriptPath = ''
if (-not [string]::IsNullOrWhiteSpace($TranscriptPath)) {
    $script:PinnedTranscriptPath = [System.IO.Path]::GetFullPath($TranscriptPath)
}

$script:State = @{
    WorkspaceRoot           = $WorkspaceRoot
    TranscriptPath          = ''
    UserPath                = ''
    InboxPath               = ''
    RunInboxPath             = ''
    DeliveryPath            = ''
    RunStatePath            = ''
    RunDir                  = ''
    RunId                   = ''
    Model                   = ''
    TranscriptCreatedUtc    = $null
    UserCreatedUtc          = $null
    DeliveryCreatedUtc      = $null
    LastDiscoveryUtc        = [DateTime]::MinValue
    RunFinished             = $false
    LastActivityUtc         = $null
    RunState                = $null
    PriorLogPath            = ''
    PriorLogCreatedUtc      = $null
    LedgerOffset            = [long]0
    LedgerCreatedUtc        = $null
    LedgerDelta             = @()
    LastSwitch              = $null
    LastSessionConfig       = $null
    RulesConfig             = $null
    WorkspaceChangedUtc     = $null
    WorkspaceBanner         = ''
    # TWAI-TABDEDUP3: метка времени последнего заявления права на открытие
    # вкладки браузера этим процессом чата (старт + реальные открытия).
    # Раннер и второй экземпляр чата читают возраст через /api/version
    # (поле browser_opened_age_sec) - защита от дублей вкладок.
    BrowserOpenedUtc        = $null
}

# TWAI-CHAT-WSPACE1 (S4.3): ручной старт чата - баннер о расхождении root'ов,
# если активный прогон (по pointer раннера) работает в другом workspace.
try {
    $twaiStartupPointer = Get-ChatWorkspacePointer -WorkspaceRootPath $WorkspaceRoot
    if ($null -ne $twaiStartupPointer) {
        $twaiStartupPointerRoot = ''
        $twaiStartupRootProp = $twaiStartupPointer.PSObject.Properties['workspace_root']
        if ($null -ne $twaiStartupRootProp) { $twaiStartupPointerRoot = ([string]$twaiStartupRootProp.Value).Trim() }
        if (-not [string]::IsNullOrWhiteSpace($twaiStartupPointerRoot)) {
            $twaiStartupPointerRoot = [System.IO.Path]::GetFullPath($twaiStartupPointerRoot).TrimEnd('\')
            $twaiStartupChatRoot = [System.IO.Path]::GetFullPath($WorkspaceRoot).TrimEnd('\')
            if ((Test-Path -LiteralPath $twaiStartupPointerRoot -PathType Container) -and
                -not [string]::Equals($twaiStartupPointerRoot, $twaiStartupChatRoot, [StringComparison]::OrdinalIgnoreCase)) {
                $script:State.WorkspaceBanner = ('Внимание: активный прогон работает в workspace {0}, а этот чат открыт на {1}. Отправка может уходить мимо прогона.' -f $twaiStartupPointerRoot, $WorkspaceRoot)
                Write-Host ('[CHAT] WSPACE: расхождение root: pointer={0}, чат={1}' -f $twaiStartupPointerRoot, $WorkspaceRoot)
            }
        }
    }
}
catch { }
# TEAMWORKAI-CHAT-HIST1: журнал прошлых сессий (task-wait, завершённые прогоны).
# Наполняется в момент переключения чата на новый live_transcript.txt; клиент
# дочитывает его отдельно, поэтому история беседы переживает смену сессии и F5.
$script:PriorSnapshotted = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
# TWAI-RUNTIME-LAYOUT2 (схема v2): журнал бесед - в chat\.
$script:State.PriorLogPath = Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath $WorkspaceRoot) 'chat_prior_sessions.log'

function Get-NewestTranscriptPath {
    param([string]$Root)
    $roots = @(
        # TWAI-RUNTIME-ROOT1 (схема v2): runs-корень через конструктор;
        # legacy discovery корень <workspace>\runs сохранён (read-old).
        (Get-TeamWorkAIRunsRoot -WorkspaceRootPath $Root),
        (Join-Path $Root 'runs')
    )
    $bestPath = ''
    $bestWriteTime = [DateTime]::MinValue
    $bestCreationTime = [DateTime]::MinValue
    foreach ($candidateRoot in ($roots | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $candidateRoot -PathType Container)) { continue }
        try {
            $files = Get-ChildItem -LiteralPath $candidateRoot -Filter 'live_transcript.txt' -File -Recurse -ErrorAction SilentlyContinue
            foreach ($file in $files) {
                if ($file.LastWriteTimeUtc -gt $bestWriteTime -or
                    ($file.LastWriteTimeUtc -eq $bestWriteTime -and $file.CreationTimeUtc -gt $bestCreationTime)) {
                    $bestPath = $file.FullName
                    $bestWriteTime = $file.LastWriteTimeUtc
                    $bestCreationTime = $file.CreationTimeUtc
                }
            }
        }
        catch {
            Write-Verbose ('Transcript discovery skipped {0}: {1}' -f $candidateRoot, $_.Exception.Message)
        }
    }
    return $bestPath
}

function Get-ChatSessionLeafNames {
    # Имена сессии из пути транскрипта: <runs>\<runId>\<model>\live_transcript.txt.
    param([string]$TranscriptPath)
    $modelLeaf = ''
    $runLeaf = ''
    try {
        $modelLeaf = Split-Path -Leaf (Split-Path -Parent $TranscriptPath)
        $runLeaf = Split-Path -Leaf (Split-Path -Parent (Split-Path -Parent $TranscriptPath))
    }
    catch { }
    return @{ RunId = [string]$runLeaf; Model = [string]$modelLeaf }
}

function Read-ChatSnapshotFileLines {
    # Читает файл целиком; если больше MaxBytes - только хвост, выровненный по
    # началу строки. Последняя строка без перевода строки считается недописанной
    # и отбрасывается. Возвращает массив непустых строк.
    param([string]$Path, [long]$MaxBytes)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try {
        $fileInfo = Get-Item -LiteralPath $Path -ErrorAction Stop
        $fileSize = [long]$fileInfo.Length
        if ($fileSize -le 0L) { return @() }
        $start = [long]0
        $truncated = $false
        if ($fileSize -gt $MaxBytes) { $start = $fileSize - $MaxBytes; $truncated = $true }
        $take = $fileSize - $start
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        try {
            [void]$stream.Seek($start, [System.IO.SeekOrigin]::Begin)
            $buffer = New-Object byte[] ([int]$take)
            $totalRead = 0
            while ($totalRead -lt $take) {
                $readNow = $stream.Read($buffer, $totalRead, [int]($take - $totalRead))
                if ($readNow -le 0) { break }
                $totalRead += $readNow
            }
        }
        finally { $stream.Dispose() }
        $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $totalRead)
        if ($start -eq 0L -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
        if ($truncated) {
            $firstNewline = $text.IndexOf("`n")
            if ($firstNewline -lt 0) { return @() }
            $text = $text.Substring($firstNewline + 1)
        }
        if (-not $text.EndsWith("`n")) {
            $lastNewline = $text.LastIndexOf("`n")
            if ($lastNewline -lt 0) { return @() }
            $text = $text.Substring(0, $lastNewline + 1)
        }
        $list = [System.Collections.Generic.List[string]]::new()
        foreach ($line in ($text -split "`r?`n")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { $list.Add($line) }
        }
        return $list.ToArray()
    }
    catch { return @() }
}

function Get-ChatSnapshotStamp {
    param([string]$Line)
    if ($Line -match '^\[(\d{1,2}:\d{2}:\d{2})\]') { return $Matches[1] }
    return ''
}

function Merge-ChatSnapshotLines {
    # Сливает строки транскрипта и USER-журнала по метке [HH:mm:ss] (при равенстве
    # строка транскрипта идёт первой). Порядок внутри источников сохраняется.
    param([string[]]$TranscriptLines, [string[]]$UserLines)
    if ($null -eq $TranscriptLines) { $tLines = @() } else { $tLines = @($TranscriptLines) }
    if ($null -eq $UserLines) { $uLines = @() } else { $uLines = @($UserLines) }
    $merged = [System.Collections.Generic.List[string]]::new()
    $deferred = [System.Collections.Generic.List[string]]::new()
    $i = 0
    $j = 0
    while ($i -lt $tLines.Count -or $j -lt $uLines.Count) {
        $tTime = ''
        $uTime = ''
        if ($i -lt $tLines.Count) { $tTime = Get-ChatSnapshotStamp -Line $tLines[$i] }
        if ($j -lt $uLines.Count) { $uTime = Get-ChatSnapshotStamp -Line $uLines[$j] }
        if ($i -ge $tLines.Count) {
            if ($uTime -ne '') { $merged.Add($uLines[$j]) } else { $deferred.Add($uLines[$j]) }
            $j++
        }
        elseif ($j -ge $uLines.Count) {
            if ($tTime -ne '') { $merged.Add($tLines[$i]) } else { $deferred.Add($tLines[$i]) }
            $i++
        }
        elseif ($tTime -ne '' -and ($uTime -eq '' -or [string]::CompareOrdinal($tTime, $uTime) -le 0)) {
            $merged.Add($tLines[$i]); $i++
        }
        elseif ($uTime -ne '') {
            $merged.Add($uLines[$j]); $j++
        }
        else {
            $deferred.Add($tLines[$i]); $i++
        }
    }
    foreach ($line in $deferred) { $merged.Add($line) }
    return $merged.ToArray()
}

function Save-ChatPriorSessionSnapshot {
    # TEAMWORKAI-CHAT-HIST1: при переключении чата на новый live_transcript.txt
    # архивирует прошедшую сессию (транскрипт + USER-журнал, слитые по времени)
    # в chat\chat_prior_sessions.log и пишет границу сессий. Записи
    # chat_delivery.jsonl прошлой сессии копируются в каталог нового прогона,
    # чтобы после обновления страницы сообщение USER снова получало статус
    # "доставлено". Ошибка архивации не должна ломать опрос.
    param([string]$OldTranscriptPath, [string]$NewTranscriptPath)
    if ([string]::IsNullOrWhiteSpace($OldTranscriptPath) -or
        -not (Test-Path -LiteralPath $OldTranscriptPath -PathType Leaf)) { return }
    if ([string]::IsNullOrWhiteSpace($script:State.PriorLogPath)) { return }
    if ($script:PriorSnapshotted.Contains($OldTranscriptPath)) { return }
    try {
        $oldRunDir = Split-Path -Parent $OldTranscriptPath
        $oldUserPath = Join-Path $oldRunDir 'user_chat.txt'
        $oldDeliveryPath = Join-Path $oldRunDir 'chat_delivery.jsonl'
        $priorDir = Split-Path -Parent $script:State.PriorLogPath
        if (-not (Test-Path -LiteralPath $priorDir -PathType Container)) {
            [void][System.IO.Directory]::CreateDirectory($priorDir)
        }
        $rotated = $false
        if (Test-Path -LiteralPath $script:State.PriorLogPath -PathType Leaf) {
            $priorInfo = Get-Item -LiteralPath $script:State.PriorLogPath -ErrorAction Stop
            if ([long]$priorInfo.Length -gt 67108864) {
                try {
                    Move-Item -LiteralPath $script:State.PriorLogPath -Destination ($script:State.PriorLogPath + '.old') -Force
                    $rotated = $true
                }
                catch { }
            }
        }
        $transcriptLines = Read-ChatSnapshotFileLines -Path $OldTranscriptPath -MaxBytes $script:MaxFirstReadBytes
        $userLines = Read-ChatSnapshotFileLines -Path $oldUserPath -MaxBytes $script:MaxFirstReadBytes
        $mergedLines = Merge-ChatSnapshotLines -TranscriptLines $transcriptLines -UserLines $userLines
        $builder = New-Object System.Text.StringBuilder
        if ($rotated) {
            [void]$builder.Append('[' + (Get-Date -Format 'HH:mm:ss') + '] #SYSTEM Прежняя часть журнала беседы перемещена в chat_prior_sessions.log.old.' + "`n")
        }
        foreach ($line in $mergedLines) { [void]$builder.Append($line + "`n") }
        $newNames = Get-ChatSessionLeafNames -TranscriptPath $NewTranscriptPath
        $dividerLabel = '-- запуск ' + $newNames.RunId
        if (-not [string]::IsNullOrWhiteSpace($newNames.Model)) { $dividerLabel += ' - модель ' + $newNames.Model }
        $dividerLabel += ' --'
        [void]$builder.Append('[' + (Get-Date -Format 'HH:mm:ss') + '] #SYSTEM ' + $dividerLabel + "`n")
        $bytes = $script:Utf8NoBom.GetBytes($builder.ToString())
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.File]::Open($script:State.PriorLogPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $share)
        try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush() } finally { $fs.Dispose() }
        if (Test-Path -LiteralPath $oldDeliveryPath -PathType Leaf) {
            $newRunDir = Split-Path -Parent $NewTranscriptPath
            if (-not [string]::IsNullOrWhiteSpace($newRunDir)) {
                try {
                    $deliveryLines = Read-ChatSnapshotFileLines -Path $oldDeliveryPath -MaxBytes 262144
                    if ($deliveryLines.Count -gt 0) {
                        $deliveryBytes = $script:Utf8NoBom.GetBytes((($deliveryLines -join "`n")) + "`n")
                        $dfs = [System.IO.File]::Open((Join-Path $newRunDir 'chat_delivery.jsonl'), [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $share)
                        try { $dfs.Write($deliveryBytes, 0, $deliveryBytes.Length); $dfs.Flush() } finally { $dfs.Dispose() }
                    }
                }
                catch { }
            }
        }
        [void]$script:PriorSnapshotted.Add($OldTranscriptPath)
        Write-Host ('[CHAT] Прошлая сессия сохранена в журнал беседы: {0}' -f $OldTranscriptPath)
    }
    catch {
        Write-Host ('[CHAT] Архивация прошлой сессии пропущена: {0}' -f $_.Exception.Message)
    }
}

function Invoke-ChatInboxMigration {
    # TWAI-MIGRATE1: операция 4 плана PLAN-Chat-UserMessages-Inbox. Мост (оп. 5)
    # читает inbox уровня прогона, поэтому недоставленные легаси-записи, лежащие
    # только в модельном chat_inbox.jsonl, дозаписываются в State.RunInboxPath:
    # 1) task-wait -> новый прогон: все недоставленные с переписанными run_id/model;
    # 2) тот же прогон, смена модели A -> B: только current/auto с model=B,
    #    записи send_mode=all/model не трогаем (решение 3 плана).
    # Состояние доставки - из chat_delivery.jsonl старой и новой сессий.
    # Ошибка миграции не должна ломать переключение сессии.
    param(
        [string]$PreviousModel = '',
        [string]$PreviousRunId = '',
        [string]$PreviousInboxPath = '',
        [string]$PreviousDeliveryPath = ''
    )
    try {
        $runInboxPath = [string]$script:State.RunInboxPath
        if ([string]::IsNullOrWhiteSpace($runInboxPath)) { return }
        $newModel = [string]$script:State.Model
        $newRunId = [string]$script:State.RunId
        if ([string]::IsNullOrWhiteSpace($newModel) -or [string]::IsNullOrWhiteSpace($newRunId)) { return }

        $sourcePath = ''
        $rewriteTargets = $false
        if ((-not [string]::IsNullOrWhiteSpace($PreviousModel)) -and
            [string]::Equals($PreviousModel, 'task-wait', [StringComparison]::OrdinalIgnoreCase) -and
            (-not [string]::IsNullOrWhiteSpace($PreviousInboxPath))) {
            # Сессия ожидания задачи -> новый прогон: источник - её модельный inbox.
            $sourcePath = $PreviousInboxPath
            $rewriteTargets = $true
        }
        elseif ((-not [string]::IsNullOrWhiteSpace($PreviousModel)) -and
            [string]::Equals($PreviousRunId, $newRunId, [StringComparison]::Ordinal)) {
            # Тот же прогон, смена модели A -> B: источник - модельный inbox новой модели.
            $sourcePath = [string]$script:State.InboxPath
        }
        else {
            return
        }
        if ([string]::IsNullOrWhiteSpace($sourcePath)) { return }
        if ([string]::Equals($sourcePath, $runInboxPath, [StringComparison]::OrdinalIgnoreCase)) { return }
        if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) { return }

        # Идентификаторы уже доставленных записей (chat_delivery.jsonl обеих сессий).
        $deliveredIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($deliveryPath in @($PreviousDeliveryPath, [string]$script:State.DeliveryPath)) {
            if ([string]::IsNullOrWhiteSpace($deliveryPath)) { continue }
            if (-not (Test-Path -LiteralPath $deliveryPath -PathType Leaf)) { continue }
            foreach ($deliveryLine in (Read-ChatSnapshotFileLines -Path $deliveryPath -MaxBytes 262144)) {
                try { $deliveryEvent = ConvertFrom-Json -InputObject $deliveryLine -ErrorAction Stop }
                catch { continue }
                $deliveryIdProp = $deliveryEvent.PSObject.Properties['message_id']
                if ($null -eq $deliveryIdProp) { continue }
                $deliveryId = [string]$deliveryIdProp.Value
                if (-not [string]::IsNullOrWhiteSpace($deliveryId)) { [void]$deliveredIds.Add($deliveryId) }
            }
        }

        # Идентификаторы уже лежащие в inbox уровня прогона - защита от дублей.
        $existingIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        if (Test-Path -LiteralPath $runInboxPath -PathType Leaf) {
            foreach ($inboxLine in (Read-ChatSnapshotFileLines -Path $runInboxPath -MaxBytes 4194304)) {
                try { $inboxRecord = ConvertFrom-Json -InputObject $inboxLine -ErrorAction Stop }
                catch { continue }
                $inboxIdProp = $inboxRecord.PSObject.Properties['message_id']
                if ($null -eq $inboxIdProp) { continue }
                $inboxId = [string]$inboxIdProp.Value
                if (-not [string]::IsNullOrWhiteSpace($inboxId)) { [void]$existingIds.Add($inboxId) }
            }
        }

        $migrated = 0
        $builder = New-Object System.Text.StringBuilder
        foreach ($sourceLine in @(Read-ChatSnapshotFileLines -Path $sourcePath -MaxBytes 4194304)) {
            try { $record = ConvertFrom-Json -InputObject $sourceLine -ErrorAction Stop }
            catch { continue }
            $messageIdProp = $record.PSObject.Properties['message_id']
            $runIdProp = $record.PSObject.Properties['run_id']
            $modelProp = $record.PSObject.Properties['model']
            if ($null -eq $messageIdProp -or $null -eq $runIdProp -or $null -eq $modelProp) { continue }
            $messageId = [string]$messageIdProp.Value
            if ([string]::IsNullOrWhiteSpace($messageId)) { continue }
            if ($deliveredIds.Contains($messageId)) { continue }
            if ($existingIds.Contains($messageId)) { continue }
            $sendMode = 'auto'
            $sendModeProp = $record.PSObject.Properties['send_mode']
            if ($null -ne $sendModeProp -and -not [string]::IsNullOrWhiteSpace([string]$sendModeProp.Value)) {
                $sendMode = [string]$sendModeProp.Value
            }
            if (-not $rewriteTargets) {
                # Смена модели в одном прогоне: только current/auto с model=B.
                if ($sendMode -ne 'current' -and $sendMode -ne 'auto') { continue }
                if (-not [string]::Equals([string]$modelProp.Value, $newModel, [StringComparison]::OrdinalIgnoreCase)) { continue }
            }
            $runIdProp.Value = $newRunId
            $modelProp.Value = $newModel
            $json = ConvertTo-Json -InputObject $record -Depth 6 -Compress
            [void]$builder.Append($json + "`n")
            [void]$existingIds.Add($messageId)
            $migrated++
        }
        if ($migrated -le 0) { return }
        $bytes = $script:Utf8NoBom.GetBytes($builder.ToString())
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.File]::Open($runInboxPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $share)
        try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush() } finally { $fs.Dispose() }
        Write-Host ('[CHAT] MIGRATE1: перенесено недоставленных записей в inbox прогона: {0} -> {1}' -f $migrated, $runInboxPath)
    }
    catch {
        Write-Host ('[CHAT] MIGRATE1: миграция пропущена: {0}' -f $_.Exception.Message)
    }
}

function Set-ChatTranscriptPath {
    param([string]$Path)
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if ([string]::Equals($script:State.TranscriptPath, $fullPath, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    # TWAI-MIGRATE1: состояние прошлой сессии до пересчёта путей - его использует
    # Invoke-ChatInboxMigration (операция 4 плана PLAN-Chat-UserMessages-Inbox).
    $prevModel = [string]$script:State.Model
    $prevRunId = [string]$script:State.RunId
    $prevInboxPath = [string]$script:State.InboxPath
    $prevDeliveryPath = [string]$script:State.DeliveryPath
    $script:State.TranscriptPath = $fullPath
    $script:State.RunDir = Split-Path -Parent $fullPath
    $script:State.Model = Split-Path -Leaf $script:State.RunDir
    $script:State.RunId = Split-Path -Leaf (Split-Path -Parent $script:State.RunDir)
    $script:State.UserPath = Join-Path $script:State.RunDir 'user_chat.txt'
    $script:State.InboxPath = Join-Path $script:State.RunDir 'chat_inbox.jsonl'
    # TEAMWORKAI-CHAT-INBOX2: inbox уровня прогона (run-root) - общий для всех моделей.
    $script:State.RunInboxPath = Join-Path (Split-Path -Parent $script:State.RunDir) 'chat_inbox.jsonl'
    $script:State.DeliveryPath = Join-Path $script:State.RunDir 'chat_delivery.jsonl'
    $script:State.RunStatePath = Join-Path $script:State.RunDir 'chat_run_state.json'
    $script:State.TranscriptCreatedUtc = $null
    $script:State.UserCreatedUtc = $null
    $script:State.DeliveryCreatedUtc = $null
    $script:State.RunFinished = $false
    $script:State.LastActivityUtc = $null
    $script:State.RunState = $null
    Write-Host ('[CHAT] Active transcript: {0}' -f $fullPath)
    # TWAI-MIGRATE1: переносим недоставленные легаси-записи модельного inbox
    # в inbox уровня прогона, который читает мост (операция 4 плана).
    Invoke-ChatInboxMigration -PreviousModel $prevModel -PreviousRunId $prevRunId -PreviousInboxPath $prevInboxPath -PreviousDeliveryPath $prevDeliveryPath
    # TWAI-CHAT-LEDGER1: session-запись реестра (dir_a/dir_b/run_level_dir).
    # Дедупликация по ключу run_id|model: переживает перезапуск сервера.
    try {
        $ledgerSessionKey = ([string]$script:State.RunId) + '|' + ([string]$script:State.Model)
        if ((-not [string]::IsNullOrWhiteSpace([string]$script:State.RunId)) -and
            (-not $script:Ledger.Sessions.ContainsKey($ledgerSessionKey) -or [string]$script:Ledger.Sessions[$ledgerSessionKey].state -eq 'recycled')) {
            $ledgerSessionTs = [DateTime]::UtcNow.ToString('o')
            try { $ledgerSessionTs = (Get-Item -LiteralPath $fullPath -ErrorAction Stop).CreationTimeUtc.ToUniversalTime().ToString('o') } catch { }
            $ledgerSessionRecord = @{
                kind          = 'session'
                schema        = 1
                ts_utc        = $ledgerSessionTs
                run_id        = [string]$script:State.RunId
                model         = [string]$script:State.Model
                dir_a         = [string]$script:State.RunDir
                dir_b         = (Join-Path (Get-TeamWorkAIBridgeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) ([string]$script:State.RunId + '\' + [string]$script:State.Model))
                run_level_dir = [string](Split-Path -Parent $script:State.RunDir)
                state         = 'active'
            }
            Add-ChatLedgerRecord -Record $ledgerSessionRecord
            Update-ChatLedgerFromRecord -Record $ledgerSessionRecord
        }
    } catch { }
    # TWAI-CHAT-INVESTIGATION1: manifest расследований (dir_a/dir_b/run-level).
    try {
        Update-ChatInvestigationManifest -RunId ([string]$script:State.RunId) -Model ([string]$script:State.Model) `
            -DirA ([string]$script:State.RunDir) `
            -DirB (Join-Path (Get-TeamWorkAIBridgeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) ([string]$script:State.RunId + '\' + [string]$script:State.Model)) `
            -RunLevelDir ([string](Split-Path -Parent $script:State.RunDir)) `
            -State 'active'
    } catch { }
    return $true
}

function Update-ChatPaths {
    param([switch]$ForceDiscovery)
    $changed = $false
    if (-not [string]::IsNullOrWhiteSpace($script:PinnedTranscriptPath)) {
        if ([string]::Equals($script:State.TranscriptPath, $script:PinnedTranscriptPath, [StringComparison]::OrdinalIgnoreCase)) {
            return @{ Found = (Test-Path -LiteralPath $script:PinnedTranscriptPath -PathType Leaf); Changed = $false }
        }
        $changed = Set-ChatTranscriptPath -Path $script:PinnedTranscriptPath
        return @{ Found = (Test-Path -LiteralPath $script:PinnedTranscriptPath -PathType Leaf); Changed = $changed }
    }
    $now = [DateTime]::UtcNow
    $shouldDiscover = $ForceDiscovery -or (($now - $script:State.LastDiscoveryUtc).TotalSeconds -ge $script:DiscoveryIntervalSeconds)
    if ($shouldDiscover) {
        # TWAI-CHAT-WSPACE1: pointer раннера может переключить workspace
        # (override root из чата) - чат следует за прогоном без перезапуска.
        Invoke-ChatWorkspacePointerCheck
        $script:State.LastDiscoveryUtc = $now
        $foundPath = Get-NewestTranscriptPath -Root $script:State.WorkspaceRoot
        if (-not [string]::IsNullOrWhiteSpace($foundPath)) {
            $previousTranscriptPath = [string]$script:State.TranscriptPath
            $changed = Set-ChatTranscriptPath -Path $foundPath
            if ($changed -and -not [string]::IsNullOrWhiteSpace($previousTranscriptPath)) {
                # TEAMWORKAI-CHAT-HIST1: смена сессии - архивируем прошлую и
                # запоминаем её, чтобы отдать активному клиенту непоказанный
                # хвост прошлой сессии (carryLines) на ближайшем опросе.
                $script:State.LastSwitch = @{ OldTranscriptPath = $previousTranscriptPath }
                Save-ChatPriorSessionSnapshot -OldTranscriptPath $previousTranscriptPath -NewTranscriptPath $foundPath
            }
        }
    }
    $exists = (-not [string]::IsNullOrWhiteSpace($script:State.TranscriptPath)) -and
        (Test-Path -LiteralPath $script:State.TranscriptPath -PathType Leaf)
    return @{ Found = [bool]$exists; Changed = [bool]$changed }
}

function Read-ChatTailDelta {
    param(
        [string]$Path,
        [long]$Offset,
        [int]$MaxBytes,
        $PreviousCreatedUtc
    )
    $result = @{
        Lines = @(); NewOffset = [long]$Offset; Reset = $false; Exists = $false
        TruncatedHead = $false; CreatedUtc = $PreviousCreatedUtc; ReadError = ''
    }
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        if ($Offset -gt 0) { $result.Reset = $true; $result.NewOffset = 0L }
        $result.CreatedUtc = $null
        return $result
    }
    try {
        $fileInfo = Get-Item -LiteralPath $Path -ErrorAction Stop
        $fileSize = [long]$fileInfo.Length
        $createdUtc = $fileInfo.CreationTimeUtc
        $result.Exists = $true
        $result.CreatedUtc = $createdUtc
        if (($null -ne $PreviousCreatedUtc -and $createdUtc -ne $PreviousCreatedUtc) -or $fileSize -lt $Offset) {
            $result.Reset = $true
            $Offset = 0L
        }
        if ($fileSize -le $Offset) {
            $result.NewOffset = $Offset
            return $result
        }
        $start = [long]$Offset
        if ($start -eq 0L -and $fileSize -gt $script:MaxFirstReadBytes) {
            $start = $fileSize - $script:MaxFirstReadBytes
            $result.TruncatedHead = $true
        }
        $available = $fileSize - $start
        $take = [long][Math]::Min([double]$available, [double]$MaxBytes)
        if ($take -le 0L) { return $result }
        $fileShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $fileShare)
        try {
            [void]$stream.Seek($start, [System.IO.SeekOrigin]::Begin)
            $buffer = New-Object byte[] ([int]$take)
            $totalRead = 0
            while ($totalRead -lt $take) {
                $readNow = $stream.Read($buffer, $totalRead, [int]($take - $totalRead))
                if ($readNow -le 0) { break }
                $totalRead += $readNow
            }
        }
        finally { $stream.Dispose() }
        $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $totalRead)
        $bomBytes = 0L
        if ($start -eq 0L -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) {
            $text = $text.Substring(1)
            $bomBytes = 3L
        }
        $discardedBytes = 0L
        if ($result.TruncatedHead) {
            $firstNewline = $text.IndexOf("`n")
            if ($firstNewline -ge 0) {
                $discardedBytes = [System.Text.Encoding]::UTF8.GetByteCount($text.Substring(0, $firstNewline + 1))
                $text = $text.Substring($firstNewline + 1)
            }
            else {
                $result.NewOffset = $Offset
                return $result
            }
        }
        $lastNewline = $text.LastIndexOf("`n")
        if ($lastNewline -lt 0) {
            $result.NewOffset = $Offset
            return $result
        }
        $completeText = $text.Substring(0, $lastNewline + 1)
        $completeBytes = [System.Text.Encoding]::UTF8.GetByteCount($completeText)
        $result.NewOffset = $start + $bomBytes + $discardedBytes + $completeBytes
        $lineArray = $completeText -split "`r?`n"
        if ($lineArray.Length -gt 0 -and $lineArray[$lineArray.Length - 1] -eq '') {
            if ($lineArray.Length -eq 1) { $lineArray = @() }
            else { $lineArray = $lineArray[0..($lineArray.Length - 2)] }
        }
        $result.Lines = @($lineArray)
    }
    catch {
        $result.ReadError = $_.Exception.Message
        $result.NewOffset = [long]$Offset
    }
    return $result
}

function Add-ChatUserMessage {
    # Dual-write: user_chat.txt (для ленты) + chat_inbox.jsonl (для раннера через мост).
    # TEAMWORKAI-CHAT-TASK4A: Root / EntryPoint приходят из полей $Root /
    # $EntryPoint вверху окна и пишутся в запись chat_inbox.jsonl, чтобы раннер
    # мог применить их в режиме ожидания задачи; в обычных прогонах они пустые.
    param(
        [string]$Text,
        [string]$Root = '',
        [string]$EntryPoint = '',
        [string[]]$Models = $null,
        [string]$SendMode = 'auto',
        [string]$RunProfile = ''
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'Сообщение пустое.' }
    if ($Text.Length -gt $script:MaxUserMessageChars) {
        throw ('Сообщение превышает лимит {0} символов.' -f $script:MaxUserMessageChars)
    }
    if ($Text.IndexOf([char]0) -ge 0) { throw 'Сообщение содержит недопустимый нулевой символ.' }
    $pathStatus = Update-ChatPaths -ForceDiscovery
    if (-not $pathStatus.Found) { throw 'Активный транскрипт не найден. Пока некуда сохранить сообщение.' }
    $normalized = $Text -replace "`r`n", "`n"
    $normalized = $normalized -replace "`r", "`n"
    $normalized = $normalized.Trim()
    if ([string]::IsNullOrWhiteSpace($normalized)) { throw 'Сообщение пустое.' }
    $messageId = [Guid]::NewGuid().ToString('N')
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete

    # 1) Человекочитаемый журнал: user_chat.txt
    # Операция 8 плана PLAN-Chat-UserMessages-Inbox: для режимов all/model после
    # [message-id=] в КАЖДУЮ строку дописывается маркер цели [to=...] (решение 4):
    # подмножество отмеченных моделей через запятую, пусто = [to=ALL];
    # current/auto - без маркера, формат строки не меняется. Клиент по маркеру
    # решает показывать сообщение снаружи блока с подписью или внутри (оп. 9).
    $targetsMarker = ''
    if ($SendMode -eq 'all' -or $SendMode -eq 'model') {
        $targetModels = @(@($Models) | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($targetModels.Count -gt 0) {
            $targetsMarker = ' [to=' + ($targetModels -join ',') + ']'
        }
        else {
            $targetsMarker = ' [to=ALL]'
        }
    }
    $messageLines = @($normalized -split "`n")
    $builder = New-Object System.Text.StringBuilder
    foreach ($line in $messageLines) {
        $safeLine = $line.TrimEnd()
        [void]$builder.Append('[' + $stamp + '] #USER [message-id=' + $messageId + ']' + $targetsMarker + ' ' + $safeLine + "`r`n")
    }
    $bytes = $script:Utf8NoBom.GetBytes($builder.ToString())
    $fs = [System.IO.File]::Open($script:State.UserPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $share)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush() } finally { $fs.Dispose() }

    # 2) Машиночитаемая очередь для ChatBridge.ps1: chat_inbox.jsonl
    # Мост сравнивает record.model с leaf-именем каталога запуска, то есть с State.Model.
    $inboxRecord = [ordered]@{
        schema     = 1
        message_id = $messageId
        run_id     = $script:State.RunId
        model      = $script:State.Model
        text       = $normalized
        root       = [string]$Root
        entry_point = [string]$EntryPoint
        models     = @($Models)
        send_mode  = [string]$SendMode
        # TWAI-PROFILETOGGLE2: режим следующего прогона из переключателя DEV/ACT (пусто - не задан).
        run_profile = [string]$RunProfile
        created_utc = [DateTime]::UtcNow.ToString('o')
    }
    $inboxJson = ConvertTo-Json -InputObject $inboxRecord -Depth 4 -Compress
    $inboxBytes = $script:Utf8NoBom.GetBytes($inboxJson + "`n")
    $ifs = [System.IO.File]::Open($script:State.InboxPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $share)
    try { $ifs.Write($inboxBytes, 0, $inboxBytes.Length); $ifs.Flush() } finally { $ifs.Dispose() }

    # TEAMWORKAI-CHAT-INBOX2: та же запись дозаписывается в inbox уровня прогона -
    # мост и task-wait читают его с фильтрацией по send_mode / models.
    $ris = [System.IO.File]::Open($script:State.RunInboxPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $share)
    try { $ris.Write($inboxBytes, 0, $inboxBytes.Length); $ris.Flush() } finally { $ris.Dispose() }

    # TWAI-CHAT-LEDGER1: запись в единый реестр сообщений (append-only).
    $ledgerUserMsg = @{
        kind        = 'user_msg'
        schema      = 1
        message_id  = $messageId
        ts_utc      = [DateTime]::UtcNow.ToString('o')
        text        = $normalized
        run_id      = [string]$script:State.RunId
        model       = [string]$script:State.Model
        send_mode   = [string]$SendMode
        models      = @($Models)
        run_profile = [string]$RunProfile
        root        = [string]$Root
        entry_point = [string]$EntryPoint
        state       = 'queued'
        delivered_to = @()
    }
    Add-ChatLedgerRecord -Record $ledgerUserMsg
    Update-ChatLedgerFromRecord -Record $ledgerUserMsg

    return @{ MessageId = $messageId; LineCount = $messageLines.Length }
}

function Add-ChatControlCommand {
    # TWAI-CHAT-CONTROL1: команда управления раннером в chat_control.jsonl уровня
    # прогона (родитель каталога модели). interrupt - прервать текущую генерацию
    # и доставить сообщения сейчас (кнопка "Отправить" во время генерации);
    # stop - полностью остановить размышление модели, диспетчер поднимет следующую
    # (кнопка "Стоп"). Пишет только сервер чата; читает только раннер
    # (Read-TeamWorkAIChatControlCommands в TeamWorkAI.ChatBridge.ps1).
    # S4/STOPALL: scope=current (по умолчанию) останавливает только текущую
    # модель; scope=all останавливает весь прогон - очередь не продолжится
    # (общий флаг ChatStopAllRequested ставит раннер).
    param(
        [Parameter(Mandatory = $true)]
        [string]$Action,
        [string]$Scope = 'current'
    )
    if ($Action -ne 'interrupt' -and $Action -ne 'stop') { throw 'Недопустимая команда управления.' }
    if ($Scope -ne 'current' -and $Scope -ne 'all') { throw 'Недопустимый scope команды управления.' }
    if ([string]::IsNullOrWhiteSpace($script:State.RunDir)) { throw 'Активная сессия не найдена.' }
    $runRoot = Split-Path -Parent $script:State.RunDir
    $path = Join-Path $runRoot 'chat_control.jsonl'
    $record = [ordered]@{
        schema      = 1
        command_id  = [Guid]::NewGuid().ToString('N')
        run_id      = $script:State.RunId
        model       = $script:State.Model
        action      = [string]$Action
        scope       = [string]$Scope
        created_utc = [DateTime]::UtcNow.ToString('o')
    }
    $json = ConvertTo-Json -InputObject $record -Depth 4 -Compress
    $bytes = $script:Utf8NoBom.GetBytes($json + "`n")
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $mode = [System.IO.FileMode]::Append
    # Ротация: разросшийся журнал команд перезаписываем одной свежей записью
    # (раннер переживает усечение - офсет сбрасывается при уменьшении файла).
    try {
        if ([System.IO.File]::Exists($path) -and ((Get-Item -LiteralPath $path).Length -gt 524288)) {
            $mode = [System.IO.FileMode]::Create
        }
    }
    catch { $mode = [System.IO.FileMode]::Append }
    $fs = [System.IO.File]::Open($path, $mode, [System.IO.FileAccess]::Write, $share)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush() } finally { $fs.Dispose() }
    Write-Host ('[CHAT] CONTROL {0} -> {1} (run_id={2}, model={3})' -f $Action, $path, $script:State.RunId, $script:State.Model)
    return $record
}

function Test-ChatFilePathAllowed {
    # TWAI-FINAL1: белый список текстовых файлов для /api/view (response.md
    # и соседние журналы). Путь обязан быть абсолютным; сервер слушает только
    # loopback, и ссылка дополнительно требует токен сессии.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if ($Path.IndexOf([char]0) -ge 0) { return $false }
    $fullPath = ''
    try { $fullPath = [System.IO.Path]::GetFullPath($Path) } catch { return $false }
    if (-not [System.IO.Path]::IsPathRooted($fullPath)) { return $false }
    $extension = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()
    $allowedExtensions = @('.md', '.txt', '.json', '.jsonl', '.log', '.csv', '.yaml', '.yml', '.xml', '.html', '.htm', '.ini', '.cfg', '.py', '.ps1', '.js', '.ts', '.cs')
    return ($allowedExtensions -contains $extension)
}

function Test-RequestLoopback {
    param($Request)
    try {
        if ($null -eq $Request.RemoteEndPoint) { return $false }
        return [System.Net.IPAddress]::IsLoopback($Request.RemoteEndPoint.Address)
    }
    catch { return $false }
}

function Send-ChatResponse {
    param($Response, [int]$StatusCode, [string]$ContentType, [string]$Body)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.ContentLength64 = $bytes.Length
    $Response.KeepAlive = $false
    $Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $Response.Headers['Cache-Control'] = 'no-store'
    $Response.Headers['Pragma'] = 'no-cache'
    $Response.Headers['Content-Security-Policy'] = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    try { $Response.OutputStream.Write($bytes, 0, $bytes.Length) }
    finally { try { $Response.Close() } catch { } }
}

function Read-RequestBodyText {
    param($Request)
    if ($Request.ContentLength64 -gt $script:MaxRequestBytes) {
        throw 'Размер запроса превышает допустимый лимит.'
    }
    $memory = New-Object System.IO.MemoryStream
    $buffer = New-Object byte[] 8192
    try {
        while ($true) {
            $readNow = $Request.InputStream.Read($buffer, 0, $buffer.Length)
            if ($readNow -le 0) { break }
            $memory.Write($buffer, 0, $readNow)
            if ($memory.Length -gt $script:MaxRequestBytes) {
                throw 'Размер запроса превышает допустимый лимит.'
            }
        }
        return [System.Text.Encoding]::UTF8.GetString($memory.ToArray())
    }
    finally { $memory.Dispose() }
}

function Read-ChatDeliveryLines {
    # Читает chat_delivery.jsonl через тот же tail-ридер, что и транскрипт.
    param([long]$Offset)
    $result = Read-ChatTailDelta -Path $script:State.DeliveryPath -Offset $Offset -MaxBytes $script:MaxDeltaBytes -PreviousCreatedUtc $script:State.DeliveryCreatedUtc
    $script:State.DeliveryCreatedUtc = $result.CreatedUtc
    $records = @()
    foreach ($line in $result.Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $records += ($line | ConvertFrom-Json) } catch { }
    }
    return @{
        Records     = $records
        NewOffset   = [long]$result.NewOffset
        Reset       = [bool]$result.Reset
        ReadError   = [string]$result.ReadError
    }
}

function Read-ChatRunStateFile {
    # chat_run_state.json пишет мост. Наличие finished = запуск завершён.
    if ([string]::IsNullOrWhiteSpace($script:State.RunStatePath) -or
        -not (Test-Path -LiteralPath $script:State.RunStatePath -PathType Leaf)) {
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($script:State.RunStatePath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch { return $null }
}

function Read-ChatSessionConfigFile {
    # TEAMWORKAI-CHAT-TASK4A: chat_session.json пишет раннер в режиме ожидания
    # задачи (task-wait). mode='awaiting_task' разрешает ввод в поля $Root /
    # $EntryPoint вверху окна; в остальных режимах поля только просмотр.
    if ([string]::IsNullOrWhiteSpace($script:State.RunDir)) { return $null }
    $sessionPath = Join-Path $script:State.RunDir 'chat_session.json'
    if (-not (Test-Path -LiteralPath $sessionPath -PathType Leaf)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($sessionPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch { return $null }
}

function Read-ChatLoadedModels {
    # TWAI-MODELSELECT1: список загруженных моделей пишет раннер в
    # chat\chat_models.json (Runtime Root v2). Чат отдаёт его клиенту для панели
    # выбора моделей у кнопки "Отправить".
    # TWAI-RUNTIME-LAYOUT2: chat_models.json в chat\; back-compat - legacy-место.
    $chatStateDir = Get-TeamWorkAIChatStateRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
    $path = Join-Path $chatStateDir 'chat_models.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $path = Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) 'chat_models.json'
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
    try {
        $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $data = $raw | ConvertFrom-Json
        if ($null -ne $data.models) { return @($data.models) }
    }
    catch { }
    return @()
}

# ================== NETWORK TOGGLE (TWAI-INETTOGGLE1) ========================
# Выключатель "Разрешить интернет" в шапке чата. Состояние хранится в
# chat\chat_network_config.json (Runtime Root v2) и применяется раннером
# (TeamWorkAI.Run.ps1) к каждому прогону, полученному из чата - так же, как
# переключатель DEV/ACT (TWAI-PROFILETOGGLE5). Диагностика повторяет проверки
# TeamWorkAI Search.ps1 (Get-TeamWorkAISearchNetworkDiagnosis): 1) сетевые
# адаптеры; 2) внешний IP 1.1.1.1:443; 3) внешний IP 8.8.8.8:53. Chat.ps1 не
# загружает TeamWorkAI Search.ps1, поэтому проверки реализованы здесь.
function Get-ChatNetworkConfigPath {
    $chatStateDir = Get-TeamWorkAIChatStateRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
    return (Join-Path $chatStateDir 'chat_network_config.json')
}

function Read-ChatNetworkConfig {
    # Файла нет или он повреждён - дефолт проекта: интернет разрешён
    # ($AllowInternet = $true в TeamWorkAI.ps1).
    $emptyResult = @{ AllowInternet = $true; CheckedUtc = ''; Message = '' }
    $path = Get-ChatNetworkConfigPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $emptyResult }
    try {
        $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $emptyResult }
        $data = $raw | ConvertFrom-Json
        $allowProp = $data.PSObject.Properties['allow_internet']
        $utcProp = $data.PSObject.Properties['updated_utc']
        $msgProp = $data.PSObject.Properties['last_check_message']
        $allow = $true
        if ($null -ne $allowProp) { $allow = ([string]$allowProp.Value -eq 'True' -or [string]$allowProp.Value -eq 'true' -or [string]$allowProp.Value -eq '1') }
        return @{
            AllowInternet = $allow
            CheckedUtc    = $(if ($null -ne $utcProp) { [string]$utcProp.Value } else { '' })
            Message       = $(if ($null -ne $msgProp) { [string]$msgProp.Value } else { '' })
        }
    }
    catch { return $emptyResult }
}

function Save-ChatNetworkConfig {
    param([bool]$AllowInternet, [string]$Message)
    $path = Get-ChatNetworkConfigPath
    $record = [ordered]@{
        schema             = 1
        allow_internet     = [bool]$AllowInternet
        updated_utc        = [DateTime]::UtcNow.ToString('o')
        last_check_message = [string]$Message
    }
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $record -Depth 3 -Compress), (New-Object System.Text.UTF8Encoding($false)))
}

function Test-ChatTcpEndpoint {
    # TCP-проба с таймаутом (как Test-TeamWorkAISearchTcpEndpoint в TeamWorkAI Search.ps1).
    param(
        [string]$HostName,
        [int]$Port,
        [int]$TimeoutMs
    )
    $tcpClient = $null
    try {
        $tcpClient = New-Object System.Net.Sockets.TcpClient
        $connectTask = $tcpClient.ConnectAsync($HostName, $Port)
        $completed = $connectTask.Wait($TimeoutMs)
        if ($completed -and $tcpClient.Connected) { return $true }
        return $false
    }
    catch {
        return $false
    }
    finally {
        if ($null -ne $tcpClient) { $tcpClient.Close() }
    }
}

function Test-ChatInternetConnectivity {
    # Три проверки по требованию: 1) сеть/адаптеры; 2) внешний IP 1.1.1.1:443;
    # 3) внешний IP 8.8.8.8:53. Различает "сети нет вообще", "фаервол/роутер
    # блокирует выход во внешний IP" и "интернет работает".
    $adapterOk = $false
    try { $adapterOk = [System.Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable() } catch { $adapterOk = $false }
    $port443 = $false
    $port53 = $false
    if ($adapterOk) {
        $port443 = Test-ChatTcpEndpoint -HostName '1.1.1.1' -Port 443 -TimeoutMs 2500
        $port53 = Test-ChatTcpEndpoint -HostName '8.8.8.8' -Port 53 -TimeoutMs 2500
    }
    if (-not $adapterOk) {
        $message = 'Разрешить интернет: ВКЛЮЧЕНО, но сетевого подключения нет вообще - сетевые адаптеры неактивны. Проверьте кабель или Wi-Fi.'
    }
    elseif (-not ($port443 -or $port53)) {
        $message = 'Разрешить интернет: ВКЛЮЧЕНО, локальная сеть есть, но выход на внешний IP заблокирован (1.1.1.1:443 и 8.8.8.8:53 недоступны). Вероятная причина - брандмауэр или роутер. Настройка сохранена, но внешние запросы сейчас не пройдут.'
    }
    else {
        $message = 'Разрешить интернет: ВКЛЮЧЕНО и работает. Сеть есть, внешний доступ проверен (1.1.1.1:443). Настройка применится к следующему прогону из чата.'
    }
    return @{ AdapterOk = $adapterOk; ExternalOk = ($port443 -or $port53); Message = $message }
}

# TWAI-MODELSELECT1-REFRESH2: читает актуальный список моделей прямо из тела
# TeamWorkAI.ps1 (строка $DevModels = @(...)). Позволяет кнопке "Обновить"
# показать изменения, внесённые в TeamWorkAI.ps1 во время прогона, не дожидаясь
# перезаписи chat\chat_models.json раннером. Закомментированные строки
# (# $DevModels = ...) игнорируются. При ошибке парсинга возвращается пустой
# список - клиент тогда остаётся на списке из chat_models.json.
# TWAI-PROFILETOGGLE3: параметр -Profile dev|act выбирает $DevModels / $ActModels.
function Read-ConfiguredModelsFromScript {
    param([string]$Profile = 'dev')
    $varName = if ($Profile -ieq 'act') { 'ActModels' } else { 'DevModels' }
    $corePath = Join-Path $PSScriptRoot 'TeamWorkAI.ps1'
    if (-not (Test-Path -LiteralPath $corePath -PathType Leaf)) { return @() }
    try {
        $text = [System.IO.File]::ReadAllText($corePath, [System.Text.Encoding]::UTF8)
        foreach ($line in ($text -split "`r?`n")) {
            if ($line -match ('^\s*\$' + $varName + '\s*=\s*@(.*)$')) {
                $inner = $Matches[1]
                $names = [System.Collections.Generic.List[string]]::new()
                foreach ($m in [regex]::Matches($inner, "'([^']*)'")) {
                    $name = $m.Groups[1].Value.Trim()
                    if (-not [string]::IsNullOrWhiteSpace($name)) { $names.Add($name) }
                }
                return $names.ToArray()
            }
        }
    }
    catch { }
    return @()
}

# TWAI-MODELBAR-CHECK1/CHECK2: сверка моделей из $DevModels с файлами загрузки
# llama-server. Оба файла лежат РЯДОМ С ЭТИМ СКРИПТОМ (одна директория
# teamworkai_bin, рядом с TeamWorkAI.ps1 / TeamWorkAI_router.bat), путь
# берётся от $PSScriptRoot и НЕ зависит от WorkspaceRoot (тот может
# указывать на каталог по умолчанию, например Мои документы).
# TeamWorkAI_models.ini: у модели должна быть незакомментированная секция
# [имя] со строкой model = *.gguf. TeamWorkAI_router.bat: должен
# существовать и запускать llama-server с параметром --models-preset
# (путь к ini извлекается для справки).
function Get-ChatModelsLoadCheck {
    param([string[]]$ModelNames)
    # TWAI-MODELBAR-CHECK2: файлы лежат рядом со скриптом (teamworkai_bin).
    $scriptDir = [string]$PSScriptRoot
    $iniPath = Join-Path $scriptDir 'TeamWorkAI_models.ini'
    $batPath = Join-Path $scriptDir 'TeamWorkAI_router.bat'
    $result = @{
        ini_path     = $iniPath
        ini_found    = [bool](Test-Path -LiteralPath $iniPath -PathType Leaf)
        router_path  = $batPath
        router_found = [bool](Test-Path -LiteralPath $batPath -PathType Leaf)
        router_preset = ''
        checks       = @()
    }
    $sections = @{}
    if ($result.ini_found) {
        try {
            $current = ''
            foreach ($line in [System.IO.File]::ReadAllLines($iniPath, [System.Text.Encoding]::UTF8)) {
                $t = $line.TrimStart()
                if ($t.StartsWith(';')) { continue }
                if ($t.StartsWith('[') -and $t.Contains(']')) {
                    $current = $t.Trim('[', ']')
                    if (-not $sections.ContainsKey($current)) { $sections[$current] = '' }
                    continue
                }
                if ($current -and $t -match '^model\s*=\s*(.+)$') { $sections[$current] = $Matches[1].Trim() }
            }
        }
        catch { }
    }
    if ($result.router_found) {
        try {
            $bat = [System.IO.File]::ReadAllText($batPath, [System.Text.Encoding]::UTF8)
            $pm = [regex]::Match($bat, '--models-preset\s+"([^"]+)"')
            if ($pm.Success) {
                # TWAI-MODELBAR-CHECK3: в bat путь может быть записан через
                # переменные cmd (%~dp0, %PRESET%). Разворачиваем так, как это
                # сделает cmd при запуске: %~dp0 - папка самого батника;
                # нераспознанные переменные заменяем фактически используемым
                # ini рядом с батником (TeamWorkAI_models.ini, иначе models.ini).
                $batDir = Split-Path -Parent $batPath
                $presetVal = $pm.Groups[1].Value.Trim()
                $presetVal = $presetVal -replace '%~dp0', $batDir
                if ($presetVal -match '%') {
                    $presetVal = Join-Path $batDir 'TeamWorkAI_models.ini'
                    if (-not (Test-Path -LiteralPath $presetVal -PathType Leaf)) {
                        $presetVal = Join-Path $batDir 'models.ini'
                    }
                }
                $result.router_preset = $presetVal
            }
        }
        catch { }
    }
    foreach ($name in $ModelNames) {
        $gguf = ''
        if ($sections.ContainsKey($name)) { $gguf = [string]$sections[$name] }
        $result.checks += @{
            model  = $name
            in_ini = [bool](-not [string]::IsNullOrWhiteSpace($gguf))
            gguf   = $gguf
        }
    }
    return $result
}


# ================= ROUTER TELEMETRY (TWAI-CHAT-TELEMETRY1) ====================
# Живая телеметрия llama-server router (вкладка "Llama сервер"). Источники:
# 1) HTTP роутера: /props (JSON), /metrics (Prometheus; нужен --metrics в
#    TeamWorkAI_router.bat; в router mode - /metrics?model=<загруженная>),
#    /v1/models (какая модель loaded). Запросы с Authorization: Bearer
#    (--api-key из TeamWorkAI_router.bat, иначе 401). Хост/порт уточняются
#    по --host/--port в TeamWorkAI_router.bat, по умолчанию 127.0.0.1:8080.
# 2) Процессы llama-server.exe: количество, суммарная RAM, CPU% (по дельте
#    TotalProcessorTime между опросами), время запуска.
# Сервер опрашивает роутер не чаще раза в 1.5 сек (клиенты делят кеш). После
# двух неудач подряд endpoint пропускается 15 сек (запросы не блокируют
# цикл сервера дольше необходимого). Кольцевой лог ведётся живыми строками
# slot print_timing из router.log (токены промпта, прогресс, скорость):
# строка состояния добавляется только при смене доступности. Клиент догоняет по курсору.
$script:RouterTelemetry = @{
    LastPollUtc     = $null
    Cache           = $null
    LastCounters    = @{}
    LastCounterUtc  = $null
    LastProcCpu     = @{}
    LastProcUtc     = $null
    Log             = [System.Collections.Generic.List[string]]::new()
    LastLogUtc      = $null
    LastLogOk       = $null
    LastLogTokens   = [long]-1
    BaseUrl         = ''
    ApiKey          = ''
    RouterLogLen    = [long]0
    RouterLogWarned = $false
    RouterLogReadPos = [long]-1
    MetricsFails    = 0
    PropsFails      = 0
    SkipMetricsUntil = $null
    SkipPropsUntil   = $null
}

function Get-ChatRouterBaseUrl {
    # URL роутера: --host/--port из TeamWorkAI_router.bat, иначе 127.0.0.1:8080.
    if (-not [string]::IsNullOrWhiteSpace([string]$script:RouterTelemetry.BaseUrl)) { return [string]$script:RouterTelemetry.BaseUrl }
    $routerHost = '127.0.0.1'
    $routerPort = '8080'
    try {
        $routerBatPath = Join-Path ([string]$PSScriptRoot) 'TeamWorkAI_router.bat'
        if (Test-Path -LiteralPath $routerBatPath -PathType Leaf) {
            $routerBatText = [System.IO.File]::ReadAllText($routerBatPath, [System.Text.Encoding]::UTF8)
            $routerHostMatch = [regex]::Match($routerBatText, '--host\s+"?([0-9a-zA-Z\.\-]+)"?')
            if ($routerHostMatch.Success) { $routerHost = $routerHostMatch.Groups[1].Value }
            $routerPortMatch = [regex]::Match($routerBatText, '--port\s+"?([0-9]+)"?')
            if ($routerPortMatch.Success) { $routerPort = $routerPortMatch.Groups[1].Value }
            $routerKeyMatch = [regex]::Match($routerBatText, '--api-key\s+"?([^\s"]+)"?')
            if ($routerKeyMatch.Success) { $script:RouterTelemetry.ApiKey = $routerKeyMatch.Groups[1].Value }
        }
    }
    catch { }
    $script:RouterTelemetry.BaseUrl = ('http://{0}:{1}' -f $routerHost, $routerPort)
    return [string]$script:RouterTelemetry.BaseUrl
}

# TWAI-CHAT-LIVEKEY1 (D3): api-key ИМЕННО живой llama-server. RouterTelemetry.ApiKey
# парсится из TeamWorkAI_router.bat (Q36), но рестарт каскада поднимает llama со
# SessionToken чата (Guid на процесс чата) - бат-ключ тогда даёт 401 на /metrics
# и /props (наблюдалось: 9x Unauthorized в router.log). Читаем --api-key из
# командной строки живого llama-server.exe, кэш 15 сек (CIM не на каждый
# поллинг), фолбэк - бат-ключ.
$script:RouterLiveKeyCache = @{ Key = $null; Utc = $null }
function Get-ChatRouterLiveApiKey {
    try {
        $liveKeyCache = $script:RouterLiveKeyCache
        if ($null -ne $liveKeyCache.Utc -and ((Get-Date).ToUniversalTime() - $liveKeyCache.Utc).TotalSeconds -lt 15) {
            if (-not [string]::IsNullOrWhiteSpace([string]$liveKeyCache.Key)) { return [string]$liveKeyCache.Key }
        }
        $liveApiKey = ''
        $liveLlamaProcs = Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction SilentlyContinue
        foreach ($liveLlamaProc in @($liveLlamaProcs)) {
            if ($liveLlamaProc.CommandLine -and $liveLlamaProc.CommandLine -match '--api-key\s+"?([^"\s]+)"?') {
                $liveApiKey = [string]$Matches[1]
                break
            }
        }
        if ([string]::IsNullOrWhiteSpace($liveApiKey)) { $liveApiKey = [string]$script:RouterTelemetry.ApiKey }
        $liveKeyCache.Key = $liveApiKey
        $liveKeyCache.Utc = (Get-Date).ToUniversalTime()
        return $liveApiKey
    }
    catch { return [string]$script:RouterTelemetry.ApiKey }
}

function Get-ChatRouterHttpText {
    # GET текста с коротким таймаутом; исключение при недоступности.
    # Ключ берёт Get-ChatRouterLiveApiKey (живой процесс llama, фоллбэк бат):
    # без него llama-server отдаёт 401 на /props и /metrics, и вкладка
    # "Llama сервер" остаётся пустой.
    param([string]$Url, [int]$TimeoutSec = 2)
    $routerHeaders = @{}
    $routerApiKey = Get-ChatRouterLiveApiKey
    if (-not [string]::IsNullOrWhiteSpace([string]$routerApiKey)) {
        $routerHeaders['Authorization'] = ('Bearer ' + [string]$routerApiKey)
    }
    $routerResp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSec -Headers $routerHeaders -ErrorAction Stop
    return ([string]$routerResp.Content)
}

function Get-ChatRouterTelemetry {
    # Снимок телеметрии роутера + новые строки кольцевого лога (по курсору).
    param([long]$Cursor = 0)
    $telState = $script:RouterTelemetry
    $telNow = [DateTime]::UtcNow
    $telFresh = $true
    if ($null -ne $telState.LastPollUtc) {
        if (($telNow - $telState.LastPollUtc).TotalMilliseconds -lt 1500) { $telFresh = $false }
    }
    if ($telFresh) {
        # TWAI-BINCLEAR3: охрана роста router.log (verbose llama-server).
        # Файл обрезается только рестартом каскада (start_hidden.bat при старте
        # архивирует предыдущее поколение в archive\telemetry). При превышении
        # 20 МБ - однократное предупреждение в кольцевой лог снапшотов (вкладка
        # "Llama сервер") и в console_live.log; флаг сбрасывается, когда файл
        # становится меньше (новое поколение после рестарта каскада).
        try {
            $telRouterLogPath = Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) 'bridge\telemetry\router.log'
            if (Test-Path -LiteralPath $telRouterLogPath -PathType Leaf) {
                $telRouterLogLen = [long](Get-Item -LiteralPath $telRouterLogPath -ErrorAction Stop).Length
                if ($telRouterLogLen -gt 20971520 -and -not [bool]$telState.RouterLogWarned) {
                    $telState.RouterLogWarned = $true
                    $telWarnStamp = (Get-Date).ToString('HH:mm:ss')
                    $telWarnLine = ('ROUTER router.log > 20 MB ({0} MB): ротация только при перезапуске каскада (start_hidden.bat архивирует поколение)' -f [Math]::Round($telRouterLogLen / 1MB, 1))
                    $telState.Log.Add('[' + $telWarnStamp + '] ' + $telWarnLine)
                    while ($telState.Log.Count -gt 400) { $telState.Log.RemoveAt(0) }
                    Write-Host ('[CHAT] ' + $telWarnLine)
                }
                if ($telRouterLogLen -lt [long]$telState.RouterLogLen) { $telState.RouterLogWarned = $false }
                $telState.RouterLogLen = $telRouterLogLen
            }
        } catch { }
        $telUrl = Get-ChatRouterBaseUrl
        $snapshot = @{
            ts_utc          = $telNow.ToString('o')
            url             = $telUrl
            ok              = $false
            error           = ''
            proc_count      = 0
            proc_ram_mb     = $null
            proc_cpu        = $null
            proc_uptime_min = $null
            prompt_total    = $null
            predicted_total = $null
            prompt_tps      = $null
            predicted_tps   = $null
            metrics_ok      = $false
            props_ok        = $false
            model_note      = ''
            slots_note      = ''
        }
        # 1) Процессы llama-server (количество, RAM, CPU% по дельте, uptime).
        try {
            $telProcs = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)
            $snapshot.proc_count = @($telProcs).Count
            if (@($telProcs).Count -gt 0) {
                $telRam = [long]0
                $telCpuNow = @{}
                $telEarliest = $null
                foreach ($telProc in $telProcs) {
                    try {
                        $telRam += [long]$telProc.WorkingSet64
                        $telCpuNow[[string]$telProc.Id] = $telProc.TotalProcessorTime
                        if ($null -eq $telEarliest -or $telProc.StartTime -lt $telEarliest) { $telEarliest = $telProc.StartTime }
                    } catch { }
                }
                $snapshot.proc_ram_mb = [Math]::Round($telRam / 1MB, 1)
                if ($null -ne $telState.LastProcUtc -and $telState.LastProcCpu.Count -gt 0) {
                    $telWallSec = ($telNow - $telState.LastProcUtc).TotalSeconds
                    $telCpuDelta = [double]0
                    foreach ($telPid in @($telCpuNow.Keys)) {
                        if ($telState.LastProcCpu.ContainsKey([string]$telPid)) {
                            try { $telCpuDelta += ($telCpuNow[$telPid] - $telState.LastProcCpu[[string]$telPid]).TotalSeconds } catch { }
                        }
                    }
                    if ($telWallSec -gt 0.5 -and $telCpuDelta -gt 0) {
                        $snapshot.proc_cpu = [Math]::Round(($telCpuDelta / ($telWallSec * [double][Environment]::ProcessorCount)) * 100.0, 0)
                    }
                }
                $telState.LastProcCpu = $telCpuNow
                $telState.LastProcUtc = $telNow
                if ($null -ne $telEarliest) {
                    try { $snapshot.proc_uptime_min = [Math]::Round(($telNow - $telEarliest.ToUniversalTime()).TotalMinutes, 0) } catch { }
                }
            }
        } catch { }
        # 2) /metrics (Prometheus): счётчики токенов и секунд обработки.
        # Router mode (llama-server --models-preset): plain /metrics отдаёт
        # 400 "model name is missing" - fallback: /v1/models -> loaded ->
        # /metrics?model=<id>.
        $telCounters = @{}
        if ($null -eq $telState.SkipMetricsUntil -or $telNow -ge $telState.SkipMetricsUntil) {
            try {
                $telMetricsText = Get-ChatRouterHttpText -Url ($telUrl + '/metrics') -TimeoutSec 2
                foreach ($telLine in ($telMetricsText -split "`n")) {
                    $telTrim = $telLine.Trim()
                    if ([string]::IsNullOrEmpty($telTrim) -or $telTrim.StartsWith('#')) { continue }
                    $telSpace = $telTrim.IndexOf(' ')
                    if ($telSpace -lt 1) { continue }
                    $telName = $telTrim.Substring(0, $telSpace)
                    $telValue = $telTrim.Substring($telSpace + 1).Trim()
                    $telNum = [double]0
                    if (-not [double]::TryParse($telValue, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$telNum)) { continue }
                    $telCounters[$telName] = $telNum
                }
                $telState.MetricsFails = 0
                $telState.SkipMetricsUntil = $null
            }
            catch {
                # Router mode fallback: счётчики по загруженной модели.
                $telFallbackOk = $false
                try {
                    $telModelsText = Get-ChatRouterHttpText -Url ($telUrl + '/v1/models') -TimeoutSec 2
                    $telModelsJson = $telModelsText | ConvertFrom-Json -ErrorAction Stop
                    $telLoadedIds = @()
                    foreach ($telM in @($telModelsJson.data)) {
                        $telMStatus = ''
                        if ($null -ne $telM.status -and $null -ne $telM.status.PSObject.Properties['value']) { $telMStatus = [string]$telM.status.value }
                        if ($telMStatus -ieq 'loaded') { $telLoadedIds += [string]$telM.id }
                    }
                    foreach ($telMid in $telLoadedIds) {
                        $telMUrl = ($telUrl + '/metrics?model=' + [uri]::EscapeDataString($telMid))
                        $telMText = Get-ChatRouterHttpText -Url $telMUrl -TimeoutSec 2
                        foreach ($telLine in ($telMText -split "`n")) {
                            $telTrim = $telLine.Trim()
                            if ([string]::IsNullOrEmpty($telTrim) -or $telTrim.StartsWith('#')) { continue }
                            $telSpace = $telTrim.IndexOf(' ')
                            if ($telSpace -lt 1) { continue }
                            $telName = $telTrim.Substring(0, $telSpace)
                            $telValue = $telTrim.Substring($telSpace + 1).Trim()
                            $telNum = [double]0
                            if (-not [double]::TryParse($telValue, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$telNum)) { continue }
                            $telCounters[$telName] = $telNum
                        }
                    }
                    if ($telCounters.Count -gt 0) { $telFallbackOk = $true }
                }
                catch { }
                if ($telFallbackOk) {
                    $telState.MetricsFails = 0
                    $telState.SkipMetricsUntil = $null
                }
                else {
                    $telState.MetricsFails = $telState.MetricsFails + 1
                    if ($telState.MetricsFails -ge 2) { $telState.SkipMetricsUntil = $telNow.AddSeconds(15) }
                }
            }
        }
        if ($telCounters.Count -gt 0) { $snapshot.metrics_ok = $true }
        # Имена llama.cpp: llama_prompt_tokens_total, llama_tokens_predicted_total,
        # гистограммы llama_prompt_tokens_seconds_sum / llama_tokens_predicted_seconds_sum.
        $telPromptTotal = $null; $telPredictedTotal = $null
        $telPromptSec = $null; $telPredictedSec = $null
        foreach ($telName in @($telCounters.Keys)) {
            if ($null -eq $telPromptTotal -and $telName.EndsWith('prompt_tokens_total')) { $telPromptTotal = $telCounters[$telName] }
            if ($null -eq $telPredictedTotal -and ($telName.EndsWith('tokens_predicted_total') -or $telName.EndsWith('predicted_tokens_total'))) { $telPredictedTotal = $telCounters[$telName] }
            if ($null -eq $telPromptSec -and $telName.EndsWith('prompt_tokens_seconds_sum')) { $telPromptSec = $telCounters[$telName] }
            if ($null -eq $telPredictedSec -and ($telName.EndsWith('tokens_predicted_seconds_sum') -or $telName.EndsWith('predicted_tokens_seconds_sum'))) { $telPredictedSec = $telCounters[$telName] }
        }
        $telPromptTps = $null; $telPredictedTps = $null
        $telPrev = $telState.LastCounters
        if ($null -ne $telState.LastCounterUtc -and $telPrev.Count -gt 0) {
            $telCounterWall = ($telNow - $telState.LastCounterUtc).TotalSeconds
            if ($telCounterWall -ge 0.5) {
                if ($null -ne $telPromptTotal -and $null -ne $telPromptSec -and $telPrev.ContainsKey('prompt_total') -and $telPrev.ContainsKey('prompt_seconds')) {
                    $telDTok = $telPromptTotal - [double]$telPrev['prompt_total']
                    $telDSec = $telPromptSec - [double]$telPrev['prompt_seconds']
                    if ($telDTok -gt 0 -and $telDSec -gt 0.001) { $telPromptTps = [Math]::Round($telDTok / $telDSec, 1) }
                }
                if ($null -ne $telPredictedTotal -and $null -ne $telPredictedSec -and $telPrev.ContainsKey('predicted_total') -and $telPrev.ContainsKey('predicted_seconds')) {
                    $telDTok2 = $telPredictedTotal - [double]$telPrev['predicted_total']
                    $telDSec2 = $telPredictedSec - [double]$telPrev['predicted_seconds']
                    if ($telDTok2 -gt 0 -and $telDSec2 -gt 0.001) { $telPredictedTps = [Math]::Round($telDTok2 / $telDSec2, 1) }
                }
            }
        }
        $telState.LastCounters = @{
            prompt_total      = $telPromptTotal
            predicted_total   = $telPredictedTotal
            prompt_seconds    = $telPromptSec
            predicted_seconds = $telPredictedSec
        }
        $telState.LastCounterUtc = $telNow
        if ($null -ne $telPromptTotal) { $snapshot.prompt_total = [long]$telPromptTotal }
        if ($null -ne $telPredictedTotal) { $snapshot.predicted_total = [long]$telPredictedTotal }
        if ($null -ne $telPromptTps) { $snapshot.prompt_tps = $telPromptTps }
        if ($null -ne $telPredictedTps) { $snapshot.predicted_tps = $telPredictedTps }
        # 3) /props: модель/слоты (best-effort; schema зависит от сборки llama.cpp).
        if ($null -eq $telState.SkipPropsUntil -or $telNow -ge $telState.SkipPropsUntil) {
            try {
                $telPropsText = Get-ChatRouterHttpText -Url ($telUrl + '/props') -TimeoutSec 2
                $snapshot.props_ok = $true
                $telState.PropsFails = 0
                $telState.SkipPropsUntil = $null
                try {
                    $telProps = $telPropsText | ConvertFrom-Json -ErrorAction Stop
                    try {
                        $telModelPath = ''
                        if ($null -ne $telProps.PSObject.Properties['model_path']) { $telModelPath = [string]$telProps.model_path }
                        if (-not [string]::IsNullOrWhiteSpace($telModelPath) -and $telModelPath -ine 'none') { $snapshot.model_note = [System.IO.Path]::GetFileName($telModelPath) }
                    } catch { }
                    try {
                        if ($null -ne $telProps.PSObject.Properties['total_slots']) { $snapshot.slots_note = ('слотов: {0}' -f [int]$telProps.total_slots) }
                    } catch { }
                    # Router mode: /props не содержит модели (model_path=none) -
                    # берём id загруженной модели из /v1/models.
                    if ([string]::IsNullOrWhiteSpace([string]$snapshot.model_note) -or [string]$snapshot.model_note -ieq 'none') {
                        try {
                            $telModelsText2 = Get-ChatRouterHttpText -Url ($telUrl + '/v1/models') -TimeoutSec 2
                            $telModelsJson2 = $telModelsText2 | ConvertFrom-Json -ErrorAction Stop
                            foreach ($telM2 in @($telModelsJson2.data)) {
                                $telMStatus2 = ''
                                if ($null -ne $telM2.status -and $null -ne $telM2.status.PSObject.Properties['value']) { $telMStatus2 = [string]$telM2.status.value }
                                if ($telMStatus2 -ieq 'loaded') { $snapshot.model_note = [string]$telM2.id; break }
                            }
                        } catch { }
                    }
                } catch { }
            }
            catch {
                $telState.PropsFails = $telState.PropsFails + 1
                if ($telState.PropsFails -ge 2) { $telState.SkipPropsUntil = $telNow.AddSeconds(15) }
            }
        }
        # 4) Итог живости. Синтез "ROUTER ... промпт N т, процессов, RAM, модель"
        #    отключён (TWAI-ROUTER-TIMING1): в кольцевой лог идут живые строки
        #    slot print_timing из router.log (чтение хвоста ниже) и редкие
        #    события смены доступности. Здесь - только факт состояния.
        $snapshot.ok = [bool](([int]$snapshot.proc_count -gt 0) -or $snapshot.metrics_ok -or $snapshot.props_ok)
        if (-not $snapshot.ok -and -not $snapshot.metrics_ok -and -not $snapshot.props_ok) {
            $snapshot.error = 'HTTP-эндпоинты роутера не отвечают'
        }
        $telTokensNow = [long]0
        if ($null -ne $snapshot.prompt_total) { $telTokensNow += [long]$snapshot.prompt_total }
        if ($null -ne $snapshot.predicted_total) { $telTokensNow += [long]$snapshot.predicted_total }
        $telState.LastLogUtc = $telNow
        $telState.LastLogTokens = $telTokensNow
        $telState.Cache = $snapshot
        $telState.LastPollUtc = $telNow
    }
    # TWAI-ROUTER-TIMING1: живой хвост router.log - строки slot print_timing
    # (токены промпта/генерации, прогресс, т/с) вместо синтеза каждые 2 сек.
    # Байтовый курсор RouterLogReadPos: -1 = первый опрос (начало с конца
    # файла, история не транслируется); ротация/подмена файла => сброс в 0.
    # Читаются только ПОЛНЫЕ строки (по LF), фильтр "slot print_timing",
    # строка кольца = [HH:mm:ss] + raw-строка llama.cpp. FileShare.ReadWrite:
    # файл открыт логгером роутера, чтение не блокирует запись. Чанк <= 64 КБ,
    # при усечении первая (возможно частичная) строка отбрасывается.
    try {
        $telTlPath = Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) 'bridge\telemetry\router.log'
        if (Test-Path -LiteralPath $telTlPath -PathType Leaf) {
            $telTlInfo = Get-Item -LiteralPath $telTlPath -ErrorAction Stop
            $telTlLen = [long]$telTlInfo.Length
            $telTlPos = [long]$telState.RouterLogReadPos
            $telTlTrunc = $false
            if ($telTlPos -lt 0) { $telTlPos = $telTlLen; $telState.RouterLogReadPos = $telTlLen }
            elseif ($telTlLen -lt $telTlPos) { $telTlPos = [long]0; $telState.RouterLogReadPos = [long]0 }
            if (($telTlLen - $telTlPos) -gt 65536) { $telTlPos = $telTlLen - 65536; $telTlTrunc = $true }
            if ($telTlLen -gt $telTlPos) {
                $telTlFs = [System.IO.File]::Open($telTlPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                try {
                    $null = $telTlFs.Seek($telTlPos, [System.IO.SeekOrigin]::Begin)
                    $telTlBuf = [byte[]]::new([int]($telTlLen - $telTlPos))
                    $telTlGot = 0
                    while ($telTlGot -lt $telTlBuf.Length) {
                        $telTlN = $telTlFs.Read($telTlBuf, $telTlGot, $telTlBuf.Length - $telTlGot)
                        if ($telTlN -le 0) { break }
                        $telTlGot += $telTlN
                    }
                    $telTlCut = 0
                    for ($telTlI = $telTlGot - 1; $telTlI -ge 0; $telTlI--) {
                        if ($telTlBuf[$telTlI] -eq 10) { $telTlCut = $telTlI + 1; break }
                    }
                    if ($telTlCut -gt 0) {
                        $telTlText = [System.Text.Encoding]::UTF8.GetString($telTlBuf, 0, $telTlCut)
                        $telState.RouterLogReadPos = $telTlPos + [long]$telTlCut
                        $telTlSkipFirst = $telTlTrunc
                        foreach ($telTlLine in ($telTlText -split '\r?\n')) {
                            if ([string]::IsNullOrWhiteSpace($telTlLine)) { continue }
                            if ($telTlSkipFirst) { $telTlSkipFirst = $false; continue }
                            if ($telTlLine.IndexOf('slot print_timing', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
                            $telState.Log.Add('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $telTlLine.Trim())
                            while ($telState.Log.Count -gt 400) { $telState.Log.RemoveAt(0) }
                        }
                    }
                }
                finally { if ($null -ne $telTlFs) { $telTlFs.Dispose() } }
            }
        }
    }
    catch { }
    # TWAI-ROUTER-TIMING1: событие смены доступности (редко, не спамит).
    # GUARD: $snapshot/$telUrl создаются только в свежей ветке if ($telFresh);
    # в несвежем вызове они = $null, и без guard условие истолковывало бы
    # $null как false -> ложное "ROUTER недоступен ()" с пустыми скобками,
    # а LastLogOk сбрасывался в $null (следующий свежий опрос писал
    # ложное "доступен"). Событие генерируется только при реально
    # измеренном снимке.
    if ($null -ne $snapshot -and $telState.LastLogOk -ne $snapshot.ok) {
        $telStamp = (Get-Date).ToString('HH:mm:ss')
        if ($snapshot.ok) { $telState.Log.Add('[' + $telStamp + '] ROUTER доступен (' + $telUrl + ')') }
        else { $telState.Log.Add('[' + $telStamp + '] ROUTER недоступен (' + $telUrl + ')') }
        while ($telState.Log.Count -gt 400) { $telState.Log.RemoveAt(0) }
        $telState.LastLogOk = $snapshot.ok
    }
    # Хвост кольцевого лога по курсору клиента.
    $telCursorSafe = $Cursor
    if ($telCursorSafe -lt 0) { $telCursorSafe = [long]0 }
    $telNewLines = @()
    if ($telCursorSafe -lt $telState.Log.Count) {
        for ($telIdx = [int]$telCursorSafe; $telIdx -lt $telState.Log.Count; $telIdx++) { $telNewLines += [string]$telState.Log[$telIdx] }
    }
    $telCacheOk = $false
    if ($null -ne $telState.Cache) { $telCacheOk = [bool]$telState.Cache.ok }
    return @{
        src      = 'router'
        snapshot = $telState.Cache
        lines    = @($telNewLines)
        cursor   = [long]$telState.Log.Count
        reset    = $false
        ok       = $telCacheOk
    }
}

# TEAMWORKAI-CHAT-RULES1: формирует дефолтную конфигурацию правил из текущих файлов папки правил.
# По умолчанию сканируется папка .clinerules рабочего пространства.
# Принудительные (forced): 00-workspace-boundary.md, INDEX.md, 01-memory-bank-protocol.md.
# Остальные - динамические (dynamic).
function Get-DefaultRulesConfig {
    param([string]$Root)
    $rulesDir = Join-Path $Root '.clinerules'
    $directories = @()
    if (Test-Path -LiteralPath $rulesDir -PathType Container) {
        $files = @()
        foreach ($file in (Get-ChildItem -LiteralPath $rulesDir -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object -Property Name)) {
            $name = $file.Name
            $mode = 'dynamic'
            if (@('00-workspace-boundary.md', 'INDEX.md', '01-memory-bank-protocol.md') -contains $name) {
                $mode = 'forced'
            }
            $files += @{ name = $name; mode = $mode }
        }
        $directories += @{
            name = '.clinerules'
            path = $rulesDir
            files = @($files)
        }
    }
    return @{
        version = 1
        prior_lines = 10000
        directories = @($directories)
    }
}

# TEAMWORKAI-CHAT-RULES1: читает конфигурацию правил из JSON-файла. Если файла нет - возвращает дефолт.
function Read-RulesConfig {
    # TWAI-RUNTIME-LAYOUT2: основной путь - chat\chat_rules_config.json (схема v2);
    # если его ещё нет, пробуем legacy-место в корне namespace (read-old-write-new).
    if ([string]::IsNullOrWhiteSpace($script:RulesConfigPath)) { return $null }
    if (-not (Test-Path -LiteralPath $script:RulesConfigPath -PathType Leaf)) {
        try {
            $legacyRulesPath = Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) 'chat_rules_config.json'
            if (-not [string]::IsNullOrWhiteSpace($legacyRulesPath) -and (Test-Path -LiteralPath $legacyRulesPath -PathType Leaf)) { $script:RulesConfigPath = $legacyRulesPath }
        } catch { }
    }
    if (-not (Test-Path -LiteralPath $script:RulesConfigPath -PathType Leaf)) {
        $default = Get-DefaultRulesConfig -Root $script:State.WorkspaceRoot
        return $default
    }
    try {
        $raw = [System.IO.File]::ReadAllText($script:RulesConfigPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return Get-DefaultRulesConfig -Root $script:State.WorkspaceRoot
        }
        $data = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $data -or $null -eq $data.directories) {
            return Get-DefaultRulesConfig -Root $script:State.WorkspaceRoot
        }
        return $data
    }
    catch {
        Write-Host ('[CHAT] Не удалось прочитать конфиг правил, использую дефолт: {0}' -f $_.Exception.Message)
        return Get-DefaultRulesConfig -Root $script:State.WorkspaceRoot
    }
}

# TEAMWORKAI-CHAT-RULES1: сохраняет конфигурацию правил в JSON-файл (UTF-8 without BOM).
function Write-RulesConfig {
    param([object]$Config)
    # TWAI-RUNTIME-LAYOUT2: пишем всегда в chat\ (схема v2), независимо от
    # того, откуда Read-RulesConfig взял legacy-файл (read-old-write-new).
    $script:RulesConfigPath = Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) 'chat_rules_config.json'
    if ([string]::IsNullOrWhiteSpace($script:RulesConfigPath)) { throw 'RulesConfigPath не задан.' }
    $dir = Split-Path -Parent $script:RulesConfigPath
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }
    $json = ConvertTo-Json -InputObject $Config -Depth 5 -Compress
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($json)
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.File]::Open($script:RulesConfigPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, $share)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush() } finally { $fs.Dispose() }
    Write-Host ('[CHAT] Конфигурация правил сохранена: {0}' -f $script:RulesConfigPath)
}

# TWAI-CHAT-PRIORCAP2: лимит строк архива беседы (F5) из chat_rules_config.json
# (переключатель "Архив беседы" в окне настроек, поле prior_lines). Whitelist
# {10000, 50000, 100000}: отсутствующее/чужое значение -> дефолт 10000.
# Обновляет $script:MaxPriorLines и возвращает применённый лимит. Вызывается
# перед каждым чтением архива (Read-ChatPriorLogDelta) и в POST
# /api/rules-config - смена настройки применяется без перезапуска сервера.
function Get-ChatPriorLinesLimit {
    param([object]$Config)
    $limit = 10000
    try {
        if ($null -eq $Config) { $Config = Read-RulesConfig }
        $hasValue = $false
        $rawValue = $null
        if ($null -ne $Config) {
            if ($Config -is [System.Collections.Hashtable]) {
                if ($Config.ContainsKey('prior_lines')) { $hasValue = $true; $rawValue = $Config['prior_lines'] }
            }
            else {
                $priorProp = $Config.PSObject.Properties['prior_lines']
                if ($null -ne $priorProp) { $hasValue = $true; $rawValue = $priorProp.Value }
            }
        }
        if ($hasValue -and $null -ne $rawValue) {
            $parsedPrior = 0
            if ([int]::TryParse([string]$rawValue, [ref]$parsedPrior) -and @(10000, 50000, 100000) -contains $parsedPrior) {
                $limit = $parsedPrior
            }
        }
    }
    catch { }
    $script:MaxPriorLines = $limit
    return $limit
}

function Get-ChatSessionConfigForClient {
    # TEAMWORKAI-CHAT-CFG2: конфиг сессии для клиента. Если у активного прогона
    # нет chat_session.json (обычный прогон) - отдаём последний виденный конфиг
    # task-wait с пометкой prefill_cached: значения $Root / $EntryPoint остаются
    # видимыми и не сбрасываются в пустоту; редактирование при этом закрыто.
    $session = Read-ChatSessionConfigFile
    if ($null -ne $session) {
        try { $script:State.LastSessionConfig = ($session | ConvertTo-Json -Depth 8 -Compress) } catch { }
        return @{ Session = $session; Source = 'current' }
    }
    if (-not [string]::IsNullOrEmpty([string]$script:State.LastSessionConfig)) {
        try {
            $clone = $script:State.LastSessionConfig | ConvertFrom-Json
            Add-Member -InputObject $clone -MemberType NoteProperty -Name 'prefill_cached' -Value $true -Force
            return @{ Session = $clone; Source = 'cached' }
        }
        catch { }
    }
    return @{ Session = $null; Source = 'none' }
}

function Read-ChatPriorLogDelta {
    # TEAMWORKAI-CHAT-HIST1: tail-чтение журнала прошлых сессий. EndOffset -
    # текущий размер файла: клиент прыгает на него при смене сессии, потому что
    # архив сменившейся сессии уже показан в её ленте.
    param([long]$Offset)
    # TWAI-CHAT-PRIORCAP2: свежий лимит из конфига перед КАЖДЫМ чтением архива
    # (смена настройки применяется сразу). [void] - чтобы возвращаемое значение
    # не попало в выходной поток функции (см. TWAI-CHAT-PRIORFILTER2).
    [void](Get-ChatPriorLinesLimit)
    # TWAI-CHAT-PRIORCACHE1 (P8, "до фазы 5"): полное чтение (Offset=0, F5)
    # отдается из кэша, пока размер+mtime prior-лога не изменились - повторные
    # F5 не перечитывают многомегабайтный лог. Ключ включает пересоздание файла.
    $priorFileKey = ''
    try {
        if (Test-Path -LiteralPath $script:State.PriorLogPath -PathType Leaf) {
            $priorFileInfo = Get-Item -LiteralPath $script:State.PriorLogPath -ErrorAction Stop
            # TWAI-CHAT-PRIORCAP2: лимит в ключе кэша - иначе смена настройки
            # без перезаписи лога отдает старый усечённый хвост из кэша.
            $priorFileKey = [string]$priorFileInfo.Length + '|' + $priorFileInfo.LastWriteTimeUtc.Ticks + '|' + [string]$script:MaxPriorLines
        }
    }
    catch { $priorFileKey = '' }
    if ($Offset -eq 0L -and $priorFileKey -ne '' -and
        $script:PriorLogCacheKey -eq $priorFileKey -and $null -ne $script:PriorLogCache) {
        return $script:PriorLogCache.Clone()
    }
    # TWAI-CHAT-PRIORCAP2: полное чтение (Offset=0, F5) идёт с бюджетом
    # MaxFirstReadBytes (10 МБ) - иначе опция "100 000 строк" (~9,2 МБ)
    # упирается в 8 МБ дельты и верх архива теряется молча.
    $priorReadMaxBytes = $script:MaxDeltaBytes
    if ($Offset -eq 0L) { $priorReadMaxBytes = $script:MaxFirstReadBytes }
    $result = Read-ChatTailDelta -Path $script:State.PriorLogPath -Offset $Offset -MaxBytes $priorReadMaxBytes -PreviousCreatedUtc $script:State.PriorLogCreatedUtc
    $script:State.PriorLogCreatedUtc = $result.CreatedUtc
    # TWAI-CHAT-INVESTIGATION1 (S2.4): recycled-прогоны из prior-лога не
    # отдаются - F5 не воскрешает удалённые облака.
    # TWAI-CHAT-PRIORFILTER2: PowerShell unrolls function output; empty filter
    # result becomes $null, and @($null) -> [null] element in poll priorLines
    # (client crash "reading 'match'"). Guard: null -> empty array.
    $filteredPriorLines = Filter-ChatPriorLogByRecycled -Lines @($result.Lines)
    if ($null -eq $filteredPriorLines) { $filteredPriorLines = @() }
    $result.Lines = @($filteredPriorLines)
    # TWAI-CHAT-PRIORCAP1: свежий клиент (F5) получает не весь архив, а последние
    # MaxPriorLines строк - иначе опрос с двадцатью тысячами строк фризит вкладку.
    $priorTruncated = $false
    $priorMaxLines = [int]$script:MaxPriorLines
    if ($priorMaxLines -gt 0 -and @($result.Lines).Count -gt $priorMaxLines) {
        $result.Lines = @($result.Lines | Select-Object -Last $priorMaxLines)
        $priorTruncated = $true
    }
    $endOffset = [long]$result.NewOffset
    try {
        if (Test-Path -LiteralPath $script:State.PriorLogPath -PathType Leaf) {
            $endOffset = [long](Get-Item -LiteralPath $script:State.PriorLogPath -ErrorAction Stop).Length
        }
    }
    catch { }
    $finalResult = @{
        Lines = @($result.Lines)
        NewOffset = [long]$result.NewOffset
        EndOffset = [long]$endOffset
        Reset = [bool]$result.Reset
        Truncated = [bool]$priorTruncated
        ReadError = [string]$result.ReadError
    }
    # TWAI-CHAT-PRIORCACHE1: кэшируем только полное чтение (Offset=0).
    if ($Offset -eq 0L -and $priorFileKey -ne '') {
        $script:PriorLogCacheKey = $priorFileKey
        $script:PriorLogCache = $finalResult
    }
    return $finalResult
}

# ===================== CHAT LEDGER (TWAI-CHAT-LEDGER1) =======================
# Шаг S1 плана PLAN-ChatSessionLifecycle: единый реестр сообщений.
# Файл: <RuntimeRoot>\chat\chat_ledger.jsonl (append-only; единственный писатель
# - чат-сервер). Записи: user_msg / delivery / delete / session (+ generation).
# Каскад актуальности (B.3): удаление USER-сообщения делает неактуальными все
# записи реестра с ts_utc позже удалённого; клиент рисует их серыми.
$script:Ledger = @{
    Messages         = @{}   # message_id -> @{ ts_utc; run_id; model; text; state; delivered_to }
    Deletes          = @{}   # message_id -> ts_utc (tombstone)
    Deliveries       = @{}   # message_id|model|round -> @{ ... }
    Sessions         = @{}   # run_id|model -> @{ ts_utc; run_id; model; dir_a; dir_b; state }
    SeenDeliveryKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
}

# TWAI-CHAT-LEDGER2 (fix clear-bin v2): полный сброс in-memory реестра.
# "Очистить корзину" пересоздаёт файл ledger (новая generation), но старые
# tombstone'ы в $script:Ledger.Deletes переживали очистку, и каскад
# Get-ChatLedgerCascadeInfo помечал все новые сообщения/сессии как stale
# ("Не актуально. Более раннее сообщение было удалено."). Сброс по образцу
# переключения workspace (см. блок WSPACE выше).
function Reset-ChatLedgerState {
    $script:Ledger = @{
        Messages         = @{}   # message_id -> @{ ts_utc; run_id; model; text; state; delivered_to }
        Deletes          = @{}   # message_id -> ts_utc (tombstone)
        Deliveries       = @{}   # message_id|model|round -> @{ ... }
        Sessions         = @{}   # run_id|model -> @{ ts_utc; run_id; model; dir_a; dir_b; state }
        SeenDeliveryKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    }
    $script:State.LedgerDelta = @()
}

function Get-ChatLedgerPath {
    # TWAI-CHAT-LEDGER1 (Runtime Root v2): ledger живёт в chat\.
    return (Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) 'chat_ledger.jsonl')
}

function Add-ChatLedgerRecord {
    # Append-only запись. Ошибки не фатальны: реестр не должен ломать отправку.
    param([hashtable]$Record)
    try {
        $ledgerPath = Get-ChatLedgerPath
        $ledgerDir = Split-Path -Parent $ledgerPath
        if (-not (Test-Path -LiteralPath $ledgerDir -PathType Container)) { [void][System.IO.Directory]::CreateDirectory($ledgerDir) }
        $ledgerJson = ConvertTo-Json -InputObject $Record -Depth 6 -Compress
        $ledgerBytes = $script:Utf8NoBom.GetBytes($ledgerJson + "`n")
        $ledgerShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $ledgerFs = [System.IO.File]::Open($ledgerPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $ledgerShare)
        try { $ledgerFs.Write($ledgerBytes, 0, $ledgerBytes.Length); $ledgerFs.Flush() } finally { $ledgerFs.Dispose() }
    }
    catch {
        Write-Host ('[CHAT] LEDGER: запись не сохранена: {0}' -f $_.Exception.Message)
    }
}

function ConvertFrom-ChatLedgerJsonLine {
    param([string]$Line)
    try {
        $parsed = $Line | ConvertFrom-Json -ErrorAction Stop
        $hash = @{}
        foreach ($prop in $parsed.PSObject.Properties) { $hash[$prop.Name] = $prop.Value }
        return $hash
    }
    catch { return $null }
}

function Update-ChatLedgerFromRecord {
    # Разбор записи ledger во внутреннее состояние (in-memory).
    param([hashtable]$Record)
    if ($null -eq $Record) { return }
    $kind = [string]$Record['kind']
    if ($kind -eq 'generation') {
        # TWAI-CHAT-LEDGER2: generation-запись (clear-bin v2) открывает новую
        # эпоху реестра - вся предшествующая память стирается.
        # Самовосстановление: разбор любой generation-записи (перечитка
        # Initialize-ChatLedger или дельта Read-ChatLedgerDelta) сбрасывает
        # состояние даже без перезапуска сервера.
        Reset-ChatLedgerState
    }
    elseif ($kind -eq 'user_msg') {
        $msgId = [string]$Record['message_id']
        if (-not [string]::IsNullOrWhiteSpace($msgId) -and -not $script:Ledger.Messages.ContainsKey($msgId)) {
            $script:Ledger.Messages[$msgId] = @{
                ts_utc       = [string]$Record['ts_utc']
                run_id       = [string]$Record['run_id']
                model        = [string]$Record['model']
                text         = [string]$Record['text']
                state        = [string]$Record['state']
                delivered_to = [System.Collections.Generic.List[string]]::new()
            }
        }
    }
    elseif ($kind -eq 'delete') {
        $msgId = [string]$Record['message_id']
        if (-not [string]::IsNullOrWhiteSpace($msgId) -and -not $script:Ledger.Deletes.ContainsKey($msgId)) {
            $script:Ledger.Deletes[$msgId] = [string]$Record['ts_utc']
        }
    }
    elseif ($kind -eq 'delivery') {
        $msgId = [string]$Record['message_id']
        $deliveryModel = [string]$Record['model']
        $deliveryKey = $msgId + '|' + $deliveryModel + '|' + ([string]$Record['round'])
        if (-not [string]::IsNullOrWhiteSpace($msgId) -and -not $script:Ledger.SeenDeliveryKeys.Contains($deliveryKey)) {
            $script:Ledger.SeenDeliveryKeys.Add($deliveryKey) | Out-Null
            $script:Ledger.Deliveries[$deliveryKey] = @{ message_id = $msgId; model = $deliveryModel; round = [string]$Record['round']; status = [string]$Record['status']; ts = [string]$Record['ts'] }
            if ($script:Ledger.Messages.ContainsKey($msgId)) {
                $ledgerMsg = $script:Ledger.Messages[$msgId]
                if (-not $ledgerMsg.delivered_to.Contains($deliveryModel)) { $ledgerMsg.delivered_to.Add($deliveryModel) }
            }
        }
    }
    elseif ($kind -eq 'session') {
        $sessionKey = ([string]$Record['run_id']) + '|' + ([string]$Record['model'])
        if (-not $script:Ledger.Sessions.ContainsKey($sessionKey)) {
            $script:Ledger.Sessions[$sessionKey] = @{
                ts_utc = [string]$Record['ts_utc']
                run_id = [string]$Record['run_id']
                model  = [string]$Record['model']
                dir_a  = [string]$Record['dir_a']
                dir_b  = [string]$Record['dir_b']
                state  = [string]$Record['state']
            }
        }
        elseif ([string]$Record['state'] -eq 'recycled') {
            $script:Ledger.Sessions[$sessionKey].state = 'recycled'
        }
    }
    elseif ($kind -eq 'recycle') {
        $sessionKey = ([string]$Record['run_id']) + '|' + ([string]$Record['model'])
        if ($script:Ledger.Sessions.ContainsKey($sessionKey)) {
            $script:Ledger.Sessions[$sessionKey].state = 'recycled'
        }
    }
}

function Initialize-ChatLedger {
    # Стартовая загрузка ledger (полный файл): tombstone'ы и каскад работают
    # сразу после перезапуска чат-сервера; дедупликация delivery переживает рестарт.
    # TWAI-CHAT-LEDGER2: полная перечитка = пересборка состояния с нуля. Без
    # сброса старые tombstone'ы из памяти переживали clear-bin (файл пересоздан,
    # память - нет), и каскад помечал все новые записи "Не актуально".
    Reset-ChatLedgerState
    $script:State.LedgerOffset = [long]0
    $script:State.LedgerDelta = @()
    $ledgerPath = Get-ChatLedgerPath
    if (-not (Test-Path -LiteralPath $ledgerPath -PathType Leaf)) { return }
    try {
        $ledgerInfo = Get-Item -LiteralPath $ledgerPath -ErrorAction Stop
        # Примечание: CreationTimeUtc сознательно НЕ используется - на Linux
        # оно меняется при каждой дописи (ctime) и давало бы ложные Reset.
        $ledgerLines = Read-ChatSnapshotFileLines -Path $ledgerPath -MaxBytes $script:MaxFirstReadBytes
        foreach ($ledgerLine in $ledgerLines) {
            Update-ChatLedgerFromRecord -Record (ConvertFrom-ChatLedgerJsonLine -Line $ledgerLine)
        }
        $script:State.LedgerOffset = [long]$ledgerInfo.Length
    }
    catch {
        Write-Host ('[CHAT] LEDGER: стартовая загрузка пропущена: {0}' -f $_.Exception.Message)
    }
}

function Read-ChatLedgerDelta {
    # Tail-чтение новых записей; записи разбираются в in-memory и запоминаются
    # как дельта для ближайшего опроса клиента. CreationTime сознательно не
    # отслеживается: дописи не должны выглядеть пересозданием файла.
    $ledgerResult = Read-ChatTailDelta -Path (Get-ChatLedgerPath) -Offset ([long]$script:State.LedgerOffset) -MaxBytes $script:MaxDeltaBytes -PreviousCreatedUtc $null
    $ledgerWasReset = [bool]$ledgerResult.Reset
    $script:State.LedgerOffset = [long]$ledgerResult.NewOffset
    if ($ledgerWasReset) {
        # Ledger пересоздан (новая generation после clear-bin v2) или усечён:
        # состояние перечитывается целиком; дельту клиенту не отдаём - он
        # получает актуальный каскад через deletedMessageIds/staleSessions.
        Initialize-ChatLedger
        $script:State.LedgerDelta = @()
        return
    }
    $ledgerDeltaList = [System.Collections.Generic.List[object]]::new()
    $ledgerSawGeneration = $false
    foreach ($ledgerLine in @($ledgerResult.Lines)) {
        $ledgerRecord = ConvertFrom-ChatLedgerJsonLine -Line $ledgerLine
        if ($null -eq $ledgerRecord) { continue }
        if ([string]$ledgerRecord['kind'] -eq 'generation') { $ledgerSawGeneration = $true }
        Update-ChatLedgerFromRecord -Record $ledgerRecord
        $ledgerDeltaList.Add($ledgerRecord)
    }
    if ($ledgerSawGeneration) {
        # TWAI-CHAT-LEDGER2: generation в дельте - реестр уже пересобран в памяти
        # (см. Update-ChatLedgerFromRecord); клиенту старые записи не отдаём -
        # актуальный каскад он получит через deletedMessageIds/staleSessions.
        Initialize-ChatLedger
        return
    }
    $script:State.LedgerDelta = @($ledgerDeltaList)
}

function ConvertTo-ChatLedgerDateTime {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    try {
        return [datetime]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
    }
    catch { return $null }
}

function Get-ChatEarliestDeleteUtc {
    $earliestDelete = $null
    foreach ($deleteTs in $script:Ledger.Deletes.Values) {
        $deleteDt = ConvertTo-ChatLedgerDateTime -Value ([string]$deleteTs)
        if ($null -eq $deleteDt) { continue }
        if ($null -eq $earliestDelete -or $deleteDt -lt $earliestDelete) { $earliestDelete = $deleteDt }
    }
    return $earliestDelete
}

function Get-ChatLedgerCascadeInfo {
    # Каскад актуальности (S1): всё, что по времени позже самого раннего
    # tombstone, помечается неактуальным. Recycled-сессии (S2) - тоже.
    $earliestDelete = Get-ChatEarliestDeleteUtc
    $deletedIds = [System.Collections.Generic.List[string]]::new()
    foreach ($deleteId in $script:Ledger.Deletes.Keys) { $deletedIds.Add([string]$deleteId) }
    $staleMessageIds = [System.Collections.Generic.List[string]]::new()
    $staleSessions = [System.Collections.Generic.List[object]]::new()
    foreach ($msgEntry in $script:Ledger.Messages.GetEnumerator()) {
        $msgId = [string]$msgEntry.Key
        if ($script:Ledger.Deletes.ContainsKey($msgId)) { continue }
        if ($null -eq $earliestDelete) { continue }
        $msgDt = ConvertTo-ChatLedgerDateTime -Value ([string]$msgEntry.Value.ts_utc)
        if ($null -ne $msgDt -and $msgDt -gt $earliestDelete) { $staleMessageIds.Add($msgId) }
    }
    foreach ($sessionEntry in $script:Ledger.Sessions.GetEnumerator()) {
        $session = $sessionEntry.Value
        $isRecycled = ([string]$session.state -eq 'recycled')
        $sessionStale = $isRecycled
        if (-not $sessionStale -and $null -ne $earliestDelete) {
            $sessionDt = ConvertTo-ChatLedgerDateTime -Value ([string]$session.ts_utc)
            if ($null -ne $sessionDt -and $sessionDt -gt $earliestDelete) { $sessionStale = $true }
        }
        if ($sessionStale) {
            $staleSessions.Add(@{ run_id = [string]$session.run_id; model = [string]$session.model; dir_a = [string]$session.dir_a; dir_b = [string]$session.dir_b })
        }
    }
    return @{
        DeletedMessageIds = @($deletedIds)
        StaleMessageIds   = @($staleMessageIds)
        StaleSessions     = @($staleSessions)
    }
}

# ================= INVESTIGATIONS MANIFEST (TWAI-CHAT-INVESTIGATION1) ========
# Шаг S2 плана PLAN-ChatSessionLifecycle: реестр расследований.
# Файл: <RuntimeRoot>\chat\chat_investigations.json. Для каждой пары
# (run_id, model): dir_a (runs-дерево), dir_b (bridge\<RunId>\<model>),
# run_level_dir, state (active|finished|recycled|stale), recycled_utc, stale.
$script:Investigations = @{
    Items = @{}   # run_id|model -> @{ run_id; model; dir_a; dir_b; run_level_dir; state; recycled_utc; stale }
    Order = [System.Collections.Generic.List[string]]::new()
}

function Get-ChatInvestigationsPath {
    # TWAI-CHAT-INVESTIGATION1 (Runtime Root v2): manifest в chat\.
    return (Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) 'chat_investigations.json')
}

function Read-ChatInvestigationsManifest {
    # Возвращает hashtable-словарь записей; ошибки чтения - пустой manifest.
    $result = @{}
    try {
        $manifestPath = Get-ChatInvestigationsPath
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $result }
        $raw = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $result }
        $data = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $data -or $null -eq $data.investigations) { return $result }
        foreach ($entry in @($data.investigations)) {
            $key = ([string]$entry.run_id) + '|' + ([string]$entry.model)
            if ([string]::IsNullOrWhiteSpace(($key -replace '\|', ''))) { continue }
            $result[$key] = @{
                run_id        = [string]$entry.run_id
                model         = [string]$entry.model
                dir_a         = [string]$entry.dir_a
                dir_b         = [string]$entry.dir_b
                run_level_dir = [string]$entry.run_level_dir
                state         = [string]$entry.state
                recycled_utc  = [string]$entry.recycled_utc
                stale         = [bool]$entry.stale
            }
        }
    }
    catch {
        Write-Host ('[CHAT] INVESTIGATIONS: manifest не прочитан: {0}' -f $_.Exception.Message)
    }
    return $result
}

function Write-ChatInvestigationsManifest {
    # Полная перезапись manifest из in-memory состояния (малый объём).
    try {
        $manifestPath = Get-ChatInvestigationsPath
        $manifestDir = Split-Path -Parent $manifestPath
        if (-not (Test-Path -LiteralPath $manifestDir -PathType Container)) { [void][System.IO.Directory]::CreateDirectory($manifestDir) }
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($manifestKey in $script:Investigations.Order) {
            if (-not $script:Investigations.Items.ContainsKey($manifestKey)) { continue }
            $items.Add($script:Investigations.Items[$manifestKey])
        }
        $manifestRecord = [ordered]@{
            schema         = 1
            updated_utc    = [DateTime]::UtcNow.ToString('o')
            investigations = @($items)
        }
        $manifestJson = ConvertTo-Json -InputObject $manifestRecord -Depth 6
        $manifestBytes = $script:Utf8NoBom.GetBytes($manifestJson)
        $manifestShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $manifestFs = [System.IO.File]::Open($manifestPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, $manifestShare)
        try { $manifestFs.Write($manifestBytes, 0, $manifestBytes.Length); $manifestFs.Flush() } finally { $manifestFs.Dispose() }
    }
    catch {
        Write-Host ('[CHAT] INVESTIGATIONS: manifest не записан: {0}' -f $_.Exception.Message)
    }
}

function Initialize-ChatInvestigations {
    $script:Investigations.Items = Read-ChatInvestigationsManifest
    $script:Investigations.Order = [System.Collections.Generic.List[string]]::new()
    foreach ($initKey in $script:Investigations.Items.Keys) { $script:Investigations.Order.Add([string]$initKey) }
}

function Update-ChatInvestigationManifest {
    # Upsert записи расследования при discovery транскриптов (S2.1).
    param(
        [string]$RunId, [string]$Model, [string]$DirA, [string]$DirB,
        [string]$RunLevelDir, [string]$State = 'active'
    )
    try {
        if ([string]::IsNullOrWhiteSpace($RunId) -or [string]::IsNullOrWhiteSpace($Model)) { return }
        $manifestKey = $RunId + '|' + $Model
        if ($script:Investigations.Items.ContainsKey($manifestKey)) {
            $entry = $script:Investigations.Items[$manifestKey]
            if ([string]$entry.state -ne 'recycled') {
                $entry.dir_a = [string]$DirA
                $entry.dir_b = [string]$DirB
                $entry.run_level_dir = [string]$RunLevelDir
                $entry.state = [string]$State
            }
        }
        else {
            $script:Investigations.Items[$manifestKey] = @{
                run_id        = [string]$RunId
                model         = [string]$Model
                dir_a         = [string]$DirA
                dir_b         = [string]$DirB
                run_level_dir = [string]$RunLevelDir
                state         = [string]$State
                recycled_utc  = ''
                stale         = $false
            }
            $script:Investigations.Order.Add($manifestKey)
        }
        Write-ChatInvestigationsManifest
    }
    catch {
        Write-Host ('[CHAT] INVESTIGATIONS: upsert не выполнен: {0}' -f $_.Exception.Message)
    }
}

function Set-ChatInvestigationRecycled {
    param([string]$RunId, [string]$Model, [string]$RecycledUtc)
    $manifestKey = $RunId + '|' + $Model
    if (-not $script:Investigations.Items.ContainsKey($manifestKey)) {
        $script:Investigations.Items[$manifestKey] = @{
            run_id = [string]$RunId; model = [string]$Model; dir_a = ''; dir_b = ''
            run_level_dir = ''; state = 'recycled'; recycled_utc = [string]$RecycledUtc; stale = $false
        }
        $script:Investigations.Order.Add($manifestKey)
    }
    else {
        $entry = $script:Investigations.Items[$manifestKey]
        $entry.state = 'recycled'
        $entry.recycled_utc = [string]$RecycledUtc
    }
    Write-ChatInvestigationsManifest
}

function Get-ChatRecycledKeySet {
    # Ключи (run_id|model) recycled-расследований - для фильтрации prior-лога.
    $recycledKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($itemEntry in $script:Investigations.Items.GetEnumerator()) {
        if ([string]$itemEntry.Value.state -eq 'recycled') {
            [void]$recycledKeys.Add([string]$itemEntry.Key)
            [void]$recycledKeys.Add(([string]$itemEntry.Key -replace '\|.*$', '|'))
        }
    }
    return $recycledKeys
}

function Get-ChatPriorDividerKey {
    # Разбор разделителя сессий prior-лога:
    # '[HH:mm:ss] #SYSTEM -- запуск <runId> - модель <model> --'.
    param([string]$Line)
    if ($Line -match '#SYSTEM\s+--\s+запуск\s+(\S+?)(?:\s+-\s+модель\s+(.+?))?\s*--\s*$') {
        $dividerRunId = $Matches[1]
        $dividerModel = ''
        if ($Matches.Count -gt 2 -and $Matches[2]) { $dividerModel = $Matches[2] }
        return @{ RunId = $dividerRunId; Model = $dividerModel }
    }
    return $null
}

function Filter-ChatPriorLogByRecycled {
    # TWAI-CHAT-INVESTIGATION1 (S2.4): строки recycled-прогонов не отдаются
    # клиенту - F5 не воскрешает удалённые облака. Границы - divider'ы.
    param([string[]]$Lines)
    $recycledKeySet = Get-ChatRecycledKeySet
    if ($recycledKeySet.Count -eq 0) { return ,$Lines }
    $priorOut = [System.Collections.Generic.List[string]]::new()
    $priorSkipping = $false
    foreach ($priorLine in @($Lines)) {
        $dividerInfo = Get-ChatPriorDividerKey -Line $priorLine
        if ($null -ne $dividerInfo) {
            $dividerKey = ([string]$dividerInfo.RunId) + '|' + ([string]$dividerInfo.Model)
            $priorSkipping = ($recycledKeySet.Contains($dividerKey) -or $recycledKeySet.Contains(([string]$dividerInfo.RunId + '|')))
            if (-not $priorSkipping) { $priorOut.Add($priorLine) }
            continue
        }
        if ($priorSkipping) { continue }
        $priorOut.Add($priorLine)
    }
    return ,@($priorOut)
}

function Get-ChatRunIdFromOutName {
    # runs\<outName>\<model>: outName = RunId + '-' + профиль (dev/audit/act/taskwait).
    param([string]$OutName)
    if ([string]::IsNullOrWhiteSpace($OutName)) { return '' }
    if ($OutName -match '^(.+?)-(dev|audit[^\\]*|act|taskwait)$') { return $Matches[1] }
    return $OutName
}

function Invoke-ChatRemovedDirectoriesMigration {
    # S2.6 + B.7: разделение сущностей. removedDirectories в
    # chat_rules_config.json - ТОЛЬКО правила (ядро читает для скрытия от
    # модели). Пути расследований (внутри namespace) переезжают в
    # chat_investigations.json как recycled-записи. Миграция - при первом
    # чтении (старт чата), идемпотентно.
    try {
        $runtimeRoot = Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
        if ([string]::IsNullOrWhiteSpace($runtimeRoot)) { return }
        $rulesPath = $script:RulesConfigPath
        if ([string]::IsNullOrWhiteSpace($rulesPath) -or -not (Test-Path -LiteralPath $rulesPath -PathType Leaf)) { return }
        $raw = [System.IO.File]::ReadAllText($rulesPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return }
        $config = $raw | ConvertFrom-Json -ErrorAction Stop
        $removedProp = $config.PSObject.Properties['removedDirectories']
        if ($null -eq $removedProp -or $null -eq $removedProp.Value) { return }
        $runtimeRootNorm = $runtimeRoot.TrimEnd('\').ToLowerInvariant()
        $keptList = [System.Collections.Generic.List[string]]::new()
        $migratedCount = 0
        foreach ($removedEntry in @($removedProp.Value)) {
            $removedPath = ([string]$removedEntry).Trim()
            if ([string]::IsNullOrWhiteSpace($removedPath)) { continue }
            $removedNorm = $removedPath.TrimEnd('\').ToLowerInvariant()
            if ($removedNorm.StartsWith($runtimeRootNorm, [StringComparison]::OrdinalIgnoreCase)) {
                # Путь расследования (дерево A/bridge/run-level) -> manifest.
                $relativePart = $removedPath.Substring($runtimeRoot.Length).TrimStart('\', '/')
                $pathParts = @($relativePart -split '[\\/]')
                $legacyRunId = ''
                $legacyModel = ''
                if ($pathParts.Count -ge 3 -and $pathParts[0] -ieq 'runs') {
                    $legacyRunId = Get-ChatRunIdFromOutName -OutName $pathParts[1]
                    $legacyModel = $pathParts[2]
                }
                elseif ($pathParts.Count -ge 3 -and $pathParts[0] -ieq 'bridge') {
                    $legacyRunId = $pathParts[1]
                    $legacyModel = $pathParts[2]
                }
                else {
                    $legacyRunId = 'legacy-' + ($migratedCount + 1)
                    $legacyModel = ($pathParts | Select-Object -Last 1)
                }
                Set-ChatInvestigationRecycled -RunId $legacyRunId -Model $legacyModel -RecycledUtc ([DateTime]::UtcNow.ToString('o'))
                $migratedCount++
                continue
            }
            $keptList.Add($removedPath)
        }
        if ($migratedCount -gt 0) {
            $config.removedDirectories = @($keptList)
            $rulesJson = ConvertTo-Json -InputObject $config -Depth 5 -Compress
            $rulesBytes = $script:Utf8NoBom.GetBytes($rulesJson)
            $rulesShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $rulesFs = [System.IO.File]::Open($rulesPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, $rulesShare)
            try { $rulesFs.Write($rulesBytes, 0, $rulesBytes.Length); $rulesFs.Flush() } finally { $rulesFs.Dispose() }
            Write-Host ('[CHAT] INVESTIGATIONS: миграция removedDirectories -> manifest: {0} записей.' -f $migratedCount)
        }
    }
    catch {
        Write-Host ('[CHAT] INVESTIGATIONS: миграция removedDirectories пропущена: {0}' -f $_.Exception.Message)
    }
}

# TWAI-CHAT-INVESTIGATION1: стартовая загрузка manifest + миграция
# removedDirectories (расследования переезжают из конфига правил).
Initialize-ChatInvestigations
Invoke-ChatRemovedDirectoriesMigration

# TWAI-CHAT-LEDGER1: стартовая загрузка реестра до первого опроса.
Initialize-ChatLedger

function Invoke-ChatPollApi {
    param($Query)
    [long]$transcriptOffset = 0L
    [long]$userOffset = 0L
    [long]$deliveryOffset = 0L
    [long]$priorOffset = 0L
    [void][long]::TryParse([string]$Query['offset'], [ref]$transcriptOffset)
    [void][long]::TryParse([string]$Query['uoffset'], [ref]$userOffset)
    [void][long]::TryParse([string]$Query['doffset'], [ref]$deliveryOffset)
    [void][long]::TryParse([string]$Query['poffset'], [ref]$priorOffset)
    if ($transcriptOffset -lt 0L) { $transcriptOffset = 0L }
    if ($userOffset -lt 0L) { $userOffset = 0L }
    if ($deliveryOffset -lt 0L) { $deliveryOffset = 0L }
    if ($priorOffset -lt 0L) { $priorOffset = 0L }

    $pathStatus = Update-ChatPaths
    $sessionData = Get-ChatSessionConfigForClient
    $priorResult = Read-ChatPriorLogDelta -Offset $priorOffset
    # TEAMWORKAI-CHAT-HIST1: хвост прошлой сессии, который активный клиент ещё
    # не показал (записан между его последним опросом и сменой сессии). Считается
    # от офсетов самого клиента, поэтому дублей не будет.
    $carryLines = @()
    if ($pathStatus.Changed -and $null -ne $script:State.LastSwitch) {
        try {
            $oldTranscriptPath = [string]$script:State.LastSwitch.OldTranscriptPath
            $oldCarryUserPath = Join-Path (Split-Path -Parent $oldTranscriptPath) 'user_chat.txt'
            $carryTranscriptTail = (Read-ChatTailDelta -Path $oldTranscriptPath -Offset $transcriptOffset -MaxBytes $script:MaxDeltaBytes -PreviousCreatedUtc $null).Lines
            $carryUserTail = (Read-ChatTailDelta -Path $oldCarryUserPath -Offset $userOffset -MaxBytes $script:MaxDeltaBytes -PreviousCreatedUtc $null).Lines
            $carryLines = Merge-ChatSnapshotLines -TranscriptLines $carryTranscriptTail -UserLines $carryUserTail
            if ($null -eq $carryLines) { $carryLines = @() }
        }
        catch { $carryLines = @() }
    }
    if (-not $pathStatus.Found) {
        # TWAI-CHAT-LEDGER1: реестр работает и без активной сессии.
        Read-ChatLedgerDelta
        $cascadeInfo = Get-ChatLedgerCascadeInfo
        return @{
            ok = $true; found = $false; sourceId = $script:State.TranscriptPath
            model = $script:State.Model; runId = $script:State.RunId; runDir = $script:State.RunDir
            transcriptCreatedUtc = $null
            runFinished = $false; recentActivity = $false; lastActivityAgeSeconds = $null
            transcriptReset = [bool]$pathStatus.Changed; userReset = [bool]$pathStatus.Changed
            offset = [long]$transcriptOffset; uoffset = [long]$userOffset; doffset = [long]$deliveryOffset
            priorLines = $priorResult.Lines; priorOffset = $priorResult.NewOffset; priorEnd = $priorResult.EndOffset
            priorReset = $priorResult.Reset
            priorTruncated = [bool]$priorResult.Truncated
            carryLines = @($carryLines)
            lines = @(); userLines = @(); deliveries = @(); runState = $null
            ledgerRecords = @($script:State.LedgerDelta)
            ledgerReset = $false
            deletedMessageIds = @($cascadeInfo.DeletedMessageIds)
            staleMessageIds = @($cascadeInfo.StaleMessageIds)
            staleSessions = @($cascadeInfo.StaleSessions)
            session = $sessionData.Session; sessionSource = $sessionData.Source
            truncatedHead = $false; warning = ''
            # TWAI-CHAT-WSPACE1: переключение workspace и баннер для клиента.
            workspaceChanged = ($null -ne $script:State.WorkspaceChangedUtc -and (([DateTime]::UtcNow - $script:State.WorkspaceChangedUtc).TotalSeconds -lt 15))
            workspaceBanner = [string]$script:State.WorkspaceBanner
            workspaceRoot = [string]$script:State.WorkspaceRoot
            loadedModels = (Read-ChatLoadedModels)
        }
    }

    if ($pathStatus.Changed) {
        $transcriptOffset = 0L
        $userOffset = 0L
        $deliveryOffset = 0L
        $script:State.TranscriptCreatedUtc = $null
        $script:State.UserCreatedUtc = $null
        $script:State.DeliveryCreatedUtc = $null
    }

    $transcriptResult = Read-ChatTailDelta -Path $script:State.TranscriptPath -Offset $transcriptOffset -MaxBytes $script:MaxDeltaBytes -PreviousCreatedUtc $script:State.TranscriptCreatedUtc
    $script:State.TranscriptCreatedUtc = $transcriptResult.CreatedUtc
    $userResult = Read-ChatTailDelta -Path $script:State.UserPath -Offset $userOffset -MaxBytes $script:MaxDeltaBytes -PreviousCreatedUtc $script:State.UserCreatedUtc
    $script:State.UserCreatedUtc = $userResult.CreatedUtc
    $deliveryResult = Read-ChatDeliveryLines -Offset $deliveryOffset
    # TWAI-CHAT-LEDGER1: акты доставки дублируются в реестр (учёт сообщений).
    foreach ($deliveryRecord in @($deliveryResult.Records)) {
        try {
            $ledgerDeliveryId = [string]$deliveryRecord.message_id
            if ([string]::IsNullOrWhiteSpace($ledgerDeliveryId)) { continue }
            $ledgerDelivery = @{
                kind       = 'delivery'
                schema     = 1
                message_id = $ledgerDeliveryId
                run_id     = [string]$deliveryRecord.run_id
                model      = [string]$deliveryRecord.model
                round      = [string]$deliveryRecord.round
                status     = [string]$deliveryRecord.status
                ts         = [string]$deliveryRecord.delivered_utc
            }
            Add-ChatLedgerRecord -Record $ledgerDelivery
            Update-ChatLedgerFromRecord -Record $ledgerDelivery
        } catch { }
    }
    # TWAI-CHAT-LEDGER1: дельта реестра + каскад актуальности.
    Read-ChatLedgerDelta
    $cascadeInfo = Get-ChatLedgerCascadeInfo

    # TEAMWORKAI-CHAT-HIST1: тот же файл транскрипта пересоздан (сменилось время
    # создания или размер стал меньше офсета) - клиент сбросит текущую сессию,
    # поэтому USER-журнал и доставки тоже перечитываем с нуля: облачка USER и
    # статус "доставлено" восстановятся вместе с транскриптом.
    if (-not $pathStatus.Changed -and $transcriptResult.Reset) {
        $userResult = Read-ChatTailDelta -Path $script:State.UserPath -Offset 0L -MaxBytes $script:MaxDeltaBytes -PreviousCreatedUtc $null
        $deliveryResult = Read-ChatDeliveryLines -Offset 0L
    }

    if ($pathStatus.Changed -or $transcriptResult.Reset) {
        $script:State.RunFinished = $false
    }
    foreach ($line in $transcriptResult.Lines) {
        if ($line -match '#AGENT\s+.*Модель.*завершен[ао]?') { $script:State.RunFinished = $true }
    }

    # chat_run_state.json - основной источник статуса запуска.
    $runState = Read-ChatRunStateFile
    $script:State.RunState = $runState
    if ($null -ne $runState -and [string]$runState.status -eq 'finished') {
        $script:State.RunFinished = $true
    }

    $lastWriteUtc = $null
    $lastAgeSeconds = $null
    $recentActivity = $false
    try {
        $currentInfo = Get-Item -LiteralPath $script:State.TranscriptPath -ErrorAction Stop
        $lastWriteUtc = $currentInfo.LastWriteTimeUtc
        $age = ([DateTime]::UtcNow - $lastWriteUtc).TotalSeconds
        if ($age -lt 0) { $age = 0 }
        $lastAgeSeconds = [int][Math]::Floor($age)
        $recentActivity = ($age -le $script:AliveSeconds)
        $script:State.LastActivityUtc = $lastWriteUtc
    }
    catch { $recentActivity = $false }

    # TWAI-CHAT-TIMERS1 (S1): время создания live_transcript.txt уходит клиенту
    # как абсолютное начало чата (не зависит от смены суток, в отличие от
    # времени в строках транскрипта).
    $transcriptCreatedUtcText = $null
    if ($transcriptResult.CreatedUtc -is [DateTime]) {
        $transcriptCreatedUtcText = $transcriptResult.CreatedUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    }

    $warnings = @()
    if (-not [string]::IsNullOrWhiteSpace($transcriptResult.ReadError)) {
        $warnings += ('Транскрипт пока недоступен: ' + $transcriptResult.ReadError)
    }
    if (-not [string]::IsNullOrWhiteSpace($userResult.ReadError)) {
        $warnings += ('Журнал USER пока недоступен: ' + $userResult.ReadError)
    }
    if (-not [string]::IsNullOrWhiteSpace($deliveryResult.ReadError)) {
        $warnings += ('Журнал доставки пока недоступен: ' + $deliveryResult.ReadError)
    }
    if (-not [string]::IsNullOrWhiteSpace($priorResult.ReadError)) {
        $warnings += ('Журнал беседы пока недоступен: ' + $priorResult.ReadError)
    }

    # TWAI-CHAT-USERDELETE1: строки удалённых сообщений не отдаются клиенту
    # - после F5 удалённое не воскресает.
    $filteredUserLines = [System.Collections.Generic.List[string]]::new()
    foreach ($userLineText in @($userResult.Lines)) {
        if ($userLineText -match 'message-id=([0-9a-fA-F\-]{8,64})' -and $script:Ledger.Deletes.ContainsKey($Matches[1])) { continue }
        $filteredUserLines.Add($userLineText)
    }
    return @{
        ok = $true; found = $true
        sourceId = $script:State.TranscriptPath
        model = $script:State.Model; runId = $script:State.RunId; runDir = $script:State.RunDir
        transcriptCreatedUtc = $transcriptCreatedUtcText
        runFinished = [bool]$script:State.RunFinished
        recentActivity = [bool]$recentActivity
        lastActivityAgeSeconds = $lastAgeSeconds
        transcriptReset = [bool]($pathStatus.Changed -or $transcriptResult.Reset)
        userReset = [bool]$userResult.Reset
        deliveryReset = [bool]$deliveryResult.Reset
        offset = [long]$transcriptResult.NewOffset
        uoffset = [long]$userResult.NewOffset
        doffset = [long]$deliveryResult.NewOffset
        priorLines = $priorResult.Lines
        priorOffset = $priorResult.NewOffset
        priorEnd = $priorResult.EndOffset
        priorReset = $priorResult.Reset
        priorTruncated = [bool]$priorResult.Truncated
        carryLines = @($carryLines)
        lines = @($transcriptResult.Lines)
        userLines = @($filteredUserLines)
        deliveries = @($deliveryResult.Records)
        # TWAI-CHAT-LEDGER1: дельты реестра и каскад актуальности для клиента.
        ledgerRecords = @($script:State.LedgerDelta)
        ledgerReset = $false
        deletedMessageIds = @($cascadeInfo.DeletedMessageIds)
        staleMessageIds = @($cascadeInfo.StaleMessageIds)
        staleSessions = @($cascadeInfo.StaleSessions)
        runState = $runState
        session = $sessionData.Session
        sessionSource = $sessionData.Source
        truncatedHead = [bool]$transcriptResult.TruncatedHead
        warning = ($warnings -join ' | ')
        # TWAI-CHAT-WSPACE1: переключение workspace и баннер для клиента.
        workspaceChanged = ($null -ne $script:State.WorkspaceChangedUtc -and (([DateTime]::UtcNow - $script:State.WorkspaceChangedUtc).TotalSeconds -lt 15))
        workspaceBanner = [string]$script:State.WorkspaceBanner
        workspaceRoot = [string]$script:State.WorkspaceRoot
        loadedModels = (Read-ChatLoadedModels)
        # TEAMWORKAI-CHAT-RULES1: конфигурация правил загрузки для клиента.
        rulesConfig = (Read-RulesConfig)
    }
}

function Invoke-ChatRequest {
    param($Context)
    $request = $Context.Request
    $response = $Context.Response
    $path = $request.Url.AbsolutePath
    try {
        if (-not (Test-RequestLoopback -Request $request)) {
            Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'text/plain; charset=utf-8' -Body 'loopback only'
            return
        }
        if ($request.HttpMethod -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
            $page = $script:HtmlPage.Replace('__CHAT_SESSION_TOKEN__', $script:SessionToken)
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'text/html; charset=utf-8' -Body $page
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/poll') {
            # TWAI-TABDEDUP1: каждый опрос - признак живой вкладки браузера.
            $script:State.LastPollUtc = [DateTime]::UtcNow
            $data = Invoke-ChatPollApi -Query $request.QueryString
            # TWAI-TABDEDUP1: одноразовая команда существующей вкладке на перезагрузку.
            if ($null -ne $script:State.RefreshRequestedUtc -and
                (([DateTime]::UtcNow - $script:State.RefreshRequestedUtc).TotalSeconds -lt 10)) {
                $data.refreshRequested = $true
            }
            $script:State.RefreshRequestedUtc = $null
            $json = ConvertTo-Json -InputObject $data -Depth 8 -Compress
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body $json
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/telemetry') {
            # TWAI-CHAT-TELEMETRY1: живая телеметрия для вкладок под шапкой.
            # src=console - общий консольный лог чата+раннера (console_live.log);
            # src=router - снимок llama-server router + строки кольцевого лога;
            # src=dispatcher - отфильтрованные строки диспетчера (раунды/модели/токены).
            $telSrc = [string]$request.QueryString['src']
            $telCursor = [long]0
            try { $telCursor = [long]([string]$request.QueryString['cursor']) } catch { $telCursor = [long]0 }
            try {
                if ($telSrc -eq 'console') {
                    $telTee = Read-ChatTailDelta -Path (Get-ChatConsoleTeePath) -Offset $telCursor -MaxBytes 262144 -PreviousCreatedUtc $null
                    $telReply = @{
                        src           = 'console'
                        lines         = @($telTee.Lines)
                        cursor        = [long]$telTee.NewOffset
                        reset         = [bool]$telTee.Reset
                        exists        = [bool]$telTee.Exists
                        truncatedHead = [bool]$telTee.TruncatedHead
                    }
                }
                elseif ($telSrc -eq 'router') {
                    $telReply = Get-ChatRouterTelemetry -Cursor $telCursor
                }
                elseif ($telSrc -eq 'dispatcher') {
                    # TWAI-CHAT-TELEMETRY1: статистика диспетчера (вкладка "Диспетчер") -
                    # отфильтрованный хвост console_live.log: строки о раундах, моделях,
                    # запуске/завершении моделей, счётчиках токенов раундов. Курсор -
                    # байтовое смещение исходного лога (фильтрация только на выводе).
                    $telTee = Read-ChatTailDelta -Path (Get-ChatConsoleTeePath) -Offset $telCursor -MaxBytes 262144 -PreviousCreatedUtc $null
                    $telFiltered = @()
                    foreach ($telLine in @($telTee.Lines)) {
                        if ($telLine -match 'Диспетчер|ROUTER|Раунд|Модель|input_tokens|генерация|ток/с|status=|rounds=|wall=|прогрев|загрузка модели|finish=|Контекст') {
                            $telFiltered += [string]$telLine
                        }
                    }
                    $telReply = @{
                        src           = 'dispatcher'
                        lines         = @($telFiltered)
                        cursor        = [long]$telTee.NewOffset
                        reset         = [bool]$telTee.Reset
                        exists        = [bool]$telTee.Exists
                        truncatedHead = [bool]$telTee.TruncatedHead
                    }
                }
                else {
                    $telReply = @{ src = $telSrc; error = 'unknown telemetry source' }
                }
                Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $telReply -Depth 6 -Compress)
            }
            catch {
                $telErrText = ('unknown error')
                try { $telErrText = [string]$_.Exception.Message } catch { }
                $telErrText = $telErrText -replace '"', "'"
                Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body ('{"src":"' + ($telSrc -replace '"', '') + '","error":"' + $telErrText + '"}')
            }
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/version') {
            # TEAMWORKAI-CHAT-PORT2: маркер сборки для раннера и новых экземпляров чата.
            # TWAI-TABDEDUP1: tab_alive - есть ли живая вкладка чата в браузере.
            $tabAlive = $false
            if ($script:State.LastPollUtc -is [DateTime]) {
                $tabAlive = (([DateTime]::UtcNow - $script:State.LastPollUtc).TotalSeconds -lt 5)
            }
            # TWAI-TABDEDUP3: возраст метки права на открытие вкладки браузера.
            # Чат пишет её при старте (раннее заявление до окна пробы) и при
            # каждом реальном открытии вкладки. $null - заявления не было.
            $browserOpenedAgeSec = $null
            if ($script:State.BrowserOpenedUtc -is [DateTime]) {
                $browserOpenedAgeSec = ([DateTime]::UtcNow - $script:State.BrowserOpenedUtc).TotalSeconds
            }
            $reply = @{
                ok                     = $true
                version                = $script:ChatVersion
                workspace_root         = $script:State.WorkspaceRoot
                run_id                 = $script:State.RunId
                model                  = $script:State.Model
                tab_alive              = $tabAlive
                browser_opened_age_sec = $browserOpenedAgeSec
            }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/models') {
            # TWAI-MODELSELECT1-REFRESH2: актуальный список моделей прямо из TeamWorkAI.ps1.
            # Кнопка "Обновить" в панели моделей вызывает этот эндпоинт, чтобы
            # увидеть изменения списка $DevModels, внесённые во время прогона.
            # TWAI-PROFILETOGGLE3: параметр profile=dev|act выбирает $DevModels или
            # $ActModels (переключатель режима в шапке); без параметра - $DevModels.
            $queryProfile = ''
            $queryMatch = [regex]::Match($request.Url.Query, '[?&]profile=(dev|act)\b')
            if ($queryMatch.Success) { $queryProfile = $queryMatch.Groups[1].Value.ToLowerInvariant() }
            $freshModels = @(Read-ConfiguredModelsFromScript -Profile $queryProfile)
            $reply = @{
                ok     = $true
                models = @($freshModels)
                count  = @($freshModels).Count
                profile = $(if ($queryProfile) { $queryProfile } else { 'dev' })
            }
            # TWAI-MODELBAR-CHECK1/CHECK2: сверка списка с TeamWorkAI_models.ini и
            # TeamWorkAI_router.bat (оба лежат рядом со скриптом).
            $reply.load_check = Get-ChatModelsLoadCheck -ModelNames @($freshModels)
            if (@($freshModels).Count -eq 0) {
                # Файл не найден или не распарсился - отдаём последний известный список.
                $reply.models = @(Read-ChatLoadedModels)
                $reply.count  = @($reply.models).Count
                $reply.fallback = $true
            }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/refresh') {
            # TWAI-TABDEDUP1: вместо новой вкладки просим существующую перезагрузиться.
            $script:State.RefreshRequestedUtc = [DateTime]::UtcNow
            $reply = @{ ok = $true }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/internet') {
            # TWAI-INETTOGGLE1: текущее состояние выключателя "Разрешить интернет".
            # Источник истины - chat\chat_network_config.json; клиента отдаём
            # последнее сохранённое сообщение диагностики (для строки после F5).
            $netCfg = Read-ChatNetworkConfig
            $reply = @{
                ok          = $true
                allow       = [bool]$netCfg.AllowInternet
                updated_utc = [string]$netCfg.CheckedUtc
                message     = [string]$netCfg.Message
            }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/internet') {
            # TWAI-INETTOGGLE1: переключение "Разрешить интернет" + немедленная
            # диагностика сети; результат уходит клиенту для статусной строки.
            # Защита - как у POST /api/user (origin + session token).
            $expectedOrigin = $request.Url.GetLeftPart([System.UriPartial]::Authority)
            $origin = $request.Headers['Origin']
            if (-not [string]::IsNullOrWhiteSpace($origin) -and
                -not [string]::Equals($origin, $expectedOrigin, [StringComparison]::OrdinalIgnoreCase)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"origin"}'
                return
            }
            $providedToken = $request.Headers['X-TeamWorkAI-Token']
            if (-not [string]::Equals($providedToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"token"}'
                return
            }
            $rawBody = Read-RequestBodyText -Request $request
            $payload = $rawBody | ConvertFrom-Json -ErrorAction Stop
            $allowProp = $payload.PSObject.Properties['allow']
            $allowInternetNew = $true
            if ($null -ne $allowProp) { $allowInternetNew = [bool]$allowProp.Value }
            if ($allowInternetNew) {
                $netCheck = Test-ChatInternetConnectivity
                $checkMessage = [string]$netCheck.Message
            }
            else {
                $checkMessage = 'Разрешить интернет: ВЫКЛЮЧЕНО (AllowInternet = false). Внешние запросы будут запрещены политикой проекта со следующего прогона из чата.'
            }
            Save-ChatNetworkConfig -AllowInternet $allowInternetNew -Message $checkMessage
            $reply = @{
                ok      = $true
                allow   = [bool]$allowInternetNew
                message = $checkMessage
            }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        # TWAI-ENCODING-GATE1 (S3a): corrupted input detection. Copied from
# Test-TeamWorkAIMojibakeText in TeamWorkAI.ps1 (this server does not
# dot-source the runner, so the check ships its own copy).
# Reject on: (A) >=5 '?' AND >=20% of length AND zero Cyrillic letters;
# (B) >=3 ghost tails - uppercase Р/С immediately followed by a
# non-Cyrillic, non-space character (impossible in normal Russian).
# Signal B runs before the live-Cyrillic pass because mojibake itself
# contains Cyrillic letters. Live Cyrillic elsewhere = text decoded fine.
function Test-TeamWorkAIMojibakeText {
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Text
    )
    if ([string]::IsNullOrEmpty($Text)) { return $false }
    $ghostCount = ([regex]::Matches($Text, '[\u0420\u0421][^\s\u0410-\u044F\u0401\u0451]')).Count
    if ($ghostCount -ge 3) { return $true }
    if ($Text -match '[\u0410-\u044F\u0401\u0451]') { return $false }
    $qCount = ([regex]::Matches($Text, '\?')).Count
    if ($qCount -ge 5 -and $Text.Length -gt 0 -and (($qCount * 100) / $Text.Length -ge 20)) {
        return $true
    }
    return $false
}

if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/user') {
            $expectedOrigin = $request.Url.GetLeftPart([System.UriPartial]::Authority)
            $origin = $request.Headers['Origin']
            if (-not [string]::IsNullOrWhiteSpace($origin) -and
                -not [string]::Equals($origin, $expectedOrigin, [StringComparison]::OrdinalIgnoreCase)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"origin"}'
                return
            }
            $providedToken = $request.Headers['X-TeamWorkAI-Token']
            if (-not [string]::Equals($providedToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"token"}'
                return
            }
            $rawBody = Read-RequestBodyText -Request $request
            $payload = $rawBody | ConvertFrom-Json -ErrorAction Stop
            $messageText = [string]$payload.text
            # TWAI-ENCODING-GATE1 (S3a): reject corrupted encoding at the door.
            # The message never reaches chat_inbox.jsonl, the runner never sees
            # it, no run starts. The client surfaces this text in the #hint
            # status line under the input field.
            if (Test-TeamWorkAIMojibakeText -Text $messageText) {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"Кодировка сообщения повреждена (кракозябры вместо текста). Переотправьте сообщение.","code":"encoding_corrupted"}'
                return
            }
            $messageRoot = ''
            $rootProp = $payload.PSObject.Properties['root']
            if ($null -ne $rootProp) { $messageRoot = [string]$rootProp.Value }
            $messageEntryPoint = ''
            $entryProp = $payload.PSObject.Properties['entry_point']
            if ($null -ne $entryProp) { $messageEntryPoint = [string]$entryProp.Value }
            # TWAI-MODELSELECT1: выбранные модели из панели чекбоксов.
            # TWAI-MODELSELECT-NONE2: пустой JSON-массив [] обязан давать ПУСТОЙ
            # массив (Count=0), чтобы сработал backstop ниже. Старая конструкция
            # @([string[]](... | ForEach-Object ...)) превращала [] в @($null)
            # (Count=1) - backstop молча пропускал пустой выбор, запись уходила
            # с models=null ("Все") и запускала ВСЕ модели прогона.
            $messageModels = $null
            $modelsProp = $payload.PSObject.Properties['models']
            if ($null -ne $modelsProp -and $null -ne $modelsProp.Value) {
                $messageModels = @()
                foreach ($modelsItem in @($modelsProp.Value)) {
                    if ($null -ne $modelsItem) { $messageModels += ([string]$modelsItem) }
                }
            }
            # TWAI-SENDMODE1: режим отправки - current / all (legacy: auto / model).
            $messageSendMode = 'auto'
            $sendModeProp = $payload.PSObject.Properties['send_mode']
            if ($null -ne $sendModeProp -and -not [string]::IsNullOrWhiteSpace([string]$sendModeProp.Value)) {
                $messageSendMode = [string]$sendModeProp.Value
            }
            # TWAI-PROFILETOGGLE2: режим следующего прогона из переключателя DEV/ACT
            # в шапке (run_profile). Пусто или невалидно - поле остаётся пустым и
            # раннер оставляет профиль из TeamWorkAI.ps1. Audit чатом не задаётся.
            $messageRunProfile = ''
            $runProfileProp = $payload.PSObject.Properties['run_profile']
            if ($null -ne $runProfileProp) { $messageRunProfile = ([string]$runProfileProp.Value).Trim().ToLowerInvariant() }
            if ($messageRunProfile -ne 'dev' -and $messageRunProfile -ne 'act') { $messageRunProfile = '' }

            # TWAI-SENDMODE2: backstop - режим all требует отмеченных моделей
            # (models=null означает "Все" и допустим; пустой массив - нет).
            if ($messageSendMode -eq 'all' -and $null -ne $messageModels -and @($messageModels).Count -eq 0) {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"send_mode=all requires at least one selected model"}'
                return
            }
            # TWAI-CHAT-CONTROL1: deliver=now - клиент просит прервать текущую
            # генерацию и доставить сообщение немедленно (стиль VS Code inline
            # chat). Раннер сам решает: команда, пришедшая между раундами,
            # просто потребляется (сообщение и так попадает в контекст в начале
            # раунда), а во время генерации - прерывает её.
            $deliverNow = $false
            $deliverProp = $payload.PSObject.Properties['deliver']
            if ($null -ne $deliverProp -and [string]$deliverProp.Value -eq 'now') { $deliverNow = $true }
            # TWAI-CHAT-WSPACE1 (S4.4): честный отказ вместо молчаливой потери
            # в orphan-inbox завершённого прогона (проблема P9).
            if ([bool]$script:State.RunFinished) {
                Send-ChatResponse -Response $response -StatusCode 409 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"run finished - the message would never be delivered; start a new run","code":"run_finished"}'
                return
            }
            $saved = Add-ChatUserMessage -Text $messageText -Root $messageRoot -EntryPoint $messageEntryPoint -Models $messageModels -SendMode $messageSendMode -RunProfile $messageRunProfile
            # TEAMWORKAI-CHAT-SEND2: видимая трассировка - куда записано сообщение.
            Write-Host ('[CHAT] USER -> {0} (run_id={1}, model={2})' -f $script:State.InboxPath, $script:State.RunId, $script:State.Model)
            # TWAI-CHAT-CONTROL1: команда interrupt раннеру вместе с сообщением.
            $controlStatus = 'queued'
            if ($deliverNow) {
                try {
                    $null = Add-ChatControlCommand -Action 'interrupt'
                    $controlStatus = 'interrupt_requested'
                }
                catch {
                    Write-Host ('[CHAT] CONTROL interrupt failed: {0}' -f $_.Exception.Message)
                    $controlStatus = 'queued'
                }
            }
            $reply = @{
                ok           = $true
                messageId    = $saved.MessageId
                runId        = $script:State.RunId
                sessionModel = $script:State.Model
                inbox        = $script:State.InboxPath
                writtenLines = $saved.LineCount
                status       = $controlStatus
            }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        # TWAI-CHAT-USERDELETE1 (шаг S1): настоящее удаление USER-сообщения.
        # Tombstone в ledger + каскад stale. Строки user_chat.txt остаются на
        # диске (сырой архив), но сервер больше не отдаёт их клиенту.
        if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/user-delete') {
            $expectedOrigin = $request.Url.GetLeftPart([System.UriPartial]::Authority)
            $origin = $request.Headers['Origin']
            if (-not [string]::IsNullOrWhiteSpace($origin) -and
                -not [string]::Equals($origin, $expectedOrigin, [StringComparison]::OrdinalIgnoreCase)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"origin"}'
                return
            }
            $providedToken = $request.Headers['X-TeamWorkAI-Token']
            if (-not [string]::Equals($providedToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"token"}'
                return
            }
            $rawBody = Read-RequestBodyText -Request $request
            $payload = $rawBody | ConvertFrom-Json -ErrorAction Stop
            $deleteMessageId = ''
            $deleteIdProp = $payload.PSObject.Properties['message_id']
            if ($null -ne $deleteIdProp) { $deleteMessageId = [string]$deleteIdProp.Value }
            if ([string]::IsNullOrWhiteSpace($deleteMessageId)) {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"empty message_id"}'
                return
            }
            if ($script:Ledger.Deletes.ContainsKey($deleteMessageId)) {
                $cascadeNow = Get-ChatLedgerCascadeInfo
                $reply = @{ ok = $true; already = $true; deletedMessageIds = $cascadeNow.DeletedMessageIds; staleMessageIds = $cascadeNow.StaleMessageIds; staleSessions = $cascadeNow.StaleSessions }
                Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
                return
            }
            $targetRecord = $null
            if ($script:Ledger.Messages.ContainsKey($deleteMessageId)) { $targetRecord = $script:Ledger.Messages[$deleteMessageId] }
            if ($null -eq $targetRecord) {
                Write-Host ('[CHAT] USER-DELETE: сообщение {0} не найдено в реестре - tombstone пишется без каскада по нему.' -f $deleteMessageId)
            }
            $invalidateTs = [DateTime]::UtcNow.ToString('o')
            if ($null -ne $targetRecord) { $invalidateTs = [string]$targetRecord.ts_utc }
            $deleteRecord = @{
                kind                = 'delete'
                schema              = 1
                message_id          = $deleteMessageId
                ts_utc              = [DateTime]::UtcNow.ToString('o')
                reason              = 'user'
                invalidate_after_ts = $invalidateTs
            }
            Add-ChatLedgerRecord -Record $deleteRecord
            Update-ChatLedgerFromRecord -Record $deleteRecord
            $cascadeNow = Get-ChatLedgerCascadeInfo
            Write-Host ('[CHAT] USER-DELETE: {0} удалено; каскад: {1} stale-сообщений, {2} stale-сессий.' -f $deleteMessageId, @($cascadeNow.StaleMessageIds).Count, @($cascadeNow.StaleSessions).Count)
            $reply = @{ ok = $true; deletedMessageIds = $cascadeNow.DeletedMessageIds; staleMessageIds = $cascadeNow.StaleMessageIds; staleSessions = $cascadeNow.StaleSessions }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/control') {
            # TWAI-CHAT-CONTROL1: команды управления раннером из чата.
            # action=stop - полностью остановить размышление текущей модели
            # (диспетчер поднимет следующую модель); action=interrupt -
            # прервать текущую генерацию для немедленной доставки сообщений.
            $expectedOrigin = $request.Url.GetLeftPart([System.UriPartial]::Authority)
            $origin = $request.Headers['Origin']
            if (-not [string]::IsNullOrWhiteSpace($origin) -and
                -not [string]::Equals($origin, $expectedOrigin, [StringComparison]::OrdinalIgnoreCase)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"origin"}'
                return
            }
            $providedToken = $request.Headers['X-TeamWorkAI-Token']
            if (-not [string]::Equals($providedToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"token"}'
                return
            }
            $rawBody = Read-RequestBodyText -Request $request
            $payload = $rawBody | ConvertFrom-Json -ErrorAction Stop
            $actionText = ''
            $actionProp = $payload.PSObject.Properties['action']
            if ($null -ne $actionProp) { $actionText = [string]$actionProp.Value }
            if ($actionText -ne 'stop' -and $actionText -ne 'interrupt') {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"action must be stop or interrupt"}'
                return
            }
            # S4/STOPALL: область действия stop - current (по умолчанию, только
            # текущая модель) или весь прогон. interrupt scope не имеет.
            $controlScope = 'current'
            $scopeProp = $payload.PSObject.Properties['scope']
            if ($null -ne $scopeProp -and -not [string]::IsNullOrWhiteSpace([string]$scopeProp.Value)) { $controlScope = [string]$scopeProp.Value }
            $controlRecord = Add-ChatControlCommand -Action $actionText -Scope $controlScope
            $reply = @{
                ok        = $true
                action    = $actionText
                scope     = $controlScope
                commandId = [string]$controlRecord.command_id
                runId     = $script:State.RunId
                model     = $script:State.Model
            }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            return
        }
        if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/shutdown') {
            # TWAI-TABCLOSE1: полный стоп каскада из вкладки "Закрыть".
            # Ответ отправляется ДО запуска стоп-бата (сервер умрет вместе
            # с каскадом). loopback-only унаследован от Test-RequestLoopback.
            $expectedOrigin = $request.Url.GetLeftPart([System.UriPartial]::Authority)
            $origin = $request.Headers['Origin']
            if (-not [string]::IsNullOrWhiteSpace($origin) -and
                -not [string]::Equals($origin, $expectedOrigin, [StringComparison]::OrdinalIgnoreCase)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"origin"}'
                return
            }
            $providedToken = $request.Headers['X-TeamWorkAI-Token']
            if (-not [string]::Equals($providedToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"token"}'
                return
            }
            $reply = @{ ok = $true; stopping = $true }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            Write-Host '[CHAT] Shutdown requested from chat tab (Close tab) - stopping the whole cascade including browser window.'
            $stopBatPath = Join-Path $PSScriptRoot 'TeamWorkAI_stop.bat'
            if (Test-Path -LiteralPath $stopBatPath) {
                try {
                    Start-Process -FilePath $stopBatPath -ArgumentList @('browser') -WindowStyle Hidden
                }
                catch { Write-Host ('[CHAT] Could not launch TeamWorkAI_stop.bat: {0}' -f $_.Exception.Message) }
            }
            else {
                Write-Host ('[CHAT] Stop bat not found: {0}' -f $stopBatPath)
            }
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/view') {
            # TWAI-FINAL1: просмотр файла финального ответа (response.md).
            # format=json - данные для облачка чата; без format - plain text
            # в новой вкладке браузера (живая ссылка из облачка).
            $viewToken = [string]$request.QueryString['token']
            if (-not [string]::Equals($viewToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'text/plain; charset=utf-8' -Body 'token required'
                return
            }
            $viewPath = [string]$request.QueryString['path']
            if ([string]::IsNullOrWhiteSpace($viewPath) -or -not (Test-ChatFilePathAllowed -Path $viewPath)) {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'text/plain; charset=utf-8' -Body 'Недопустимый путь или тип файла.'
                return
            }
            if (-not (Test-Path -LiteralPath $viewPath -PathType Leaf)) {
                Send-ChatResponse -Response $response -StatusCode 404 -ContentType 'text/plain; charset=utf-8' -Body ('Файл не найден: ' + $viewPath)
                return
            }
            try {
                $viewInfo = Get-Item -LiteralPath $viewPath -ErrorAction Stop
                if ([long]$viewInfo.Length -gt $script:MaxViewFileBytes) {
                    Send-ChatResponse -Response $response -StatusCode 413 -ContentType 'text/plain; charset=utf-8' -Body ('Файл больше лимита {0} байт.' -f $script:MaxViewFileBytes)
                    return
                }
                $viewText = [System.IO.File]::ReadAllText($viewPath, [System.Text.Encoding]::UTF8)
                if ([string]$request.QueryString['format'] -eq 'json') {
                    $viewTruncated = $false
                    if ($viewText.Length -gt $script:MaxFinalBodyChars) {
                        $viewText = $viewText.Substring(0, $script:MaxFinalBodyChars)
                        $viewTruncated = $true
                    }
                    $viewReply = @{
                        ok        = $true
                        path      = $viewPath
                        size      = [long]$viewInfo.Length
                        mtime     = $viewInfo.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                        truncated = $viewTruncated
                        body      = $viewText
                    }
                    Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $viewReply -Depth 3 -Compress)
                }
                else {
                    Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'text/plain; charset=utf-8' -Body $viewText
                }
            }
            catch {
                Send-ChatResponse -Response $response -StatusCode 500 -ContentType 'text/plain; charset=utf-8' -Body ('Не удалось прочитать файл: ' + $_.Exception.Message)
            }
            return
        }
        # TEAMWORKAI-CHAT-RULES1: конфигурация правил загрузки (.clinerules / memory-bank и др.).
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/rules-config') {
            $config = Read-RulesConfig
            $json = ConvertTo-Json -InputObject $config -Depth 6 -Compress
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body $json
            return
        }
        if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/rules-config') {
            $rawBody = Read-RequestBodyText -Request $request
            if ([string]::IsNullOrWhiteSpace($rawBody)) {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"empty body"}'
                return
            }
            try {
                $newConfig = $rawBody | ConvertFrom-Json -ErrorAction Stop
                # Базовая валидация: должен быть массив directories.
                if ($null -eq $newConfig.directories) {
                    Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"missing directories"}'
                    return
                }
                # Op. 10 плана: нормализуем каждый dir.path - ядро и сканер резолвят
                # от WorkspaceRoot, но храним абсолютные пути, чтобы режимы совпадали.
                foreach ($cfgDir in @($newConfig.directories)) {
                    $dirPath = [string]$cfgDir.path
                    if ([string]::IsNullOrWhiteSpace($dirPath)) { continue }
                    try {
                        if (-not [System.IO.Path]::IsPathRooted($dirPath)) {
                            $dirPath = Join-Path $script:State.WorkspaceRoot $dirPath
                        }
                        $dirPath = [System.IO.Path]::GetFullPath($dirPath)
                        $cfgDir.path = $dirPath.TrimEnd('\')
                    }
                    catch {
                        $errText = $_.Exception.Message -replace '"', '\"'
                        Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body ('{"ok":false,"error":"invalid directory path: ' + $errText + '"}')
                        return
                    }
                }
                # Op. 10 плана: removedDirectories - массив строк; валидируем тип,
                # значения нормализуем тем же способом (пропускаем пустые/кривые).
                if ($null -ne $newConfig.PSObject.Properties['removedDirectories']) {
                    $removedRaw = @($newConfig.removedDirectories)
                    $removedNorm = [System.Collections.Generic.List[string]]::new()
                    foreach ($rItem in $removedRaw) {
                        $rText = [string]$rItem
                        if ([string]::IsNullOrWhiteSpace($rText)) { continue }
                        try {
                            if (-not [System.IO.Path]::IsPathRooted($rText)) {
                                $rText = Join-Path $script:State.WorkspaceRoot $rText
                            }
                            $rText = [System.IO.Path]::GetFullPath($rText).TrimEnd('\')
                        }
                        catch { continue }
                        $removedNorm.Add($rText)
                    }
                    $newConfig.removedDirectories = @($removedNorm)
                }
                # TWAI-CHAT-PRIORCAP2: нормализуем prior_lines по whitelist
                # (иное значение -> дефолт 10000) и применяем лимит сразу.
                $newConfig.prior_lines = Get-ChatPriorLinesLimit -Config $newConfig
                Write-RulesConfig -Config $newConfig
                $script:State.RulesConfig = $newConfig
                $reply = @{ ok = $true; path = $script:RulesConfigPath }
                Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 4 -Compress)
            }
            catch {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body ('{"ok":false,"error":"' + ($_.Exception.Message -replace '"', '\"') + '"}')
            }
            return
        }
        # TWAI-CHAT-INVESTIGATION1 (шаг S2): перемещение расследования в корзину
        # <RuntimeRoot>\recycle. Перемещаются ОБЕ папки (dir_a - runs-дерево,
        # dir_b - bridge\<RunId>\<model>), run-level файлы - если это последняя
        # модель прогона. Активный прогон защищён (409). Запись в manifest и
        # ledger. Скрытие облака клиентом - ТОЛЬКО по успешному ответу.
        if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/recycle-investigation') {
            $expectedOrigin = $request.Url.GetLeftPart([System.UriPartial]::Authority)
            $origin = $request.Headers['Origin']
            if (-not [string]::IsNullOrWhiteSpace($origin) -and
                -not [string]::Equals($origin, $expectedOrigin, [StringComparison]::OrdinalIgnoreCase)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"origin"}'
                return
            }
            $providedToken = $request.Headers['X-TeamWorkAI-Token']
            if (-not [string]::Equals($providedToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"token"}'
                return
            }
            $rawBody = Read-RequestBodyText -Request $request
            if ([string]::IsNullOrWhiteSpace($rawBody)) {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"empty body"}'
                return
            }
            try {
                $payload = $rawBody | ConvertFrom-Json -ErrorAction Stop
                $recycleRunId = ''
                $recycleRunIdProp = $payload.PSObject.Properties['run_id']
                if ($null -ne $recycleRunIdProp) { $recycleRunId = [string]$recycleRunIdProp.Value }
                $recycleModel = ''
                $recycleModelProp = $payload.PSObject.Properties['model']
                if ($null -ne $recycleModelProp) { $recycleModel = [string]$recycleModelProp.Value }
                if ([string]::IsNullOrWhiteSpace($recycleRunId) -or [string]::IsNullOrWhiteSpace($recycleModel)) {
                    Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"run_id and model are required"}'
                    return
                }
                $invKey = $recycleRunId + '|' + $recycleModel
                $invEntry = $null
                if ($script:Investigations.Items.ContainsKey($invKey)) { $invEntry = $script:Investigations.Items[$invKey] }
                if ($null -eq $invEntry) {
                    Send-ChatResponse -Response $response -StatusCode 404 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"investigation not found in manifest"}'
                    return
                }
                if ([string]$invEntry.state -eq 'recycled') {
                    Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body '{"ok":true,"already":true}'
                    return
                }
                # Активная сессия защищена: текущий RunDir и живой раннер.
                $invDirA = [string]$invEntry.dir_a
                if (-not [string]::IsNullOrWhiteSpace($invDirA) -and
                    [string]::Equals($invDirA, [string]$script:State.RunDir, [StringComparison]::OrdinalIgnoreCase)) {
                    Send-ChatResponse -Response $response -StatusCode 409 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"folder is the active session folder - stop the run first"}'
                    return
                }
                $runStateNow = Read-ChatRunStateFile
                if ($null -ne $runStateNow -and [string]$runStateNow.status -eq 'running' -and
                    -not [string]::IsNullOrWhiteSpace([string]$script:State.RunId) -and
                    ([string]$script:State.RunId -eq $recycleRunId -or $recycleRunId.StartsWith(([string]$script:State.RunId + '-'), [StringComparison]::Ordinal))) {
                    Send-ChatResponse -Response $response -StatusCode 409 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"run is still active - stop it first"}'
                    return
                }
                $recycleStamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
                $recycleDest = Join-Path (Get-TeamWorkAIRecycleRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)) ($recycleStamp + '__' + $recycleRunId + '__' + $recycleModel)
                [void][System.IO.Directory]::CreateDirectory($recycleDest)
                $movedParts = [System.Collections.Generic.List[string]]::new()
                # 1) dir_a (runs-дерево облака).
                if (-not [string]::IsNullOrWhiteSpace($invDirA) -and (Test-Path -LiteralPath $invDirA -PathType Container)) {
                    $dirADest = Join-Path $recycleDest ('dir_a__' + (Split-Path -Leaf $invDirA))
                    Move-Item -LiteralPath $invDirA -Destination $dirADest
                    $movedParts.Add('dir_a')
                }
                # 2) run-level файлы - только если это последняя модель прогона.
                $runLevelDir = [string]$invEntry.run_level_dir
                if (-not [string]::IsNullOrWhiteSpace($runLevelDir) -and (Test-Path -LiteralPath $runLevelDir -PathType Container)) {
                    $remainingModelDirs = @(Get-ChildItem -LiteralPath $runLevelDir -Directory -ErrorAction SilentlyContinue)
                    if ($remainingModelDirs.Count -eq 0) {
                        $runLevelDest = Join-Path $recycleDest 'run_level'
                        Move-Item -LiteralPath $runLevelDir -Destination $runLevelDest
                        $movedParts.Add('run_level')
                    }
                }
                # 3) dir_b (maya-дерево, bridge\<RunId>\<model>).
                $invDirB = [string]$invEntry.dir_b
                if (-not [string]::IsNullOrWhiteSpace($invDirB) -and (Test-Path -LiteralPath $invDirB -PathType Container)) {
                    $dirBDest = Join-Path $recycleDest ('dir_b__' + (Split-Path -Leaf $invDirB))
                    Move-Item -LiteralPath $invDirB -Destination $dirBDest
                    $movedParts.Add('dir_b')
                }
                # 4) manifest + ledger.
                Set-ChatInvestigationRecycled -RunId $recycleRunId -Model $recycleModel -RecycledUtc ([DateTime]::UtcNow.ToString('o'))
                Add-ChatLedgerRecord -Record @{
                    kind         = 'recycle'
                    schema       = 1
                    run_id       = $recycleRunId
                    model        = $recycleModel
                    dir_a        = $invDirA
                    dir_b        = $invDirB
                    recycled_utc = [DateTime]::UtcNow.ToString('o')
                    moved        = @($movedParts)
                }
                Write-Host ('[CHAT] INVESTIGATION RECYCLE: {0}|{1} -> {2} ({3})' -f $recycleRunId, $recycleModel, $recycleDest, ($movedParts -join ','))
                $reply = @{ ok = $true; recycledTo = $recycleDest; moved = @($movedParts) }
                Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 3 -Compress)
            }
            catch {
                Send-ChatResponse -Response $response -StatusCode 500 -ContentType 'application/json; charset=utf-8' -Body ('{"ok":false,"error":"' + ($_.Exception.Message -replace '"', '\"') + '"}')
            }
            return
        }
# TWAI-CHAT-WAITPORT1: проверка готовности TCP-порта (Test-NetConnection на
# 127.0.0.1:<port> с таймаутом в секундах). Возвращает $true когда порт
# принимает соединения, $false по истечении таймаута.
function Wait-TcpPort {
    param([int]$Port, [int]$TimeoutSec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ((Test-NetConnection -ComputerName 127.0.0.1 -Port $Port -WarningAction SilentlyContinue).TcpTestSucceeded) {
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# TWAI-CHAT-RUNNERREADY1 (D2): реальная проверка готовности РАННЕРА. Порт 8090
# занимает сам chat-сервер (HttpListener, default prefix :8090), поэтому
# TCP-проверка 8090 не отличает живой раннер от мёртвого и давала ложный
# "ready" при несуществующем процессе. Раннер создаёт именованный мьютекс
# Local\TeamWorkAI_Router_8080 в TeamWorkAI.ps1:7650 при старте и держит его,
# пока жив - опрашиваем TryOpenExisting раз в 500мс до таймаута.
function Wait-TeamWorkAIRunnerUp {
    param([int]$TimeoutSec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $runnerMutex = $null
        try {
            if ([System.Threading.Mutex]::TryOpenExisting('Local\TeamWorkAI_Router_8080', [ref]$runnerMutex)) {
                if ($runnerMutex) { $runnerMutex.Close() }
                return $true
            }
        } catch { }
        if ($runnerMutex) { try { $runnerMutex.Close() } catch { } }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# TWAI-BINKILL-RESTART1: авто-рестарт каскада после hard-kill clear-bin.
# Spawn llama-server.exe + TeamWorkAI.ps1 (runner) напрямую из chat-сервера.
# НЕ spawn TeamWorkAI_start.bat - он заканчивается на `pause >nul` + call
# TeamWorkAI_stop.bat, что убило бы только что поднятый каскад.
# Chat-сервер (self) НЕ respawn'им - он жив на 8090 и будет переиспользован
# новым runner-ом (start.bat step 2 тоже переиспользует существующий chat).
function Restart-TeamWorkAICascade {
    param([string]$ApiToken)
    $restartDir = $PSScriptRoot
    if ([string]::IsNullOrWhiteSpace($restartDir)) {
        Write-Host '[CHAT] RESTART: $PSScriptRoot пуст - не могу найти bin папку'
        return $false
    }
    $restartRoot = [System.IO.Path]::GetFullPath((Join-Path $restartDir '..\..'))
    $restartLogDir = Join-Path $restartRoot 'tmp\teamworkai\bridge\telemetry'
    if (-not (Test-Path -LiteralPath $restartLogDir -PathType Container)) {
        try { New-Item -ItemType Directory -Path $restartLogDir -Force | Out-Null } catch { }
    }
    $restartOk = $false
    $llamaReady = $false

    # 1) llama-server.exe (роутер) на 8080. Ищем exe в стандартных местах.
    $llamaCandidates = @(
        'C:\llama_1_cuda\llama-server.exe',
        'C:\llama\llama-server.exe',
        (Join-Path $restartDir 'llama-server.exe')
    )
    $llamaExe = $null
    foreach ($cand in $llamaCandidates) {
        if (Test-Path -LiteralPath $cand -PathType Leaf) { $llamaExe = $cand; break }
    }
    if ([string]::IsNullOrWhiteSpace($llamaExe)) {
        Write-Host '[CHAT] RESTART: llama-server.exe не найден ни в C:\llama_1_cuda, ни в C:\llama, ни рядом с bat'
    }
    else {
        $modelsIni = Join-Path $restartDir 'TeamWorkAI_models.ini'
        if (-not (Test-Path -LiteralPath $modelsIni -PathType Leaf)) {
            $fallbackIni = Join-Path $restartDir 'models.ini'
            if (Test-Path -LiteralPath $fallbackIni -PathType Leaf) { $modelsIni = $fallbackIni }
        }
        $routerLog = Join-Path $restartLogDir 'router.log'
        try {
            # TWAI-CHAT-SPAWNBAT1: запуск через временный .bat, а НЕ cmd /c строкой.
            # Строка, начинающаяся с кавычки ("exe" ...), получает от cmd /c срез
            # первой и последней кавычки (правило old-behavior из cmd /?) - путь к
            # exe и редирект искажались, cmd падал молча в скрытое окно, router.log
            # даже не создавался: llama-server не поднимался, префлайт падал с
            # Unable to connect. Воспроизведено экспериментом: та же строка через cmd /c не создаёт
            # редирект-лог, та же без ведущей кавычки - работает. .bat-парсер
            # обрабатывает кавычки штатно; редирект > router.log 2>&1 сохраняется,
            # чтобы вкладка телеметрии чата продолжала читать router.log.
            $routerBat = Join-Path $restartLogDir 'restart_router.bat'
            $batLines = @(
                '@echo off'
                ('"' + $llamaExe + '" --models-preset "' + $modelsIni + '" --models-max 1 --metrics --host 127.0.0.1 --port 8080 --api-key ' + $ApiToken + ' --timeout 21600 > "' + $routerLog + '" 2>&1')
            )
            [System.IO.File]::WriteAllLines($routerBat, $batLines, [System.Text.Encoding]::ASCII)
            Start-Process -FilePath $routerBat -WindowStyle Hidden -WorkingDirectory $restartDir
            Write-Host ('[CHAT] RESTART: spawned llama-server.exe ({0}) on 8080 via restart_router.bat -> {1}' -f $llamaExe, $routerLog)
            # TWAI-CHAT-LIVEKEY1 (D3): llama поднята с НОВЫМ ключом ($ApiToken =
            # SessionToken чата), а RouterTelemetry.ApiKey мог быть распарсен из
            # TeamWorkAI_router.bat (старый ключ Q36) - синхронизируем сразу,
            # чтобы телеметрия не ходила с 401 до следующего старта чата.
            $script:RouterTelemetry.ApiKey = [string]$ApiToken
            # TWAI-CHAT-WAITPORT2: ждём готовности llama-server на 8080 до 120 сек
            $llamaReady = Wait-TcpPort -Port 8080 -TimeoutSec 120
            if ($llamaReady) {
                Write-Host '[CHAT] RESTART: llama-server is ready on port 8080'
                $restartOk = $true
            } else {
                Write-Host '[CHAT] RESTART: llama-server did not bind port 8080 within 120 sec'
            }
        }
        catch { Write-Host ('[CHAT] RESTART: failed to spawn llama-server: {0}' -f $_.Exception.Message) }
    }

    # 2) Chat-сервер НЕ spawn'им - self жив на 8090, новый chat от start.bat
    #    всё равно уступил бы порту через /api/version (версии равны).

    # 3) TeamWorkAI.ps1 (runner) в task-wait режиме. Нужны env vars
    #    TEAMWORKAI_API_TOKEN и TEAMWORKAI_ROOT - иначе runner не найдёт
    #    workspace. Start-Process наследует env родителя, поэтому ставим
    #    временно и восстанавливаем после spawn.
    $runnerPs1 = Join-Path $restartDir 'TeamWorkAI.ps1'
    if (Test-Path -LiteralPath $runnerPs1 -PathType Leaf) {
        try {
            $prevToken = $env:TEAMWORKAI_API_TOKEN
            $prevRoot = $env:TEAMWORKAI_ROOT
            $env:TEAMWORKAI_API_TOKEN = $ApiToken
            $env:TEAMWORKAI_ROOT = $restartRoot
            $runnerLog = Join-Path $restartLogDir 'runner.log'
            $runnerCmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $runnerPs1 + '" > "' + $runnerLog + '" 2>&1'
            Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $runnerCmd -WindowStyle Hidden -WorkingDirectory $restartDir
            $env:TEAMWORKAI_API_TOKEN = $prevToken
            $env:TEAMWORKAI_ROOT = $prevRoot
            Write-Host ('[CHAT] RESTART: spawned TeamWorkAI.ps1 (runner) task-wait -> {0}' -f $runnerLog)
            if ($llamaReady) {
                # TWAI-CHAT-RUNNERREADY1 (D2): ждём РЕАЛЬНУЮ готовность раннера -
                # мьютекс Local\TeamWorkAI_Router_8080, а не порт 8090 (его
                # держит сам chat-сервер, проверка всегда проходила ложно).
                $runnerReady = Wait-TeamWorkAIRunnerUp -TimeoutSec 30
                if ($runnerReady) {
                    Write-Host '[CHAT] RESTART: runner is alive (mutex Local\TeamWorkAI_Router_8080 acquired)'
                    $restartOk = $true
                } else {
                    Write-Host '[CHAT] RESTART: runner did NOT acquire mutex Local\TeamWorkAI_Router_8080 within 30 sec - check runner.log'
                }
            }
        }
        catch {
            Write-Host ('[CHAT] RESTART: failed to spawn runner: {0}' -f $_.Exception.Message)
            # restore env even on failure
            try { $env:TEAMWORKAI_API_TOKEN = $prevToken; $env:TEAMWORKAI_ROOT = $prevRoot } catch { }
        }
    }
    else {
        Write-Host ('[CHAT] RESTART: TeamWorkAI.ps1 не найден в {0}' -f $restartDir)
    }
    return $restartOk
}

        # TWAI-CHAT-BINCLEAR2 (шаг S3): "Очистить корзину" v2 - полный сброс сессии
        # с сохранением настроек. 1) активный прогон останавливается через
        # chat_control.jsonl (+ ожидание finished или явный force); 2) удаляется
        # <RuntimeRoot>\recycle; 3) удаляются ВСЕ папки прогонов runs\* и ВСЕ
        # bridge\* (кроме bridge\telemetry - живая телеметрия каскада,
        #    TWAI-BINCLEAR3); 4) prior-лог архивируется в <RuntimeRoot>\archive; 5) новая
        # generation ledger + пустой manifest + сброс смещений + refreshRequested;
        # 6) СОХРАНЯЮТСЯ: chat_rules_config.json (directories/modes/root/
        # entry_point), chat_models.json, .clinerules, memory-bank, настройки
        # TeamWorkAI.ps1; 7) task-wait сессия пересоздаётся - раннер продолжает
        # ждать новую задачу; роутер/лама-сервер остаются жить.
        if ($request.HttpMethod -eq 'POST' -and $path -eq '/api/clear-bin') {
            $expectedOrigin = $request.Url.GetLeftPart([System.UriPartial]::Authority)
            $origin = $request.Headers['Origin']
            if (-not [string]::IsNullOrWhiteSpace($origin) -and
                -not [string]::Equals($origin, $expectedOrigin, [StringComparison]::OrdinalIgnoreCase)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"origin"}'
                return
            }
            $providedToken = $request.Headers['X-TeamWorkAI-Token']
            if (-not [string]::Equals($providedToken, $script:SessionToken, [StringComparison]::Ordinal)) {
                Send-ChatResponse -Response $response -StatusCode 403 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"token"}'
                return
            }
            $clearForce = $false
            $clearForceDead = $false
            $clearHardKill = $false
            try {
                $clearRawBody = Read-RequestBodyText -Request $request
                if (-not [string]::IsNullOrWhiteSpace($clearRawBody)) {
                    $clearPayload = $clearRawBody | ConvertFrom-Json -ErrorAction Stop
                    $clearForceProp = $clearPayload.PSObject.Properties['force']
                    if ($null -ne $clearForceProp) { $clearForce = [bool]$clearForceProp.Value }
                    # TWAI-BINGUARD1: forceDead - подтверждённый пользователем
                    # факт, что раннер уже мёртв/завис (аварийный выход, чтобы
                    # очистка не блокировалась навсегда после сбоя прогона).
                    $clearDeadProp = $clearPayload.PSObject.Properties['forceDead']
                    if ($null -ne $clearDeadProp) { $clearForceDead = [bool]$clearDeadProp.Value }
                    # TWAI-BINKILL-HARD1: hardKill - жёсткий taskkill каскада
                    # (llama-server + TeamWorkAI.ps1 runner) по образцу
                    # TeamWorkAI_stop.bat. Используется кнопкой "Очистить
                    # корзину" по умолчанию - мягкий stop+wait не всегда
                    # останавливает зависший раннер: повторные нажатия "Очистить
                    # корзину" иначе дают бесконечное "прогон ещё активен, нажмите
                    # ещё раз". Chat-сервер (self) НЕ трогаем - он должен
                    # успеть вернуть HTTP-ответ.
                    $clearHardKillProp = $clearPayload.PSObject.Properties['hardKill']
                    if ($null -ne $clearHardKillProp) { $clearHardKill = [bool]$clearHardKillProp.Value }
                }
            } catch { $clearForce = $false; $clearForceDead = $false; $clearHardKill = $false }
            try {
                # 0) Структура активной task-wait сессии (пересоздаётся после очистки,
                #    чтобы раннер в непрерывном режиме продолжал ждать задачу).
                $clearWaitSessionConfig = $null
                $clearWaitDir = ''
                $clearWaitModelDir = ''
                if (-not [string]::IsNullOrWhiteSpace([string]$script:State.RunDir)) {
                    $clearWaitSessionPath = Join-Path ([string]$script:State.RunDir) 'chat_session.json'
                    if (Test-Path -LiteralPath $clearWaitSessionPath -PathType Leaf) {
                        try {
                            $clearWaitSessionConfig = [System.IO.File]::ReadAllText($clearWaitSessionPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
                            $clearWaitModelDir = [string]$script:State.RunDir
                            $clearWaitDir = Split-Path -Parent $clearWaitModelDir
                        } catch { $clearWaitSessionConfig = $null }
                    }
                }
                # 1) Остановить активный прогон.
                # TWAI-BINKILL-HARD1: при hardKill=true (по умолчанию для кнопки
                # "Очистить корзину") жёстко килим llama-server.exe + все
                # powershell.exe с TeamWorkAI.ps1 в командной строке (runner),
                # НЕ трогая TeamWorkAI.Chat.ps1 (self) и $PID (self). Логика
                # перенесена из TeamWorkAI_stop.bat. Это надёжнее мягкого
                # stop+wait, который не всегда останавливает зависший раннер.
                # При hardKill=false - старый путь soft-stop+wait (для обратной
                # совместимости, если кто-то вызывает /api/clear-bin без hardKill).
                $clearStoppedRun = $false
                if ($clearHardKill) {
                    Write-Host '[CHAT] BIN CLEAR v4: hard-kill cascade (llama-server.exe + TeamWorkAI.ps1 runner; chat server stays to return response)'
                    # 1a) llama-server.exe (роутер). taskkill /F по образцу стоп-батника.
                    try {
                        $llamaProcs = Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue
                        foreach ($llamaProc in @($llamaProcs)) {
                            try {
                                Write-Host ('[CHAT] BIN CLEAR v4: stop llama-server.exe pid=' + $llamaProc.Id)
                                Stop-Process -Id $llamaProc.Id -Force -ErrorAction Stop
                                $clearStoppedRun = $true
                            } catch { Write-Host ('[CHAT] BIN CLEAR v4: llama-server kill failed: ' + $_.Exception.Message) }
                        }
                    } catch { Write-Host ('[CHAT] BIN CLEAR v4: Get-Process llama-server failed: ' + $_.Exception.Message) }
                    # 1b) powershell.exe с TeamWorkAI.ps1 в командной строке (runner),
                    # но БЕЗ TeamWorkAI.Chat.ps1 (это self) и БЕЗ $PID (тоже self).
                    try {
                        $runnerProcs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                            Where-Object {
                                $_.CommandLine -and
                                $_.CommandLine -match 'TeamWorkAI\.ps1' -and
                                $_.CommandLine -notmatch 'TeamWorkAI\.Chat\.ps1' -and
                                $_.ProcessId -ne $PID
                            }
                        foreach ($rp in @($runnerProcs)) {
                            try {
                                Write-Host ('[CHAT] BIN CLEAR v4: stop runner powershell.exe pid=' + $rp.ProcessId)
                                Stop-Process -Id $rp.ProcessId -Force -ErrorAction Stop
                                $clearStoppedRun = $true
                            } catch { Write-Host ('[CHAT] BIN CLEAR v4: runner kill failed: ' + $_.Exception.Message) }
                        }
                    } catch { Write-Host ('[CHAT] BIN CLEAR v4: Get-CimInstance runner failed: ' + $_.Exception.Message) }
                    # 1c) Дать ОС 1.5 секунды на освобождение дескрипторов файлов
                    # (иначе Remove-Item падает с "process cannot access the file").
                    Start-Sleep -Milliseconds 1500
                    # 1d) Сбросить in-memory статус прогона (chat_run_state.json
                    # всё равно удалится в шаге 2 вместе с RunDir).
                    $script:State.RunState = $null
                }
                else {
                    # (старый путь soft-stop+wait - оставлен для обратной совместимости)
                    # затем ожидание реального завершения. TWAI-BINGUARD1: файлы
                    # живого процесса не удаляем - удаление
                    # runs\ под пишущим раннером убивает его процесс. force = ещё 30
                    # сек ожидания (НЕ пропуск), forceDead = пользователь подтверждает,
                    # что раннер уже мёртв/завис и писать в каталог некому.
                    $clearStoppedRun = $false
                    $clearRunState = Read-ChatRunStateFile
                    if ($null -ne $clearRunState -and [string]$clearRunState.status -eq 'running') {
                        try { $null = Add-ChatControlCommand -Action 'stop' -Scope 'all'; $clearStoppedRun = $true } catch { }
                        $clearDeadline = (Get-Date).AddSeconds(10)
                        while ((Get-Date) -lt $clearDeadline) {
                            Start-Sleep -Milliseconds 500
                            $clearRunState = Read-ChatRunStateFile
                            if ($null -eq $clearRunState -or [string]$clearRunState.status -ne 'running') { break }
                        }
                        $clearRunState = Read-ChatRunStateFile
                        if ($null -ne $clearRunState -and [string]$clearRunState.status -eq 'running') {
                            if (-not $clearForce) {
                                Send-ChatResponse -Response $response -StatusCode 409 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"run is still active - confirm force clear or stop it first","needForce":true}'
                                return
                            }
                            # force: даём прогону ещё 30 секунд реально остановиться.
                            $clearForceDeadline = (Get-Date).AddSeconds(30)
                            while ((Get-Date) -lt $clearForceDeadline) {
                                Start-Sleep -Milliseconds 500
                                $clearRunState = Read-ChatRunStateFile
                                if ($null -eq $clearRunState -or [string]$clearRunState.status -ne 'running') { break }
                            }
                            $clearRunState = Read-ChatRunStateFile
                            if ($null -ne $clearRunState -and [string]$clearRunState.status -eq 'running' -and -not $clearForceDead) {
                                Send-ChatResponse -Response $response -StatusCode 409 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"Очистка отменена: прогон не остановился за 40 секунд: удалять файлы активного процесса нельзя. Нажмите Стоп со всеми моделями и повторите. Если раннер уже умер или завис - подтвердите принудительную очистку.","stillRunning":true}'
                                return
                            }
                        }
                    }
                }
                # TWAI-BINCLEAR-ORPHANS1 (D4): сироты-исполняемые из tmp\ модели
                # (напр. calc.exe ночного прогона с мёртвыми родителями) держат
                # файлы runs\* (empty_stdin.txt, stdout джобов) - Remove-Item
                # падает с "process cannot access the file" и папка не удаляется
                # (дважды в инцидент: 12:22 и 13:16). Убиваем процессы, чей exe
                # лежит под <workspace>\tmp\ (это бинарники модели, не
                # пользовательские приложения: чат/раннер/llama/Maya живут вне
                # tmp), затем даём ОС время освободить дескрипторы.
                $clearOrphanKilled = 0
                try {
                    $clearWsRoot = [string]$script:State.WorkspaceRoot
                    $clearTmpRoot = ''
                    if (-not [string]::IsNullOrWhiteSpace($clearWsRoot)) { $clearTmpRoot = Join-Path $clearWsRoot 'tmp' }
                    if (-not [string]::IsNullOrWhiteSpace($clearTmpRoot) -and (Test-Path -LiteralPath $clearTmpRoot -PathType Container)) {
                        $clearTmpPrefix = ([System.IO.Path]::GetFullPath($clearTmpRoot)).TrimEnd('\') + '\'
                        $clearOrphans = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
                            $_.ExecutablePath -and $_.ProcessId -ne $PID -and
                            $_.ExecutablePath.StartsWith($clearTmpPrefix, [System.StringComparison]::OrdinalIgnoreCase)
                        })
                        foreach ($clearOrphan in $clearOrphans) {
                            try {
                                Write-Host ('[CHAT] BIN CLEAR v4: stop tmp-orphan pid=' + $clearOrphan.ProcessId + ' exe=' + $clearOrphan.ExecutablePath)
                                Stop-Process -Id $clearOrphan.ProcessId -Force -ErrorAction Stop
                                $clearOrphanKilled++
                            } catch { Write-Host ('[CHAT] BIN CLEAR v4: tmp-orphan kill failed pid=' + $clearOrphan.ProcessId + ': ' + $_.Exception.Message) }
                        }
                        if ($clearOrphanKilled -gt 0) { Start-Sleep -Milliseconds 800 }
                    }
                } catch { Write-Host ('[CHAT] BIN CLEAR v4: tmp-orphan sweep failed: ' + $_.Exception.Message) }
                # 2)-3) Полная очистка: recycle + ВСЕ runs\* + ВСЕ bridge\* (кроме bridge\telemetry - живая телеметрия, TWAI-BINCLEAR3).
                $clearRuntimeRoot = Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
                $clearRecycleRoot = Get-TeamWorkAIRecycleRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
                $clearRunsRoot = Get-TeamWorkAIRunsRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
                $clearBridgeRoot = Get-TeamWorkAIBridgeRoot -WorkspaceRootPath ([string]$script:State.WorkspaceRoot)
                $clearRemoved = 0
                foreach ($clearTarget in @($clearRecycleRoot, $clearRunsRoot, $clearBridgeRoot)) {
                    if ([string]::IsNullOrWhiteSpace($clearTarget) -or -not (Test-Path -LiteralPath $clearTarget -PathType Container)) { continue }
                    foreach ($clearItem in (Get-ChildItem -LiteralPath $clearTarget -Force -ErrorAction SilentlyContinue)) {
                        # TWAI-BINCLEAR3: bridge\telemetry - живой источник вкладок
                        # телеметрии (router/runner/chat.log пишутся сервисами прямо
                        # сейчас). Не удаляем. Ротация поколений - на старте каскада
                        # (TeamWorkAI_start_hidden.bat архивирует предыдущее поколение).
                        if ($clearTarget -eq $clearBridgeRoot -and $clearItem.Name -eq 'telemetry') {
                            Write-Host '[CHAT] BIN CLEAR v3: bridge\telemetry preserved (live telemetry source)'
                            continue
                        }
                        try {
                            Remove-Item -LiteralPath $clearItem.FullName -Recurse -Force -ErrorAction Stop
                            $clearRemoved++
                        }
                        catch {
                            Write-Host ('[CHAT] BIN CLEAR v3: не удалено {0}: {1}' -f $clearItem.FullName, $_.Exception.Message)
                        }
                    }
                }
                foreach ($clearDir in @($clearRecycleRoot, $clearRunsRoot, $clearBridgeRoot)) {
                    if (-not [string]::IsNullOrWhiteSpace($clearDir) -and -not (Test-Path -LiteralPath $clearDir -PathType Container)) {
                        try { New-Item -ItemType Directory -Path $clearDir -Force | Out-Null } catch { }
                    }
                }
                # 4) prior-лог: одноразовый архив в <RuntimeRoot>\archive (настройки
                #    chat\ не трогаются).
                $clearArchivedPrior = $false
                try {
                    if (-not [string]::IsNullOrWhiteSpace([string]$script:State.PriorLogPath)) {
                        $clearArchiveDir = Join-Path $clearRuntimeRoot 'archive'
                        if (-not (Test-Path -LiteralPath $clearArchiveDir -PathType Container)) { New-Item -ItemType Directory -Path $clearArchiveDir -Force | Out-Null }
                        $clearArchiveStamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
                        foreach ($priorFile in @(($script:State.PriorLogPath), ($script:State.PriorLogPath + '.old'))) {
                            if (Test-Path -LiteralPath $priorFile -PathType Leaf) {
                                Move-Item -LiteralPath $priorFile -Destination (Join-Path $clearArchiveDir ((Split-Path -Leaf $priorFile) + '.' + $clearArchiveStamp + '.bak')) -Force
                                $clearArchivedPrior = $true
                            }
                        }
                    }
                } catch { Write-Host ('[CHAT] BIN CLEAR v3: prior-лог не архивирован: {0}' -f $_.Exception.Message) }
                # 4.5) Ретеншн архива prior-логов: удаляем chat_prior_sessions.log.*.bak
                # старше $clearArchiveRetentionDays (пару дней по запросу пользователя),
                # чтобы кладбище архива не росла бесконечно.
                $clearArchiveRetentionDays = 2
                try {
                    $clearRetentionCutoff = (Get-Date).AddDays(-$clearArchiveRetentionDays)
                    $clearArchiveDir = Join-Path $clearRuntimeRoot 'archive'
                    if (Test-Path -LiteralPath $clearArchiveDir -PathType Container) {
                        $clearOldArchives = Get-ChildItem -LiteralPath $clearArchiveDir -File -Filter 'chat_prior_sessions.log.*.bak' | Where-Object { $_.LastWriteTime -lt $clearRetentionCutoff }
                        foreach ($clearOld in $clearOldArchives) {
                            Remove-Item -LiteralPath $clearOld.FullName -Force -ErrorAction SilentlyContinue
                            $clearArchivedPrior = $true
                        }
                    }
                } catch { Write-Host ('[CHAT] BIN CLEAR v3: архивный ретеншн не отработал: {0}' -f $_.Exception.Message) }

                # 5) Новая generation ledger + пустой manifest.
                try {
                    $clearLedgerPath = Get-ChatLedgerPath
                    $clearLedgerDir = Split-Path -Parent $clearLedgerPath
                    if (-not (Test-Path -LiteralPath $clearLedgerDir -PathType Container)) { [void][System.IO.Directory]::CreateDirectory($clearLedgerDir) }
                    $clearGeneration = @{
                        kind     = 'generation'
                        schema   = 1
                        ts_utc   = [DateTime]::UtcNow.ToString('o')
                        reason   = 'clear-bin-v2'
                    }
                    $clearGenJson = ConvertTo-Json -InputObject $clearGeneration -Depth 4 -Compress
                    $clearGenBytes = $script:Utf8NoBom.GetBytes($clearGenJson + "`n")
                    $clearGenShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
                    $clearGenFs = [System.IO.File]::Open($clearLedgerPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, $clearGenShare)
                    try { $clearGenFs.Write($clearGenBytes, 0, $clearGenBytes.Length); $clearGenFs.Flush() } finally { $clearGenFs.Dispose() }
                    # TWAI-CHAT-LEDGER2: сброс in-memory реестра сразу после записи
                    # generation: файл на диске чист, но без сброса старые
                    # tombstone'ы в памяти доживали до следующего опроса, и каскад
                    # помечал все новые сообщения/сессии "Не актуально. Более раннее
                    # сообщение было удалено." Смещение ledger - на новую длину файла.
                    Reset-ChatLedgerState
                    try { $script:State.LedgerOffset = [long](Get-Item -LiteralPath $clearLedgerPath -ErrorAction Stop).Length } catch { $script:State.LedgerOffset = [long]0 }
                } catch { Write-Host ('[CHAT] BIN CLEAR v3: новая generation ledger не записана: {0}' -f $_.Exception.Message) }
                try {
                    $script:Investigations.Items = @{}
                    $script:Investigations.Order = [System.Collections.Generic.List[string]]::new()
                    Write-ChatInvestigationsManifest
                } catch { }
                # 7) Пересоздать task-wait сессию (если она была активной): раннер
                #    ждёт задачу в той же структуре, чат после F5 - чистый.
                $clearWaitRecreated = $false
                if ($null -ne $clearWaitSessionConfig -and -not [string]::IsNullOrWhiteSpace($clearWaitModelDir)) {
                    try {
                        if (-not (Test-Path -LiteralPath $clearWaitDir -PathType Container)) { New-Item -ItemType Directory -Path $clearWaitDir -Force | Out-Null }
                        if (-not (Test-Path -LiteralPath $clearWaitModelDir -PathType Container)) { New-Item -ItemType Directory -Path $clearWaitModelDir -Force | Out-Null }
                        [System.IO.File]::WriteAllText((Join-Path $clearWaitModelDir 'live_transcript.txt'), '', (New-Object System.Text.UTF8Encoding($true)))
                        foreach ($clearWaitFile in @('user_chat.txt', 'chat_delivery.jsonl')) {
                            [System.IO.File]::WriteAllText((Join-Path $clearWaitModelDir $clearWaitFile), '', (New-Object System.Text.UTF8Encoding($false)))
                        }
                        [System.IO.File]::WriteAllText((Join-Path $clearWaitDir 'chat_inbox.jsonl'), '', (New-Object System.Text.UTF8Encoding($false)))
                        try { $clearWaitSessionConfig.mode = 'awaiting_task' } catch { }
                        $clearWaitJson = ConvertTo-Json -InputObject $clearWaitSessionConfig -Depth 6 -Compress
                        [System.IO.File]::WriteAllText((Join-Path $clearWaitModelDir 'chat_session.json'), $clearWaitJson, (New-Object System.Text.UTF8Encoding($false)))
                        $clearWaitRecreated = $true
                    } catch { Write-Host ('[CHAT] BIN CLEAR v3: task-wait сессия не пересоздана: {0}' -f $_.Exception.Message) }
                }
                # 6) Сброс состояния сервера: смещения клиентов сбрасывает
                #    refreshRequested (вкладка перезагрузится на чистый чат).
                $script:State.TranscriptPath = ''
                $script:State.RunDir = ''
                $script:State.RunId = ''
                $script:State.Model = ''
                $script:State.RunFinished = $false
                $script:State.LastSwitch = $null
                $script:State.LastSessionConfig = $null
                $script:State.RunState = $null
                $script:State.LastActivityUtc = $null
                try { $script:PriorSnapshotted.Clear() } catch { }
                $script:State.RefreshRequestedUtc = [DateTime]::UtcNow
                Write-Host ('[CHAT] BIN CLEAR v4: удалено {0} элементов; prior-архив={1}; task-wait пересоздан={2}; stop={3}; bridge\telemetry сохранена' -f $clearRemoved, $clearArchivedPrior, $clearWaitRecreated, $clearStoppedRun)
                # TWAI-BINKILL-RESTART1: при hardKill=true автоматически поднимаем
                # каскад заново (llama-server + runner). Self (chat на 8090) жив
                # и переиспользуется. Без этого пользователь видит красную ошибку
                # "Раннер не виден, сервер чата" и мёртвый UI.
                $clearRestarted = $false
                if ($clearHardKill) {
                    try { $clearRestarted = Restart-TeamWorkAICascade -ApiToken ([string]$script:SessionToken) }
                    catch { Write-Host ('[CHAT] BIN CLEAR v4: restart failed: {0}' -f $_.Exception.Message) }
                }
                $reply = @{
                    ok             = $true
                    removedCount   = $clearRemoved
                    stoppedRun     = $clearStoppedRun
                    archivedPrior  = $clearArchivedPrior
                    waitRecreated  = $clearWaitRecreated
                    telemetryPreserved = $true
                    hardKill       = $clearHardKill
                    cascadeStopped = $clearHardKill
                    restarted      = $clearRestarted
                }
                Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $reply -Depth 3 -Compress)
            }
            catch {
                Send-ChatResponse -Response $response -StatusCode 500 -ContentType 'application/json; charset=utf-8' -Body ('{"ok":false,"error":"' + ($_.Exception.Message -replace '"', '\"') + '"}')
            }
            return
        }
        # TEAMWORKAI-CHAT-RULES4: сканирование каталога правил (.md только верхний уровень).
        # Запускается по Enter в поле пути директории. Сохранённые режимы из
        # chat_rules_config.json приоритетнее; для новых файлов - dynamic.
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/api/rules-scan') {
            $scanPath = [string]$request.QueryString['path']
            if ([string]::IsNullOrWhiteSpace($scanPath)) {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"empty path"}'
                return
            }
            try {
                if (-not [System.IO.Path]::IsPathRooted($scanPath)) {
                    $scanPath = Join-Path $script:State.WorkspaceRoot $scanPath
                }
                $scanPath = [System.IO.Path]::GetFullPath($scanPath)
            }
            catch {
                Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body '{"ok":false,"error":"invalid path"}'
                return
            }
            if (-not (Test-Path -LiteralPath $scanPath -PathType Container)) {
                Send-ChatResponse -Response $response -StatusCode 404 -ContentType 'application/json; charset=utf-8' -Body ('{"ok":false,"error":"directory not found: ' + ($scanPath -replace '"', '\"') + '"}')
                return
            }
            # Сохранённые режимы файлов именно этой директории (приоритет над дефолтом).
            $savedModes = @{}
            $savedConfig = Read-RulesConfig
            if ($null -ne $savedConfig -and $null -ne $savedConfig.directories) {
                foreach ($cfgDir in @($savedConfig.directories)) {
                    $cfgPath = [string]$cfgDir.path
                    if ([string]::IsNullOrWhiteSpace($cfgPath)) { continue }
                    try {
                        if (-not [System.IO.Path]::IsPathRooted($cfgPath)) {
                            $cfgPath = Join-Path $script:State.WorkspaceRoot $cfgPath
                        }
                        $cfgPath = [System.IO.Path]::GetFullPath($cfgPath)
                    }
                    catch { continue }
                    if ($cfgPath -ne $scanPath) { continue }
                    foreach ($cfgFile in @($cfgDir.files)) {
                        $cfgName = [string]$cfgFile.name
                        if (-not [string]::IsNullOrWhiteSpace($cfgName)) {
                            $savedModes[$cfgName] = [string]$cfgFile.mode
                        }
                    }
                }
            }
            $scanFiles = @()
            foreach ($file in (Get-ChildItem -LiteralPath $scanPath -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object -Property Name)) {
                $fileMode = 'dynamic'
                if ($savedModes.ContainsKey($file.Name)) { $fileMode = $savedModes[$file.Name] }
                $scanFiles += @{ name = $file.Name; mode = $fileMode }
            }
            $scanReply = @{ ok = $true; path = $scanPath; files = @($scanFiles) }
            Send-ChatResponse -Response $response -StatusCode 200 -ContentType 'application/json; charset=utf-8' -Body (ConvertTo-Json -InputObject $scanReply -Depth 4 -Compress)
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -eq '/favicon.ico') {
            Send-ChatResponse -Response $response -StatusCode 204 -ContentType 'text/plain; charset=utf-8' -Body ''
            return
        }
        Send-ChatResponse -Response $response -StatusCode 404 -ContentType 'text/plain; charset=utf-8' -Body 'not found'
    }
    catch {
        $message = $_.Exception.Message
        Write-Host ('[CHAT] Request error: {0}' -f $message)
        $errorJson = ConvertTo-Json -InputObject @{ ok = $false; error = $message } -Compress -Depth 3
        try {
            Send-ChatResponse -Response $response -StatusCode 400 -ContentType 'application/json; charset=utf-8' -Body $errorJson
        }
        catch {
            try { $response.Abort() } catch { }
        }
    }
}

$script:HtmlPage = @'
<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>TeamWorkAI Chat v3.6.0</title>
<style>
:root { color-scheme: light dark; }
* { box-sizing: border-box; }
html, body { height: 100%; margin: 0; }
body {
    display: flex; flex-direction: column; height: 100vh;
    font-family: system-ui, -apple-system, "Segoe UI", sans-serif; font-size: 14px;
    background: #f4f6f9; color: #1e293b;
}
@media (prefers-color-scheme: dark) {
    body { background: #0f172a; color: #e2e8f0; }
    .bubble { background: #1e293b; }
    .bubble-agent { background: linear-gradient(135deg, #2b2345 0%, #4a2447 100%); border-color: #4b3a6a; }
    .bubble-model { background: #1e3a5c; border-color: #2f5277; }
    .bubble-tool { background: #1d3431; border-color: #33534e; }
    .bubble-user { background: #3b2c25; border-color: #5a4437; }
    .bubble-system { background: #30283c; border-color: #4c3d5f; }
    .tool-card { background: #16233a; border-color: #334155 !important; }
    .bubble-tool.tool-card { background: #1d3431; border-color: #33534e !important; }
    .tool-call { background: #0f172a !important; }
    .head-meta, .quote, .subtle { color: #a7b5c8 !important; }
    .divider span { background: #1e293b; color: #94a3b8; }
    .badge.AGENT { background: #3a2f57; color: #e8dcf8; }
    .badge.MODEL { background: #3a5a7c; color: #c8e0f5; }
    .badge.TOOL { background: #254844; color: #d3efea; }
    .badge.USER { background: #5a4032; color: #ffeadb; }
    .badge.SYSTEM { background: #49395b; color: #eee1fa; }
    .bubble.user { background: #3b2c25; }
    .token-info  { background: rgba(180,215,245,.10); }
    .token-delta { color: #79b8f0; }
    .token-delta.negative { color: #4ade80; }
    .status-note { color: #a7b5c8; }
    .status-note.delivered { color: #4ade80; }
    .status-note.error { color: #f87171; }
    .targets-note { color: #93c5fd; margin-top: 3px; }
    .model-block { border-color: rgba(100,116,139,.40); background: rgba(15,23,42,.55); }
    .mb-stat { background: rgba(121,184,240,.10); }
    .mb-stat.mb-live { color: #4ade80; background: rgba(74,222,128,.10); }
    .mb-stat.mb-done { color: #79b8f0; }
    .final-bar { border-color: rgba(100,116,139,.55); background: rgba(121,184,240,.08); }
    .final-link { color: #79b8f0; }
    .final-body { background: #0f172a; border-color: rgba(100,116,139,.35); }
    .final-body.final-error { color: #f87171; }
    .mb-foot-bar { border-color: rgba(100,116,139,.5); background: rgba(121,184,240,.06); }
    .mb-foot-link { color: #79b8f0; }
    .mb-foot-body { background: #0f172a; border-color: rgba(100,116,139,.35); }
    .mb-foot-body.mb-foot-error { color: #f87171; }
    .modelchip { border-color: rgba(100,116,139,.4); background: rgba(30,41,59,.4); }
    .modelchip.checked { background: rgba(37,99,235,.18); border-color: rgba(79,140,235,.5); }
}
header {
    display: flex; align-items: center; gap: 10px; padding: 10px 14px;
    border-bottom: 1px solid rgba(100,116,139,.35); flex: 0 0 auto; min-height: 52px;
    /* TWAI-CHAT-SETTINGS2: клик по шапке открывает/закрывает настройки. */
    cursor: pointer;
}
.header-title { font-weight: 700; white-space: nowrap; }
/* TWAI-CHAT-SETTINGS2: правая группа шапки прижата к правому краю. */
.header-right { display: flex; align-items: center; gap: 10px; margin-left: auto; }
#dot { width: 10px; height: 10px; border-radius: 50%; background: #94a3b8; flex: 0 0 auto; }
#dot.recent { background: #22c55e; }
#dot.finished { background: #64748b; }
#dot.missing { background: #f59e0b; }
/* TWAI-PROFILETOGGLE1 + TWAI-INETTOGGLE1: два выключателя в шапке - режим
   следующего прогона DEV/ACT и "Разрешить интернет" (AllowInternet). Оба рядом
   с индикатором (#dot). Audit и AllowLocalNetwork этими переключателями не
   задаются. Цвета - полупрозрачные, чтобы читались и в светлой, и в тёмной теме. */
#profile-toggle, #internet-toggle { display: inline-flex; align-items: center; gap: 7px; font-size: 11px; font-weight: 700; letter-spacing: .04em; padding: 3px 10px; border-radius: 12px; border: 1px solid rgba(100,116,139,.4); background: transparent; color: inherit; cursor: pointer; flex: 0 0 auto; line-height: 1.2; }
#profile-toggle:hover, #internet-toggle:hover { border-color: rgba(37,99,235,.6); }
#profile-toggle.pt-act:hover { border-color: rgba(245,158,11,.7); }
#profile-toggle .pt-track, #internet-toggle .pt-track { position: relative; width: 26px; height: 13px; border-radius: 8px; background: rgba(37,99,235,.5); transition: background .15s ease; flex: 0 0 auto; }
#profile-toggle .pt-knob, #internet-toggle .pt-knob { position: absolute; top: 1px; left: 1px; width: 11px; height: 11px; border-radius: 50%; background: #fff; box-shadow: 0 1px 2px rgba(15,23,42,.35); transition: left .15s ease; }
#profile-toggle.pt-act .pt-track { background: rgba(245,158,11,.65); }
#profile-toggle.pt-act .pt-knob { left: 14px; }
#profile-toggle.pt-act { border-color: rgba(245,158,11,.55); }
#profile-toggle .pt-label, #internet-toggle .pt-label { min-width: 27px; text-align: left; }
/* TWAI-INETTOGGLE1: состояния выключателя "Разрешить интернет":
   inet-on - зелёный трек, knob справа; inet-off - серый трек, knob слева. */
#internet-toggle.inet-on .pt-track { background: rgba(34,197,94,.65); }
#internet-toggle.inet-on { border-color: rgba(34,197,94,.55); }
#internet-toggle.inet-on .pt-knob { left: 14px; }
#internet-toggle.inet-off .pt-track { background: rgba(100,116,139,.45); }
#internet-toggle.inet-off { border-color: rgba(100,116,139,.4); opacity: .8; }
#model { font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; max-width: 32vw; }
#rundir { font-size: 12px; opacity: .7; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex: 1 1 auto; }
#token-summary {
    font-size: 12px; opacity: .82; font-variant-numeric: tabular-nums;
    white-space: nowrap; padding: 2px 8px; border-radius: 6px;
    background: rgba(42,90,138,.08); flex: 0 0 auto;
}
/* TWAI-CHAT-HEADER-STATS1: время работы чата/модели и медианные скорости - слева от статистики токенов. */
#uptime-stats, #median-stats {
    font-size: 12px; opacity: .82; font-variant-numeric: tabular-nums;
    white-space: nowrap; padding: 2px 8px; border-radius: 6px;
    background: rgba(42,90,138,.08); flex: 0 0 auto;
}
@media (max-width: 900px) {
    #uptime-stats, #median-stats { display: none; }
}
.header-actions { display: flex; gap: 6px; flex: 0 0 auto; }
#feed { flex: 1 1 auto; overflow-y: auto; padding: 14px 16px 20px; scroll-behavior: auto; }
.row { display: flex; margin: 7px 0; }
.row.right { justify-content: flex-end; }
.bubble { max-width: min(86%, 1100px); min-width: 160px; border: 1px solid transparent; border-radius: 12px; padding: 8px 12px; background: #fff; box-shadow: 0 1px 2px rgba(15,23,42,.045); overflow-wrap: anywhere; }
.bubble-agent { background: linear-gradient(135deg, #f2e7fc 0%, #fce4f1 100%); border-color: #edd9f5; }
.bubble-model { background: #e8f2fc; border-color: #c8ddf5; }
.bubble-tool { background: #eff9f8; border-color: #dcefeb; }
.bubble-user { background: #fff4ec; border-color: #f4e4d8; }
.bubble-system { background: #f7f2fb; border-color: #ebe2f3; }
.bubble.user { background: #fff4ec; }
.head-meta { display: flex; align-items: center; flex-wrap: wrap; gap: 7px; margin-bottom: 4px; font-size: 12px; color: #64748b; cursor: pointer; user-select: none; }
.badge { font-size: 10px; font-weight: 700; letter-spacing: .04em; padding: 2px 7px; border-radius: 8px; }
.badge.AGENT { background: #ece0f9; color: #5b4a7a; }
.badge.MODEL { background: #d6e8f8; color: #2a5a8a; }
.badge.TOOL { background: #d9efeb; color: #2d625b; }
.badge.USER { background: #f5e1d3; color: #85563d; }
.badge.SYSTEM { background: #e9def2; color: #634b79; }
.token-info {
    font-variant-numeric: tabular-nums; font-size: 11px;
    padding: 1px 6px; border-radius: 6px;
    background: rgba(42,90,138,.08); opacity: .85;
}
.token-delta {
    font-variant-numeric: tabular-nums; font-size: 11px;
    opacity: .8; color: #2a6fb0;
}
.token-delta.negative { color: #15803d; }
.quote { color: #64748b; overflow-wrap: anywhere; white-space: pre-wrap; }
.more-note { font-size: 12px; color: #94a3b8; margin-top: 4px; }
.body-text { white-space: pre-wrap; word-break: break-word; line-height: 1.48; }
.tool-card { border: 1px solid #cbd5e1; border-radius: 10px; padding: 8px 10px; background: #fff; }
.bubble-tool.tool-card { background: #eff9f8; border-color: #dcefeb; }
.tool-call, .tool-result { font-family: Consolas, "Courier New", monospace; font-size: 12px; white-space: pre-wrap; overflow-wrap: anywhere; word-break: break-word; }
.tool-call { background: #f8fafc; border-radius: 6px; padding: 7px; margin-top: 5px; }
.tool-result { border-top: 1px dashed rgba(100,116,139,.4); margin-top: 7px; padding-top: 7px; }
.divider { text-align: center; margin: 14px 0; }
.divider span { font-size: 12px; color: #64748b; background: #eef2f7; border-radius: 10px; padding: 3px 12px; }
.status-note { font-size: 11px; color: #6d28d9; opacity: .9; margin-top: 5px; }
.status-note.delivered { color: #15803d; }
.status-note.error { color: #b91c1c; }
.targets-note { font-size: 11px; color: #2563eb; opacity: .9; margin-top: 5px; }
#hint { padding: 7px 16px; font-size: 12px; color: #b45309; display: none; border-bottom: 1px solid rgba(100,116,139,.2); }
#cfgbar { display: flex; align-items: center; flex-wrap: wrap; gap: 6px 10px; padding: 4px 0; }
#cfgbar .cfg-label { font-size: 12px; font-weight: 600; font-family: Consolas, "Courier New", monospace; opacity: .8; }
#cfgbar input { flex: 1 1 220px; min-width: 150px; font: inherit; font-size: 13px; padding: 5px 8px; border-radius: 8px; border: 1px solid rgba(100,116,139,.45); background: #fff; color: inherit; }
#cfgbar input:disabled { opacity: .55; cursor: not-allowed; }
#cfgbar .cfg-note { font-size: 11px; color: #d97706; flex-basis: 100%; display: none; }
/* TWAI-CHAT-PRIORCAP2: сегментированный переключатель лимита строк архива (F5). */
.prior-lines-switch { display: inline-flex; border-radius: 8px; overflow: hidden; border: 1px solid rgba(100,116,139,.45); }
.prior-lines-switch .prior-btn { font: inherit; font-size: 12px; line-height: 1.2; padding: 5px 10px; border: none; border-right: 1px solid rgba(100,116,139,.35); background: #fff; color: #334155; cursor: pointer; white-space: nowrap; }
.prior-lines-switch .prior-btn:last-child { border-right: none; }
.prior-lines-switch .prior-btn:hover { background: #eef2f7; }
.prior-lines-switch .prior-btn.active { background: #2563eb; color: #fff; font-weight: 600; }
.prior-lines-switch .prior-btn:disabled { opacity: .55; cursor: not-allowed; }
#jump { position: absolute; right: 24px; bottom: 86px; display: none; background: #2563eb; color: white; border: 0; }
footer { display: flex; gap: 8px; padding: 10px 14px; border-top: 1px solid rgba(100,116,139,.35); flex: 0 0 auto; }
#input { flex: 1 1 auto; resize: none; font: inherit; padding: 9px 10px; border-radius: 10px; border: 1px solid rgba(100,116,139,.45); background: transparent; color: inherit; max-height: 150px; min-height: 38px; }
button { font: inherit; padding: 7px 11px; border-radius: 9px; border: 1px solid rgba(100,116,139,.45); background: transparent; color: inherit; cursor: pointer; }
button:hover { background: rgba(100,116,139,.12); }
button:disabled, textarea:disabled { opacity: .45; cursor: not-allowed; }
#send { font-weight: 600; min-width: 104px; }
/* TWAI-CHAT-CONTROL1: кнопка останова размышления модели. */
#stopbtn { font-weight: 600; min-width: 74px; color: #b91c1c; border-color: rgba(185,28,28,.55); }
#stopbtn:hover:not(:disabled) { background: rgba(185,28,28,.12); }
#stopbtn:disabled { color: #64748b; border-color: rgba(100,116,139,.45); }
@media (prefers-color-scheme: dark) {
    #stopbtn { color: #f87171; }
    #stopbtn:disabled { color: #94a3b8; }
}
.model-block { border: 1px solid rgba(100,116,139,.32); border-radius: 12px; margin: 10px 0; padding: 4px 8px 7px; background: rgba(100,116,139,.06); }
.model-block.done { background: rgba(100,116,139,.045); }
.mb-head { display: flex; align-items: center; flex-wrap: wrap; gap: 7px; cursor: pointer; user-select: none; font-size: 12.5px; font-weight: 600; padding: 4px; border-radius: 8px; }
.mb-head:hover { background: rgba(100,116,139,.10); }
.mb-chev { font-size: 11px; opacity: .7; width: 12px; text-align: center; flex: 0 0 auto; }
.mb-title { overflow-wrap: anywhere; }
.mb-del { margin-left: auto; flex: 0 0 auto; cursor: pointer; user-select: none; opacity: .55; font-size: 12px; line-height: 1; padding: 0 4px; border-radius: 5px; color: #94a3b8; }
.mb-del:hover { opacity: 1; color: #f87171; background: rgba(248,113,113,.16); }
.msg-close-x { float: right; cursor: pointer; user-select: none; opacity: .55; font-size: 12px; line-height: 1.4; padding: 0 4px; border-radius: 5px; color: #94a3b8; }
.msg-close-x:hover { opacity: 1; color: #f87171; background: rgba(248,113,113,.16); }
/* TWAI-CHAT-LEDGER1: каскад актуальности (серые "не актуально"). */
.stale { opacity: .55; }
.stale-note { font-size: 11px; color: #b45309; margin-top: 4px; }
.mb-stale { color: #b45309; }
/* TWAI-CHAT-USERX2: X у USER-сообщения живёт в шапке облака (head-meta),
   выровнен по правому краю строки заголовка. */
.head-meta .msg-close-x { float: none; margin-left: auto; }
.mb-stat { font-size: 11px; font-weight: 500; opacity: .85; font-variant-numeric: tabular-nums; padding: 1px 7px; border-radius: 6px; background: rgba(42,90,138,.10); white-space: nowrap; }
.mb-stat.mb-live { color: #15803d; background: rgba(21,128,61,.10); }
.mb-stat.mb-done { color: #2a6fb0; }
.mb-body { margin-top: 3px; }
.model-block.closed .mb-body { display: none; }
.badge.MODEL { display: inline-block; max-width: 300px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; vertical-align: middle; }
.final-bar { display: flex; align-items: center; flex-wrap: wrap; gap: 6px; cursor: pointer; user-select: none; font-size: 12px; margin-top: 6px; padding: 6px 9px; border: 1px dashed rgba(100,116,139,.55); border-radius: 8px; background: rgba(42,90,138,.07); }
.final-bar:hover { background: rgba(42,90,138,.13); }
.final-bar-title { font-weight: 600; }
.final-link-row { display: flex; align-items: center; flex-wrap: wrap; gap: 6px; margin-top: 6px; font-size: 12px; }
.final-link { color: #2563eb; font-weight: 600; }
.final-path { font-family: Consolas, "Courier New", monospace; font-size: 11px; opacity: .8; overflow-wrap: anywhere; }
.final-body { font-family: Consolas, "Courier New", monospace; font-size: 12px; white-space: pre-wrap; overflow-wrap: anywhere; word-break: break-word; line-height: 1.45; background: #f8fafc; border: 1px solid rgba(100,116,139,.25); border-radius: 8px; padding: 8px 10px; margin-top: 6px; max-height: 480px; overflow-y: auto; }
.final-body.final-error { color: #b91c1c; }
/* TWAI-FINALFOOT1: lower row of the model block with the answer (visible even when collapsed). */
.mb-foot { margin-top: 4px; }
.mb-foot-bar { display: flex; align-items: center; flex-wrap: wrap; gap: 5px; cursor: pointer; user-select: none; font-size: 12px; padding: 5px 8px; border: 1px solid rgba(100,116,139,.35); border-radius: 8px; background: rgba(42,90,138,.06); }
.mb-foot-bar:hover { background: rgba(42,90,138,.13); }
.mb-foot-chev { font-size: 10px; opacity: .7; width: 10px; text-align: center; flex: 0 0 auto; }
.mb-foot-label { font-weight: 600; opacity: .8; flex: 0 0 auto; }
.mb-foot-preview { overflow-wrap: anywhere; opacity: .9; }
.mb-foot-hint { font-size: 11px; opacity: .65; white-space: nowrap; }
.mb-foot-link-row { display: flex; align-items: center; flex-wrap: wrap; gap: 5px; margin-top: 4px; font-size: 11px; padding: 0 8px; }
.mb-foot-link { color: #2563eb; font-weight: 600; }
.mb-foot-path { font-family: Consolas, "Courier New", monospace; font-size: 10px; opacity: .65; overflow-wrap: anywhere; }
.mb-foot-body { font-family: Consolas, "Courier New", monospace; font-size: 12px; white-space: pre-wrap; overflow-wrap: anywhere; word-break: break-word; line-height: 1.45; background: #f8fafc; border: 1px solid rgba(100,116,139,.25); border-radius: 8px; padding: 8px 10px; margin: 5px 8px 2px; max-height: 420px; overflow-y: auto; }
.mb-foot-body.mb-foot-error { color: #b91c1c; }
.final-note-row { display: flex; align-items: center; flex-wrap: wrap; gap: 6px; margin-top: 6px; font-size: 12px; }
.final-note-label { opacity: .8; }
/* TWAI-MODELSELECT1: model selection panel near the send button. */
#modelbar { display: flex; align-items: center; flex-wrap: wrap; gap: 5px 8px; padding: 6px 14px; border-top: 1px solid rgba(100,116,139,.2); flex: 0 0 auto; }
.modelbar-label { font-size: 12px; font-weight: 600; opacity: .8; flex: 0 0 auto; }
.modellist { display: flex; flex-wrap: wrap; gap: 4px 6px; flex: 1 1 auto; }
.modelchip { display: inline-flex; align-items: center; gap: 3px; font-size: 12px; padding: 2px 8px; border-radius: 12px; border: 1px solid rgba(100,116,139,.35); background: rgba(100,116,139,.05); cursor: pointer; user-select: none; }
.modelchip input { margin: 0; cursor: pointer; }
.modelchip.modelall { font-weight: 600; }
.modelchip.checked { background: rgba(37,99,235,.12); border-color: rgba(37,99,235,.4); }
.modelbar-refresh { font-size: 12px; padding: 2px 8px; border-radius: 8px; border: 1px solid rgba(100,116,139,.35); cursor: pointer; flex: 0 0 auto; }
.modelbar-refresh:hover { background: rgba(100,116,139,.12); }
/* TWAI-MODELBAR-CHECK1/CHECK2: статус сверки с TeamWorkAI_models.ini / TeamWorkAI_router.bat. */
.modelbar-status { flex-basis: 100%; font-size: 11px; color: #b45309; }
.modelbar-status.err { color: #ef4444; }
.modelchip.modelchip-missing { border-color: rgba(239,68,68,.6); color: #ef4444; }
/* TWAI-UICOLUMNS2: две колонки-группы из двух строк: облачко "Все" в #modelbar
   ровно над кнопкой в footer. Одинаковые фиксированные ширины в обеих строках
   (одинаковые gap 8px и padding 14px) дают вертикальное выравнивание колонок. */
.ui-col { display: flex; align-items: center; justify-content: center; flex: 0 0 auto; }
/* TWAI-UICOLUMNS3: колонки шириной В РОВНУЮ в кнопку; кнопка и облачко
   заполняют колонку целиком - ширина облачка == ширина кнопки. */
.ui-col-send { width: 104px; }
.ui-col-stop { width: 74px; }
.ui-col > button, .ui-col > .modelchip { width: 100%; }
.ui-col > .modelchip { justify-content: center; }
/* TWAI-UICOLUMNS3: общая группа колонок в modelbar и в footer: внутренний
   отступ 16px (прежняя "прослойка" между кнопками была ~38px).
   Выравнивание строк держится на одинаковых ширинах колонок, одинаковом
   gap группы и общем padding-right 14px обеих строк. */
.ui-group { display: flex; gap: 16px; flex: 0 0 auto; }
/* Колонка B: чекбокс стопа - красный оттенок в тон кнопке Стоп. */
.stopallchip { border-color: rgba(185,28,28,.45); }
.stopallchip:has(input:checked) { background: rgba(185,28,28,.12); border-color: rgba(185,28,28,.6); }
/* TWAI-SENDMODE2: переключатель "Текущая"/"Всем" и его CSS удалены -
   галочки панели "Модели" единственный источник выбора получателей. */
/* TWAI-PROGRESS1: индикатор загрузки/поиска в шапке. */
#progress { display: none; align-items: center; gap: 5px; font-size: 12px; padding: 2px 8px; border-radius: 6px; background: rgba(245,158,11,.10); flex: 0 0 auto; }
#progress .spinner { width: 12px; height: 12px; border: 2px solid rgba(245,158,11,.3); border-top-color: #f59e0b; border-radius: 50%; animation: spin 0.8s linear infinite; flex: 0 0 auto; }
@keyframes spin { to { transform: rotate(360deg); } }
@media (max-width: 720px) {
    header { flex-wrap: wrap; }
    #model { max-width: 55vw; }
    #rundir { flex-basis: 100%; order: 4; }
    .header-actions button { padding: 6px 8px; }
    .bubble { max-width: 96%; }
}
</style>
</head>
<body>
<div id="headzone">
<header title="Клик - открыть или закрыть настройки. Наведение на шапку показывает вкладки телеметрии (TWAI-CHAT-TELEMETRY1).">
    <span class="header-title">TeamWorkAI Chat</span>
    <span id="dot" class="missing" aria-hidden="true"></span>
    <!-- TWAI-PROFILETOGGLE1: переключатель режима следующего прогона DEV <-> ACT.
         Одно нажатие переключает режим; Audit не выбирается этим переключателем.
         Выбор уходит с каждым сообщением в chat_inbox.jsonl (run_profile) и
         применяется раннером к прогону, который получает первую задачу из чата. -->
    <button id="profile-toggle" type="button" class="pt-dev" title="Режим следующего прогона: Development - модель меняет только файлы в директории tmp\. Нажмите, чтобы переключить на Act."><span class="pt-track"><span class="pt-knob"></span></span><span class="pt-label">DEV</span></button>
    <!-- TWAI-INETTOGGLE1: выключатель "Разрешить интернет" (AllowInternet).
         Одно нажатие переключает политику; сервер чата сразу проверяет сеть
         (адаптеры, внешний IP 1.1.1.1:443 / 8.8.8.8:53) и пишет результат в
         статусную строку шапки. Состояние хранится в
         chat\chat_network_config.json и применяется раннером к каждому
         прогону, полученному из чата. AllowLocalNetwork этим выключателем
         не задаётся: локальный loopback остаётся разрешённым всегда. -->
    <button id="internet-toggle" type="button" class="inet-on" title="Разрешить интернет: включено. Нажмите, чтобы запретить."><span class="pt-track"><span class="pt-knob"></span></span><span class="pt-label">INET</span></button>
    <div class="header-right">
        <!-- TWAI-CHAT-HEADER-STATS1: время работы чата / текущей модели и медианные скорости. -->
        <span id="uptime-stats" title=""></span>
        <span id="median-stats" title=""></span>
        <span id="token-summary" title="Контекст: потрачено / всего"></span>
        <span id="progress"><span class="spinner"></span><span id="progress-text">Поиск запуска...</span></span>
        <div class="header-actions">
            <!-- TWAI-TOGGLEALL1: одна кнопка вместо двух. Надпись динамическая:
                 всё свернуто -> "Развернуть всё" (только облака моделей),
                 развернут хоть один элемент -> "Свернуть всё" (всё, что развернуто). -->
            <button id="toggle-all" type="button" title="Развернуть всё - только облака моделей. Свернуть всё - все развернутые элементы окна (облака моделей, панели настроек, полные ответы response.md).">Развернуть всё</button>
        </div>
    </div>
</header>
<!-- TWAI-CHAT-TELEMETRY1: вкладки телеметрии под шапкой. Появляются при наведении
     на шапку; пока открыта коробочка телеметрии - видны постоянно (tel-tabs-pinned). -->
<div id="tel-tabs">
    <button id="tel-tab-settings" class="tel-tab" type="button" title="Панель настроек: Root / EntryPoint и правила загрузки (то же, что по клику на шапку).">Настройки</button>
    <button id="tel-tab-router" class="tel-tab" type="button" title="Живая телеметрия llama-server router: счётчики токенов, скорости промпта/генерации, процессы.">Llama сервер</button>
    <button id="tel-tab-dispatcher" class="tel-tab" type="button" title="Статистика диспетчера: какой раунд и какая модель работает, счётчики токенов раундов.">Диспетчер</button>
    <button id="tel-tab-console" class="tel-tab" type="button" title="Живой вывод консоли чат-сервера и раннера (console_live.log) - те же строки, что идут в бат-окна Windows.">Console Live</button>
    <!-- TWAI-TABCLOSE1: 5-я вкладка "Закрыть" прижата вправо с отступом
         14px (margin-left:auto + padding #tel-tabs 0 14px - симметрично
         левому отступу первой вкладки). Двойной клик: первый - взведение
         (красный минус), второй - полный стоп каскада. -->
    <button id="tel-tab-close" class="tel-tab tel-tab-close" type="button" title="Полный стоп каскада: llama-server, раннер, чат, консольные окна и окно браузера. Два клика: первый - взведение (красный минус), второй - стоп.">Закрыть<span id="tel-close-sign"></span></button>
</div>
<!-- TWAI-CHAT-TELEMETRY1: коробочка телеметрии. Открывается кликом по вкладке под
     шапкой; повторный клик по той же вкладке или клик по шапке закрывает её
     (кнопок свернуть/закрыть нет - вкладки сами управляют окнами). -->
<div id="tel-panel" class="tel-hidden">
    <div id="tel-panel-head">
        <span id="tel-panel-title"></span>
    </div>
    <div id="tel-panel-body">
        <div id="tel-router-grid"></div>
        <div id="tel-log"></div>
    </div>
</div>
</div>
<div id="hint" role="status"></div>
<style>
/* TWAI-CHAT-RULES1: панель управления правилами загрузки. */
#rulesbar { margin: 8px 0 0 0; font-size: 13px; }
#rulesbar h2 { margin: 0 0 8px 0; font-size: 15px; color: #1e293b; }
#rulesbar .rules-dir { margin-bottom: 10px; padding-bottom: 8px; border-bottom: 1px dashed rgba(100,116,139,.2); }
#rulesbar .rules-dir:last-child { border-bottom: none; margin-bottom: 0; }
#rulesbar .rules-dir-label { font-weight: 700; color: #334155; margin-bottom: 6px; display: flex; gap: 6px; align-items: center; }
#rulesbar .rules-dir-input { flex: 1; padding: 4px 8px; border: 1px solid rgba(100,116,139,.3); border-radius: 5px; font-size: 12px; }
#rulesbar .rules-dir-btn { padding: 4px 10px; border: 1px solid rgba(100,116,139,.35); border-radius: 5px; background: #f1f5f9; color: #334155; cursor: pointer; font-size: 12px; }
#rulesbar .rules-dir-btn:hover { background: #e2e8f0; }
#rulesbar .rules-actions { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin-top: 10px; }
#rulesbar .rules-dir-add { margin-top: 0; padding: 5px 12px; border: 1px solid rgba(37,99,235,.5); border-radius: 5px; background: rgba(37,99,235,.1); color: #2563eb; cursor: pointer; font-size: 12px; font-weight: 600; }
#rulesbar .rules-dir-add:hover { background: rgba(37,99,235,.18); }
#rulesbar .rules-file { display: flex; gap: 8px; align-items: center; margin: 3px 0; padding: 4px 6px; border-radius: 5px; }
#rulesbar .rules-file:hover { background: rgba(37,99,235,.05); }
#rulesbar .rules-file-name { flex: 1; font-size: 12px; color: #334155; font-family: ui-monospace, SFMono-Regular, Consolas, monospace; }
#rulesbar .rules-file-mode { font-size: 11px; font-weight: 600; padding: 2px 7px; border-radius: 10px; border: 1px solid; cursor: pointer; user-select: none; }
#rulesbar .rules-file-mode.forced { background: rgba(16,185,129,.12); border-color: rgba(16,185,129,.45); color: #10b981; }
#rulesbar .rules-file-mode.dynamic { background: rgba(245,158,11,.12); border-color: rgba(245,158,11,.45); color: #f59e0b; }
#rulesbar .rules-file-mode.disabled { background: rgba(148,163,184,.12); border-color: rgba(148,163,184,.45); color: #64748b; }
#rulesbar .rules-file-mode.selected { border-color: currentColor; opacity: 1; }
#rulesbar .rules-save { margin-top: 10px; padding: 6px 14px; border: 1px solid rgba(37,99,235,.5); border-radius: 6px; background: #2563eb; color: #fff; cursor: pointer; font-size: 13px; font-weight: 600; }
#rulesbar .rules-save:hover { background: #1d4ed8; }
#rulesbar .rules-save:disabled { opacity: .5; cursor: not-allowed; }
#rulesbar .rules-bin-clear { margin-top: 0; padding: 6px 14px; border: 1px solid rgba(248,113,113,.5); border-radius: 6px; background: rgba(248,113,113,.08); color: #f87171; cursor: pointer; font-size: 13px; font-weight: 600; }
#rulesbar .rules-bin-clear:hover { background: rgba(248,113,113,.18); }
#rulesbar .rules-bin-clear:disabled { opacity: .5; cursor: not-allowed; }
#rulesbar .rules-status { margin-top: 8px; font-size: 12px; color: #64748b; min-height: 16px; }
#rulesbar .rules-status.ok { color: #10b981; font-weight: 600; }
#rulesbar .rules-status.err { color: #ef4444; font-weight: 600; }
/* TWAI-CHAT-SETTINGS1: общая раскладушка настроек - Root/EntryPoint и правила загрузки. */
/* TWAI-CHAT-SETTINGS2: рамка/фон живут на контенте - свёрнутая панель не оставляет пустой коробки. */
#settingsbar { margin: 8px 0; flex: 0 0 auto; }
/* TWAI-CHAT-SETTINGS3: фон панели настроек - светло-коричневый (тёплый серо-коричневый, почти белый),
   чтобы панель не сливалась с фоном окна (#f4f6f9). В тёмной теме - тёмный тёплый тон, см. media block. */
#settingsbar-content { border: 1px solid rgba(146,124,100,.45); border-radius: 8px; padding: 10px 12px; background: #f1ebe2; font-size: 13px; }
#settingsbar-content.collapsed { display: none; }
#settingsbar-content.expanded { display: block; }

/* TWAI-CHAT-TELEMETRY1: вкладки-закладки свисают из шапки вниз (крепление сверху, скругление снизу, фон = цвет шапки); коробочки телеметрии. */
#headzone { position: relative; }
#tel-tabs { display: none; justify-content: flex-start; gap: 6px; padding: 0 14px; margin-top: -1px; }
#headzone:hover #tel-tabs, #headzone.tel-tabs-pinned #tel-tabs { display: flex; }
.tel-tab { padding: 4px 14px; font-size: 12px; font-weight: 600; color: #475569; background: #f4f6f9; border: 1px solid rgba(146,124,100,.45); border-top: 1px solid rgba(100,116,139,.35); border-radius: 0 0 8px 8px; cursor: pointer; }
.tel-tab:hover { background: #ffffff; color: #1e293b; }
.tel-tab.active { background: #f4f6f9; color: #2563eb; border-color: rgba(37,99,235,.55); border-top: none; }
/* TWAI-TABCLOSE1: 5-я вкладка "Закрыть" прижата вправо (margin-left:auto)
   с отступом 14px от правого края - как слева (padding #tel-tabs 0 14px). */
.tel-tab-close { margin-left: auto; }
.tel-tab-close .tel-close-sign { color: #ef4444; font-weight: 700; padding-left: 6px; }
.tel-tab-close.armed { color: #ef4444; border-color: rgba(239,68,68,.55); }
#tel-panel { margin: 6px 0 0 0; flex: 0 0 auto; border: 1px solid rgba(146,124,100,.45); border-radius: 8px; background: #f1ebe2; font-size: 13px; }
#tel-panel.tel-hidden { display: none; }
#tel-panel-head { display: flex; align-items: center; gap: 8px; padding: 6px 10px; border-bottom: 1px solid rgba(146,124,100,.3); }
#tel-panel-title { font-weight: 700; color: #334155; flex: 0 1 auto; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
#tel-panel-body { padding: 8px 10px 10px 10px; }
#tel-router-grid { display: none; grid-template-columns: max-content 1fr; gap: 2px 12px; font-family: ui-monospace, SFMono-Regular, Consolas, monospace; font-size: 12px; color: #334155; margin-bottom: 8px; }
#tel-router-grid.tel-has { display: grid; }
#tel-router-grid .tel-k { color: #64748b; }
#tel-router-grid .tel-v { word-break: break-all; }
#tel-log { height: 240px; overflow-y: auto; background: #f8fafc; border: 1px solid rgba(100,116,139,.25); border-radius: 6px; padding: 6px 8px; font-family: ui-monospace, SFMono-Regular, Consolas, monospace; font-size: 12px; line-height: 1.45; color: #334155; white-space: pre-wrap; word-break: break-all; }

@media (prefers-color-scheme: dark) {
    /* TWAI-CHAT-SETTINGS3: в тёмной теме панель настроек - тёмный тёплый оттенок.
       Блок размещён ПОСЛЕ базового правила #settingsbar-content: при одинаковой
       специфичности каскад берёт позднее правило. */
    #settingsbar-content { background: #2b241d; border-color: rgba(146,124,100,.55); }
    #settingsbar-content .rules-dir-label { color: #ddd4c7; }
    #settingsbar-content .rules-dir-input { background: #221b15; border-color: rgba(146,124,100,.4); color: #e8e1d6; }
    #settingsbar-content .rules-file-name { color: #d3cabc; }
    #settingsbar-content .rules-dir-btn { background: #33291f; color: #ddd4c7; border-color: rgba(146,124,100,.5); }
    #settingsbar-content .rules-status { color: #a99f8f; }
    /* TWAI-CHAT-PRIORCAP2: тёмная тема переключателя лимита архива. */
    #settingsbar-content .prior-lines-switch { border-color: rgba(146,124,100,.5); }
    #settingsbar-content .prior-btn { background: #221b15; color: #e8e1d6; }
    #settingsbar-content .prior-btn:hover { background: #33291f; }
    #settingsbar-content .prior-btn.active { background: #2563eb; color: #fff; }
}
@media (prefers-color-scheme: dark) {
    /* TWAI-CHAT-TELEMETRY1: тёмная тема вкладок и коробочек телеметрии.
       Отдельный media-блок: базовые правила выше объявлены раньше. */
    .tel-tab { background: #0f172a; color: #94a3b8; border-color: rgba(146,124,100,.5); border-top-color: rgba(100,116,139,.4); }
    .tel-tab:hover { background: #1e293b; color: #e2e8f0; }
    .tel-tab.active { background: #0f172a; color: #7fb0ff; border-color: rgba(127,176,255,.5); border-top: none; }
    #tel-panel { background: #2b241d; border-color: rgba(146,124,100,.55); }
    #tel-panel-head { border-bottom-color: rgba(146,124,100,.35); }
    #tel-panel-title { color: #ddd4c7; }
    #tel-router-grid { color: #d3cabc; }
    #tel-router-grid .tel-k { color: #a99f8f; }
    #tel-log { background: #221b15; border-color: rgba(146,124,100,.4); color: #d3cabc; }
}
</style>

<div id="settingsbar">
    <div id="settingsbar-content" class="settingsbar-content collapsed">
        <div id="cfgbar">
            <span class="cfg-label">Root</span>
            <input id="cfg-root" type="text" spellcheck="false" autocomplete="off" placeholder="не задан" disabled>
            <span class="cfg-label">EntryPoint</span>
            <input id="cfg-entry" type="text" spellcheck="false" autocomplete="off" placeholder="не задан" disabled>
            <span class="cfg-label">Архив беседы:</span>
            <span id="prior-lines-switch" class="prior-lines-switch" role="group" aria-label="Сколько последних строк архива показывать при F5">
                <button type="button" class="prior-btn" data-prior-lines="10000">10 000</button>
                <button type="button" class="prior-btn" data-prior-lines="50000">50 000</button>
                <button type="button" class="prior-btn" data-prior-lines="100000">100 000</button>
            </span>
            <span id="cfg-note" class="cfg-note"></span>
        </div>
        <div id="rulesbar">
            <div id="rulesbar-content">
                <div class="rules-dir" id="rules-dir-0">
                    <div class="rules-dir-label">
                        <span>Директория правил:</span>
                        <input id="rules-dir-path-0" type="text" class="rules-dir-input" value="" placeholder="путь к папке с .md правилами">
                        <button id="rules-dir-remove-0" class="rules-dir-btn" style="display:none">Удалить</button>
                    </div>
                    <div id="rules-dir-files-0"></div>
                </div>
                <div class="rules-actions">
                    <button id="rules-dir-add" class="rules-dir-add">+ Добавить директорию</button>
                    <button id="rules-bin-clear" class="rules-bin-clear" title="Полный сброс сессии: корзина recycle + ВСЕ прогоны runs (логи, телеметрия, расследования) + ВСЁ bridge. Prior-лог переписки архивируется в tmp\teamworkai\archive. Настройки правил и моделей сохраняются. Спрашивает подтверждение.">Очистить корзину</button>
                </div>
                <div id="rules-status" class="rules-status"></div>
            </div>
        </div>
    </div>
</div>
<main id="feed" aria-live="polite"></main>
<button id="jump" type="button">Новые сообщения v</button>
<div id="modelbar"><button id="model-refresh" class="modelbar-refresh" type="button" title="Обновить список моделей из TeamWorkAI.ps1 и проверить TeamWorkAI_models.ini / TeamWorkAI_router.bat">Обновить</button><span class="modelbar-label">Модели:</span><div id="modellist" class="modellist"></div><div class="ui-group"><div class="ui-col ui-col-send"><label class="modelchip modelall" title="Галочка = выделить все модели. Сообщение получат все: запущенная сейчас - сразу (рассуждение прерывается), ожидающие в очереди - при своём старте."><input type="checkbox" id="model-all" checked><span>Все</span></label></div><div class="ui-col ui-col-stop"><label class="modelchip stopallchip" id="stopall-wrap" title="Снята: остановить только текущую модель (следующая поднимется). Отмечена: остановить ВЕСЬ прогон - текущую остановить, очередь не запускать."><input type="checkbox" id="stopall"><span>Все</span></label></div></div><div id="modelbar-status" class="modelbar-status"></div></div>
<footer>
    <textarea id="input" rows="1" maxlength="20000" placeholder="Написать модели... (Enter - отправить, Shift+Enter - новая строка)" disabled></textarea>
    <div class="ui-group"><div class="ui-col ui-col-send"><button id="send" type="button" disabled title="Во время генерации: прервать модель и доставить сообщение немедленно. Иначе: в очередь на ближайший раунд.">Отправить</button></div><div class="ui-col ui-col-stop"><button id="stopbtn" type="button" disabled title="Остановить размышление модели: модель завершится со статусом stopped_by_user. С чекбоксом &laquo;Все&raquo; над кнопкой - прогон останавливается целиком, очередь не продолжается.">Стоп</button></div></div>
</footer>
<script>
'use strict';
var CHAT_TOKEN = '__CHAT_SESSION_TOKEN__';
var FEED = document.getElementById('feed');
var S = {
    tOffset: 0, uOffset: 0, dOffset: 0, pOffset: 0,
    found: false, sourceId: '',
    model: '', runId: '', runDir: '', transcriptCreatedUtc: null, recentActivity: false, runFinished: false,
    groups: [], nextId: 1, follow: true, hasNew: false,
    nextBlockId: 1, currentBlock: null,
    hiddenBlocks: Object.create(null),
    truncatedHead: false, expandedAll: null,
    priorLoading: 0, priorLoadingDone: 0, priorTruncated: false, // TWAI-CHAT-PRIORCHUNK1
    batchRender: false, dirtyGroups: Object.create(null), dirtyBlocks: Object.create(null), // TWAI-CHAT-PRIORCHUNK2
    userGroupById: Object.create(null),
    deletedMessageIds: Object.create(null), // TWAI-CHAT-USERDELETE1
    staleRunDirs: Object.create(null),      // TWAI-CHAT-LEDGER1: каскад stale
    workspaceBannerShown: false,            // TWAI-CHAT-WSPACE1
    warning: '', lastTokens: null,
    waitingSince: 0, waitingRound: 0,
    sessionStart: 0,
    session: null, cfgSessionKey: '', cfgDirty: { root: false, entry: false },
    sendNote: '', sendNoteUntil: 0, lastActivityAgeSeconds: null,
    loadedModels: [], selectedModels: null, modelsRefreshed: false,
    modelSelectNote: '',
    inputHintActive: false, // TWAI-INPUTHINT1: хинт показан во строке статуса
    sendMode: 'all',
    runProfile: 'dev',
    rulesConfig: null, rulesDirty: false, rulesDirCount: 1
};
var nodes = Object.create(null);

// TWAI-CHAT-LEDGER1 (S1.5): слияние USER и транскрипта по метке [HH:mm:ss] -
// хронология по времени, а не по порядку прихода (сервер делает то же для
// prior-лога в Merge-ChatSnapshotLines). Строки без метки откладываются в конец.
function chatLineStamp(line) {
    var m = String(line || '').match(/^\[(\d{1,2}:\d{2}:\d{2})\]/);
    return m ? m[1] : '';
}
function mergeLinesByStamp(a, b) {
    var A = Array.isArray(a) ? a : [], B = Array.isArray(b) ? b : [];
    var out = [], deferred = [];
    var i = 0, j = 0;
    while (i < A.length || j < B.length) {
        var ta = i < A.length ? chatLineStamp(A[i]) : '';
        var tb = j < B.length ? chatLineStamp(B[j]) : '';
        if (i >= A.length) { if (tb !== '') out.push(B[j]); else deferred.push(B[j]); j++; }
        else if (j >= B.length) { if (ta !== '') out.push(A[i]); else deferred.push(A[i]); i++; }
        else if (ta !== '' && (tb === '' || hhmmssToSec(ta) <= hhmmssToSec(tb))) { out.push(A[i]); i++; }
        else if (tb !== '') { out.push(B[j]); j++; }
        else { deferred.push(A[i]); i++; }
    }
    for (var d = 0; d < deferred.length; d++) out.push(deferred[d]);
    return out;
}
// TWAI-CHAT-USERDELETE1: полное удаление группы сообщения из ленты и из блока.
function removeGroupNode(group) {
    if (!group) return;
    if (group.block) {
        var bi = group.block.groups ? group.block.groups.indexOf(group) : -1;
        if (bi >= 0) group.block.groups.splice(bi, 1);
    }
    var gi = S.groups.indexOf(group);
    if (gi >= 0) S.groups.splice(gi, 1);
    var el = nodes[group.id];
    if (el && el.parentNode) el.parentNode.removeChild(el);
    delete nodes[group.id];
    if (group.block && group.block.childNodes && group.block.childNodes[group.id]) {
        var cel = group.block.childNodes[group.id];
        if (cel && cel.parentNode) cel.parentNode.removeChild(cel);
        delete group.block.childNodes[group.id];
    }
    if (group.messageId && S.userGroupById[group.messageId] === group) {
        delete S.userGroupById[group.messageId];
    }
}

// TWAI-CHAT-DIVTAIL1: разделители ("-- запуск ... - модель ... --", "Раунд N") -
// "хвостики" после удаления сообщений. Если в сегменте разделителя (от него до
// следующего разделителя) не осталось ни одного видимого сообщения (удалены
// крестиком, скрытые recycled-блоки), разделитель тоже убирается из ленты;
// если контент в сегмент вернулся (перенос хвоста между опросами, новые строки),
// разделитель показывается снова. Последний сегмент ленты ведёт себя так же:
// пустой - разделитель скрыт, пришёл контент - показан.
function refreshDividerVisibility() {
    var changed = false;
    var divider = null;     // разделитель текущего сегмента
    var hasVisible = false; // есть ли в сегменте видимое содержимое
    for (var i = 0; i < S.groups.length; i++) {
        var g = S.groups[i];
        if (g.divider) {
            if (divider && (!hasVisible) !== (!!divider.hiddenEmpty)) {
                divider.hiddenEmpty = !hasVisible;
                changed = true;
            }
            divider = g;
            hasVisible = false;
            continue;
        }
        if (g.hiddenByUser) continue;
        if (g.block && isBlockHidden(g.block)) continue; // recycled-облако не видно
        hasVisible = true;
    }
    if (divider && (!hasVisible) !== (!!divider.hiddenEmpty)) {
        divider.hiddenEmpty = !hasVisible;
        changed = true;
    }
    if (changed) renderAll();
}

function parseLine(raw) {
    if (!raw) return null;
    var match = raw.match(/^\[(\d{2}:\d{2}:\d{2})\]\s+#([A-Za-z]+)([ ]*)([\s\S]*)$/);
    if (!match) return null;
    var role = match[2].toUpperCase();
    var content = match[4];
    var messageId = '';
    var targets = '';
    if (role === 'USER') {
        var idMatch = content.match(/^\[message-id=([0-9a-f]{32})\]\s?/i);
        if (idMatch) {
            messageId = idMatch[1].toLowerCase();
            content = content.substring(idMatch[0].length);
        }
        if (messageId) {
            // Операция 9 плана PLAN-Chat-UserMessages-Inbox: маркер цели
            // [to=...] сразу после [message-id=] (пишет операция 8); он есть -
            // сообщение мульти-рассылки, снаружи блока с подписью (оп. 8/9).
            var toMatch = content.match(/^\[to=([^\]]+)\]\s?/);
            if (toMatch) {
                targets = toMatch[1];
                content = content.substring(toMatch[0].length);
            }
        }
    }
    return { time: match[1], role: role, indent: match[3].length, text: content, messageId: messageId, targets: targets };
}

function isRoundMarker(parsed) {
    return parsed.role === 'AGENT' && /^(Раунд\s+\d+|Модели отправлено обращение\s+\d+)/i.test(parsed.text);
}
function isTokensLine(parsed) {
    return parsed.role === 'AGENT' && /^TOKENS\s+/i.test(parsed.text);
}
function parseTokensLine(text) {
    var body = text.replace(/^TOKENS\s+/i, '');
    var kv = {}, parts = body.split(/\s+/);
    for (var i = 0; i < parts.length; i++) {
        var m = parts[i].match(/^(\w+)=(.+)$/);
        if (m) kv[m[1]] = m[2];
    }
    return {
        input:      parseInt(kv.input, 10)      || 0,
        budget:     parseInt(kv.budget, 10)     || 0,
        completion: parseInt(kv.completion, 10) || 0,
        finish:     kv.finish || '',
        wall:       parseFloat(kv.wall)         || 0,
        pMed:       parseFloat(kv.p_med)        || 0,
        gMed:       parseFloat(kv.g_med)        || 0
    };
}
function formatTokens(n) {
    n = Number(n) || 0;
    var sign = n < 0 ? '-' : '';
    n = Math.abs(n);
    if (n >= 1000000) return sign + (n / 1000000).toFixed(1).replace('.0','') + 'M';
    if (n >= 1000)    return sign + (n / 1000).toFixed(n >= 10000 ? 0 : 1).replace('.0','') + 'k';
    return sign + String(n);
}
// TWAI-STATS2: скорость в человекочитаемом виде (т/с).
function fmtSpeed(v) {
    v = Number(v) || 0;
    if (v >= 1000) return (v / 1000).toFixed(1).replace('.0', '') + 'k';
    if (v >= 100) return String(Math.round(v));
    return String(Math.round(v * 10) / 10);
}
// TWAI-STATS2: длительность в виде '1ч 05м' / '5м 12с' / '42с'.
function fmtDuration(totalSec) {
    var sec = Math.max(0, Math.round(Number(totalSec) || 0));
    var h = Math.floor(sec / 3600);
    var m = Math.floor((sec % 3600) / 60);
    var s = sec % 60;
    if (h > 0) return h + 'ч ' + String(m).padStart(2, '0') + 'м';
    if (m > 0) return m + 'м ' + String(s).padStart(2, '0') + 'с';
    return s + 'с';
}
function hhmmssToSec(stamp) {
    var parts = String(stamp || '').split(':');
    if (parts.length !== 3) return null;
    var value = (parseInt(parts[0], 10) || 0) * 3600 + (parseInt(parts[1], 10) || 0) * 60 + (parseInt(parts[2], 10) || 0);
    return isNaN(value) ? null : value;
}
function ruPlural(n, one, few, many) {
    var n10 = n % 10, n100 = n % 100;
    if (n10 === 1 && n100 !== 11) return one;
    if (n10 >= 2 && n10 <= 4 && (n100 < 10 || n100 >= 20)) return few;
    return many;
}
function medianOf(values) {
    var a = [];
    for (var i = 0; i < values.length; i++) {
        var v = Number(values[i]);
        if (isFinite(v) && v > 0) a.push(v);
    }
    if (!a.length) return 0;
    a.sort(function (x, y) { return x - y; });
    var mid = Math.floor(a.length / 2);
    return a.length % 2 ? a[mid] : (a[mid - 1] + a[mid]) / 2;
}
function blockElapsedSec(block) {
    if (!block || !block.groups.length) return 0;
    var start = hhmmssToSec(block.groups[0].time);
    if (start === null) return 0;
    var endSec = null;
    if (block.done) {
        for (var i = block.groups.length - 1; i >= 0; i--) {
            var t = hhmmssToSec(block.groups[i].time);
            if (t !== null) { endSec = t; break; }
        }
    } else {
        var now = new Date();
        endSec = now.getHours() * 3600 + now.getMinutes() * 60 + now.getSeconds();
    }
    if (endSec === null) return 0;
    var diff = endSec - start;
    if (diff < 0) diff += 86400;
    return diff;
}
function blockMetrics(block) {
    var rounds = 0;
    var lastTokens = null;
    var pSamples = [];
    var gSamples = [];
    for (var i = 0; i < block.groups.length; i++) {
        var g = block.groups[i];
        if (g.divider && g.role === 'AGENT') rounds++;
        if (g.tokens) {
            lastTokens = g.tokens;
            if (g.tokens.pMed > 0) pSamples.push(g.tokens.pMed);
            if (g.tokens.gMed > 0) gSamples.push(g.tokens.gMed);
        }
    }
    var elapsed = blockElapsedSec(block);
    var tokens = lastTokens ? (lastTokens.input + lastTokens.completion) : 0;
    return {
        rounds: rounds, elapsed: elapsed, tokens: tokens,
        input: lastTokens ? lastTokens.input : 0,
        budget: lastTokens ? lastTokens.budget : 0,
        pMed: medianOf(pSamples), gMed: medianOf(gSamples)
    };
}
function isBlockHidden(block) {
    return !!(block && S.hiddenBlocks[block.id]);
}
function hideBlockFromChat(block) {
    if (!block || isBlockHidden(block)) return;
    S.hiddenBlocks[block.id] = true;
    if (block.node && block.node.parentNode === FEED) FEED.removeChild(block.node);
    block.node = null; block.headEl = null; block.bodyEl = null; block.footEl = null;
    block.childNodes = Object.create(null);
    // TWAI-CHAT-CLEANUP1 + DIVCLEAN2: убрать сессионные разделители (строки
    // запуска "-- запуск ... -- модель ... --"), оставшиеся перед скрытым
    // блоком. Идём назад от первой группы блока: удаляем все незакреплённые
    // разделители (не привязанные ни к одному блоку), пропуская группы вне
    // блоков (например, USER-сообщения в task-wait), и останавливаемся на
    // первой группе, привязанной к другому (живому) блоку. Так стек строк
    // запуска от удалённых блоков не накапливается.
    var blockGroupIndex = -1;
    for (var gi = 0; gi < S.groups.length; gi++) {
        if (S.groups[gi].block === block) { blockGroupIndex = gi; break; }
    }
    if (blockGroupIndex > 0) {
        var staleDividers = [];
        var wi = blockGroupIndex - 1;
        while (wi >= 0) {
            var wg = S.groups[wi];
            if (!wg || wg.block) break;
            if (wg.divider) staleDividers.push(wg);
            wi--;
        }
        for (var di = 0; di < staleDividers.length; di++) {
            var dg = staleDividers[di];
            var dgi = S.groups.indexOf(dg);
            if (dgi >= 0) S.groups.splice(dgi, 1);
            if (nodes[dg.id] && nodes[dg.id].parentNode === FEED) {
                FEED.removeChild(nodes[dg.id]);
            }
            delete nodes[dg.id];
        }
        if (staleDividers.length > 0) setBlockNode(block);
    }
}
// TWAI-CHAT-INVESTIGATION1 (шаг S2): перемещает ОБЕ папки расследования
// (runs-дерево и maya-дерево bridge) в <RuntimeRoot>\recycle через серверный
// endpoint /api/recycle-investigation. Идентификация - по run_id и модели
// блока (взяты из разделителя сессии, не из текущего активного прогона -
// исправляет баг runDir старых облаков). removedDirectories больше не
// используется: расследования учитываются в chat_investigations.json.
// Скрытие облака выполняется ТОЛЬКО по успешному ответу сервера.
function recycleInvestigationForBlock(block) {
    if (!block) return;
    var recycleRunId = String(block.runId || S.runId || '');
    var recycleModel = String(block.modelLabel || S.model || '');
    if (!recycleRunId || !recycleModel) {
        rulesSetStatus('Не удалось определить прогон/модель облака - удаление невозможно.', 'err');
        return;
    }
    fetch('/api/recycle-investigation', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify({ run_id: recycleRunId, model: recycleModel })
    })
    .then(function (r) { return r.json().then(function (b) { if (!r.ok || !b.ok) throw new Error(b.error || ('HTTP ' + r.status)); return b; }); })
    .then(function (data) {
        hideBlockFromChat(block);
        rulesSetStatus('Обе папки расследования перемещены в корзину (' + ((data && data.moved) || []).join(', ') + ').', 'ok');
    })
    .catch(function (err) {
        rulesSetStatus('Не удалось переместить расследование в корзину: ' + err.message, 'err');
    });
}
function blockDuration(block) {
    if (!block.groups.length) return null;
    var a = hhmmssToSec(block.groups[0].time);
    var b = hhmmssToSec(block.groups[block.groups.length - 1].time);
    if (a === null || b === null) return null;
    var diff = b - a;
    if (diff < 0) diff += 86400;
    return diff;
}
// TWAI-FINAL1: распознавание финальной строки агента и пути response.md.
function isFinalAnswerLine(text) {
    return /^Финальный ответ: статус .*сохранён в response\.md/i.test(String(text || ''));
}
function extractFinalPath(text) {
    var m = String(text || '').match(/(?:файл|file):\s*(.+)\s*$/i);
    return m ? m[1].trim() : '';
}
// TWAI-BLOCK1: имя модели из разделителя сессии.
function extractBlockModelFromDivider(text) {
    var m = String(text || '').match(/модель\s+(.+?)\s*--/);
    return m ? m[1].trim() : '';
}
// TWAI-CHAT-INVESTIGATION1 (S2): run_id из разделителя сессии - точная
// идентификация расследования для корзины (фикс бага runDir старых облаков).
function extractDividerRunId(text) {
    var m = String(text || '').match(/запуск\s+(\S+?)\s*(?:-|-)?\s*(?:модель\s+.+?)?\s*--/);
    return m ? m[1].trim() : '';
}
function allBlocks() {
    var seen = Object.create(null), out = [];
    for (var i = 0; i < S.groups.length; i++) {
        var b = S.groups[i].block;
        if (b && !seen[b.id]) { seen[b.id] = true; out.push(b); }
    }
    return out;
}
function lastGroup() { return S.groups.length ? S.groups[S.groups.length - 1] : null; }

function setGroupNode(group) {
    // TWAI-CHAT-PRIORCHUNK2: в батч-режиме DOM не пересобирается - группа/блок
    // попадают в dirty-мапу, flushGroupRenders() отрисует их один раз на чанк.
    if (S.batchRender) {
        if (group.block) { S.dirtyBlocks[group.block.id] = group.block; }
        else { S.dirtyGroups[group.id] = group; }
        return;
    }
    if (group.block) { setBlockNode(group.block); return; }
    var node = nodeFor(group);
    if (nodes[group.id] && nodes[group.id].parentNode === FEED) {
        FEED.replaceChild(node, nodes[group.id]);
    } else {
        FEED.appendChild(node);
    }
    nodes[group.id] = node;
    noteNewContent();
}
function flushGroupRenders() {
    // TWAI-CHAT-PRIORCHUNK2: отрисовка всех накопленных за чанк групп/блоков.
    var wasBatch = S.batchRender;
    S.batchRender = false;
    var key;
    for (key in S.dirtyGroups) { setGroupNode(S.dirtyGroups[key]); }
    for (key in S.dirtyBlocks) { setBlockNode(S.dirtyBlocks[key]); }
    S.dirtyGroups = Object.create(null);
    S.dirtyBlocks = Object.create(null);
    S.batchRender = wasBatch;
    noteNewContent();
}
function noteNewContent() {
    if (S.follow) { FEED.scrollTop = FEED.scrollHeight; }
    else { S.hasNew = true; document.getElementById('jump').style.display = 'block'; }
}
function closePreviousGroup(nextRole) {
    var previous = lastGroup();
    if (!previous) return;
    if (previous.role === 'MODEL' && previous.live && nextRole !== 'MODEL') {
        previous.live = false;
        if (previous.lines.length > 3) previous.open = false;
        setGroupNode(previous);
    }
    if (previous.role === 'TOOL' && nextRole !== 'TOOL') {
        previous.closedByNextEvent = true;
        setGroupNode(previous);
    }
}

function createGroup(parsed, options) {
    options = options || {};
    var group = {
        id: S.nextId++, role: parsed.role, time: parsed.time,
        lines: parsed.role === 'TOOL' ? [] : [parsed.text],
        open: parsed.role !== 'TOOL', live: parsed.role === 'MODEL',
        divider: !!options.divider, messageId: parsed.messageId || '',
        targets: parsed.targets || '',
        optimistic: !!options.optimistic, call: null, result: [],
        closedByNextEvent: false
    };
    // TWAI-BLOCK1 + TWAI-USER-IN-BLOCK: USER-сообщения внутри облака текущей
    // модели (если модель работает) - по хронологии встают в её расследование.
    // Если модель не работает (task-wait) - остаются снаружи как задача/объявление.
    if (!options.sessionDivider) {
        if (parsed.role !== 'USER') {
            if (!S.currentBlock &&
                (parsed.role === 'MODEL' || parsed.role === 'TOOL' ||
                 (parsed.role === 'AGENT' && /^Модель\s+.*\s+старт\./i.test(parsed.text)))) {
                makeBlock('');
            }
        }
        // Операция 9 плана: USER с маркером [to=...] (мульти-рассылка) всегда
        // остаётся снаружи блока - подпись целей добавит nodeFor.
        if (S.currentBlock && (parsed.role === 'AGENT' || parsed.role === 'MODEL' || parsed.role === 'TOOL' ||
            (parsed.role === 'USER' && !parsed.targets))) {
            group.block = S.currentBlock;
            S.currentBlock.groups.push(group);
        }
    }
    if (parsed.role === 'TOOL' && parsed.indent < 2) { group.call = parsed.text; }
    else if (parsed.role === 'TOOL') { group.call = null; group.result = [parsed.text]; }
    if (parsed.role === 'USER') {
        group.status = 'в очереди; ожидает передачи модели';
        group.statusClass = '';
        if (group.messageId) S.userGroupById[group.messageId] = group;
    }
    // TWAI-TOGGLEALL1: авто-режим одной кнопки. После "Свернуть всё"
    // (expandedAll === false) новые группы любых ролей стартуют свёрнутыми,
    // включая облако работающей модели. После "Развернуть всё" (true)
    // разворачиваются только облака моделей (MODEL).
    if (S.expandedAll === false) {
        group.open = false;
    } else if (S.expandedAll === true && group.role === 'MODEL') {
        group.open = true;
    }
    S.groups.push(group);
    setGroupNode(group);
    return group;
}

function addParsed(parsed) {
    if (!parsed) return;

    // Ответ модели или вывод инструмента означают, что обращение обработано.
    if (parsed.role === 'MODEL' || parsed.role === 'TOOL') { S.waitingSince = 0; }

    if (isTokensLine(parsed)) {
        var t = parseTokensLine(parsed.text);
        var target = null;
        for (var gi = S.groups.length - 1; gi >= 0; gi--) {
            if (S.groups[gi].role === 'MODEL') { target = S.groups[gi]; break; }
        }
        if (target) {
            var prevIn = (S.lastTokens && S.lastTokens.input) ? S.lastTokens.input : 0;
            target.tokens = t;
            target.tokenDelta = (prevIn > 0) ? (t.input - prevIn) : 0;
            setGroupNode(target);
        }
        S.lastTokens = t;
        updateHeader();
        return;
    }

    if (isRoundMarker(parsed)) {
        var rmMatch = parsed.text.match(/(\d+)/);
        S.waitingRound = rmMatch ? parseInt(rmMatch[1], 10) : 0;
        S.waitingSince = Date.now();
        closePreviousGroup('AGENT'); createGroup(parsed, { divider: true }); return;
    }

    if (parsed.role === 'SYSTEM' && parsed.text.indexOf('--') === 0) {
        // TEAMWORKAI-CHAT-HIST1: граница сессий из журнала беседы.
        // TWAI-BLOCK1: закрыть "коробочку" прошлой модели, открыть новую.
        closePreviousGroup('SYSTEM');
        finalizeCurrentBlock('');
        makeBlock(extractBlockModelFromDivider(parsed.text), extractDividerRunId(parsed.text));
        createGroup(parsed, { divider: true, sessionDivider: true }); return;
    }

    if (parsed.role === 'USER' && parsed.messageId) {
        var known = S.userGroupById[parsed.messageId];
        if (known) {
            if (!known.optimistic) { known.lines.push(parsed.text); setGroupNode(known); }
            return;
        }
    }

    // TWAI-BLOCK1: первая строка сессии модели задаёт имя блока.
    if (parsed.role === 'AGENT') {
        var startMatch = parsed.text.match(/^Модель\s+(.+?)\s+старт\.?\s*$/i);
        if (startMatch) {
            if (!S.currentBlock) { makeBlock(startMatch[1], S.runId); }
            else if (!S.currentBlock.modelLabel) { S.currentBlock.modelLabel = startMatch[1]; }
        }
    }

    var previous = lastGroup();
    if (parsed.role === 'TOOL' && parsed.indent >= 2) {
        if (previous && previous.role === 'TOOL') { previous.result.push(parsed.text); setGroupNode(previous); return; }
        closePreviousGroup('TOOL'); createGroup(parsed); return;
    }
    closePreviousGroup(parsed.role);
    previous = lastGroup();
    var target = null;
    if (parsed.role !== 'TOOL' && parsed.role !== 'USER' && previous &&
        previous.role === parsed.role && !previous.divider) {
        previous.lines.push(parsed.text);
        if (parsed.role === 'MODEL') previous.live = true;
        target = previous;
        setGroupNode(previous);
    } else {
        target = createGroup(parsed);
    }
    // TWAI-FINAL1: финальное облачко - тело response.md и живая ссылка.
    if (target && parsed.role === 'AGENT' && isFinalAnswerLine(parsed.text)) {
        target.isFinal = true;
        target.finalPath = extractFinalPath(parsed.text);
        target.finalOpen = false;
        target.finalBody = null;
        target.finalTruncated = false;
        target.finalSize = 0;
        target.finalError = '';
        target._footFetchStarted = false;
        if (target.finalPath) { target._footFetchStarted = true; fetchFinalBody(target); }
        setGroupNode(target);
    }
    // TWAI-BLOCK1: 'Модель X завершена; статус Y.' завершает блок модели.
    var doneMatch = (parsed.role === 'AGENT') ? parsed.text.match(/^Модель\s+(.+?)\s+завершена;\s*статус\s+([^.]+)\.?\s*$/i) : null;
    if (doneMatch && S.currentBlock) {
        S.currentBlock.done = true;
        S.currentBlock.status = doneMatch[2].trim();
        S.currentBlock.open = false;
        // TWAI-FINALFOOT1: привязать финальную группу к блоку - её ответ
        // будет виден в нижней строке даже когда блок свёрнут.
        for (var fi = S.currentBlock.groups.length - 1; fi >= 0; fi--) {
            if (S.currentBlock.groups[fi].isFinal) {
                S.currentBlock.finalGroup = S.currentBlock.groups[fi];
                break;
            }
        }
        setBlockNode(S.currentBlock);
    }
}

function shorten(v, l) { v = String(v || ''); return v.length > l ? v.substring(0, l) + '...' : v; }
function toolName(g) {
    if (!g.call) return 'Результат инструмента';
    var i = g.call.indexOf(':');
    return i > 0 ? g.call.substring(0, i).trim() : g.call.trim();
}
function makeElement(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
}
// TWAI-TOGGLEALL1: клик по облаку - ручное состояние; авто-кнопка пересчитывает надпись.
function toggleGroup(g) { g.open = !g.open; S.expandedAll = null; setGroupNode(g); updateToggleAllButton(); }

// TWAI-BLOCK1: "коробочка" одного прогона модели. Пока модель работает -
// блок развёрнут; после 'Модель X завершена' (или смены сессии) сворачивается.
function makeBlock(modelLabel, runId) {
    var block = {
        id: 'mb' + S.nextBlockId++, modelLabel: modelLabel || '', status: '', done: false,
        // TWAI-CHAT-RECYCLE1: папка расследования этой сессии модели.
        runDir: S.runDir || '',
        // TWAI-CHAT-INVESTIGATION1 (S2): точная идентификация прогона блока
        // (из разделителя сессии) - корзина и stale работают по run_id.
        runId: String(runId || S.runId || ''),
        // TWAI-TOGGLEALL1: после "Свернуть всё" новые блоки моделей стартуют свёрнутыми.
        open: (S.expandedAll !== false), groups: [], childNodes: Object.create(null),
        node: null, headEl: null, bodyEl: null, footEl: null,
        finalGroup: null, finalOpen: false
    };
    if (S.currentBlock && !S.currentBlock.done) finalizeCurrentBlock('');
    // TWAI-CHAT-HEADER-STATS2: статистика шапки (медианы, контекст) принадлежит
    // конкретному блоку; при старте новой модели прошлая статистика не должна
    // подтекать в шапку до первого замера TOKENS новой модели.
    S.lastTokens = null;
    S.currentBlock = block;
    return block;
}
function finalizeCurrentBlock(statusText) {
    var block = S.currentBlock;
    if (!block) return;
    S.currentBlock = null;
    block.done = true;
    block.frozenMetrics = blockMetrics(block);
    if (statusText) block.status = statusText;
    block.open = false;
    if (block.groups.length > 0) setBlockNode(block);
}
// TWAI-TOGGLEALL1: ручной клик по шапке блока сбрасывает авто-режим и обновляет кнопку.
function toggleBlock(block) { block.open = !block.open; S.expandedAll = null; setBlockNode(block); updateToggleAllButton(); }
function buildBlockHead(block) {
    var head = makeElement('div', 'mb-head');
    head.setAttribute('role', 'button');
    head.setAttribute('tabindex', '0');
    head.setAttribute('aria-expanded', block.open ? 'true' : 'false');
    head.appendChild(makeElement('span', 'mb-chev', block.open ? 'v' : '>'));
    var title = block.modelLabel || S.model || 'модель';
    var titleSpan = makeElement('span', 'mb-title', block.stale ? (title + ' (не актуально)') : title);
    titleSpan.title = title;
    if (block.stale) { head.appendChild(makeElement('span', 'mb-stat mb-stale', 'не актуально')); }
    head.appendChild(titleSpan);
    if (!block.done) {
        head.appendChild(makeElement('span', 'mb-stat mb-live', 'работает'));
    } else {
        head.appendChild(makeElement('span', 'mb-stat mb-done', 'статус: ' + (block.status || 'нет данных')));
    }
    var m = block.done ? (block.frozenMetrics || blockMetrics(block)) : blockMetrics(block);
    if (m.rounds > 0) head.appendChild(makeElement('span', 'mb-stat',
        m.rounds + ' ' + ruPlural(m.rounds, 'раунд', 'раунда', 'раундов')));
    block.liveEls = null;
    if (!block.done) {
        var timeEl = makeElement('span', 'mb-stat', 'время ' + fmtDuration(m.elapsed));
        var speedEl = makeElement('span', 'mb-stat', 'скорость ' + fmtSpeed(m.elapsed > 0 ? m.tokens / m.elapsed : 0) + ' т/с');
        var readEl = makeElement('span', 'mb-stat', 'чтение ' + fmtSpeed(m.pMed) + ' т/с');
        var genEl = makeElement('span', 'mb-stat', 'генерация ' + fmtSpeed(m.gMed) + ' т/с');
        var tokensEl = makeElement('span', 'mb-stat', formatTokens(m.input) + ' / ' + formatTokens(m.budget));
        head.appendChild(timeEl); head.appendChild(speedEl); head.appendChild(readEl);
        head.appendChild(genEl); head.appendChild(tokensEl);
        block.liveEls = { time: timeEl, speed: speedEl, read: readEl, gen: genEl, tokens: tokensEl };
    } else {
        var dur = blockDuration(block);
        if (dur !== null && dur > 0) head.appendChild(makeElement('span', 'mb-stat', fmtDuration(dur)));
        if (m.budget > 0) head.appendChild(makeElement('span', 'mb-stat', formatTokens(m.input) + ' / ' + formatTokens(m.budget)));
        if (m.elapsed > 0) head.appendChild(makeElement('span', 'mb-stat', 'скорость ' + fmtSpeed(m.tokens / m.elapsed) + ' т/с'));
        if (m.pMed > 0) head.appendChild(makeElement('span', 'mb-stat', 'чтение ' + fmtSpeed(m.pMed) + ' т/с'));
        if (m.gMed > 0) head.appendChild(makeElement('span', 'mb-stat', 'генерация ' + fmtSpeed(m.gMed) + ' т/с'));
    }
    var del = makeElement('span', 'mb-del', 'x');
    del.setAttribute('role', 'button');
    del.setAttribute('tabindex', '0');
    del.setAttribute('aria-label', 'Удалить расследование в корзину');
    del.title = 'Удалить расследование в корзину: перемещает ОБЕ папки (runs и bridge) в recycle. Безвозвратное удаление - только кнопкой "Очистить корзину".';
    del.addEventListener('click', function (e) {
        e.stopPropagation();
        // TWAI-CHAT-INVESTIGATION1 (S2.3): скрытие облака ТОЛЬКО по успешному
        // ответу сервера (раньше скрывалось безусловно - баг P5).
        recycleInvestigationForBlock(block);
    });
    del.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' || e.key === ' ') {
            e.preventDefault(); e.stopPropagation();
            recycleInvestigationForBlock(block);
        }
    });
    head.appendChild(del);
    head.addEventListener('click', function () { toggleBlock(block); });
    head.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); toggleBlock(block); }
    });
    return head;
}
// TWAI-FINALFOOT1: нижняя строка блока с ответом модели из response.md.
// Видна всегда - даже когда блок свёрнут. Клик разворачивает тело ответа.
function buildBlockFoot(block) {
    var fg = block.finalGroup;
    if (!fg) return null;
    var foot = makeElement('div', 'mb-foot');
    var bar = makeElement('div', 'mb-foot-bar');
    bar.setAttribute('role', 'button');
    bar.setAttribute('tabindex', '0');
    bar.setAttribute('aria-expanded', block.finalOpen ? 'true' : 'false');
    bar.appendChild(makeElement('span', 'mb-foot-chev', block.finalOpen ? 'v' : '>'));
    var previewText = '';
    if (fg.finalBody !== null && fg.finalBody !== '') {
        previewText = shorten(String(fg.finalBody).replace(/\s+/g, ' ').trim(), 150);
    } else if (fg.finalError) {
        previewText = 'Ошибка загрузки: ' + fg.finalError;
    } else if (fg.finalBody === null) {
        previewText = 'Загрузка ответа из response.md...';
        if (!fg._footFetchStarted) { fg._footFetchStarted = true; fetchFinalBody(fg); }
    } else if (fg.finalBody === '') {
        previewText = 'Файл ответа пуст.';
    }
    bar.appendChild(makeElement('span', 'mb-foot-label', 'Ответ:'));
    bar.appendChild(makeElement('span', 'mb-foot-preview', previewText));
    if (fg.finalBody !== null && fg.finalBody.length > 0) {
        bar.appendChild(makeElement('span', 'mb-foot-hint',
            block.finalOpen ? '(скрыть)' : '(показать полностью)'));
    }
    bar.addEventListener('click', function () { toggleBlockFinal(block); });
    bar.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); toggleBlockFinal(block); }
    });
    foot.appendChild(bar);
    if (fg.finalPath) {
        var linkRow = makeElement('div', 'mb-foot-link-row');
        var viewHref = '/api/view?path=' + encodeURIComponent(fg.finalPath) + '&token=' + encodeURIComponent(CHAT_TOKEN);
        var viewLink = makeElement('a', 'mb-foot-link', 'Открыть response.md');
        viewLink.setAttribute('href', viewHref);
        viewLink.setAttribute('target', '_blank');
        viewLink.setAttribute('rel', 'noopener');
        linkRow.appendChild(viewLink);
        var pathSpan = makeElement('span', 'mb-foot-path', fg.finalPath);
        pathSpan.title = fg.finalPath;
        linkRow.appendChild(pathSpan);
        foot.appendChild(linkRow);
    }
    if (block.finalOpen) {
        var bodyEl = null;
        if (fg.finalError) {
            bodyEl = makeElement('div', 'mb-foot-body mb-foot-error', 'Не удалось прочитать response.md: ' + fg.finalError);
        } else if (fg.finalBody === null) {
            bodyEl = makeElement('div', 'mb-foot-body', 'Загрузка ответа из response.md...');
        } else if (fg.finalBody === '') {
            bodyEl = makeElement('div', 'mb-foot-body', 'Файл ответа пуст.');
        } else {
            bodyEl = makeElement('div', 'mb-foot-body', fg.finalBody);
            if (fg.finalTruncated) {
                bodyEl.appendChild(makeElement('div', 'more-note',
                    'Показана часть файла (лимит 2 МБ); полный файл открывается по ссылке выше.'));
            }
        }
        if (bodyEl) foot.appendChild(bodyEl);
    }
    return foot;
}
// TWAI-TOGGLEALL1: ручной клик по полному ответу тоже учитывается кнопкой.
function toggleBlockFinal(block) { block.finalOpen = !block.finalOpen; setBlockNode(block); updateToggleAllButton(); }
function blockNodeFor(block) {
    var wrap = makeElement('div', 'model-block' + (block.done ? ' done' : '') + (block.open ? '' : ' closed'));
    var head = buildBlockHead(block);
    var body = makeElement('div', 'mb-body');
    block.childNodes = Object.create(null);
    for (var i = 0; i < block.groups.length; i++) {
        var g = block.groups[i];
        if (g.hiddenByUser) continue; // TWAI-CHAT-USERHIDE1: скрыто кнопкой x.
        var gn = nodeFor(g);
        body.appendChild(gn);
        block.childNodes[g.id] = gn;
    }
    wrap.appendChild(head);
    wrap.appendChild(body);
    // TWAI-FINALFOOT1: нижняя строка с ответом модели - видна даже свёрнутым.
    var foot = buildBlockFoot(block);
    if (foot) { wrap.appendChild(foot); block.footEl = foot; } else { block.footEl = null; }
    block.node = wrap;
    block.headEl = head;
    block.bodyEl = body;
    return wrap;
}
function setBlockNode(block) {
    // TWAI-CHAT-PRIORCHUNK2: батч-режим - блоки откладываются до flushGroupRenders().
    if (S.batchRender) { S.dirtyBlocks[block.id] = block; return; }
    if (isBlockHidden(block)) return;
    if (!block.node || block.node.parentNode !== FEED || !block.headEl || block.headEl.parentNode !== block.node) {
        var fresh = blockNodeFor(block);
        if (block.node && block.node.parentNode === FEED) {
            FEED.replaceChild(fresh, block.node);
        } else {
            FEED.appendChild(fresh);
        }
        block.node = fresh;
        noteNewContent();
        return;
    }
    var newHead = buildBlockHead(block);
    block.node.replaceChild(newHead, block.headEl);
    block.headEl = newHead;
    // TWAI-FINALFOOT1: обновить нижнюю строку (ответ модели).
    var newFoot = buildBlockFoot(block);
    if (newFoot) {
        if (block.footEl && block.footEl.parentNode === block.node) {
            block.node.replaceChild(newFoot, block.footEl);
        } else {
            block.node.appendChild(newFoot);
        }
        block.footEl = newFoot;
    } else if (block.footEl && block.footEl.parentNode === block.node) {
        block.node.removeChild(block.footEl);
        block.footEl = null;
    }
    block.node.className = 'model-block' + (block.done ? ' done' : '') + (block.open ? '' : ' closed');
    for (var i = 0; i < block.groups.length; i++) {
        var g = block.groups[i];
        if (g.hiddenByUser) continue; // TWAI-CHAT-USERHIDE1: скрыто кнопкой x.
        var existing = block.childNodes[g.id];
        if (existing && existing.parentNode === block.bodyEl) {
            var replaced = nodeFor(g);
            block.bodyEl.replaceChild(replaced, existing);
            block.childNodes[g.id] = replaced;
        } else {
            var appended = nodeFor(g);
            block.bodyEl.appendChild(appended);
            block.childNodes[g.id] = appended;
        }
    }
    noteNewContent();
}

// TWAI-FINAL1: раскрытие тела response.md и загрузка файла через /api/view.
function toggleFinal(group) { group.finalOpen = !group.finalOpen; setGroupNode(group); updateToggleAllButton(); }
function fetchFinalBody(group) {
    var url = '/api/view?format=json&path=' + encodeURIComponent(group.finalPath) +
              '&token=' + encodeURIComponent(CHAT_TOKEN);
    fetch(url, { method: 'GET', cache: 'no-store' })
        .then(function (r) {
            return r.json().then(function (b) {
                if (!r.ok || !b.ok) throw new Error(b.error || ('HTTP ' + r.status));
                return b;
            });
        })
        .then(function (data) {
            group.finalBody = (data && typeof data.body === 'string') ? data.body : '';
            group.finalTruncated = !!(data && data.truncated);
            group.finalSize = (data && Number(data.size)) || 0;
            setGroupNode(group);
        })
        .catch(function (err) {
            group.finalError = err.message;
            group.finalBody = null;
            setGroupNode(group);
        });
}

function nodeFor(group) {
    if (group.divider) {
        var d = makeElement('div', 'divider');
        d.appendChild(makeElement('span', '', group.lines.join(' ')));
        return d;
    }
    var isUser = group.role === 'USER';
    var isTool = group.role === 'TOOL';
    var roleClass = 'bubble-' + String(group.role || 'SYSTEM').toLowerCase();
    var row = makeElement('div', 'row' + (isUser ? ' right' : ''));
    var bubble = makeElement('div', 'bubble ' + roleClass + (isUser ? ' user' : '') + (isTool ? ' tool-card' : ''));
    var open = group.open;
    var meta = makeElement('div', 'head-meta');
    meta.setAttribute('role', 'button');
    meta.setAttribute('tabindex', '0');
    meta.setAttribute('aria-expanded', open ? 'true' : 'false');

    var badgeLabel = isTool ? toolName(group) : group.role;
    if (!isTool && group.role === 'MODEL') {
        // TWAI-STATS2: в шапке облачка видно имя модели, а не слово MODEL.
        var modelBadge = (group.block && group.block.modelLabel) ? group.block.modelLabel : S.model;
        if (modelBadge) badgeLabel = modelBadge;
    }
    meta.appendChild(makeElement('span', 'badge ' + group.role, badgeLabel));
    meta.appendChild(makeElement('span', '', group.time));
    if (group.role === 'MODEL' && group.tokens && group.tokens.wall > 0) {
        // TWAI-STATS2: сколько времени модель потратила на этот ответ.
        var durSpan = makeElement('span', 'subtle', 'потрачено ' + fmtDuration(group.tokens.wall));
        durSpan.title = 'Полное время запроса модели в этом раунде (чтение промпта + генерация).';
        meta.appendChild(durSpan);
    }

    if (isTool) {
        var toolStatus = group.result.length ? 'есть вывод' : 'ожидается вывод';
        if (group.closedByNextEvent && group.result.length) toolStatus = 'вывод получен';
        var resultText = group.result.join('\n');
        if (/TOOL_ERROR|tool error|exception|ошибка/i.test(resultText)) toolStatus = 'ошибка в выводе';
        meta.appendChild(makeElement('span', 'subtle', toolStatus));
        bubble.appendChild(meta);
        if (open) {
            if (group.call) bubble.appendChild(makeElement('div', 'tool-call', group.call));
            if (group.result.length) bubble.appendChild(makeElement('div', 'tool-result', resultText));
            else bubble.appendChild(makeElement('div', 'more-note', 'Результат инструмента ещё не обнаружен в транскрипте.'));
        } else {
            var preview = group.result.length ? group.result[0] : group.call;
            if (preview) bubble.appendChild(makeElement('div', 'quote', shorten(preview, 170)));
            var detailsCount = group.result.length;
            bubble.appendChild(makeElement('div', 'more-note', detailsCount ? (detailsCount + ' строк результата - нажмите, чтобы раскрыть') : 'Нажмите, чтобы раскрыть вызов'));
        }
    } else {
        if (group.role === 'MODEL' && group.tokens && group.tokens.budget > 0) {
            var tokPct = Math.round(group.tokens.input / group.tokens.budget * 100);
            var tokLabel = formatTokens(group.tokens.input) + ' / ' + formatTokens(group.tokens.budget) + ' (' + tokPct + '%)';
            var tokSpan = makeElement('span', 'token-info', tokLabel);
            tokSpan.title = 'input_tokens=' + group.tokens.input + ', budget=' + group.tokens.budget +
                            ', completion=' + group.tokens.completion + ', finish=' + (group.tokens.finish || '');
            meta.appendChild(tokSpan);
            if (group.tokenDelta && group.tokenDelta !== 0) {
                meta.appendChild(makeElement('span',
                    'token-delta' + (group.tokenDelta < 0 ? ' negative' : ''),
                    (group.tokenDelta > 0 ? '+' : '') + formatTokens(group.tokenDelta)));
            }
        }
        if (group.role === 'MODEL' && group.tokens && (group.tokens.pMed > 0 || group.tokens.gMed > 0)) {
            // TWAI-STATS2: медианная скорость чтения промпта и генерации ответа.
            var spdParts = [];
            if (group.tokens.pMed > 0) spdParts.push('чтение промпта ~' + fmtSpeed(group.tokens.pMed) + ' т/с');
            if (group.tokens.gMed > 0) spdParts.push('генерация ~' + fmtSpeed(group.tokens.gMed) + ' т/с');
            if (spdParts.length > 0) {
                var spdSpan = makeElement('span', 'token-info', spdParts.join(' | ') + ' (медиана)');
                spdSpan.title = 'Медиана по запросам раунда из timings llama-server: чтение промпта (prompt_n/prompt_ms), генерация (predicted_n/predicted_ms).';
                meta.appendChild(spdSpan);
            }
        }
        if (group.role === 'MODEL' && group.live && S.recentActivity && !S.runFinished) {
            meta.appendChild(makeElement('span', 'subtle', 'недавняя активность'));
        }
        bubble.appendChild(meta);

        var joined = group.lines.join('\n');
        if (open || group.lines.length <= 3) {
            bubble.appendChild(makeElement('div', 'body-text', joined));
        } else {
            var first = group.lines.length ? group.lines[0] : '';
            bubble.appendChild(makeElement('div', 'quote', shorten(first, 180)));
            bubble.appendChild(makeElement('div', 'more-note', group.lines.length + ' строк - нажмите, чтобы раскрыть'));
        }
        if (isUser && group.status) {
            bubble.appendChild(makeElement('div', 'status-note' + (group.statusClass ? ' ' + group.statusClass : ''),
                (group.statusClass === 'delivered' ? 'OK ' : (group.statusClass === 'error' ? '! ' : '... ')) + group.status));
        }
        if (isUser && group.targets) {
            // Операция 9 плана: подпись целей у мульти-рассылки (маркер оп. 8).
            var targetsLabel = (group.targets === 'ALL') ? 'Для всех моделей' : ('Для моделей: ' + group.targets);
            bubble.appendChild(makeElement('div', 'targets-note', targetsLabel));
        }
        if (isUser && group.stale) {
            // TWAI-CHAT-LEDGER1: каскад актуальности - последующие сообщения
            // после удалённого рисуются серыми.
            bubble.className += ' stale';
            bubble.appendChild(makeElement('div', 'stale-note', 'Не актуально: более раннее сообщение было удалено.'));
        }
        if (isUser) {
            // TWAI-CHAT-USERDELETE1 (S1): крестик теперь удаляет сообщение
            // по-настоящему: POST /api/user-delete пишет tombstone в ledger
            // и запускает каскад stale. Скрываем облако ТОЛЬКО при успехе;
            // сервер перестаёт отдавать строки удалённого сообщения - после
            // F5 оно не возвращается.
            var userCloseBtn = makeElement('span', 'msg-close-x', 'x');
            userCloseBtn.setAttribute('role', 'button');
            userCloseBtn.setAttribute('tabindex', '0');
            userCloseBtn.title = 'Удалить сообщение (и из журнала доставки модели)';
            userCloseBtn.onclick = (function (grp) {
                return function (e) {
                    if (e) e.stopPropagation(); // TWAI-CHAT-USERX2: клик по X не сворачивает облако
                    if (!grp.messageId) {
                        rulesSetStatus('У сообщения нет идентификатора - удаление невозможно.', 'err');
                        return;
                    }
                    fetch('/api/user-delete', {
                        method: 'POST', cache: 'no-store',
                        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
                        body: JSON.stringify({ message_id: grp.messageId })
                    })
                    .then(function (r) { return r.json().then(function (b) { if (!r.ok || !b.ok) throw new Error(b.error || ('HTTP ' + r.status)); return b; }); })
                    .then(function (data) {
                        removeGroupNode(grp);
                        grp.hiddenByUser = true;
                        S.deletedMessageIds[grp.messageId] = true;
                        // TWAI-CHAT-DIVTAIL1: сегмент без сообщений убирает свой разделитель.
                        refreshDividerVisibility();
                        rulesSetStatus('Сообщение удалено (tombstone в реестре, каскад применён).', 'ok');
                    })
                    .catch(function (err) {
                        rulesSetStatus('Не удалось удалить сообщение: ' + err.message, 'err');
                    });
                };
            })(group);
            userCloseBtn.addEventListener('keydown', function (e) {
                if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); e.stopPropagation(); this.onclick(); }
            });
            meta.appendChild(userCloseBtn); // TWAI-CHAT-USERX2: кнопка в шапке, справа от заголовка
        }
        if (group.isFinal) {
            // TWAI-FINALFOOT1: внутри облачка агента - только подпись, что ответ
            // сохранён в файл; тело ответа и разворачивание перенесены в нижнюю
            // строку блока (mb-foot), которая видна даже когда блок свёрнут.
            if (group.finalPath) {
                var noteRow = makeElement('div', 'final-note-row');
                noteRow.appendChild(makeElement('span', 'final-note-label', 'Ответ сохранён в response.md'));
                var fViewHref = '/api/view?path=' + encodeURIComponent(group.finalPath) + '&token=' + encodeURIComponent(CHAT_TOKEN);
                var fLink = makeElement('a', 'final-link', 'открыть файл');
                fLink.setAttribute('href', fViewHref);
                fLink.setAttribute('target', '_blank');
                fLink.setAttribute('rel', 'noopener');
                noteRow.appendChild(fLink);
                bubble.appendChild(noteRow);
            }
        }
    }
    meta.addEventListener('click', function () { toggleGroup(group); });
    meta.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); toggleGroup(group); }
    });
    row.appendChild(bubble);
    return row;
}

function renderAll() {
    while (FEED.firstChild) FEED.removeChild(FEED.firstChild);
    nodes = Object.create(null);
    if (S.truncatedHead) {
        FEED.appendChild(makeElement('div', 'more-note', 'Большой транскрипт: показан только хвост до 10 МБ.'));
    }
    // TWAI-BLOCK1: группы внутри блока модели рисуются одним контейнером.
    var renderedBlocks = Object.create(null);
    for (var i = 0; i < S.groups.length; i++) {
        var g = S.groups[i];
        if (g.block) {
            if (!isBlockHidden(g.block) && !renderedBlocks[g.block.id]) {
                renderedBlocks[g.block.id] = true;
                FEED.appendChild(blockNodeFor(g.block));
            }
            continue;
        }
        if (g.hiddenByUser || g.hiddenEmpty) continue; // TWAI-CHAT-USERHIDE1 + TWAI-CHAT-DIVTAIL1: скрыто кнопкой x / пустой сегмент разделителя.
        var node = nodeFor(g);
        FEED.appendChild(node); nodes[g.id] = node;
    }
    if (S.follow) FEED.scrollTop = FEED.scrollHeight;
    // TWAI-TOGGLEALL1: надпись кнопки зависит от текущего состояния развернутости.
    updateToggleAllButton();
}

// TWAI-TOGGLEALL1: одна кнопка вместо "Развернуть всё"/"Свернуть всё".
// Развернут хоть один элемент (панель настроек, облако модели, облако-сообщение,
// полный ответ response.md) -> "Свернуть всё"; всё свернуто -> "Развернуть всё".
function isAnyExpanded() {
    // TWAI-TOGGLEALL2: открытая коробочка телеметрии тоже считается
    // "развернутым окном" - кнопка покажет "Свернуть всё" и закроет её.
    if (typeof TEL !== 'undefined' && TEL.open) return true;
    var settingsContent = document.getElementById('settingsbar-content');
    if (settingsContent && settingsContent.classList.contains('expanded')) return true;
    for (var i = 0; i < S.groups.length; i++) {
        var g = S.groups[i];
        if (g.open) return true;
        if (g.finalOpen) return true;
    }
    var blocks = allBlocks();
    for (var b = 0; b < blocks.length; b++) {
        if (blocks[b].open) return true;
        if (blocks[b].finalOpen) return true;
    }
    return false;
}
function updateToggleAllButton() {
    var btn = document.getElementById('toggle-all');
    if (!btn) return;
    btn.textContent = isAnyExpanded() ? 'Свернуть всё' : 'Развернуть всё';
}
// TWAI-TOGGLEALL2: свернуть ВСЕ окна - панель настроек, коробочку
// телеметрии, облака моделей, облака-сообщения, полные ответы response.md.
// Общая функция для кнопки "Свернуть всё" и клика по шапке
// (TWAI-CHAT-HEADERCLICK2).
function collapseAllWindows() {
    S.expandedAll = false;
    var settingsContent = document.getElementById('settingsbar-content');
    if (settingsContent) {
        settingsContent.classList.remove('expanded');
        settingsContent.classList.add('collapsed');
        try { sessionStorage.setItem('twai-settingsbar', '0'); } catch (e) { }
    }
    var blocksCollapse = allBlocks();
    for (var b2 = 0; b2 < blocksCollapse.length; b2++) {
        blocksCollapse[b2].open = false;
        blocksCollapse[b2].finalOpen = false;
    }
    for (var i = 0; i < S.groups.length; i++) {
        S.groups[i].open = false;
        S.groups[i].finalOpen = false;
    }
    renderAll();
}
document.getElementById('toggle-all').addEventListener('click', function () {
    if (isAnyExpanded()) {
        // Свернуть всё: ВСЕ развернутые элементы окна - панель настроек,
        // коробочка телеметрии, облака моделей (в том числе работающей
        // сейчас), облака-сообщения, полные ответы response.md.
        if (typeof TEL !== 'undefined' && TEL.open) telClosePanel();
        collapseAllWindows();
    } else {
        // Развернуть всё: ТОЛЬКО облака поиска моделей (блоки модели и
        // облака MODEL внутри них). Настройки и полные ответы не трогаем.
        S.expandedAll = true;
        var blocksExpand = allBlocks();
        for (var b1 = 0; b1 < blocksExpand.length; b1++) { blocksExpand[b1].open = true; }
        for (var j = 0; j < S.groups.length; j++) {
            if (S.groups[j].role === 'MODEL') S.groups[j].open = true;
        }
        renderAll();
    }
});

function resetLiveModelState() {
    S.runFinished = false; S.truncatedHead = false; S.lastTokens = null;
    S.hiddenBlocks = Object.create(null);
    S.waitingSince = 0; S.waitingRound = 0;
}
function closeLiveModelGroups() {
    for (var i = 0; i < S.groups.length; i++) {
        var g = S.groups[i];
        if (g.role === 'MODEL' && g.live) { g.live = false; setGroupNode(g); }
    }
}
function appendSessionDivider(label) {
    // TWAI-BLOCK1: смена сессии закрывает блок прошлой модели и открывает новый.
    finalizeCurrentBlock('');
    var now = new Date();
    var time = [now.getHours(), now.getMinutes(), now.getSeconds()].map(function (v) { return String(v).padStart(2, '0'); }).join(':');
    var g = {
        id: S.nextId++, role: 'SYSTEM', time: time, lines: [label], open: false, live: false,
        divider: true, messageId: '', optimistic: false, call: null, result: [], closedByNextEvent: false
    };
    S.groups.push(g);
    setGroupNode(g);
    makeBlock(extractBlockModelFromDivider(label), extractDividerRunId(label));
    return g;
}
function truncateCurrentSession() {
    // TEAMWORKAI-CHAT-HIST1: пересоздан тот же файл транскрипта - сбрасываем
    // только текущую сессию; архив прошлых сессий остаётся в ленте.
    if (S.sessionStart > S.groups.length) S.sessionStart = S.groups.length;
    S.groups = S.groups.slice(0, S.sessionStart);
    S.userGroupById = Object.create(null);
    S.currentBlock = null;
    S.hiddenBlocks = Object.create(null);
    for (var i = 0; i < S.groups.length; i++) {
        if (S.groups[i].messageId) S.userGroupById[S.groups[i].messageId] = S.groups[i];
    }
    nodes = Object.create(null);
    renderAll();
}

function addOptimisticUser(messageId, text, targets) {
    var lines = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
    var now = new Date();
    var time = [now.getHours(), now.getMinutes(), now.getSeconds()].map(function (v) { return String(v).padStart(2, '0'); }).join(':');
    var g = {
        id: S.nextId++, role: 'USER', time: time, lines: lines, open: true, live: false,
        divider: false, messageId: messageId, optimistic: true, targets: targets || '',
        status: 'в очереди; ожидает передачи модели', statusClass: '',
        call: null, result: [], closedByNextEvent: false
    };
    // TWAI-USER-IN-BLOCK + операция 9 плана: optimistic USER в облако текущей
    // модели, если она работает, и только когда сообщение не мульти-рассылка.
    if (S.currentBlock && !targets) {
        g.block = S.currentBlock;
        S.currentBlock.groups.push(g);
    }
    S.userGroupById[messageId] = g;
    S.groups.push(g);
    setGroupNode(g);
    // TWAI-CHAT-DIVTAIL1: сообщение вернуло сегменту содержимое - разделитель показывается.
    refreshDividerVisibility();
}

function applyDeliveries(deliveries) {
    if (!Array.isArray(deliveries) || !deliveries.length) return;
    for (var i = 0; i < deliveries.length; i++) {
        var rec = deliveries[i];
        var id = (rec.message_id || '').toLowerCase();
        if (!id) continue;
        var g = S.userGroupById[id];
        if (!g) continue;
        if (rec.status === 'delivered') {
            g.status = 'доставлено модели' + (rec.round ? ' (раунд ' + rec.round + ')' : '');
            g.statusClass = 'delivered';
        } else if (rec.kind === 'dispatcher_error') {
            // S4 (дефект J): ошибка префлайта диспетчера - показываем текст
            // ошибки красным вместо застывшего "доставлено модели".
            g.status = 'ошибка: ' + (rec.text || rec.status || 'префлайт не пройден');
            g.statusClass = 'error';
        } else {
            g.status = 'статус: ' + (rec.status || 'неизвестно');
            g.statusClass = '';
        }
        setGroupNode(g);
    }
}

// TWAI-CHAT-HEADER-STATS1: время работы чата (глобально, с начала текущей сессии)
// и время работы текущей модели (с первого облака её активного блока), плюс
// медианные скорости активной модели: чтение промпта и генерация (ток/с) из
// последней строки TOKENS (p_med / g_med). Обновляется раз в секунду и на каждом опросе.
function sessionStartSecondsOfDay() {
    var start = S.groups.length ? S.groups[Math.min(S.sessionStart, S.groups.length - 1)] : null;
    if (start && start.time) {
        var sec = hhmmssToSec(start.time);
        if (sec !== null) return sec;
    }
    return null;
}
function currentBlockStartSecondsOfDay() {
    if (S.currentBlock && S.currentBlock.groups.length) {
        var first = S.currentBlock.groups[0];
        if (first && first.time) {
            var sec = hhmmssToSec(first.time);
            if (sec !== null) return sec;
        }
    }
    return null;
}
// TWAI-CHAT-HEADER-STATS2: модель считается активной для статистики шапки, пока
// живёт её блок расследования. После "Модель X завершена" / смены сессии блок
// финализируется - шапка очищается, значения не замораживаются в ожидании
// следующей модели (информация актуальна только пока модель работает).
function headerModelActive() {
    return !!(S.currentBlock && !S.currentBlock.done);
}
function updateHeaderStats() {
    var up = document.getElementById('uptime-stats');
    var med = document.getElementById('median-stats');
    if (!up) return;
    var now = new Date();
    var nowSec = now.getHours() * 3600 + now.getMinutes() * 60 + now.getSeconds();
    // TWAI-CHAT-TIMERS1 (S4): время чата считаем от создания live_transcript.txt
    // (S.transcriptCreatedUtc) - это абсолютное время, оно переживает смену суток.
    // sessionStartSecondsOfDay() оставлена как fallback (план, раздел 8).
    var chatSec = null;
    var chatStartNote = '';
    if (S.transcriptCreatedUtc) {
        var chatStartMs = Date.parse(S.transcriptCreatedUtc);
        if (!isNaN(chatStartMs)) {
            chatSec = Math.max(0, Math.floor((Date.now() - chatStartMs) / 1000));
            var d = new Date(chatStartMs);
            chatStartNote = 'Чат начат ' + ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2) + ':' + ('0' + d.getSeconds()).slice(-2) + '. ';
        }
    }
    if (chatSec === null) {
        var startSec = sessionStartSecondsOfDay();
        if (startSec !== null) {
            chatSec = nowSec - startSec;
            if (chatSec < 0) chatSec += 86400;
        }
    }
    var modelSec = null;
    var blockSec = currentBlockStartSecondsOfDay();
    if (blockSec !== null) {
        modelSec = nowSec - blockSec;
        if (modelSec < 0) modelSec += 86400;
    }
    var label = 'Чат ' + (chatSec !== null ? fmtDuration(chatSec) : '-') +
                ' / модель ' + (modelSec !== null ? fmtDuration(modelSec) : '-');
    up.textContent = label;
    up.title = chatStartNote + 'Время с начала чата (создание live_transcript.txt) / время работы текущей модели.';
    if (med) {
        // TWAI-CHAT-HEADER-STATS2: медианы показываются только у работающей
        // модели; в простое - пустое место, а не замороженные значения.
        var t = headerModelActive() ? S.lastTokens : null;
        var parts = [];
        if (t && t.pMed > 0) parts.push('чтение ' + fmtSpeed(t.pMed) + ' т/с');
        if (t && t.gMed > 0) parts.push('генерация ' + fmtSpeed(t.gMed) + ' т/с');
        med.textContent = parts.length ? ('медианы: ' + parts.join(' | ')) : '';
        med.title = 'Медианная скорость активной модели по последним замерам llama-server: чтение промпта (p_med) и генерация (g_med), токенов в секунду.';
        med.style.display = parts.length ? '' : 'none';
    }
}
// TWAI-CHAT-HEADER-STATS1: секундный тикер - время в шапке идёт даже без новых строк.
window.setInterval(updateHeaderStats, 1000);
// TWAI-CHAT-LIVE1: метрики текущего облака идут каждую секунду; завершённые блоки не трогаем.
function updateBlockLiveStats() {
    var block = S.currentBlock;
    if (!block || block.done || !block.liveEls || isBlockHidden(block)) return;
    var m = blockMetrics(block);
    var els = block.liveEls;
    if (els.time) els.time.textContent = 'время ' + fmtDuration(m.elapsed);
    if (els.speed) els.speed.textContent = 'скорость ' + fmtSpeed(m.elapsed > 0 ? m.tokens / m.elapsed : 0) + ' т/с';
    if (els.read) els.read.textContent = 'чтение ' + fmtSpeed(m.pMed) + ' т/с';
    if (els.gen) els.gen.textContent = 'генерация ' + fmtSpeed(m.gMed) + ' т/с';
    if (els.tokens) els.tokens.textContent = formatTokens(m.input) + ' / ' + formatTokens(m.budget);
}
window.setInterval(updateBlockLiveStats, 1000);

function updateHeader() {
    var dot = document.getElementById('dot');
    // TWAI-TABDEDUP1: левый текстовый статус убран - он дублировал статус справа у спиннера.
    if (!S.found) { dot.className = 'missing'; }
    else if (S.runFinished) { dot.className = 'finished'; }
    else if (S.recentActivity) { dot.className = 'recent'; }
    else { dot.className = ''; }
    var ts = document.getElementById('token-summary');
    if (ts) {
        // TWAI-CHAT-HEADER-STATS2: занятость контекста актуальна только пока
        // модель работает; в простое плашка скрывается целиком (пустое место).
        if (headerModelActive() && S.lastTokens && S.lastTokens.budget > 0) {
            var p = Math.round(S.lastTokens.input / S.lastTokens.budget * 100);
            ts.textContent = formatTokens(S.lastTokens.input) + ' / ' + formatTokens(S.lastTokens.budget) + ' (' + p + '%)';
            ts.style.display = '';
        } else {
            ts.textContent = '';
            ts.style.display = 'none';
        }
    }
    // TWAI-PROGRESS1: индикатор в шапке - видно, что чат ищет запуск или ждёт.
    var prog = document.getElementById('progress');
    var progText = document.getElementById('progress-text');
    // TWAI-INETTOGGLE1: результат проверки сети от выключателя "Разрешить интернет"
    // временно занимает статусную строку шапки (важнее плановых статусов).
    if (S.internetStatus && Date.now() < (S.internetStatusUntil || 0)) {
        prog.style.display = 'flex';
        progText.textContent = S.internetStatus;
    } else if (!S.found) {
        prog.style.display = 'flex';
        progText.textContent = 'Поиск запуска TeamWorkAI...';
    } else if (S.priorLoading > 0) {
        // TWAI-CHAT-PRIORCHUNK1: честный прогресс загрузки архива вместо ложного статуса.
        prog.style.display = 'flex';
        progText.textContent = 'Загрузка архива: ' + S.priorLoadingDone + '/' + S.priorLoading + '...';
    } else if (S.session && S.session.mode === 'awaiting_task' && !S.recentActivity) {
        prog.style.display = 'flex';
        progText.textContent = 'Ожидание задачи - введите запрос и нажмите "Отправить"';
    } else if (S.recentActivity && !S.runFinished) {
        prog.style.display = 'flex';
        progText.textContent = 'Прогон модели: ' + (S.model || '...');
    } else if (S.runFinished) {
        prog.style.display = 'flex';
        progText.textContent = 'Готово к новой задаче (непрерывный режим)';
    } else {
        prog.style.display = 'flex';
        progText.textContent = 'Запуск модели...';
    }
    var hint = document.getElementById('hint');
    var runnerIdle = S.found && S.session && S.session.mode === 'awaiting_task' &&
        !S.session.prefill_cached && !S.recentActivity;
    if (!S.found) {
        hint.style.display = 'block';
        hint.textContent = 'Раннер не виден серверу чата. Если TeamWorkAI.bat ещё не запущен - запустите его и подождите.';
    } else if (S.priorLoading > 0) {
        // TWAI-CHAT-PRIORCHUNK1: во время загрузки архива баннер показывает правду.
        hint.style.display = 'block';
        hint.textContent = 'Загрузка истории беседы: ' + S.priorLoadingDone + ' из ' + S.priorLoading + ' строк...';
    } else if (S.warning) {
        hint.style.display = 'block'; hint.textContent = S.warning;
    } else if (runnerIdle) {
        hint.style.display = 'block';
        hint.textContent = 'Сессия ожидания есть, но раннер не обновляет её уже ' + (S.lastActivityAgeSeconds == null ? '?' : S.lastActivityAgeSeconds) + ' сек - похоже, окно TeamWorkAI закрыто. Сообщение будет записано в очередь, но прочитать его может быть некому. Запустите TeamWorkAI.bat заново.';
    } else if (S.found && S.runFinished) {
        // TWAI-CHAT-WSPACE1 (S4.4 + S4.5): прогон завершён - честный статус;
        // раннер мёртв (нет недавней активности) - предложение начать новый прогон.
        hint.style.display = 'block';
        hint.textContent = 'Прогон завершён - сообщение не будет доставлено. ' + (S.recentActivity ? 'Дождитесь новой сессии ожидания задачи (непрерывный режим).' : 'Раннер не проявляет активности - начните новый прогон (TeamWorkAI.bat).');
    } else if (S.sendNote && Date.now() < S.sendNoteUntil) {
        hint.style.display = 'block'; hint.textContent = S.sendNote;
    } else { hint.style.display = 'none'; hint.textContent = ''; }
    document.getElementById('input').disabled = !S.found;
    document.getElementById('send').disabled = !S.found;
    // TWAI-CHAT-CONTROL1: кнопка останова активна, пока модель реально размышляет.
    document.getElementById('stopbtn').disabled = !(S.found && S.recentActivity && !S.runFinished);
    // TWAI-CHAT-HEADER-STATS1 + TWAI-TOGGLEALL1: шапка пересчитывается на каждом опросе.
    updateHeaderStats();
    updateToggleAllButton();
}


// TWAI-CHAT-WSPACE1 (S4): баннер о переключении/расхождении workspace.
function showWorkspaceBanner(text) {
    var oldBanner = document.getElementById('twai-wspace-banner');
    if (oldBanner && oldBanner.parentNode) oldBanner.parentNode.removeChild(oldBanner);
    var banner = document.createElement('div');
    banner.id = 'twai-wspace-banner';
    banner.style.cssText = 'position:fixed;top:0;left:0;right:0;z-index:9998;background:#1d4ed8;color:#fff;font:13px/1.4 sans-serif;padding:8px 14px;text-align:center;';
    banner.textContent = String(text || '');
    document.body.appendChild(banner);
    window.setTimeout(function () {
        var b = document.getElementById('twai-wspace-banner');
        if (b && b.parentNode) b.parentNode.removeChild(b);
    }, 12000);
}

function poll() {
    var url = '/api/poll?offset=' + encodeURIComponent(S.tOffset) +
              '&uoffset=' + encodeURIComponent(S.uOffset) +
              '&doffset=' + encodeURIComponent(S.dOffset) +
              '&poffset=' + encodeURIComponent(S.pOffset);
    fetch(url, { method: 'GET', cache: 'no-store' })
        .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
        .then(function (data) {
            if (!data || !data.ok) throw new Error('Invalid poll response');
            // TWAI-CHAT-RECYCLE1: runDir нужен для кнопки x на облаке (перемещение
            // папки расследования в корзину). Обновляем до разбора строк, чтобы
            // блоки, созданные из этого опроса, получили актуальную папку.
            if (data.runDir !== undefined) S.runDir = data.runDir || '';
            // TWAI-TABDEDUP1: сервер просит перезагрузить вкладку вместо открытия новой.
            if (data.refreshRequested) { window.location.reload(); return; }
            // TWAI-CHAT-WSPACE1 (S4.2): чат переподключён к другому workspace -
            // баннер + полный сброс ленты (сервер переключился без перезапуска).
            if (data.workspaceChanged) {
                showWorkspaceBanner('Чат переподключён к workspace ' + (data.workspaceRoot || '') + ' (по pointer раннера). Лента обновлена.');
                S.groups = [];
                S.sessionStart = 0;
                S.currentBlock = null;
                S.userGroupById = Object.create(null);
                S.hiddenBlocks = Object.create(null);
                S.deletedMessageIds = Object.create(null);
                S.staleRunDirs = Object.create(null);
                S.tOffset = 0; S.uOffset = 0; S.dOffset = 0; S.pOffset = 0;
                S.sourceId = '';
                nodes = Object.create(null);
                renderAll();
            } else if (data.workspaceBanner && !S.workspaceBannerShown) {
                // TWAI-CHAT-WSPACE1 (S4.3): расхождение root при ручном старте.
                S.workspaceBannerShown = true;
                showWorkspaceBanner(data.workspaceBanner);
            }
            // TEAMWORKAI-CHAT-HIST1: смена сессии больше не стирает ленту.
            var sourceChanged = !!data.sourceId && !!S.sourceId && data.sourceId !== S.sourceId;
            if (sourceChanged) {
                // TWAI-MODELSELECT1-REFRESH2: новая сессия - снова доверяем chat_models.json.
                S.modelsRefreshed = false;
                // Хвост прошлой сессии, записанный между опросами, показываем
                // до разделителя - так сохраняется хронология ленты.
                var carry = Array.isArray(data.carryLines) ? data.carryLines : [];
                for (var c = 0; c < carry.length; c++) addParsed(parseLine(carry[c]));
                closeLiveModelGroups();
                var label = '-- запуск ' + (data.runId || '?');
                if (data.model) label += ' - модель ' + data.model;
                label += ' --';
                appendSessionDivider(label);
                S.sessionStart = S.groups.length;
                resetLiveModelState();
                // Архив сменившейся сессии уже показан в этом окне - пропускаем.
                S.pOffset = Number(data.priorEnd || 0);
            } else if (data.transcriptReset) {
                truncateCurrentSession();
                resetLiveModelState();
            }
            if (data.priorReset && !sourceChanged) {
                // Журнал беседы пересоздан (ротация) - сбрасываем архивную часть.
                S.groups = S.groups.slice(Math.min(S.sessionStart, S.groups.length));
                S.sessionStart = 0;
                S.userGroupById = Object.create(null);
                for (var r = 0; r < S.groups.length; r++) {
                    if (S.groups[r].messageId) S.userGroupById[S.groups[r].messageId] = S.groups[r];
                }
                nodes = Object.create(null);
                renderAll();
            }
            // Полный архив прошлых сессий читает только свежий клиент (F5):
            // у живого окна он уже показан, поэтому при sourceChanged пропускаем.
            // TWAI-CHAT-PRIORCHUNK1 (F3): быстрые флаги ДО разбора архива - шапка
            // сразу показывает правду, даже если priorLines ещё обрабатываются.
            // S.sourceId НЕ трогаем здесь: detection sourceChanged уже отработал выше.
            S.found = !!data.found;
            S.model = data.model || '';
            S.runId = data.runId || '';
            S.transcriptCreatedUtc = data.transcriptCreatedUtc || null;
            S.recentActivity = !!data.recentActivity;
            S.runFinished = !!data.runFinished;
            S.warning = data.warning || '';
            S.session = data.session || null;
            S.lastActivityAgeSeconds = (data.lastActivityAgeSeconds == null ? null : Number(data.lastActivityAgeSeconds));
            updateHeader();
            // TWAI-CHAT-PRIORCAP1: честная пометка об усечении архива (верх ленты).
            if (data.priorTruncated && Array.isArray(data.priorLines) && data.priorLines.length > 0 && !S.priorTruncated) {
                S.priorTruncated = true;
                addParsed({ role: 'SYSTEM', text: 'Архив бесед усечён: показаны последние ' + data.priorLines.length + ' строк (ранние записи остались в журнале).', time: '' });
            }
            var priorLines = (Array.isArray(data.priorLines) && !sourceChanged) ? data.priorLines : [];
            // TWAI-CHAT-PRIORCHUNK2 (F2): продолжение обработчика инкапсулировано в
            // finishPoll(); архив разбивается на чанки, чтобы не блокировать рендер.
            var finishPoll = function () {

            if (data.sourceId) S.sourceId = data.sourceId;
            S.found = !!data.found;
            S.model = data.model || '';
            S.runId = data.runId || '';
            // TWAI-CHAT-TIMERS1 (S3): абсолютное начало чата - создание live_transcript.txt.
            S.transcriptCreatedUtc = data.transcriptCreatedUtc || null;
            S.recentActivity = !!data.recentActivity;
            S.runFinished = !!data.runFinished;
            S.warning = data.warning || '';
            S.session = data.session || null;
            S.lastActivityAgeSeconds = (data.lastActivityAgeSeconds == null ? null : Number(data.lastActivityAgeSeconds));
            if (data.truncatedHead) S.truncatedHead = true;
            // TWAI-MODELSELECT1: список загруженных моделей для панели выбора.
            // TWAI-MODELSELECT1-REFRESH2: пока действует ручное "Обновить"
            // (S.modelsRefreshed), опрос не перетирает список из TeamWorkAI.ps1;
            // флаг сбрасывается при смене сессии (новый прогон перезапишет файл).
            var newLoaded = Array.isArray(data.loadedModels) ? data.loadedModels : [];
            var modelsChanged = false;
            if (newLoaded.length !== S.loadedModels.length) { modelsChanged = true; }
            else { for (var mi = 0; mi < newLoaded.length; mi++) { if (newLoaded[mi] !== S.loadedModels[mi]) { modelsChanged = true; break; } } }
            if (modelsChanged && !S.modelsRefreshed) { S.loadedModels = newLoaded; renderModelBar(); }

            // TWAI-CHAT-RULES1: актуализация конфигурации правил с сервера.
            // TWAI-CHAT-SETTINGS2: пока есть несохранённые правки (rulesDirty),
            // серверный конфиг локальный не перетирает - иначе клик по режиму
            // правила откатывается через опрос (~1.2 с).
            if (data.rulesConfig && data.rulesConfig.directories && !S.rulesDirty) {
                if (!S.rulesConfig || JSON.stringify(S.rulesConfig) !== JSON.stringify(data.rulesConfig)) {
                    S.rulesConfig = data.rulesConfig;
                    S.rulesDirty = false;
                    renderRulesBar();
                    renderPriorLinesSwitch();
                }
            }

            // TWAI-CHAT-LEDGER1 (S1.5): слияние USER и транскрипта по timestamp
            // и для живого потока (не по порядку прихода).
            var transcriptLines = Array.isArray(data.lines) ? data.lines : [];
            var userLines = Array.isArray(data.userLines) ? data.userLines : [];
            var mergedLiveLines = mergeLinesByStamp(transcriptLines, userLines);
            for (var i = 0; i < mergedLiveLines.length; i++) addParsed(parseLine(mergedLiveLines[i]));
            if (Array.isArray(data.deliveries)) applyDeliveries(data.deliveries);
            // TWAI-CHAT-USERDELETE1 + TWAI-CHAT-LEDGER1: удалённые сообщения
            // исчезают; каскад stale помечает последующие серыми.
            if (Array.isArray(data.deletedMessageIds)) {
                for (var dmi = 0; dmi < data.deletedMessageIds.length; dmi++) {
                    var delMsgId = data.deletedMessageIds[dmi];
                    S.deletedMessageIds[delMsgId] = true;
                    var delGroup = S.userGroupById[delMsgId];
                    if (delGroup) { removeGroupNode(delGroup); delGroup.hiddenByUser = true; }
                }
            }
            if (Array.isArray(data.staleMessageIds)) {
                for (var smi = 0; smi < data.staleMessageIds.length; smi++) {
                    var stGroup = S.userGroupById[data.staleMessageIds[smi]];
                    if (stGroup && !stGroup.stale) { stGroup.stale = true; setGroupNode(stGroup); }
                }
            }
            if (Array.isArray(data.staleSessions)) {
                for (var ssi = 0; ssi < data.staleSessions.length; ssi++) {
                    var stSession = data.staleSessions[ssi] || {};
                    var stDir = String(stSession.dir_a || '').toLowerCase().replace(/[\\/]+$/, '');
                    var stRunId = String(stSession.run_id || '').toLowerCase();
                    if (stDir) S.staleRunDirs[stDir] = true;
                    if (stRunId) S.staleRunDirs['run:' + stRunId] = true;
                    var staleBlocks = allBlocks();
                    for (var sbi = 0; sbi < staleBlocks.length; sbi++) {
                        var bDir = String(staleBlocks[sbi].runDir || '').toLowerCase().replace(/[\\/]+$/, '');
                        var bRunId = String(staleBlocks[sbi].runId || '').toLowerCase();
                        var bStale = (stDir && bDir && bDir === stDir) || (stRunId && bRunId && (bRunId === stRunId || bRunId.indexOf(stRunId + '-') === 0));
                        if (bStale && !staleBlocks[sbi].stale) { staleBlocks[sbi].stale = true; setBlockNode(staleBlocks[sbi]); }
                    }
                }
            }

            if (S.runFinished) {
                for (var k = 0; k < S.groups.length; k++) {
                    if (S.groups[k].role === 'MODEL' && S.groups[k].live) {
                        S.groups[k].live = false;
                        setGroupNode(S.groups[k]);
                    }
                }
                // TWAI-BLOCK1: прогон завершён - сворачиваем последний блок модели.
                finalizeCurrentBlock('');
            }

            S.tOffset = Number(data.offset || 0);
            S.uOffset = Number(data.uoffset || 0);
            S.dOffset = Number(data.doffset || 0);
            S.pOffset = Number(data.priorOffset || 0);
            // TWAI-CHAT-DIVTAIL1: пересчёт видимости разделителей после удаления
            // сообщений и прихода новых строк (хвостики без сообщений убираются).
            refreshDividerVisibility();
            updateHeader();
            updateCfgBar();
            window.setTimeout(poll, 1200);
            };
            if (priorLines.length > 0) {
                // TWAI-CHAT-PRIORCHUNK2: порционный разбор архива - 250 строк за чанк,
                // между чанками рендер успевает покраситься, шапка показывает прогресс.
                S.priorLoading = priorLines.length;
                S.priorLoadingDone = 0;
                S.batchRender = true;
                var priorIdx = 0;
                var processPriorChunk = function () {
                    var chunkEnd = Math.min(priorIdx + 250, priorLines.length);
                    for (; priorIdx < chunkEnd; priorIdx++) addParsed(parseLine(priorLines[priorIdx]));
                    flushGroupRenders();
                    S.priorLoadingDone = priorIdx;
                    updateHeader();
                    if (priorIdx < priorLines.length) { window.setTimeout(processPriorChunk, 0); return; }
                    S.batchRender = false;
                    S.priorLoading = 0;
                    flushGroupRenders();
                    finishPoll();
                };
                processPriorChunk();
            } else {
                finishPoll();
            }
        })
        .catch(function (err) {
            // TWAI-CHAT-PRIORCHUNK2: при сбое не оставляем батч-режим "застрявшим".
            S.batchRender = false;
            S.priorLoading = 0;
            try { flushGroupRenders(); } catch (e) { }
            var hint = document.getElementById('hint');
            hint.style.display = 'block';
            hint.textContent = 'Потеряно соединение с локальным сервером: ' + err.message;
            window.setTimeout(poll, 2500);
        });
}

function isNearBottom() { return FEED.scrollHeight - FEED.scrollTop - FEED.clientHeight < 90; }
FEED.addEventListener('scroll', function () {
    S.follow = isNearBottom();
    if (S.follow) { S.hasNew = false; document.getElementById('jump').style.display = 'none'; }
    else if (S.hasNew) { document.getElementById('jump').style.display = 'block'; }
});
document.getElementById('jump').addEventListener('click', function () {
    S.follow = true; S.hasNew = false;
    document.getElementById('jump').style.display = 'none';
    FEED.scrollTop = FEED.scrollHeight;
});
// TWAI-TOGGLEALL1: старые обработчики кнопок "Развернуть всё"/"Свернуть всё"
// (id expand / collapse) заменены единой кнопкой #toggle-all выше.
// TWAI-CHAT-SETTINGS1: клик по шапке чата (заголовок/статус слева):
// что-то открыто (настройки/облака/ответы/телеметрия) - свернуть всё;
// ничего не открыто - открыть панель настроек (TWAI-CHAT-HEADERCLICK2).
document.querySelector('header').addEventListener('click', function (e) {
    if (e.target.closest('button')) return;
    // TWAI-CHAT-HEADERCLICK2: что-то открыто (настройки/облака/ответы/
    // телеметрия) - свернуть всё; ничего не открыто - открыть настройки.
    var anyOpen = (typeof TEL !== 'undefined' && TEL.open) || isAnyExpanded();
    if (anyOpen) {
        if (typeof TEL !== 'undefined' && TEL.open) telClosePanel();
        collapseAllWindows();
    } else {
        toggleSettingsBar();
    }
});

var input = document.getElementById('input');
var sendButton = document.getElementById('send');
var cfgRoot = document.getElementById('cfg-root');
var cfgEntry = document.getElementById('cfg-entry');
var cfgNote = document.getElementById('cfg-note');
cfgRoot.addEventListener('input', function () { S.cfgDirty.root = true; });
cfgEntry.addEventListener('input', function () { S.cfgDirty.entry = true; });

// Enter в полях Root / EntryPoint сразу сохраняет их
// в chat_rules_config.json через POST /api/rules-config. Пути директорий
// правил при этом НЕ перечитываются из DOM: несохранённые правки путей
// остаются в полях и уходят отдельно кнопкой "Сохранить конфигурацию правил".
function saveCfgFields() {
    var config = S.rulesConfig;
    if (!config) {
        if (cfgNote) cfgNote.textContent = 'Конфигурация правил ещё не загружена.';
        return;
    }
    config.root = cfgRoot.value.trim();
    config.entry_point = cfgEntry.value.trim();
    fetch('/api/rules-config', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify(config)
    })
    .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
    .then(function (data) {
        if (data && data.ok) {
            S.cfgDirty.root = false;
            S.cfgDirty.entry = false;
            if (cfgNote) cfgNote.textContent = 'Root / EntryPoint сохранены.';
        } else {
            throw new Error(data && data.error ? data.error : 'Ошибка сохранения');
        }
    })
    .catch(function (err) {
        if (cfgNote) cfgNote.textContent = 'Ошибка: ' + err.message;
    });
}
function cfgFieldsKeydown(e) {
    if (e.key !== 'Enter') return;
    e.preventDefault();
    saveCfgFields();
}
cfgRoot.addEventListener('keydown', cfgFieldsKeydown);
cfgEntry.addEventListener('keydown', cfgFieldsKeydown);

// TWAI-CHAT-PRIORCAP2: переключатель лимита строк архива беседы (F5).
// Значение хранится в chat_rules_config.json (prior_lines); сервер валидирует
// whitelist {10000, 50000, 100000}. Клик -> POST /api/rules-config ->
// автоперезагрузка страницы, чтобы архив перечитался сразу с новым лимитом.
function renderPriorLinesSwitch() {
    var sw = document.getElementById('prior-lines-switch');
    if (!sw) return;
    var current = 10000;
    if (S.rulesConfig && S.rulesConfig.prior_lines) { current = Number(S.rulesConfig.prior_lines); }
    if (current !== 10000 && current !== 50000 && current !== 100000) { current = 10000; }
    var btns = sw.querySelectorAll('.prior-btn');
    for (var i = 0; i < btns.length; i++) {
        var v = Number(btns[i].getAttribute('data-prior-lines'));
        if (v === current) { btns[i].classList.add('active'); } else { btns[i].classList.remove('active'); }
        btns[i].disabled = false;
    }
}
function savePriorLinesLimit(value) {
    var config = S.rulesConfig;
    if (!config) {
        rulesSetStatus('Конфигурация ещё не загружена - лимит архива не сохранён.', 'err');
        return;
    }
    var btns = document.querySelectorAll('#prior-lines-switch .prior-btn');
    for (var i = 0; i < btns.length; i++) { btns[i].disabled = true; }
    rulesSetStatus('Сохраняю лимит архива (' + value + ' строк)...', '');
    config.prior_lines = value;
    fetch('/api/rules-config', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify(config)
    })
    .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
    .then(function (data) {
        if (data && data.ok) {
            S.rulesDirty = false;
            rulesSetStatus('Лимит архива сохранён (' + value + ' строк), перезагружаю страницу...', 'ok');
            window.setTimeout(function () { window.location.reload(); }, 500);
        } else {
            throw new Error(data && data.error ? data.error : 'Ошибка сохранения');
        }
    })
    .catch(function (err) {
        renderPriorLinesSwitch();
        rulesSetStatus('Ошибка сохранения лимита архива: ' + err.message, 'err');
    });
}
var priorLinesSwitchEl = document.getElementById('prior-lines-switch');
if (priorLinesSwitchEl) {
    priorLinesSwitchEl.addEventListener('click', function (e) {
        if (!e.target || !e.target.classList || !e.target.classList.contains('prior-btn')) return;
        if (e.target.disabled) return;
        if (e.target.classList.contains('active')) return;
        savePriorLinesLimit(Number(e.target.getAttribute('data-prior-lines')));
    });
}

// TWAI-CHAT-RULES1: DOM элементы панели правил.
// Объявления должны идти ДО привязки обработчиков: из-за поднятия var
// до этой строки переменные равны undefined и if (...) не срабатывал.
var rulesStatus = document.getElementById('rules-status');
var rulesDirAddBtn = document.getElementById('rules-dir-add');

// TWAI-CHAT-RULES1: привязка обработчиков кнопок панели правил.
if (rulesDirAddBtn) rulesDirAddBtn.addEventListener('click', rulesDirAdd);
// TWAI-CHAT-BINCLEAR2 (шаг S3): "Очистить корзину" = полный сброс сессии
// (recycle + все прогоны runs\* + bridge\* + prior-лог + ledger/manifest) с
// СОХРАНЕНИЕМ настроек (правила, root/entry_point, модели). Активный прогон
// останавливается через сервер (при отказе - подтверждение force).
// TWAI-CHAT-BINCLEAR3 (шаг S3.1): сервер вызывается ТОЛЬКО после явного
// подтверждения - кнопка удаляет не только recycle, но и ВСЕ прошлые сессии.
var rulesBinClearBtn = document.getElementById('rules-bin-clear');
if (rulesBinClearBtn) rulesBinClearBtn.addEventListener('click', function () {
    if (rulesBinClearBtn.disabled) return;
    var binClearConfirmed = window.confirm('Вы действительно хотите удалить все предыдущие сессии?\n\n' +
        'После подтверждения каскад будет жёстко остановлен и АВТОМАТИЧЕСКИ перезапущен (llama-server + runner). Чат-сервер остаётся живым. История будет очищена, настройки сохранены.\n\n' +
        'БУДУТ УДАЛЕНЫ БЕЗВОЗВРАТНО:\n' +
        '- корзина recycle (всё, что перемещено крестиками x в чате);\n' +
        '- ВСЕ папки прогонов runs: логи, телеметрия, транскрипты, response.md, расследования;\n' +
        '- дерево bridge: логи сессий; живая телеметрия (bridge/telemetry) сохраняется.\n\n' +
        'Prior-лог переписки будет заархивирован в tmp\\teamworkai\\archive (не удаляется).\n' +
        'Сохранятся: настройки правил, модели, .clinerules, memory-bank.');
    if (!binClearConfirmed) {
        rulesSetStatus('Очистка отменена: ничего не удалено.', '');
        return;
    }
    rulesBinClearBtn.disabled = true;
    rulesSetStatus('Очистка корзины: жёсткая остановка каскада + сброс истории...', '');
    // TWAI-BINKILL-HARD1: после подтверждения - ОДИН POST с hardKill=true.
    // Сервер жёстко taskkill'ит llama-server.exe + TeamWorkAI.ps1 runner
    // (по образцу TeamWorkAI_stop.bat), НЕ трогая chat-сервер (self), затем
    // чистит recycle/runs/bridge и возвращает OK. Мягкий stop+wait удалён -
    // он не останавливал зависший раннер и плодил бесконечные "нажмите ещё раз".
    fetch('/api/clear-bin', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify({ hardKill: true })
    }).then(function (r) {
        return r.json().then(function (b) { return { status: r.status, body: b }; });
    }).then(function (res) {
        if (!res.body || !res.body.ok) throw new Error((res.body && res.body.error) || ('HTTP ' + res.status));
        if (res.body.cascadeStopped) {
            if (res.body.restarted) {
                // TWAI-BINKILL-RESTART1: сервер сам поднял llama-server + runner.
                // Chat (self) жив на 8090. Ждём ~12 сек чтобы llama-server успел
                // загрузить модели на 8080, затем перезагружаем вкладку - к этому
                // моменту runner уже создал новый RunDir и chat его обнаружил.
                rulesSetStatus('Корзина очищена. Каскад автоматически перезапускается (llama-server + runner). Перезагружаю вкладку через 12 сек...', 'ok');
                setTimeout(function () { window.location.reload(); }, 12000);
            } else {
                // Сервер не смог spawn'нуть каскад (нет llama-server.exe или
                // TeamWorkAI.ps1). Показываем инструкцию для ручного запуска.
                rulesSetStatus('Корзина очищена. Каскад остановлен. Авто-рестарт не удался - запустите TeamWorkAI_start.bat вручную, затем обновите вкладку.', 'err');
                rulesBinClearBtn.disabled = false;
            }
        } else {
            rulesSetStatus('Очищено: корзина, все прогоны, prior-лог, реестры (настройки и живая телеметрия сохранены). Обновляю чат...', 'ok');
            window.location.reload();
        }
    }).catch(function (err) {
        rulesBinClearBtn.disabled = false;
        rulesSetStatus('Ошибка очистки: ' + err.message, 'err');
    });
});

// TWAI-CHAT-SESSIONRELOAD1: если POST-запрос вернул 403 "token", значит сервер
// чата был перезапущен, а вкладка осталась со старым токеном сессии (GET-опрос
// токен не проверяет, поэтому вкладка выглядит живой). Показываем уведомление
// и один раз перезагружаем вкладку - она получит свежий токен из новой страницы.
(function () {
    if (window.__twaiSessionReloadInstalled) return;
    window.__twaiSessionReloadInstalled = true;
    var origFetch = window.fetch ? window.fetch.bind(window) : null;
    if (!origFetch) return;
    window.fetch = function () {
        return origFetch.apply(null, arguments).then(function (r) {
            try {
                if (r && r.status === 403 && r.headers && r.headers.get &&
                    (r.headers.get('content-type') || '').indexOf('json') !== -1) {
                    r.clone().json().then(function (d) {
                        if (d && d.error === 'token') showSessionStaleBanner();
                    }).catch(function () { });
                }
            } catch (e) { }
            return r;
        });
    };
    function showSessionStaleBanner() {
        if (window.__twaiSessionReloadPending) return;
        window.__twaiSessionReloadPending = true;
        var b = document.createElement('div');
        b.style.cssText = 'position:fixed;top:0;left:0;right:0;z-index:9999;background:#b45309;color:#fff;font:13px/1.4 sans-serif;padding:8px 14px;text-align:center;';
        b.textContent = 'Сессия чата устарела (сервер был перезапущен). Обновляем страницу...';
        if (document.body) document.body.appendChild(b);
        setTimeout(function () { location.reload(); }, 2000);
    }
})();

function rulesSetStatus(text, kind) {
    if (!rulesStatus) return;
    rulesStatus.textContent = text;
    rulesStatus.className = 'rules-status ' + (kind || '');
}

function rulesDirIndexFromId(id) {
    // Покрывает все суффиксы: rules-dir-N, rules-dir-path-N, rules-dir-remove-N,
    // rules-dir-files-N (иначе di = -1 и Enter/ввод/удаление молча не работали).
    var m = String(id).match(/rules-dir-(?:path-|remove-|files-)?(\d+)$/);
    return m ? parseInt(m[1], 10) : -1;
}

function rulesFileModeCss(mode) {
    switch (mode) {
        case 'forced': return 'rules-file-mode forced';
        case 'dynamic': return 'rules-file-mode dynamic';
        case 'disabled': return 'rules-file-mode disabled';
        default: return 'rules-file-mode dynamic';
    }
}

// TWAI-CHAT-RULES3: создаёт DOM-блок директории, если он ещё не построен
// (нужно при добавлении директории кнопкой "Добавить директорию").
function ensureRulesDirBlock(di) {
    if (document.getElementById('rules-dir-' + di)) return;
    var addBtn = document.getElementById('rules-dir-add');
    var content = document.getElementById('rulesbar-content');
    if (!addBtn || !content) return;
    var dirEl = document.createElement('div');
    dirEl.className = 'rules-dir';
    dirEl.id = 'rules-dir-' + di;
    var label = document.createElement('div');
    label.className = 'rules-dir-label';
    var cap = document.createElement('span');
    cap.textContent = 'Директория правил:';
    var path = document.createElement('input');
    path.id = 'rules-dir-path-' + di;
    path.type = 'text';
    path.className = 'rules-dir-input';
    path.value = '';
    path.placeholder = 'путь к папке с .md правилами';
    var remove = document.createElement('button');
    remove.id = 'rules-dir-remove-' + di;
    remove.className = 'rules-dir-btn';
    remove.style.display = 'none';
    remove.textContent = 'Удалить';
    label.appendChild(cap);
    label.appendChild(path);
    label.appendChild(remove);
    var files = document.createElement('div');
    files.id = 'rules-dir-files-' + di;
    dirEl.appendChild(label);
    dirEl.appendChild(files);
    // TWAI-CHAT-RULESACTIONS1: кнопка "+ Добавить директорию" лежит внутри
    // обёртки .rules-actions (рядом с "Очистить корзину"), поэтому блок
    // директории вставляем перед САМОЙ ОБЁРТКОЙ, иначе insertBefore падает
    // с "not a child of this node" и конфиг правил не загружается.
    var refNode = (addBtn.parentNode && addBtn.parentNode !== content && addBtn.parentNode.parentNode === content) ? addBtn.parentNode : addBtn;
    content.insertBefore(dirEl, refNode);
}
function renderRulesBar() {
    var config = S.rulesConfig;
    if (!config || !Array.isArray(config.directories)) return;
    var dirCount = 0;
    for (var di = 0; di < config.directories.length; di++) {
        ensureRulesDirBlock(di);
        var dir = config.directories[di];
        var dirId = 'rules-dir-' + di;
        var dirEl = document.getElementById(dirId);
        var filesEl = document.getElementById('rules-dir-files-' + di);
        var pathEl = document.getElementById('rules-dir-path-' + di);
        var removeEl = document.getElementById('rules-dir-remove-' + di);
        if (!dirEl || !filesEl || !pathEl) continue;
        dirCount++;
        pathEl.value = dir.path || '';
        // Op. 8 плана: удаление разрешено для любой директории, включая последнюю.
        if (removeEl) removeEl.style.display = 'inline-block';
        pathEl.removeEventListener('input', rulesPathInput);
        pathEl.addEventListener('input', rulesPathInput);
        pathEl.removeEventListener('keydown', rulesPathKeydown);
        pathEl.addEventListener('keydown', rulesPathKeydown);
        if (removeEl) {
            removeEl.removeEventListener('click', rulesDirRemove);
            removeEl.addEventListener('click', rulesDirRemove);
        }
        while (filesEl.firstChild) filesEl.removeChild(filesEl.firstChild);
        var files = Array.isArray(dir.files) ? dir.files : [];
        for (var fi = 0; fi < files.length; fi++) {
            var f = files[fi];
            var row = document.createElement('div');
            row.className = 'rules-file';
            row.id = 'rules-file-' + di + '-' + fi;
            var nameSpan = document.createElement('span');
            nameSpan.className = 'rules-file-name';
            nameSpan.textContent = f.name || '';
            var modeBtn = document.createElement('span');
            modeBtn.className = rulesFileModeCss(f.mode) + ' selected';
            modeBtn.textContent = f.mode === 'forced' ? 'Принудительно' : (f.mode === 'dynamic' ? 'Динамически' : 'Не загружать');
            modeBtn.addEventListener('click', (function (dIdx, fIdx) {
                return function () { rulesToggleMode(dIdx, fIdx); };
            })(di, fi));
            row.appendChild(nameSpan);
            row.appendChild(modeBtn);
            filesEl.appendChild(row);
        }
    }
    // TWAI-CHAT-RULES3: убираем блоки директорий, оставшиеся после удаления.
    var si = config.directories.length;
    for (;;) {
        var staleEl = document.getElementById('rules-dir-' + si);
        if (!staleEl || !staleEl.parentNode) break;
        staleEl.parentNode.removeChild(staleEl);
        si++;
    }
    // Op. 8 плана: пустое состояние, когда директорий не осталось.
    var rulesContent = document.getElementById('rulesbar-content');
    var emptyEl = document.getElementById('rules-dir-empty');
    if (config.directories.length === 0) {
        if (!emptyEl && rulesContent && rulesDirAddBtn) {
            emptyEl = document.createElement('div');
            emptyEl.id = 'rules-dir-empty';
            emptyEl.className = 'rules-dir-empty';
            emptyEl.textContent = 'Директории не добавлены. Создайте папку с правилами (.md) и добавьте её кнопкой ниже - модель сможет выполнять выбранные вами правила.';
            // TWAI-CHAT-RULESACTIONS1: вставляем перед обёрткой .rules-actions.
            var refEmpty = (rulesDirAddBtn.parentNode && rulesDirAddBtn.parentNode !== rulesContent && rulesDirAddBtn.parentNode.parentNode === rulesContent) ? rulesDirAddBtn.parentNode : rulesDirAddBtn;
            rulesContent.insertBefore(emptyEl, refEmpty);
        }
    } else if (emptyEl && emptyEl.parentNode) {
        emptyEl.parentNode.removeChild(emptyEl);
    }
    S.rulesDirCount = dirCount;
}

function rulesToggleMode(di, fi) {
    var config = S.rulesConfig;
    if (!config || !Array.isArray(config.directories)) return;
    var dir = config.directories[di];
    var files = Array.isArray(dir.files) ? dir.files : [];
    var f = files[fi];
    if (!f) return;
    var modes = ['forced', 'dynamic', 'disabled'];
    var idx = modes.indexOf(f.mode);
    var next = modes[(idx + 1) % modes.length];
    f.mode = next;
    S.rulesDirty = true;
    renderRulesBar();
    saveRulesConfig();  // TWAI-CHAT-AUTOSAVE1: авто-сохранение при переключении режима
}

function rulesPathInput() {
    var id = this.id;
    var di = rulesDirIndexFromId(id);
    var config = S.rulesConfig;
    if (!config || !Array.isArray(config.directories)) return;
    var dir = config.directories[di];
    if (dir) { dir.path = this.value.trim(); S.rulesDirty = true; }
}
// TWAI-CHAT-RULES4: Enter в поле пути директории запускает сканирование .md файлов.
function rulesPathKeydown(e) {
    if (e.key !== 'Enter') return;
    e.preventDefault();
    var di = rulesDirIndexFromId(this.id);
    if (di >= 0) rulesDirScan(di);
}

// TWAI-CHAT-RULES4: сканирует каталог правил (.md верхнего уровня) через /api/rules-scan.
// Сохранённые режимы приоритетны; для новых файлов сервер ставит dynamic.
function rulesDirScan(di) {
    var config = S.rulesConfig;
    if (!config || !Array.isArray(config.directories)) return;
    var dir = config.directories[di];
    if (!dir) return;
    var pathEl = document.getElementById('rules-dir-path-' + di);
    if (pathEl) dir.path = pathEl.value.trim();
    if (!dir.path) {
        rulesSetStatus('Укажите путь к каталогу с .md правилами.', 'err');
        return;
    }
    rulesSetStatus('Сканирование: ' + dir.path + ' ...', '');
    fetch('/api/rules-scan?path=' + encodeURIComponent(dir.path), { method: 'GET', cache: 'no-store' })
    .then(function (r) {
        return r.json().then(function (data) { return { status: r.status, data: data }; });
    })
    .then(function (res) {
        var data = res.data;
        if (res.status === 200 && data && data.ok) {
            dir.files = Array.isArray(data.files) ? data.files : [];
            S.rulesDirty = true;
            renderRulesBar();
            rulesSetStatus('Найдено .md файлов: ' + dir.files.length + ' (' + dir.path + ')', 'ok');
            saveRulesConfig();  // TWAI-CHAT-AUTOSAVE1: сохраняем отсканированные файлы и режимы сразу
        } else {
            throw new Error(data && data.error ? data.error : ('HTTP ' + res.status));
        }
    })
    .catch(function (err) {
        rulesSetStatus('Ошибка сканирования: ' + err.message, 'err');
    });
}

function rulesDirRemove() {
    var id = this.id;
    var di = rulesDirIndexFromId(id);
    if (di < 0) return;
    var config = S.rulesConfig;
    if (!config || !Array.isArray(config.directories)) return;
    if (di >= config.directories.length) return;
    var removed = config.directories.splice(di, 1)[0];
    // Op. 8 плана: запоминаем удалённую директорию, чтобы её файлы остались
    // скрытыми (verdict hidden) до явного повторного добавления пути.
    if (removed && removed.path && String(removed.path).trim()) {
        if (!Array.isArray(config.removedDirectories)) config.removedDirectories = [];
        var norm = String(removed.path).trim().replace(/[\\/]+$/, '');
        if (config.removedDirectories.indexOf(norm) === -1) config.removedDirectories.push(norm);
    }
    S.rulesDirty = true;
    renderRulesBar();
    saveRulesConfig();  // TWAI-CHAT-AUTOSAVE1: авто-сохранение при удалении директории
    rulesSetStatus('Директория удалена из списка правил.', '');
}

function rulesDirAdd() {
    var config = S.rulesConfig;
    if (!config || !Array.isArray(config.directories)) return;
    var newDir = { name: '', path: '', files: [] };
    config.directories.push(newDir);
    S.rulesDirty = true;
    renderRulesBar();
    saveRulesConfig();  // TWAI-CHAT-AUTOSAVE1: авто-сохранение при добавлении директории
    var newPathEl = document.getElementById('rules-dir-path-' + (config.directories.length - 1));
    if (newPathEl) newPathEl.focus();
}

function saveRulesConfig() {
    var config = S.rulesConfig;
    if (!config) return;
    // TWAI-CHAT-CFG3: сохраняем заодно корневую директорию и точку входа из
    // полей Root / EntryPoint вверху окна. Раннер читает их из
    // chat_rules_config.json при каждом ожидании задачи и берёт ПРИОРИТЕТНЕЕ
    // хардкода $Root / $EntryPoint в TeamWorkAI.ps1. Пустые поля сохраняются
    // пустыми и ничего не переопределяют.
    config.root = cfgRoot.value.trim();
    config.entry_point = cfgEntry.value.trim();
    for (var di = 0; di < config.directories.length; di++) {
        var pathEl = document.getElementById('rules-dir-path-' + di);
        if (pathEl) config.directories[di].path = pathEl.value.trim();
    }
    // Op. 8 плана: повторно добавленная директория возвращается в работу -
    // убираем её путь из removedDirectories.
    if (Array.isArray(config.removedDirectories) && config.removedDirectories.length > 0) {
        var stillRemoved = [];
        for (var ri = 0; ri < config.removedDirectories.length; ri++) {
            var rPath = String(config.removedDirectories[ri]).trim().replace(/[\\/]+$/, '');
            var reAdded = false;
            for (var dj = 0; dj < config.directories.length; dj++) {
                var dNorm = String(config.directories[dj].path || '').trim().replace(/[\\/]+$/, '');
                if (dNorm && dNorm.toLowerCase() === rPath.toLowerCase()) { reAdded = true; break; }
            }
            if (!reAdded && rPath) stillRemoved.push(config.removedDirectories[ri]);
        }
        config.removedDirectories = stillRemoved;
    }
    fetch('/api/rules-config', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify(config)
    })
    .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
    .then(function (data) {
        if (data && data.ok) {
            S.rulesDirty = false;
            rulesSetStatus('Конфигурация правил сохранена: ' + (data.path || ''), 'ok');
        } else {
            throw new Error(data && data.error ? data.error : 'Ошибка сохранения');
        }
    })
    .catch(function (err) {
        rulesSetStatus('Ошибка: ' + err.message, 'err');
    });
}

function loadRulesConfig() {
    fetch('/api/rules-config', { method: 'GET', cache: 'no-store' })
    .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
    .then(function (data) {
        if (data && data.directories) {
            S.rulesConfig = data;
            S.rulesDirty = false;
            renderRulesBar();
            renderPriorLinesSwitch();
            applyCfgSavedValues(S.session);
            if (Array.isArray(data.directories) && data.directories.length === 0) {
                rulesSetStatus('Правила не заданы. Если они нужны модели: создайте папку с файлами правил (.md), нажмите "+ Добавить директорию", укажите путь и включите нужные правила здесь.', '');
            }
            // Op. 9 плана: после загрузки конфига сразу оживляем список файлов с диска.
            rulesRescanAll();
        }
    })
    .catch(function (err) {
        rulesSetStatus('Не удалось загрузить конфиг правил: ' + err.message, 'err');
    });
}

// Op. 9 плана: последовательный /api/rules-scan по всем директориям конфига.
// Список файлов всегда отражает диск: 404/пустая директория -> files = [].
// rulesDirty ставится только если список реально изменился.
function rulesRescanAll() {
    var config = S.rulesConfig;
    if (!config || !Array.isArray(config.directories) || config.directories.length === 0) return;
    var idx = 0;
    var changed = false;
    function next() {
        if (idx >= config.directories.length) {
            if (changed) {
                S.rulesDirty = true;
                renderRulesBar();
                rulesSetStatus('Список файлов правил обновлён по диску.', 'ok');
            }
            return;
        }
        var di = idx++;
        var dir = config.directories[di];
        if (!dir || !String(dir.path || '').trim()) { next(); return; }
        var before = JSON.stringify(Array.isArray(dir.files) ? dir.files : []);
        fetch('/api/rules-scan?path=' + encodeURIComponent(dir.path), { method: 'GET', cache: 'no-store' })
        .then(function (r) { return r.json().then(function (data) { return { status: r.status, data: data }; }); })
        .then(function (res) {
            var files = (res.status === 200 && res.data && res.data.ok && Array.isArray(res.data.files)) ? res.data.files : [];
            if (JSON.stringify(files) !== before) {
                dir.files = files;
                changed = true;
            }
        })
        .catch(function () {
            // 404/недоступная директория -> пустой список (файлы исчезают из панели).
            if (!Array.isArray(dir.files) || dir.files.length !== 0) {
                dir.files = [];
                changed = true;
            }
        })
        .then(function () {
            if (S.rulesConfig && Array.isArray(S.rulesConfig.directories) && S.rulesConfig.directories.length === config.directories.length) {
                renderRulesBar();
            }
            next();
        });
    }
    next();
}

// TWAI-CHAT-SETTINGS1: аккордеон общей панели настроек - сворачивание по клику на шапку чата.
function toggleSettingsBar() {
    var content = document.getElementById('settingsbar-content');
    if (!content) return;
    var collapsed = content.classList.contains('collapsed');
    if (collapsed) {
        content.classList.remove('collapsed');
        content.classList.add('expanded');
        // Op. 9 плана: раскрытие панели настроек обновляет список файлов правил по диску.
        if (!S.rulesDirty) rulesRescanAll();
    } else {
        content.classList.remove('expanded');
        content.classList.add('collapsed');
    }
    // TWAI-CHAT-SETTINGS3: помнить состояние панели (переживает reload после
    // "Очистить корзину" и refreshRequested). По умолчанию - свернута.
    try { sessionStorage.setItem('twai-settingsbar', collapsed ? '1' : '0'); } catch (e) { }
    // TWAI-TOGGLEALL1: развернутая панель настроек = "развернут хоть один элемент".
    updateToggleAllButton();
}

// TWAI-CHAT-CFG4: поля Root / EntryPoint показывают СОХРАНЁННОЕ в
// chat_rules_config.json значение (оно пишется по Enter); prefill сессии -
// только fallback, когда в конфиге пусто. Так после F5 / открытия браузера
// загружается последнее сохранённое состояние настроек.
function applyCfgSavedValues(session) {
    var cfg = S.rulesConfig;
    var savedRoot = cfg ? String(cfg.root || '') : '';
    var savedEntry = cfg ? String(cfg.entry_point || '') : '';
    if (!S.cfgDirty.root) cfgRoot.value = savedRoot || (session ? String(session.root_prefill || '') : '');
    if (!S.cfgDirty.entry) cfgEntry.value = savedEntry || (session ? String(session.entry_point_prefill || '') : '');
}
function updateCfgBar() {
    // TEAMWORKAI-CHAT-TASK4A: поля $Root / $EntryPoint вверху окна.
    // Редактирование разрешено только пока раннер ждёт задачу (task-wait).
    var session = S.session;
    var editable = !!(session && session.mode === 'awaiting_task' && !session.prefill_cached);
    var sessionKey = session ? (String(session.run_id || '') + '|' + String(session.mode || '')) : '';
    if (sessionKey !== S.cfgSessionKey) {
        S.cfgSessionKey = sessionKey;
        applyCfgSavedValues(session);
        if (!editable) { S.cfgDirty.root = false; S.cfgDirty.entry = false; }
    }
    cfgRoot.disabled = !editable;
    cfgEntry.disabled = !editable;
    if (editable) {
        cfgNote.style.display = 'block';
        // TWAI-CHAT-WAITMSG1: упоминание "заполнены из скрипта" убрано - префилл
        // может приходить как из скрипта, так и из сохранённых настроек чата.
        cfgNote.textContent = 'Запуск ждёт задачу: введите запрос внизу и нажмите "Отправить".';
    } else if (session && session.prefill_cached) {
        cfgNote.style.display = 'block';
        cfgNote.textContent = 'Поля показывают последние значения Root / EntryPoint. Редактирование откроется, когда раннер снова будет ждать задачу.';
    } else if (session && session.mode === 'task_received') {
        cfgNote.style.display = 'block';
        cfgNote.textContent = 'Задача получена раннером. Прогон появится в этой ленте автоматически.';
    } else {
        cfgNote.style.display = 'none';
        cfgNote.textContent = '';
    }
}
// TWAI-MODELSELECT1: панель выбора моделей у кнопки "Отправить".
function renderModelBar() {
    var list = document.getElementById('modellist');
    if (!list) return;
    // TWAI-MODELSELECT1-REFRESH: чистим selectedModels от удалённых моделей.
    var models = S.loadedModels || [];
    if (S.selectedModels !== null) {
        var cleaned = [];
        for (var si = 0; si < S.selectedModels.length; si++) {
            if (models.indexOf(S.selectedModels[si]) >= 0) cleaned.push(S.selectedModels[si]);
        }
        if (cleaned.length === 0) {
            // TWAI-MODELSELECT-NONE1: пустой выбор [] - валидное состояние
            // (отправка будет заблокирована). Авто-"Все" нужно только когда
            // ВЫБРАННЫЕ модели исчезли из списка загруженных.
            if (S.selectedModels.length > 0) S.selectedModels = null;
        } else if (cleaned.length !== S.selectedModels.length) {
            S.selectedModels = cleaned;
        }
    }
    while (list.firstChild) list.removeChild(list.firstChild);
    for (var i = 0; i < models.length; i++) {
        var m = models[i];
        var chip = makeElement('label', 'modelchip');
        var cb = document.createElement('input');
        cb.type = 'checkbox';
        cb.value = m;
        cb.checked = (S.selectedModels === null || S.selectedModels.indexOf(m) >= 0);
        cb.addEventListener('change', onModelChipChange);
        chip.appendChild(cb);
        chip.appendChild(makeElement('span', '', m));
        if (cb.checked) chip.classList.add('checked');
        list.appendChild(chip);
    }
    var allCb = document.getElementById('model-all');
    if (allCb) {
        allCb.checked = (S.selectedModels === null);
    }
    // TWAI-MODELBAR-CHECK1/CHECK2: отметка моделей, отсутствующих в TeamWorkAI_models.ini,
    // и строка статуса сверки (заполняется после кнопки "Обновить").
    var stEl = document.getElementById('modelbar-status');
    var chk = S.modelsLoadCheck;
    // TWAI-INPUTHINT1: хинт поля ввода показывается во строке статуса панели Модели,
    // пока поле наведено/в фокусе/в нём печатают; по Enter гасит его hideInputHint().
    if (S.inputHintActive) {
        if (stEl) { stEl.textContent = INPUT_HINT_TEXT; stEl.className = 'modelbar-status hint'; }
    } else if (S.modelSelectNote) {
        // TWAI-MODELSELECT-NONE1: приоритет у предупреждения о пустом выборе моделей.
        if (stEl) { stEl.textContent = S.modelSelectNote; stEl.className = 'modelbar-status err'; }
    } else if (!chk || !chk.checks) {
        if (stEl) { stEl.textContent = ''; stEl.className = 'modelbar-status'; }
    } else {
        var missing = [];
        for (var ci = 0; ci < chk.checks.length; ci++) {
            if (!chk.checks[ci].in_ini) missing.push(chk.checks[ci].model);
        }
        var chipEls = document.querySelectorAll('#modellist .modelchip');
        for (var cj = 0; cj < chipEls.length; cj++) {
            var cbEl = chipEls[cj].querySelector('input');
            if (!cbEl) continue;
            var isMissing = missing.indexOf(cbEl.value) >= 0;
            chipEls[cj].classList.toggle('modelchip-missing', isMissing);
            if (isMissing) chipEls[cj].title = 'Нет активной секции в TeamWorkAI_models.ini';
        }
        if (stEl) {
            var parts = [];
            if (chk.ini_found) {
                parts.push(missing.length ? ('TeamWorkAI_models.ini: нет секций: ' + missing.join(', ')) : ('TeamWorkAI_models.ini: все модели найдены (' + chk.checks.length + '/' + chk.checks.length + ')'));
            } else {
                parts.push('TeamWorkAI_models.ini: файл не найден (' + chk.ini_path + ')');
            }
            if (chk.router_found) {
                parts.push('TeamWorkAI_router.bat: preset ' + (chk.router_preset ? chk.router_preset : 'не указан'));
            } else {
                parts.push('TeamWorkAI_router.bat: файл не найден');
            }
            stEl.textContent = parts.join(' | ');
            stEl.className = 'modelbar-status' + ((missing.length || !chk.ini_found || !chk.router_found) ? ' err' : '');
        }
    }
}
function onModelChipChange() {
    var chips = document.querySelectorAll('#modellist .modelchip input');
    var selected = [];
    for (var i = 0; i < chips.length; i++) {
        if (chips[i].checked) selected.push(chips[i].value);
        chips[i].parentNode.classList.toggle('checked', chips[i].checked);
    }
    var allCb = document.getElementById('model-all');
    // TWAI-MODELSELECT-NONE1: пустой выбор РАЗРЕШЁН - никакой автоподстановки
    // первой модели: при нуле галочек отправка блокируется со статусом наверху.
    allCb.checked = (chips.length > 0 && selected.length === chips.length);
    S.selectedModels = allCb.checked ? null : selected;
    // Смена выбора гасит ранее показанное предупреждение "ни одна модель не выбрана".
    if (S.modelSelectNote) { S.modelSelectNote = ''; renderModelBar(); }
}
document.getElementById('model-all').addEventListener('change', function () {
    var chips = document.querySelectorAll('#modellist .modelchip input');
    var checkAll = this.checked;
    for (var i = 0; i < chips.length; i++) {
        chips[i].checked = checkAll;
        chips[i].parentNode.classList.toggle('checked', checkAll);
    }
    S.selectedModels = checkAll ? null : [];
    // TWAI-MODELSELECT-NONE1: смена выбора гасит предупреждение о пустом выборе.
    if (S.modelSelectNote) { S.modelSelectNote = ''; renderModelBar(); }
});
// TWAI-MODELSELECT1-REFRESH2: кнопка "Обновить" читает актуальный список моделей
// ПРЯМО из TeamWorkAI.ps1 (эндпоинт /api/models). Если во время прогона поменять
// строку $DevModels в TeamWorkAI.ps1 и нажать "Обновить", панель сразу покажет
// актуальный список: удалённые модели исчезнут вместе с галочками, новые появятся.
// Фолбэк при недоступности /api/models - старое поведение (перечитать chat_models.json).
document.getElementById('model-refresh').addEventListener('click', function () {
    this.textContent = '...';
    var self = this;
    // TWAI-PROFILETOGGLE1/3: список запрашивается под выбранный режим DEV/ACT.
    fetch('/api/models?profile=' + encodeURIComponent(S.runProfile), { method: 'GET', cache: 'no-store' })
        .then(function (r) { return r.json(); })
        .then(function (data) {
            // TWAI-MODELBAR-CHECK1/CHECK2: результат сверки с TeamWorkAI_models.ini /
            // TeamWorkAI_router.bat.
            S.modelsLoadCheck = (data && data.load_check) ? data.load_check : null;
            // TWAI-MODELBAR-CHECK3: строка статуса сверки гаснет сама через 8 секунд,
            // а не висит до следующего рендера панели.
            if (S.modelsLoadCheckTimer) { clearTimeout(S.modelsLoadCheckTimer); S.modelsLoadCheckTimer = null; }
            if (data && data.load_check) {
                S.modelsLoadCheckTimer = setTimeout(function () {
                    S.modelsLoadCheckTimer = null;
                    S.modelsLoadCheck = null;
                    renderModelBar();
                }, 8000);
            }
            if (data && data.ok && Array.isArray(data.models) && data.models.length > 0) {
                S.loadedModels = data.models;
                // TWAI-MODELSELECT1-REFRESH2: ручной список приоритетнее, пока
                // раннер не перезапишет chat_models.json новым прогоном.
                S.modelsRefreshed = true;
                renderModelBar();
            } else {
                // Фолбэк: перечитываем chat_models.json через обычный опрос.
                return fetch('/api/poll?offset=' + encodeURIComponent(S.tOffset) +
                        '&uoffset=' + encodeURIComponent(S.uOffset) +
                        '&doffset=' + encodeURIComponent(S.dOffset) +
                        '&poffset=' + encodeURIComponent(S.pOffset), { method: 'GET', cache: 'no-store' })
                    .then(function (r) { return r.json(); })
                    .then(function (pdata) {
                        if (pdata && pdata.loadedModels) { S.loadedModels = pdata.loadedModels; renderModelBar(); }
                    });
            }
        })
        .catch(function () { S.modelsLoadCheck = null; renderModelBar(); })
        .finally(function () { self.textContent = 'Обновить'; });
});
// TWAI-SENDMODE2: переключатель "Текущая"/"Всем" удалён - панель галочек
// "Модели" единственный источник получателей; send_mode всегда 'all'.

// TWAI-PROFILETOGGLE1: переключатель режима следующего прогона DEV/ACT рядом с
// индикатором (#dot) в шапке. Одно нажатие - переключение DEV <-> ACT; Audit
// этим переключателем не задаётся. Выбор сохраняется в localStorage (переживает
// F5) и уходит с каждым сообщением в chat_inbox.jsonl (run_profile); раннер
// применяет его к прогону, который получает первую задачу из чата.
function applyProfileToggle() {
    var btn = document.getElementById('profile-toggle');
    if (!btn) return;
    var isAct = (S.runProfile === 'act');
    btn.classList.toggle('pt-act', isAct);
    btn.classList.toggle('pt-dev', !isAct);
    var lbl = btn.querySelector('.pt-label');
    if (lbl) lbl.textContent = isAct ? 'ACT' : 'DEV';
    btn.title = isAct
        ? 'Режим следующего прогона: Act - каждой модели создаётся точная копия проекта (своя песочница), и она может изменять файлы в любом месте этой копии. Нажмите, чтобы переключить на Development.'
        : 'Режим следующего прогона: Development - модель работает только в директории tmp\\ корня проекта и не изменяет файлы проекта. Нажмите, чтобы переключить на Act.';
}
function setRunProfile(profile) {
    S.runProfile = (profile === 'act') ? 'act' : 'dev';
    applyProfileToggle();
    try { localStorage.setItem('twai.chat.runProfile', S.runProfile); } catch (e) { }
    // Панель моделей перечитывается под выбранный режим ($DevModels / $ActModels).
    var refreshBtn = document.getElementById('model-refresh');
    if (refreshBtn) refreshBtn.click();
    S.sendNote = 'Режим следующего прогона: ' + (S.runProfile === 'act' ? 'ACT' : 'DEV') + '.';
    S.sendNoteUntil = Date.now() + 8000;
    updateHeader();
}
document.getElementById('profile-toggle').addEventListener('click', function () {
    setRunProfile(S.runProfile === 'act' ? 'dev' : 'act');
});
// Восстановление выбора режима после F5. В режиме ACT панель моделей сразу
// перечитывается под $ActModels (дефолтный список из chat_models.json - dev).
(function initRunProfile() {
    var saved = '';
    try { saved = localStorage.getItem('twai.chat.runProfile') || ''; } catch (e) { saved = ''; }
    S.runProfile = (saved === 'act') ? 'act' : 'dev';
    applyProfileToggle();
    if (S.runProfile === 'act') {
        var refreshBtn = document.getElementById('model-refresh');
        if (refreshBtn) refreshBtn.click();
    }
})();

// TWAI-INETTOGGLE1: выключатель "Разрешить интернет" рядом с переключателем
// DEV/ACT. Источник истины - сервер (chat\chat_network_config.json);
// localStorage - только фолбэк до первого ответа /api/internet. При каждом
// переключении сервер чата проверяет сеть и возвращает текст для статусной
// строки шапки: сетевое подключение / фаервол-роутер / выход в интернет.
// Раннер применяет состояние к каждому прогону, полученному из чата.
function applyInternetToggle() {
    var btn = document.getElementById('internet-toggle');
    if (!btn) return;
    var on = (S.allowInternet !== false);
    btn.classList.toggle('inet-on', on);
    btn.classList.toggle('inet-off', !on);
    btn.title = on
        ? 'Разрешить интернет: включено. Нажмите, чтобы запретить (AllowInternet = false со следующего прогона из чата).'
        : 'Разрешить интернет: выключено (AllowInternet = false). Нажмите, чтобы разрешить.';
}
function showInternetStatus(text, ms) {
    S.internetStatus = text;
    S.internetStatusUntil = Date.now() + (ms || 12000);
    S.sendNote = text;
    S.sendNoteUntil = S.internetStatusUntil;
    updateHeader();
}
function setAllowInternet(allow, fromServer) {
    S.allowInternet = !!allow;
    applyInternetToggle();
    try { localStorage.setItem('twai.chat.allowInternet', S.allowInternet ? '1' : '0'); } catch (e) { }
    if (fromServer) return;
    showInternetStatus('Разрешить интернет: проверка сети...', 6000);
    fetch('/api/internet', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify({ allow: S.allowInternet })
    }).then(function (r) { return r.json().then(function (b) { if (!r.ok || !b.ok) throw new Error(b.error || ('HTTP ' + r.status)); return b; }); })
      .then(function (data) {
          S.allowInternet = !!data.allow;
          applyInternetToggle();
          showInternetStatus(data.message || ('Разрешить интернет: ' + (S.allowInternet ? 'включено.' : 'выключено.')), 15000);
      })
      .catch(function (err) {
          showInternetStatus('Разрешить интернет: не удалось сохранить настройку - ' + (err && err.message ? err.message : 'ошибка сервера') + '. Проверка сети не выполнена.', 15000);
      });
}
document.getElementById('internet-toggle').addEventListener('click', function () {
    setAllowInternet(S.allowInternet === false, false);
});
// Восстановление состояния после F5: источник истины - сервер
// (chat\chat_network_config.json); localStorage - фолбэк, пока сервер молчит.
(function initInternetToggle() {
    S.allowInternet = true;
    try { S.allowInternet = (localStorage.getItem('twai.chat.allowInternet') !== '0'); } catch (e) { }
    applyInternetToggle();
    fetch('/api/internet', { cache: 'no-store' })
        .then(function (r) { return r.json(); })
        .then(function (data) {
            if (!data || !data.ok) return;
            S.allowInternet = !!data.allow;
            applyInternetToggle();
            try { localStorage.setItem('twai.chat.allowInternet', S.allowInternet ? '1' : '0'); } catch (e) { }
            if (data.message) showInternetStatus(data.message, 8000);
        })
        .catch(function () { });
})();

function sendMessage() {
    var text = input.value.trim();
    if (!text || !S.found || sendButton.disabled) return;
    // TWAI-CHAT-WSPACE1 (S4.4): отправка в завершённый прогон заблокирована
    // с явным статусом (вместо молчаливой потери в orphan-inbox).
    if (S.runFinished) {
        document.getElementById('hint').style.display = 'block';
        document.getElementById('hint').textContent = 'Прогон завершён - сообщение не будет доставлено. Начните новый прогон (TeamWorkAI.bat) и дождитесь новой сессии ожидания задачи.';
        return;
    }
    if (text.length > 20000) {
        document.getElementById('hint').style.display = 'block';
        document.getElementById('hint').textContent = 'Сообщение превышает лимит 20 000 символов.';
        return;
    }
    // TWAI-MODELSELECT-NONE1: ни одна модель не выбрана - сообщение НЕ уходит.
    // Статус показывается в статусной строке панели Модели; текст остаётся в поле ввода.
    if (S.selectedModels !== null && S.selectedModels.length === 0) {
        S.modelSelectNote = 'Ни одна модель не выбрана - сообщение не доставлено.';
        renderModelBar();
        return;
    }

    // TWAI-SENDMODE2: цель для optimistic-облачка и футера - всегда по галочкам:
    // "Все" -> 'ALL'; подмножество -> 'model1,model2'.
    var sendTargets = (S.selectedModels === null) ? 'ALL' : S.selectedModels.join(',');
    sendButton.disabled = true;
    sendButton.textContent = 'Запись...';
    fetch('/api/user', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify({ text: text, root: cfgRoot.value.trim(), entry_point: cfgEntry.value.trim(), models: S.selectedModels, send_mode: S.sendMode, run_profile: S.runProfile, deliver: (S.recentActivity && !S.runFinished) ? 'now' : 'queue' })
    }).then(function (r) { return r.json().then(function (b) { if (!r.ok || !b.ok) throw new Error(b.error || ('HTTP ' + r.status)); return b; }); })
      .then(function (data) {
        addOptimisticUser(data.messageId, text, sendTargets);
        var shortRun = (data.runId || '').slice(-14);
        var targetGroup = S.userGroupById[data.messageId];
        if (data.status === 'interrupt_requested') {
            // TWAI-CHAT-CONTROL1: раннер прервёт генерацию и доставит сообщение сейчас.
            if (targetGroup) {
                targetGroup.status = 'прерывание и немедленная доставка; модель продолжит с учётом сообщения';
                setGroupNode(targetGroup);
            }
            S.sendNote = 'Генерация прервана: сообщение доставляется в контекст модели немедленно.';
        } else {
            if (targetGroup && shortRun) {
                targetGroup.status = 'в очереди (' + shortRun + '); ожидает передачи модели';
                setGroupNode(targetGroup);
            }
            S.sendNote = 'Сообщение записано в очередь' + (shortRun ? ' (сессия ...' + shortRun + ')' : '') + '; раннер заберёт его автоматически.';
        }
        if (data.inbox && window.console && console.log) { console.log('[CHAT] USER -> ' + data.inbox); }
        S.sendNoteUntil = Date.now() + 8000;
        input.value = ''; input.style.height = 'auto';
        updateHeader();
      })
      .catch(function (err) {
        document.getElementById('hint').style.display = 'block';
        document.getElementById('hint').textContent = 'Не удалось записать сообщение: ' + err.message;
      })
      .finally(function () {
        sendButton.disabled = !S.found;
        sendButton.textContent = 'Отправить';
      });
}
sendButton.addEventListener('click', sendMessage);

// TWAI-CHAT-CONTROL1: остановка размышления модели. Раннер прерывает генерацию,
// модель завершается со статусом stopped_by_user, диспетчер поднимает следующую.
var stopButton = document.getElementById('stopbtn');
stopButton.addEventListener('click', function () {
    if (stopButton.disabled) return;
    stopButton.disabled = true;
    stopButton.textContent = 'Стоп...';
    fetch('/api/control', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify({ action: 'stop', scope: (document.getElementById('stopall').checked ? 'all' : 'current') })
    }).then(function (r) { return r.json().then(function (b) { if (!r.ok || !b.ok) throw new Error(b.error || ('HTTP ' + r.status)); return b; }); })
      .then(function () {
        S.sendNote = 'Стоп отправлен: размышление модели будет прервано, диспетчер поднимет следующую модель.';
        S.sendNoteUntil = Date.now() + 8000;
        updateHeader();
      })
      .catch(function (err) {
        var hint = document.getElementById('hint');
        hint.style.display = 'block';
        hint.textContent = 'Не удалось отправить команду останова: ' + err.message;
      })
      .finally(function () {
        stopButton.textContent = 'Стоп';
      });
});
// TWAI-INPUTHINT1: подсказка футера (бывший .footer-note) показывается во строке
// статуса #modelbar-status, пока поле ввода наведено, в фокусе или в нём печатают.
// По Enter гаснет; при уходе фокуса/уходе мыши возвращает прежний статус сверки.
var INPUT_HINT_TEXT = 'Сообщения USER пишутся в user_chat.txt и chat_inbox.jsonl. Получатели - галочки в панели \u00ABМодели\u00BB (без галочек - доставки нет; неактивная модель получит общее сообщение прогона и адресованные ей при старте). \u00ABОтправить\u00BB во время генерации прерывает модель и доставляет сообщение немедленно; чекбокс \u00ABВсе\u00BB над \u00ABСтоп\u00BB останавливает весь прогон.';
function showInputHint() {
    if (S.inputHintActive) return;
    S.inputHintActive = true;
    renderModelBar();
}
function hideInputHint() {
    if (!S.inputHintActive) return;
    S.inputHintActive = false;
    renderModelBar();
}
input.addEventListener('focus', showInputHint);
input.addEventListener('mouseenter', showInputHint);
input.addEventListener('mouseleave', function () {
    // Фокус в поле = текст ещё набирают без мыши - подсказку не гасим.
    if (document.activeElement !== input) hideInputHint();
});
input.addEventListener('blur', hideInputHint);
input.addEventListener('keydown', function (e) {
    if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); hideInputHint(); sendMessage(); }
});
input.addEventListener('input', function () {
    input.style.height = 'auto';
    input.style.height = Math.min(input.scrollHeight, 150) + 'px';
    showInputHint();
});

// ====================== TWAI-CHAT-TELEMETRY1 ======================
// Вкладки телеметрии под шапкой: живой вывод бат-файлов внутри чата.
// "Llama сервер" - снимки router llama-server (/props, /metrics, процессы);
// "Диспетчер" - отфильтрованные строки диспетчера (раунды, модели, токены);
// "Console Live" - общий консольный лог чата и раннера (console_live.log).
// Опрос раз в 2 секунды, только пока панель открыта.
var TEL = {
    open: '',
    cursors: { router: 0, dispatcher: 0, console: 0 },
    busy: false
};
var telNodes = null;
function telEls() {
    if (telNodes) return telNodes;
    telNodes = {
        headzone: document.getElementById('headzone'),
        panel: document.getElementById('tel-panel'),
        title: document.getElementById('tel-panel-title'),
        log: document.getElementById('tel-log'),
        grid: document.getElementById('tel-router-grid'),
        tabs: {
            settings: document.getElementById('tel-tab-settings'),
            router: document.getElementById('tel-tab-router'),
            dispatcher: document.getElementById('tel-tab-dispatcher'),
            console: document.getElementById('tel-tab-console')
        }
    };
    return telNodes;
}
function telEsc(s) {
    return String(s == null ? '' : s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}
function telSetTabActive() {
    var els = telEls();
    var active = TEL.open || 'settings';
    for (var t in els.tabs) {
        if (!els.tabs[t]) continue;
        if (t === active) els.tabs[t].classList.add('active');
        else els.tabs[t].classList.remove('active');
    }
}
function telCollapseSettings() {
    // TWAI-CHAT-TELEMETRY1: открытие вкладки телеметрии сворачивает панель
    // настроек - одновременно видно только одно окно (баг: настройки не
    // закрывались при переходе на вкладки Llama/Диспетчер/Console Live).
    var content = document.getElementById('settingsbar-content');
    if (content && content.classList.contains('expanded')) {
        content.classList.remove('expanded');
        content.classList.add('collapsed');
        try { sessionStorage.setItem('twai-settingsbar', '0'); } catch (e) { }
        if (typeof updateToggleAllButton === 'function') updateToggleAllButton();
    }
}
function telNearBottom(el) {
    return (el.scrollHeight - el.scrollTop - el.clientHeight) < 48;
}
function telAppendLines(lines) {
    // Общий путь добавления строк лога (textContent - без HTML-инъекций).
    var els = telEls();
    var fresh = lines || [];
    if (fresh.length === 0) return;
    var stick = telNearBottom(els.log);
    var frag = document.createDocumentFragment();
    for (var i = 0; i < fresh.length; i++) {
        var div = document.createElement('div');
        div.textContent = fresh[i];
        frag.appendChild(div);
    }
    els.log.appendChild(frag);
    var cap = (TEL.open === 'console') ? 1500 : 800;
    while (els.log.childNodes.length > cap) els.log.removeChild(els.log.firstChild);
    if (stick) els.log.scrollTop = els.log.scrollHeight;
}

function telRenderRouterGrid(snap) {
    var els = telEls();
    if (!snap) { els.grid.classList.remove('tel-has'); els.grid.innerHTML = ''; return; }
    els.grid.classList.add('tel-has');
    var rows = [];
    function row(k, v) { rows.push('<div class="tel-k">' + k + '</div><div class="tel-v">' + v + '</div>'); }
    row('URL', telEsc(snap.url || ''));
    if (snap.ok) row('Статус', 'доступен');
    else row('Статус', 'недоступен' + (snap.error ? (': ' + telEsc(snap.error)) : ''));
    var procParts = [];
    if (snap.proc_count > 0) {
        procParts.push('процессов: ' + snap.proc_count);
        if (snap.proc_ram_mb != null) procParts.push('RAM ' + snap.proc_ram_mb + ' МБ');
        if (snap.proc_cpu != null) procParts.push('CPU ' + snap.proc_cpu + '%');
        if (snap.proc_uptime_min != null) procParts.push('запущен ' + snap.proc_uptime_min + ' мин назад');
    } else {
        procParts.push('процессы llama-server не найдены');
    }
    row('Процессы', telEsc(procParts.join(' | ')));
    if (snap.prompt_total != null) {
        var pRow = snap.prompt_total + ' т' + (snap.prompt_tps != null ? (' | ' + snap.prompt_tps + ' т/с') : '');
        row('Промпт', pRow);
        var gRow = (snap.predicted_total != null ? (snap.predicted_total + ' т') : '-') + (snap.predicted_tps != null ? (' | ' + snap.predicted_tps + ' т/с') : '');
        row('Генерация', gRow);
    } else if (!snap.metrics_ok) {
        row('Токены', 'счётчики недоступны: router mode - появятся после загрузки модели; проверьте --metrics и --api-key в TeamWorkAI_router.bat.');
    }
    if (snap.model_note) row('Модель', telEsc(snap.model_note));
    if (snap.slots_note) row('Слоты', telEsc(snap.slots_note));
    row('Снимок', telEsc(snap.ts_utc || ''));
    els.grid.innerHTML = rows.join('');
}
function telSetTitle() {
    var els = telEls();
    if (TEL.open === 'router') els.title.textContent = 'Llama сервер - живая телеметрия (router llama-server)';
    else if (TEL.open === 'dispatcher') els.title.textContent = 'Диспетчер - раунды и модели прогона';
    else if (TEL.open === 'console') els.title.textContent = 'Console Live - console_live.log (чат-сервер + раннер)';
    else els.title.textContent = '';
}

function telClearLog() {
    var els = telEls();
    els.log.textContent = '';
    els.log.scrollTop = 0;
    els.grid.classList.remove('tel-has');
    els.grid.innerHTML = '';
}
function telPoll() {
    if (!TEL.open || TEL.busy) return;
    TEL.busy = true;
    var src = TEL.open;
    fetch('/api/telemetry?src=' + encodeURIComponent(src) + '&cursor=' + encodeURIComponent(TEL.cursors[src]), { method: 'GET', cache: 'no-store' })
        .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
        .then(function (data) {
            if (!data || data.error) throw new Error(data && data.error ? data.error : 'bad response');
            if (data.reset) {
                TEL.cursors[src] = 0;
                if (src === 'console' || src === 'dispatcher') telClearLog();
                return;
            }
            TEL.cursors[src] = Number(data.cursor) || 0;
            if (src === 'router') telRenderRouterGrid(data.snapshot);
            telAppendLines(data.lines || []);
        })
        .catch(function (err) {
            if (TEL.open === src && telEls().log.childNodes.length === 0) {
                var div = document.createElement('div');
                div.textContent = '[телеметрия] источник недоступен: ' + err.message;
                telEls().log.appendChild(div);
            }
        })
        .finally(function () { TEL.busy = false; });
}
function telOpen(src) {
    var els = telEls();
    if (TEL.open === src) { telClosePanel(); return; }
    TEL.open = src;
    TEL.cursors[src] = 0;
    els.panel.classList.remove('tel-hidden');
    telCollapseSettings();
    telClearLog();
    telSetTitle();
    if (els.headzone) els.headzone.classList.add('tel-tabs-pinned');
    telSetTabActive();
    telPoll();
}
function telClosePanel() {
    var els = telEls();
    TEL.open = '';
    els.panel.classList.add('tel-hidden');
    if (els.headzone) els.headzone.classList.remove('tel-tabs-pinned');
    telSetTabActive();
}

// TWAI-TABCLOSE1: 5-я вкладка "Закрыть" - полный стоп каскада.
// Двойной клик: первый взводит (красный минус, 10 сек автоснятия),
// второй исполняет POST /api/shutdown (стоп каскада + окно браузера).
var telCloseArmed = false;
var telCloseTimer = null;
function telCloseDisarm() {
    telCloseArmed = false;
    if (telCloseTimer) { window.clearTimeout(telCloseTimer); telCloseTimer = null; }
    var btn = document.getElementById('tel-tab-close');
    var sign = document.getElementById('tel-close-sign');
    if (btn) btn.classList.remove('armed');
    if (sign) sign.textContent = '';
}
function telCloseArm() {
    telCloseArmed = true;
    var btn = document.getElementById('tel-tab-close');
    var sign = document.getElementById('tel-close-sign');
    if (btn) btn.classList.add('armed');
    if (sign) sign.textContent = ' -';
    if (telCloseTimer) window.clearTimeout(telCloseTimer);
    telCloseTimer = window.setTimeout(telCloseDisarm, 10000);
}
function telCloseShutdown() {
    var sign = document.getElementById('tel-close-sign');
    if (sign) sign.textContent = ' x';
    var hint = document.getElementById('hint');
    if (hint) { hint.style.display = 'block'; hint.textContent = 'Каскад останавливается (llama-server, раннер, чат, консольные окна, браузер)...'; }
    fetch('/api/shutdown', {
        method: 'POST', cache: 'no-store',
        headers: { 'Content-Type': 'application/json; charset=utf-8', 'X-TeamWorkAI-Token': CHAT_TOKEN },
        body: JSON.stringify({ reason: 'close-tab' })
    })
    .then(function (r) { return r.json(); })
    .then(function (data) {
        if (data && data.ok) {
            if (hint) hint.textContent = 'Каскад останавливается...';
        } else {
            if (hint) { hint.style.display = 'block'; hint.textContent = 'Остановка не подтверждена: ' + ((data && data.error) || 'нет ответа'); }
            telCloseDisarm();
        }
    })
    .catch(function () {
        if (hint) hint.textContent = 'Каскад останавливается (сервер недоступен)...';
    });
}

function initTelemetry() {
    var els = telEls();
    if (!els.panel || !els.tabs.router || !els.tabs.dispatcher || !els.tabs.console) return;
    els.tabs.settings.addEventListener('click', function () {
        // Вкладка "Настройки": закрыть коробочку телеметрии и переключить
        // панель настроек (то же, что клик по шапке).
        if (TEL.open) telClosePanel();
        toggleSettingsBar();
        telSetTabActive();
    });
    els.tabs.router.addEventListener('click', function () { telOpen('router'); });
    els.tabs.dispatcher.addEventListener('click', function () { telOpen('dispatcher'); });
    els.tabs.console.addEventListener('click', function () { telOpen('console'); });
    // TWAI-TABCLOSE1: 5-я вкладка "Закрыть" - двойной клик (взведение +
    // исполнение) защищает от случайного полного стопа каскада.
    var closeTab = document.getElementById('tel-tab-close');
    if (closeTab) closeTab.addEventListener('click', function () {
        if (!telCloseArmed) { telCloseArm(); return; }
        telCloseDisarm();
        telCloseShutdown();
    });
    window.setInterval(telPoll, 2000);
}

// TWAI-CHAT-SETTINGS3: восстановить состояние панели настроек после reload
// (кнопка "Очистить корзину" и refreshRequested перезагружают вкладку).
(function () {
    var savedSettingsBar = '';
    try { savedSettingsBar = sessionStorage.getItem('twai-settingsbar') || ''; } catch (e) { }
    if (savedSettingsBar === '1') {
        var savedContent = document.getElementById('settingsbar-content');
        if (savedContent) { savedContent.classList.remove('collapsed'); savedContent.classList.add('expanded'); }
    }
})();
updateHeader();
updateCfgBar();
renderModelBar();
loadRulesConfig();
poll();
initTelemetry();
</script>
</body>
</html>
'@

function Test-ChatPortTcpInUse {
    # TEAMWORKAI-CHAT-PORT2: быстро отвечает, занят ли TCP-порт.
    param([int]$PortNumber)
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $connectTask = $client.ConnectAsync('127.0.0.1', $PortNumber)
            if ($connectTask.Wait(700) -and $client.Connected) { return $true }
        }
        finally { $client.Dispose() }
    }
    catch { }
    return $false
}

function Get-ChatHttpProbeResult {
    # TEAMWORKAI-CHAT-PORT2: GET с коротким таймаутом; тело ответа или $null.
    param([string]$BaseUrl, [string]$ProbePath)
    try {
        $request = [System.Net.HttpWebRequest]::Create(($BaseUrl.TrimEnd('/') + $ProbePath))
        $request.Method = 'GET'
        $request.Timeout = 2500
        $request.ReadWriteTimeout = 2500
        $request.CachePolicy = New-Object System.Net.Cache.HttpRequestCachePolicy([System.Net.Cache.HttpRequestCacheLevel]::NoCacheNoStore)
        $response = $request.GetResponse()
        try {
            $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
            return $reader.ReadToEnd()
        }
        finally { $response.Close() }
    }
    catch { return $null }
}

function Get-ChatExistingInstanceInfo {
    # TEAMWORKAI-CHAT-PORT2: отвечает ли на порту наш чат новой сборки.
    param([string]$BaseUrl)
    $body = Get-ChatHttpProbeResult -BaseUrl $BaseUrl -ProbePath '/api/version'
    if ([string]::IsNullOrWhiteSpace($body)) { return $null }
    try {
        $data = $body | ConvertFrom-Json
        if ($data.ok -and -not [string]::IsNullOrWhiteSpace([string]$data.version)) {
            # TWAI-TABDEDUP2: tab_alive - есть ли живая вкладка чата в браузере.
            $tabAlive = $false
            $tabProp = $data.PSObject.Properties['tab_alive']
            if ($null -ne $tabProp) { $tabAlive = [bool]$tabProp.Value }
            # TWAI-TABDEDUP3: возраст заявления права на вкладку (у старых
            # сборок чата поля нет - $null, gate деградирует в старое поведение).
            $browserOpenedAgeSec = $null
            $ageProp = $data.PSObject.Properties['browser_opened_age_sec']
            if ($null -ne $ageProp -and $null -ne $ageProp.Value) {
                try { $browserOpenedAgeSec = [double]$ageProp.Value } catch { }
            }
            return @{ Version = [string]$data.version; WorkspaceRoot = [string]$data.workspace_root; TabAlive = $tabAlive; BrowserOpenedAgeSec = $browserOpenedAgeSec }
        }
    }
    catch { }
    return $null
}

function Test-ChatPageMarker {
    # TEAMWORKAI-CHAT-PORT2: старые сборки чата (без /api/version) опознаём
    # по маркеру в HTML-странице.
    param([string]$BaseUrl)
    $body = Get-ChatHttpProbeResult -BaseUrl $BaseUrl -ProbePath '/'
    if ([string]::IsNullOrEmpty($body)) { return $false }
    return $body.Contains('TeamWorkAI Chat')
}

function Get-ChatPortHolderProcess {
    param([int]$PortNumber)
    try {
        $connections = @(Get-NetTCPConnection -LocalPort $PortNumber -State Listen -ErrorAction SilentlyContinue)
        foreach ($connection in $connections) {
            $process = Get-Process -Id $connection.OwningProcess -ErrorAction SilentlyContinue
            if ($null -ne $process) { return $process }
        }
    }
    catch { }
    return $null
}

function Test-ChatHolderIsOurs {
    # Свой ли процесс держит порт: командная строка ссылается на TeamWorkAI.Chat.ps1.
    param($HolderProcess)
    if ($null -eq $HolderProcess) { return $false }
    if ($HolderProcess.Id -eq $PID) { return $false }
    try {
        $commandLine = (Get-CimInstance Win32_Process -Filter ('ProcessId = {0}' -f $HolderProcess.Id) -ErrorAction Stop).CommandLine
        if ([string]::IsNullOrEmpty($commandLine)) { return $false }
        return ($commandLine -like '*TeamWorkAI.Chat.ps1*')
    }
    catch { return $false }
}

function Stop-ChatPortHolder {
    # Останавливает процесс чата, держащий порт (только если это наш чат).
    param([int]$PortNumber)
    $holder = Get-ChatPortHolderProcess -PortNumber $PortNumber
    if (-not (Test-ChatHolderIsOurs -HolderProcess $holder)) { return $false }
    Write-Host ('[CHAT] Порт {0} занят процессом чата PID {1} - останавливаю его и запускаю текущую версию.' -f $PortNumber, $holder.Id)
    try { Stop-Process -Id $holder.Id -Force -ErrorAction Stop } catch {
        Write-Host ('[CHAT] Не удалось остановить PID {0}: {1}' -f $holder.Id, $_.Exception.Message)
        return $false
    }
    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline -and (Test-ChatPortTcpInUse -PortNumber $PortNumber)) {
        Start-Sleep -Milliseconds 250
    }
    return $true
}

function Test-LoopbackPrefix {
    param([string]$Value)
    try {
        $uri = [System.Uri]$Value
        if (-not $uri.IsAbsoluteUri) { throw 'The URI must be absolute.' }
    }
    catch { throw 'Prefix должен быть абсолютным HTTP-адресом, например http://127.0.0.1:8090/.' }
    if ($uri.Scheme -ne 'http') { throw 'Разрешён только HTTP для локального loopback-интерфейса.' }
    if ($uri.Host -ne '127.0.0.1' -and $uri.Host -ne 'localhost') { throw 'Prefix разрешён только для 127.0.0.1 или localhost.' }
    if ($uri.AbsolutePath -ne '/' -or -not [string]::IsNullOrEmpty($uri.Query) -or -not [string]::IsNullOrEmpty($uri.UserInfo)) {
        throw 'Prefix должен указывать только на корень сайта.'
    }
    if ($uri.Port -lt 1 -or $uri.Port -gt 65535) { throw 'Недопустимый порт.' }
    return ($uri.GetLeftPart([System.UriPartial]::Authority).TrimEnd('/') + '/')
}

if ([string]::IsNullOrWhiteSpace($Prefix)) { $Prefix = 'http://127.0.0.1:{0}/' -f $Port }
$Prefix = Test-LoopbackPrefix -Value $Prefix
$url = $Prefix.TrimEnd('/') + '/'

Initialize-ChatConsoleTee   # TWAI-CHAT-TELEMETRY1: обрезать console_live.log на старте.
Write-Host ('[CHAT] TeamWorkAI Chat v{0}' -f $script:ChatVersion)
Write-Host ('[CHAT] Workspace: {0}' -f $WorkspaceRoot)

$initialPaths = Update-ChatPaths
if ($initialPaths.Found) { Write-Host ('[CHAT] Current model: {0}' -f $script:State.Model) }
else { Write-Host '[CHAT] No transcript yet; server will keep searching.' }

# TEAMWORKAI-CHAT-PORT2: разбираемся с занятым портом ДО попытки слушать.
$existing = Get-ChatExistingInstanceInfo -BaseUrl $Prefix
if ($null -ne $existing) {
    $existingIsCurrent = $true
    try { $existingIsCurrent = ([version]$existing.Version -ge [version]$script:ChatVersion) } catch { }
    if ($existingIsCurrent) {
        Write-Host ('[CHAT] Чат уже запущен на {0} (v{1}) - используется существующее окно.' -f $url, $existing.Version)
        if (-not $NoBrowser) {
            if ($existing.TabAlive) {
                # TWAI-TABDEDUP2: живая вкладка уже открыта - просим её
                # перезагрузиться, новую вкладку не открываем.
                Write-Host '[CHAT] Вкладка чата уже открыта - запрашиваю перезагрузку вместо новой вкладки.'
                try { $null = Get-ChatHttpProbeResult -BaseUrl $Prefix -ProbePath '/api/refresh' } catch { }
            }
            else {
                # TWAI-TABDEDUP3: вкладка мертва, но владелец (экземпляр чата
                # на порту) недавно заявлял право на вкладку - его собственный
                # opener отработает внутри его 3-секундного окна пробы.
                # Дубль не открываем.
                $claimAge = $existing.BrowserOpenedAgeSec
                if ($null -ne $claimAge -and $claimAge -le 30) {
                    Write-Host ('[CHAT] Вкладка мертва, но заявление на открытие было {0} с назад - дубль не открываем.' -f [int]$claimAge)
                }
                else {
                    $script:State.BrowserOpenedUtc = [DateTime]::UtcNow
                    try { Start-Process -FilePath $url } catch { Write-Host ('[CHAT] Откройте адрес в браузере вручную: {0}' -f $url) }
                }
            }
        }
        exit 0
    }
    Write-Host ('[CHAT] На порту работает устаревший чат v{0} (нужна v{1}) - заменяю процесс.' -f $existing.Version, $script:ChatVersion)
    if (-not (Stop-ChatPortHolder -PortNumber $Port)) {
        Write-Host '[CHAT] Не удалось освободить порт автоматически. Закройте старое окно чата и запустите заново.'
        exit 1
    }
}
elseif (Test-ChatPortTcpInUse -PortNumber $Port) {
    if (Test-ChatPageMarker -BaseUrl $Prefix) {
        Write-Host '[CHAT] На порту работает чат старой сборки (без /api/version) - заменяю процесс.'
        if (-not (Stop-ChatPortHolder -PortNumber $Port)) {
            Write-Host '[CHAT] Не удалось освободить порт автоматически. Закройте старое окно чата и запустите заново.'
            exit 1
        }
    }
    else {
        $stranger = Get-ChatPortHolderProcess -PortNumber $Port
        $strangerName = if ($null -ne $stranger) { $stranger.ProcessName } else { 'неизвестный процесс' }
        $strangerId = if ($null -ne $stranger) { $stranger.Id } else { '?' }
        Write-Host ('[CHAT] Порт {0} занят другим процессом: {1} (PID {2}). Он не является чатом TeamWorkAI.' -f $Port, $strangerName, $strangerId)
        Write-Host ('[CHAT] Освободите порт (например: taskkill /F /PID {0}) или укажите другой порт: powershell -File TeamWorkAI.Chat.ps1 -Port <номер>' -f $strangerId)
        exit 1
    }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($Prefix)
try { $listener.Start() }
catch {
    # Гонка: порт мог занять другой экземпляр чата между проверкой и Start().
    Start-Sleep -Milliseconds 300
    $race = Get-ChatExistingInstanceInfo -BaseUrl $Prefix
    if ($null -ne $race) {
        Write-Host ('[CHAT] Чат уже запущен на {0} (v{1}) - используется существующее окно.' -f $url, $race.Version)
        if (-not $NoBrowser) {
            if ($race.TabAlive) {
                # TWAI-TABDEDUP2: живая вкладка уже открыта - просим её
                # перезагрузиться, новую вкладку не открываем.
                Write-Host '[CHAT] Вкладка чата уже открыта - запрашиваю перезагрузку вместо новой вкладки.'
                try { $null = Get-ChatHttpProbeResult -BaseUrl $Prefix -ProbePath '/api/refresh' } catch { }
            }
            else {
                # TWAI-TABDEDUP3: вкладка мертва, но владелец (экземпляр чата
                # на порту) недавно заявлял право на вкладку - его собственный
                # opener отработает внутри его 3-секундного окна пробы.
                # Дубль не открываем.
                $claimAge = $race.BrowserOpenedAgeSec
                if ($null -ne $claimAge -and $claimAge -le 30) {
                    Write-Host ('[CHAT] Вкладка мертва, но заявление на открытие было {0} с назад - дубль не открываем.' -f [int]$claimAge)
                }
                else {
                    $script:State.BrowserOpenedUtc = [DateTime]::UtcNow
                    try { Start-Process -FilePath $url } catch { Write-Host ('[CHAT] Откройте адрес в браузере вручную: {0}' -f $url) }
                }
            }
        }
        exit 0
    }
    Write-Host ('[CHAT] Could not start listener at {0}' -f $Prefix)
    Write-Host ('[CHAT] Error: {0}' -f $_.Exception.Message)
    Write-Host '[CHAT] Если конфликт с urlacl - выполните один раз от администратора:'
    Write-Host ('[CHAT] netsh http show urlacl url={0}' -f $Prefix)
    Write-Host ('[CHAT] netsh http delete urlacl url={0}' -f $Prefix)
    Write-Host ('[CHAT] netsh http add urlacl url={0} user="{1}\{2}"' -f $Prefix, $env:USERDOMAIN, $env:USERNAME)
    exit 1
}

Write-Host ('[CHAT] Listening on {0}' -f $url)
Write-Host '[CHAT] USER messages are written to user_chat.txt and chat_inbox.jsonl.'
Write-Host '[CHAT] The chat bridge delivers them to the model between rounds.'
Write-Host '[CHAT] Stop with Ctrl+C.'

$pendingContext = $null
if (-not $NoBrowser) {
    # TWAI-TABDEDUP3: раннее заявление права на вкладку ДО окна пробы.
    # Раннер может опросить /api/version в середине 3-секундного окна пробы
    # (tab_alive=false на холодном старте браузера); свежая метка (<=30 с)
    # заставит его пропустить открытие - дубля не будет.
    $script:State.BrowserOpenedUtc = [DateTime]::UtcNow
    # TWAI-TABDEDUP2: окно пробы 3 с - если восстановленная или повисшая вкладка
    # уже опрашивает сервер (клиент ретраит poll каждые 2.5 с), новую вкладку
    # не открываем. Входящие запросы в окне пробы обслуживаются прямо здесь.
    $probeDeadline = (Get-Date).AddSeconds(3)
    $tabDetected = $false
    $pendingContext = $listener.BeginGetContext($null, $null)
    while ((Get-Date) -lt $probeDeadline) {
        if ($pendingContext.AsyncWaitHandle.WaitOne(250)) {
            try {
                $probeCtx = $listener.EndGetContext($pendingContext)
                $pendingContext = $null
                Invoke-ChatRequest -Context $probeCtx
            }
            catch { }
            if ($script:State.LastPollUtc -is [DateTime]) { $tabDetected = $true; break }
            if ((Get-Date) -lt $probeDeadline) { $pendingContext = $listener.BeginGetContext($null, $null) }
        }
        if ($script:State.LastPollUtc -is [DateTime]) { $tabDetected = $true; break }
    }
    if ($tabDetected) {
        Write-Host '[CHAT] Вкладка чата уже открыта - новая вкладка не открывается.'
    }
    else {
        # TWAI-TABDEDUP3: собственный opener чат всегда исполняет (раннее
        # заявление выше - для раннера, не для себя). Обновляем метку
        # моментом реального открытия.
        $script:State.BrowserOpenedUtc = [DateTime]::UtcNow
        try { Start-Process -FilePath $url }
        catch { Write-Host ('[CHAT] Open this address in your browser: {0}' -f $url) }
    }
}

try {
    while ($listener.IsListening) {
        try {
            # TWAI-TABDEDUP2: незавершённый запрос окна пробы забираем первым.
            if ($null -ne $pendingContext) {
                $context = $listener.EndGetContext($pendingContext)
                $pendingContext = $null
            }
            else {
                $context = $listener.GetContext()
            }
            Invoke-ChatRequest -Context $context
        }
        catch [System.Net.HttpListenerException] {
            if (-not $listener.IsListening) { break }
            Write-Host ('[CHAT] Listener error: {0}' -f $_.Exception.Message)
        }
        catch {
            Write-Host ('[CHAT] Server loop error: {0}' -f $_.Exception.Message)
        }
    }
}
finally {
    try { $listener.Stop() } catch { }
    try { $listener.Close() } catch { }
    Write-Host '[CHAT] Server stopped.'
}
