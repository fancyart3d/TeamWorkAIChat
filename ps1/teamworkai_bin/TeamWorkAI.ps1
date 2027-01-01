#requires -Version 5.1
# Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
<#
TeamWorkAI.ps1
Version 3.6.0
#>

# ============================== USER CONFIG ================================
# Model aliases and context fallbacks are local router configuration. Keep them
# synchronized with the actual router aliases; this runner never edits models.ini.
# Change this one value to move the complete TeamWorkAI project workspace.
# P3b: не сбрасывать LibMode, если его уже выставил вызывающий воркер
# параллельного диспетчера; env-переменная - только фолбэк при первой загрузке.
if ($null -eq $script:LibMode) { $script:LibMode = ($env:TEAMWORKAI_LIB_MODE -eq '1') }

# Workspace root: override with TEAMWORKAI_ROOT env var; fallback value below.
# TEAMWORKAI-CHAT-TASK4A: in chat task-wait mode this value is sent to the
# browser as the pre-fill of the $Root field; the user may override it there
# for this single run (an empty field in the chat keeps this value).
$Root = if (-not [string]::IsNullOrWhiteSpace($env:TEAMWORKAI_ROOT)) { $env:TEAMWORKAI_ROOT } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'TeamWorkAI' }
# Дефолтный Root = Documents\TeamWorkAI; папку создаём
# при отсутствии. Ошибку создания не фаталит: несуществующий диск или запрет
# прав даст явную ошибку позже, при проверке Root, а не крах загрузки скрипта.
try { if (-not (Test-Path -LiteralPath $Root -PathType Container)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null } } catch { }
$EntryPoint = ''
$RunProfile = 'dev'                         # dev | audit | act
$AuditMode = 'independent'                  # independent (default) | sequential. Независимый режим по умолчанию.
$StackPreset = 'full'                       # dev | server | web | full (file-visibility preset)
$OutOfStackWarnAt = 5                       # Distinct out-of-stack file reads before ONE warning is printed.
# $DevModels =                                @('Kwaipilot_KAT-Coder' )   # Синхронизировано с models.ini: активна только эта секция.
$DevModels =                  @('Tiel-Coder-NanoPlus', 'Cyber-Tiel-Coder-35B-A3B-MTP-UD-Q5_K_XL', 'KAT-Coder-V2.5-Dev.APEX-I-NanoPlus-V2.1')
$AuditSequentialModels =                @('KAT-Coder-V2.5-Dev.APEX-I-NanoPlus-V2.1')
$AuditIndependentModels =             @('KAT-Coder-V2.5-Dev.APEX-I-NanoPlus-V2.1')
$ActModels =         @('Tiel-Coder-NanoPlus', 'Cyber-Tiel-Coder-35B-A3B-MTP-UD-Q5_K_XL', 'KAT-Coder-V2.5-Dev.APEX-I-NanoPlus-V2.1')

# Fallback values only. Live router metadata takes precedence.
# Context is read from router metadata or a conservative per-model fallback.
# max_tokens is fixed. Reasoning-budget and server sampling (top-p/top-k) are
# read-only metadata: parsed from router args for display, never sent or changed.
$ModelProfiles = @{
    'KAT-Coder-V2.5-Dev.APEX-I-NanoPlus-V2.1'      = @{ Ctx = 270000; TimeoutSec = 21600 }
    'Tiel-Coder-NanoPlus'         = @{ Ctx = 270000; TimeoutSec = 21600 }
    'Cyber-Tiel-Coder-35B-A3B-MTP-UD-Q5_K_XL'         = @{ Ctx = 270000; TimeoutSec = 21600 }
}

# n_ctx_train caps: effective context = min(router -c, cap). 0 = no cap.
# Verify against the llama-server load line "n_ctx_train = ..." before a run.
$ModelCtxTrainCaps = @{
    'KAT-Coder-V2.5-Dev.APEX-I-NanoPlus-V2.1'    = 0
    'Tiel-Coder-NanoPlus'       = 0   
    'Cyber-Tiel-Coder-35B-A3B-MTP-UD-Q5_K_XL'       = 0   
}

# Primary task input contract: sources are checked in this exact order.
# 1) $Task non-empty       -> the task is that literal inline text.
# 2) else $TaskFile set    -> the task is the complete content of that file.
# 3) both empty            -> CHAT TASK-WAIT MODE: the runner opens/uses the
#                             browser chat (TeamWorkAI.Chat.ps1) and waits until
#                             the user types the task there. $Root / $EntryPoint
#                             fields in the chat header are pre-filled from the
#                             script values and may be overridden before sending.
# $Task and $TaskFile BOTH set still stops the run (TASK_INPUT_CONFLICT).
# Models never start on an ambiguous task, and no console entry is requested.
$Task = @'
'@
$TaskFile = ''     #  Task file path, relative to $Root unless absolute inside $Root.
# Example only: $TaskFile = 'ps1/current_task.txt'
$TaskFileEncoding = 'auto'            # auto | utf8 | utf8bom | utf16le | utf16be | cp1251

# Optional supplementary task brief/context files, relative to $Root unless
# an absolute path inside $Root is supplied. These are added after the primary task.
$TaskFiles = @()
# Example: $TaskFiles = @('docs/acceptance-criteria.txt', 'docs/api-contract.md')
# TEAMWORKAI-CHAT-TASK4A BEGIN
# Chat task-wait mode (fires when $Task AND $TaskFile are both empty):
# the runner creates a task-wait session, starts TeamWorkAI.Chat.ps1 on
# $ChatPort if it is not already running, and waits for the task typed in
# the browser. $Root / $EntryPoint fields in the chat are pre-filled from
# the script values below; a non-empty override from the chat replaces them
# for this run (Root must exist on disk), an empty field keeps the script value.
$ChatTaskWaitEnabled = $true             # false restores the hard TASK_INPUT_NOT_SET stop.
$ChatPort = 8090                         # Loopback port for TeamWorkAI.Chat.ps1 in task-wait mode.
$ChatTaskWaitTimeoutSec = 0              # 0 = wait indefinitely; >0 - TASK_WAIT_TIMEOUT after N seconds.
# TEAMWORKAI-CHAT-TASK4A END
$ActivityMonitorEnabled = $true
$ActivityConsoleEnabled = $true
$ActivityHeartbeatSec = 15               # Human-readable router-wait heartbeat interval.
$MaxTaskFileChars = 120000
$MaxTaskFilesTotalChars = 240000
$ApiUrl = 'http://127.0.0.1:8080/v1/chat/completions'
$ModelsUrl = 'http://127.0.0.1:8080/v1/models'
$ApiToken = [Environment]::GetEnvironmentVariable('TEAMWORKAI_API_TOKEN', [EnvironmentVariableTarget]::Process)
[Environment]::SetEnvironmentVariable('TEAMWORKAI_API_TOKEN', $null, [EnvironmentVariableTarget]::Process)
$ModelMaxTokens = 24576                  # Fixed for every model and task.
$ContextSafetyReserve = 2048             # Input-side safety margin; does not alter server settings.
$InputTokensUrl = ($ApiUrl -replace '/chat/completions$', '/chat/completions/input_tokens')
$ServerBaseUrl = ($ApiUrl -replace '/v1/chat/completions/?$', '')
$ServerHealthUrl = ($ServerBaseUrl.TrimEnd('/') + '/health')
$RouterModelsUrl = ($ServerBaseUrl.TrimEnd('/') + '/models')
$ServerSlotsUrl = ($ServerBaseUrl.TrimEnd('/') + '/slots')
$RequireExactTokenCount = $true
$RequestTimeoutSec = 21600
$WarmupTimeoutSec = 900
$InputTokensTimeoutSec = 30
$ServerHealthTimeoutSec = 5
$ServerRecoveryTimeoutSec = 60
$ServerRecoveryPollSec = 5
$TemperatureOverride = $null                      # Set a number to override automatic selection for this run (range 0.0-2.0, whole run).
# Single source of truth for temperatures. Edit HERE only: Get-TaskTemperature reads nothing else.
# audit = 0.0 keeps audit reports fully deterministic (the old table entry 0.1 was dead code).
$ProfileTemperatures = @{
    audit          = 0.0
    act            = 0.30
    dev            = 0.4   # dev fallback when no task-text pattern matches
    devEngineering = 0.4   # dev: engineering/code/rig vocabulary in the task
    devCreative    = 0.4   # dev: brainstorm/creative vocabulary in the task
    devProject     = 0.4   # dev: project/scene vocabulary in the task
    devCasual      = 0.4   # dev: short casual chat (<= 250 characters)
}
$WarmupEnabled = $true
$RetryTransientOnce = $true
$RetryDelaySec = 3
$MaxRunTimeSec = 86400
$GenerationStallTimeoutSec = 21600        # Hard cap for one generation request before MODEL_REQUEST_STALLED.
$GenerationStallMinSec = 180              # Lower bound for adaptive stall budget.
$GenerationStallBaseSec = 45              # Fixed HTTP/tokenizer/queue overhead.
$GenerationStallPromptTokensPerSec = 50   # Conservative prompt-processing rate.
$GenerationStallCompletionTokensPerSec = 4 # Conservative generation rate.
$MaxToolOutputChars = 14000
$MaxFileReadLines = 160
$MaxSearchResults = 50
$MaxSearchFiles = 500
$MaxSymbolsInMap = 100
$DefaultFileReadLines = 120
$ReadImportsMaxLines = 40
# Доля контекстного окна (InputBudget), при заполнении которой наступает
# порог срабатывания: история диалога отправляется в мусорную корзину
# (компактация старых групп инструментов).
# 0.85 = всегда держать примерно 15% контекста свободным под будущее чтение.
# Меняется только это число.
$SoftInputTokenRatio = 0.85
$ReadCoverageWarnRatio = 0.70             # Warn when at least this share of a read window has already been verified unchanged.
$ReadCoverageCriticalRatio = 0.95         # Strong warning threshold for heavily overlapping source reads.
$MaxClosedToolGroupsBeforeCompaction = 60   # Порог закрытых групп инструментов: при 40 и более история диалога сжимается (старые группы уходят в мусорную корзину). Раньше было 20 - компактация срабатывала впустую и ломала KV-cache.
$EmptyResponseNudges = 2
$LoopAlertAfterRejectedRounds = 2        # Consecutive all-rejected rounds before a LOOP ALERT user message is injected.
$LoopHardStopAfterRejectedRounds = 6     # Consecutive all-rejected rounds before tools are disabled and a final answer is forced (raised from 4 so the block/disable ladder steps get room to guide the model).
$LoopNudgeAfterNoProgressRounds = 3      # Consecutive identical no-progress rounds (tools executed, only empty results) before a LOOP_BREAKER nudge.
$LoopHardStopAfterNoProgressRounds = 6   # Consecutive identical no-progress rounds before tools are disabled and a final answer is forced.
# Enhanced loop breaker: streaks 2-3 now block/disable instead of just alerting
$ProgressNudgeRounds = @(20, 40, 60, 80) # Round checkpoints that inject progress checks while tools remain enabled.
$ReadCoverageMinLines = 8                 # Ignore overlap ratios for tiny reads below this line count.
$ReadCoverageRepeatWindowRounds = 10       # Окно повторного чтения: в предупреждения READ_COVERAGE засчитываются только повторы чтения за последние N раундов (0 = старое поведение, засчитываются все повторы).
$ReadRepeatLimit = 2                        # Базовый лимит идентичных повторов для read-тулов (read_file, list_files и др.): один и тот же вызов с теми же аргументами в одной эпохе выполняется не более 2 раз за ран.
$ReadRulesRepeatLimit = 4                   # Лимит идентичных повторов для правиловых вызовов (read_rules и чтений из директорий правил .clinerules/memory-bank/dirs из chat_rules_config.json): перечит правил - это перестыковка контекста, а не поиск новых доказательств.
$ProgressGuardNudgeAfterRounds = 3         # Consecutive rounds without novel evidence before a strategy-change nudge.
$ProgressGuardHardStopAfterRounds = 6      # Consecutive rounds without novel evidence before tools are disabled.
$MaxFinalizationRetries = 2               # Additional no-tools attempts after malformed or empty final output.
$KeepRecentToolGroups = 30    # Retained tool groups memory (increased from 20 to prevent HEAD_MSG loss)
$MaxCompactedMemoryEntries = 30    # Increased from 40 to retain more memory entries (was already 40, now explicitly 30 for clarity)
$MaxCompactedMemoryChars = 12000   # Increased from 16000 to retain more compressed context characters
$MaxWriteChars = 2000000
$MaxToolCallsPerModel = 2000   # FIX07122026 P3: safety ceiling; the real governor is the loop-guard ladder and the context regime
# Project context in prompt toggle - controls whether $Root, $EntryPoint, $Task, $TaskFile and $TaskFiles are added to model prompts
$IncludeProjectContextInPrompt = $true   # true | false - добавлять ли константы проекта в задание для модели
$MaxRoundsPerModel = 300                # Round ceiling before a validated no-tools finalization phase.
$ContextBudgetNudgeRatio = 0.75          # Share of the input-token budget that triggers a binding finalize nudge.
$ContextBudgetFinalRatio = 0.90          # Share of the input-token budget that forces a no-tools final turn.
$PassiveScanNudgeRounds = 25            # Consecutive read-only rounds before a binding change-of-method directive.
$PassiveScanFinalRounds = 45            # Consecutive read-only rounds before tools are disabled and a final answer is forced.
$PortionedReadOfferAfterPassiveRounds = 6     # Lifetime passive rounds before switching to portioned reading mode B.
$PortionedReadBatchSize = 10                  # Max read_file calls per round in portioned reading mode B.
$PortionedReadParallelism = 10                # Parallel workers for portioned reading mode B file reads.
$PassiveScanReadLockRounds = 50               # Lifetime passive rounds before read_file lock (final escalation in mode B).
# LOOP-FEEDBACK: параметры детектора ментальной петли (повторяющейся
# последовательности вызовов A->B->C, A->B->C). BlockLen - длина блока
# шагов, HistoryMax - глубина истории подписей раундов в памяти.
$SequenceLoopBlockLen = 3                     # Длина блока последовательности для совпадения (K=3: A->B->C).
$SequenceLoopHistoryMax = 24                  # Максимум хранимых подписей раундов (>= 2 * BlockLen).
$PassiveReadTools = @('list_files', 'read_file', 'search_files', 'read_imports', 'list_symbols', 'read_symbol', 'read_rules')
$MayaRepeatHardStopAfterRounds = 24      # Stop only a persistent loop of already-failed identical Maya code (raised from 3 so the repeat guard can guide the model up the source ladder first).
$ErrorClassNudgeAfterRepeats = 3
$ErrorClassRejectAfterRepeats = 4
$ErrorClassHardStopAfterRepeats = 6
# FIX02b: суммарные пороги по всем maya_* падениям любых классов (вместе со
# счётчиком Update-TeamWorkAIErrorClassLoop) - ловят перебор разных команд
# с разными ошибками, который классовый счётчик не видит.
$MayaToolErrorNudgeAfterTotal = 20
$MayaToolErrorRejectAfterTotal = 40
$ReadRulesSectionNotFoundBlockAfter = 2
$RulesDir = '.clinerules'
# TEAMWORKAI-CHAT-RULES1: путь к файлу конфигурации правил загрузки (chat_rules_config.json).
# Если файл существует, его приоритет выше хардкодных дефолтов в этом скрипте.
    $script:RulesConfigPath = $null
# TWAI-RUNTIME-ROOT1 (шаг S0b плана): прежний $OutputBase = 'tmp\teamworkai\runs'
# удалён - все потребители (task-wait, основной прогон) строят runs-корень
# через Get-TeamWorkAIRunsRoot (<workspace>\tmp\teamworkai\runs или env).
$ActBackupBase = 'memory-bank\act'
$AllowInternet = $true                      # Enable only when the task explicitly authorizes network access.
# TWAI-INETTOGGLE1: выключатель "Разрешить интернет" в шапке чата
# (chat\chat_network_config.json) переопределяет эту настройку для каждого
# прогона, полученного из чата (применение - TeamWorkAI.Run.ps1, рядом с
# TWAI-PROFILETOGGLE5). Прогоны с задачей из $Task/$TaskFile идут с этим дефолтом.
# Отдельная политика для локальной сети (loopback-роутер поиска
# 127.0.0.1/localhost/::1). AllowInternet=false не должен ломать локальный
# search endpoint; внешний HTTP по-прежнему строго ограничен SSRF-защитой.
$AllowLocalNetwork = $true                  # Allow local/loopback service endpoints regardless of AllowInternet.
# Экспорт настройки в env: модуль поиска видит её из runspace и дочерних процессов
# (параллельный инвокер), где скоуп TeamWorkAI.ps1 недоступен. Диагностика сети
# в TeamWorkAI Search.ps1 читает TEAMWORKAI_ALLOW_INTERNET для логов о причине
# недоступности интернета.
$env:TEAMWORKAI_ALLOW_INTERNET = [string]$AllowInternet
$env:TEAMWORKAI_ALLOW_LOCAL_NETWORK = [string]$AllowLocalNetwork

# Глубина вложенности для ConvertTo-Json. По умолчанию PowerShell обрезает вложенность
# уже на 2 уровнях; 40 - с запасом для глубоких структур (запросы к LLM, state-файлы).
$script:JsonDepthLimit = 40

# ======================= RUNTIME ROOT v2 (TWAI-RUNTIME-ROOT1) =================
# PLAN-ChatSessionLifecycle, шаг S0b: единая схема размещения tmp-логов.
# <RuntimeRoot> = env TEAMWORKAI_RUNTIME_ROOT (валидированный) ИЛИ
# <WorkspaceRoot>\tmp\teamworkai. Схема v2 (layout.json, schema=2):
#   runs\     - дерево A (облако расследования модели, транскрипты)
#   bridge\   - дерево B (maya_bridge.log), БЫЛО: голые <RunId>\<model>
#   recycle\  - корзина расследований, БЫЛО: tmp\recycle вне namespace
#   chat\     - состояние чата (chat_rules_config.json, chat_models.json,
#               chat_prior_sessions.log, chat_ledger.jsonl, chat_investigations.json)
#   lib\, backups\ - телеметрия lib-режима (без изменений)
# Тавтология TeamWorkAI\tmp\teamworkai при workspace с листом "TeamWorkAI" -
# документированная норма схемы v2 (D.3 плана). Ровно D:\Documents\TeamWorkAI\tmp
# достигается env TEAMWORKAI_RUNTIME_ROOT=D:\Documents\TeamWorkAI\tmp (без
# условной логики layout по имени корня - решение D.2, вариант 4).
function Get-TeamWorkAIRuntimeRoot {
    # ЕДИНСТВЕННЫЙ конструктор корня выполнения (шаг S0b плана).
    # Валидация env TEAMWORKAI_RUNTIME_ROOT: абсолютный путь, существует или
    # создаётся, не равен корню workspace, не внутри каталога исходников
    # (каталог со скриптами). При отказе - предупреждение и дефолт.
    param([string]$WorkspaceRootPath = '')
    $envOverride = ''
    try { $envOverride = [string]$env:TEAMWORKAI_RUNTIME_ROOT } catch { $envOverride = '' }
    if (-not [string]::IsNullOrWhiteSpace($envOverride)) {
        $overrideAccepted = $false
        $fullOverride = ''
        try {
            # IsPathRooted проверяем по СЫРОМУ значению env: GetFullPath для
            # относительного пути вернёт абсолютный (склеенный с текущим каталогом),
            # и проверка по нему пропустила бы некорректное значение.
            $fullOverride = [System.IO.Path]::GetFullPath($envOverride).TrimEnd('\')
            if ([System.IO.Path]::IsPathRooted($envOverride)) {
                if (-not (Test-Path -LiteralPath $fullOverride -PathType Container)) {
                    try { New-Item -ItemType Directory -Path $fullOverride -Force | Out-Null } catch { }
                }
                if (Test-Path -LiteralPath $fullOverride -PathType Container) {
                    $overrideRejected = $false
                    $baseForCheck = $WorkspaceRootPath
                    if ([string]::IsNullOrWhiteSpace($baseForCheck)) { $baseForCheck = [string]$script:CanonicalRoot }
                    if ([string]::IsNullOrWhiteSpace($baseForCheck)) { $baseForCheck = [string]$Root }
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
        Write-Warning ('TWAI-RUNTIME-ROOT1: TEAMWORKAI_RUNTIME_ROOT отклонён (нужен абсолютный путь, не равный корню workspace и не попадающий в каталог исходников); используется дефолт: ' + $envOverride)
    }
    $base = $WorkspaceRootPath
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [string]$script:CanonicalRoot }
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [string]$Root }
    if ([string]::IsNullOrWhiteSpace($base)) { $base = (Get-Location).Path }
    return ([System.IO.Path]::GetFullPath((Join-Path $base 'tmp\teamworkai')).TrimEnd('\'))
}

function Get-TeamWorkAIRunsRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'runs').TrimEnd('\')) }
function Get-TeamWorkAIBridgeRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'bridge').TrimEnd('\')) }
function Get-TeamWorkAIRecycleRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'recycle').TrimEnd('\')) }
function Get-TeamWorkAIChatStateRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'chat').TrimEnd('\')) }
function Get-TeamWorkAILibRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'lib').TrimEnd('\')) }
function Get-TeamWorkAIBackupsRoot { param([string]$WorkspaceRootPath = '') return ((Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $WorkspaceRootPath) 'backups').TrimEnd('\')) }
# ===================== CONSOLE TEE (TWAI-CHAT-TELEMETRY1) =====================
# План PLAN-Telemetry-in-Chat: консоль раннера (диспетчер) зеркалится в общий
# лог <RuntimeRoot>\logs\console_live.log - его читает вкладка
# "Диспетчер (PowerShell)" браузерного чата через /api/telemetry?src=console.
# Прокси Write-Host печатает строку как обычно и ДОПОЛНИТЕЛЬНО дописывает её
# в лог (с меткой времени). Включается ТОЛЬКО в нормальном режиме перед
# dot-source TeamWorkAI.Run.ps1: хосты library mode (Search.ps1) лог не трогают.
$script:ConsoleTeePath = ''
$script:ConsoleTeeFailed = $false
$script:ConsoleTeeUtf8 = [System.Text.UTF8Encoding]::new($false)

function Get-TeamWorkAIConsoleTeePath {
    # Путь общего консольного лога (вычисляется один раз за процесс).
    if (-not [string]::IsNullOrWhiteSpace([string]$script:ConsoleTeePath)) { return [string]$script:ConsoleTeePath }
    if ($script:ConsoleTeeFailed) { return '' }
    try {
        $teeWorkspace = ''
        if (-not [string]::IsNullOrWhiteSpace([string]$script:ActiveWorkspaceRoot)) { $teeWorkspace = [string]$script:ActiveWorkspaceRoot }
        elseif (-not [string]::IsNullOrWhiteSpace([string]$script:CanonicalRoot)) { $teeWorkspace = [string]$script:CanonicalRoot }
        $teeRuntime = Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $teeWorkspace
        if ([string]::IsNullOrWhiteSpace([string]$teeRuntime)) { return '' }
        $teeLogsDir = Join-Path ([string]$teeRuntime) 'logs'
        if (-not (Test-Path -LiteralPath $teeLogsDir -PathType Container)) { [void][System.IO.Directory]::CreateDirectory($teeLogsDir) }
        $script:ConsoleTeePath = Join-Path $teeLogsDir 'console_live.log'
    }
    catch {
        $script:ConsoleTeeFailed = $true
        return ''
    }
    return [string]$script:ConsoleTeePath
}

function Initialize-TeamWorkAIConsoleTee {
    # Стартовая обрезка общего лога (>20 МБ -> последние ~2 МБ).
    try {
        $teePath = Get-TeamWorkAIConsoleTeePath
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
        [System.IO.File]::WriteAllText($teePath, $teeText, $script:ConsoleTeeUtf8)
    }
    catch { }
}

function Enable-TeamWorkAIConsoleTee {
    # Включить зеркало консоли: обрезать лог и поставить прокси Write-Host.
    Initialize-TeamWorkAIConsoleTee
    function script:Write-Host {
        # TWAI-CHAT-TELEMETRY1: прокси консоли раннера. Сигнатура повторяет
        # Write-Host 5.1; вызов оригинального cmdlet по полному имени отключает
        # рекурсию. Ошибки записи молча глотаются - лог не влияет на прогон.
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
                try {
                    $teePath = Get-TeamWorkAIConsoleTeePath
                    if (-not [string]::IsNullOrWhiteSpace($teePath)) {
                        $teeStamp = (Get-Date).ToString('HH:mm:ss')
                        [System.IO.File]::AppendAllText($teePath, ('[' + $teeStamp + '] ' + $teeLine + "`r`n"), $script:ConsoleTeeUtf8)
                    }
                } catch { }
            }
        }
        catch { }
        Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
    }
}



function Get-TeamWorkAILegacyBridgeDir {
    # Legacy-место дерева B схемы v1 (голые <RunId>\<model> в корне namespace).
    # Нужен только для переезда активного прогона и back-compat (read-old).
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRootPath,
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$ModelSafeName
    )
    return ([System.IO.Path]::GetFullPath((Join-Path $WorkspaceRootPath ('tmp\teamworkai\' + $RunId + '\' + $ModelSafeName))).TrimEnd('\'))
}



function Set-TeamWorkAIWorkspacePointer {
    # TWAI-CHAT-WSPACE1 (шаг S4): pointer активного workspace для чата.
    # Раннер пишет <RuntimeRoot>\chat\chat_workspace.json при старте и при
    # override root из чата; чат-сервер сверяет pointer при discovery и
    # переключается на новый workspace БЕЗ перезапуска процесса.
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRootPath,
        [string]$RunId = ''
    )
    try {
        $pointerPath = Join-Path (Get-TeamWorkAIChatStateRoot -WorkspaceRootPath $WorkspaceRootPath) 'chat_workspace.json'
        $pointerDir = Split-Path -Parent $pointerPath
        if (-not (Test-Path -LiteralPath $pointerDir -PathType Container)) { New-Item -ItemType Directory -Path $pointerDir -Force | Out-Null }
        $pointerRecord = [ordered]@{
            schema         = 1
            workspace_root = [string]$WorkspaceRootPath
            run_id         = [string]$RunId
            ts_utc         = [DateTime]::UtcNow.ToString('o')
        }
        $pointerJson = ConvertTo-Json -InputObject $pointerRecord -Depth 4 -Compress
        [System.IO.File]::WriteAllText($pointerPath, $pointerJson, (New-Object System.Text.UTF8Encoding($false)))
    }
    catch {
        Write-Host ('[WSPACE] pointer не записан: {0}' -f $_.Exception.Message)
    }
}

function Get-TeamWorkAIRuntimeRootRelative {
    # Относительный суффикс корня выполнения внутри workspace ('tmp\teamworkai')
    # или $null, если корень выполнения вне workspace (env-переопределение).
    param([string]$WorkspaceRootPath = '')
    $base = $WorkspaceRootPath
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [string]$script:CanonicalRoot }
    if ([string]::IsNullOrWhiteSpace($base)) { return $null }
    try {
        $runtimeFull = [System.IO.Path]::GetFullPath((Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath $base)).TrimEnd('\')
        $baseFull = [System.IO.Path]::GetFullPath($base).TrimEnd('\')
        if ($runtimeFull.Equals($baseFull, [StringComparison]::OrdinalIgnoreCase)) { return $null }
        $twaiRelSep = [string][System.IO.Path]::DirectorySeparatorChar
        if ($runtimeFull.StartsWith($baseFull + $twaiRelSep, [StringComparison]::OrdinalIgnoreCase)) {
            return $runtimeFull.Substring($baseFull.Length + 1)
        }
    } catch { }
    return $null
}

function Invoke-TeamWorkAIRuntimeLayoutMigration {
    # TWAI-RUNTIME-MIGRATE1: идемпотентная миграция layout v1 -> v2 (шаг S0b).
    # Вызывается раннером и чатом на старте ДО первого чтения/записи путей
    # выполнения. layout.json {schema:2, migrated_utc} пишется ПОСЛЕДНИМ
    # (коммит-метка миграции). Ошибки отдельных ходов не фатальны - попытка
    # повторится при следующем старте. Ходы "уже перемещено" трактуются
    # как успех (race-safe при одновременном старте раннера и чата).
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
        Write-Host ('[RUNTIME-MIGRATE] layout v1 -> v2: {0}' -f $runtimeRoot)
        $reservedNames = @('runs', 'bridge', 'recycle', 'chat', 'lib', 'backups')
        foreach ($subName in @('bridge', 'recycle', 'chat')) {
            $subPath = Join-Path $runtimeRoot $subName
            if (-not (Test-Path -LiteralPath $subPath -PathType Container)) { New-Item -ItemType Directory -Path $subPath -Force | Out-Null }
        }
        # 1) Голые папки прогонов (дерево B, maya_bridge.log) -> bridge\.
        #    Активный RunId пропускается - он переедет при следующем старте
        #    (или при установке ActiveWorkspaceTempDir в раннере).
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
        # 2) Legacy-корзина tmp\recycle (вне namespace) -> recycle\.
        #    Выполняется только для дефолтного layout (без env-переопределения),
        #    потому что legacy-место определено относительно workspace.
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
        # 3) Файлы состояния чата -> chat\.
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
        # 4) layout.json ПОСЛЕДНИМ (коммит-метка миграции).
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


# Максимум параллельных read-only вызовов в параллельном инвокере
# (Invoke-ParallelSearch). Раньше переменная нигде не присваивалась и всегда
# брался фолбэк 4; теперь значение задаётся явно и может настраиваться.
$script:MaxParallelReadOnlyCalls = 10

# Общий кэшируемый RunspacePool для параллельных read-only вызовов.
# Раньше пул создавался и закрывался при каждом вызове (накладной расход
# на каждом раунде). Теперь пул пересоздаётся только если он закрыт или
# запрошен больший предел параллелизма.
$script:SharedRunspacePool = $null

function Get-TeamWorkAIRunspacePool {
    param([int]$MaxSize)
    if ($MaxSize -lt 1) { $MaxSize = 1 }
    $existing = $script:SharedRunspacePool
    if ($null -ne $existing) {
        $usable = $false
        try {
            $usable = ($existing.RunspacePoolStateInfo.State -eq 'Opened' -and $existing.MaxRunspaces -ge $MaxSize)
        }
        catch { $usable = $false }
        if ($usable) { return $existing }
        try { $existing.Close() } catch { }
        $script:SharedRunspacePool = $null
    }
    $created = [runspacefactory]::CreateRunspacePool(1, $MaxSize)
    $created.Open()
    $script:SharedRunspacePool = $created
    return $created
}

# ============================ READ EXCLUSIONS =============================
# Dynamic per-task exclusions. Applied to list_files, search_files, read_file.
# ACT baseline copies stay complete: exclusions affect READING only.
# Paths are relative to the active workspace, forward or back slashes both OK.

# Directories. A bare name excludes that directory at ANY depth.
# A path with a slash excludes only that exact relative subtree.
# pybm, dll, hash and __pycache__ are intentionally NOT excluded:
# the model must be able to list and inspect them (silent-regression fix).
# They are read-only: Assert-WorkspaceMutationAllowed throws READ_ONLY_DIR
# for write_file/edit_file/delete_file under those directories.
$ExcludeDirs = @(
    '.pytest_cache'
    '.mypy_cache'
    '.ruff_cache'
    '.vs'
    'node_modules'
    '.git'
    'drow'
    'setup'
    'workshop'
    'log'
    'ini'
    'archive'
)

# Exact files. With a slash = exact relative path. Bare name = any file with that name.
$ExcludeFiles = @(
    # 'py/_encode_sinhronise_bacup.py'
)

# Wildcard masks, matched against the file name only.
# *.pyc/*.pyo/*.hash are not in the masks: pyc are gated as BINARY_FILE by the
# read tools, .hash files are small ASCII hex and safe to read.
$ExcludePatterns = @(
    '*.*_'
    '*_bacup.*'
    '*_backup.*'
    '*.pdb'
    '*.lib'
    '*.exp'
    '*.psd'
    '*.tga'
    '*.jpg'
    '*.bmp'
    '*.png'
    '*.gif'
    '*.tif'
    '*.ico'
    '*.key'
    '*.zip'
    '*.7z'
)

# Единая точка правды: расширения, которые read_file всегда отклоняет как
# бинарные (ветка BINARY_FILE). Используются и самим read_file, и гейтом
# vision/scope=screenshot (Get-TeamWorkAIImageReadability), чтобы проверка
# "читаемы ли изображения" не разъезжалась с реальным поведением чтения.
$BinaryReadExts = @(
    '.bm', '.dll', '.mll', '.exe', '.pyd', '.pyc', '.pyo', '.png', '.jpg',
    '.jpeg', '.webp', '.gif', '.ico', '.bmp', '.tga', '.zip', '.7z', '.rar', '.pdf', '.mp4',
    '.obj', '.fbx'
)

# ============================ STACK PRESETS ================================
# File-visibility presets: which extensions search_files scans. ACT file writes are not narrowed by this preset.
# Blacklists ($ExcludeDirs/Files/Patterns) and the binary gate apply ON TOP of any
# preset; a preset can only narrow visibility, never widen it. 'full' disables
# the extension filter entirely and reproduces the pre-2.3.1 behaviour byte-wise.
$StackPresets = @{
    dev = @{
        SearchRead  = @('.py', '.mel', '.cpp', '.h', '.hpp', '.cc', '.cxx', '.c', '.json', '.md', '.txt', '.ini')
        
        ListOnly    = @()
        Description = 'Plugin dev: Python + MEL + Maya + C++'
    }
    server = @{
        SearchRead  = @('.php', '.sql', '.cpp', '.h', '.hpp', '.py', '.json', '.ini', '.md')
        ListOnly    = @()
        Description = 'Server: PHP + SQL + C++ bridge + Python'
    }
    web = @{
        SearchRead  = @('.html', '.htm', '.css', '.js', '.ts', '.jsx', '.tsx', '.vue', '.json')
        ListOnly    = @('.tga', '.tif', '.ico', '.bmp', '.psd', '.jpg', '.jpeg', '.png', '.gif', '.svg', '.webp', '.mp4', '.mp3', '.woff', '.woff2')
        Description = 'Web front-end; media visible, not readable'
    }
    full = $null   # no extension filter; exclusions and the binary gate still apply
}

# Maya implementation is optional and loaded from TeamWorkAI.Maya.ps1 during preflight.
# These defaults keep the core runner fully usable when the Maya library is absent.
$script:MayaModuleLoaded = $false
$script:MayaModulePath = Join-Path $PSScriptRoot 'TeamWorkAI.Maya.ps1'
$MayaCommandPort = 7001
$MayaCommandHost = '127.0.0.1'
$MayaSecurityWarning = $false
$MayaCommandTimeoutSec = 120
$MayaStartupTimeoutSec = 250
$MayaStartupStageBoundariesSec = @(40, 130, 250)
$MayaStartupPollIntervalMs = 500
$MayaHandshakeRetryIntervalSec = 5
$MayaHandshakeAttemptTimeoutSec = 8
$MayaHandshakeVerifyWindowSec = 120
$MayaCommandBufferSize = 2097152
$MaxMayaCommandChars = 500000
$MayaBin = 'C:\Program Files\Autodesk\Maya2026\bin'   # SINGLE SOURCE: Maya bin (maya.exe / mayapy.exe / mayabatch.exe). Reinstalled Maya -> change ONLY this line; empty string falls back to auto-discovery.
$MayaDefaultInstallation = ''
$MayaCloseOnModelEnd = $true
$MayaQuitGraceSec = 20
$MayaExeFileName = 'maya.exe'
$MayaPyExeFileName = 'mayapy.exe'
$MayaBatchExeFileName = 'mayabatch.exe'
$MayaInstallations = @()
$MayaDiscoveryWarnings = @()

# ============ EXTERNAL TOOL PATHS - SINGLE SOURCE (USER CONFIG) ==============
# The only two external tools on this machine: Maya (Python = mayapy only) and
# the MSVC compiler. Live-verified 2026-12-22: all paths below exist on disk.
# Reinstalled VS or Maya -> change ONLY this block; the system prompt, scenario
# hints and rules read the paths from here (never re-hardcode them elsewhere).
$MsvcInstallRoot = 'C:\Program Files\Microsoft Visual Studio\18\Community'
$MsvcVcVars = Join-Path $MsvcInstallRoot 'VC\Auxiliary\Build\vcvars64.bat'
$MsvcVsWhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'

# ================================ RUNTIME ===================================
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:LibraryAnchors = @{}
$script:LibraryAnchorNote = ''
$script:LibraryAnchorClock = 0
$script:StdlibTopLevel = @{}
foreach ($_s in @('os','sys','json','math','re','datetime','collections','itertools','functools','pathlib','typing','io','base64','traceback','warnings','contextlib')) { $script:StdlibTopLevel[$_s] = $true }
$script:Version = '3.6.0'
$script:RunStart = Get-Date
$script:RunId = (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6))
$script:RunDeadline = $script:RunStart.AddSeconds([Math]::Max(60, $MaxRunTimeSec))
$script:ServerCtx = @{}
$script:ServerBudget = @{}
$script:ServerTopP = @{}
$script:ServerTopK = @{}
$script:ServerRecoveryRequired = $false
$script:ServerRecoveryModel = $null
$script:ServerRecoveryReason = ''
$script:ServerCircuitOpen = $false
$script:ServerCircuitReason = ''
$script:OutOfStackReads = @{}
$script:OutOfStackReadsRun = [System.Collections.Generic.List[object]]::new()
$script:CompactedFacts = [System.Collections.Generic.List[string]]::new()
$script:MayaCloseLog = [System.Collections.Generic.List[object]]::new()
$script:LastInputTokenCount = 0
$script:ContextCompactions = 0
$script:LoopDisabledToolName = ''
$script:LoopBlockedArgs = ''
$script:CompactedToolGroups = 0
$script:FailedToolCalls = @{}
$script:ToolCallCounts = @{}
$script:ErrorClassCounts = @{}
$script:UsedToolCallIds = @{}
$script:WorkspaceMutationEpoch = 0
$script:ConversationStats = @{ unverified_pass_claims = 0 }
$script:ActiveWorkspaceRoot = $null
$script:CanonicalRoot = $null
$script:ActiveModelOutput = $null
$script:ActivityRunPath = $null
$script:ActivityModelPath = $null
$script:ActivityEnabled = [bool]$ActivityMonitorEnabled
$script:ActivityConsoleEnabled = [bool]$ActivityConsoleEnabled
$script:ActivityHeartbeatSec = [Math]::Max(5, [int]$ActivityHeartbeatSec)
$script:ActiveBackupRoot = $null
$script:ActiveRuntimeDir = $null
$script:ActiveWorkspaceTempDir = $null
$script:ActiveMayaPort = $MayaCommandPort
$script:ActiveMayaSession = $null

$script:BootstrapInjected = $false
$script:BootstrapReminderSent = $false
$script:MayaVerificationHintSent = $false
$script:ActiveToolLogPath = $null
$script:ActiveConversationPath = $null

$script:MayaSessions = @{}
$script:MayaFailedCodeHashes = @{}
$script:MayaSuccessCodeCounts = @{}
$script:TaskReadCounts = @{}
$script:MayaLoadError = $null
$script:MayaStateEpoch = 0
$script:MayaStateNote = ''
$script:RunRows = [System.Collections.Generic.List[object]]::new()
$script:AllResults = [System.Collections.Generic.List[object]]::new()
$script:InstanceMutex = $null
$script:MutexAcquired = $false

try {
    $consoleUtf8 = [System.Text.UTF8Encoding]::new($false)
    [Console]::InputEncoding = $consoleUtf8
    [Console]::OutputEncoding = $consoleUtf8
    $OutputEncoding = $consoleUtf8
}
catch { }

function Write-Utf8Bom {
    <#
    .SYNOPSIS
        Записывает текст в файл в кодировке UTF-8 с BOM.
    .DESCRIPTION
        При необходимости создаёт целевой каталог; используется для файлов, требующих BOM.
    #>
    param([string]$Path, [string]$Text)
    $targetDir = [System.IO.Path]::GetDirectoryName($Path)
    if (-not [string]::IsNullOrEmpty($targetDir) -and -not [System.IO.Directory]::Exists($targetDir)) {
        $null = [System.IO.Directory]::CreateDirectory($targetDir)
    }
    $encoding = [System.Text.UTF8Encoding]::new($true)
    [System.IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    # TWAI-ERRWRITE-GUARD1: как и Write-Utf8Bom, создаём каталог назначения.
    # Обработчики ошибок (runner-error.txt, change-report-error.txt и др.)
    # обязаны работать, даже если каталог прогона удалён живым процессом:
    # DirectoryNotFoundException внутри catch убивал весь процесс раннера,
    # когда clear-bin удалял каталог активного прогона.
    $targetDir = [System.IO.Path]::GetDirectoryName($Path)
    if (-not [string]::IsNullOrEmpty($targetDir) -and -not [System.IO.Directory]::Exists($targetDir)) {
        $null = [System.IO.Directory]::CreateDirectory($targetDir)
    }
    $encoding = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Write-JsonFile {
    <#
    .SYNOPSIS
        Сериализует объект в JSON и записывает его в файл.
    .DESCRIPTION
        Глубина вложенности задаётся $script:JsonDepthLimit; запись выполняется без BOM.
    #>
    param([string]$Path, [object]$Value)
    $json = ConvertTo-Json -InputObject $Value -Depth $script:JsonDepthLimit
    Write-Utf8NoBom -Path $Path -Text $json
}

function Format-ConsoleNumber {
    param(
        [object]$Value,
        [ValidateRange(0, 6)][int]$Decimals = 0
    )
    if ($null -eq $Value) { return '?' }
    $format = '0'
    if ($Decimals -gt 0) { $format = '0.' + ('0' * $Decimals) }
    try {
        return ([double]$Value).ToString($format, [Globalization.CultureInfo]::InvariantCulture)
    }
    catch {
        return [string]$Value
    }
}

function Write-ActivityEvent {
    param(
        [ValidateSet('dispatcher', 'model', 'router', 'tool', 'system')][string]$Actor,
        [string]$Message,
        [string]$Kind = 'status',
        [int]$Round = 0,
        [switch]$Quiet
    )
    if (-not $script:ActivityEnabled -or [string]::IsNullOrWhiteSpace($Message)) { return }
    $clean = ($Message -replace '[\r\n\t]+', ' ').Trim()
    if ($clean.Length -gt 700) { $clean = $clean.Substring(0, 697) + '...' }
    $now = Get-Date
    $actorLabel = switch ($Actor) {
        'dispatcher' { 'Диспетчер' }
        'model' { 'Модель' }
        'router' { 'ROUTER' }
        'tool' { 'Инструмент' }
        default { 'Система' }
    }
    $modelLabel = if (-not [string]::IsNullOrWhiteSpace($script:ActiveModelName)) { $script:ActiveModelName } else { 'Модель не задана' }
    $roundText = if ($Round -gt 0) { ' в раунде ' + $Round } else { '' }
    $markdownLine = ('- **{0} | {1} | {2}{3}** - {4}' -f $now.ToString('HH:mm:ss'), $actorLabel, $modelLabel, $roundText, $clean) + [Environment]::NewLine
    $targets = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($script:ActivityRunPath)) { $targets.Add($script:ActivityRunPath) }
    if (-not [string]::IsNullOrWhiteSpace($script:ActivityModelPath) -and $script:ActivityModelPath -ne $script:ActivityRunPath) { $targets.Add($script:ActivityModelPath) }
    foreach ($target in $targets) {
        try { [IO.File]::AppendAllText($target, $markdownLine, [Text.UTF8Encoding]::new($false)) }
        catch { }
    }
    if (-not $Quiet -and $script:ActivityConsoleEnabled) {
        $color = switch ($Actor) {
            'dispatcher' { [ConsoleColor]::Magenta }
            'model' { [ConsoleColor]::Cyan }
            'router' { [ConsoleColor]::DarkCyan }
            'tool' { [ConsoleColor]::Yellow }
            default { [ConsoleColor]::Gray }
        }
        Write-Host ('[{0}] {1}: {2}' -f $now.ToString('HH:mm:ss'), $actorLabel, $clean) -ForegroundColor $color
    }
}

function Get-TolerantIntValue {
    # 2.7.3 display-only numeric parsing: never throw, never overflow Int32.
    # A hallucinated value such as start_line=3900123456789012 previously
    # escaped as RUNNER_ERROR and killed the whole model run.
    param([object]$Value, [int]$Default = 0)
    if ($null -eq $Value) { return $Default }
    try {
        $longValue = [long]([string]$Value)
        if ($longValue -lt 0) { return $Default }
        if ($longValue -gt 2147483647) { return 2147483647 }
        return [int]$longValue
    }
    catch { return $Default }
}

function Get-HumanToolActionDescription {
    # 2.7.3: exception-guarded display helper. Display code must never be
    # able to terminate a model run.
    param([string]$Name, [object]$Arguments)
    try {
        if ($Name -like 'maya_*' -and $script:MayaModuleLoaded) { return Get-TeamWorkAIMayaActionDescription -Name $Name -Arguments $Arguments }
        $path = [string](Get-ObjectValue -Object $Arguments -Name 'path' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            try { $path = Sanitize-LLMPath -Path $path }
            catch { $path = Protect-LogText -Text $path }
        }
        switch ($Name) {
            'read_file' {
                $first = Get-TolerantIntValue -Value (Get-ObjectValue -Object $Arguments -Name 'start_line' -Default 1) -Default 1
                $count = Get-TolerantIntValue -Value (Get-ObjectValue -Object $Arguments -Name 'line_count' -Default $DefaultFileReadLines) -Default $DefaultFileReadLines
                $endLine = Get-TolerantIntValue -Value (([long]$first + [Math]::Max(0, [long]$count - 1))) -Default $first
                return ('Чтение файла {0}, строки {1}-{2}.' -f $path, $first, $endLine)
            }
            'read_symbol' { return ('Чтение символа "{0}" в файле {1}.' -f (Get-ObjectValue -Object $Arguments -Name 'name' -Default 'не задан'), $path) }
            'list_symbols' { return ('Построение карты символов файла с подсчётом строк в файле {0}.' -f $path) }
            'read_imports' { return ('Чтение строк импорта файла с разбором зависимостей файла {0}.' -f $path) }
            'search_files' {
                $query = ([string](Get-ObjectValue -Object $Arguments -Name 'query' -Default '') -replace '\s+', ' ').Trim()
                if ($query.Length -gt 100) { $query = $query.Substring(0, 97) + '...' }
                return ('Поиск "{0}" в файлах по маске {1}.' -f $query, (Get-ObjectValue -Object $Arguments -Name 'file_pattern' -Default '*'))
            }
            'list_files' { return ('Запрос содержимого директории {0}.' -f $(if ($path) { $path } else { '.' })) }
            'read_rules' { return ('Чтение секции правил проекта: документ {0}, секция {1}.' -f (Get-ObjectValue -Object $Arguments -Name 'doc' -Default 'index'), (Get-ObjectValue -Object $Arguments -Name 'section' -Default 'заголовки')) }
            'run_powershell' { return ('Запуск синхронного скрипта PowerShell (таймаут {0} сек.).' -f (Get-ObjectValue -Object $Arguments -Name 'timeout_sec' -Default 300)) }
            'run_cmd' { return ('Запуск синхронной команды CMD для проверки (таймаут {0} сек.).' -f (Get-ObjectValue -Object $Arguments -Name 'timeout_sec' -Default 300)) }
            'start_process' { return ('Запуск исполняемого файла {0} для проверки.' -f (Get-ObjectValue -Object $Arguments -Name 'executable' -Default 'исполняемый')) }
            'write_file' { return ('Запись файла {0}.' -f $path) }
            'edit_file' { return ('Правка файла {0}.' -f $path) }
            'delete_file' { return ('Удаление файла {0}.' -f $path) }
            'http_request' { return ('Отправка HTTP-запроса к указанному ресурсу.') }
            'search' {
                $searchQuery = ([string](Get-ObjectValue -Object $Arguments -Name 'query' -Default '') -replace '\s+', ' ').Trim()
                if (-not $searchQuery) { $searchQuery = ([string](Get-ObjectValue -Object $Arguments -Name 'use_case' -Default '') -replace '\s+', ' ').Trim() }
                if ($searchQuery.Length -gt 100) { $searchQuery = $searchQuery.Substring(0, 97) + '...' }
                $searchScope = [string](Get-ObjectValue -Object $Arguments -Name 'scope' -Default 'auto')
                return ('Поиск "{0}" (scope={1}).' -f $searchQuery, $searchScope)
            }
            'parallel_search' {
                $parallelCalls = @(Get-ObjectValue -Object $Arguments -Name 'calls' -Default @())
                return ('Параллельный поиск: запросов {0}.' -f $parallelCalls.Count)
            }
            default { return ('Запуск неизвестного инструмента {0}.' -f $Name) }
        }
    }
    catch {
        return ('Запуск неизвестного инструмента {0}.' -f $Name)
    }
}

function Get-HumanToolResultDescription {
    param([string]$Name, [string]$Result, [object]$Coverage = $null, [int]$NovelDelta = 0)
    $text = [string]$Result
    if ($Name -like 'maya_*' -and $script:MayaModuleLoaded) {
        return Get-TeamWorkAIMayaResultDescription -Name $Name -Text $text
    }
    if ($text -match '^TOOL_ERROR:') {
        $toolErrorSummary = (($text -replace '[\r\n]+', ' ') -replace '^TOOL_ERROR:\s*', '').Trim()
        if ($toolErrorSummary.Length -gt 220) { $toolErrorSummary = $toolErrorSummary.Substring(0, 217) + '...' }
        return ('Инструмент завершился с ошибкой; последние сведения об ошибке переданы модели: ' + $toolErrorSummary)
    }
    if ($text -like 'TOOL_REJECTED*') { return 'Диспетчер отклонил повторный вызов: это ограничение диспетчера, а не отказ Maya или инструмента. Выберите другой способ или завершите работу с уже собранными данными.' }
    if ($text -match '(?m)^\s*(?:Traceback \(most recent call last\):|[A-Za-z_.]*(?:IndexError|TypeError|NameError|ImportError|RuntimeError)\s*:)') {
        $match = [regex]::Match($text, '(?m)^\s*(?:Traceback \(most recent call last\):|[A-Za-z_.]*(?:IndexError|TypeError|NameError|ImportError|RuntimeError)\s*:.*)$')
        $detail = if ($match.Success) { $match.Value.Trim() } else { 'Ошибка инструмента не распознана' }
        if ($detail.Length -gt 220) { $detail = $detail.Substring(0, 217) + '...' }
        return ('Ошибка инструмента: {0}' -f $detail)
    }
    if ($null -ne $Coverage) {
        return ('Получены данные файла {0}:{1}-{2}. Новое: {3}; Повторное: {4}; Изменённое: {5}; Перекрытие: {6}%.' -f $Coverage.RelativePath, $Coverage.StartLine, $Coverage.EndLine, $Coverage.NewLines, $Coverage.RepeatedLines, $Coverage.ChangedLines, $Coverage.OverlapPercent)
    }
    if ($NovelDelta -gt 0) { return ('Получены новые данные. Добавлены подтверждённые данные в список известных наблюдений.' -f $NovelDelta) }
    if ([string]::IsNullOrWhiteSpace($text)) { return 'Инструмент вернул пустой результат без новых наблюдений.' }
    return ('Инструмент отработал; результат ({0} символов) передан модели для анализа.' -f $text.Length)
}

function Publish-ReadableProgressEvent {
    param([string]$Message)
    if ($Message -match '^Старт: (.+)$') {
        Write-ActivityEvent -Actor dispatcher -Message ('Диспетчер начал запуск модели ' + $Matches[1] + '.')
    }
    elseif ($Message -match 'запускается новая модель') {
        Write-ActivityEvent -Actor router -Message 'Router приступил к загрузке модели.'
    }
    elseif ($Message -match 'загрузка модели на ([^ ]+) сек') {
        Write-ActivityEvent -Actor router -Message ('Модель загружается; ожидаемая загрузка ' + $Matches[1] + ' сек.')
    }
    elseif ($Message -match 'модель не готова') {
        Write-ActivityEvent -Actor router -Message 'Router не смог загрузить модель. Все последующие запросы модели будут отклонены.'
    }
    elseif ($Message -match 'раунд (\d+): input_tokens=.*генерация начата') {
        Write-ActivityEvent -Actor router -Message ('Router отправил промпт модели. Ожидаемая генерация раунда ' + $Matches[1] + '.') -Round ([int]$Matches[1])
    }
    elseif ($Message -match 'раунд (\d+): запрос на ([^ ]+) сек') {
        Write-ActivityEvent -Actor router -Message ('Router отправил промпт модели; ожидаемая генерация ' + $Matches[2] + ' сек.') -Round ([int]$Matches[1])
    }
    elseif ($Message -match 'INVESTIGATION PROGRESS GUARD') {
        if ($Message -match '(\d+) раундов') {
            Write-ActivityEvent -Actor dispatcher -Message ('Диспетчер обнаружил, что ' + $Matches[1] + ' раундов прошло без новых доказательств. Модели необходимо сменить стратегию.')
        }
        else { Write-ActivityEvent -Actor dispatcher -Message 'Диспетчер включил защиту прогресса: смена стратегии обязательна.' }
    }
    elseif ($Message -match 'LOOP_BREAKER') {
        Write-ActivityEvent -Actor dispatcher -Message 'Диспетчер обнаружил зацикливание модели из-за повторных отклонённых вызовов и предлагает сменить стратегию.'
    }
    elseif ($Message -match 'LOOP ALERT') {
        Write-ActivityEvent -Actor dispatcher -Message 'Диспетчер обнаружил повторное отклонение вызова в текущем раунде и предлагает завершить работу.'
    }
    elseif ($Message -match 'завершение работы') {
        Write-ActivityEvent -Actor dispatcher -Message 'Диспетчер сообщил об окончании работы и передал финальный ответ на выход.'
    }
    elseif ($Message -match 'финализация') {
        Write-ActivityEvent -Actor dispatcher -Message 'Диспетчер начал финализацию модели и запросил текстовый ответ без вызова инструментов.'
    }
    elseif ($Message -match 'сжатие контекста истории|прогресс сжатия истории') {
        Write-ActivityEvent -Actor dispatcher -Message 'Диспетчер сжал историю: устаревшие группы инструментов удалены.'
    }
    elseif ($Message -match 'ошибка маршрута|запрос отклонён') {
        Write-ActivityEvent -Actor router -Message 'Router сообщил об ошибке модели. Все последующие запросы отменены.'
    }
}
function Write-ModelProgress {
    param(
        [string]$Message,
        [ConsoleColor]$Color = [ConsoleColor]::Gray
    )
    Write-Host $Message -ForegroundColor $Color
    try { Publish-ReadableProgressEvent -Message $Message } catch { }
    if (-not [string]::IsNullOrWhiteSpace($script:ActiveModelOutput)) {
        try {
            $logPath = Join-Path $script:ActiveModelOutput 'live.log'
            $entry = ('[{0}] {1}{2}' -f (Get-Date -Format 'HH:mm:ss'), $Message, [Environment]::NewLine)
            [System.IO.File]::AppendAllText($logPath, $entry, [System.Text.UTF8Encoding]::new($false))
        }
        catch {
            Write-Warning ('Не удалось записать live.log: {0}' -f $_.Exception.Message)
        }
    }
}

function Invoke-TeamWorkAIRequestWithActivity {
    param(
        [string]$Uri,
        [hashtable]$Headers,
        [byte[]]$BodyBytes,
        [int]$TimeoutSec,
        [string]$Model,
        [int]$Round,
        [int]$StallTimeoutSec = 21600,
        [int]$InputTokens = 0,
        [int]$MaxTokens = 0,
        [string]$TranscriptPath = '',
        [string]$ChatControlPath = '',
        [string]$ChatRunId = '',
        [string]$ChatModelDirLeaf = ''
    )
    $worker = [System.Management.Automation.PowerShell]::Create()
    $workerScript = @'
param($RequestUri, $RequestHeaders, $RequestBody, $RequestTimeout, $TranscriptPath)
$ProgressPreference = 'SilentlyContinue'
try {
    if (-not [string]::IsNullOrWhiteSpace($TranscriptPath)) {
        # TWAI-STREAM: SSE-режим. Пишем дельты в живой транскрипт и
        # собираем итоговый объект той же формы, что и нестриминговый ответ.
        $sseReq = [System.Net.HttpWebRequest]::Create($RequestUri)
        $sseReq.Method = 'POST'
        $sseReq.ContentType = 'application/json; charset=utf-8'
        $sseReq.Accept = 'text/event-stream'
        $sseReq.Timeout = [Math]::Max(1, [int]$RequestTimeout) * 1000
        $sseReq.ReadWriteTimeout = [Math]::Max(1, [int]$RequestTimeout) * 1000
        $sseReq.AllowWriteStreamBuffering = $false
        $sseReq.KeepAlive = $false
        foreach ($sseHeaderKey in @($RequestHeaders.Keys)) {
            try { $sseReq.Headers[[string]$sseHeaderKey] = [string]$RequestHeaders[$sseHeaderKey] } catch { }
        }
        $sseBody = [byte[]]$RequestBody
        $sseReq.ContentLength = $sseBody.Length
        $sseReqStream = $sseReq.GetRequestStream()
        $sseReqStream.Write($sseBody, 0, $sseBody.Length)
        $sseReqStream.Close()
        $sseResp = [System.Net.HttpWebResponse]$sseReq.GetResponse()
        $sseReader = New-Object System.IO.StreamReader($sseResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $sseContent = [System.Text.StringBuilder]::new()
        $sseReason = [System.Text.StringBuilder]::new()
        $sseToolAcc = @{}
        $sseFinish = $null
        $sseUsage = $null
        $sseTimings = $null
        $sseDegCheckEvery = 200
        $sseDegWindowSize = 50
        $sseDegMaxRepeats = 3
        $sseDegRepeatCount = 0
        $sseDegNextCheck = $sseDegCheckEvery
        $sseTokens = [System.Collections.Generic.List[string]]::new()
        $sseTranscriptEnc = New-Object System.Text.UTF8Encoding($false)
        $sseTfBuf = ''
        $sseTfFlushAt = 200
        while ($true) {
            $sseLine = $sseReader.ReadLine()
            if ($null -eq $sseLine) { break }
            if ([string]::IsNullOrWhiteSpace($sseLine)) { continue }
            if (-not $sseLine.StartsWith('data:')) { continue }
            $sseData = $sseLine.Substring(5).Trim()
            if ($sseData -eq '[DONE]') { break }
            try { $sseChunk = $sseData | ConvertFrom-Json } catch { continue }
            if ($null -ne $sseChunk.usage) { $sseUsage = $sseChunk.usage }
            if ($null -ne $sseChunk.timings) { $sseTimings = $sseChunk.timings }
            if ($null -eq $sseChunk.choices) { continue }
            foreach ($sseChoice in @($sseChunk.choices)) {
                if ($null -eq $sseChoice) { continue }
                if ($sseChoice.finish_reason) { $sseFinish = [string]$sseChoice.finish_reason }
                $sseDelta = $sseChoice.delta
                if ($null -eq $sseDelta) { continue }
                $ssePiece = ''
                if ($sseDelta.reasoning_content) {
                    $ssePiece += [string]$sseDelta.reasoning_content
                    $sseReason.Append([string]$sseDelta.reasoning_content) | Out-Null
                }
                if ($sseDelta.content) {
                    $ssePiece += [string]$sseDelta.content
                    $sseContent.Append([string]$sseDelta.content) | Out-Null
                }
                if ($ssePiece -ne '') {
                    $sseTfBuf += $ssePiece
                    while ($sseTfBuf.IndexOf("`n") -ge 0) {
                        $sseTfFi = $sseTfBuf.IndexOf("`n")
                        $sseTfOne = $sseTfBuf.Substring(0, $sseTfFi)
                        if ($sseTfOne.EndsWith("`r")) { $sseTfOne = $sseTfOne.Substring(0, $sseTfOne.Length - 1) }
                        $sseTfBuf = $sseTfBuf.Substring($sseTfFi + 1)
                        $sseTfStamp = Get-Date -Format 'HH:mm:ss'
                        [System.IO.File]::AppendAllText($TranscriptPath, ('[' + $sseTfStamp + '] #MODEL ' + $sseTfOne + "`n"), $sseTranscriptEnc)
                    }
                    if ($sseTfBuf.Length -ge $sseTfFlushAt) {
                        $sseTfStamp = Get-Date -Format 'HH:mm:ss'
                        [System.IO.File]::AppendAllText($TranscriptPath, ('[' + $sseTfStamp + '] #MODEL ' + $sseTfBuf + "`n"), $sseTranscriptEnc)
                        $sseTfBuf = ''
                    }
                    foreach ($sseTok in @($ssePiece -split '\s+')) {
                        if (-not [string]::IsNullOrWhiteSpace($sseTok)) { $sseTokens.Add($sseTok) }
                    }
                    if ($sseTokens.Count -ge $sseDegNextCheck) {
                        $sseDegNextCheck = $sseTokens.Count + $sseDegCheckEvery
                        $sseAll = $sseTokens.ToArray()
                        $sseC = $sseAll.Count
                        $sseLast = @($sseAll[($sseC - $sseDegWindowSize)..($sseC - 1)]) -join ([char]29)
                        $ssePrev = @($sseAll[($sseC - ($sseDegWindowSize * 2))..($sseC - $sseDegWindowSize - 1)]) -join ([char]29)
                        if ($sseLast -eq $ssePrev) {
                            $sseDegRepeatCount++
                            if ($sseDegRepeatCount -ge $sseDegMaxRepeats) {
                                throw 'MODEL_REQUEST_DEGENERATE_LOOP: generation entered a token repetition loop and was interrupted early.'
                            }
                        }
                        else { $sseDegRepeatCount = 0 }
                    }
                }
                if ($sseDelta.tool_calls) {
                    foreach ($sseToolDelta in @($sseDelta.tool_calls)) {
                        if ($null -eq $sseToolDelta) { continue }
                        $sseIdx = 0
                        if ($null -ne $sseToolDelta.index) { $sseIdx = [int]$sseToolDelta.index }
                        if (-not $sseToolAcc.ContainsKey($sseIdx)) {
                            $sseToolAcc[$sseIdx] = [pscustomobject]@{
                                id = ''
                                type = 'function'
                                function = [pscustomobject]@{ name = ''; arguments = '' }
                            }
                        }
                        $sseToolCur = $sseToolAcc[$sseIdx]
                        if ($sseToolDelta.id) { $sseToolCur.id = [string]$sseToolDelta.id }
                        if ($sseToolDelta.function) {
                            if ($sseToolDelta.function.name) { $sseToolCur.function.name += [string]$sseToolDelta.function.name }
                            if ($sseToolDelta.function.arguments) { $sseToolCur.function.arguments += [string]$sseToolDelta.function.arguments }
                        }
                    }
                }
            }
        }
        if ($sseTfBuf -ne '') {
            $sseTfStamp = Get-Date -Format 'HH:mm:ss'
            [System.IO.File]::AppendAllText($TranscriptPath, ('[' + $sseTfStamp + '] #MODEL ' + $sseTfBuf + "`n"), $sseTranscriptEnc)
            $sseTfBuf = ''
        }
        $sseToolCalls = $null
        if ($sseToolAcc.Count -gt 0) {
            $sseToolCalls = @($sseToolAcc.Keys | Sort-Object | ForEach-Object { $sseToolAcc[$_] })
        }
        $sseMessage = [pscustomobject]@{ role = 'assistant'; content = $sseContent.ToString() }
        if ($sseReason.Length -gt 0) {
            $sseMessage | Add-Member -MemberType NoteProperty -Name reasoning_content -Value $sseReason.ToString() -Force
        }
        if ($sseToolCalls) {
            $sseMessage | Add-Member -MemberType NoteProperty -Name tool_calls -Value $sseToolCalls -Force
        }
        $sseChoiceObj = [pscustomobject]@{ index = 0; message = $sseMessage; finish_reason = $sseFinish }
        $sseResult = [pscustomobject]@{ choices = @($sseChoiceObj) }
        if ($sseUsage) { $sseResult | Add-Member -MemberType NoteProperty -Name usage -Value $sseUsage -Force }
        if ($sseTimings) { $sseResult | Add-Member -MemberType NoteProperty -Name timings -Value $sseTimings -Force }
        return $sseResult
    }
    $resp = Invoke-WebRequest -Method Post -Uri $RequestUri -Headers $RequestHeaders -ContentType 'application/json; charset=utf-8' -Body $RequestBody -TimeoutSec $RequestTimeout -UseBasicParsing -ErrorAction Stop
    $stream = $resp.RawContentStream
    if ($stream.CanSeek) { $stream.Position = 0 }
    # Read the generation response incrementally (chunked) and watch for a token
    # repetition loop: if the same 50-token window repeats 3x in a row, abort early
    # instead of waiting for thousands of repeated tokens. Complements FIX04A
    # (time-based stall); does NOT replace it.
    $degCheckEvery = 200; $degWindowSize = 50; $degMaxRepeats = 3; $degRepeatCount = 0
    $tb = [System.Text.StringBuilder]::new()
    $tokens = [System.Collections.Generic.List[string]]::new()
    try {
        $readBuf = New-Object byte[] 16384
        while ($true) {
            $n = $stream.Read($readBuf, 0, $readBuf.Length)
            if ($n -le 0) { break }
            $chunkText = [System.Text.Encoding]::UTF8.GetString($readBuf, 0, $n)
            $tb.Append($chunkText) | Out-Null
            foreach ($tok in @($chunkText -split '\s+')) {
                if (-not [string]::IsNullOrWhiteSpace($tok)) { $tokens.Add($tok) }
            }
            if (($tokens.Count % $degCheckEvery -eq 0) -and $tokens.Count -ge ($degWindowSize * 2)) {
                $all = $tokens.ToArray(); $c = $all.Count
                $last50 = @($all[$c - $degWindowSize .. ($c - 1)]) -join ([char]29)
                $prev50 = @($all[$c - ($degWindowSize * 2) .. ($c - $degWindowSize - 1)]) -join ([char]29)
                if ($last50 -eq $prev50) {
                    $degRepeatCount++
                    if ($degRepeatCount -ge $degMaxRepeats) {
                        throw 'MODEL_REQUEST_DEGENERATE_LOOP: generation entered a token repetition loop and was interrupted early.'
                    }
                } else { $degRepeatCount = 0 }
            }
        }
    } catch {
        if ($_.Exception.Message -like 'MODEL_REQUEST_DEGENERATE_LOOP*') { throw }
        $tb.Clear()
        # Fallback: if chunked Read is unsupported, read the whole stream as before.
        if ($stream.CanSeek) { $stream.Position = 0 }
        $ms = New-Object System.IO.MemoryStream
        $stream.CopyTo($ms)
        $tb.Append([System.Text.Encoding]::UTF8.GetString($ms.ToArray()))
    }
    $text = $tb.ToString()
    return ($text | ConvertFrom-Json)
}
catch {
    $status = $null
    $errText = [string]$_.Exception.Message
    if ($_.Exception.Response) {
        try {
            $status = [int]$_.Exception.Response.StatusCode
            $respStream = $_.Exception.Response.GetResponseStream()
            if ($respStream.CanSeek) { $respStream.Position = 0 }
            $errMs = New-Object System.IO.MemoryStream
            $respStream.CopyTo($errMs)
            $errBytes = $errMs.ToArray()
            $decoded = [System.Text.Encoding]::UTF8.GetString($errBytes)
            if (-not [string]::IsNullOrWhiteSpace($decoded)) { $errText = $decoded }
        }
        catch { }
    }
    throw ('TEAMWORKAI_HTTP_ERROR: status={0}; detail={1}' -f $status, $errText)
}
'@
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $nextHeartbeat = [Math]::Max(5, [int]$script:ActivityHeartbeatSec)
    $effectiveStallTimeoutSec = [int]$StallTimeoutSec
    if ($effectiveStallTimeoutSec -gt 0) {
        $minStall = [Math]::Max(60, [int]$script:GenerationStallMinSec)
        $baseStall = [Math]::Max(0, [int]$script:GenerationStallBaseSec)
        $promptRate = [Math]::Max(1, [int]$script:GenerationStallPromptTokensPerSec)
        $completionRate = [Math]::Max(1, [int]$script:GenerationStallCompletionTokensPerSec)
        $estimatedStallSec = $baseStall + [int][Math]::Ceiling([double]$InputTokens / $promptRate) + [int][Math]::Ceiling([double]$MaxTokens / $completionRate)
        $effectiveStallTimeoutSec = [Math]::Min($effectiveStallTimeoutSec, [Math]::Max($minStall, $estimatedStallSec))
    }
    # TWAI-IDLE-WATCHDOG BEGIN: stall измеряет БЕЗДЕЙСТВИЕ (молчание), а не суммарное время запроса.
    # Каждую секунду меряем размер live_transcript.txt: если файл вырос - активный поток данных идёт,
    # таймер молчания сбрасывается. Если пути к транскрипту нет - откат на суммарное время (как раньше).
    $idleWatch = [Diagnostics.Stopwatch]::StartNew()
    $hasTranscriptWatch = -not [string]::IsNullOrWhiteSpace($TranscriptPath)
    $lastTranscriptLength = [long]0
    if ($hasTranscriptWatch) {
        try {
            if ([System.IO.File]::Exists($TranscriptPath)) {
                $lastTranscriptLength = (Get-Item -LiteralPath $TranscriptPath).Length
            }
        }
        catch {
            $hasTranscriptWatch = $false
        }
    }
    # TWAI-IDLE-WATCHDOG INIT END
    # TWAI-CHAT-CONTROL1: момент старта запроса. Команды чата, созданные раньше,
    # обрабатываются на границе раундов (Run.ps1) и не должны прерывать
    # только что начатый запрос, который уже содержит сообщения пользователя.
    $chatRequestStartedUtc = [DateTime]::UtcNow
    $async = $null
    try {
        $null = $worker.AddScript($workerScript).AddArgument($Uri).AddArgument($Headers).AddArgument($BodyBytes).AddArgument($TimeoutSec).AddArgument($TranscriptPath)
        $async = $worker.BeginInvoke()
        while (-not $async.IsCompleted) {
            $null = $async.AsyncWaitHandle.WaitOne(1000)
            $elapsed = [int][Math]::Floor($watch.Elapsed.TotalSeconds)
            if ($script:ActivityEnabled -and $script:ActivityConsoleEnabled) {
                Write-Progress -Id 17 -Activity ('TeamWorkAI | ' + $Model) -Status ('Ожидание генерации модели; прошло ' + $elapsed + ' сек.') -CurrentOperation ('Раунд ' + $Round + '. Router ждёт ответа модели.')
            }
            if ($elapsed -ge $nextHeartbeat) {
                Write-ActivityEvent -Actor router -Kind heartbeat -Round $Round -Quiet -Message ('Ожидание ответа от модели. Прошло ' + $elapsed + ' сек.; текущий stall-лимит ' + $effectiveStallTimeoutSec + ' сек.; router ждёт ответа модели.')
                $nextHeartbeat += [Math]::Max(5, [int]$script:ActivityHeartbeatSec)
            }
            # TWAI-IDLE-WATCHDOG TICK BEGIN: сброс таймера молчания при росте транскрипта.
            if ($hasTranscriptWatch) {
                try {
                    $currentTranscriptLength = [long]0
                    if ([System.IO.File]::Exists($TranscriptPath)) {
                        $currentTranscriptLength = (Get-Item -LiteralPath $TranscriptPath).Length
                    }
                    if ($currentTranscriptLength -gt $lastTranscriptLength) {
                        $lastTranscriptLength = $currentTranscriptLength
                        $idleWatch.Restart()
                    }
                }
                catch {
                    $hasTranscriptWatch = $false
                }
            }
            $idleSeconds = $elapsed
            if ($hasTranscriptWatch) {
                $idleSeconds = [int][Math]::Floor($idleWatch.Elapsed.TotalSeconds)
            }
            # TWAI-IDLE-WATCHDOG TICK END
            # TWAI-CHAT-CONTROL1 BEGIN: команды управления из чата (interrupt/stop).
            # Проверяем раз в секунду, пока идёт генерация. interrupt - прервать
            # генерацию, чтобы немедленно доставить новое сообщение пользователя
            # (стиль VS Code inline chat); stop - полностью остановить размышление
            # модели, диспетчер после этого поднимет следующую модель.
            if (-not [string]::IsNullOrWhiteSpace($ChatControlPath) -and
                (Get-Command -Name 'Read-TeamWorkAIChatControlCommands' -ErrorAction SilentlyContinue)) {
                $chatControlCommands = @()
                try {
                    $chatControlCommands = @(Read-TeamWorkAIChatControlCommands -ControlPath $ChatControlPath -RunId $ChatRunId -ModelDirLeaf $ChatModelDirLeaf -MinCreatedUtc $chatRequestStartedUtc)
                }
                catch {
                    $chatControlCommands = @()
                }
                if ($chatControlCommands.Count -gt 0) {
                    # Несколько команд за раз - применяется последняя (самое свежее
                    # действие пользователя: "Отправить" после "Стоп" или наоборот).
                    $chatControlAction = [string]($chatControlCommands[$chatControlCommands.Count - 1].action)
                    try { $worker.Stop() } catch { }
                    if ($chatControlAction -eq 'stop') {
                        # S4/STOPALL: scope=all - ставим общий флаг (общий scope с
                        # Run.ps1 через dot-source), очередь прервётся после этой модели.
                        $chatControlScope = ''
                        try {
                            $chatControlScope = [string]($chatControlCommands[$chatControlCommands.Count - 1].scope)
                        }
                        catch { }
                        if ($chatControlScope -eq 'all') { $script:ChatStopAllRequested = $true }
                        throw 'MODEL_REQUEST_STOPPED_BY_USER: размышление модели остановлено пользователем из чата.'
                    }
                    throw 'MODEL_REQUEST_INTERRUPTED_BY_USER: генерация прервана пользователем из чата для немедленной доставки сообщения.'
                }
            }
            # TWAI-CHAT-CONTROL1 END
            if ($effectiveStallTimeoutSec -gt 0 -and $idleSeconds -gt $effectiveStallTimeoutSec) {
                try { $worker.Stop() } catch { }
                if ($hasTranscriptWatch) {
                    throw ('MODEL_REQUEST_STALLED: молчание модели (нет новых данных в транскрипте) превысило лимит {0} сек. (idle limit; hard cap={1}); активный поток остановлен.' -f $effectiveStallTimeoutSec, $StallTimeoutSec)
                }
                throw ('MODEL_REQUEST_STALLED: ожидание превысило лимит в {0} сек. (adaptive limit; hard cap={1}); модель не ответила вовремя.' -f $effectiveStallTimeoutSec, $StallTimeoutSec)
            }
            if ($elapsed -gt ($TimeoutSec + 15)) {
                try { $worker.Stop() } catch { }
                throw ('MODEL_REQUEST_TIMEOUT: запрос не уложился в общий таймаут {0} сек.' -f $TimeoutSec)
            }
        }
        $output = @($worker.EndInvoke($async))
        if ($worker.Streams.Error.Count -gt 0) {
            $errorText = ($worker.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
            throw $errorText
        }
        if ($output.Count -lt 1) { throw 'EMPTY_HTTP_RESPONSE: Invoke-RestMethod вернул пустой ответ модели.' }
        return $output[0]
    }
    finally {
        $watch.Stop()
        try { Write-Progress -Id 17 -Activity 'TeamWorkAI' -Completed } catch { }
        if ($worker) { try { $worker.Dispose() } catch { } }
    }
}

function Test-TeamWorkAIMayaFalseRefusal {
    param(
        [string]$Text
    )

    $value = [string]$Text
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $false
    }

    $normalized = ($value -replace '[\r\n]+', ' ')
    $normalized = ($normalized -replace '\s+', ' ').Trim()

    $correctContractPatterns = @(
        '(?i)restrictions apply only to (?:disk )?file mutations',
        '(?i)do not block launching Maya',
        '(?i)not an application-execution sandbox',
        '(?i)identical permission to launch',
        '(?i)Maya tools are enabled in DEV, AUDIT and ACT',
        '(?i)Profile changes workspace file-write policy only'
    )

    foreach ($p in $correctContractPatterns) {
        if ($normalized -match $p) {
            return $false
        }
    }

    $runnerGuardPatterns = @(
        '(?i)TOOL_REJECTED',
        '(?i)maya_repeat_loop',
        '(?i)Maya tools are disabled for this model run',
        '(?i)dispatcher (?:has )?disabled',
        '(?i)MAYA_START_FAILED',
        '(?i)MAYA_PORT_HANDSHAKE_FAILED',
        '(?i)MAYA_CONNECT',
        '(?i)MAYA_PROCESS_EXITED',
        '(?i)MAYA_SESSION',
        '(?i)MAYA_VERIFICATION_FAILED',
        '(?i)MAYA_BATCH_PROCESS_FAILED',
        '(?i)MAYA_RESULT_MISSING',
        '(?i)MAYA_RESULT_INVALID_JSON'
    )

    foreach ($p in $runnerGuardPatterns) {
        if ($normalized -match $p) {
            return $false
        }
    }

    $mayaTerms = '(?:Maya|GUI|сцена|Maya GUI|maya\.exe|mayapy|mayabatch|maya_start|maya_status|maya_command|maya_batch|commandPort|scene verification|scene node|attribute|buildMeMainWindow|MAYA_VERIFICATION|HEAD_MSG)'
    $profileTerms = '(?:DEV|AUDIT|development|audit|профиль(?:а)? (?:DEV|AUDIT)|режим(?:а|ы)|profile)'
    $refusalTerms = '(?:cannot|can.t|not allowed|forbidden|prohibited|unable|must not|may not|restricted|disabled|blocked|нельзя|запрещено|не могу|не разрешено|запрещается|не допускается|не позволено|отключено|недоступно|запрещён в ACT|нельзя ACT|запрещён запуск в ACT)'

    $patterns = @(
        ('(?i)\b' + $profileTerms + '\b.{0,180}\b' + $refusalTerms + '\b.{0,180}\b' + $mayaTerms + '\b'),
        ('(?i)\b' + $mayaTerms + '\b.{0,180}\b' + $refusalTerms + '\b.{0,180}\b' + $profileTerms + '\b'),
        ('(?i)\b(?:requires|need|only)\b.{0,80}\bACT\b.{0,120}\b' + $mayaTerms + '\b'),
        ('(?i)\b' + $profileTerms + '\b.{0,120}\b(?:forbid|prohibit|restrict|disable|block|не разрешается|запрещено|недоступно)\b.{0,120}\b' + $mayaTerms + '\b')
    )

    foreach ($p in $patterns) {
        if ($normalized -match $p) {
            return $true
        }
    }

    return $false
}

function Get-TeamWorkAIMayaExecutionCorrectionText {
    $lines = @(
        'DISPATCHER MAYA EXECUTION CORRECTION:',
        'Your previous statement incorrectly treated DEV/AUDIT as forbidding Maya execution.',
        'This is a dispatcher-contract violation.',
        '',
        'DEV, AUDIT and ACT have identical permission to launch and operate:',
        '- PowerShell 5.1',
        '- cmd.exe',
        '- installed executables',
        '- mayapy.exe',
        '- mayabatch.exe',
        '- Maya GUI / maya.exe',
        '- maya_start',
        '- maya_status',
        '- maya_command',
        '- maya_batch',
        '- MEL',
        '- Maya Python API 1.0 / 2.0',
        '',
        'Profile restrictions apply ONLY to disk file mutations:',
        '- ACT may mutate files inside its isolated per-model workspace copy.',
        '- DEV and AUDIT may create, edit, overwrite or delete files ONLY under tmp/ inside the active workspace.',
        '',
        'Maya in-memory scene manipulation, Maya GUI launch, Maya command execution and Maya batch execution are not project-file mutations.',
        '',
        'If the task requires GUI behavior, HEAD_MSG verification, viewport/shelf/window behavior, commandPort behavior, or real Maya scene state, you must launch Maya tools now.',
        '',
        'If you previously received a runner guard such as TOOL_REJECTED, maya_repeat_loop, MAYA_START_FAILED, MAYA_PORT_HANDSHAKE_FAILED, or Maya tools disabled by dispatcher, state that exact runner reason. Do not blame DEV/AUDIT.',
        '',
        'Continue with the required Maya verification or provide exact tool/error evidence. Do not write that DEV/AUDIT forbids Maya.'
    )
    return ($lines -join [Environment]::NewLine)
}

function Get-TaskTextEncodingDiagnostics {
    param([string]$Text, [string]$Source = 'task')
    $value = [string]$Text
    $nulCount         = [regex]::Matches($value, "`0").Count
    $replacementCount = [regex]::Matches($value, [string][char]0xFFFD).Count
    $controlCount     = [regex]::Matches($value, '[\x01-\x08\x0B\x0C\x0E-\x1F]').Count
    $cyrillicCount    = [regex]::Matches($value, '[\u0400-\u04FF]').Count

    # Детерминированный тест mojibake вместо эвристики по букве "а".
    # Кракозябры обратимы: cp1251 -> байты -> строгий UTF-8 даёт читаемый русский.
    # Чистый русский строгий UTF-8-декодер не пропустит -> catch -> не mojibake.
    $mojibakePairs  = 0
    $mojibakeRuns   = 0
    $likelyMojibake = $false
    $recovered      = $null
    try {
        $cp1251 = [System.Text.Encoding]::GetEncoding(1251,
                    [System.Text.EncoderFallback]::ExceptionFallback,
                    [System.Text.DecoderFallback]::ExceptionFallback)
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $recovered  = $strictUtf8.GetString($cp1251.GetBytes($value))
        if ($recovered -ne $value -and [regex]::IsMatch($recovered, '[\u0400-\u04FF]')) {
            $likelyMojibake = $true
            $mojibakeRuns   = 1
            $mojibakePairs  = [Math]::Max(0, $cyrillicCount - ([regex]::Matches($recovered, '[\u0400-\u04FF]').Count))
        }
    }
    catch { }

    $mojibakeRatio = $mojibakePairs / [double][Math]::Max(1, $cyrillicCount)

    $issues = [System.Collections.Generic.List[string]]::new()
    if ($nulCount -gt 0)         { $issues.Add(('NUL characters: {0}' -f $nulCount)) }
    if ($replacementCount -gt 0) { $issues.Add(('Unicode replacement characters: {0}' -f $replacementCount)) }
    if ($controlCount -gt 0)     { $issues.Add(('Unexpected control characters: {0}' -f $controlCount)) }
    if ($likelyMojibake)         { $issues.Add(('Confirmed UTF-8/Windows-1251 mojibake (reversible round-trip): {0} markers; ratio={1:P1}' -f $mojibakePairs, $mojibakeRatio)) }

    return [pscustomobject]@{
        Source                      = $Source
        Length                      = $value.Length
        CyrillicCharacters          = $cyrillicCount
        CyrillicRatio               = ($cyrillicCount / [double][Math]::Max(1, $value.Length))
        NulCharacters               = $nulCount
        ReplacementCharacters       = $replacementCount
        UnexpectedControlCharacters = $controlCount
        MojibakeMarkers             = $mojibakePairs
        MojibakeRuns                = $mojibakeRuns
        MojibakeRatio               = $mojibakeRatio
        IsLikelyMojibake            = [bool]$likelyMojibake
        IsClean                     = ($issues.Count -eq 0)
        Issues                      = $issues.ToArray()
    }
}

function Assert-TaskTextEncodingIntegrity {
    param([string]$Text, [string]$Source = 'task', [string]$EncodingName = 'unknown')
    $diagnostics = Get-TaskTextEncodingDiagnostics -Text $Text -Source $Source
    if (-not $diagnostics.IsClean) {
        $issueText = $diagnostics.Issues -join '; '
        throw ("TASK_ENCODING_INVALID: task text from '{0}' decoded as {1} is not safe to send to models: {2}. The prompt was NOT sent. Do not merely re-save mojibake as UTF-8: restore the original readable Russian text, save it as UTF-8 with BOM, and restart. For console paste, restart the console in UTF-8 and paste again. NUL/control characters are never silently removed." -f $Source, $EncodingName, $issueText)
    }
    return $diagnostics
}

function Show-TaskPromptPreview {
    # Informational preview only (2.7.3): no console confirmation is requested;
    # unattended runs stop on validation errors instead of waiting for input.
    param([string]$Text, [string]$Source, [string]$Location, [string]$EncodingName)
    $diagnostics = Assert-TaskTextEncodingIntegrity -Text $Text -Source $Location -EncodingName $EncodingName
    Write-Host ''
    Write-Host ('=' * 72) -ForegroundColor Cyan
    Write-Host 'Предпросмотр первичного промпта перед отправкой' -ForegroundColor Cyan
    Write-Host ("Источник: {0} | {1} | encoding={2}" -f $Source, $Location, $EncodingName) -ForegroundColor Cyan
    Write-Host ("Размер: {0} | Кириллица: {1} | NUL: {2} | mojibake-маркеры: {3}" -f $diagnostics.Length, $diagnostics.CyrillicCharacters, $diagnostics.NulCharacters, $diagnostics.MojibakeMarkers) -ForegroundColor Green
    if ($diagnostics.CyrillicCharacters -eq 0 -and $Text.Length -ge 8) {
        Write-Host 'Предупреждение: кириллица не найдена. Если задача должна быть на русском, пересохраните файл в правильной кодировке; запуск продолжится в текущем виде.' -ForegroundColor Yellow
    }
    elseif ($Text.Length -ge 100 -and $diagnostics.CyrillicRatio -lt 0.01) {
        Write-Host 'Предупреждение: доля кириллицы ниже ожидаемой для русскоязычной задачи; возможно, кодировка неверная.' -ForegroundColor Yellow
    }
    Write-Host '----- первые символы промпта, которые отправляются модели -----' -ForegroundColor DarkGray
    $previewLimit = 2400
    if ($Text.Length -le $previewLimit) { Write-Host $Text -ForegroundColor White }
    else {
        Write-Host $Text.Substring(0, $previewLimit) -ForegroundColor White
        Write-Host ("... [промпт обрезан; всего будет отправлено {0} символов]" -f $Text.Length) -ForegroundColor DarkGray
    }
    Write-Host '----- конец предпросмотра -----' -ForegroundColor DarkGray
    return $diagnostics
}

function Get-DeclaredTaskFilesText {
    param(
        [string[]]$Paths,
        [string]$RootPath
    )
    $builder = New-Object Text.StringBuilder
    $totalChars = 0
    $seen = @{}
    foreach ($declaredPath in @($Paths)) {
        if ([string]::IsNullOrWhiteSpace([string]$declaredPath)) { continue }
        $pathText = [string]$declaredPath
        $candidate = if ([IO.Path]::IsPathRooted($pathText)) { $pathText } else { Join-Path $RootPath $pathText }
        $full = Get-NormalizedFullPath -Path $candidate
        if (-not (Test-PathInside -Candidate $full -Base $RootPath)) {
            throw "TASK_FILE_OUTSIDE_ROOT: $pathText"
        }
        Assert-NoReparsePath -Path $full -Boundary $RootPath
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "TASK_FILE_NOT_FOUND: $pathText"
        }
        $key = $full.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $item = Get-Item -LiteralPath $full -Force
        if ($item.Length -gt 5000000) {
            throw "TASK_FILE_TOO_LARGE: $pathText exceeds 5 MB. Keep task briefs concise and let the agent read source files through tools."
        }
        $ext = [IO.Path]::GetExtension($full).ToLowerInvariant()
        if ($ext -in @('.exe','.dll','.pyd','.pyc','.pyo','.png','.jpg','.jpeg','.webp','.gif','.ico','.zip','.7z','.rar','.pdf','.mp4','.mb','.fbx','.obj')) {
            throw "TASK_FILE_BINARY: $pathText is not a supported text task file."
        }
        $file = Read-TextFileRaw -Path $full
        $null = Assert-TaskTextEncodingIntegrity -Text $file.Text -Source $pathText -EncodingName $file.EncodingName
        if ($file.Text.Length -gt $MaxTaskFileChars) {
            throw "TASK_FILE_TEXT_TOO_LARGE: $pathText exceeds $MaxTaskFileChars characters."
        }
        $totalChars += $file.Text.Length
        if ($totalChars -gt $MaxTaskFilesTotalChars) {
            throw "TASK_FILES_TOTAL_TOO_LARGE: declared task files exceed $MaxTaskFilesTotalChars characters."
        }
        $relative = $full.Substring((Get-NormalizedFullPath -Path $RootPath).Length).TrimStart([char[]]@('\','/'))
        [void]$builder.AppendLine('')
        [void]$builder.AppendLine(('----- BEGIN DECLARED TASK FILE: ' + $relative + ' -----'))
        [void]$builder.AppendLine($file.Text)
        [void]$builder.AppendLine(('----- END DECLARED TASK FILE: ' + $relative + ' -----'))
    }
    return $builder.ToString().Trim()
}

function Test-TeamWorkAIMojibakeText {
    # TWAI-ENCODING-GATE1 (S3): corrupted input detection. A Windows-1251 body
    # sent as UTF-8 turns Cyrillic into '?' runs; a mixed-up decode leaves
    # ghost sequences (UTF-8 Cyrillic bytes read as CP1251: two bytes "D0 B5"
    # become one Cyrillic letter followed by a Latin/Symbol tail).
    # Order matters: signal B runs BEFORE the live-Cyrillic pass because
    # mojibake itself contains Cyrillic letters (Р/С).
    # Reject on: (A) >=5 '?' AND >=20% of length AND zero Cyrillic letters;
    # (B) >=3 "ghost tails" - uppercase Р/С immediately followed by a
    # non-Cyrillic, non-space character (impossible in normal Russian).
    # English questions and mixed EN/RU text pass: (A) needs zero Cyrillic
    # and >=20% '?', (B) needs 3 ghost tails which normal text lacks.
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Text
    )
    if ([string]::IsNullOrEmpty($Text)) { return $false }
    # Signal B first: ghost tails "Р"/"С" + non-Cyrillic non-space.
    # In real Russian Р/С are always followed by a Cyrillic letter or a space.
    $ghostCount = ([regex]::Matches($Text, '[\u0420\u0421][^\s\u0410-\u044F\u0401\u0451]')).Count
    if ($ghostCount -ge 3) { return $true }
    # Live Cyrillic elsewhere = the message decoded correctly -> pass.
    if ($Text -match '[\u0410-\u044F\u0401\u0451]') { return $false }
    # Signal A: flood of '?' with no Cyrillic at all.
    $qCount = ([regex]::Matches($Text, '\?')).Count
    if ($qCount -ge 5 -and $Text.Length -gt 0 -and (($qCount * 100) / $Text.Length -ge 20)) {
        return $true
    }
    return $false
}

function Get-PrimaryTaskInput {
    # 2.7.3 single-field contract: exactly one primary source.
    # $TaskFile non-empty -> file task; otherwise $Task non-empty -> inline
    # task. Both empty or both set stop the run before any model starts.
    param(
        [string]$InlineText,
        [string]$FilePath,
        [string]$RootPath
    )

    $hasInline = -not [string]::IsNullOrWhiteSpace($InlineText)
    $hasFile = -not [string]::IsNullOrWhiteSpace($FilePath)
    if ($hasInline -and $hasFile) {
        throw 'TASK_INPUT_CONFLICT: $Task and $TaskFile are both set. Exactly one primary task source is allowed; clear one of them. Models were not started.'
    }
    if (-not $hasInline -and -not $hasFile) {
        throw 'TASK_INPUT_NOT_SET: neither $Task nor $TaskFile is set. Set exactly one primary task source in the script configuration. Models were not started.'
    }

    if ($hasFile) {
        $candidate = if ([IO.Path]::IsPathRooted($FilePath)) { $FilePath } else { Join-Path $RootPath $FilePath }
        $full = Get-NormalizedFullPath -Path $candidate
        if (-not (Test-PathInside -Candidate $full -Base $RootPath)) {
            throw "TASK_FILE_OUTSIDE_ROOT: $FilePath"
        }
        Assert-NoReparsePath -Path $full -Boundary $RootPath
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "TASK_FILE_NOT_FOUND: $FilePath"
        }
        $item = Get-Item -LiteralPath $full -Force
        if ($item.Length -gt 5000000) {
            throw "TASK_FILE_TOO_LARGE: $FilePath exceeds 5 MB. Keep task instructions concise and let the agent inspect source files through tools."
        }
        $ext = [IO.Path]::GetExtension($full).ToLowerInvariant()
        if ($ext -in @('.exe','.dll','.pyd','.pyc','.pyo','.png','.jpg','.jpeg','.webp','.gif','.ico','.zip','.7z','.rar','.pdf','.mp4','.mb','.fbx','.obj')) {
            throw "TASK_FILE_BINARY: $FilePath is not a supported text task file."
        }

        $fileData = Read-TextFileRaw -Path $full -EncodingName $TaskFileEncoding
        $encodingInfo = [pscustomobject]@{ Encoding = $fileData.Encoding; Name = $fileData.EncodingName }
        $taskText = $fileData.Text.Trim()
        if ($taskText.Length -gt $MaxTaskFileChars) {
            throw "TASK_FILE_TEXT_TOO_LARGE: $FilePath exceeds $MaxTaskFileChars characters."
        }
        if ([string]::IsNullOrWhiteSpace($taskText)) {
            throw "TASK_FILE_EMPTY: $FilePath contains no task text."
        }
        $nulCount = $taskText.Length - $taskText.Replace([string][char]0, '').Length
        if ($nulCount -gt 0) {
            throw ("TASK_FILE_CONTAINS_NUL: detected {0} actual NUL character(s) in '{1}' decoded as {2}. Re-save the file as UTF-8 with BOM (recommended) or UTF-16 with a BOM. File contents are not modified automatically." -f $nulCount, $FilePath, $encodingInfo.Name)
        }
        $null = Assert-TaskTextEncodingIntegrity -Text $taskText -Source $FilePath -EncodingName $encodingInfo.Name
        $relative = $full.Substring((Get-NormalizedFullPath -Path $RootPath).Length).TrimStart([char[]]@('\','/'))
        return [pscustomobject]@{
            Text = $taskText
            Source = 'file'
            Location = $relative
            Encoding = $encodingInfo.Name
        }
    }

    $inline = ([string]$InlineText).Trim()
    if ($inline.Length -gt $MaxTaskFilesTotalChars) {
        throw "TASK_INLINE_TOO_LARGE: inline task exceeds $MaxTaskFilesTotalChars characters. Use $TaskFile for a large task."
    }
    $nulCount = $inline.Length - $inline.Replace([string][char]0, '').Length
    if ($nulCount -gt 0) {
        throw ("TASK_INLINE_CONTAINS_NUL: detected {0} NUL character(s) in static `$Task. Remove hidden characters from the script configuration." -f $nulCount)
    }
    $null = Assert-TaskTextEncodingIntegrity -Text $inline -Source 'inline $Task' -EncodingName 'PowerShell script string'
    return [pscustomobject]@{
        Text = $inline
        Source = 'inline'
        Location = 'USER CONFIG: $Task'
        Encoding = 'PowerShell script string'
    }
}

function Get-ObjectValue {
    # FIX (PLAN-fix-maya-shot-args / D5): keys of a Hashtable/OrderedDictionary
    # are NOT exposed through PSObject.Properties (same note as Get-MessageField
    # below). Internal callers pass @{...} literals (maya_shot builds
    # @{ code = $py; ... } for Invoke-MayaCommandTool), so a present dictionary
    # key must be read directly; an absent key keeps the Default semantics.
    param([object]$Object, [string]$Name, [object]$Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Get-MessageField {
    # History messages are hashtables; PSObject.Properties does not expose
    # hashtable keys, so message fields MUST be read through this helper.
    param([object]$Message, [string]$Name, [object]$Default = $null)
    if ($null -eq $Message) { return $Default }
    if ($Message -is [System.Collections.IDictionary]) {
        if ($Message.Contains($Name)) { return $Message[$Name] }
        return $Default
    }
    $property = $Message.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Test-PseudoToolCallContent {
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return [regex]::IsMatch($Text, '(?is)<\s*(?:tool_call|function_call)\b')
}

# === SANITIZE LLM PATH ===
# Normalize common JSON-escaped path characters before passing paths to file tools.
function Sanitize-LLMPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }

    # JSON escape sequences may already have been decoded into control characters.
    # On Windows, path components cannot contain these characters, so restore the
    # escaped separator and its original first letter instead of silently losing it.
    $Path = $Path.Replace([string][char]0x08, '/b')
    $Path = $Path.Replace([string][char]0x0C, '/f')
    $Path = $Path.Replace([string][char]0x0A, '/n')
    $Path = $Path.Replace([string][char]0x0D, '/r')
    $Path = $Path.Replace([string][char]0x09, '/t')
    $Path = $Path.Replace([string][char]0x0B, '/v')

    # Reject control characters that cannot be reconstructed safely.
    $remainingControl = [regex]::Match($Path, '[\x00-\x1F]')
    if ($remainingControl.Success) {
        $code = [int][char]$remainingControl.Value[0]
        throw ("PATH_CONTROL_CHARACTER_UNRECOVERABLE: path contains U+{0:X4}. Resend the path with forward slashes, for example py/forward.py." -f $code)
    }

    $Path = $Path -replace '\\', '/'
    $Path = $Path -replace '/+', '/'
    $Path = $Path.Trim('/')
    return $Path
}

function Get-NormalizedFullPath {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $pathRoot = [System.IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $pathRoot.Length) {
        $full = $full.TrimEnd([char[]]@('\', '/'))
    }
    return $full
}

function Get-CanonicalDirectory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Директория не существует: $Path"
    }
    $full = Get-NormalizedFullPath -Path $Path
    if ([string]::IsNullOrWhiteSpace($full)) { throw 'Пустой путь к директории.' }
    return $full
}

function Test-PathInside {
    param([string]$Candidate, [string]$Base)
    $baseFull = Get-NormalizedFullPath -Path $Base
    $candidateFull = Get-NormalizedFullPath -Path $Candidate
    if ($candidateFull.Equals($baseFull, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    $separator = [System.IO.Path]::DirectorySeparatorChar
    $prefix = $baseFull
    if (-not $prefix.EndsWith([string]$separator)) { $prefix += $separator }
    return $candidateFull.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoReparsePath {
    param([string]$Path, [string]$Boundary)
    $base = Get-NormalizedFullPath -Path $Boundary
    $full = Get-NormalizedFullPath -Path $Path
    if (-not (Test-PathInside -Candidate $full -Base $base)) {
        throw "Путь для активной рабочей области: $Path"
    }
    $current = $full
    while ($true) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Путь через reparse point запрещён: $current"
            }
        }
        if ($current.Equals($base, [StringComparison]::OrdinalIgnoreCase)) { break }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current -or -not (Test-PathInside -Candidate $parent -Base $base)) { break }
        $current = Get-NormalizedFullPath -Path $parent
    }
}

function Resolve-ActivePath {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$AllowRoot,
        [switch]$MustExist
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Путь не может быть пустым.' }
    $base = Get-NormalizedFullPath -Path $script:ActiveWorkspaceRoot
    if ([System.IO.Path]::IsPathRooted($Path)) {
        $candidate = Get-NormalizedFullPath -Path $Path
        $sourceRoot = Get-NormalizedFullPath -Path $script:CanonicalRoot
        # B1: путь, уже лежащий внутри активной рабочей области (сама песочница или
        # её дети), ремапить НЕЛЬЗЯ - в ACT каталог runs\ физически находится внутри
        # CanonicalRoot, и старое условие ремапило корень песочницы саму в себя
        # (двойной несуществующий путь -> ложный отказ "Путь не существует").
        if ((-not (Test-PathInside -Candidate $candidate -Base $base)) -and (-not $base.Equals($sourceRoot, [StringComparison]::OrdinalIgnoreCase)) -and (Test-PathInside -Candidate $candidate -Base $sourceRoot)) {
            $relativeSourcePath = $candidate.Substring($sourceRoot.Length).TrimStart([char[]]@('\', '/'))
            $candidate = Join-Path $base $relativeSourcePath
        }
    }
    else {
        $candidate = Join-Path $base $Path
    }
    $full = Get-NormalizedFullPath -Path $candidate
    $isRoot = $full.Equals($base, [StringComparison]::OrdinalIgnoreCase)
    if ((-not (Test-PathInside -Candidate $full -Base $base)) -or ($isRoot -and -not $AllowRoot)) {
        throw "Граница рабочей области: путь выходит за пределы активной рабочей области: $Path"
    }
    Assert-NoReparsePath -Path $full -Boundary $base
    if ($MustExist -and -not (Test-Path -LiteralPath $full)) { throw "Путь не существует: $Path" }
    return $full
}

function Assert-WorkspaceMutationAllowed {
    param([string]$FullPath, [string]$Operation = 'modify')
    $relative = Get-ActiveRelativePath -FullPath $FullPath
    $normalized = $relative.Replace('/', '\').TrimStart('\')
    # pybm, dll, hash and __pycache__ are visible for listing and
    # reading but read-only in EVERY profile, including act (silent-regression fix).
    $pathSegs = @($normalized -split '\\')
    foreach ($segName in $pathSegs) {
        if ($segName -ieq '__pycache__') {
            throw ("READ_ONLY_DIR: {0} is denied for {1}; __pycache__ is read-only in every profile." -f $relative, $Operation)
        }
    }
    foreach ($roDir in @('pybm', 'dll', 'hash')) {
        if ($pathSegs.Count -gt 0 -and $pathSegs[0] -ieq $roDir) {
            throw ("READ_ONLY_DIR: {0} is denied for {1}; the {2}/ directory is read-only in every profile." -f $relative, $Operation, $roDir)
        }
    }
    if ($RunProfile -eq 'act') { return }
    if ($normalized -ieq 'tmp' -or $normalized.StartsWith('tmp\', [StringComparison]::OrdinalIgnoreCase)) { return }
    # The denial names the offending path and states the tmp/ rights
    # explicitly. The old wording ("permitted only under tmp/") was misread by a
    # model as "tmp/ is not permitted" - it had tried to delete a ROOT file named
    # tmp_curl_openssl.html (tmp_ prefix is not the tmp/ directory).
    throw ("WORKSPACE_MUTATION_DENIED: {0} denied for path '{1}' in {2}. Everything UNDER tmp/ (the tmp/ directory itself and its children) may be freely created, edited and deleted in this profile; only paths OUTSIDE tmp/ are read-only. A root file whose name merely starts with 'tmp_' is NOT under tmp/." -f $Operation, $normalized, $RunProfile.ToUpperInvariant())
}

function Get-ActiveRelativePath {
    param([string]$FullPath)
    $base = Get-NormalizedFullPath -Path $script:ActiveWorkspaceRoot
    $full = Get-NormalizedFullPath -Path $FullPath
    if ($full.Equals($base, [StringComparison]::OrdinalIgnoreCase)) { return '.' }
    return $full.Substring($base.Length).TrimStart([char[]]@('\', '/'))
}

function Test-GeneratedRelativePath {
    param([string]$RelativePath, [switch]$IncludeTemp)
    $p = $RelativePath.Replace('/', '\').TrimStart('\')
    $parts = @($p -split '\\')
    if (-not $IncludeTemp -and $parts.Count -gt 0 -and $parts[0] -ieq 'tmp') { return $true }
    if ($parts -contains '.git') { return $true }
    # TWAI-RUNTIME-ROOT1: блокировка строится от вычисляемого runtime root
    # (относительный суффикс внутри workspace; при env-переопределении вне
    # workspace относительных совпадений нет по определению).
    $twaiRuntimeRel = Get-TeamWorkAIRuntimeRootRelative -WorkspaceRootPath ([string]$script:CanonicalRoot)
    $blocked = @('memory-bank\act')
    if (-not [string]::IsNullOrWhiteSpace($twaiRuntimeRel)) { $blocked = @(($twaiRuntimeRel + '\runs'), 'memory-bank\act') }
    foreach ($root in $blocked) {
        if ($p.Equals($root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($p.StartsWith(($root + '\'), [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-GeneratedReportPath {
    param([string]$RelativePath)
    $p = $RelativePath.Replace('/', '\').TrimStart('\')
    $twaiRuntimeRel = Get-TeamWorkAIRuntimeRootRelative -WorkspaceRootPath ([string]$script:CanonicalRoot)
    $blocked = @('memory-bank\act')
    if (-not [string]::IsNullOrWhiteSpace($twaiRuntimeRel)) { $blocked = @(($twaiRuntimeRel + '\runs'), 'memory-bank\act') }
    foreach ($root in $blocked) {
        if ($p.Equals($root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($p.StartsWith(($root + '\'), [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-TeamWorkAIReadableImagePath {
    # TWAI-VISION-SHOTS2 (V3): single source of truth for "this path is an
    # image the model may read visually". Accepted (tmp/ is the agent
    # sandbox - the model fully owns it, a wrong path costs nothing):
    #   - any image anywhere under tmp/ (run screenshots, files written by
    #     the model, probes);
    #   - any image directly in the workspace-root screenshots/ folder.
    # Project assets and excluded directories keep the normal
    # masks/BINARY_FILE/EXCLUDED_BY_CONFIG rules untouched.
    param([string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }
    $p = ([string]$RelativePath).Replace('\', '/').Trim('/').ToLowerInvariant()
    if ($p -notmatch '^(tmp/|screenshots/)') { return $false }
    $sImgExt = [System.IO.Path]::GetExtension($p)
    return ($sImgExt -in @('.png', '.jpg', '.jpeg', '.webp', '.gif', '.ico', '.bmp', '.tga'))
}

function Get-TeamWorkAIRunScreenshotsRelPath {
    # TWAI-RUNFOLDER1: relative forward-slash path of THIS run's personal
    # screenshots folder (runs/<run_id>/<model>/screenshots under tmp/).
    # Worker/lib sessions without ActiveModelOutput fall back to the shared
    # folder. Consumed by the system prompt and the search tool schema, so
    # the model never has to guess where to store manual PNGs.
    $out = [string]$script:ActiveModelOutput
    if ([string]::IsNullOrWhiteSpace($out)) { return 'tmp/teamworkai/screenshots' }
    $shots = Join-Path $out 'screenshots'
    try {
        $root = [string]$script:ActiveWorkspaceRoot
        if (-not [string]::IsNullOrWhiteSpace($root)) {
            $rootNorm = [System.IO.Path]::GetFullPath($root).TrimEnd('\')
            $shotsNorm = [System.IO.Path]::GetFullPath($shots)
            if ($shotsNorm.StartsWith(($rootNorm + '\'), [StringComparison]::OrdinalIgnoreCase)) {
                return ($shotsNorm.Substring($rootNorm.Length + 1)).Replace('\', '/')
            }
        }
    }
    catch { }
    return ($shots.Replace('\', '/'))
}

function Test-ExcludedRelativePath {
    param([string]$RelativePath, [switch]$IsDirectory)
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }
    $p = ([string]$RelativePath).Replace('\', '/').Trim('/')
    if ($p -eq '' -or $p -eq '.') { return $false }
    $parts = @($p -split '/')
    $leaf = $parts[$parts.Count - 1]

    $dirParts = @()
    if ($IsDirectory) { $dirParts = $parts }
    elseif ($parts.Count -gt 1) { $dirParts = $parts[0..($parts.Count - 2)] }

    foreach ($d in $ExcludeDirs) {
        if ([string]::IsNullOrWhiteSpace($d)) { continue }
        $norm = ([string]$d).Replace('\', '/').Trim('/')
        if ($norm -eq '') { continue }
        if ($norm.IndexOf('/') -ge 0) {
            if ($p.Equals($norm, [StringComparison]::OrdinalIgnoreCase)) { return $true }
            if ($p.StartsWith(($norm + '/'), [StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        else {
            foreach ($seg in $dirParts) { if ($seg -ieq $norm) { return $true } }
        }
    }

    foreach ($f in $ExcludeFiles) {
        if ([string]::IsNullOrWhiteSpace($f)) { continue }
        $norm = ([string]$f).Replace('\', '/').TrimStart('/')
        if ($norm.IndexOf('/') -ge 0) {
            if ($p.Equals($norm, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        elseif ($leaf -ieq $norm) { return $true }
    }

    foreach ($m in $ExcludePatterns) {
        if ([string]::IsNullOrWhiteSpace($m)) { continue }
        if ($leaf -like ([string]$m)) {
            # TWAI-VISION-SHOTS2 (V3): images under tmp/ and in the root
            # screenshots/ folder are exempt from image masks (full relative
            # path check); project images stay excluded.
            if (Test-TeamWorkAIReadableImagePath -RelativePath $p) { continue }
            return $true
        }
    }
    return $false
}

# ============================ STACK PRESET TOOLS ============================
function Get-StackPreset {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -ieq 'full') { return $null }
    if (-not $StackPresets.ContainsKey($Name)) { throw ("UNKNOWN_STACK_PRESET: '{0}' (dev|server|web|full)." -f $Name) }
    return $StackPresets[$Name]
}

function Get-StackTier {
    # Returns 'stack' | 'listonly' | 'out'. When the filter is off (full preset)
    # it returns 'stack' so every call site behaves exactly as in 2.3.0.
    param([string]$FullPath)
    $preset = $script:StackPresetInfo
    if ($null -eq $preset) { return 'stack' }
    $ext = [System.IO.Path]::GetExtension($FullPath).ToLowerInvariant()
    if ($ext -eq '') { return 'stack' }   # Makefile, LICENSE and other extensionless service files
    if ($preset.SearchRead -icontains $ext) { return 'stack' }
    if ($preset.ListOnly -icontains $ext) { return 'listonly' }
    return 'out'
}

function Register-OutOfStackRead {
    # Counts distinct out-of-stack files per model (drives the one-time warning)
    # and accumulates the run-wide list for run.json, so the stack hypothesis
    # can be checked after the run: "six PHP files -> next run -StackPreset server".
    param([string]$RelativePath)
    if (-not $script:OutOfStackReads.ContainsKey($RelativePath)) {
        $script:OutOfStackReads[$RelativePath] = $true
        $script:OutOfStackReadsRun.Add([pscustomobject]@{ model = [string]$script:ActiveModelName; path = $RelativePath })
    }
    $count = $script:OutOfStackReads.Keys.Count
    if ($count -eq ($OutOfStackWarnAt + 1)) {
        Write-ModelProgress -Message ("  OUT_OF_STACK_WARNING: {0} files read outside STACK={1}; the task may belong to another -StackPreset." -f $count, $script:StackPreset) -Color Yellow
    }
    return $count
}

function Get-TextFileEncodingInfo {
    param([byte[]]$Bytes)
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        return @{ Encoding = [System.Text.UTF8Encoding]::new($false, $true); PreambleLength = 3; Name = 'UTF-8 BOM'; Bom = $true }
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return @{ Encoding = [System.Text.UnicodeEncoding]::new($false, $true, $true); PreambleLength = 2; Name = 'UTF-16 LE'; Bom = $true }
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
        return @{ Encoding = [System.Text.UnicodeEncoding]::new($true, $true, $true); PreambleLength = 2; Name = 'UTF-16 BE'; Bom = $true }
    }
    if ($Bytes.Length -ge 16 -and ($Bytes.Length % 2) -eq 0) {
        # Detect common BOM-less UTF-16 text by an asymmetric NUL-byte pattern.
        $sampleLength = [Math]::Min($Bytes.Length, 8192)
        $pairCount = [int][Math]::Floor($sampleLength / 2)
        $evenNuls = 0
        $oddNuls = 0
        for ($byteIndex = 0; $byteIndex -lt ($pairCount * 2); $byteIndex += 2) {
            if ($Bytes[$byteIndex] -eq 0) { $evenNuls++ }
            if ($Bytes[$byteIndex + 1] -eq 0) { $oddNuls++ }
        }
        $evenRatio = $evenNuls / [double]$pairCount
        $oddRatio = $oddNuls / [double]$pairCount
        if ($oddNuls -ge 2 -and $oddRatio -ge 0.03 -and $evenRatio -le 0.005) {
            return @{ Encoding = [System.Text.Encoding]::Unicode; PreambleLength = 0; Name = 'UTF-16 LE (detected, no BOM)'; Bom = $false }
        }
        if ($evenNuls -ge 2 -and $evenRatio -ge 0.03 -and $oddRatio -le 0.005) {
            return @{ Encoding = [System.Text.Encoding]::BigEndianUnicode; PreambleLength = 0; Name = 'UTF-16 BE (detected, no BOM)'; Bom = $false }
        }
    }
    try {
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $null = $strictUtf8.GetString($Bytes)
        return @{ Encoding = [System.Text.UTF8Encoding]::new($false); PreambleLength = 0; Name = 'UTF-8 no BOM'; Bom = $false }
    }
    catch {
        $ansiEncoding = [System.Text.Encoding]::Default
        $ansiText = $ansiEncoding.GetString($Bytes)
        try {
            $cp1251 = [System.Text.Encoding]::GetEncoding(1251, [System.Text.EncoderFallback]::ExceptionFallback, [System.Text.DecoderFallback]::ExceptionFallback)
            $cp1251Text = $cp1251.GetString($Bytes)
            $ansiCyrillic = [regex]::Matches($ansiText, '[\u0400-\u04FF]').Count
            $cp1251Cyrillic = [regex]::Matches($cp1251Text, '[\u0400-\u04FF]').Count
            if ($cp1251Cyrillic -ge 8 -and $cp1251Cyrillic -gt ($ansiCyrillic * 2)) {
                return @{ Encoding = $cp1251; PreambleLength = 0; Name = 'Windows-1251 (detected)'; Bom = $false }
            }
        }
        catch { }
        return @{ Encoding = $ansiEncoding; PreambleLength = 0; Name = 'Windows ANSI (detected)'; Bom = $false }
    }
}

function Get-ForcedTextEncoding {
    # 2.7.3: explicit task-file decoding requested through $TaskFileEncoding.
    param([string]$Name)
    $normalized = ([string]$Name).Trim().ToLowerInvariant()
    switch ($normalized) {
        'utf8' { return [System.Text.UTF8Encoding]::new($false, $true) }
        'utf8bom' { return [System.Text.UTF8Encoding]::new($true, $true) }
        'utf16le' { return [System.Text.UnicodeEncoding]::new($false, $true, $true) }
        'utf16be' { return [System.Text.UnicodeEncoding]::new($true, $true, $true) }
        'cp1251' { return [System.Text.Encoding]::GetEncoding(1251) }
        default { throw "TASK_FILE_ENCODING_INVALID: '$Name'. Allowed values: auto, utf8, utf8bom, utf16le, utf16be, cp1251." }
    }
}

function Read-TextFileRaw {
    <#
    .SYNOPSIS
        Читает файл как есть и определяет его кодировку.
    .DESCRIPTION
        Возвращает текст, кодировку и метаданные; режим auto определяет кодировку по BOM и эвристике.
    #>
    param([string]$Path, [string]$EncodingName = 'auto')
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $text = $null
    $encoding = $null
    $encodingLabel = ''
    $hasBom = $false
    if (-not [string]::IsNullOrWhiteSpace($EncodingName) -and ([string]$EncodingName).Trim().ToLowerInvariant() -ne 'auto') {
        $forced = Get-ForcedTextEncoding -Name ([string]$EncodingName)
        $preamble = @($forced.GetPreamble())
        $preambleLength = 0
        if ($preamble.Length -gt 0 -and $bytes.Length -ge $preamble.Length) {
            $matchesBom = $true
            for ($byteIndex = 0; $byteIndex -lt $preamble.Length; $byteIndex++) {
                if ($bytes[$byteIndex] -ne $preamble[$byteIndex]) { $matchesBom = $false; break }
            }
            if ($matchesBom) { $preambleLength = $preamble.Length }
        }
        try { $text = $forced.GetString($bytes, $preambleLength, ($bytes.Length - $preambleLength)) }
        catch { throw ("TASK_FILE_ENCODING_FORCED_MISMATCH: '{0}' cannot be decoded as {1}: {2}" -f $Path, [string]$EncodingName, $_.Exception.Message) }
        $encoding = $forced
        $encodingLabel = ('forced ' + ([string]$EncodingName).Trim().ToLowerInvariant())
        $hasBom = ($preambleLength -gt 0)
    }
    else {
        $info = Get-TextFileEncodingInfo -Bytes $bytes
        $text = $info.Encoding.GetString($bytes, $info.PreambleLength, ($bytes.Length - $info.PreambleLength))
        $encoding = $info.Encoding
        $encodingLabel = [string]$info.Name
        $hasBom = [bool]$info.Bom
    }
    $crlf = [regex]::Matches($text, "`r`n").Count
    $lf = [regex]::Matches($text, "(?<!`r)`n").Count
    $cr = [regex]::Matches($text, "`r(?!`n)").Count
    $eol = "`n"
    if ($crlf -gt 0 -and $lf -eq 0 -and $cr -eq 0) { $eol = "`r`n" }
    elseif ($cr -gt 0 -and $crlf -eq 0 -and $lf -eq 0) { $eol = "`r" }
    elseif (($crlf -gt 0 -and ($lf -gt 0 -or $cr -gt 0)) -or ($cr -gt 0 -and $lf -gt 0)) {
        throw "Смешанные окончания строк; пересохраните файл с единым стилем перевода строки: $Path"
    }
    return [pscustomobject]@{ Bytes = $bytes; Text = $text; Encoding = $encoding; EncodingName = $encodingLabel; Bom = $hasBom; Eol = $eol }
}

function Read-StreamLineRange {
    param(
        [string]$Path,
        [int]$StartLine = 1,
        [int]$LineCount = 160,
        [int]$MaxChars = 12000
    )
    $StartLine = [Math]::Max(1, $StartLine)
    $LineCount = [Math]::Max(1, $LineCount)
    $MaxChars = [Math]::Max(1000, $MaxChars)
    $reader = New-TextStreamReader -Path $Path
    $rows = [System.Collections.Generic.List[string]]::new()
    $rawLines = [System.Collections.Generic.List[string]]::new()
    $lineNumber = 0
    $used = 0
    $reachedEnd = $false
    $truncated = $false
    try {
        while ($lineNumber -lt ($StartLine - 1) -and -not $reader.EndOfStream) {
            $null = $reader.ReadLine()
            $lineNumber++
        }
        if ($reader.EndOfStream) {
            $reachedEnd = $true
        }
        else {
            while ($rows.Count -lt $LineCount -and -not $reader.EndOfStream) {
                $line = $reader.ReadLine()
                $lineNumber++
                $row = ('{0,6}: {1}' -f $lineNumber, $line)
                if (($used + $row.Length + 1) -gt $MaxChars) {
                    $truncated = $true
                    break
                }
                $rows.Add($row)
                $rawLines.Add([string]$line)
                $used += $row.Length + 1
            }
            if (-not $truncated -and $reader.EndOfStream) { $reachedEnd = $true }
        }
    }
    finally { $reader.Dispose() }
    return [pscustomobject]@{
        Lines = $rows.ToArray()
        RawLines = $rawLines.ToArray()
        StartLine = $StartLine
        EndLine = $(if ($rows.Count -gt 0) { $StartLine + $rows.Count - 1 } else { $StartLine - 1 })
        ReachedEnd = $reachedEnd
        Truncated = $truncated
        # TotalLines is the number of lines PASSED by the reader (== file length
        # only when the read went to EOF), not an independent file-length metric.
        TotalLines = $lineNumber
        Characters = $used
    }
}

function New-TextStreamReader {
    param([string]$Path)

    $stream = [System.IO.File]::Open(
        $Path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite
    )

    try {
        $sample = New-Object byte[] 4096
        $sampleLength = $stream.Read($sample, 0, $sample.Length)
        $stream.Position = 0

        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $encoding = $utf8NoBom

        $hasUtf16Bom = ($sampleLength -ge 2 -and (
            ($sample[0] -eq 0xFF -and $sample[1] -eq 0xFE) -or
            ($sample[0] -eq 0xFE -and $sample[1] -eq 0xFF)
        ))

        $hasUtf8Bom = ($sampleLength -ge 3 -and $sample[0] -eq 0xEF -and $sample[1] -eq 0xBB -and $sample[2] -eq 0xBF)

        if (-not $hasUtf16Bom -and -not $hasUtf8Bom -and $sampleLength -gt 0) {
            $safeLength = $sampleLength

            if ($sampleLength -eq $sample.Length) {
                # Trim a possible incomplete UTF-8 sequence at the 4096-byte sample boundary.
                $trimIndex = $sampleLength

                while ($trimIndex -gt 0 -and $sample[$trimIndex - 1] -ge 0x80 -and $sample[$trimIndex - 1] -le 0xBF) {
                    $trimIndex--
                }

                if ($trimIndex -gt 0) {
                    $lead = $sample[$trimIndex - 1]

                    if ($lead -ge 0xC0 -and $lead -le 0xDF) {
                        $trimIndex--
                    }
                    elseif ($lead -ge 0xE0 -and $lead -le 0xEF) {
                        $trimIndex--
                    }
                    elseif ($lead -ge 0xF0 -and $lead -le 0xF7) {
                        $trimIndex--
                    }
                }

                $safeLength = $trimIndex
            }

            $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
            $utf8Ok = $false

            try {
                $null = $strictUtf8.GetString($sample, 0, $safeLength)
                $utf8Ok = $true
            }
            catch {
                $utf8Ok = $false
            }

            if (-not $utf8Ok) {
                $cp1251Encoding = $null
                $useCp1251 = $false

                $utf8LenientText = ''
                try {
                    $utf8LenientText = $utf8NoBom.GetString($sample, 0, $sampleLength)
                }
                catch {
                    $utf8LenientText = ''
                }

                $utf8Cyrillic = 0
                $utf8Replacement = 0

                if (-not [string]::IsNullOrEmpty($utf8LenientText)) {
                    $utf8Cyrillic = ([regex]::Matches($utf8LenientText, '[\u0400-\u04FF]')).Count
                    $utf8Replacement = ([regex]::Matches($utf8LenientText, [string][char]0xFFFD)).Count
                }

                try {
                    $cp1251Encoding = [System.Text.Encoding]::GetEncoding(
                        1251,
                        [System.Text.EncoderFallback]::ExceptionFallback,
                        [System.Text.DecoderFallback]::ExceptionFallback
                    )

                    $cp1251Text = $cp1251Encoding.GetString($sample, 0, $sampleLength)
                    $cp1251Cyrillic = ([regex]::Matches($cp1251Text, '[\u0400-\u04FF]')).Count

                    if ($cp1251Cyrillic -ge 8 -and ($cp1251Cyrillic -gt ($utf8Cyrillic * 2) -or $utf8Replacement -gt 0)) {
                        $useCp1251 = $true
                    }
                }
                catch {
                    $cp1251Encoding = $null
                    $useCp1251 = $false
                }

                if ($useCp1251 -and $null -ne $cp1251Encoding) {
                    $encoding = $cp1251Encoding
                }
                else {
                    # Do not fall back to Encoding.Default. It turns UTF-8 Russian text into mojibake.
                    $encoding = $utf8NoBom
                }
            }
            else {
                $encoding = $utf8NoBom
            }
        }

        return (New-Object System.IO.StreamReader($stream, $encoding, $true))
    }
    catch {
        $stream.Dispose()
        throw
    }
}
function Get-FileMetadataText {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    return ("PATH={0}`nSIZE={1}`nLAST_WRITE={2}`nATTRIBUTES={3}" -f $item.FullName, $item.Length, $item.LastWriteTime.ToString('o'), $item.Attributes)
}

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Get-SafeName {
    param([string]$Value)
    $safe = [regex]::Replace($Value, '[^A-Za-z0-9_.-]', '_')
    $safe = $safe.Trim([char[]]@('\', '.'))
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'model' }
    if ($safe.Length -gt 80) { $safe = $safe.Substring(0, 80) }
    return $safe
}

function Get-HashText {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Register-ReadCoverage {
    param(
        [string]$RelativePath,
        [int]$StartLine,
        [string[]]$Lines
    )
    $pathKey = ($RelativePath -replace '\\', '/').ToLowerInvariant()
    if (-not $script:ReadCoverageByFile.ContainsKey($pathKey)) {
        $script:ReadCoverageByFile[$pathKey] = @{
            RelativePath = $RelativePath
            LineHashes = @{}
            LineHashHistory = @{}
            LineVersions = @{}
            LineTexts = @{}
            LineReadRounds = @{}
            ReadCount = 0
            FirstRead = (Get-Date).ToString('o')
            LastRead = (Get-Date).ToString('o')
        }
    }
    $entry = $script:ReadCoverageByFile[$pathKey]
    $entry.ReadCount++
    $entry.LastRead = (Get-Date).ToString('o')
    $repeated = 0
    $newLines = 0
    $changed = 0
    $freshRepeated = 0
    $currentRound = [int]$script:CurrentRoundNumber
    $repeatWindow = [int]$ReadCoverageRepeatWindowRounds
    $lineNumber = [Math]::Max(1, $StartLine)
    foreach ($line in @($Lines)) {
        $lineText = [string]$line
        $lineKey = [string]$lineNumber
        if ($entry.LineTexts.ContainsKey($lineKey) -and [string]$entry.LineTexts[$lineKey] -ceq $lineText) {
            # Текст строки не изменился: хешировать не нужно (самый частый случай).
            $repeated++
            # Повтор засчитывается в предупреждение, только если строка читалась в пределах окна $repeatWindow раундов.
            $isFreshRepeat = $true
            if ($repeatWindow -gt 0 -and $entry.LineReadRounds.ContainsKey($lineKey)) {
                $isFreshRepeat = (($currentRound - [int]$entry.LineReadRounds[$lineKey]) -lt $repeatWindow)
            }
            if ($isFreshRepeat) { $freshRepeated++ }
        }
        else {
            # Хеш считаем только для новых или изменившихся строк.
            $lineHash = Get-HashText -Text $lineText
            if ($entry.LineHashes.ContainsKey($lineKey)) {
                $changed++
                $entry.LineHashes[$lineKey] = $lineHash
                $entry.LineHashHistory[$lineKey].Add($lineHash)
                $entry.LineVersions[$lineKey] = [int]$entry.LineVersions[$lineKey] + 1
            }
            else {
                $newLines++
                $entry.LineHashes[$lineKey] = $lineHash
                $entry.LineHashHistory[$lineKey] = [System.Collections.Generic.List[string]]::new()
                $entry.LineHashHistory[$lineKey].Add($lineHash)
                $entry.LineVersions[$lineKey] = 1
            }
            $entry.LineTexts[$lineKey] = $lineText
        }
        # Фиксируем раунд последнего чтения строки для окна свежести повторов.
        $entry.LineReadRounds[$lineKey] = $currentRound
        $lineNumber++
    }
    $total = $repeated + $newLines + $changed
    $overlap = 0.0
    if ($total -gt 0) { $overlap = [Math]::Round($repeated / [double]$total, 4) }
    # Свежий перекрывающийся диапазон: при включённом окне в предупреждения засчитываются только повторы за последние $repeatWindow раундов.
    $freshOverlap = $overlap
    $staleLines = 0
    if ($repeatWindow -gt 0) {
        $staleLines = $repeated - $freshRepeated
        $freshOverlap = 0.0
        if ($total -gt 0) { $freshOverlap = [Math]::Round($freshRepeated / [double]$total, 4) }
    }
    $effectiveOverlap = $freshOverlap
    $script:ConversationStats.read_coverage_reads++
    $script:ConversationStats.read_coverage_total_lines += $total
    $script:ConversationStats.read_coverage_new_lines += $newLines
    $script:ConversationStats.read_coverage_repeated_lines += $repeated
    $script:ConversationStats.read_coverage_changed_lines += $changed
    if ($total -ge $ReadCoverageMinLines -and $effectiveOverlap -ge $ReadCoverageWarnRatio) {
        $script:ConversationStats.read_coverage_warnings++
        if ($effectiveOverlap -ge $ReadCoverageCriticalRatio) { $script:ConversationStats.read_coverage_critical_warnings++ }
    }
    $observation = [pscustomobject]@{
        RelativePath = $RelativePath
        StartLine = $StartLine
        EndLine = ($StartLine + $total - 1)
        TotalLines = $total
        NewLines = $newLines
        RepeatedLines = $repeated
        ChangedLines = $changed
        OverlapRatio = $overlap
        OverlapPercent = [Math]::Round($overlap * 100, 1)
        FreshRepeatedLines = $freshRepeated
        FreshOverlapRatio = $freshOverlap
        FreshOverlapPercent = [Math]::Round($freshOverlap * 100, 1)
        StaleLines = $staleLines
        UniqueLinesForFile = $entry.LineHashes.Count
    }
    Write-ConversationEvent -Event 'read_coverage' -Round ([int]$script:CurrentRoundNumber) -Data @{
        relative_path = $RelativePath
        start_line = $StartLine
        end_line = $observation.EndLine
        total_lines = $total
        new_lines = $newLines
        repeated_lines = $repeated
        changed_lines = $changed
        overlap_ratio = $overlap
        fresh_overlap_ratio = $freshOverlap
        stale_lines = $staleLines
    }
    return $observation
}

function Register-LibraryImportAnchors {
    # Import-derived library anchor collector (variant 1, passive).
    # Side effect of read tools: the lines already passed through the
    # dispatcher, so this costs zero extra model calls. Facts are
    # statements about import lines (file:line), NOT verified runtime
    # state: an alias can be rebound later or imported conditionally.
    param([string]$RelativePath, [int]$StartLine, [string[]]$Lines)
    if ([string]::IsNullOrWhiteSpace($RelativePath) -or $null -eq $Lines) { return }
    if ([IO.Path]::GetExtension($RelativePath).ToLowerInvariant() -ne '.py') { return }
    $pathKey = ($RelativePath -replace '\\', '/').ToLowerInvariant()
    $displayPath = ($RelativePath -replace '\\', '/')
    $lineNumber = [Math]::Max(1, $StartLine)
    $changed = $false
    foreach ($rawLine in @($Lines)) {
        $trimmed = ([string]$rawLine).Trim()
        if ($trimmed.StartsWith('#')) { $lineNumber++; continue }
        $codePart = ($trimmed -split '#', 2)[0].Trim()
        foreach ($statement in @($codePart -split ';')) {
            $stmt = $statement.Trim()
            if ([string]::IsNullOrWhiteSpace($stmt)) { continue }
            $parsed = [System.Collections.Generic.List[object]]::new()
            $mImport = [regex]::Match($stmt, '^import\s+(.+)$')
            $mFrom = [regex]::Match($stmt, '^from\s+([A-Za-z_\.][A-Za-z0-9_\.]*)\s+import\s+(.+)$')
            if ($mImport.Success) {
                foreach ($part in @($mImport.Groups[1].Value -split ',')) {
                    $m = [regex]::Match($part.Trim(), '^([A-Za-z_][A-Za-z0-9_\.]*)\s*(?:as\s+([A-Za-z_][A-Za-z0-9_]*))?$')
                    if (-not $m.Success) { continue }
                    $target = $m.Groups[1].Value
                    $alias = $(if ($m.Groups[2].Success) { $m.Groups[2].Value } else { $target })
                    $parsed.Add([pscustomobject]@{ Alias = $alias; Target = $target; Member = $false; Module = ''; Star = $false })
                }
            }
            elseif ($mFrom.Success) {
                $module = $mFrom.Groups[1].Value
                $memberText = $mFrom.Groups[2].Value.Trim().Trim('(', ')').Trim()
                if ($memberText -eq '*') {
                    # Star-import is the name-propagation edge of a shared
                    # global namespace; record it as an edge, never skip it.
                    $parsed.Add([pscustomobject]@{ Alias = '*'; Target = $module; Member = $false; Module = $module; Star = $true })
                }
                else {
                    foreach ($part in @($memberText -split ',')) {
                        $piece = $part.Trim()
                        if ([string]::IsNullOrWhiteSpace($piece)) { continue }
                        $m = [regex]::Match($piece, '^([A-Za-z_][A-Za-z0-9_]*)\s*(?:as\s+([A-Za-z_][A-Za-z0-9_]*))?$')
                        if (-not $m.Success) { continue }
                        $memberName = $m.Groups[1].Value
                        $alias = $(if ($m.Groups[2].Success) { $m.Groups[2].Value } else { $memberName })
                        $target = $(if ($module.EndsWith('.')) { $module + $memberName } else { $module + '.' + $memberName })
                        $parsed.Add([pscustomobject]@{ Alias = $alias; Target = $target; Member = $true; Module = $module; Star = $false })
                    }
                }
            }
            else { continue }
            foreach ($entry in $parsed) {
                $target = [string]$entry.Target
                $top = ($target -split '\.')[0]
                $class = 'unresolved'
                $display = $target + '[UNRESOLVED]'
                if ($entry.Star) {
                    $class = 'star'; $display = '*from ' + $target
                }
                elseif ($entry.Member -and ([string]$entry.Module).StartsWith('.')) {
                    $class = 'project'; $display = $target + '[project]'
                }
                elseif ($target -eq 'maya' -or $target.StartsWith('maya.')) {
                    $class = 'maya'
                    $tag = ''
                    if ($target -eq 'maya.api.OpenMaya' -or $target.StartsWith('maya.api.OpenMaya.')) { $tag = '[API2]' }
                    elseif ($target -eq 'maya.OpenMaya' -or $target.StartsWith('maya.OpenMaya.')) { $tag = '[API1]' }
                    $display = $target + $tag
                }
                elseif ($target -eq 'pymel' -or $target.StartsWith('pymel.')) {
                    $class = 'maya'; $display = $target + '[pymel]'
                }
                elseif ($script:StdlibTopLevel.ContainsKey($top)) {
                    if ($entry.Member) {
                        $class = 'member'
                        $lastSegment = ($target -split '\.')[-1]
                        $display = $(if ($entry.Alias -ne $lastSegment) { $entry.Alias + '=' + $target } else { $target })
                    }
                    else { $class = 'stdlib'; $display = $target }
                }
                elseif ($script:ActiveWorkspaceRoot) {
                    $found = ''
                    foreach ($candidate in @(('py/' + $top + '.py'), ($top + '.py'), ('py/' + $top + '/__init__.py'), ($top + '/__init__.py'))) {
                        $candidateFull = Join-Path $script:ActiveWorkspaceRoot ($candidate -replace '/', '\')
                        if (Test-Path -LiteralPath $candidateFull -PathType Leaf) { $found = $candidate; break }
                    }
                    if ($found) { $class = 'project'; $display = 'project:' + $found }
                }
                if (-not $script:LibraryAnchors.ContainsKey($pathKey)) {
                    $script:LibraryAnchors[$pathKey] = [pscustomobject]@{
                        Path = $displayPath
                        Items = [System.Collections.Generic.List[object]]::new()
                        Seen = @{}
                        LastTouch = 0
                        Priority = 0
                    }
                }
                $fileRecord = $script:LibraryAnchors[$pathKey]
                $dedupKey = ([string]$lineNumber) + '|' + $entry.Alias + '|' + $target
                if (-not $fileRecord.Seen.ContainsKey($dedupKey)) {
                    $fileRecord.Seen[$dedupKey] = $true
                    $fileRecord.Items.Add([pscustomobject]@{ Line = $lineNumber; Alias = [string]$entry.Alias; Target = $target; Class = $class; Display = $display })
                    $changed = $true
                }
                $script:LibraryAnchorClock++
                $fileRecord.LastTouch = $script:LibraryAnchorClock
                $itemPriority = switch ($class) { 'maya' { 3 } 'unresolved' { 3 } 'project' { 2 } 'star' { 2 } 'member' { 1 } default { 0 } }
                if ($itemPriority -gt [int]$fileRecord.Priority) { $fileRecord.Priority = $itemPriority }
            }
        }
        $lineNumber++
    }
    if ($changed) {
        $null = Update-LibraryAnchorNote
        # 2.7.6: emit a structured event so anchor collection is visible in
        # conversation.jsonl, not just inferred from SESSION MEMORY.
        Write-ConversationEvent -Event 'library_anchor_updated' -Round ([int]$script:CurrentRoundNumber) -Data @{
            path = $displayPath
            new_items = [int]$fileRecord.Items.Count
            priority = [int]$fileRecord.Priority
        }
    }
}

function Get-TeamWorkAIErrorClassSignature {
    param(
        [string]$Name,
        [string]$Result,
        [string]$ArgumentsJson = ''
    )

    $text = [string]$Result
    if ([string]::IsNullOrWhiteSpace($text)) {
        return ($Name + ':EMPTY')
    }

    $normalized = ($text -replace '[\r\n]+', ' ')
    $normalized = ($normalized -replace '\s+', ' ').Trim()

    if ($Name -eq 'read_rules' -and $normalized -match 'SECTION_NOT_FOUND') {
        $doc = ''
        if ($ArgumentsJson -and $ArgumentsJson -match '"doc"\s*:\s*"([^"]+)"') {
            $doc = $Matches[1]
        }
        if ([string]::IsNullOrWhiteSpace($doc) -and $normalized -match 'in\s+(\S+)') {
            $doc = $Matches[1]
        }
        if ([string]::IsNullOrWhiteSpace($doc)) {
            $doc = 'unknown'
        }
        $doc = $doc.Trim()
        $doc = $doc.TrimEnd('.', ',', ';', ':', '\', '/')
        return ('read_rules:SECTION_NOT_FOUND:' + $doc.ToLowerInvariant())
    }

    if ($normalized -match 'No object matches name:') {
        $objectName = ''
        if ($normalized -match 'No object matches name:\s*([^\s,;\)\]]+)') {
            $objectName = $Matches[1]
        }
        if ([string]::IsNullOrWhiteSpace($objectName)) {
            $objectName = 'unknown'
        }
        return ($Name + ':MAYA_MISSING_OBJECT:' + $objectName.ToLowerInvariant())
    }

    if ($normalized -match 'MAYA_PYTHON_EXCEPTION') {
        return ($Name + ':MAYA_PYTHON_EXCEPTION:' + (Get-TeamWorkAIErrorTargetFromArgs -ArgumentsJson $ArgumentsJson))
    }

    if ($normalized -match 'TOOL_ERROR:\s*([A-Z][A-Z0-9_]*)') {
        return ($Name + ':' + $Matches[1] + ':' + (Get-TeamWorkAIErrorTargetFromArgs -ArgumentsJson $ArgumentsJson))
    }

    if ($normalized -match 'FILE_NOT_FOUND|PATH_NOT_FOUND|NOT_FOUND') {
        return ($Name + ':NOT_FOUND:' + (Get-TeamWorkAIErrorTargetFromArgs -ArgumentsJson $ArgumentsJson))
    }

    if ($normalized.Length -gt 160) {
        $normalized = $normalized.Substring(0, 157) + '...'
    }

    return ($Name + ':GENERIC:' + $normalized.ToLowerInvariant() + ':' + (Get-TeamWorkAIErrorTargetFromArgs -ArgumentsJson $ArgumentsJson))
}

function Get-TeamWorkAIErrorTargetFromArgs {
    # Конкретизирует класс ошибки путём/запросом из аргументов вызова.
    param([string]$ArgumentsJson)
    if ([string]::IsNullOrWhiteSpace($ArgumentsJson)) { return 'noargs' }
    foreach ($key in @('path', 'file', 'query', 'pattern', 'url', 'symbol', 'doc', 'section', 'cmd', 'command', 'name')) {
        if ($ArgumentsJson -match ('"' + $key + '"\s*:\s*"([^"]{1,160})"')) {
            $value = $Matches[1]
            $hash = Get-HashText -Text $value
            if ($null -eq $hash) { $hash = $value }
            $hash = (($hash -replace '[^a-zA-Z0-9]', '')).ToLowerInvariant()
            if ($hash.Length -gt 12) { $hash = $hash.Substring(0, 12) }
            $display = $value.ToLowerInvariant()
            if ($display.Length -gt 60) { $display = $display.Substring(0, 60) }
            return ($hash + ':' + $display)
        }
    }
    $hash = Get-HashText -Text $ArgumentsJson
    if ($null -eq $hash) { $hash = $ArgumentsJson }
    $hash = (($hash -replace '[^a-zA-Z0-9]', '')).ToLowerInvariant()
    if ($hash.Length -gt 12) { $hash = $hash.Substring(0, 12) }
    return $hash
}
function Update-TeamWorkAIErrorClassLoop {
    param(
        [string]$Name,
        [string]$ArgumentsJson,
        [string]$Result,
        [string]$ToolDetails = ''
    )

    $text = [string]$Result
    if ([string]::IsNullOrWhiteSpace($text)) {
        return @{ Kind = 'None'; Message = '' }
    }

    if ($text -like 'TOOL_REJECTED*') {
        return @{ Kind = 'None'; Message = '' }
    }

    if ($text -notmatch 'TOOL_ERROR') {
        return @{ Kind = 'None'; Message = '' }
    }

    $class = Get-TeamWorkAIErrorClassSignature -Name $Name -Result $text -ArgumentsJson $ArgumentsJson

    if (-not $script:ErrorClassCounts.ContainsKey($class)) {
        $script:ErrorClassCounts[$class] = 0
    }

    $script:ErrorClassCounts[$class] = [int]$script:ErrorClassCounts[$class] + 1
    $count = [int]$script:ErrorClassCounts[$class]

    # FIX02b: суммарный счётчик падений maya_* любых классов. Классовый
    # счётчик не видит перебор разных команд с разными ошибками, поэтому
    # считаем отдельно все maya_* вызовы, вернувшие TOOL_ERROR.
    $mayaTotal = 0
    if ($Name -like 'maya_*') {
        if ($null -eq $script:MayaToolErrorTotal) { $script:MayaToolErrorTotal = 0 }
        $script:MayaToolErrorTotal = [int]$script:MayaToolErrorTotal + 1
        $mayaTotal = [int]$script:MayaToolErrorTotal
    }

    $shortError = (($text -replace '[\r\n]+', ' ') -replace '\s+', ' ').Trim()
    if ($shortError.Length -gt 220) {
        $shortError = $shortError.Substring(0, 217) + '...'
    }

    if ($count -ge $ErrorClassHardStopAfterRepeats) {
        $altHint = ''
        if ($class -like '*maya*' -or $Name -like 'maya_*') {
            $altHint = ' Allowed alternatives for maya_* tools: maya_close (close the tracked session and free the port), maya_status (inspect session and port owner), maya_batch (headless mayapy/mayabatch verification), or file tools (read_file, search, list_files). This is a dispatcher guard, NOT a refusal by Maya.'
        }
        $msg = ('TOOL_REJECTED_ERROR_CLASS_HARD_STOP: repeated error class "{0}" reached {1} occurrences. Last error: {2}. Stop repeating this class. Produce a final answer from already collected evidence or use a clearly different tool/path.{3}' -f $class, $count, $shortError, $altHint)
        return @{ Kind = 'Reject'; Message = $msg }
    }

    if ($count -ge $ErrorClassRejectAfterRepeats) {
        if ($class -like 'read_rules:SECTION_NOT_FOUND:*') {
            $doc = ($class -split ':')[-1]
            $msg = ('TOOL_REJECTED_ERROR_CLASS: read_rules section enumeration loop detected for document "{0}". You already received SECTION_NOT_FOUND {1} times. The requested sections do not exist. Do not call read_rules with a section for this document again. Use the heading map already returned by read_rules without section, or move to project files / final answer. Last error: {2}' -f $doc, $count, $shortError)
        }
        elseif ($class -like '*MAYA_MISSING_OBJECT*') {
            $msg = ('TOOL_REJECTED_ERROR_CLASS: repeated Maya missing-object error class "{0}" occurred {1} times. Before another maya_command, verify object existence with cmds.objExists() or list relevant nodes with cmds.ls(). Do not resend similar setAttr/connectAttr commands against missing nodes. Last error: {2}' -f $class, $count, $shortError)
        }
        else {
            $msg = ('TOOL_REJECTED_ERROR_CLASS: repeated error class "{0}" occurred {1} times. Do not repeat this class of tool error. Change tool, arguments, source, or proceed to final answer. Last error: {2}' -f $class, $count, $shortError)
        }

        return @{ Kind = 'Reject'; Message = $msg }
    }

    if ($count -eq $ErrorClassNudgeAfterRepeats) {
        $msg = ('RUNNER_ERROR_CLASS_NUDGE: you have now received the same class of tool error {0} times ({1}). Last error: {2}. Stop enumerating variants of the same failure. Re-read the heading/map/tool schema, choose a different evidence source, or start finalizing from available evidence.' -f $count, $class, $shortError)
        # П16: нудж ведёт вверх по лестнице источников, а не глушит модель.
        $msg += ' Escalate evidence along the source ladder: (1) project files (search scope=local), (2) installed libraries and OS docs (search scope=libraries)'
        if ($AllowInternet) { $msg += ', (3) internet (search scope=web)' }
        $msg += '.'
        return @{ Kind = 'Nudge'; Message = $msg }
    }

    # FIX02b: суммарный порог по всем maya_* падениям любых классов.
    if ($mayaTotal -ge $MayaToolErrorRejectAfterTotal) {
        $msg = ('TOOL_REJECTED_MAYA_TOTAL_HARD_STOP: {0} total maya_* tool errors across all classes reached {1} occurrences. Stop issuing maya_* commands. Use maya_status, maya_close, maya_batch, or file tools (read_file, search, list_files). For missing API facts escalate evidence: search scope=libraries (installed Maya docs: cmds.help, OpenMaya 1.0/2.0, pydoc), then scope=web if internet is allowed. Last error: {2}' -f $mayaTotal, $MayaToolErrorRejectAfterTotal, $shortError)
        return @{ Kind = 'Reject'; Message = $msg }
    }

    if ($mayaTotal -eq $MayaToolErrorNudgeAfterTotal) {
        $msg = ('RUNNER_MAYA_TOTAL_NUDGE: {0} total maya_* tool errors across all classes reached {1} occurrences. Different commands failing with different errors still means the approach is wrong. Verify the API with cmds.help/pydoc via search scope=libraries before the next maya_* call, or switch tool/path. Last error: {2}' -f $mayaTotal, $MayaToolErrorNudgeAfterTotal, $shortError)
        return @{ Kind = 'Nudge'; Message = $msg }
    }

    return @{ Kind = 'None'; Message = '' }
}

function Register-ToolEvidenceProgress {
    param(
        [string]$Name,
        [string]$Result,
        [object]$Coverage = $null
    )
    $text = [string]$Result
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    if ($text -match '^\s*(?:TOOL_REJECTED|TOOL_ERROR)') {
        # v2.7.10: tool errors and dispatcher rejections are NOT evidence of
        # progress. The error-class signature is still registered for telemetry,
        # but a first-seen error class no longer counts as novel evidence, so the
        # stagnation detector stops treating repeated failures as work done.
        $errorSignature = Get-HashText -Text ('tool_error_class:' + (Get-TeamWorkAIErrorClassSignature -Name $Name -Result $text))
        if (-not $script:ProgressEvidenceSignatures.ContainsKey($errorSignature)) {
            $script:ProgressEvidenceSignatures[$errorSignature] = $true
        }
        return $false
    }
    if ($Name -in @('read_file', 'read_symbol') -and $null -ne $Coverage) {
        $novelLines = [int]$Coverage.NewLines + [int]$Coverage.ChangedLines
        $isNovel = ([int]$Coverage.ChangedLines -gt 0 -or [int]$Coverage.NewLines -gt 0)
        if ($isNovel) {
            $script:ConversationStats.novel_evidence_results++
            $script:RoundNovelEvidenceCount++
            $script:CurrentRoundNovelEvidence = $true
        }
        return $isNovel
    }        
    if ($Name -eq 'list_files') {
        $novelEntry = $false
        foreach ($entryLine in @($text -split "`r?`n")) {
            $trimmedEntry = $entryLine.Trim()
            if ($trimmedEntry -notmatch '^\[(DIR|FILE)\]') { continue }
            $entryKey = Get-HashText -Text ('list_entry:' + $trimmedEntry)
            if (-not $script:ProgressEvidenceSignatures.ContainsKey($entryKey)) {
                $script:ProgressEvidenceSignatures[$entryKey] = $true
                $novelEntry = $true
            }
        }
        if ($novelEntry) {
            $script:ConversationStats.novel_evidence_results++
            $script:RoundNovelEvidenceCount++
            $script:CurrentRoundNovelEvidence = $true
        }
        return $novelEntry
    }
    # v2.7.10: search results are judged per entry, not per whole response. A
    # repeated identical search correctly yields no novelty, while any new
    # result line counts once. Volatile metadata lines are ignored.
    if ($Name -in @('search', 'parallel_search')) {
        $novelEntry = $false
        foreach ($entryLine in @($text -split "`r?`n")) {
            $trimmedEntry = $entryLine.Trim()
            if (-not $trimmedEntry) { continue }
            if ($trimmedEntry -match '^(ELAPSED|TIMESTAMP|DURATION|TOOK|REQUEST_ID|QUERY|SCOPE|SOURCES|ERRORS?)=' -or $trimmedEntry -match ':$') { continue }
            $entryKey = Get-HashText -Text ('search_entry:' + $trimmedEntry)
            if (-not $script:ProgressEvidenceSignatures.ContainsKey($entryKey)) {
                $script:ProgressEvidenceSignatures[$entryKey] = $true
                $novelEntry = $true
            }
        }
        if ($novelEntry) {
            $script:ConversationStats.novel_evidence_results++
            $script:RoundNovelEvidenceCount++
            $script:CurrentRoundNovelEvidence = $true
        }
        return $novelEntry
    }
    # v2.7.10: a runner-owned Maya verification (future RUNNER_VERIFICATION_SOURCE=RUNNER
    # with RUNNER_VERIFICATION_STATE=PASSED) is always new evidence. Model-asserted
    # Maya results keep the normalized-hash novelty below.
    if ($Name -like 'maya_*' -and $text -match 'RUNNER_VERIFICATION_SOURCE=RUNNER' -and $text -match '(?m)^RUNNER_VERIFICATION_STATE=PASSED\r?$') {
        $script:ConversationStats.novel_evidence_results++
        $script:RoundNovelEvidenceCount++
        $script:CurrentRoundNovelEvidence = $true
        return $true
    }
# 2.7.4: normalize volatile Maya result fields before the novelty hash so a
    # byte-identical successful maya_command/maya_batch is not mistaken for new
    # progress just because REQUEST/REQUEST_ID/JOB_ID/ELAPSED_*/HANDSHAKE_AGE_*/
    # TIMESTAMP changed. The original full text is still returned to the model.
    $normalizedForHash = $text
    if ($Name -like 'maya_*') {
        $normalizedForHash = $normalizedForHash -replace '(?im)^(REQUEST|REQUEST_ID|JOB_ID|PID|ELAPSED[A-Z_]*|HANDSHAKE_AGE[A-Z_]*|TIMESTAMP)=.*$', '$1=<volatile>'
    }
$signature = Get-HashText -Text ($Name + "`n" + $normalizedForHash.Trim())
    if ($script:ProgressEvidenceSignatures.ContainsKey($signature)) { return $false }
    $script:ProgressEvidenceSignatures[$signature] = $true
    $script:ConversationStats.novel_evidence_results++
    $script:RoundNovelEvidenceCount++
    $script:CurrentRoundNovelEvidence = $true
    return $true
}

function Get-ReadCoverageSnapshot {
    $fileRows = [System.Collections.Generic.List[object]]::new()
    foreach ($key in @($script:ReadCoverageByFile.Keys | Sort-Object)) {
        $entry = $script:ReadCoverageByFile[$key]
        $lineRows = [System.Collections.Generic.List[object]]::new()
        foreach ($lineKey in @($entry.LineHashes.Keys | Sort-Object { [int]$_ })) {
            $lineRows.Add([pscustomobject]@{
                line = [int]$lineKey
                sha256 = [string]$entry.LineHashes[$lineKey]
                sha256_history = @($entry.LineHashHistory[$lineKey].ToArray())
                versions_seen = [int]$entry.LineVersions[$lineKey]
            })
        }
        $fileRows.Add([pscustomobject]@{
            path = [string]$entry.RelativePath
            read_count = [int]$entry.ReadCount
            unique_lines = $entry.LineHashes.Count
            first_read = [string]$entry.FirstRead
            last_read = [string]$entry.LastRead
            line_hashes = $lineRows.ToArray()
        })
    }
    return [pscustomobject]@{
        version = $script:Version
        algorithm = 'SHA-256'
        line_key = 'normalized_relative_path + 1-based_line_number'
        thresholds = [pscustomobject]@{
            warning_overlap_ratio = $ReadCoverageWarnRatio
            critical_overlap_ratio = $ReadCoverageCriticalRatio
            minimum_lines = $ReadCoverageMinLines
            progress_nudge_after_rounds = $ProgressGuardNudgeAfterRounds
            progress_hard_stop_after_rounds = $ProgressGuardHardStopAfterRounds
        }
        counters = [pscustomobject]@{
            reads = [int]$script:ConversationStats.read_coverage_reads
            files = $script:ReadCoverageByFile.Count
            total_lines_observed = [int]$script:ConversationStats.read_coverage_total_lines
            new_lines = [int]$script:ConversationStats.read_coverage_new_lines
            repeated_lines = [int]$script:ConversationStats.read_coverage_repeated_lines
            changed_lines = [int]$script:ConversationStats.read_coverage_changed_lines
            warnings = [int]$script:ConversationStats.read_coverage_warnings
            critical_warnings = [int]$script:ConversationStats.read_coverage_critical_warnings
            novel_evidence_results = [int]$script:ConversationStats.novel_evidence_results
            stagnant_rounds = [int]$script:ConversationStats.stagnant_rounds_total
            progress_nudges = [int]$script:ConversationStats.progress_guard_nudges
            progress_hard_stops = [int]$script:ConversationStats.progress_guard_hard_stops
        }
        files = $fileRows.ToArray()
    }
}

function Get-FileHashSafe {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Protect-LogText {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    $safe = $Text
    $safe = [regex]::Replace($safe, '(?i)(authorization\s*[:=]\s*["'']?\s*(?:bearer\s+)?)[^"''\s,;]+', '$1[REDACTED]')
    $safe = [regex]::Replace($safe, '(?i)(\b(?:password|passwd|pwd|token|api[_-]?key|secret|client[_-]?secret)\b\s*[:=]\s*)(?:"[^"]*"|''[^'']*''|[^\s,;]+)', '$1[REDACTED]')
    $safe = [regex]::Replace($safe, '(?i)([?](?:access_token|token|api_key|key|password|secret)[&](?:access_token|token|api_key|key|password|secret)=)[^&\s]+', '$1[REDACTED]')
    $safe = [regex]::Replace($safe, '[\x00-\x08\x0B\x0C\x0E-\x1F]', {
        param($match)
        return ('[U+{0:X4}]' -f [int][char]$match.Value[0])
    })
    return $safe
}

function Get-ToolLogArguments {
    param([string]$Name, [object]$Arguments)
    if ($Name -like 'maya_*' -and $script:MayaModuleLoaded) { return Get-TeamWorkAIMayaToolLogArguments -Name $Name -Arguments $Arguments }
    switch ($Name) {
        'run_powershell' {
            $source = [string](Get-ObjectValue -Object $Arguments -Name 'script' -Default '')
            return @{ script_sha256 = (Get-HashText -Text $source); script_chars = $source.Length; timeout_sec = (Get-ObjectValue -Object $Arguments -Name 'timeout_sec' -Default 300) }
        }
        'run_cmd' {
            $source = [string](Get-ObjectValue -Object $Arguments -Name 'command' -Default '')
            return @{ command_sha256 = (Get-HashText -Text $source); command_chars = $source.Length; timeout_sec = (Get-ObjectValue -Object $Arguments -Name 'timeout_sec' -Default 300) }
        }
        'write_file' {
            $content = [string](Get-ObjectValue -Object $Arguments -Name 'content' -Default '')
            return @{ path = (Get-ObjectValue -Object $Arguments -Name 'path'); content_sha256 = (Get-HashText -Text $content); content_chars = $content.Length; overwrite = (Get-ObjectValue -Object $Arguments -Name 'overwrite'); encoding = (Get-ObjectValue -Object $Arguments -Name 'encoding') }
        }
        'edit_file' {
            $oldText = [string](Get-ObjectValue -Object $Arguments -Name 'old_text' -Default '')
            $newText = [string](Get-ObjectValue -Object $Arguments -Name 'new_text' -Default '')
            return @{ path = (Get-ObjectValue -Object $Arguments -Name 'path'); old_sha256 = (Get-HashText -Text $oldText); old_chars = $oldText.Length; new_sha256 = (Get-HashText -Text $newText); new_chars = $newText.Length; replace_all = (Get-ObjectValue -Object $Arguments -Name 'replace_all') }
        }
        'start_process' {
            $argumentsText = [string](Get-ObjectValue -Object $Arguments -Name 'arguments' -Default '')
            return @{ executable = (Get-ObjectValue -Object $Arguments -Name 'executable'); arguments_sha256 = (Get-HashText -Text $argumentsText); arguments_chars = $argumentsText.Length; working_directory = (Get-ObjectValue -Object $Arguments -Name 'working_directory'); timeout_sec = (Get-ObjectValue -Object $Arguments -Name 'timeout_sec') }
        }
        'http_request' {
            $body = [string](Get-ObjectValue -Object $Arguments -Name 'body' -Default '')
            $headersObject = Get-ObjectValue -Object $Arguments -Name 'headers' -Default $null
            $safeHeaders = @{}
            if ($headersObject) {
                foreach ($property in $headersObject.PSObject.Properties) {
                    if ($property.Name -match '(?i)authorization|cookie|token|secret|key|password') { $safeHeaders[$property.Name] = '[REDACTED]' }
                    else { $safeHeaders[$property.Name] = Protect-LogText -Text ([string]$property.Value) }
                }
            }
            return @{ uri = (Protect-LogText -Text ([string](Get-ObjectValue -Object $Arguments -Name 'uri' -Default ''))); method = (Get-ObjectValue -Object $Arguments -Name 'method' -Default 'GET'); headers = $safeHeaders; body_sha256 = (Get-HashText -Text $body); body_chars = $body.Length; content_type = (Get-ObjectValue -Object $Arguments -Name 'content_type') }
        }
        default {
            $json = ConvertTo-Json -InputObject $Arguments -Depth 20 -Compress
            return (Protect-LogText -Text $json)
        }
    }
}

function Write-ToolLog {
    param([string]$Kind, [string]$Name, [object]$Arguments, [string]$Result)
    $row = [ordered]@{
        time = (Get-Date).ToString('o')
        kind = $Kind
        name = $Name
        arguments = (Get-ToolLogArguments -Name $Name -Arguments $Arguments)
        result = (Protect-LogText -Text $Result)
    }
    $json = ConvertTo-Json -InputObject $row -Depth 20 -Compress
    Add-Content -LiteralPath (Join-Path $script:ActiveModelOutput 'tool-log.jsonl') -Value $json -Encoding UTF8
}

function Write-ConversationEvent {
    param(
        [string]$Event,
        [int]$Round = 0,
        [object]$Data = $null
    )
    if ([string]::IsNullOrWhiteSpace($script:ActiveModelOutput)) { return }
    $row = [ordered]@{
        time = (Get-Date).ToString('o')
        run_id = $script:RunId
        model = $script:ActiveModelName
        round = $Round
        event = $Event
        data = $Data
    }
    try {
        $json = ConvertTo-Json -InputObject $row -Depth $script:JsonDepthLimit -Compress
        $json = Protect-LogText -Text $json
        [IO.File]::AppendAllText((Join-Path $script:ActiveModelOutput 'conversation.jsonl'), $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    }
    catch {
        Write-Warning ('Failed to append conversation.jsonl: ' + $_.Exception.Message)
    }

    # TWAI-CHAT-DISPATCH: показываем сообщения диспетчера в live-транскрипте,
    # чтобы чат и модель видели вмешательства диспетчера (нуджи, алерты, guard).
    # В lib-режиме Run.ps1 не загружен, поэтому пишем только при доступной функции.
    $twCeNudgeEvents = @(
        'runner_nudge'
        'loop_alert'
        'runner_loop_breaker'
        'investigation_progress_nudge'
        'maya_repeat_guard'
        'maya_status_poll_nudge'
        'passive_scan_nudge'
        'portioned_read_mode'
        'context_budget_nudge'
        'degenerate_loop_detected'
        'maya_phase_required'
        'thought_loop_guard'
        'loop_feedback'
        'sequence_loop_guard'
    )
    if (($Event -in $twCeNudgeEvents) -and (Get-Command -Name 'Add-TeamWorkAITranscriptLine' -ErrorAction SilentlyContinue)) {
        $twCeText = ''
        try { $twCeRaw = $Data['content'] }
        catch { $twCeRaw = $null }
        if ($null -ne $twCeRaw) { $twCeText = [string]$twCeRaw }
        if (-not [string]::IsNullOrWhiteSpace($twCeText)) {
            if ($twCeText.Length -gt 600) { $twCeText = $twCeText.Substring(0, 600) + ' [...]' }
            Add-TeamWorkAITranscriptLine -Role AGENT -Text ('Диспетчер: ' + $twCeText)
        }
    }
}

function Limit-ToolOutput {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $MaxToolOutputChars) { return $Text }
    $suffix = "`n[OUTPUT_TRUNCATED: runner clipped this tool result at $MaxToolOutputChars characters. The result is incomplete. Narrow the path, range, result count or command output; do not treat the clipped tail as complete.]"
    $keep = [Math]::Max(1000, ($MaxToolOutputChars - $suffix.Length))
    return ($Text.Substring(0, $keep) + $suffix)
}

# ============================================================================
# TeamWorkAI bootstrap helpers
# ============================================================================

function Get-BootstrapProjectRoot {
    <#
    .SYNOPSIS
        Определяет корень проекта для указанного воркспейса.
    .DESCRIPTION
        Перебирает кандидаты-маркеры и возвращает абсолютный путь к корню проекта.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Workspace
    )

    $candidates = [System.Collections.Generic.List[string]]::new()

    $canonical = Get-Variable -Name CanonicalRoot -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($canonical) {
        $candidates.Add([string]$canonical)
    }

    $workspaceRoot = Get-Variable -Name WorkspaceRoot -ValueOnly -ErrorAction SilentlyContinue
    if ($workspaceRoot) {
        $candidates.Add([string]$workspaceRoot)
    }

    if ($Workspace) {
        $candidates.Add($Workspace)
    }

    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }

        try {
            $full = [IO.Path]::GetFullPath($candidate)
        }
        catch {
            continue
        }

        $localRulesDir = Join-Path $full '.clinerules'

        if (Test-Path -LiteralPath $localRulesDir -PathType Container) {
            return $full
        }
    }

    return $Workspace
}

function Get-AssistantEvidenceText {
    param(
        [object]$Messages
    )

    $sb = [System.Text.StringBuilder]::new()

    if ($null -eq $Messages) {
        return ''
    }

    foreach ($msg in @($Messages)) {
        if ($null -eq $msg) {
            continue
        }

        $role = $null
        $content = $null

        try {
            if ($msg -is [System.Collections.IDictionary]) {
                $role = $msg['role']
                $content = $msg['content']
            }
            else {
                $role = $msg.role
                $content = $msg.content
            }
        }
        catch {
            continue
        }

        if ([string]$role -eq 'assistant') {
            if ($null -ne $content) {
                [void]$sb.AppendLine([string]$content)
            }
        }
    }

    return $sb.ToString()
}

function Get-BootstrapContext {
    <#
    .SYNOPSIS
        Собирает контекст бутстрапа: корень проекта, воркспейс и исходные данные задачи.
    .DESCRIPTION
        Возвращает объект контекста, который используют все последующие шаги инициализации.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Workspace,

        [string]$TaskText = ''
    )

    $wsRoot = Get-BootstrapProjectRoot -Workspace $Workspace
    $localRulesDir = Join-Path $wsRoot '.clinerules'

    if (-not (Test-Path -LiteralPath $localRulesDir -PathType Container)) {
        return ''
    }

    $sb = [System.Text.StringBuilder]::new()

    [void]$sb.AppendLine('# MANDATORY PROJECT BOOTSTRAP')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('The following project rules are injected by the runner before any tool use.')
    [void]$sb.AppendLine('They are not optional. They are the entry contract for this workspace.')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Before inspecting project source, you must acknowledge them in this format:')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('BOOTSTRAP_ACK:')
    [void]$sb.AppendLine('- boundary: loaded')
    [void]$sb.AppendLine('- index: loaded')
    [void]$sb.AppendLine('- architecture: loaded')
    [void]$sb.AppendLine('- selected_scenario: <none or document name>')
    [void]$sb.AppendLine('- planned_reads: <max 2 documents>')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Do not start with list_files, search_files, reading intro.py, reading py/*.py, reading cpp/*.cpp, or reading php/*.php before BOOTSTRAP_ACK.')

    # TEAMWORKAI-CHAT-RULES1: приоритет - конфигурация из chat_rules_config.json (пользовательский интерфейс чата).
    # Если JSON существует - в бутстрап идут ТОЛЬКО forced-файлы из него;
    # disabled/dynamic файлы не инжектируются, хардкодный fallback не применяется.
    # Если JSON не существует - fallback на хардкодные дефолты (старое поведение).
    $wsRulesConfig = Read-TeamWorkAIRulesConfig
    if ($null -ne $wsRulesConfig) {
        $forcedRules = Get-TeamWorkAIRulesForced
        if ($forcedRules.Count -eq 0) {
            return ''
        }
        $bootstrapFiles = @($forcedRules | ForEach-Object { $_.path })
        $bootstrapLabels = @($forcedRules | ForEach-Object { $_.name + ' (' + $_.dir + ')' })
    }
    else {
        $bootstrapFiles = @(
            Join-Path $localRulesDir '00-workspace-boundary.md'
            Join-Path $localRulesDir 'INDEX.md'
            Join-Path $localRulesDir '000-architecture.md'
        )
        $bootstrapLabels = @(
            '00-workspace-boundary.md (.clinerules)'
            'INDEX.md (.clinerules)'
            '000-architecture.md (.clinerules)'
        )
        # Existence filter: inject only files that exist on disk. A foreign rules
        # dir (none of the trio) yields no bootstrap at all instead of MISSING
        # noise under an honest Do not wait for BOOTSTRAP_ACK message.
        $existingFiles = [System.Collections.Generic.List[string]]::new()
        $existingLabels = [System.Collections.Generic.List[string]]::new()
        for ($bi = 0; $bi -lt $bootstrapFiles.Count; $bi++) {
            if (Test-Path -LiteralPath $bootstrapFiles[$bi] -PathType Leaf) {
                $existingFiles.Add($bootstrapFiles[$bi])
                $existingLabels.Add($bootstrapLabels[$bi])
            }
        }
        if ($existingFiles.Count -eq 0) {
            return ''
        }
        $bootstrapFiles = @($existingFiles)
        $bootstrapLabels = @($existingLabels)
    }

    $requiredFiles = [ordered]@{
        boundary     = Join-Path $localRulesDir '00-workspace-boundary.md'
        index        = Join-Path $localRulesDir 'INDEX.md'
        architecture = Join-Path $localRulesDir '000-architecture.md'
    }

    for ($i = 0; $i -lt $bootstrapFiles.Count; $i++) {
        $path = $bootstrapFiles[$i]
        $key = $bootstrapLabels[$i]

        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("## Required bootstrap file: $key")

        if (Test-Path -LiteralPath $path -PathType Leaf) {
            [void]$sb.AppendLine("Path: $path")
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine('```markdown')

            try {
                $content = Get-Content -LiteralPath $path -Raw -Encoding UTF8
                if ($null -eq $content) {
                    $content = ''
                }

                [void]$sb.AppendLine($content.TrimEnd())
            }
            catch {
                [void]$sb.AppendLine("BOOTSTRAP_READ_ERROR: $($_.Exception.Message)")
            }

            [void]$sb.AppendLine('```')
        }
        else {
            [void]$sb.AppendLine("MISSING: $path")
        }
    }

    if ($TaskText -match '(?i)whichIsActually|whichIsActual|kiss|\.bm|executePythonCodeInMemory|PyRun_SimpleString|marshal|DLL.*Python|encrypted Python') {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Detected scenario: dynamic Python through C++ DLL')
        # Op. 11d плана: строка с путём печатается только при вердикте visible.
        if (Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\10-whichisactually-and-dll.md') {
            [void]$sb.AppendLine('Required next read:')
            [void]$sb.AppendLine('- .clinerules/10-whichisactually-and-dll.md')
        }
        if (Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\000-architecture.md') {
            [void]$sb.AppendLine('- relevant sections of .clinerules/000-architecture.md')
        }
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Important:')
        [void]$sb.AppendLine('- whichIsActually() is an intentional dynamic boundary.')
        [void]$sb.AppendLine('- Do not treat it as a normal Python import.')
        [void]$sb.AppendLine('- Do not conclude that a symbol is missing only because it is absent in the caller file.')
        [void]$sb.AppendLine('- Do not read .bm files as text.')
        [void]$sb.AppendLine('- Do not try to make sys.settrace see the DLL boundary unless the user explicitly asks for instrumentation.')
        [void]$sb.AppendLine('- A build artifact hidden by config (EXCLUDED_BY_CONFIG, for example *.lib/*.pdb) still exists: find sources by base name (intro.lib -> cpp/intro.cpp).')
        [void]$sb.AppendLine('- Prefer the ready dll/intro.dll (read-only). Rebuild with MSVC only into a NEW file under tmp/ (see INDEX.md section 7).')
    }

    if ($TaskText -match '(?i)\.mll|\.cpp\b|\.hpp\b|\.exe\b|compil|компилир|загрузк\w*\s+dll|LoadLibrary|cl /LD|vcvars|rebuild|stub|\.dll\b') {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Detected scenario: C++ compilation (exe / DLL / MLL)')
        [void]$sb.AppendLine('Important:')
        [void]$sb.AppendLine(('- Compilable C++ work may require a standalone build: missing sources, a stub, a test piece. MSVC toolchain is configured in USER CONFIG of TeamWorkAI.ps1: vcvars64.bat=' + [string]$MsvcVcVars + ' -> cl (one shell: cmd /c <vcvars> >nul 2>&1 && cl ..., recipes in INDEX.md section 7). If that path does not exist on disk (VS reinstalled), resolve the new root with vswhere=' + [string]$MsvcVsWhere + ' and update the USER CONFIG block - never hardcode compiler paths elsewhere.'))
        [void]$sb.AppendLine('- Same pipeline produces .exe, .dll and .mll (Maya plugin). .mll is a compiled binary: never read or write it as text; obtain it only by compilation with output under tmp/.')
        [void]$sb.AppendLine('- Base-name cross search works both ways: intro.cpp -> intro.h and dll/intro.dll; intro.dll or intro.mll -> intro.cpp and intro.h. Search by base name before declaring a counterpart missing.')
        [void]$sb.AppendLine('- Existing binaries are read-only; rebuild only into a NEW file under tmp/.')
    }

    if ($TaskText -match '(?i)\bGUI\b|shelf|window|viewport|mouseClicks|scriptJob|maya\.exe|scene node|attribute|buildMeMainWindow|MAYA_VERIFICATION') {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Detected scenario: Maya GUI verification')
        if (Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\30-maya-verification.md') {
            [void]$sb.AppendLine('Required next read:')
            [void]$sb.AppendLine('- .clinerules/30-maya-verification.md')
        }
        if (Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\techContext.md') {
            [void]$sb.AppendLine('- relevant runtime sections of .clinerules/techContext.md')
        }
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Important:')
        [void]$sb.AppendLine('- mayabatch exit code 0 is not proof of GUI correctness.')
        [void]$sb.AppendLine('- For UI verification, produce tmp/MAYA_VERIFICATION.json or use structured twa.check(...).done(...) evidence.')
        [void]$sb.AppendLine('- Do not substitute mayapy or mayabatch for maya.exe when actual GUI behavior matters.')
    }

    if ($TaskText -match '(?i)HEAD_MSG|\bmode\b|part1|part2|part3|variables|proc_server|proc_make_control|\bmake\b|\bbuild\b|correction|suff|stufName') {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Detected scenario: symbol / mode navigation')
        if (Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\20-symbol-map.md') {
            [void]$sb.AppendLine('Required next read:')
            [void]$sb.AppendLine('- .clinerules/20-symbol-map.md')
        }
        if (Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\000-architecture.md') {
            [void]$sb.AppendLine('- relevant sections of .clinerules/000-architecture.md')
        }
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Important:')
        [void]$sb.AppendLine('- Enumerate whichIsActually(...) calls before declaring a symbol undefined.')
        [void]$sb.AppendLine('- Expand f-string mode calls using known modeType values.')
        [void]$sb.AppendLine('- A symbol missing in one file is not proof that it is missing globally.')
    }

    return $sb.ToString().TrimEnd()
}

function Verify-BootstrapEvidence {
    param(
        [object]$Messages,
        [string]$ToolLogPath,
        [bool]$BootstrapInjected,
        [int]$RoundNumber
    )

    # Before the second round we do not force the reminder yet.
    if ($RoundNumber -lt 2) {
        return $true
    }

    # Rules-free workspace (installed copy without .clinerules): there is no
    # bootstrap to verify - mirror the early return for a rules config with
    # zero forced files below.
    $verifyRulesRoot = [string](Get-Variable -Name ActiveWorkspaceRoot -Scope Script -ValueOnly -ErrorAction SilentlyContinue)
    if ([string]::IsNullOrWhiteSpace($verifyRulesRoot)) {
        $verifyRulesRoot = [string](Get-Variable -Name CanonicalRoot -Scope Script -ValueOnly -ErrorAction SilentlyContinue)
    }
    $verifyRulesOk = $false
    if (-not [string]::IsNullOrWhiteSpace($verifyRulesRoot)) {
        $verifyRulesDir = Join-Path $verifyRulesRoot '.clinerules'
        $verifyRulesOk = ((Test-Path -LiteralPath $verifyRulesDir -PathType Container) -and (Test-Path -LiteralPath (Join-Path $verifyRulesDir '00-workspace-boundary.md') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $verifyRulesDir 'INDEX.md') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $verifyRulesDir '000-architecture.md') -PathType Leaf))
    }
    if (-not $verifyRulesOk) {
        return $true
    }

    # If the chat config exists and has no forced rules, bootstrap is not
    # required at all: no ACK and no file reads are demanded.
    $wsRulesConfig = Read-TeamWorkAIRulesConfig
    if ($null -ne $wsRulesConfig) {
        $forcedRules = Get-TeamWorkAIRulesForced
        if ($forcedRules.Count -eq 0) {
            return $true
        }
    }

    $assistantText = Get-AssistantEvidenceText -Messages $Messages
    $hasAck = $assistantText -match 'BOOTSTRAP_ACK'

    # If the runner injected bootstrap into the system prompt, the model is not
    # required to read the files through tools. The required evidence is ACK
    # in the assistant response.
    if ($BootstrapInjected) {
        return $hasAck
    }

    # If bootstrap was not injected, the model must have read the files.
    $logText = ''

    if (-not [string]::IsNullOrWhiteSpace($ToolLogPath)) {
        if (Test-Path -LiteralPath $ToolLogPath -PathType Leaf) {
            try {
                $logText = Get-Content -LiteralPath $ToolLogPath -Raw -Encoding UTF8
            }
            catch {
                $logText = ''
            }
        }
    }

    $hasBoundary = $logText -match '00-workspace-boundary'
    $hasIndex = $logText -match 'INDEX\.md'
    $hasArchitecture = $logText -match 'architecture\.md'

    return ($hasAck -and $hasBoundary -and $hasIndex -and $hasArchitecture)
}

function Get-BootstrapReminder {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Workspace
    )

    $wsRoot = Get-BootstrapProjectRoot -Workspace $Workspace

    # Op. 11d плана: строки с путями печатаются только если вердикт visible;
    # при удалённых директориях reminder не требует их в ACK.
    $remBoundaryVisible = Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\00-workspace-boundary.md'
    $remIndexVisible = Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\INDEX.md'
    $remArchVisible = Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\\000-architecture.md'
    $remDllVisible = Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\10-whichisactually-and-dll.md'
    $remSymVisible = Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\20-symbol-map.md'
    $remMayaVisible = Test-TeamWorkAIRuleHintVisible -Relative '.clinerules\30-maya-verification.md'

    # Never point the reminder at files that do not exist on disk (rules-free
    # or partial .clinerules): existence filter for every listed path.
    $remProfileRel = Get-ProfileProtocolPath
    $remProfileExists = (-not [string]::IsNullOrWhiteSpace([string]$remProfileRel)) -and (Test-Path -LiteralPath (Join-Path $wsRoot ([string]$remProfileRel)) -PathType Leaf)
    if (-not (Test-Path -LiteralPath (Join-Path $wsRoot '.clinerules\00-workspace-boundary.md') -PathType Leaf)) { $remBoundaryVisible = $false }
    if (-not (Test-Path -LiteralPath (Join-Path $wsRoot '.clinerules\INDEX.md') -PathType Leaf)) { $remIndexVisible = $false }
    if (-not (Test-Path -LiteralPath (Join-Path $wsRoot '.clinerules\000-architecture.md') -PathType Leaf)) { $remArchVisible = $false }
    if (-not (Test-Path -LiteralPath (Join-Path $wsRoot '.clinerules\10-whichisactually-and-dll.md') -PathType Leaf)) { $remDllVisible = $false }
    if (-not (Test-Path -LiteralPath (Join-Path $wsRoot '.clinerules\20-symbol-map.md') -PathType Leaf)) { $remSymVisible = $false }
    if (-not (Test-Path -LiteralPath (Join-Path $wsRoot '.clinerules\30-maya-verification.md') -PathType Leaf)) { $remMayaVisible = $false }

    $remNum = 0
    $remList = [System.Collections.Generic.List[string]]::new()
    if ($remBoundaryVisible) { $remNum++; $remList.Add(('{0}. .clinerules/00-workspace-boundary.md' -f $remNum)) }
    if ($remIndexVisible) { $remNum++; $remList.Add(('{0}. .clinerules/INDEX.md' -f $remNum)) }
    if ($remArchVisible) { $remNum++; $remList.Add(('{0}. .clinerules/000-architecture.md' -f $remNum)) }
    if ($remProfileExists) { $remNum++; $remList.Add(('{0}. The selected profile protocol via read_rules doc=profile' -f $remNum)) }
    $remListText = ($remList -join "`n")

    $remAckLines = [System.Collections.Generic.List[string]]::new()
    $remAckLines.Add('BOOTSTRAP_ACK:')
    if ($remBoundaryVisible) { $remAckLines.Add('- boundary: loaded') }
    if ($remIndexVisible) { $remAckLines.Add('- index: loaded') }
    if ($remArchVisible) { $remAckLines.Add('- architecture: loaded') }
    $remAckLines.Add('- selected_scenario: <none or document name>')
    $remAckLines.Add('- planned_reads: <max 2 documents>')
    $remAckText = ($remAckLines -join "`n")

    $remExtra = [System.Collections.Generic.List[string]]::new()
    if ($remDllVisible) {
        $remExtra.Add('')
        $remExtra.Add('If the task mentions whichIsActually, kiss, .bm, executePythonCodeInMemory, PyRun_SimpleString, or marshal, also read:')
        $remExtra.Add('.clinerules/10-whichisactually-and-dll.md')
    }
    if ($remSymVisible) {
        $remExtra.Add('')
        $remExtra.Add('If the task mentions HEAD_MSG, mode, part1, part2, variables, proc_server, or proc_make_control, also read:')
        $remExtra.Add('.clinerules/20-symbol-map.md')
    }
    if ($remMayaVisible) {
        $remExtra.Add('')
        $remExtra.Add('If the task requires Maya GUI verification, also read:')
        $remExtra.Add('.clinerules/30-maya-verification.md')
    }
    $remExtraText = ''
    if ($remExtra.Count -gt 0) { $remExtraText = "`n" + ($remExtra -join "`n") }

    return @"
[DISPATCHER SYSTEM REMINDER]

Mandatory bootstrap evidence was not verified.

Before continuing, confirm that you have loaded:

$remListText

If these files were injected by the runner, respond with:

$remAckText

If they were not injected, read them now using the available read tool.
$remExtraText

Then emit the BOOTSTRAP_ACK block as defined in INDEX section 9.1 before proceeding with project investigation.

Project root for rule resolution: $wsRoot

Do not continue with list_files, search_files, or source-file reads until BOOTSTRAP_ACK is present in your assistant response.
"@
}

function Get-ProfileProtocolPath {
    switch ($RunProfile) {
        'dev' { return '.clinerules\ask.md' }
        'audit' { return '.clinerules\teamworkai.md' }
        'act' { return '.clinerules\act.md' }
        default { return $null }
    }
}

function Get-ConfiguredModels {
    switch ($RunProfile) {
        'dev' { return @($DevModels) }
        'audit' {
            if ($AuditMode -eq 'sequential') { return @($AuditSequentialModels) }
            return @($AuditIndependentModels)
        }
        'act' { return @($ActModels) }
        default { throw "Неизвестный профиль: $RunProfile" }
    }
}

function Get-ServerModelInfo {
    param([string[]]$Models)
    $headers = @{ Authorization = "Bearer $ApiToken" }
    $uri = $ModelsUrl
    if ([string]::IsNullOrWhiteSpace($uri)) { $uri = ($ApiUrl -replace '/chat/completions$', '/models') }
    $response = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -TimeoutSec 30
    $live = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($response.data)) {
        $id = [string]$entry.id
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        $live.Add($id)
        $ctx = 0
        $ctxFromArgs = 0
        $budget = 0
        $topP = $null
        $topK = $null
        $ctxValue = Get-ObjectValue -Object $entry -Name 'context_length' -Default 0
        if ($ctxValue) { $ctx = [int]$ctxValue }
        $status = Get-ObjectValue -Object $entry -Name 'status'
        $argList = @()
        if ($status) { $argList = @(Get-ObjectValue -Object $status -Name 'args' -Default @()) }
        for ($i = 0; $i -lt ($argList.Count - 1); $i++) {
            if ($argList[$i] -eq '--ctx-size') { [void][int]::TryParse([string]$argList[$i + 1], [ref]$ctxFromArgs) }
            if ($argList[$i] -eq '--reasoning-budget') { [void][int]::TryParse([string]$argList[$i + 1], [ref]$budget) }
            if ($argList[$i] -eq '--top-p') { $topP = [string]$argList[$i + 1] }
            if ($argList[$i] -eq '--top-k') { $topK = [string]$argList[$i + 1] }
        }
        if ($ctxFromArgs -gt 0) { $ctx = $ctxFromArgs }
        $script:ServerCtx[$id] = $ctx
        $script:ServerBudget[$id] = $budget
        $script:ServerTopP[$id] = $topP
        $script:ServerTopK[$id] = $topK
    }
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($requiredAlias in $Models) {
        $found = $false
        foreach ($liveId in $live) {
            if ([string]::Equals(([string]$liveId).Trim(), ([string]$requiredAlias).Trim(), [StringComparison]::OrdinalIgnoreCase)) {
                $found = $true
                break
            }
        }
        if (-not $found) { $missing.Add([string]$requiredAlias) }
    }
    if ($missing.Count -gt 0) {
        throw ("У роутера отсутствуют модели: {0}. Найдено: {1}." -f ($missing -join ', '), ($live -join ', '))
    }
    return ,$live.ToArray()
}

function Get-HttpStatusCodeFromError {
    param([object]$ErrorRecord)
    try {
        $response = $ErrorRecord.Exception.Response
        if ($null -ne $response) { return [int]$response.StatusCode }
    }
    catch { }
    return 0
}

function Test-IsTransientServerError {
    param([string]$Message)
    return ($Message -match '(?i)timeout|timed out|operation has timed out|connection.*(refused|reset|closed)|temporarily unavailable|\b(500|502|503|504)\b')
}

function Set-TeamWorkAIServerRecoveryRequired {
    param([string]$Model, [string]$Reason)
    $script:ServerRecoveryRequired = $true
    $script:ServerRecoveryModel = $Model
    $script:ServerRecoveryReason = $Reason
}

function Test-LlamaServerHealth {
    param([int]$TimeoutSec = 5)
    try {
        $response = Invoke-RestMethod -Method Get -Uri $ServerHealthUrl -Headers @{ Authorization = "Bearer $ApiToken" } -TimeoutSec ([Math]::Max(1, $TimeoutSec))
        $status = [string](Get-ObjectValue -Object $response -Name 'status' -Default '')
        if ($status -and $status -ne 'ok') {
            return [pscustomobject]@{ Ready = $false; Reason = ("health_status={0}" -f $status); StatusCode = 200 }
        }
        return [pscustomobject]@{ Ready = $true; Reason = 'health_ok'; StatusCode = 200 }
    }
    catch {
        $code = Get-HttpStatusCodeFromError -ErrorRecord $_
        return [pscustomobject]@{ Ready = $false; Reason = $_.Exception.Message; StatusCode = $code }
    }
}

function Get-RouterModelRuntimeStatus {
    param([string]$Model, [int]$TimeoutSec = 5)
    try {
        $response = Invoke-RestMethod -Method Get -Uri $RouterModelsUrl -Headers @{ Authorization = "Bearer $ApiToken" } -TimeoutSec ([Math]::Max(1, $TimeoutSec))
        foreach ($entry in @($response.data)) {
            $id = [string](Get-ObjectValue -Object $entry -Name 'id' -Default '')
            if ([string]::Equals($id.Trim(), $Model.Trim(), [StringComparison]::OrdinalIgnoreCase)) {
                $statusObject = Get-ObjectValue -Object $entry -Name 'status' -Default $null
                $value = [string](Get-ObjectValue -Object $statusObject -Name 'value' -Default 'unknown')
                $failed = [bool](Get-ObjectValue -Object $statusObject -Name 'failed' -Default $false)
                $exitCode = Get-ObjectValue -Object $statusObject -Name 'exit_code' -Default $null
                return [pscustomobject]@{ Found = $true; Value = $value.ToLowerInvariant(); Failed = $failed; ExitCode = $exitCode; Reason = '' }
            }
        }
        return [pscustomobject]@{ Found = $false; Value = 'unknown'; Failed = $false; ExitCode = $null; Reason = ("Model alias not found in router /models: {0}" -f $Model) }
    }
    catch {
        return [pscustomobject]@{ Found = $false; Value = 'unknown'; Failed = $false; ExitCode = $null; Reason = $_.Exception.Message }
    }
}

function Get-RouterModelSlotState {
    param([string]$Model, [int]$TimeoutSec = 5)
    $encodedModel = [Uri]::EscapeDataString($Model)
    $uri = ($ServerSlotsUrl + '?model=' + $encodedModel + '&fail_on_no_slot=1')
    try {
        $response = Invoke-RestMethod -Method Get -Uri $uri -Headers @{ Authorization = "Bearer $ApiToken" } -TimeoutSec ([Math]::Max(1, $TimeoutSec))
        $slots = @($response)
        if ($slots.Count -eq 0) {
            return [pscustomobject]@{ Supported = $true; Busy = $null; Reason = 'slots_endpoint_returned_no_slots' }
        }
        $knownProcessing = 0
        $processingCount = 0
        foreach ($slot in $slots) {
            $value = Get-ObjectValue -Object $slot -Name 'is_processing' -Default $null
            if ($null -ne $value) {
                $knownProcessing++
                if ([bool]$value) { $processingCount++ }
            }
        }
        if ($knownProcessing -eq 0) {
            return [pscustomobject]@{ Supported = $true; Busy = $null; Reason = 'slots_response_missing_is_processing' }
        }
        return [pscustomobject]@{ Supported = $true; Busy = ($processingCount -gt 0); Reason = ("processing_slots={0}; total_slots={1}" -f $processingCount, $knownProcessing) }
    }
    catch {
        $code = Get-HttpStatusCodeFromError -ErrorRecord $_
        if ($code -eq 503) {
            return [pscustomobject]@{ Supported = $true; Busy = $true; Reason = 'router_reports_no_free_slot_http_503' }
        }
        if ($code -in @(404, 501)) {
            return [pscustomobject]@{ Supported = $false; Busy = $null; Reason = ("slots_endpoint_unavailable_http_{0}" -f $code) }
        }
        return [pscustomobject]@{ Supported = $false; Busy = $null; Reason = $_.Exception.Message }
    }
}

function Wait-TeamWorkAIServerRecovery {
    param([string]$PreviousModel)
    $timeout = [Math]::Max(5, [int]$ServerRecoveryTimeoutSec)
    $poll = [Math]::Max(1, [int]$ServerRecoveryPollSec)
    $deadline = (Get-Date).AddSeconds($timeout)
    $lastReason = 'recovery_not_started'

    while ((Get-Date) -lt $deadline) {
        $health = Test-LlamaServerHealth -TimeoutSec $ServerHealthTimeoutSec
        if (-not $health.Ready) {
            $lastReason = ('health_unavailable: ' + $health.Reason)
        }
        else {
            $modelState = Get-RouterModelRuntimeStatus -Model $PreviousModel -TimeoutSec $ServerHealthTimeoutSec
            if (-not $modelState.Found) {
                $lastReason = ('router_model_state_unavailable: ' + $modelState.Reason)
            }
            elseif ($modelState.Value -in @('unloaded', 'sleeping')) {
                return [pscustomobject]@{ Ready = $true; Reason = ("router_health_ok; previous_model_state={0}" -f $modelState.Value); WaitSec = [Math]::Round($timeout - [Math]::Max(0, ($deadline - (Get-Date)).TotalSeconds), 1) }
            }
            elseif ($modelState.Value -eq 'loaded') {
                $slotState = Get-RouterModelSlotState -Model $PreviousModel -TimeoutSec $ServerHealthTimeoutSec
                if (-not $slotState.Supported) {
                    $lastReason = ('slot_state_unverifiable: ' + $slotState.Reason)
                    return [pscustomobject]@{ Ready = $false; Reason = $lastReason; WaitSec = [Math]::Round($timeout - [Math]::Max(0, ($deadline - (Get-Date)).TotalSeconds), 1) }
                }
                if ($null -eq $slotState.Busy) {
                    $lastReason = ('slot_state_unknown: ' + $slotState.Reason)
                    return [pscustomobject]@{ Ready = $false; Reason = $lastReason; WaitSec = [Math]::Round($timeout - [Math]::Max(0, ($deadline - (Get-Date)).TotalSeconds), 1) }
                }
                if (-not $slotState.Busy) {
                    return [pscustomobject]@{ Ready = $true; Reason = ('router_health_ok; previous_model_state=loaded; ' + $slotState.Reason); WaitSec = [Math]::Round($timeout - [Math]::Max(0, ($deadline - (Get-Date)).TotalSeconds), 1) }
                }
                $lastReason = ('previous_model_slot_busy: ' + $slotState.Reason)
            }
            elseif ($modelState.Value -eq 'loading') {
                $lastReason = 'previous_model_still_loading'
            }
            else {
                $lastReason = ('unknown_previous_model_state: ' + $modelState.Value)
            }
        }
        $remaining = ($deadline - (Get-Date)).TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Seconds ([Math]::Min($poll, [Math]::Max(1, [int][Math]::Ceiling($remaining)))) }
    }

    return [pscustomobject]@{ Ready = $false; Reason = ("recovery_timeout_after_{0}s: {1}" -f $timeout, $lastReason); WaitSec = $timeout }
}

function Test-TeamWorkAIServerBeforeModel {
    param([string]$Model)
    if ($script:ServerCircuitOpen) {
        return [pscustomobject]@{ Ready = $false; Status = 'skipped_server_unavailable'; Reason = $script:ServerCircuitReason; WaitSec = 0 }
    }

    if ($script:ServerRecoveryRequired) {
        $previousModel = [string]$script:ServerRecoveryModel
        $triggerReason = [string]$script:ServerRecoveryReason
        Write-Host ("  [server-recovery] ожидание {0}; причина: {1}" -f $previousModel, $triggerReason) -ForegroundColor Yellow
        $recovery = Wait-TeamWorkAIServerRecovery -PreviousModel $previousModel
        if (-not $recovery.Ready) {
            $script:ServerCircuitOpen = $true
            $script:ServerCircuitReason = ("trigger={0}; recovery={1}" -f $triggerReason, $recovery.Reason)
            return [pscustomobject]@{ Ready = $false; Status = 'server_unavailable'; Reason = $script:ServerCircuitReason; WaitSec = $recovery.WaitSec }
        }
        Write-Host ("  [server-recovery] роутер восстановлен: {0}" -f $recovery.Reason) -ForegroundColor Green
        $script:ServerRecoveryRequired = $false
        $script:ServerRecoveryModel = $null
        $script:ServerRecoveryReason = ''
    }

    $health = Test-LlamaServerHealth -TimeoutSec $ServerHealthTimeoutSec
    if (-not $health.Ready) {
        $script:ServerCircuitOpen = $true
        $script:ServerCircuitReason = ('health_check_failed: ' + $health.Reason)
        return [pscustomobject]@{ Ready = $false; Status = 'server_unavailable'; Reason = $script:ServerCircuitReason; WaitSec = 0 }
    }
    return [pscustomobject]@{ Ready = $true; Status = 'ready'; Reason = 'health_ok'; WaitSec = 0 }
}

function Get-ServerSamplingCells {
    # Display-only view of the server-side sampling flags parsed from router args.
    # '-' means the server did not report the flag (llama-server defaults apply:
    # top-k 40, top-p 0.95, min-p 0.05 - verify in the llama-server log).
    param([string]$Model)
    $topP = '-'
    $topK = '-'
    if ($script:ServerTopP.ContainsKey($Model) -and -not [string]::IsNullOrWhiteSpace([string]$script:ServerTopP[$Model])) { $topP = [string]$script:ServerTopP[$Model] }
    if ($script:ServerTopK.ContainsKey($Model) -and -not [string]::IsNullOrWhiteSpace([string]$script:ServerTopK[$Model])) { $topK = [string]$script:ServerTopK[$Model] }
    return [pscustomobject]@{ TopP = $topP; TopK = $topK }
}

function New-ToolDefinition {
    param([string]$Name, [string]$Description, [object]$Properties, [string[]]$Required)
    return @{
        type = 'function'
        function = @{
            name = $Name
            description = $Description
            parameters = @{
                type = 'object'
                properties = $Properties
                required = @($Required)
            }
        }
    }
}

function Get-ToolDefinitions {
    param([string]$TaskText)
    $items = [System.Collections.Generic.List[object]]::new()
    $items.Add((New-ToolDefinition 'list_files' 'List entries in a narrow project directory. Start with a specific subdirectory; avoid recursive workspace-wide listing. Independent listings MUST be batched with other independent read-only calls in ONE response.' @{
        path = @{ type = 'string'; description = 'Relative path; use . for workspace root. Forward slashes only, e.g. py/forward.py; never send backslashes in JSON paths.' }
        recursive = @{ type = 'boolean'; description = 'List nested directories only when needed.' }
        max_entries = @{ type = 'integer'; minimum = 1; maximum = 500; description = 'Maximum entries; default 150.' }
    } @('path')))
    $items.Add((New-ToolDefinition 'read_file' 'Read a bounded line range from a text file using streaming I/O. Returns exact line numbers and a continuation pointer. For large files call list_symbols first and take only the needed windows or blocks. Independent reads MUST be batched with other independent read-only calls in ONE response. Images (png/jpg/jpeg/webp/gif/ico/bmp/tga) under tmp/ (any subfolder) or in the root screenshots/ folder are returned as IMAGE_READY: <path> - images are read VISUALLY (no line range applies); project images outside those locations are refused with EXCLUDED_BY_CONFIG.' @{
        path = @{ type = 'string'; description = 'Relative path inside active workspace. Forward slashes only, e.g. py/forward.py; never send backslashes in JSON paths.' }
        start_line = @{ type = 'integer'; minimum = 1; description = 'First line; default 1.' }
        line_count = @{ type = 'integer'; minimum = 1; maximum = 160; description = 'Maximum lines; default 120. Use larger only for a necessary cohesive block.' }
    } @('path')))
    $items.Add((New-ToolDefinition 'search_files' 'Stream-search readable files and return only matching lines with file and line numbers. Narrow path and file_pattern. Independent string searches (several queries or several files) MUST be batched in ONE response.' @{
        query = @{ type = 'string'; description = 'Literal text or regular expression.' }
        path = @{ type = 'string'; description = 'Narrow directory or file; default workspace root. Forward slashes only.' }
        file_pattern = @{ type = 'string'; description = 'Wildcard such as *.py; default *.' }
        regex = @{ type = 'boolean'; description = 'Treat query as a regular expression.' }
        case_sensitive = @{ type = 'boolean'; description = 'Case-sensitive search.' }
        max_results = @{ type = 'integer'; minimum = 1; maximum = 50; description = 'Maximum matching lines; default 30.' }
        context_lines = @{ type = 'integer'; minimum = 0; maximum = 2; description = 'Extra context lines around each hit; default 0 to save tokens.' }
        function_context = @{ type = 'boolean'; description = 'When true, annotate each hit with the enclosing function or class.' }
    } @('query')))
    $items.Add((New-ToolDefinition 'read_imports' 'Return only import/include/require/source lines of a file. Use it to see what a file depends on; resolve imported modules with list_files/search_files/list_symbols before declaring any symbol undefined.' @{
        path = @{ type = 'string'; description = 'Relative path; forward slashes only.' }
    } @('path')))
    $items.Add((New-ToolDefinition 'read_rules' 'Load project rules on demand. Without section returns a heading map; with section returns only that section.' @{
        doc = @{ type = 'string'; enum = @('index','boundary','coding','agent','memory','profile'); description = 'Rule document.' }
        section = @{ type = 'string'; description = 'Exact section number, such as 3 or 2.2. Omit for headings only.' }
    } @('doc')))

    # Tool access is identical in DEV, AUDIT and ACT. File mutation is guarded
    # separately by the workspace mutation policy in each file tool.
    $items.Add((New-ToolDefinition 'run_powershell' 'Run a complete Windows PowerShell 5.1 script synchronously under the current Windows account. Independent invocations (for example several web fetches via Invoke-WebRequest) MUST be batched with other independent calls in ONE response. Available in all profiles; DEV/AUDIT source files must remain unchanged outside tmp/. Best-effort mutation policy: the script runs with the current Windows user''s permissions; the AST/pattern guard and post-run workspace manifest are discipline controls, not an OS sandbox. If the result is ARG_TRUNCATED or PowerShell reports "The string is missing the terminator", YOUR script argument arrived incomplete - re-emit the COMPLETE script; this is not a tool limitation.' @{
        script = @{ type = 'string'; description = 'PowerShell source.' }
        timeout_sec = @{ type = 'integer'; minimum = 1; maximum = 21600; description = 'Timeout in seconds.' }
    } @('script')))
    $items.Add((New-ToolDefinition 'run_cmd' 'Run cmd.exe commands synchronously under the current Windows account. Independent invocations (for example several curl fetches) MUST be batched with other independent calls in ONE response. Source must be ASCII-only. C/C++ compilation with MSVC (cl) is allowed; write compiled output only to a NEW file under tmp/ (INDEX.md section 7). Available in all profiles. If the result is ARG_TRUNCATED, YOUR command argument arrived incomplete - re-emit the COMPLETE command; this is not a tool limitation.' @{
        command = @{ type = 'string'; description = 'cmd.exe command text; ASCII-only.' }
        timeout_sec = @{ type = 'integer'; minimum = 1; maximum = 21600; description = 'Timeout in seconds.' }
    } @('command')))
    $items.Add((New-ToolDefinition 'start_process' ('Run any available executable synchronously under timeout supervision. Use this for arbitrary applications, command-line utilities, scripts and custom batch jobs. For applications managed by an optional tool library, use that library''s dedicated tools. identity_fragment is mandatory: timeout cleanup verifies the child''s executable path, PID, creation time and identity fragment before terminating it. Best-effort mutation policy: shell and child processes run with the current Windows user''s permissions; the AST/pattern guard and post-run workspace manifest are discipline controls, not an OS sandbox. For C/C++ builds use the MSVC toolchain (vcvars64=' + [string]$MsvcVcVars + ' -> cl; if that path is missing, resolve the new root with vswhere=' + [string]$MsvcVsWhere + ' and update USER CONFIG); compiled output must be a NEW file under tmp/ (INDEX.md section 7).') @{
        executable = @{ type = 'string'; description = 'Executable path or application resolvable through PATH.' }
        arguments = @{ type = 'string'; description = 'Command-line arguments.' }
        working_directory = @{ type = 'string'; description = 'Directory inside active workspace; default workspace root.' }
        timeout_sec = @{ type = 'integer'; minimum = 1; maximum = 21600; description = 'Timeout in seconds.' }
        identity_fragment = @{ type = 'string'; description = 'Mandatory. A unique string that must appear in the child process command line. Timeout cleanup checks this value before terminating a child process; use a script path or unique job token included in arguments. The child is terminated only after executable path, PID, creation time and identity fragment are verified.' }
    } @('executable')))

    # Symbol navigation is a general-purpose read-only capability.
    $items.Add((New-ToolDefinition 'list_symbols' 'Build a one-pass line map of def/class/proc/function blocks: exact for .py, approximate (regex + brace depth) for .mel and common brace languages. Use before reading a large procedure library. Independent symbol lookups MUST be batched in ONE response.' @{
            path = @{ type = 'string'; description = 'Relative .py path; forward slashes only.' }
            filter = @{ type = 'string'; description = 'Optional substring of qualified symbol name.' }
            containing_line = @{ type = 'integer'; minimum = 1; description = 'Return the enclosing def/class block for this line instead of the full symbol map.' }
        } @('path')))
        $items.Add((New-ToolDefinition 'read_symbol' 'Read one complete function/class/proc block by symbol name or exact start line. Uses the line map plus a bounded stream read. Independent symbol reads MUST be batched in ONE response.' @{
            path = @{ type = 'string'; description = 'Relative .py path; forward slashes only.' }
            name = @{ type = 'string'; description = 'Symbol name, e.g. button or RigBuilder.makeIt.' }
            line = @{ type = 'integer'; minimum = 1; description = 'Exact start line from list_symbols; disambiguates duplicate names.' }
        } @('path')))

    if ($script:MayaModuleLoaded) {
        foreach ($mayaToolDefinition in @(Get-TeamWorkAIMayaToolDefinitions)) { $items.Add($mayaToolDefinition) }
    }


    $items.Add((New-ToolDefinition 'write_file' 'Create or replace a text file. ACT may write anywhere in its isolated workspace; DEV/AUDIT may write only under tmp/. Existing ACT files are backed up.' @{
        path = @{ type = 'string'; description = 'Relative path inside active workspace; DEV/AUDIT paths must be under tmp/.' }
        content = @{ type = 'string'; description = 'Complete file content.' }
        overwrite = @{ type = 'boolean'; description = 'Must be true to replace an existing file.' }
        encoding = @{ type = 'string'; enum = @('preserve', 'utf8', 'utf8_bom', 'ascii'); description = 'Encoding. .ps1 always UTF-8 BOM; .bat/.cmd ASCII.' }
    } @('path','content')))
    $items.Add((New-ToolDefinition 'edit_file' 'Apply one exact text replacement. ACT may edit its isolated workspace; DEV/AUDIT may edit only files under tmp/.' @{
        path = @{ type = 'string'; description = 'Relative path inside active workspace; DEV/AUDIT paths must be under tmp/.' }
        old_text = @{ type = 'string'; description = 'Exact existing text; must match once unless replace_all=true.' }
        new_text = @{ type = 'string'; description = 'Replacement text.' }
        replace_all = @{ type = 'boolean'; description = 'Replace all exact occurrences; default false.' }
    } @('path','old_text','new_text')))
    $items.Add((New-ToolDefinition 'delete_file' 'Delete one file. ACT may delete files in its isolated workspace; DEV/AUDIT may delete only files under tmp/. Directories are not accepted.' @{
        path = @{ type = 'string'; description = 'Relative file path inside active workspace; DEV/AUDIT paths must be under tmp/.' }
    } @('path')))
    if ($AllowInternet -or $AllowLocalNetwork) {
        $items.Add((New-ToolDefinition 'http_request' 'Make an HTTP request. Internet targets require AllowInternet; local/loopback targets require AllowLocalNetwork. Every target passes an SSRF guard: DNS is resolved in advance and private/loopback/link-local addresses are rejected unless the matching policy allows them. Independent requests MUST be batched: when several URLs do not depend on each other, send them as multiple tool_calls in ONE response instead of one URL per round; you may mix http_request with run_powershell (Invoke-WebRequest) and run_cmd (curl) calls in the same round. If the result is ARG_TRUNCATED, YOUR uri argument arrived incomplete - re-emit the COMPLETE URL; this is not a tool limitation.' @{
            uri = @{ type = 'string'; description = 'Absolute http or https URL.' }
            method = @{ type = 'string'; enum = @('GET','HEAD','POST','PUT','PATCH','DELETE'); description = 'HTTP method.' }
            headers = @{ type = 'object'; description = 'Optional HTTP headers.' }
            body = @{ type = 'string'; description = 'Optional request body.' }
            content_type = @{ type = 'string'; description = 'Content-Type for request body.' }
        } @('uri')))
    }
    # Unified search tool: local files, libraries, web search.
    # Recommended escalation (manual, not automatic): local -> libraries -> portion -> sites -> web;
    # questions obviously unrelated to the current project go straight to scope=web.
    # Инструменты поиска объявляются модели только когда модуль Search загружен.
    if ($script:SearchModuleLoaded) {
        $items.Add((New-ToolDefinition 'search' 'Unified search across local files, installed libraries, and web search. Choose scope directly; escalation is a recommendation, not automatic. General knowledge questions (weather, news, facts, external documentation): use scope=web immediately, without walking the project scopes. Questions about installed libraries or programs (OpenSSL, PHP, Python, C++, Maya): use scope=libraries; for Maya command help prefer maya_status, maya_command or cmds.help via maya_batch. Local search never leaves the workspace and never scans the whole disk. For TWO OR MORE independent queries of ANY scope use parallel_search instead of sequential search rounds - it is mandatory, not optional. TWO-STAGE INTERNET SEARCH: stage 1 search(scope=web|sites) returns compact link previews in Matches (title + snippet); stage 2 read ONE best page with search(scope=read_url, url="<URL from Matches>", query="<what to find on the page>") - it downloads the page and returns CLEANED text (scripts, navigation and ads removed). Snippets are previews only, never full pages. Domain recipes (flights/weather/currency/news SSR endpoints) and the universal ladder are appended to Evidence of scope=sites|web; read_url may carry an SPA_SHELL mark for JS-only pages - they are auto-rendered via a headless browser when available (Evidence: RENDERED_HEADLESS; pass render=true to force) - follow its steps. scope=vision_check first returns the verdict on image reading in this run (VISION_OK / VISION_UNAVAILABLE) - the ORDER IS MANDATORY: capability first, screenshot second. scope=screen (system PrintScreen of the desktop; with window= it FIRST minimizes ALL windows with a system command, then makes the target window foreground, fullscreen and topmost on the empty desktop, THEN captures the whole screen) and scope=maya_shot (single Maya viewport playblast frame) are equally GATED and REQUIRE expect= (what must be visible on the PNG). NOT A TOOL: screenshot, screen, maya_shot (alias playblast), vision_check and read_url are NOT separate tools - they are VALUES of the scope parameter of this search tool; there is no tool named maya_shot or vision_check, so call them only as search with scope= (or inside parallel_search calls). MULTI-CAPTURE MANDATORY after VISION_OK: for a decisive YES/NO on whether an image proves a fact, send TWO (or THREE) capture search calls in ONE response on the same target - Maya work = scope=screen with window= PLUS scope=maya_shot or scope=playblast; browser or regular windows = scope=screenshot PLUS scope=screen - read EVERY returned PNG back (READ_BACK: pass the result Path to read_file EXACTLY as returned, never rebuild the path from memory) and compare each with expect; give the verdict only when all captures agree, otherwise report CAPTURE_MISMATCH. CAPTURE IS NOT PROOF for ANY capture scope: after every capture (screenshot, screen, maya_shot) you MUST read the PNG back with read_file, describe what is actually visible and verify it matches expect before claiming success; on mismatch report CAPTURE_MISMATCH. scope=screenshot takes a full-page PNG of the page in the headless browser (fullpage=false - viewport only) and is GATED: without a VISION_OK verdict from vision_check it is refused and no browser is launched; when VISION_UNAVAILABLE never call screenshot, work via DOM/text and never claim visual observations. For direct URL fetches prefer http_request - HTML responses are auto-converted to readable text.' @{
            query = @{ type = 'string'; description = 'Search query text.' }
            scope = @{ type = 'string'; enum = @('local','libraries','portion','web','sites','auto','read_url','screenshot','vision_check','screen','maya_shot','playblast'); description = 'Search scope. Default: local. sites = fixed whitelist of external sources (StackExchange, GitHub, Bing, registries, plus query-gated news/currency verticals BingNews/CBRDaily). read_url = stage 2: read ONE page by url and return cleaned text; SPA_SHELL mark = JS shell - follow its steps; an url WITHOUT scope automatically becomes read_url. vision_check = capability-first probe: returns VISION_OK or VISION_UNAVAILABLE for image reading in this run; call it BEFORE screenshot. screenshot = headless-browser PNG (full page by default, fullpage=false - viewport only), GATED: without a VISION_OK verdict it is refused and no browser is launched; forbidden when VISION_UNAVAILABLE - work via DOM/text and never claim visual observations. screen = SYSTEM PrintScreen of the whole desktop, same gate; optional window (process name or title substring) = step 1 PREPARE the target window (bring to foreground, restore from minimized, fullscreen, topmost) BEFORE the capture; empty window = raw desktop. playblast = alias of maya_shot (identical capture, no maya_ prefix - use it when you would otherwise be tempted to call a maya_* tool). maya_shot = single playblast frame of the Maya viewport via maya_command, same gate. screen and maya_shot REQUIRE expect (what must be visible). NONE of these scope values is a separate tool: always call them as search with scope=. Each capture stores its PNG into YOUR run screenshots folder ' + (Get-TeamWorkAIRunScreenshotsRelPath) + ' (create it if missing) and the result returns that exact Path - read it back with THAT path and save manually created PNGs to the same folder. CAPTURE IS NOT PROOF for ANY capture scope: after the PNG exists you MUST read_file it back, describe what is actually visible and compare it with expect; mismatch -> report CAPTURE_MISMATCH and never claim success from the capture alone.' }
            url = @{ type = 'string'; description = 'Page URL for scope=read_url (take it from Matches of stage 1). Ignored for other scopes.' }
            fullpage = @{ type = 'boolean'; description = 'scope=screenshot only. Default true = capture the WHOLE page; false = viewport only. Ignored for other scopes.' }
            window = @{ type = 'string'; description = 'scope=screen only: target window - process name (Opera, Maya, Code) or title substring. Empty = capture the whole desktop with NO window preparation. When set, preparation FIRST minimizes ALL windows (system minimize-all command), then restores the target onto the EMPTY desktop (foreground, fullscreen, topmost), then the full screen is captured.' }
            expect = @{ type = 'string'; description = 'scope=screen and scope=maya_shot (alias playblast) REQUIRED: what MUST be visible on the PNG, e.g. "Maya viewport with a polygon sphere". Without it the call is refused with MISSING_EXPECT. After any capture you MUST read_file the PNG back and verify the visible content matches expect before claiming anything.' }
            render = @{ type = 'boolean'; description = 'Force headless-browser render for scope=read_url (SPA pages whose plain HTTP fetch returns only a JS shell). SPA_SHELL pages are also auto-rendered when a local browser exists; pass render=true to force rendering without the shell heuristic.' }
            language = @{ type = 'string'; description = 'Programming language for local/libraries/portion search filtering.' }
            root_dir = @{ type = 'string'; description = 'Root directory for local/portion search.' }
            batch_size = @{ type = 'integer'; minimum = 1; description = 'Batch size for portion search.' }
            max_files = @{ type = 'integer'; minimum = 1; description = 'Maximum files for portion search.' }
            max_characters = @{ type = 'integer'; minimum = 1; description = 'Maximum characters read during portion search. This is not a model token count.' }
        } @('query')))
        # Parallel search tool: run several read-only search calls in one round.
        $items.Add((New-ToolDefinition 'parallel_search' 'Run several read-only search calls in ONE round through a RunspacePool (up to 4 parallel workers). MANDATORY when you have TWO OR MORE independent queries of any scope (local, libraries, portion, sites, web - and after VISION_OK the capture scopes screenshot, screen, maya_shot/playblast: for a solid YES/NO verdict batch TWO (or THREE) captures of the same target here (Maya: scope=screen + scope=maya_shot/playblast; browser or regular windows: scope=screenshot + scope=screen)) - never issue sequential search rounds; for example: web search for joke + web search for weather + libraries search for openssl version. Saves 2-3 rounds of sequential waiting. Each call is a search invocation with the same arguments as the search tool. wait_mode=all (default) returns every result; wait_mode=first returns the first finished result and cancels the rest. Read-only: never mutates files. Example: {"calls":[{"Name":"search","ArgumentsJson":"{\"query\":\"joke\",\"scope\":\"web\"}"},{"Name":"search","ArgumentsJson":"{\"query\":\"weather\",\"scope\":\"web\"}"}],"wait_mode":"all"}' @{
            calls = @{ type = 'array'; description = 'Array of search calls. Each item: {"Name":"search","ArgumentsJson":"<JSON string of search arguments>"}. Supported Names: search, search_files, list_files, read_file, read_imports, read_rules, list_symbols, read_symbol.' }
            wait_mode = @{ type = 'string'; enum = @('all','first'); description = 'all waits for every call; first returns the first finished result. Default: all.' }
        } @('calls')))
    }
    return ,$items.ToArray()
}

function Get-ToolFingerprint {
    # Semantic fingerprint for read-only tools. The model may spell the same
    # call differently between rounds: omitted optional fields, different key
    # order, extra whitespace, backslash paths, "./" prefixes. A raw-JSON hash
    # treats those variants as new calls, so the exact-repeat guard never
    # fires (KAT-Coder rounds 27+ sent variant JSON every round). Normalize
    # before hashing: seed omitted optional fields with the handler defaults,
    # collapse explicit defaults to the same seed, sort property names, trim
    # strings, unify path separators. Mutation and execution tools keep the
    # raw-JSON hash: their payloads are large and byte-exactness is the right
    # key for them.
    param([string]$Name, [string]$Arguments, [int]$StateEpoch = 0)
    $normalized = $Name + '|' + $Arguments
    if ($Name -in @('read_file','list_files','search_files','list_symbols','read_symbol','read_imports','read_rules')) {
        try {
            # Seed table mirrors the handler defaults exactly: a field absent
            # from the JSON must produce the same key as the same field sent
            # with its default value (file_pattern "*" vs omitted, etc.).
            $seedTable = @{
                'search_files' = @{ 'path' = '__DEFAULT__'; 'file_pattern' = '__DEFAULT__'; 'regex' = 'false'; 'case_sensitive' = 'false'; 'context_lines' = '0'; 'max_results' = '30' }
                'list_files'   = @{ 'path' = '__DEFAULT__'; 'recursive' = 'false'; 'max_entries' = '150' }
                'read_file'    = @{ 'path' = '__DEFAULT__'; 'start_line' = '1'; 'line_count' = [string]$DefaultFileReadLines }
                'list_symbols' = @{ 'path' = '__DEFAULT__'; 'filter' = '' }
                'read_symbol'  = @{ 'path' = '__DEFAULT__'; 'line' = '0' }
                'read_imports' = @{ 'path' = '__DEFAULT__' }
                'read_rules'   = @{ 'doc' = 'index'; 'section' = '' }
            }
            $seeds = if ($seedTable.ContainsKey($Name)) { $seedTable[$Name] } else { @{} }
            $map = @{}
            foreach ($sk in $seeds.Keys) { $map[$sk] = [string]$seeds[$sk] }
            $obj = ConvertFrom-Json -InputObject $Arguments -ErrorAction Stop
            foreach ($prop in $obj.PSObject.Properties) {
                $val = $prop.Value
                if ($null -eq $val) { continue }
                $text = if ($val -is [bool]) { if ($val) { 'true' } else { 'false' } } else { ([string]$val).Trim() }
                if ($prop.Name -eq 'query') { $text = ($text -replace '\s+', ' ').Trim() }
                if ($prop.Name -eq 'doc') { $text = $text.ToLowerInvariant() }
                if ($prop.Name -eq 'file_pattern' -and ($text -eq '*' -or [string]::IsNullOrEmpty($text))) { $text = '__DEFAULT__' }
                if ($prop.Name -eq 'path') {
                    $text = Sanitize-LLMPath -Path $text
                    $text = ($text -replace '^(?:\./)+', '').TrimEnd('/').ToLowerInvariant()
                    if ($text -eq '.' -or [string]::IsNullOrEmpty($text)) { $text = '__DEFAULT__' }
                }
                $map[$prop.Name] = $text
            }
            $parts = @($map.Keys | Sort-Object | ForEach-Object { $_ + '=' + $map[$_] })
            $normalized = $Name + '|' + ($parts -join '|')
        }
        catch { }
    }
    return (Get-HashText -Text ($normalized + "`nstate_epoch=$StateEpoch"))
}

# TEAMWORKAI-RULES-SOFT1 (PLAN-Rules-Read-Softening-and-Rules-Panel, Op. 2):
# определяет, является ли вызов read-тула 'правиловым' (чтение правил).
# Правиловые вызовы получают более мягкий лимит повторов $ReadRulesRepeatLimit,
# чем базовый $ReadRepeatLimit для остальных чтений.
# read_rules - всегда $true (инструмент по определению читает правила).
# Остальные read-тулы - $true только если путь из JSON-аргументов попадает в
# директории правил: .clinerules, memory-bank и directories из chat_rules_config.json.
# Ошибка разбора JSON -> $false, без throw (не должны ломать guard-логику).
function Test-TeamWorkAIRulesReadCall {
    param([string]$Name, [string]$ArgumentsJson)
    if ($Name -eq 'read_rules') { return $true }
    if ($Name -notin @('read_file','list_files','search_files','list_symbols','read_symbol','read_imports')) { return $false }
    $obj = $null
    try {
        if (-not [string]::IsNullOrWhiteSpace($ArgumentsJson)) {
            $obj = ConvertFrom-Json -InputObject $ArgumentsJson -ErrorAction Stop
        }
    }
    catch {
        return $false
    }
    $argPath = ''
    if ($null -ne $obj) { $argPath = [string](Get-ObjectValue -Object $obj -Name 'path' -Default '') }
    if ([string]::IsNullOrWhiteSpace($argPath)) { $argPath = '.' }
    $wsRoot = [string]$script:ActiveWorkspaceRoot
    if ([string]::IsNullOrWhiteSpace($wsRoot)) { $wsRoot = [string]$script:CanonicalRoot }
    if ([string]::IsNullOrWhiteSpace($wsRoot)) { return $false }
    # Нормализуем путь запроса к абсолютному для сравнения префиксов.
    $resolved = $null
    try {
        $normInput = $argPath -replace '/', '\'
        if ([System.IO.Path]::IsPathRooted($normInput)) { $resolved = [System.IO.Path]::GetFullPath($normInput) }
        else { $resolved = [System.IO.Path]::GetFullPath((Join-Path $wsRoot $normInput)) }
    }
    catch {
        return $false
    }
    # Собираем директории правил: дефолтные + из chat_rules_config.json.
    $rulesDirs = [System.Collections.Generic.List[string]]::new()
    foreach ($rulesName in @('.clinerules', 'memory-bank')) {
        try { $rulesDirs.Add([System.IO.Path]::GetFullPath((Join-Path $wsRoot $rulesName))) } catch { }
    }
    try {
        $rulesCfg = Read-TeamWorkAIRulesConfig
        if ($null -ne $rulesCfg) {
            foreach ($cfgDir in $rulesCfg.directories) {
                $dirPath = [string]$cfgDir.path
                if ([string]::IsNullOrWhiteSpace($dirPath)) { continue }
                try {
                    $normDir = $dirPath -replace '/', '\'
                    if ([System.IO.Path]::IsPathRooted($normDir)) { $rulesDirs.Add([System.IO.Path]::GetFullPath($normDir)) }
                    else { $rulesDirs.Add([System.IO.Path]::GetFullPath((Join-Path $wsRoot $normDir))) }
                }
                catch { }
            }
        }
    }
    catch { }
    foreach ($rulesDir in $rulesDirs) {
        if ([string]::IsNullOrWhiteSpace($rulesDir)) { continue }
        $dirTrim = $rulesDir.TrimEnd('\')
        if ([string]::Equals($resolved, $dirTrim, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($resolved.StartsWith($dirTrim + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-ToolArgValue {
    param([object]$ArgsObject, [string]$Name, [object]$Default = $null)
    return (Get-ObjectValue -Object $ArgsObject -Name $Name -Default $Default)
}

function Get-ToolDisplayDetails {
    param([string]$Name, [object]$Arguments)
    if ($Name -like 'maya_*' -and $script:MayaModuleLoaded) { return Get-TeamWorkAIMayaDisplayDetails -Name $Name -Arguments $Arguments }
    switch ($Name) {
        'read_rules' { return ('doc={0}; section={1}' -f (Get-ToolArgValue $Arguments 'doc' 'index'), (Get-ToolArgValue $Arguments 'section' '(headings)')) }
        'list_files' {
            $rawPath = [string](Get-ToolArgValue $Arguments 'path' '.')
            $cleanPath = Sanitize-LLMPath -Path $rawPath
            return ('path={0}; recursive={1}; max_entries={2}' -f $cleanPath, (Get-ToolArgValue $Arguments 'recursive' $false), (Get-ToolArgValue $Arguments 'max_entries' 300))
        }
        'read_file' {
            $rawPath = [string](Get-ToolArgValue $Arguments 'path' '')
            $cleanPath = Sanitize-LLMPath -Path $rawPath
            return ('path={0}; start_line={1}; line_count={2}' -f $cleanPath, (Get-ToolArgValue $Arguments 'start_line' 1), (Get-ToolArgValue $Arguments 'line_count' $DefaultFileReadLines))
        }
        'search_files' {
            $rawPath = [string](Get-ToolArgValue $Arguments 'path' '.')
            $cleanPath = Sanitize-LLMPath -Path $rawPath
            $query = ([string](Get-ToolArgValue $Arguments 'query' '') -replace '\s+', ' ').Trim()
            if ($query.Length -gt 120) { $query = $query.Substring(0, 120) + '...' }
            return ('path={0}; pattern={1}; query="{2}"' -f $cleanPath, (Get-ToolArgValue $Arguments 'file_pattern' '*'), $query)
        }
        'run_powershell' {
            $code = [string](Get-ToolArgValue $Arguments 'script' '')
            return ('script_chars={0}; timeout_sec={1}' -f $code.Length, (Get-ToolArgValue $Arguments 'timeout_sec' 300))
        }
        'run_cmd' {
            $command = [string](Get-ToolArgValue $Arguments 'command' '')
            return ('command_chars={0}; timeout_sec={1}' -f $command.Length, (Get-ToolArgValue $Arguments 'timeout_sec' 300))
        }
        'start_process' {
            $argumentsText = [string](Get-ToolArgValue $Arguments 'arguments' '')
            return ('executable={0}; arguments_chars={1}; timeout_sec={2}' -f (Get-ToolArgValue $Arguments 'executable' ''), $argumentsText.Length, (Get-ToolArgValue $Arguments 'timeout_sec' 300))
        }
        'delete_file' {
            $cleanPath = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $Arguments 'path' ''))
            return ('path={0}' -f $cleanPath)
        }
        'write_file' {
            $rawPath = [string](Get-ToolArgValue $Arguments 'path' '')
            $cleanPath = Sanitize-LLMPath -Path $rawPath
            $content = [string](Get-ToolArgValue $Arguments 'content' '')
            return ('path={0}; content_chars={1}; overwrite={2}' -f $cleanPath, $content.Length, (Get-ToolArgValue $Arguments 'overwrite' $false))
        }
        'edit_file' {
            $rawPath = [string](Get-ToolArgValue $Arguments 'path' '')
            $cleanPath = Sanitize-LLMPath -Path $rawPath
            $oldText = [string](Get-ToolArgValue $Arguments 'old_text' '')
            $newText = [string](Get-ToolArgValue $Arguments 'new_text' '')
            return ('path={0}; old_chars={1}; new_chars={2}; replace_all={3}' -f $cleanPath, $oldText.Length, $newText.Length, (Get-ToolArgValue $Arguments 'replace_all' $false))
        }
        'http_request' {
            return ('method={0}; uri={1}' -f (Get-ToolArgValue $Arguments 'method' 'GET'), (Protect-LogText -Text ([string](Get-ToolArgValue $Arguments 'uri' ''))))
        }
        'list_symbols' {
            $cleanPath = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $Arguments 'path' ''))
            return ('path={0}; filter={1}' -f $cleanPath, (Get-ToolArgValue $Arguments 'filter' ''))
        }
        'read_symbol' {
            $cleanPath = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $Arguments 'path' ''))
            return ('path={0}; name={1}; line={2}' -f $cleanPath, (Get-ToolArgValue $Arguments 'name' ''), (Get-ToolArgValue $Arguments 'line' 0))
        }
        'read_imports' {
            $cleanPath = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $Arguments 'path' ''))
            return ('path={0}' -f $cleanPath)
        }
        default { return '' }
    }
}

function Invoke-ListFilesTool {
    <#
    .SYNOPSIS
        Инструмент list_files: возвращает дерево файлов каталога.
    .DESCRIPTION
        Поддерживает рекурсию и ограничение числа записей; пути очищаются от выхода за воркспейс.
    #>
    param([object]$ArgsObject)
    $path = [string](Get-ToolArgValue $ArgsObject 'path' '.')
    $path = Sanitize-LLMPath -Path $path
    if ([string]::IsNullOrWhiteSpace($path)) { $path = '.' }
    $recursive = [bool](Get-ToolArgValue $ArgsObject 'recursive' $false)
    $limit = [int](Get-ToolArgValue $ArgsObject 'max_entries' 150)
    $limit = [Math]::Max(1, [Math]::Min(500, $limit))
    $full = Resolve-ActivePath -Path $path -AllowRoot -MustExist
    $item = Get-Item -LiteralPath $full -Force
    if (-not $item.PSIsContainer) { return (Get-FileMetadataText -Path $full) }
    $rows = New-Object System.Collections.Generic.List[string]
    $hidden = 0
    $hiddenExts = @{}
    $excludedCount = 0
    $excludedSamples = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($full)
    while ($stack.Count -gt 0 -and $rows.Count -lt $limit) {
        $current = $stack.Pop()
        foreach ($entry in (Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop | Sort-Object -Property @{ Expression = 'PSIsContainer'; Descending = $true }, Name)) {
            $rel = Get-ActiveRelativePath -FullPath $entry.FullName
            if (Test-ExcludedRelativePath -RelativePath $rel -IsDirectory:$entry.PSIsContainer) {
                $excludedCount++
                if ($excludedCount -le 20) {
                    if ($entry.PSIsContainer) {
                        $excludedSamples.Add(('[EXCLUDED] {0}/' -f $rel))
                    }
                    else {
                        $excludedSamples.Add(('[EXCLUDED] {0} ({1} bytes, {2})' -f $rel, $entry.Length, $entry.LastWriteTime.ToString('dd.MM.yyyy')))
                    }
                }
                continue
            }
            # Op. 11c плана: скрытые/отключённые правила не попадают в листинг (тихая фильтрация).
            if ((Get-TeamWorkAIRuleVerdict -FullPath $entry.FullName) -ne 'visible') { continue }
            if (Test-GeneratedRelativePath -RelativePath $rel -IncludeTemp:($full -match '(?i)(?:^|\\)tmp(?:\\|$)')) { continue }
            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($entry.PSIsContainer) {
                $rows.Add('[DIR]  ' + $rel)
                if ($recursive) { $stack.Push($entry.FullName) }
            }
            else {
                $tier = Get-StackTier -FullPath $entry.FullName
                if ($tier -eq 'out') {
                    $hidden++
                    $hx = [System.IO.Path]::GetExtension($entry.Name).ToLowerInvariant()
                    if ($hx) { $hiddenExts[$hx] = $true }
                }
                else {
                    $tag = if ($tier -eq 'listonly') { ' [LISTONLY]' } else { '' }
                    $rows.Add(('[FILE] {0}{1} ({2} bytes)' -f $rel, $tag, $entry.Length))
                }
            }
            if ($rows.Count -ge $limit) { break }
        }
    }
    if ($hidden -gt 0) {
        $topExts = (@($hiddenExts.Keys) | Sort-Object) -join ' '
        $rows.Add(('OTHER_EXTENSIONS_HIDDEN: {0} file(s) outside STACK={1} ({2}); read_file with an explicit known path still works.' -f $hidden, $script:StackPreset, $topExts))
    }
    if ($excludedCount -gt 0) {
        foreach ($sample in $excludedSamples) { $rows.Add($sample) }
        $rows.Add(('EXCLUDED_BY_CONFIG_HIDDEN: {0} entr(y/ies) exist on disk but are hidden by workspace config.' -f $excludedCount))
        $rows.Add('EXCLUDED_BY_CONFIG_HINT: excluded entries still exist on disk; read_file with an explicit path works for TEXT and source files, but png/jpg/bmp/tga IMAGES are readable ONLY under tmp/ or the root screenshots/ folder (IMAGE_READY) - project images elsewhere are refused by config, so do not chase excluded PNGs; reading bytes via PowerShell does NOT make an image visible to you (CAPTURE IS NOT PROOF). A missing build artifact may be visibility only: find sources by base name (intro.lib -> cpp/intro.cpp), then rebuild with MSVC into tmp/.')
    }
    if ($rows.Count -eq 0) { return 'No entries found.' }
    return ($rows -join "`n")
}

function Get-TeamWorkAIWebErrorBody {
    # TWAI-VISION-GATE: PS 5.1 Invoke-RestMethod кладёт в Exception.Message только
    # "(500) Internal Server Error". Диагностический текст ответа (например
    # "image input is not supported") лежит в теле ошибки - читаем его потоком.
    param([System.Management.Automation.ErrorRecord]$ErrorRecord)
    try {
        $resp = $ErrorRecord.Exception.Response
        if ($null -eq $resp) { return '' }
        $stream = $resp.GetResponseStream()
        if ($null -eq $stream -or -not $stream.CanRead) { return '' }
        try { if ($stream.CanSeek) { $stream.Position = 0 } } catch { }
        $reader = New-Object System.IO.StreamReader($stream)
        $bodyText = $reader.ReadToEnd()
        $reader.Close()
        return [string]$bodyText
    }
    catch { return '' }
}

$script:TeamWorkAIImageSupportCache = @{}   # model -> @{ Result; Stamp }

function Test-TeamWorkAIServerImageSupport {
    # TWAI-VISION-GATE (live probe): единственный достоверный ответ на вопрос
    # "принимает ли ЭТОТ сеанс сервера изображения".
    # Строка mmproj в ini НЕ является критерием: зрение бывает встроено в
    # основные веса (без mmproj), подключено внешним проектором mmproj или
    # отсутствует вовсе - поэтому спрашиваем сам endpoint input_tokens.
    # POST минимального 1x1 PNG:
    #   200 + input_tokens            -> $true  (сессия принимает картинки)
    #   тело ошибки "image input..."  -> $false (картинки отвергаются)
    #   прочее (401/404/таймаут/сеть) -> $null  (неопределённо - не врать)
    # Результат (включая $null) кэшируется ПО МОДЕЛИ на TTL 15 минут:
    # один процесс обслуживает 4 сида подряд, и общий кэш дал бы ложный
    # $false зрительному сиду после нетекстового (баг живого прогона S10).
    # -Force пере-пробует заново.
    param([string]$Model, [switch]$Force, [int]$TimeoutSec = 10)
    $activeModel = [string]$Model
    if ([string]::IsNullOrWhiteSpace($activeModel)) { $activeModel = [string]$script:ActiveModelName }
    $cacheKey = if ([string]::IsNullOrWhiteSpace($activeModel)) { '_no_model' } else { $activeModel }
    if (-not $Force -and $script:TeamWorkAIImageSupportCache.ContainsKey($cacheKey)) {
        $entry = $script:TeamWorkAIImageSupportCache[$cacheKey]
        if (((Get-Date) - [datetime]$entry.Stamp).TotalMinutes -le 15) { return $entry.Result }
    }
    $uri = [string]$InputTokensUrl
    if ([string]::IsNullOrWhiteSpace($uri)) {
        return $null
    }
    # Минимальный валидный 1x1 PNG.
    $png1x1 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
    $probeMessages = @(
        @{ role = 'user'; content = @(
            @{ type = 'text'; text = 'Describe the image in one word.' }
            @{ type = 'image_url'; image_url = @{ url = ('data:image/png;base64,' + $png1x1) } }
        ) }
    )
    # Имя модели ТЕКУЩЕГО сеанса даёт Run.ps1 ($script:ActiveModelName).
    # Гадать через /v1/models нельзя: роутер отдаёт ВСЕ загруженные модели,
    # и пробник на чужой модели дал бы ложный $true (VISION_OK). Без model
    # endpoint отвечает 400 - оставляем пустую попытку только как последний
    # шанс получить хоть какой-то сигнал; повтор той же модели страхует
    # от кратковременной занятости слота генерацией.
    # (имя модели уже вычислено выше для ключа кэша)
    $attemptModels = @('')
    if (-not [string]::IsNullOrWhiteSpace($activeModel)) { $attemptModels = @($activeModel, $activeModel) }
    $supported = $null
    foreach ($attemptModel in $attemptModels) {
        $probeObject = [ordered]@{ messages = $probeMessages; max_tokens = 1 }
        if (-not [string]::IsNullOrWhiteSpace($attemptModel)) { $probeObject['model'] = $attemptModel }
        $probeBody = ConvertTo-Json -InputObject $probeObject -Depth 8
        $probeHeaders = @{ Authorization = "Bearer $ApiToken" }
        try {
            $resp = Invoke-RestMethod -Method Post -Uri $uri -Headers $probeHeaders -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($probeBody)) -TimeoutSec $TimeoutSec -ErrorAction Stop
            $value = Get-ObjectValue -Object $resp -Name 'input_tokens' -Default $null
            $parsed = 0
            if ($null -ne $value -and [int]::TryParse([string]$value, [ref]$parsed)) { $supported = $true; break }
        }
        catch {
            $errBody = Get-TeamWorkAIWebErrorBody -ErrorRecord $_
            # Маркер ищем и в теле, и в сообщении исключения (некоторые
            # транспорты не отдают тело, но текст ошибки сохраняют).
            if (($errBody -match 'image input is not supported') -or
                ([string]$_.Exception.Message -match 'image input is not supported')) { $supported = $false; break }
            # Прочая ошибка (таймаут занятости слота и т.п.) - следующая попытка.
        }
    }
    $script:TeamWorkAIImageSupportCache[$cacheKey] = @{ Result = $supported; Stamp = Get-Date }
    return $supported
}

function Get-TeamWorkAIImageReadability {
    # Единая точка правды "читаемы ли изображения в этом ране" для
    # scope=vision_check и гейта scope=screenshot. Проверяет оба независимых
    # слоя отказа read_file: (1) маска *.png в $ExcludePatterns (EXCLUDED_BY_CONFIG),
    # (2) расширение в $BinaryReadExts (BINARY_FILE). Probe-путь берётся
    # относительным - работает одинаково в dev и ACT-копиях.
    # TWAI-VISION-GATE: это только СЛОИ ЧТЕНИЯ. Готовность сервера принимать
    # изображения проверяет отдельно Test-TeamWorkAIServerImageSupport (живой
    # пробник) - наличие строки mmproj в ini зрением не считается.
    param([string]$ProbeRelativePath = 'tmp\teamworkai\screenshots\probe.png')
    $rel = ([string]$ProbeRelativePath).Replace('/', '\')
    $leaf = Split-Path -Path $rel -Leaf
    $ext = [System.IO.Path]::GetExtension($leaf).ToLowerInvariant()

    # TWAI-VISION-SHOTS2 (V3): an image under tmp/ or in the root
    # screenshots/ folder is readable (exempt from masks and BINARY_FILE in
    # Test-ReadFileRequest). Whether the SERVER then accepts the attached
    # image is decided by the live probe (Test-TeamWorkAIServerImageSupport),
    # not by this layer.
    if (Test-TeamWorkAIReadableImagePath -RelativePath $rel) {
        return [pscustomobject]@{
            Allowed = $true
            Layer   = 'tmp'
            Reason  = ("IMAGE_READ_ALLOWED: '{0}' is under tmp/ or the root screenshots/ folder and is read visually (dispatcher attaches it as an image part)." -f $leaf)
        }
    }

    $patternHit = $false
    foreach ($m in $ExcludePatterns) {
        if (-not [string]::IsNullOrWhiteSpace($m) -and $leaf -like ([string]$m)) { $patternHit = $true; break }
    }
    if ($patternHit) {
        return [pscustomobject]@{
            Allowed = $false
            Layer   = 'patterns'
            Reason  = ("IMAGE_READ_BLOCKED: маска '{0}' в конфиге исключений рана запрещает читать изображения (слой EXCLUDED_BY_CONFIG)." -f $leaf)
        }
    }
    if ($ext -in $BinaryReadExts) {
        return [pscustomobject]@{
            Allowed = $false
            Layer   = 'binary'
            Reason  = ("IMAGE_READ_BINARY_BLOCKED: расширение {0} входит в BINARY_FILE-список - read_file отклоняет бинарные файлы." -f $ext)
        }
    }
    return [pscustomobject]@{
        Allowed = $true
        Layer   = 'none'
        Reason  = 'IMAGE_READ_ALLOWED: конфиг рана не запрещает чтение изображений.'
    }
}

function Test-ReadFileRequest {
    # Фаза 1: серийные проверки запроса read_file без чтения содержимого.
    # Возвращает объект с Ok=$false и Message для ранних отказов,
    # либо Ok=$true и подготовленный Request для фазы чтения.
    param([object]$ArgsObject)
    $path = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $ArgsObject 'path' ''))
    # Validate line-range inputs BEFORE [int] conversion so a
    # model cannot crash the tool with values like 2147483647 (Int32 overflow).
    $rawStart = Get-ToolArgValue $ArgsObject 'start_line' 1
    $rawCount = Get-ToolArgValue $ArgsObject 'line_count' $DefaultFileReadLines
    if ($rawStart -notmatch '^\d+$' -or $rawCount -notmatch '^\d+$') {
        return [pscustomobject]@{ Ok = $false; Message = "TOOL_ERROR: start_line and line_count must be positive integers. Got start_line='$rawStart' line_count='$rawCount'." }
    }
    if ([long]$rawStart -lt 1 -or [long]$rawCount -lt 1 -or [long]$rawStart -gt 10000000 -or [long]$rawCount -gt 10000000) {
        return [pscustomobject]@{ Ok = $false; Message = "TOOL_ERROR: line range exceeds sane project file size. start_line='$rawStart' line_count='$rawCount'. Check your input." }
    }
    $start = [int][Math]::Max(1, [long]$rawStart)
    $count = [int][Math]::Max(1, [Math]::Min($MaxFileReadLines, [long]$rawCount))
    $full = Resolve-ActivePath -Path $path -MustExist
    $relativePath = Get-ActiveRelativePath -FullPath $full
    # Op. 11c плана: скрытые/отключённые правила отвечают generic not-found,
    # как несуществующий файл, без раскрытия причины.
    $ruleVerdict = Get-TeamWorkAIRuleVerdict -FullPath $full
    if ($ruleVerdict -ne 'visible') {
        throw "Путь не существует: $path"
    }
    # TWAI-VISION-SHOTS2 (V3): images under tmp/ (the agent sandbox - full
    # ownership) and in the root screenshots/ folder are readable as images -
    # bypass masks, stack tier and BINARY_FILE (those still apply to every
    # other path). No line reading: the caller formats IMAGE_READY.
    if (Test-TeamWorkAIReadableImagePath -RelativePath $relativePath) {
        $sImgExt = [System.IO.Path]::GetExtension($full).ToLowerInvariant()
        $sImgItem = Get-Item -LiteralPath $full -Force
        if ($sImgItem.PSIsContainer) { throw 'read_file requires a file path, not a directory.' }
        if ($sImgItem.Length -gt 10485760) {
            return [pscustomobject]@{ Ok = $false; Message = ("IMAGE_TOO_LARGE: '{0}' is {1} bytes; the limit for visual reading is 10 MB." -f $relativePath, $sImgItem.Length) }
        }
        return [pscustomobject]@{
            Ok = $true
            Request = [pscustomobject]@{
                Full = $full
                RelativePath = $relativePath
                Start = 1
                Count = 1
                Ext = $sImgExt
                OutCount = 0
                SceneTextFallbackNote = $null
                IsImage = $true
                ImageBytes = [long]$sImgItem.Length
            }
        }
    }
    # 2.7.6: task reread guard. Reading the primary task file repeatedly is a
    # loop signature. 1st read OK, 2nd warning, 3rd+ blocked.
    $taskLocNorm = ([string]$script:TaskInputLocation).Replace('\','/').TrimStart('/').ToLowerInvariant()
    $relNorm = $relativePath.Replace('\','/').TrimStart('/').ToLowerInvariant()
    if (-not [string]::IsNullOrWhiteSpace($taskLocNorm) -and $taskLocNorm -eq $relNorm) {
        if (-not $script:TaskReadCounts.ContainsKey($relNorm)) { $script:TaskReadCounts[$relNorm] = 0 }
        $script:TaskReadCounts[$relNorm]++
        if ($script:TaskReadCounts[$relNorm] -ge 3) {
            return [pscustomobject]@{ Ok = $false; Message = ("TASK_REREAD_BLOCKED: task file '$relativePath' already read {0} times. Re-reading the task cannot produce new evidence. Proceed with the collected evidence and Maya tools; do not reread the task unless the dispatcher explicitly requests clarification." -f $script:TaskReadCounts[$relNorm]) }
        }
    }
    if (Test-ExcludedRelativePath -RelativePath $relativePath) {
        throw ("EXCLUDED_BY_CONFIG: '{0}' exists on disk but is excluded from this run. Do not retry this path.`n{1}`nA missing build artifact may be visibility only: find sources by base name (intro.lib -> cpp/intro.cpp). Images: png/jpg/bmp/tga under tmp/ or the root screenshots/ folder are readable as images (IMAGE_READY); project images elsewhere are refused by design - raw bytes via PowerShell are NOT a visual observation and never justify visual claims (CAPTURE IS NOT PROOF)." -f $relativePath, (Get-FileMetadataText -Path $full))
    }
    if ($RunProfile -eq 'audit' -and (Test-GeneratedReportPath -RelativePath $relativePath)) {
        throw 'AUDIT_READ_BOUNDARY: generated run data and backup directories are not source evidence.'
    }
    $stackTier = Get-StackTier -FullPath $full
    if ($stackTier -eq 'listonly') {
        return [pscustomobject]@{ Ok = $false; Message = ("LISTONLY_FILE: '$relativePath' is visible in listings only under STACK=$script:StackPreset; content reading is disabled.`n" + (Get-FileMetadataText -Path $full)) }
    }
    $ext = [System.IO.Path]::GetExtension($full).ToLowerInvariant()
    if ($ext -eq '.mb') { return [pscustomobject]@{ Ok = $false; Message = ("BINARY_SCENE: .mb is binary and must not be read as text.`n" + (Get-FileMetadataText -Path $full)) } }
    if ($ext -in $BinaryReadExts) {
        return [pscustomobject]@{ Ok = $false; Message = ("BINARY_FILE: text reading is disabled for $ext.`n" + (Get-FileMetadataText -Path $full)) }
    }
    $item = Get-Item -LiteralPath $full -Force
    if ($item.PSIsContainer) { throw 'read_file requires a file path, not a directory.' }
    if ($item.Length -gt 100000000) { throw "FILE_TOO_LARGE: $relativePath exceeds 100 MB; use search_files or a format-specific tool." }
    $outCount = 0
    if ($stackTier -eq 'out') { $outCount = Register-OutOfStackRead -RelativePath $relativePath }
    if ($ext -eq '.ma') {
        $sceneTextFallbackNote = 'SCENE_TEXT_FALLBACK: .ma is a Maya scene script read as non-authoritative raw text. Use this only to confirm node names / simple strings. Authoritative scene state must be verified through Maya tools.'
    }
    else {
        $sceneTextFallbackNote = $null
    }
    return [pscustomobject]@{
        Ok = $true
        Request = [pscustomobject]@{
            Full = $full
            RelativePath = $relativePath
            Start = $start
            Count = $count
            Ext = $ext
            OutCount = $outCount
            SceneTextFallbackNote = $sceneTextFallbackNote
        }
    }
}

function Format-ReadFileOutput {
    # Фаза 3: регистрация покрытия и сборка текстового ответа read_file.
    # Выполняется последовательно в основном потоке после фазы чтения.
    param(
        [object]$Request,
        [object]$Read
    )
    $relativePath = [string]$Request.RelativePath
    $ext = [string]$Request.Ext
    $count = [int]$Request.Count
    $outCount = [int]$Request.OutCount
    $sceneTextFallbackNote = $Request.SceneTextFallbackNote
    $read = $Read
    if ($read.Lines.Count -gt 0) {
        $script:LastReadCoverage = Register-ReadCoverage -RelativePath $relativePath -StartLine $read.StartLine -Lines @($read.RawLines)
    }

    $rows = New-Object System.Collections.Generic.List[string]
    $rows.Add("FILE: $relativePath")
    if ($sceneTextFallbackNote) { $rows.Add($sceneTextFallbackNote) }

    # Runtime Anchor: warn once per model if Python execution is requested but unavailable
    if (-not $script:PythonAnchorShown -and -not $script:MayaModuleLoaded) {
        $rawText = ($read.RawLines -join "`n")
        $needsPythonExec = ($rawText -match '(?im)\b(запуск|выполни|выполнить|запустить|проверить|протестируй|исполнить)\b[^\r\n]{0,80}\b(python|скрипт|программа|код)\b')
        if ($needsPythonExec -or $ext -eq '.py') {
            $script:PythonAnchorShown = $true
            if ($needsPythonExec) {
                $rows.Add('PYTHON_EXECUTION_UNAVAILABLE: this file asks for Python execution, but the only Python interpreter on this machine is mayapy (TeamWorkAI.Maya.ps1), which is NOT loaded in this run. Python execution is NOT TESTED in this run; report it as such. Reading and static analysis still work. Do not call python.exe/py.')
            }
            else {
                $rows.Add('PYTHON_NOTE: this run has no Python interpreter: no system python.exe/py, and mayapy requires TeamWorkAI.Maya.ps1, which is not loaded. Python execution is impossible in this run; mark related checks NOT TESTED. Reading and explaining .py files still works.')
            }
        }
    }

    if ($outCount -gt 0) {
        $rows.Add(('OUT_OF_STACK: {0} distinct file(s) read outside STACK={1} (warning threshold {2}).' -f $outCount, $script:StackPreset, $OutOfStackWarnAt))
    }

    if ($read.Lines.Count -eq 0) {
        $rows.Add(('RANGE_EMPTY: requested start_line is beyond EOF; the file has {0} lines.' -f $read.TotalLines))
        return ($rows -join "`n")
    }

    if ($read.Truncated) {
        $rows.Add(("LINES: {0}-{1} (output character limit reached; continue with start_line={2})" -f $read.StartLine, $read.EndLine, ($read.EndLine + 1)))
    }
    elseif ($read.ReachedEnd -and $read.Lines.Count -lt $count) {
        $rows.Add(("LINES: {0}-{1} (EOF reached)" -f $read.StartLine, $read.EndLine))
    }
    else {
        $rows.Add(("LINES: {0}-{1} (continue with start_line={2} if more context is required)" -f $read.StartLine, $read.EndLine, ($read.EndLine + 1)))
    }
    if ($read.StartLine -eq 1 -and -not $read.ReachedEnd) {
        $rows.Add('NAVIGATION_HINT: this file continues beyond the window; call list_symbols for the symbol map and read_symbol for the exact block instead of paging whole-file windows.')
    }
    foreach ($line in $read.Lines) { $rows.Add($line) }

    if ($null -ne $script:LastReadCoverage -and [int]$script:LastReadCoverage.TotalLines -ge $ReadCoverageMinLines -and [double]$script:LastReadCoverage.FreshOverlapRatio -ge $ReadCoverageWarnRatio) {
        $coverageSeverity = if ([double]$script:LastReadCoverage.FreshOverlapRatio -ge $ReadCoverageCriticalRatio) { 'CRITICAL' } else { 'WARNING' }
        $rows.Add(('READ_COVERAGE_{0}: {1}% of this range was already read unchanged ({2} repeated, {3} new, {4} changed lines). Do not shift the range slightly and reread it. Move to a different function/file, trace callers/callees, inspect imports, or run a diagnostic. Re-reading is allowed when you state a specific verification reason or the source has changed.' -f $coverageSeverity, $script:LastReadCoverage.OverlapPercent, $script:LastReadCoverage.RepeatedLines, $script:LastReadCoverage.NewLines, $script:LastReadCoverage.ChangedLines))
        if ([int]$script:LastReadCoverage.StaleLines -gt 0) {
            $rows.Add(('READ_COVERAGE_EXEMPT: {0} of {1} repeated line(s) were last read {2}+ round(s) ago and are exempt from this warning (fresh overlap {3}%).' -f [int]$script:LastReadCoverage.StaleLines, [int]$script:LastReadCoverage.RepeatedLines, $ReadCoverageRepeatWindowRounds, [double]$script:LastReadCoverage.FreshOverlapPercent))
        }
    }
    if ($ext -eq '.py' -and $read.Lines.Count -gt 0) {
        Register-LibraryImportAnchors -RelativePath $relativePath -StartLine $read.StartLine -Lines @($read.RawLines)
    }
    return ($rows -join "`n")
}

function Format-TeamWorkAIImageReadOutput {
    # TWAI-VISION-SHOTS1 (V2): read_file answer for an image. Only a short
    # TEXT marker goes into the tool result (MaxToolOutputChars would cut a
    # base64 PNG anyway); the dispatcher converts IMAGE_READY into an
    # image_url part when it builds the request body (V3).
    param([object]$Request)
    $rel = [string]$Request.RelativePath
    $bytes = [long]$Request.ImageBytes
    $rows = New-Object System.Collections.Generic.List[string]
    $rows.Add("FILE: $rel")
    $rows.Add(("IMAGE_READY: {0} ({1} bytes; ext={2})." -f $rel, $bytes, [string]$Request.Ext))
    $rows.Add('VISION_PROTOCOL: the dispatcher attaches this image to your request as an image part. After the tool result, describe what you see on the picture (OCR text, layout, colors). If the attachment does not arrive or you cannot perceive images, state that explicitly and fall back to DOM/text - never invent visual observations. Trust only a path equal to the Path returned by YOUR OWN capture call - screenshots folders are shared and may hold other runs PNGs; never read a foreign PNG as your capture result.')
    return ($rows -join "`n")
}

function Invoke-ReadFileTool {
    <#
    .SYNOPSIS
        Инструмент read_file: читает диапазон строк файла с проверками и форматированием.
    .DESCRIPTION
        Оркестрирует три фазы: проверка запроса, чтение, регистрация покрытия и вывод.
    #>
    # Оркестратор: фаза 1 (проверки) -> чтение -> фаза 3 (покрытие и формат).
    # Поведение одиночного вызова не изменилось относительно прежней версии.
    param([object]$ArgsObject)
    $check = Test-ReadFileRequest -ArgsObject $ArgsObject
    if (-not $check.Ok) { return [string]$check.Message }
    # TWAI-VISION-SHOTS1 (V2): image branch - no line reading, marker only.
    if ($check.Request.PSObject.Properties['IsImage'] -and [bool]$check.Request.IsImage) {
        return (Format-TeamWorkAIImageReadOutput -Request $check.Request)
    }
    $read = Read-StreamLineRange -Path $check.Request.Full -StartLine $check.Request.Start -LineCount $check.Request.Count -MaxChars ($MaxToolOutputChars - 1200)
    return Format-ReadFileOutput -Request $check.Request -Read $read
}

function Invoke-ParallelReadFileBatch {
    # Пакетное чтение для режима PORTIONED_READING_MODE.
    # Фаза 1: серийные проверки (зеркало guard-логики Invoke-AgentTool).
    param(
        [object[]]$Calls,
        [int]$MaxBatch = 10
    )
    if ($MaxBatch -lt 2) { return $null }
    $readCalls = @()
    foreach ($call in @($Calls)) {
        $functionPart = Get-ObjectValue -Object $call -Name 'function'
        $callName = [string](Get-ObjectValue -Object $functionPart -Name 'name' '')
        if ($callName -eq 'read_file') { $readCalls += $call }
    }
    if ($readCalls.Count -lt 2) { return $null }
    if ($readCalls.Count -gt $MaxBatch) { $readCalls = @($readCalls | Select-Object -First $MaxBatch) }
    $outcomes = [System.Collections.Generic.List[object]]::new()
    foreach ($call in $readCalls) {
        $toolId = [string](Get-ObjectValue -Object $call -Name 'id' '')
        if ([string]::IsNullOrWhiteSpace($toolId)) { continue }
        $functionPart = Get-ObjectValue -Object $call -Name 'function'
        $argumentsValue = Get-ObjectValue -Object $functionPart -Name 'arguments' '{}'
        if ($argumentsValue -is [string]) { $argumentsJson = $argumentsValue }
        else { $argumentsJson = ConvertTo-Json -InputObject $argumentsValue -Depth 30 -Compress }
        $fingerprint = ''
        try {
            if ($script:LoopDisabledToolName -eq 'read_file') {
                $script:ConversationStats.rejected_tool_calls++
                $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'rejected'; Fingerprint = ''; ArgsJson = $argumentsJson; Message = ("TOOL_REJECTED: 'read_file' is disabled for the rest of this run by the loop breaker (repeated rejected calls). This is a dispatcher limit, NOT an error or refusal by Maya. Use a different tool or write the final answer.") })
                continue
            }
            $fingerprint = Get-ToolFingerprint -Name 'read_file' -Arguments $argumentsJson -StateEpoch ([int]$script:WorkspaceMutationEpoch)
            if (-not $script:ToolCallCounts.ContainsKey($fingerprint)) { $script:ToolCallCounts[$fingerprint] = 0 }
            $script:ToolCallCounts[$fingerprint]++
            # Зеркало guard-логики Invoke-AgentTool: лимит зависит от того, правиловое ли чтение (Op. 4 плана).
            $batchRepeatLimit = if (Test-TeamWorkAIRulesReadCall -Name 'read_file' -ArgumentsJson $argumentsJson) { $ReadRulesRepeatLimit } else { $ReadRepeatLimit }
            if ($script:ToolCallCounts[$fingerprint] -gt $batchRepeatLimit) {
                $script:ConversationStats.rejected_tool_calls++
                if ($batchRepeatLimit -eq $ReadRulesRepeatLimit) {
                    $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'rejected'; Fingerprint = $fingerprint; ArgsJson = $argumentsJson; Message = ("RULES_REREAD_LIMIT (attempt {0}): this is a dispatcher allowance limit, not a loop detector verdict. The exact same rules-read call was already executed {0} times (allowed {1}); re-reading identical rules content cannot produce new evidence. Use a different path if you need another rule, or write the final answer from the rules already in context." -f $script:ToolCallCounts[$fingerprint], $ReadRulesRepeatLimit) })
                    continue
                }
                $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'rejected'; Fingerprint = $fingerprint; ArgsJson = $argumentsJson; Message = ("TOOL_REJECTED (attempt {0}): the exact same read_file call was already executed in this run; an identical repeat - including reordered, re-spelled or renamed arguments - cannot produce new evidence and will not be executed again. UNIVERSAL RULE: one intent = one query: for data spread across MANY files (all occurrences of a word, all functions/classes, anything) use ONE search_files with regex=true over the whole directory, or search scope=local, or batch independent reads in parallel_search in ONE response - do NOT iterate per-file windows with cosmetic variations. Otherwise stop investigating and write the final answer from the evidence already collected." -f $script:ToolCallCounts[$fingerprint]) })
                continue
            }
            if ($script:FailedToolCalls.ContainsKey($fingerprint)) {
                $script:ConversationStats.rejected_tool_calls++
                $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'rejected'; Fingerprint = $fingerprint; ArgsJson = $argumentsJson; Message = 'TOOL_REJECTED: This exact tool call already failed. This is a dispatcher guard, NOT an error or refusal by Maya. Do not repeat it; choose another method or arguments.' })
                continue
            }
            if ([string]::IsNullOrWhiteSpace($argumentsJson)) { $argsObject = [pscustomobject]@{} }
            else { $argsObject = ConvertFrom-Json -InputObject $argumentsJson -ErrorAction Stop }
            Assert-ToolAllowedInProfile -Name 'read_file' -Arguments $argsObject
            $check = Test-ReadFileRequest -ArgsObject $argsObject
            if (-not $check.Ok) {
                $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'blocked'; Fingerprint = $fingerprint; ArgsJson = $argumentsJson; Message = [string]$check.Message })
                continue
            }
            # TWAI-VISION-SHOTS1 (V2): image results carry a text marker only;
            # line reading would mangle the PNG - skip the parallel read phase.
            if ($check.Request.PSObject.Properties['IsImage'] -and [bool]$check.Request.IsImage) {
                $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'image'; Fingerprint = $fingerprint; ArgsJson = $argumentsJson; Message = (Format-TeamWorkAIImageReadOutput -Request $check.Request) })
                continue
            }
            $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'prepared'; Fingerprint = $fingerprint; ArgsJson = $argumentsJson; Request = $check.Request })
        }
        catch {
            if ($fingerprint) { $script:FailedToolCalls[$fingerprint] = $true }
            $outcomes.Add([pscustomobject]@{ ToolId = $toolId; Kind = 'error'; Fingerprint = $fingerprint; ArgsJson = $argumentsJson; Message = ('TOOL_ERROR: ' + $_.Exception.Message) })
        }
    }
    if ($outcomes.Count -eq 0) { return $null }
    # Фаза 2: параллельное чтение через RunspacePool (без $script:-состояния).
    $prepared = @($outcomes | Where-Object { $_.Kind -eq 'prepared' })
    $readMap = @{}
    if ($prepared.Count -gt 0) {
        $maxParallel = [Math]::Max(1, [int]$PortionedReadParallelism)
        if ($maxParallel -gt $prepared.Count) { $maxParallel = $prepared.Count }
        $maxChars = [int]($MaxToolOutputChars - 1200)
        $readerText = ((Get-Command -Name 'New-TextStreamReader' -CommandType Function).Definition + [Environment]::NewLine + (Get-Command -Name 'Read-StreamLineRange' -CommandType Function).Definition)
        $scriptText = ('param($Path, $StartLine, $LineCount, $MaxChars)' + [Environment]::NewLine + $readerText + [Environment]::NewLine + 'Read-StreamLineRange -Path $Path -StartLine $StartLine -LineCount $LineCount -MaxChars $MaxChars')
        $pool = $null
        $workers = @()
        try {
            $pool = Get-TeamWorkAIRunspacePool -MaxSize $maxParallel
            foreach ($item in $prepared) {
                $ps = [powershell]::Create()
                $ps.RunspacePool = $pool
                [void]$ps.AddScript($scriptText)
                [void]$ps.AddArgument([string]$item.Request.Full)
                [void]$ps.AddArgument([int]$item.Request.Start)
                [void]$ps.AddArgument([int]$item.Request.Count)
                [void]$ps.AddArgument([int]$maxChars)
                $workers += [pscustomobject]@{ Pipe = $ps; Handle = $ps.BeginInvoke(); Item = $item }
            }
            foreach ($worker in $workers) {
                try {
                    $output = $worker.Pipe.EndInvoke($worker.Handle)
                    if ($output -and $output.Count -gt 0) { $readMap[$worker.Item.ToolId] = $output[0] }
                }
                catch { }
            }
        }
        catch { }
        finally {
            foreach ($worker in $workers) { try { if ($worker.Pipe) { $worker.Pipe.Dispose() } } catch { } }
            # Пул общий (кэшируется в $script:SharedRunspacePool): здесь не закрываем.
        }
        # Откат: последовательное чтение запросов без данных из пула.
        foreach ($item in $prepared) {
            if ($readMap.ContainsKey($item.ToolId)) { continue }
            try {
                $readMap[$item.ToolId] = Read-StreamLineRange -Path $item.Request.Full -StartLine $item.Request.Start -LineCount $item.Request.Count -MaxChars $maxChars
            }
            catch { }
        }
    }
    # Фаза 3: последовательная регистрация покрытия, формат, evidence и лог.
    $results = @{}
    $coverageTable = @{}
    foreach ($outcome in $outcomes) {
        $argsObject = $null
        try {
            if ([string]::IsNullOrWhiteSpace($outcome.ArgsJson)) { $argsObject = [pscustomobject]@{} }
            else { $argsObject = ConvertFrom-Json -InputObject $outcome.ArgsJson -ErrorAction Stop }
        }
        catch { $argsObject = [pscustomobject]@{} }
        $resultText = ''
        $coverage = $null
        $logKind = 'tool'
        try {
            if ($outcome.Kind -eq 'prepared' -and $readMap.ContainsKey($outcome.ToolId)) {
                $script:LastReadCoverage = $null
                $resultText = [string](Format-ReadFileOutput -Request $outcome.Request -Read $readMap[$outcome.ToolId])
                $coverage = $script:LastReadCoverage
            }
            elseif ($outcome.Kind -eq 'prepared') {
                $resultText = 'TOOL_ERROR: parallel read produced no data for this file; retry the call.'
                $logKind = 'tool_error'
                if ($outcome.Fingerprint) { $script:FailedToolCalls[$outcome.Fingerprint] = $true }
            }
            else {
                $resultText = [string]$outcome.Message
                if ($outcome.Kind -eq 'error') { $logKind = 'tool_error' }
            }
            $resultText = Limit-ToolOutput -Text $resultText
            if ($outcome.Kind -ne 'rejected') {
                $null = Register-ToolEvidenceProgress -Name 'read_file' -Result $resultText -Coverage $coverage
                Write-ToolLog -Kind $logKind -Name 'read_file' -Arguments $argsObject -Result $resultText
            }
            $results[$outcome.ToolId] = $resultText
            $coverageTable[$outcome.ToolId] = $coverage
        }
        catch {
            $errText = 'TOOL_ERROR: ' + $_.Exception.Message
            if ($outcome.Fingerprint) { $script:FailedToolCalls[$outcome.Fingerprint] = $true }
            $null = Register-ToolEvidenceProgress -Name 'read_file' -Result $errText -Coverage $null
            Write-ToolLog -Kind 'tool_error' -Name 'read_file' -Arguments $argsObject -Result $errText
            $results[$outcome.ToolId] = $errText
            $coverageTable[$outcome.ToolId] = $null
        }
    }
    if ($results.Count -eq 0) { return $null }
    return [pscustomobject]@{ Results = $results; Coverage = $coverageTable }
}

function Get-PythonSymbolMap {
    param([string]$Path)
    $reader = New-TextStreamReader -Path $Path
    $symbols = [System.Collections.Generic.List[object]]::new()
    $open = [System.Collections.Generic.List[object]]::new()
    $lineNumber = 0
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $lineNumber++
            $trimmed = $line.TrimStart()
            if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith('#')) { continue }
            $indent = $line.Length - $trimmed.Length
            while ($open.Count -gt 0 -and $indent -le $open[$open.Count - 1].Indent) {
                $open[$open.Count - 1].EndLine = [Math]::Max($open[$open.Count - 1].Line, ($lineNumber - 1))
                $open.RemoveAt($open.Count - 1)
            }
            $match = [regex]::Match($line, '^([ \t]*)(async[ \t]+def|def|class)[ \t]+([A-Za-z_][A-Za-z0-9_]*)')
            if (-not $match.Success) { continue }
            $name = $match.Groups[3].Value
            $parents = @($open | ForEach-Object { $_.Name })
            $qualified = if ($parents.Count -gt 0) { (($parents + $name) -join '.') } else { $name }
            $symbol = [pscustomobject]@{
                Line = $lineNumber
                Indent = $match.Groups[1].Value.Length
                Kind = $match.Groups[2].Value
                Name = $name
                Signature = $line.Trim()
                Qualified = $qualified
                EndLine = 0
            }
            $symbols.Add($symbol)
            $open.Add($symbol)
        }
    }
    finally { $reader.Dispose() }
    foreach ($symbol in $open) { $symbol.EndLine = $lineNumber }
    return [pscustomobject]@{ Symbols = $symbols.ToArray(); TotalLines = $lineNumber; Accuracy = 'exact' }
}

function Get-CompiledRegex {
    # Кеш скомпилированных regex: шаблон компилируется один
    # раз и переиспользуется всеми вызывающими. Лимит кеша защищает от роста
    # при произвольных пользовательских шаблонах.
    param(
        [string]$Pattern,
        [Text.RegularExpressions.RegexOptions]$RegexOptions = [Text.RegularExpressions.RegexOptions]::None
    )
    if ($null -eq $script:CompiledRegexCache) { $script:CompiledRegexCache = @{} }
    $cacheKey = ('{0}|{1}' -f [int]$RegexOptions, $Pattern)
    $cachedRx = $script:CompiledRegexCache[$cacheKey]
    if ($null -eq $cachedRx) {
        if ($script:CompiledRegexCache.Count -ge 32) { $script:CompiledRegexCache.Clear() }
        $cachedRx = [Text.RegularExpressions.Regex]::new($Pattern, ([Text.RegularExpressions.RegexOptions]::Compiled -bor $RegexOptions))
        $script:CompiledRegexCache[$cacheKey] = $cachedRx
    }
    return $cachedRx
}

function Get-BraceLikeSymbolMap {
    # Approximate map for brace languages (mel, php, js, ts, c/cpp, cs):
    # declaration regex plus naive brace-depth tracking. Strings and comments
    # are not parsed; verify block bounds with read_file when precision matters.
    param([string]$Path, [string]$DeclRegex)
    $symbols = [System.Collections.Generic.List[object]]::new()
    $open = [System.Collections.Generic.List[object]]::new()
    $rx = Get-CompiledRegex -Pattern $DeclRegex
    $depth = 0
    $lineNumber = 0
    $reader = New-TextStreamReader -Path $Path
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $lineNumber++
            $depthAtStart = $depth
            $match = $rx.Match($line)
            if ($match.Success) {
                $name = $match.Groups['name'].Value
                $kind = ($match.Groups['kind'].Value -replace '\s+', ' ')
                $parent = $null
                for ($s = $open.Count - 1; $s -ge 0; $s--) {
                    if ($open[$s].Kind -eq 'class') { $parent = $open[$s].Name; break }
                }
                $qualified = if ($parent) { ($parent + '.' + $name) } else { $name }
                $symbol = [pscustomobject]@{
                    Line = $lineNumber
                    Indent = 0
                    Kind = $kind
                    Name = $name
                    Signature = $line.Trim()
                    Qualified = $qualified
                    EndLine = 0
                    DepthAtStart = $depthAtStart
                }
                $symbols.Add($symbol)
                $open.Add($symbol)
            }
            foreach ($ch in $line.ToCharArray()) {
                if ($ch -eq '{') { $depth++ }
                elseif ($ch -eq '}') { $depth = [Math]::Max(0, ($depth - 1)) }
            }
            while ($open.Count -gt 0 -and $depth -le $open[$open.Count - 1].DepthAtStart) {
                $open[$open.Count - 1].EndLine = $lineNumber
                $open.RemoveAt($open.Count - 1)
            }
        }
    }
    finally { $reader.Dispose() }
    foreach ($symbol in $open) { $symbol.EndLine = $lineNumber }
    return [pscustomobject]@{ Symbols = $symbols.ToArray(); TotalLines = $lineNumber; Accuracy = 'approximate (regex + brace depth)' }
}

function Get-SourceSymbolMap {
    param([string]$Path)
    $ext = [IO.Path]::GetExtension($Path).ToLowerInvariant()
    switch ($ext) {
        '.py' { return (Get-PythonSymbolMap -Path $Path) }
        '.mel' {
            return (Get-BraceLikeSymbolMap -Path $Path -DeclRegex '^(?<indent>[ \t]*)\b(?<kind>global\s+proc|proc)\b\s+(?:[A-Za-z_][A-Za-z0-9_]*\s+)?(?<name>[A-Za-z_][A-Za-z0-9_]*)\s*\(')
        }
        default {
            return (Get-BraceLikeSymbolMap -Path $Path -DeclRegex '(?<kind>function|class|struct|interface|enum)\s+(?<name>[A-Za-z_$][A-Za-z0-9_$]*)')
        }
    }
}

function Invoke-ListSymbolsTool {
    param([object]$ArgsObject)
    $path = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $ArgsObject 'path' ''))
    $filter = [string](Get-ToolArgValue $ArgsObject 'filter' '')
    $full = Resolve-ActivePath -Path $path -MustExist
    $rel = Get-ActiveRelativePath -FullPath $full
    if (Test-ExcludedRelativePath -RelativePath $rel) { throw ("EXCLUDED_BY_CONFIG: '{0}' exists on disk but is excluded from this run. Do not retry this path.`n{1}`nA missing build artifact may be visibility only: find sources by base name (intro.lib -> cpp/intro.cpp). Images: png/jpg/bmp/tga under tmp/ or the root screenshots/ folder are readable as images (IMAGE_READY); project images elsewhere are refused by design - raw bytes via PowerShell are NOT a visual observation and never justify visual claims (CAPTURE IS NOT PROOF)." -f $rel, (Get-FileMetadataText -Path $full)) }
    $tier = Get-StackTier -FullPath $full
    if ($tier -eq 'listonly') { throw 'LISTONLY_FILE: content reading is disabled under the active stack.' }
    if ($tier -eq 'out') { $null = Register-OutOfStackRead -RelativePath $rel }
    $extLower = [IO.Path]::GetExtension($full).ToLowerInvariant()
    if ($extLower -notin @('.py', '.mel', '.php', '.js', '.ts', '.jsx', '.tsx', '.c', '.h', '.cpp', '.hpp', '.cc', '.cs')) {
        throw 'list_symbols supports .py, .mel and common brace languages (php/js/ts/c/cpp/cs). For other files use search_files plus read_file.'
    }
    $map = Get-SourceSymbolMap -Path $full
    $symbols = @($map.Symbols)
    if ($symbols.Count -eq 0) {
        return "FILE: $rel`nNO_DEF_CLASS: top-level script code; total_lines=$($map.TotalLines). Use read_file with a targeted range."
    }
    if (-not [string]::IsNullOrWhiteSpace($filter)) {
        # TWAI-FILTER-OR: '|' в фильтре = альтернативы (ожидание модели). Сырой -like
        # матчит '|' буквально -> 0 совпадений -> модель повторяет тот же вызов.
        $filterParts = @([regex]::Split($filter, '\|') | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
        if ($filterParts.Count -eq 0) { $filterParts = @($filter) }
        $symbols = @($symbols | Where-Object { $symName = $_.Qualified; @($filterParts | Where-Object { $symName -like ('*' + $_ + '*') }).Count -gt 0 })
    }
    $totalSelected = $symbols.Count
    if ($symbols.Count -gt $MaxSymbolsInMap) { $symbols = @($symbols | Select-Object -First $MaxSymbolsInMap) }
    $rows = [System.Collections.Generic.List[string]]::new()
    $rows.Add("FILE: $rel")
    $rows.Add(("SYMBOLS: {0} shown of {1}; file_lines={2}; map={3}" -f $symbols.Count, $totalSelected, $map.TotalLines, $map.Accuracy))
    $rows.Add('Use read_symbol with path + name or exact line. Map is line-based and may not parse declarations inside multiline string literals.')
    foreach ($symbol in $symbols) {
        $sig = $symbol.Signature
        if ($sig.Length -gt 120) { $sig = $sig.Substring(0, 120) + '...' }
        $rows.Add(("L{0}-{1} ({2}) {3} | {4}" -f $symbol.Line, $symbol.EndLine, $symbol.Kind, $symbol.Qualified, $sig))
    }
    if ($totalSelected -gt $MaxSymbolsInMap) { $rows.Add(("SYMBOL_MAP_TRUNCATED: {0} additional symbols omitted; use filter=..." -f ($totalSelected - $MaxSymbolsInMap))) }
    # containing_line=N -> return the enclosing function/class so the
    # model can read the whole function instead of dead-ending on a top-level filter.
    $containingLine = Get-ToolArgValue $ArgsObject 'containing_line' 0
    if ($containingLine -match '^\d+$' -and [long]$containingLine -ge 1) {
        $cl = [int][long]$containingLine
        $found = $null
        foreach ($sym in @($map.Symbols)) {
            if ($cl -ge [int]$sym.Line -and $cl -le [int]$sym.EndLine) { $found = $sym; break }
        }
        if ($null -ne $found) {
            return ("FUNCTION: {0}`nSTART_LINE: {1}`nEND_LINE: {2}`nCONTAINING_LINE: {3}" -f $found.Qualified, $found.Line, $found.EndLine, $cl)
        }
        return ("FUNCTION: NONE_FOUND`nCONTAINING_LINE: {0} (no enclosing def/class in map; file_lines={1}). Use search_files function_context=true or read_file on the file." -f $cl, $map.TotalLines)
    }
    return ($rows -join "`n")
}

function Invoke-ReadSymbolTool {
    param([object]$ArgsObject)
    $path = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $ArgsObject 'path' ''))
    $name = [string](Get-ToolArgValue $ArgsObject 'name' '')
    # Validate 'line' before [int] conversion (Int32 overflow guard).
    $rawLine = Get-ToolArgValue $ArgsObject 'line' 0
    if ($rawLine -notmatch '^\d+$' -or [long]$rawLine -lt 1 -or [long]$rawLine -gt 10000000) {
        return "TOOL_ERROR: line must be a positive integer within project size. Got line='$rawLine'."
    }
    $atLine = [int][long]$rawLine
    $full = Resolve-ActivePath -Path $path -MustExist
    # Op. 11c плана: скрытые/отключённые правила отвечают generic not-found.
    if ((Get-TeamWorkAIRuleVerdict -FullPath $full) -ne 'visible') {
        throw "Путь не существует: $path"
    }
    $rel = Get-ActiveRelativePath -FullPath $full
    if (Test-ExcludedRelativePath -RelativePath $rel) { throw ("EXCLUDED_BY_CONFIG: '{0}' exists on disk but is excluded from this run. Do not retry this path.`n{1}`nA missing build artifact may be visibility only: find sources by base name (intro.lib -> cpp/intro.cpp). Images: png/jpg/bmp/tga under tmp/ or the root screenshots/ folder are readable as images (IMAGE_READY); project images elsewhere are refused by design - raw bytes via PowerShell are NOT a visual observation and never justify visual claims (CAPTURE IS NOT PROOF)." -f $rel, (Get-FileMetadataText -Path $full)) }
    $tier = Get-StackTier -FullPath $full
    if ($tier -eq 'listonly') { throw 'LISTONLY_FILE: content reading is disabled under the active stack.' }
    if ($tier -eq 'out') { $null = Register-OutOfStackRead -RelativePath $rel }
    $extLower = [IO.Path]::GetExtension($full).ToLowerInvariant()
    if ($extLower -notin @('.py', '.mel', '.php', '.js', '.ts', '.jsx', '.tsx', '.c', '.h', '.cpp', '.hpp', '.cc', '.cs')) { throw 'read_symbol supports .py, .mel and common brace languages. Use read_file for other formats.' }
    $map = Get-SourceSymbolMap -Path $full
    $symbols = @($map.Symbols)
    if ($symbols.Count -eq 0) { throw 'No def/class in this file; use read_file.' }
    if ($atLine -gt 0) { $hits = @($symbols | Where-Object { $_.Line -eq $atLine }) }
    elseif (-not [string]::IsNullOrWhiteSpace($name)) { $hits = @($symbols | Where-Object { $_.Qualified -eq $name -or $_.Name -eq $name }) }
    else { throw 'Provide name or line.' }
    if ($hits.Count -eq 0) { throw "SYMBOL_NOT_FOUND: $name $atLine. Call list_symbols for the exact map." }
    if ($hits.Count -gt 1) {
        $list = ($hits | ForEach-Object { "L{0} {1}" -f $_.Line, $_.Qualified }) -join '; '
        throw "AMBIGUOUS_SYMBOL: $($hits.Count) matches ($list). Repeat with line=<start line>."
    }
    $symbol = $hits[0]
    $blockCount = [Math]::Max(1, ($symbol.EndLine - $symbol.Line + 1))
    $read = Read-StreamLineRange -Path $full -StartLine $symbol.Line -LineCount $blockCount -MaxChars ($MaxToolOutputChars - 1500)
    if ($read.Lines.Count -gt 0) { $script:LastReadCoverage = Register-ReadCoverage -RelativePath $rel -StartLine $read.StartLine -Lines @($read.RawLines) }
    $rows = [System.Collections.Generic.List[string]]::new()
    $rows.Add("FILE: $rel")
    if ($read.Truncated) {
        $rows.Add(("SYMBOL: {0} LINES: {1}-{2} of block {1}-{3}; continue with read_file start_line={4}" -f $symbol.Qualified, $symbol.Line, $read.EndLine, $symbol.EndLine, ($read.EndLine + 1)))
    }
    else {
        $rows.Add(("SYMBOL: {0} LINES: {1}-{2} (complete block)" -f $symbol.Qualified, $symbol.Line, $symbol.EndLine))
    }
    if ($extLower -ne '.py') { $rows.Add('NOTE: approximate block bounds; verify with read_file if the block looks truncated.') }
    foreach ($line in $read.Lines) { $rows.Add($line) }
    if ($null -ne $script:LastReadCoverage -and [int]$script:LastReadCoverage.TotalLines -ge $ReadCoverageMinLines -and [double]$script:LastReadCoverage.FreshOverlapRatio -ge $ReadCoverageWarnRatio) {
        $coverageSeverity = if ([double]$script:LastReadCoverage.FreshOverlapRatio -ge $ReadCoverageCriticalRatio) { 'CRITICAL' } else { 'WARNING' }
        $rows.Add(('READ_COVERAGE_{0}: {1}% of this symbol block was already read unchanged ({2} repeated, {3} new, {4} changed lines). Do not reread neighboring windows without a specific verification reason. Inspect another symbol/dependency or run a diagnostic.' -f $coverageSeverity, $script:LastReadCoverage.OverlapPercent, $script:LastReadCoverage.RepeatedLines, $script:LastReadCoverage.NewLines, $script:LastReadCoverage.ChangedLines))
        if ([int]$script:LastReadCoverage.StaleLines -gt 0) {
            $rows.Add(('READ_COVERAGE_EXEMPT: {0} of {1} repeated line(s) were last read {2}+ round(s) ago and are exempt from this warning (fresh overlap {3}%).' -f [int]$script:LastReadCoverage.StaleLines, [int]$script:LastReadCoverage.RepeatedLines, $ReadCoverageRepeatWindowRounds, [double]$script:LastReadCoverage.FreshOverlapPercent))
        }
    }
    if ($extLower -eq '.py' -and $read.Lines.Count -gt 0) {
        Register-LibraryImportAnchors -RelativePath $rel -StartLine $read.StartLine -Lines @($read.RawLines)
    }
    return ($rows -join "`n")
}

# ============================ READ IMPORTS TOOL =============================
function Invoke-ReadImportsTool {
    param([object]$ArgsObject)
    $path = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $ArgsObject 'path' ''))
    $full = Resolve-ActivePath -Path $path -MustExist
    $rel = Get-ActiveRelativePath -FullPath $full
    if (Test-ExcludedRelativePath -RelativePath $rel) { throw ("EXCLUDED_BY_CONFIG: '{0}' exists on disk but is excluded from this run. Do not retry this path.`n{1}`nA missing build artifact may be visibility only: find sources by base name (intro.lib -> cpp/intro.cpp). Images: png/jpg/bmp/tga under tmp/ or the root screenshots/ folder are readable as images (IMAGE_READY); project images elsewhere are refused by design - raw bytes via PowerShell are NOT a visual observation and never justify visual claims (CAPTURE IS NOT PROOF)." -f $rel, (Get-FileMetadataText -Path $full)) }
    $ext = [IO.Path]::GetExtension($full).ToLowerInvariant()
    if ($ext -eq '.ma') {
        $rows = [System.Collections.Generic.List[string]]::new()
        $rows.Add("FILE: $rel")
        $rows.Add('SCENE_TEXT_FALLBACK: .ma read as non-authoritative raw text. Use only to confirm node names. Authoritative verification via Maya tools.')
        $rows.Add('NO_IMPORT_LINES: .ma scene script imports are not source dependencies.')
        return ($rows -join "`n")
    }
    if ($ext -eq '.mb' -or $ext -in $BinaryReadExts) {
        return ("BINARY_FILE: text reading is disabled for $ext.`n" + (Get-FileMetadataText -Path $full))
    }
    $rxImport = Get-CompiledRegex -Pattern '(?i)^\s*(?:import\s|from\s+[.\w]+\s+import\b|using\s|require(?:_once)?\b|include(?:_once)?\b|use\s+[.\w]|#include\b|source\s|load\s)'
    $rows = [System.Collections.Generic.List[string]]::new()
    $hits = [System.Collections.Generic.List[string]]::new()
    $reader = New-TextStreamReader -Path $full
    $lineNumber = 0
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $lineNumber++
            if ($rxImport.IsMatch($line)) {
                $out = $line.Trim()
                if ($out.Length -gt 200) { $out = $out.Substring(0, 200) + '...' }
                $hits.Add(("L{0}: {1}" -f $lineNumber, $out))
                if ($hits.Count -ge $ReadImportsMaxLines) { break }
            }
        }
    }
    finally { $reader.Dispose() }
    $rows.Add("FILE: $rel")
    if ($hits.Count -eq 0) {
        $rows.Add('NO_IMPORT_LINES: no import/include/require/source lines found. Definitions may be local; use list_symbols or read_file.')
    }
    else {
        $rows.Add(("IMPORT_LINES={0} (cap={1})" -f $hits.Count, $ReadImportsMaxLines))
        foreach ($hit in $hits) { $rows.Add($hit) }
        $rows.Add('NAVIGATION: definitions referenced by these imports may live in other files. Resolve them with list_files, search_files or list_symbols; never declare a symbol undefined while its imported module is unread.')
    }
    if ($ext -eq '.py' -and $hits.Count -gt 0) {
        $strippedHits = @($hits | ForEach-Object { ($_ -replace '^L\d+:\s*', '') })
        Register-LibraryImportAnchors -RelativePath $rel -StartLine 1 -Lines $strippedHits
    }
    return ($rows -join "`n")
}

# TEAMWORKAI-CHAT-RULES1: читает конфигурацию правил из chat_rules_config.json.
# Возвращает hashtable с ключами version, directories, или $null если файла нет.
# TEAMWORKAI-CHAT-RULES1: вычисляет путь к chat_rules_config.json лениво,
# когда $script:CanonicalRoot уже инициализирован (не на этапе загрузки скрипта).
function Get-TeamWorkAIRulesConfigPath {
    if (-not [string]::IsNullOrWhiteSpace($script:RulesConfigPath)) {
        return $script:RulesConfigPath
    }
    if ([string]::IsNullOrWhiteSpace($script:CanonicalRoot)) {
        return $null
    }
    # TWAI-RUNTIME-LAYOUT2: chat_rules_config.json живёт в chat\ (схема v2);
    # back-compat (один релиз): если в chat\ файла ещё нет - читаем legacy-место.
    $twaiChatStateDir = Get-TeamWorkAIChatStateRoot -WorkspaceRootPath ([string]$script:CanonicalRoot)
    $twaiRulesNewPath = Join-Path $twaiChatStateDir 'chat_rules_config.json'
    if (Test-Path -LiteralPath $twaiRulesNewPath -PathType Leaf) {
        $script:RulesConfigPath = $twaiRulesNewPath
        return $script:RulesConfigPath
    }
    $script:RulesConfigPath = Join-Path (Get-TeamWorkAIRuntimeRoot -WorkspaceRootPath ([string]$script:CanonicalRoot)) 'chat_rules_config.json'
    return $script:RulesConfigPath
}

function Read-TeamWorkAIRulesConfig {
    $configPath = Get-TeamWorkAIRulesConfigPath
    if ([string]::IsNullOrWhiteSpace($configPath)) { return $null }
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($configPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $data = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $data -or $null -eq $data.directories) { return $null }
        # Op. 11a плана: помним удалённые директории - их файлы невидимы модели.
        # TWAI-RULESCONFIG1 (фикс): присваивание нового свойства PSCustomObject
        # ($data.removedDirectories = @()) в PS 5.1 бросает исключение, catch
        # возвращал $null и конфиг считался отсутствующим - bootstrap и read_rules
        # игнорировали mode=disabled. Add-Member -Force создаёт/заменяет свойство
        # без исключения.
        if ($null -ne $data.PSObject.Properties['removedDirectories'] -and $null -ne $data.removedDirectories) {
            $normalizedRemoved = @($data.removedDirectories | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $data | Add-Member -NotePropertyName removedDirectories -NotePropertyValue $normalizedRemoved -Force
        }
        else {
            $data | Add-Member -NotePropertyName removedDirectories -NotePropertyValue @() -Force
        }
        return $data
    }
    catch {
        Write-Verbose ('[TEAMWORKAI] Не удалось прочитать конфиг правил, использую дефолты: {0}' -f $_.Exception.Message)
        return $null
    }
}

function Convert-TeamWorkAIRulesConfigPathToActive {
    # S1 плана PLAN-ACT-readiness-audit + поправка R9/C9: абсолютный путь из
    # chat_rules_config (хранится относительно CanonicalRoot) переводится в
    # эквивалент внутри изолированной песочницы (принцип Resolve-ActivePath
    # :1791-1798). В DEV CanonicalRoot == ActiveWorkspaceRoot -> тождество.
    # Путь вне корня исходника возвращается без изменений.
    param([string]$ConfigPath)
    if ([string]::IsNullOrWhiteSpace($ConfigPath)) { return $ConfigPath }
    try {
        if (-not [System.IO.Path]::IsPathRooted($ConfigPath)) { return $ConfigPath }
        $canonicalRoot = [string]$script:CanonicalRoot
        $activeRoot = [string]$script:ActiveWorkspaceRoot
        if ([string]::IsNullOrEmpty($canonicalRoot) -or [string]::IsNullOrEmpty($activeRoot)) { return $ConfigPath }
        if ([string]::Equals($canonicalRoot, $activeRoot, [StringComparison]::OrdinalIgnoreCase)) { return $ConfigPath }
        $canonNorm = ([System.IO.Path]::GetFullPath($canonicalRoot)).TrimEnd('\')
        $pathNorm = [System.IO.Path]::GetFullPath($ConfigPath)
        if ([string]::Equals($pathNorm, $canonNorm, [StringComparison]::OrdinalIgnoreCase)) { return $activeRoot }
        if (-not $pathNorm.StartsWith($canonNorm + '\', [StringComparison]::OrdinalIgnoreCase)) { return $ConfigPath }
        $activeRelative = $pathNorm.Substring($canonNorm.Length + 1)
        return ([System.IO.Path]::GetFullPath((Join-Path $activeRoot $activeRelative)))
    }
    catch { return $ConfigPath }
}

# Op. 11b плана: центральный вердикт видимости файла правил для модели.
# Возвращает 'visible' | 'disabled' | 'hidden'.
#  1) путь под removedDirectories -> hidden;
#  2) путь под .clinerules, при этом конфиг существует и .clinerules не в directories -> hidden;
#  3) файл listed со mode=disabled -> disabled;
#  4) иначе -> visible.
# Конфига (JSON) нет -> всегда 'visible' (прежний режим пресета).
function Get-TeamWorkAIRuleVerdict {
    param([string]$FullPath)
    if ([string]::IsNullOrWhiteSpace($FullPath)) { return 'visible' }
    $config = Read-TeamWorkAIRulesConfig
    if ($null -eq $config) { return 'visible' }
    try { $normFull = [System.IO.Path]::GetFullPath($FullPath) }
    catch { $normFull = $FullPath }
    # 1) удалённые директории (prefix-match с границей сегмента).
    foreach ($removedItem in @($config.removedDirectories)) {
        $removedText = [string]$removedItem
        if ([string]::IsNullOrWhiteSpace($removedText)) { continue }
        $removedActive = Convert-TeamWorkAIRulesConfigPathToActive -ConfigPath $removedText
        try { $normRemoved = ([System.IO.Path]::GetFullPath($removedActive)).TrimEnd('\') }
        catch { $normRemoved = $removedActive.TrimEnd('\') }
        if ([string]::IsNullOrEmpty($normRemoved)) { continue }
        if ([string]::Equals($normFull, $normRemoved, [StringComparison]::OrdinalIgnoreCase)) { return 'hidden' }
        if ($normFull.StartsWith($normRemoved + '\', [StringComparison]::OrdinalIgnoreCase)) { return 'hidden' }
    }
    # 2) .clinerules удалён из directories при существующем конфиге -> скрыто.
    try {
        $clinerulesFull = [System.IO.Path]::GetFullPath((Join-Path ([string]$script:ActiveWorkspaceRoot) '.clinerules')).TrimEnd('\')
        $clinerulesStillListed = $false
        foreach ($cfgDir in $config.directories) {
            $dirPath = [string]$cfgDir.path
            if ([string]::IsNullOrWhiteSpace($dirPath)) { continue }
            try {
                $dirPath = Convert-TeamWorkAIRulesConfigPathToActive -ConfigPath $dirPath
                if (-not [System.IO.Path]::IsPathRooted($dirPath)) { $dirPath = Join-Path ([string]$script:ActiveWorkspaceRoot) $dirPath }
                $normDir = ([System.IO.Path]::GetFullPath($dirPath)).TrimEnd('\')
            }
            catch { continue }
            if ([string]::Equals($normDir, $clinerulesFull, [StringComparison]::OrdinalIgnoreCase)) { $clinerulesStillListed = $true; break }
        }
        if (-not $clinerulesStillListed) {
            if ([string]::Equals($normFull, $clinerulesFull, [StringComparison]::OrdinalIgnoreCase)) { return 'hidden' }
            if ($normFull.StartsWith($clinerulesFull + '\', [StringComparison]::OrdinalIgnoreCase)) { return 'hidden' }
        }
    }
    catch { }
    # 3) listed-файл с режимом disabled -> disabled (чтение запрещено явно).
    foreach ($cfgDir in $config.directories) {
        $dirPath = [string]$cfgDir.path
        if ([string]::IsNullOrWhiteSpace($dirPath)) { continue }
        foreach ($cfgFile in @($cfgDir.files)) {
            $fileName = [string]$cfgFile.name
            if ([string]::IsNullOrWhiteSpace($fileName)) { continue }
            if (-not ([string]$cfgFile.mode -ieq 'disabled')) { continue }
            try {
                $dirPathActive = Convert-TeamWorkAIRulesConfigPathToActive -ConfigPath $dirPath
                if (-not [System.IO.Path]::IsPathRooted($dirPathActive)) { $dirPath2 = Join-Path ([string]$script:ActiveWorkspaceRoot) $dirPathActive }
                else { $dirPath2 = $dirPathActive }
                $candidate = [System.IO.Path]::GetFullPath((Join-Path $dirPath2 $fileName))
            }
            catch { continue }
            if ([string]::Equals($normFull, $candidate, [StringComparison]::OrdinalIgnoreCase)) {
                # TWAI-MAYAGATE1 (S4 плана): при задаче про Python/Maya сам файл
                # 30-maya-verification.md читается и при mode=disabled - на этой
                # машине mayapy единственный интерпретатор, поэтому Maya-правила
                # должны быть доступны через read_rules ровно тогда, когда
                # Get-SystemPrompt грузит Maya-группу (тот же детект задачи).
                # Скрытость (removedDirectories / удалённая директория) этот
                # оверрайд НЕ пробивает - только явный mode=disabled.
                if ($fileName -ieq '30-maya-verification.md' -and (Test-TeamWorkAITaskPythonMaya)) { return 'visible' }
                return 'disabled'
            }
        }
    }
    return 'visible'
}

# Op. 11d плана: печатать ли строку с путём правила в сценарных подсказках
# и бутстрап-reminder. $Relative - путь относительно активной рабочей области
# (например '.clinerules\10-whichisactually-and-dll.md'). При отсутствии
# конфигурации или ошибке резолва возвращает $true (прежнее поведение пресета).
function Test-TeamWorkAIRuleHintVisible {
    param([string]$Relative)
    if ([string]::IsNullOrWhiteSpace($Relative)) { return $true }
    try {
        $full = Resolve-ActivePath -Path $Relative
    }
    catch {
        try { $full = [System.IO.Path]::GetFullPath((Join-Path ([string]$script:ActiveWorkspaceRoot) $Relative)) }
        catch { return $true }
    }
    # Existence filter: a hint must never point at a file that is absent on disk
    # (rules-free or partial .clinerules; config=null makes every verdict visible).
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $false }
    return ((Get-TeamWorkAIRuleVerdict -FullPath $full) -eq 'visible')
}

# TWAI-RULESCONFIG2: включён ли файл правил по ИМИ (без резолва путей).
# Конфига нет -> $true (legacy-поведение пресета). Файл не listed -> $true
# (невидимость даёт только явный mode=disabled или removedDirectories).
# mode=disabled -> $false; forced/dynamic -> $true.
function Test-TeamWorkAIRulesFileEnabled {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $true }
    $config = Read-TeamWorkAIRulesConfig
    if ($null -eq $config) { return $true }
    foreach ($cfgDir in $config.directories) {
        foreach ($cfgFile in @($cfgDir.files)) {
            if ([string]$cfgFile.name -ieq $Name) {
                return (-not ([string]$cfgFile.mode -ieq 'disabled'))
            }
        }
    }
    return $true
}

# TWAI-RULESCONFIG2: есть ли хоть один включённый (forced/dynamic) файл правил.
# Конфига нет -> $true (legacy: полный системный промпт). Конфиг есть и ВСЕ
# файлы disabled (или список пуст) -> $false: системный промпт сворачивается
# до минимальной базы, bootstrap не инлайнится.
function Test-TeamWorkAIRulesAnyEnabled {
    $config = Read-TeamWorkAIRulesConfig
    if ($null -eq $config) { return $true }
    foreach ($cfgDir in $config.directories) {
        foreach ($cfgFile in @($cfgDir.files)) {
            if (-not ([string]$cfgFile.mode -ieq 'disabled')) { return $true }
        }
    }
    return $false
}

# TWAI-MAYAGATE1: задача про Python/Maya? На этой машине НЕТ системного Python
# (python.exe/py отсутствуют) - единственный интерпретатор mayapy встроен в
# Maya, поэтому Python-вопрос требует Maya-правил так же, как вопрос про Maya.
# Эвристика по ключевым словам текста задачи (прецедент: scenario-детект в
# Get-BootstrapContext). Пустая задача -> $false.
function Test-TeamWorkAITaskPythonMaya {
    $taskText = [string]$script:EffectiveTaskText
    if ([string]::IsNullOrWhiteSpace($taskText)) { return $false }
    return ($taskText -match '(?i)python|питон|пайтон|\.py|mayapy|\bmaya\b|майя|\bmel\b|openmaya|pymel')
}

# TEAMWORKAI-CHAT-RULES1: возвращает список файлов правил, которые должны загружаться принудительно (forced).
# Каждый элемент: @{ path = <полный путь>; name = <имя файла>; dir = <имя директории> }
function Get-TeamWorkAIRulesForced {
    $config = Read-TeamWorkAIRulesConfig
    if ($null -eq $config) { return @() }
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($dir in $config.directories) {
        $dirPath = [string]$dir.path
        $dirName = [string]$dir.name
        $files = @($dir.files)
        foreach ($f in $files) {
            if ([string]$f.mode -ieq 'forced') {
                $full = Join-Path $dirPath $f.name
                $result.Add([pscustomobject]@{ path = $full; name = [string]$f.name; dir = $dirName })
            }
        }
    }
    return @($result)
}



function Invoke-ReadRulesTool {
    param([object]$ArgsObject)
    $doc = ([string](Get-ToolArgValue $ArgsObject 'doc' 'index')).ToLowerInvariant()
    $section = [string](Get-ToolArgValue $ArgsObject 'section' '')
    $map = @{
        'index' = (Join-Path $RulesDir 'INDEX.md')
        'boundary' = (Join-Path $RulesDir '00-workspace-boundary.md')
        'coding' = (Join-Path $RulesDir '02-coding-rules.md')
        'agent' = (Join-Path $RulesDir '03-agent-rules.md')
        'memory' = (Join-Path $RulesDir '01-memory-bank-protocol.md')
        'profile' = (Get-ProfileProtocolPath)
    }
    if (-not $map.ContainsKey($doc)) { throw "Unknown doc: '$doc'. Allowed doc names are exactly: index, boundary, coding, agent, memory, profile (without the .md extension and without path). First call read_rules with {`"doc`":`"index`"} (no section) to get the heading map, then call with the exact doc and section from that map." }
    $relative = [string]$map[$doc]
    if ([string]::IsNullOrWhiteSpace($relative)) { throw 'No profile protocol for this run.' }
    $full = Resolve-ActivePath -Path $relative -MustExist

    # Op. 11c плана: вердикт конфигурации - скрытые/отключённые правила
    # отвечают generic not-found (как несуществующий файл), без раскрытия причины.
    if ((Get-TeamWorkAIRuleVerdict -FullPath $full) -ne 'visible') {
        throw "Путь не существует: $relative"
    }

    $reader = New-TextStreamReader -Path $full
    $rows = [System.Collections.Generic.List[string]]::new()
    $lineNumber = 0
    $startLine = 0
    $sectionLevel = 0
    $collecting = $false
    $used = 0
    $charLimit = $MaxToolOutputChars - 1200
    $sectionPattern = if (-not [string]::IsNullOrWhiteSpace($section)) { '^[ \t]{0,3}(#{1,3})[ \t]+' + [regex]::Escape($section) + '(?:[\.\s:\)]|$)' } else { $null }
    try {
        if ([string]::IsNullOrWhiteSpace($section)) {
            $rows.Add("DOC: $relative (headings only; pass section to read one body)")
            while ($null -ne ($line = $reader.ReadLine())) {
                $lineNumber++
                if ($line -match '^[ \t]{0,3}#{1,3}[ \t]+') {
                    $row = ('{0,5}: {1}' -f $lineNumber, $line.Trim())
                    if (($used + $row.Length + 1) -gt $charLimit) { $rows.Add(("HEADINGS_TRUNCATED at line {0}; narrow the document or use a section." -f $lineNumber)); break }
                    $rows.Add($row); $used += $row.Length + 1
                }
            }
            return ($rows -join "`n")
        }
        while ($null -ne ($line = $reader.ReadLine())) {
            $lineNumber++
            if (-not $collecting) {
                if ($line -match $sectionPattern) {
                    $collecting = $true
                    $startLine = $lineNumber
                    $sectionLevel = $Matches[1].Length
                    $rows.Add("DOC: $relative SECTION: $section LINES: $startLine-?")
                }
                continue
            }
            if ($line -match '^[ \t]{0,3}(#{1,3})[ \t]+' -and $Matches[1].Length -le $sectionLevel) { break }
            if (($used + $line.Length + 1) -gt $charLimit) {
                $rows.Add(("SECTION_TRUNCATED at line {0}; continue with read_file path={1} start_line={2}." -f $lineNumber, $relative, $lineNumber))
                break
            }
            $rows.Add($line); $used += $line.Length + 1
        }
    }
    finally { $reader.Dispose() }
    if (-not $collecting) { throw "SECTION_NOT_FOUND: '$section' in $relative. The section heading was not found in this document. Call read_rules with the same doc and WITHOUT section to receive the exact heading map, then repeat the call copying a heading from that map verbatim." }
    $rows[0] = ("DOC: {0} SECTION: {1} START_LINE: {2}" -f $relative, $section, $startLine)
    return ($rows -join "`n")
}

function Invoke-SearchFilesTool {
    <#
    .SYNOPSIS
        Инструмент search_files: ищет файлы и совпадения в каталоге воркспейса.
    .DESCRIPTION
        Принимает запрос, маску файла и путь; результат включает совпадения и подсказки.
    #>
    param([object]$ArgsObject)
    $query = [string](Get-ToolArgValue $ArgsObject 'query' '')
    if ([string]::IsNullOrWhiteSpace($query)) { throw 'Search query is empty.' }
    $path = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $ArgsObject 'path' '.'))
    if ([string]::IsNullOrWhiteSpace($path)) { $path = '.' }
    $pattern = [string](Get-ToolArgValue $ArgsObject 'file_pattern' '*')
    $regexMode = [bool](Get-ToolArgValue $ArgsObject 'regex' $false)
    $caseSensitive = [bool](Get-ToolArgValue $ArgsObject 'case_sensitive' $false)
    $contextLines = [Math]::Max(0, [Math]::Min(2, [int](Get-ToolArgValue $ArgsObject 'context_lines' 0)))
    $functionContext = [bool](Get-ToolArgValue $ArgsObject 'function_context' $false)
    $limit = [Math]::Max(1, [Math]::Min($MaxSearchResults, [int](Get-ToolArgValue $ArgsObject 'max_results' 30)))
    $full = Resolve-ActivePath -Path $path -AllowRoot -MustExist
    $rootItem = Get-Item -LiteralPath $full -Force
    if (-not $rootItem.PSIsContainer -and (Test-ExcludedRelativePath -RelativePath (Get-ActiveRelativePath $full))) {
        throw 'EXCLUDED_BY_CONFIG: file path is excluded from this run.'
    }
    $matchesOut = [System.Collections.Generic.List[string]]::new()
    $outOfStackScanned = 0
    $excludedSkipped = 0
    $skipped = [System.Collections.Generic.List[string]]::new()
    $comparison = if ($caseSensitive) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    $regex = $null
    if ($regexMode) {
        # Compiled намеренно не используется - шаблон приходит от
        # модели, создание regex не должно компилировать произвольный шаблон;
        # таймаут 500 мс задан для операций сопоставления.
        $options = if ($caseSensitive) { [Text.RegularExpressions.RegexOptions]::None } else { [Text.RegularExpressions.RegexOptions]::IgnoreCase }
        try { $regex = [Text.RegularExpressions.Regex]::new($query, $options, [TimeSpan]::FromMilliseconds(500)) }
        catch { throw ('Invalid regular expression: {0}' -f $_.Exception.Message) }
    }
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $singleFile = $null
    if ($rootItem.PSIsContainer) { $stack.Push($full) } else { $singleFile = $rootItem }
    $visitedFiles = 0
    $truncatedScan = $false
    $maxChars = $MaxToolOutputChars - 2500
    $usedChars = 0
    # Cache per-file symbol maps for function_context annotation.
    $fcSymbolCache = @{}
    function Get-FcFunction {
        param([string]$FullPath, [int]$AtLine)
        $map = $null
        if ($fcSymbolCache.ContainsKey($FullPath)) { $map = $fcSymbolCache[$FullPath] }
        else {
            try { $map = Get-SourceSymbolMap -Path $FullPath } catch { $map = $null }
            $fcSymbolCache[$FullPath] = $map
        }
        if ($null -eq $map) { return $null }
        foreach ($sym in @($map.Symbols)) {
            if ($AtLine -ge [int]$sym.Line -and $AtLine -le [int]$sym.EndLine) { return $sym }
        }
        return $null
    }
    while (($stack.Count -gt 0 -or $null -ne $singleFile) -and $matchesOut.Count -lt $limit -and -not $truncatedScan) {
        if ($null -ne $singleFile) { $entries = @($singleFile); $singleFile = $null }
        else {
            $current = $stack.Pop()
            try { $entries = @(Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop | Sort-Object -Property Name) }
            catch { $skipped.Add(('DIRECTORY {0}: {1}' -f (Get-ActiveRelativePath $current), $_.Exception.Message)); continue }
        }
        foreach ($entry in $entries) {
            $rel = Get-ActiveRelativePath -FullPath $entry.FullName
            if (Test-ExcludedRelativePath -RelativePath $rel -IsDirectory:$entry.PSIsContainer) { $excludedSkipped++; continue }
            if (Test-GeneratedRelativePath -RelativePath $rel) { continue }
            # Op. 11c плана: скрытые/отключённые правила не читаются поиском (тихая фильтрация).
            if ((Get-TeamWorkAIRuleVerdict -FullPath $entry.FullName) -ne 'visible') { continue }
            if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($entry.PSIsContainer) { $stack.Push($entry.FullName); continue }
            if ($entry.Name -notlike $pattern) { continue }
            $visitedFiles++
            if ($visitedFiles -gt $MaxSearchFiles) { $truncatedScan = $true; break }
            if ($entry.Length -gt 2000000) { $skipped.Add("$rel (over 2 MB)"); continue }
            $ext = $entry.Extension.ToLowerInvariant()
            if ($ext -eq '.mb' -or $ext -in $BinaryReadExts) { continue }
            $tier = Get-StackTier -FullPath $entry.FullName
            if ($tier -ne 'stack') { $outOfStackScanned++; continue }
            $reader = $null
            try {
                $reader = New-TextStreamReader -Path $entry.FullName
                $lineNumber = 0
                $preBuffer = New-Object System.Collections.Generic.List[object]
                while ($null -ne ($line = $reader.ReadLine())) {
                    $lineNumber++
                    $found = $false
                    if ($regexMode) {
                        try { $found = $regex.IsMatch($line) }
                        catch [Text.RegularExpressions.RegexMatchTimeoutException] { throw "Regex timeout at $rel line $lineNumber; simplify expression or narrow path." }
                    }
                    else { $found = ($line.IndexOf($query, $comparison) -ge 0) }
                    if ($found) {
                        foreach ($buffered in $preBuffer) {
                            $outPre = ('{0}:{1}: {2}' -f $rel, $buffered.Line, $buffered.Text)
                            if (($usedChars + $outPre.Length + 1) -gt $maxChars) { $truncatedScan = $true; break }
                            $matchesOut.Add($outPre); $usedChars += $outPre.Length + 1
                        }
                        $preBuffer.Clear()
                        $outText = $line
                        if ($outText.Length -gt 240) { $outText = $outText.Substring(0, 240) + '...' }
                        $outLine = ('{0}:{1}: {2}' -f $rel, $lineNumber, $outText)
                        if ($functionContext) {
                            $fcSym = Get-FcFunction -FullPath $entry.FullName -AtLine $lineNumber
                            if ($null -ne $fcSym) {
                                $outLine = ("{0}  FUNCTION: {1} [L{2}-{3}]" -f $outLine, $fcSym.Qualified, $fcSym.Line, $fcSym.EndLine)
                            } else {
                                $outLine = ('{0}  FUNCTION: NONE_FOUND (top-level or undetected)' -f $outLine)
                            }
                        }
                        if (($usedChars + $outLine.Length + 1) -gt $maxChars) { $truncatedScan = $true; break }
                        $matchesOut.Add($outLine); $usedChars += $outLine.Length + 1
                        if ($matchesOut.Count -ge $limit) { break }
                        $ahead = $contextLines
                        while ($ahead -gt 0) {
                            $aheadLine = $reader.ReadLine()
                            if ($null -eq $aheadLine) { break }
                            $lineNumber++
                            $aheadText = $aheadLine
                            if ($aheadText.Length -gt 240) { $aheadText = $aheadText.Substring(0, 240) + '...' }
                            $outAhead = ('{0}:{1}: {2}' -f $rel, $lineNumber, $aheadText)
                            if (($usedChars + $outAhead.Length + 1) -gt $maxChars) { $truncatedScan = $true; break }
                            $matchesOut.Add($outAhead); $usedChars += $outAhead.Length + 1
                            $ahead--
                        }
                    }
                    elseif ($contextLines -gt 0) {
                        $preText = $line
                        if ($preText.Length -gt 240) { $preText = $preText.Substring(0, 240) + '...' }
                        $preBuffer.Add([pscustomobject]@{ Line = $lineNumber; Text = $preText })
                        while ($preBuffer.Count -gt $contextLines) { $preBuffer.RemoveAt(0) }
                    }
                }
            }
            catch [Text.RegularExpressions.RegexMatchTimeoutException] { throw }
            catch { $skipped.Add("$rel (read failed: $($_.Exception.Message))") }
            finally { if ($reader) { $reader.Dispose() } }
            if ($matchesOut.Count -ge $limit -or $truncatedScan) { break }
        }
    }
    if ($matchesOut.Count -eq 0) {
        $matchesOut.Add(("NO_MATCHES: '{0}' was not found in any readable file matching '{1}' under '{2}'. This is a definitive result for exactly this (path, pattern, query) triple; repeating the identical search cannot add evidence. Change the path or pattern, change the query, inspect the known target file with list_symbols/read_symbol, or conclude from what is already verified." -f $query, $pattern, $path))
    }
    if ($truncatedScan) { $matchesOut.Add(("SEARCH_LIMIT_REACHED: scanned at most {0} matching files or reached the output limit; narrow path/pattern." -f $MaxSearchFiles)) }
    if ($skipped.Count -gt 0) {
        $matchesOut.Add(('SKIPPED_ITEMS={0}' -f $skipped.Count))
        foreach ($entry in ($skipped | Select-Object -First 12)) { $matchesOut.Add('SKIPPED: ' + $entry) }
        if ($skipped.Count -gt 12) { $matchesOut.Add(('SKIPPED_LIST_TRUNCATED: {0} additional items omitted.' -f ($skipped.Count - 12))) }
    }
    if ($null -ne $script:StackPresetInfo) {
        $matchesOut.Add(('SCAN_SCOPE: STACK={0}; extensions: {1}' -f $script:StackPreset, (($script:StackPresetInfo.SearchRead | Sort-Object) -join ' ')))
        if ($outOfStackScanned -gt 0) {
            $matchesOut.Add(('NOT_SCANNED: {0} files outside the stack were skipped; read_file with an explicit known path still works.' -f $outOfStackScanned))
        }
    }
    if ($excludedSkipped -gt 0) {
        $matchesOut.Add(('NOT_SCANNED_EXCLUDED: {0} items hidden by EXCLUDED_BY_CONFIG (for example node_modules/ or *.pdb); they may still exist on disk.' -f $excludedSkipped))
    }
    return ($matchesOut -join "`n")
}

function Restore-FileBytes {
    param([string]$Path, [byte[]]$Bytes)
    [IO.File]::WriteAllBytes($Path, $Bytes)
    $freshBytes = [IO.File]::ReadAllBytes($Path)
    if ($freshBytes.Length -ne $Bytes.Length) { throw "ROLLBACK_VERIFY_FAILED: restored file size differs: $Path" }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $expectedHash = ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant()
        $actualHash = (Get-FileHashSafe -Path $Path)
    }
    finally { $sha.Dispose() }
    if ($expectedHash -ne $actualHash) { throw "ROLLBACK_VERIFY_FAILED: restored file hash differs: $Path" }
}

function Ensure-Backup {
    param([string]$FullPath)
    if (-not $script:ActiveBackupRoot) { return }
    $rel = Get-ActiveRelativePath -FullPath $FullPath
    $backup = Join-Path $script:ActiveBackupRoot $rel
    if (-not (Test-Path -LiteralPath $backup -PathType Leaf)) {
        Ensure-Directory -Path (Split-Path -Parent $backup)
        Copy-Item -LiteralPath $FullPath -Destination $backup -Force
    }
}

function Write-BytesAtomic {
    param([string]$Path, [byte[]]$Bytes)
    Ensure-Directory -Path (Split-Path -Parent $Path)
    Ensure-Directory -Path $script:ActiveWorkspaceTempDir
    $temp = Join-Path $script:ActiveWorkspaceTempDir ('write_' + [Guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllBytes($temp, $Bytes)
    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            try { [IO.File]::Replace($temp, $Path, $null) }
            catch {
                # Причина перехода на неатомарный fallback
                # фиксируется в телеметрии (Write-ActivityEvent self-guard).
                $fallbackReason = $_.Exception.Message
                Move-Item -LiteralPath $temp -Destination $Path -Force
                Write-ActivityEvent -Actor system -Kind atomic_write_fallback -Message ('Atomic write fallback (Move-Item -Force) used for {0}: {1}' -f $Path, $fallbackReason) -Quiet
            }
        }
        else { [IO.File]::Move($temp, $Path) }
    }
    finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue } }
}

function Invoke-WriteFileTool {
    <#
    .SYNOPSIS
        Инструмент write_file: записывает или создаёт файл в воркспейсе.
    .DESCRIPTION
        Контролирует лимит записи, кодировку и режим авто-инкремента имени при конфликте.
    #>
    param([object]$ArgsObject)
    $path = [string](Get-ToolArgValue $ArgsObject 'path' '')
    $path = Sanitize-LLMPath -Path $path
    $content = [string](Get-ToolArgValue $ArgsObject 'content' '')
    $overwrite = [bool](Get-ToolArgValue $ArgsObject 'overwrite' $false)
    $encodingName = [string](Get-ToolArgValue $ArgsObject 'encoding' 'preserve')
        if ($content.Length -gt $MaxWriteChars) { throw "Превышен лимит записи $MaxWriteChars символов." }
    $full = Resolve-ActivePath -Path $path -AllowRoot
    Assert-WorkspaceMutationAllowed -FullPath $full -Operation 'write_file'
    $ext = [IO.Path]::GetExtension($full).ToLowerInvariant()
    if ($ext -in @('.mb', '.ma', '.bm')) { throw "Нельзя редактировать файлы $ext; используйте Maya API для модификации сцен." }
    if ($ext -in @('.dll', '.mll', '.exe', '.pyd', '.so', '.dylib', '.obj', '.lib', '.pdb', '.pyc', '.pyo')) { throw "Нельзя записывать бинарный файл $ext через write_file; единственный легальный способ получить бинарник - компиляция (MSVC cl /LD) с выходом в tmp/." }
    if (Test-Path -LiteralPath $full -PathType Container) { throw 'Нельзя записать файл поверх директории.' }
    Ensure-Directory -Path (Split-Path -Parent $full)
    $exists = Test-Path -LiteralPath $full -PathType Leaf
    $originalInfo = $null
    $requestedPath = $full
    if ($exists) {
        # v2.7.10 no-op write guard: a write whose content is identical to the
        # existing file changes nothing. Block it (and the auto-increment copy
        # it would otherwise create) and tell the model explicitly.
        try {
            $__noopExisting = Read-TextFileRaw -Path $full
            $__noopIncoming = $content.Replace("`r`n", "`n").Replace("`r", "`n")
            $__noopCurrent = ([string]$__noopExisting.Text).Replace("`r`n", "`n").Replace("`r", "`n")
            if ($__noopIncoming -eq $__noopCurrent) {
                return ('TOOL_REJECTED: WRITE_NOOP_BLOCKED: file "{0}" already contains exactly this content. No bytes were written and the file was not modified. If you meant to change the file, write the differing content or use edit_file with the exact old_text.' -f (Get-ActiveRelativePath -FullPath $full))
            }
        } catch { }
    }

    if ($exists -and -not $overwrite) {
        # Авто-инкремент: если файл существует, ищем новое имя
        $directory = Split-Path -Parent $full
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($full)
        $extension = [System.IO.Path]::GetExtension($full)
        $counter = 1
        # Максимум попыток подобрать свободное имя (file_1, file_2, ...); защита от бесконечного цикла.
        $autoNameMaxAttempts = 999
        while ($exists -and $counter -le $autoNameMaxAttempts) {
            $newFileName = "{0}_{1}{2}" -f $baseName, $counter, $extension
            $newFull = Join-Path $directory $newFileName
            if (-not (Test-Path -LiteralPath $newFull -PathType Leaf)) {
                $full = $newFull
                $exists = $false
                break
            }
            $counter++
        }
        if ($exists) { throw ('AUTO_INCREMENT_LIMIT: не удалось найти новое имя файла после ' + $autoNameMaxAttempts + ' попыток.') }
    }
    elseif ($exists -and $overwrite) {
        Ensure-Backup -FullPath $full
        $originalInfo = Read-TextFileRaw -Path $full
    }
    if ($ext -in @('.bat', '.cmd') -and $content -match '[^\x00-\x7F]') { throw '.bat/.cmd files must be ASCII-only.' }
    if ($encodingName -eq 'ascii' -and $content -match '[^\x00-\x7F]') { throw 'ASCII encoding was requested but content contains non-ASCII characters.' }
    $normalized = $content.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($ext -eq '.ps1') {
        $encoding = [Text.UTF8Encoding]::new($false)
        $bom = $true
        $eol = if ($exists) { $originalInfo.Eol } else { "`r`n" }
        $contentToWrite = $normalized.Replace("`n", $eol)
    }
    elseif ($ext -in @('.bat', '.cmd')) {
        $encoding = [Text.Encoding]::ASCII
        $bom = $false
        $eol = if ($exists) { $originalInfo.Eol } else { "`r`n" }
        $contentToWrite = $normalized.Replace("`n", $eol)
    }
    elseif ($exists -and $encodingName -eq 'preserve') {
        $encoding = $originalInfo.Encoding
        $bom = $originalInfo.Bom
        $eol = $originalInfo.Eol
        $contentToWrite = $normalized.Replace("`n", $eol)
    }
    else {
        switch ($encodingName.ToLowerInvariant()) {
            'utf8_bom' { $encoding = [Text.UTF8Encoding]::new($false); $bom = $true }
            'ascii' { $encoding = [Text.Encoding]::ASCII; $bom = $false }
            default { $encoding = [Text.UTF8Encoding]::new($false); $bom = $false }
        }
        $eol = "`n"
        $contentToWrite = $normalized
    }
    if ($ext -eq '.ps1' -and -not $bom) { throw '.ps1 files must be written as UTF-8 with BOM.' }
    if ($ext -in @('.bat', '.cmd') -and $contentToWrite -match '[^\x00-\x7F]') { throw '.bat/.cmd files must be ASCII-only.' }
    $bytes = $encoding.GetBytes($contentToWrite)
    if ($bom) {
        if ($ext -eq '.ps1' -or $encodingName -eq 'utf8_bom' -or ($exists -and $originalInfo.EncodingName -eq 'UTF-8 BOM')) {
            $preamble = [byte[]](0xEF, 0xBB, 0xBF)
        }
        elseif ($exists -and $encodingName -eq 'preserve') {
            $preamble = $originalInfo.Encoding.GetPreamble()
        }
        else {
            $preamble = $encoding.GetPreamble()
        }
        $combined = New-Object byte[] ($preamble.Length + $bytes.Length)
        [Array]::Copy($preamble, 0, $combined, 0, $preamble.Length)
        [Array]::Copy($bytes, 0, $combined, $preamble.Length, $bytes.Length)
        $bytes = $combined
    }
    try {
        Write-BytesAtomic -Path $full -Bytes $bytes
    }
    catch {
        if ($exists -and $null -ne $originalInfo) { Restore-FileBytes -Path $full -Bytes $originalInfo.Bytes }
        throw
    }
    try {
        $fresh = Read-TextFileRaw -Path $full
    }
    catch {
        $verifyError = $_.Exception.Message
        if ($exists -and $null -ne $originalInfo) { Restore-FileBytes -Path $full -Bytes $originalInfo.Bytes }
        elseif (Test-Path -LiteralPath $full -PathType Leaf) { Remove-Item -LiteralPath $full -Force }
        throw "POST_WRITE_READ_FAILED: $verifyError"
    }
    if ($fresh.Text -ne $contentToWrite -or $fresh.Bom -ne $bom) {
        if ($exists -and $null -ne $originalInfo) { Restore-FileBytes -Path $full -Bytes $originalInfo.Bytes }
        elseif (Test-Path -LiteralPath $full -PathType Leaf) { Remove-Item -LiteralPath $full -Force }
        throw 'POST_WRITE_VERIFY_FAILED: target restored or unverified new file removed.'
    }
    $autoRenamed = (-not [string]::Equals($requestedPath, $full, [StringComparison]::OrdinalIgnoreCase))
    $renameHeader = if ($autoRenamed) { ("AUTO_RENAMED={0} -> {1}`nAUTHORITATIVE_PATH={1}`n" -f (Get-ActiveRelativePath -FullPath $requestedPath), (Get-ActiveRelativePath -FullPath $full)) } else { '' }
    return ("{5}SAVED AND VERIFIED: {0}; encoding={1}; BOM={2}; EOL={3}`n{4}" -f (Get-ActiveRelativePath $full), $fresh.EncodingName, $fresh.Bom, [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($fresh.Eol)), (Get-FileMetadataText $full), $renameHeader)
}

function Invoke-EditFileTool {
    <#
    .SYNOPSIS
        Инструмент edit_file: точечная замена текста в существующем файле.
    .DESCRIPTION
        Поддерживает replace_all; перед записью создаётся резервная копия файла.
    #>
    param([object]$ArgsObject)
    $path = [string](Get-ToolArgValue $ArgsObject 'path' '')
    $path = Sanitize-LLMPath -Path $path
    $oldText = [string](Get-ToolArgValue $ArgsObject 'old_text' '')
    $newText = [string](Get-ToolArgValue $ArgsObject 'new_text' '')
    $replaceAll = [bool](Get-ToolArgValue $ArgsObject 'replace_all' $false)
    if ([string]::IsNullOrEmpty($oldText)) { throw 'old_text не может быть пустым.' }
    $full = Resolve-ActivePath -Path $path -MustExist
    Assert-WorkspaceMutationAllowed -FullPath $full -Operation 'edit_file'
    $ext = [IO.Path]::GetExtension($full).ToLowerInvariant()
    if ($ext -in @('.mb', '.ma', '.bm')) { throw "Нельзя править $ext через edit_file; используйте Maya API для модификации сцен." }
    if ($ext -in @('.dll', '.mll', '.exe', '.pyd', '.so', '.dylib', '.obj', '.lib', '.pdb', '.pyc', '.pyo')) { throw "Нельзя править бинарный файл $ext через edit_file; бинарник получают только компиляцией (MSVC cl /LD), выход в tmp/." }
    $fileInfo = Read-TextFileRaw -Path $full
    if ($ext -eq '.ps1' -and ($fileInfo.EncodingName -ne 'UTF-8 BOM' -or -not $fileInfo.Bom)) {
        throw 'ENCODING_CONVENTION: .ps1 must be UTF-8 with BOM. Rewrite the complete file through write_file before a narrow edit.'
    }
    $oldNorm = $oldText.Replace("`r`n", "`n").Replace("`r", "`n")
    $newNorm = $newText.Replace("`r`n", "`n").Replace("`r", "`n")
    $normalized = $fileInfo.Text.Replace("`r`n", "`n").Replace("`r", "`n")
    $count = 0
    $offset = 0
    while ($true) {
        $idx = $normalized.IndexOf($oldNorm, $offset, [StringComparison]::Ordinal)
        if ($idx -lt 0) { break }
        $count++
        $offset = $idx + $oldNorm.Length
        if (-not $replaceAll -and $count -ge 2) { break }
    }
    if ($count -eq 0) { throw 'TEXT_MISMATCH: old_text was not found exactly in the current file.' }
    if (-not $replaceAll -and $count -ne 1) { throw "CONFLICT: old_text occurs more than once ($count). Narrow the anchor." }
    Ensure-Backup -FullPath $full
    if ($replaceAll) {
        $updated = $normalized.Replace($oldNorm, $newNorm)
    }
    else {
        $idx = $normalized.IndexOf($oldNorm, [StringComparison]::Ordinal)
        $updated = $normalized.Substring(0, $idx) + $newNorm + $normalized.Substring($idx + $oldNorm.Length)
    }
    $updated = $updated.Replace("`n", $fileInfo.Eol)
    $bytes = $fileInfo.Encoding.GetBytes($updated)
    if ($fileInfo.Bom) {
        $preamble = if ($fileInfo.EncodingName -eq 'UTF-8 BOM') { [byte[]](0xEF, 0xBB, 0xBF) } else { $fileInfo.Encoding.GetPreamble() }
        $combined = New-Object byte[] ($preamble.Length + $bytes.Length)
        [Array]::Copy($preamble, 0, $combined, 0, $preamble.Length)
        [Array]::Copy($bytes, 0, $combined, $preamble.Length, $bytes.Length)
        $bytes = $combined
    }
    try {
        Write-BytesAtomic -Path $full -Bytes $bytes
    }
    catch {
        Restore-FileBytes -Path $full -Bytes $fileInfo.Bytes
        throw
    }
    try {
        $fresh = Read-TextFileRaw -Path $full
    }
    catch {
        $verifyError = $_.Exception.Message
        Restore-FileBytes -Path $full -Bytes $fileInfo.Bytes
        throw "POST_EDIT_READ_FAILED: $verifyError"
    }
    $freshNorm = $fresh.Text.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($freshNorm -ne $updated.Replace($fileInfo.Eol, "`n")) {
        Restore-FileBytes -Path $full -Bytes $fileInfo.Bytes
        throw 'POST_WRITE_VERIFY_FAILED: file restored to exact pre-edit state.'
    }
    return ("EDITED AND VERIFIED: {0}; replacements={1}; encoding={2}; BOM={3}" -f (Get-ActiveRelativePath $full), $count, $fileInfo.EncodingName, $fileInfo.Bom)
}

function Invoke-DeleteFileTool {
    param([object]$ArgsObject)
    $path = Sanitize-LLMPath -Path ([string](Get-ToolArgValue $ArgsObject 'path' ''))
    if ([string]::IsNullOrWhiteSpace($path)) { throw 'DELETE_PATH_EMPTY' }
    $full = Resolve-ActivePath -Path $path -MustExist
    Assert-WorkspaceMutationAllowed -FullPath $full -Operation 'delete_file'
    $item = Get-Item -LiteralPath $full -Force
    if ($item.PSIsContainer) { throw 'DELETE_DIRECTORY_DENIED: delete_file accepts files only; use a deliberate PowerShell operation for directory cleanup.' }
    Ensure-Backup -FullPath $full
    Remove-Item -LiteralPath $full -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $full) { throw 'DELETE_VERIFY_FAILED: target still exists.' }
    return ('DELETED AND VERIFIED: ' + (Get-ActiveRelativePath $full))
}

# =================== MAYA / PYTHON REQUIREMENT MARKERS ======================
# Strong markers: the task asks to EXECUTE Python. Always trigger.
$PythonExecStrongMarkers = @(
    '(?i)\bmayapy\b'
    '(?i)\bmayabatch\b'
    '(?i)\bpython3?\.exe\b'
    '(?i)\bpy\.exe\b'
    '(?i)\bpip3?\s+(install|uninstall|run)\b'
    '(?i)\brun[-_ ]?python\b'
    '(?i)\bexecute[-_ ]?python\b'
    '(?i)(запуск|выполни|выполнить|запустить|проверить|протестируй|исполнить|запускай|выполнения|выполни)[^\r\n]{0,80}\b(python|скрипт|программа|python-скрипт|py-скрипт)'
    '(?i)\b(python|скрипт|программа)[^\r\n]{0,80}(запуск|выполни|выполнить|запустить|проверить|протестируй)'
    '(?i)\b(python|скрипт)[^\r\n]{0,40}выполни[^\r\n]{0,40}(проверку|код|тест|тестирование|проверку)'
)

# Weak markers: code fragments. Trigger only when no review verbs are present.
$PythonExecWeakMarkers = @(
    '^\s*import\s+[A-Za-z_]'
    '^\s*from\s+[A-Za-z_.]+\s+import\b'
    '\bdef\s+[A-Za-z_]\w*\s*\('
    '\bprint\s*\('
    '__name__\s*==\s*[''"]__main__[''"]'
)

# Review markers: reading/explaining without execution. Suppress weak markers.
$PythonReviewMarkers = @(
    '(?i)\b(прочти|прочитай|читай|проверь|объясни|расскажи|опиши|изучи|review|read|explain|describe)\b'
    '(?i)о\s+(запуске|выполнении|проверке|протестировании|исполнении)'
)

function Test-PythonExecutionRequired {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 'no' }
    foreach ($rx in @($PythonExecStrongMarkers)) {
        if ($Text -match $rx) { return 'strong' }
    }
    $hasWeak = $false
    foreach ($rx in @($PythonExecWeakMarkers)) {
        if ($Text -match ('(?im)' + $rx)) { $hasWeak = $true; break }
    }
    if (-not $hasWeak) { return 'no' }
    foreach ($rx in @($PythonReviewMarkers)) {
        if ($Text -match $rx) { return 'no' }
    }
    return 'weak'
}

function Assert-NoSystemPythonLaunch {
    param(
        [string]$ToolName,
        [object]$Arguments
    )
    $blockedMsgLoaded = 'PYTHON_INTERPRETER_BLOCKED: there is no system Python on this machine. The ONLY interpreter is mayapy.exe from the Maya installation. Run Python code through the maya_batch tool (engine mayapy); do not invoke python.exe/py via run_powershell, run_cmd or start_process.'
    $blockedMsgNotLoaded = 'PYTHON_INTERPRETER_UNAVAILABLE: there is no system Python, and TeamWorkAI.Maya.ps1 (mayapy) is not loaded in this run. Python execution is impossible; report it as NOT TESTED and continue with read-only analysis. Do not retry python.exe/py.'

    $isSystemPythonLeaf = {
        param([string]$Name)
        if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
        $leaf = [IO.Path]::GetFileNameWithoutExtension($Name).ToLowerInvariant()
        if ($leaf -in @('python', 'pythonw', 'py', 'pip', 'pip3')) { return $true }
        if ($leaf -match '^python\d+(\.\d+)?w?$') { return $true }
        if ($leaf -match '^pythonw\d+(\.\d+)?$') { return $true }
        if ($leaf -match '^pip3?(\.\d+)?$') { return $true }
        return $false
    }

    switch ($ToolName) {
        'start_process' {
            $exe = [string](Get-ObjectValue -Object $Arguments -Name 'executable' -Default '')
            if (& $isSystemPythonLeaf $exe) {
                if ($script:MayaModuleLoaded) { throw $blockedMsgLoaded }
                throw $blockedMsgNotLoaded
            }
            # Token-scan of the argument string: catches 'cmd.exe /c python x.py',
            # 'powershell.exe -Command python x.py', paths with spaces, call/start prefixes.
            $procArguments = [string](Get-ObjectValue -Object $Arguments -Name 'arguments' -Default '')
            if (-not [string]::IsNullOrWhiteSpace($procArguments)) {
                foreach ($tok in ($procArguments -split '[\s"''()&|,;]+')) {
                    if ([string]::IsNullOrWhiteSpace($tok)) { continue }
                    if (& $isSystemPythonLeaf $tok) {
                        if ($script:MayaModuleLoaded) { throw $blockedMsgLoaded }
                        throw $blockedMsgNotLoaded
                    }
                }
            }
        }
        'run_powershell' {
            $code = [string](Get-ObjectValue -Object $Arguments -Name 'script' -Default '')
            if ([string]::IsNullOrWhiteSpace($code)) { return }
            try {
                $tokens = $null
                $errors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errors)
                if ($null -eq $ast) { return }
                $commands = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
                foreach ($cmd in $commands) {
                    $cmdName = $null
                    try { $cmdName = $cmd.GetCommandName() } catch { }
                    if ([string]::IsNullOrWhiteSpace($cmdName)) {
                        # Also catch the call operator: & "python.exe" ...
                        if ($cmd.CommandElements.Count -gt 0) {
                            $first = [string]$cmd.CommandElements[0]
                            $cmdName = $first.Trim('"', "'")
                        }
                    }
                    if (& $isSystemPythonLeaf $cmdName) {
                        if ($script:MayaModuleLoaded) { throw $blockedMsgLoaded }
                        throw $blockedMsgNotLoaded
                    }
                }
            }
            catch {
                if ($_.Exception.Message -like 'PYTHON_INTERPRETER_*') { throw }
                # Parse failure is not a Python-launch attempt; let the tool run.
            }
        }
        'run_cmd' {
            $command = [string](Get-ObjectValue -Object $Arguments -Name 'command' -Default '')
            if ([string]::IsNullOrWhiteSpace($command)) { return }
            # Prefix-style patterns for cmd.exe (not PowerShell): &, call, start, cmd /c
            $cmdPatterns = @(
                '(?i)(?:^|[&|(])\s*(?:call\s+|start\s+)?"?python3?w?(\d+(\.\d+)?)?(\.exe)?"?\s'
                '(?i)(?:^|[&|(])\s*(?:call\s+|start\s+)?"?py(\.exe)?"?\s'
                '(?i)(?:^|[&|(])\s*(?:call\s+|start\s+)?"?pip3?(\d+(\.\d+)?)?(\.exe)?"?\s'
                '(?i)cmd\s+/c\s+"?python3?w?(\d+(\.\d+)?)?(\.exe)?"?\s'
                '(?i)cmd\s+/c\s+"?py(\.exe)?"?\s'
            )
            foreach ($rx in $cmdPatterns) {
                if ($command -match $rx) {
                    if ($script:MayaModuleLoaded) { throw $blockedMsgLoaded }
                    throw $blockedMsgNotLoaded
                }
            }
        }
    }
}

function Assert-NoProcessKill {
    param(
        [string]$ToolName,
        [object]$Arguments
    )
    $killBlockedMsg = 'PROCESS_KILL_BLOCKED: terminating processes is not allowed from run_powershell, run_cmd or start_process. A target PID may belong to another model session or to the user (for example a live Maya GUI). Read-only inspection (Get-Process, maya_status) is allowed. Close your own Maya session with maya_close; supervised child processes are cleaned up by the runner. Report the stuck process instead of killing it.'

    $killTextPatterns = @(
        '(?i)\bStop-Process\b'
        '(?i)\btaskkill\b'
        '(?i)\bpskill\b'
        '(?i)\.Kill\s*\('
        '(?i)\.CloseMainWindow\s*\('
    )

    $testKillText = {
        param([string]$Text)
        if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
        foreach ($rx in $killTextPatterns) {
            if ($Text -match $rx) { return $true }
        }
        return $false
    }

    switch ($ToolName) {
        'start_process' {
            $exe = [string](Get-ObjectValue -Object $Arguments -Name 'executable' -Default '')
            if (-not [string]::IsNullOrWhiteSpace($exe)) {
                $leaf = [IO.Path]::GetFileNameWithoutExtension($exe).ToLowerInvariant()
                if ($leaf -in @('taskkill', 'pskill')) { throw $killBlockedMsg }
            }
            $procArguments = [string](Get-ObjectValue -Object $Arguments -Name 'arguments' -Default '')
            if (& $testKillText $procArguments) { throw $killBlockedMsg }
        }
        'run_powershell' {
            $code = [string](Get-ObjectValue -Object $Arguments -Name 'script' -Default '')
            if ([string]::IsNullOrWhiteSpace($code)) { return }
            if (& $testKillText $code) { throw $killBlockedMsg }
            try {
                $tokens = $null
                $errors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errors)
                if ($null -eq $ast) { return }
                $commands = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
                foreach ($cmd in $commands) {
                    $cmdName = $null
                    try { $cmdName = $cmd.GetCommandName() } catch { }
                    if ([string]::IsNullOrWhiteSpace($cmdName)) {
                        if ($cmd.CommandElements.Count -gt 0) {
                            $first = [string]$cmd.CommandElements[0]
                            $cmdName = $first.Trim('"', "'")
                        }
                    }
                    if (-not [string]::IsNullOrWhiteSpace($cmdName) -and $cmdName.ToLowerInvariant() -in @('stop-process', 'kill', 'taskkill', 'pskill')) {
                        throw $killBlockedMsg
                    }
                }
            }
            catch {
                if ($_.Exception.Message -like 'PROCESS_KILL_BLOCKED*') { throw }
                # Parse failure is not a kill attempt; let the tool run.
            }
        }
        'run_cmd' {
            $command = [string](Get-ObjectValue -Object $Arguments -Name 'command' -Default '')
            if (& $testKillText $command) { throw $killBlockedMsg }
        }
    }
}

# ============================ SHELL MUTATION GUARD =================================
# ============================ SHELL MUTATION GUARD =================================
# AST scan no longer swallows own throw; tempDir check runs ONLY when
# mutation is detected. cl.exe/msbuild and read-only commands pass freely.
function Assert-ShellMutationAllowed {
    param(
        [string]$Command,
        [string[]]$Arguments
    )

    # ACT keeps mutation freedom EXCEPT the read-only dirs (pybm/, dll/, hash/,
    # __pycache__/): the act branch below runs the same detection and throws
    # READ_ONLY_DIR for explicit write targets under those directories.
    $isActProfile = ($RunProfile -eq 'act')

    $fullText = $Command + ' ' + ($Arguments -join ' ')
    $fullText = $fullText.Trim()
    if ([string]::IsNullOrWhiteSpace($fullText)) { return }

    $mutationDetected = $false
    $mutationReason = ''

    # AST scan for PowerShell mutation cmdlets
    $isPowerShellScript = $Command -imatch 'powershell'
    if ($isPowerShellScript) {
        $mutationCmdlets = @(
            'Set-Content', 'Add-Content', 'Remove-Item', 'Copy-Item',
            'Move-Item', 'New-Item', 'Clear-Content', 'Tee-Object',
            'Out-File', 'Stop-Process'
        )
        try {
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($fullText, [ref]$tokens, [ref]$errors)
            if ($null -ne $ast) {
                $commands = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
                foreach ($cmd in $commands) {
                    $cmdName = $null
                    try { $cmdName = $cmd.GetCommandName() } catch { }
                    if ([string]::IsNullOrWhiteSpace($cmdName)) {
                        if ($cmd.CommandElements.Count -gt 0) {
                            $first = [string]$cmd.CommandElements[0]
                            $cmdName = $first.Trim('"', "'")
                        }
                    }
                    if (-not [string]::IsNullOrWhiteSpace($cmdName)) {
                        foreach ($mutCmd in $mutationCmdlets) {
                            if ($cmdName -ieq $mutCmd) {
                                $mutationDetected = $true
                                $mutationReason = ('AST cmdlet: {0}' -f $cmdName)
                                break
                            }
                        }
                    }
                    if ($mutationDetected) { break }
                }
            }
        }
        catch { }
    }

    # Textual pattern scan (covers CMD, PS, start_process arguments)
    if (-not $mutationDetected) {
        $mutationPatterns = @(
            '\bSet-Content\b', '\bAdd-Content\b', '\bRemove-Item\b', '\bCopy-Item\b',
            '\bMove-Item\b', '\bNew-Item\b', '\bClear-Content\b', '\bTee-Object\b',
            '\bOut-File\b', '\bStop-Process\b', '\btaskkill\b',
            '\bmkdir\b', '\bdel\b', '\berase\b', '\bcopy\b', '\bmove\b', '\bren\b', '\brename\b',
            '\[IO\.File\]::WriteAll', '\[IO\.File\]::AppendAll', '\[IO\.File\]::Create',
            '\[IO\.File\]::Move', '\[IO\.File\]::Delete', '\[IO\.File\]::Copy',
            '\[System\.IO\.File\]::WriteAll', '\[System\.IO\.File\]::AppendAll',
            '\[System\.IO\.File\]::Create', '\[System\.IO\.File\]::Move',
            '\[System\.IO\.File\]::Delete', '\[System\.IO\.File\]::Copy',
            # '\b2>&1\b' removed and 'N>' pattern excludes '&':
            # merging stderr into stdout (2>&1) writes no file and must not be
            # flagged as a mutation; '\d+>[>&\s]' matched '2>&1' via the '&'.
            # '\b>[>\s]' missed `cmd > file` - '\b' fails when '>'
            # follows a space, which let `curl ... > tmp_curl.html` litter the
            # workspace root. New first pattern: '>'/'>>' not part of '<'/'>'
            # chains, not a merge (>&), not a '>=' comparison, then whitespace.
            '(?<![<>])>{1,2}(?!&)(?!=)\s', '\b>>\b', '\b\d+>(?!&)[>&\s]'
        )
        foreach ($pat in $mutationPatterns) {
            if ($fullText -match $pat) {
                $mutationDetected = $true
                $mutationReason = ('pattern: {0}' -f $pat)
                break
            }
        }
    }

    # No mutation detected: allow freely (cl.exe, msbuild, read-only commands)
    if (-not $mutationDetected) { return }

    if ($isActProfile) {
        # ACT: mutation is allowed in general, but pybm/, dll/, hash/ and
        # __pycache__/ are read-only in every profile (same contract as
        # Assert-WorkspaceMutationAllowed READ_ONLY_DIR). Copying FROM those
        # dirs (for example Copy-Item dll\intro.dll tmp\) stays allowed.
        $readOnlyTargetPatterns = @(
            '(?i)(Set-Content|Add-Content|Out-File|Tee-Object|New-Item|Remove-Item|Move-Item|Clear-Content)\b[^\r\n]*?((pybm|dll|hash)[\\/]|__pycache__[\\/])',
            '(?i)-Destination\s+[''"]?((pybm|dll|hash)[\\/]|__pycache__[\\/])',
            '(?i)\bCopy-Item\s+(?:-Path\s+)?[''"]?[^''"\s]+[''"]?\s+[''"]?((pybm|dll|hash)[\\/]|__pycache__[\\/])',
            '(?i)\b(x?copy|move)\b(?:\s+/\S+)*\s+\S+\s+((pybm|dll|hash)[\\/]|__pycache__[\\/])',
            '(?i)>>?\s*[''"]?((pybm|dll|hash)[\\/]|__pycache__[\\/])',
            '(?i)\b(del|erase|rd|rmdir|mkdir)\b[^\r\n]*?((pybm|dll|hash)[\\/]|__pycache__[\\/])',
            '(?i)\[(?:System\.)?IO\.File\]::(WriteAll\w*|AppendAll\w*|Create\w*|Delete|Move)\s*\(\s*[''"]?((pybm|dll|hash)[\\/]|__pycache__[\\/])'
        )
        foreach ($pat in $readOnlyTargetPatterns) {
            if ($fullText -match $pat) {
                throw ('READ_ONLY_DIR: shell mutation targets a read-only workspace directory (match: {0}). pybm/, dll/, hash/ and __pycache__/ are read-only in all profiles; write only under tmp/. full={1}' -f $pat, $fullText)
            }
        }
        return
    }

    # Mutation detected: verify target is under tmp/
    $tempDir = [string]$script:ActiveWorkspaceTempDir
    if ([string]::IsNullOrWhiteSpace($tempDir)) {
        throw ('ASSERTION_VIOLATION_SHELL_MUTATION_NO_TEMP_DIR: tempDir not set; mutation detected ({0}); full={1}' -f $mutationReason, $fullText)
    }

    $tempDirFull = [System.IO.Path]::GetFullPath($tempDir).TrimEnd('\', '/')
    $hasTempTarget = $false

    if ($fullText -match [regex]::Escape($tempDirFull)) {
        $hasTempTarget = $true
    }

    if (-not $hasTempTarget) {
        $tmpTargetPatterns = @(
            '(?i)["'']tmp[\\/]',
            '(?i)\btmp[\\/][A-Za-z0-9_.\-]+',
            '(?i)/Fe:?\s*tmp[\\/]',
            '(?i)/out:?\s*tmp[\\/]',
            '(?i)\b-o\s*tmp[\\/]',
            '(?i)\b/Fo\s*tmp[\\/]',
            '(?i)\b/Fd\s*tmp[\\/]'
        )
        foreach ($pat in $tmpTargetPatterns) {
            if ($fullText -match $pat) {
                $hasTempTarget = $true
                break
            }
        }
    }

    if (-not $hasTempTarget) {
        throw ('ASSERTION_VIOLATION_SHELL_MUTATION_OUTSIDE_TMP: mutation detected ({0}) but target is not under tmp/. DEV/AUDIT mutations are allowed only under tmp/. Example: cl /LD cpp\intro.cpp /Fe:tmp\stub.dll. full={1}' -f $mutationReason, $fullText)
    }
}
function Resolve-ExecutablePath {
    param([string]$Executable)
    if ([string]::IsNullOrWhiteSpace($Executable)) { throw 'Executable path is empty.' }

    # Block system Python interpreters first (leaf name, case-insensitive).
    # mayapy / mayabatch are intentionally not matched by these patterns.
    $leafNoExt = [IO.Path]::GetFileNameWithoutExtension($Executable).ToLowerInvariant()
    $isSystemPython = ($leafNoExt -in @('python', 'pythonw', 'py', 'pip', 'pip3')) -or
                      ($leafNoExt -match '^python\d+(\.\d+)?w?$') -or
                      ($leafNoExt -match '^pythonw\d+(\.\d+)?$') -or
                      ($leafNoExt -match '^pip3?(\.\d+)?$')
    if ($isSystemPython) {
        if ($script:MayaModuleLoaded) {
            throw 'PYTHON_INTERPRETER_BLOCKED: there is no system Python on this machine. The ONLY interpreter is mayapy.exe from the Maya installation. Run Python code through the maya_batch tool (engine mayapy); do not invoke python.exe/py via run_powershell, run_cmd or start_process.'
        }
        throw 'PYTHON_INTERPRETER_UNAVAILABLE: there is no system Python, and TeamWorkAI.Maya.ps1 (mayapy) is not loaded in this run. Python execution is impossible; report it as NOT TESTED and continue with read-only analysis. Do not retry python.exe/py.'
    }

    if ([IO.Path]::IsPathRooted($Executable)) {
        $full = [IO.Path]::GetFullPath($Executable)
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "Исполняемый файл не найден: $Executable" }
        return $full
    }
    if ($script:MayaModuleLoaded) {
        $mayaResolvedPath = Resolve-TeamWorkAIMayaExecutable -Executable $Executable
        if (-not [string]::IsNullOrWhiteSpace([string]$mayaResolvedPath)) { return [IO.Path]::GetFullPath([string]$mayaResolvedPath) }
    }
    $command = Get-Command -Name $Executable -CommandType Application -ErrorAction Stop | Select-Object -First 1
    if ($null -eq $command) { throw "Исполняемый файл не найден: $Executable" }
    return $command.Source
}

function Start-ProcessWithPathPrefix {
    param(
        [Parameter(Mandatory = $true)][hashtable]$StartParameters,
        [string]$PathPrefix = '',
        [hashtable]$EnvironmentUpdates = $null
    )
    $originalPath = [string]$env:PATH
    $changedPath = $false
    if (-not [string]::IsNullOrWhiteSpace($PathPrefix) -and (Test-Path -LiteralPath $PathPrefix -PathType Container)) {
        $prefix = [IO.Path]::GetFullPath($PathPrefix).TrimEnd([char[]]@('\','/'))
        $entries = @($originalPath -split ';' | ForEach-Object { $_.Trim().Trim('"').TrimEnd([char[]]@('\','/')) } | Where-Object { $_ })
        $alreadyPresent = $false
        foreach ($entry in $entries) {
            if ([string]::Equals($entry, $prefix, [StringComparison]::OrdinalIgnoreCase)) { $alreadyPresent = $true; break }
        }
        if (-not $alreadyPresent) {
            $env:PATH = if ([string]::IsNullOrWhiteSpace($originalPath)) { $prefix } else { $prefix + ';' + $originalPath }
            $changedPath = $true
        }
    }
    $savedEnvironment = @{}
    if ($null -ne $EnvironmentUpdates -and $EnvironmentUpdates.Count -gt 0) {
        foreach ($envKey in @($EnvironmentUpdates.Keys)) {
            $savedEnvironment[$envKey] = [Environment]::GetEnvironmentVariable([string]$envKey, [EnvironmentVariableTarget]::Process)
            [Environment]::SetEnvironmentVariable([string]$envKey, [string]$EnvironmentUpdates[$envKey], [EnvironmentVariableTarget]::Process)
        }
    }
    try {
        return (Start-Process @StartParameters)
    }
    finally {
        if ($changedPath) { $env:PATH = $originalPath }
        foreach ($envKey in @($savedEnvironment.Keys)) {
            [Environment]::SetEnvironmentVariable([string]$envKey, [string]$savedEnvironment[$envKey], [EnvironmentVariableTarget]::Process)
        }
    }
}

function Read-ProcessOutputFile {
    # A grandchild process can inherit and keep the redirected handle open.
    # FileShare.ReadWrite plus retries is required; ReadAllText uses FileShare.Read.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        try {
            $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
            }
            finally { $stream.Dispose() }
        }
        catch { Start-Sleep -Milliseconds 200 }
    }
    return '[OUTPUT_READ_FAILED: file remained locked by a child process]'
}

function Invoke-SupervisedProcess {
    param(
        [string]$Executable,
        [string]$Arguments,
        [string]$WorkingDirectory,
        [int]$TimeoutSec = 300,
        [string]$IdentityFragment = '',
        [string]$PrependPath = '',
        [hashtable]$EnvironmentUpdates = $null
    )
    $exe = Resolve-ExecutablePath -Executable $Executable
    $work = Resolve-ActivePath -Path $WorkingDirectory -AllowRoot -MustExist
    if (-not (Test-Path -LiteralPath $work -PathType Container)) { throw 'Working directory must be a directory inside the active workspace.' }
    $TimeoutSec = [Math]::Max(1, [Math]::Min(21600, $TimeoutSec))
    if ($script:MayaModuleLoaded -and [string]::IsNullOrWhiteSpace($PrependPath)) {
        $PrependPath = Get-TeamWorkAIMayaPathPrefix
    }
    $jobDir = Join-Path $script:ActiveRuntimeDir ([Guid]::NewGuid().ToString('N'))
    Ensure-Directory -Path $jobDir
    $stdout = Join-Path $jobDir 'stdout.txt'
    $stderr = Join-Path $jobDir 'stderr.txt'
    $stdin = Join-Path $jobDir 'empty_stdin.txt'
    [IO.File]::WriteAllBytes($stdin, [byte[]]@())
    $startParams = @{
        FilePath = $exe
        ArgumentList = $Arguments
        WorkingDirectory = $work
        RedirectStandardInput = $stdin
        RedirectStandardOutput = $stdout
        RedirectStandardError = $stderr
        WindowStyle = 'Hidden'
        PassThru = $true
    }
    $process = Start-ProcessWithPathPrefix -StartParameters $startParams -PathPrefix $PrependPath -EnvironmentUpdates $EnvironmentUpdates
    # Фикс чтения ExitCode в PowerShell 5.1: при редиректах stdin/stdout/stderr
    # дескриптор процесса не создаётся автоматически, и после WaitForExit
    # свойство ExitCode возвращает null (STATE=EXIT=UNKNOWN и ложный
    # MAYA_BATCH_PROCESS_FAILED). Явное чтение Handle форсирует дескриптор.
    $null = $process.Handle
    $finished = $false
    $processStartedAt = Get-Date
    $processDeadline = $processStartedAt.AddSeconds($TimeoutSec)
    $nextProcessHeartbeat = $processStartedAt.AddSeconds([Math]::Max(5, $ActivityHeartbeatSec))
    try {
        while (-not $finished -and (Get-Date) -lt $processDeadline) {
            $remainingMs = [int][Math]::Max(1, [Math]::Min(1000, ($processDeadline - (Get-Date)).TotalMilliseconds))
            $finished = $process.WaitForExit($remainingMs)
            if (-not $finished -and (Get-Date) -ge $nextProcessHeartbeat) {
                $elapsedProcessSec = [Math]::Round(((Get-Date) - $processStartedAt).TotalSeconds, 0)
                $processLabel = [IO.Path]::GetFileName($exe)
                Write-ActivityEvent -Actor tool -Kind process_wait -Message ("Процесс {0} (PID {1}) работает; прошло {2} сек." -f $processLabel, $process.Id, $elapsedProcessSec)
                Write-ModelProgress -Message ("    PROCESS: {0} PID={1} выполняется {2} сек.; ожидаем exit code или таймаут." -f $processLabel, $process.Id, $elapsedProcessSec) -Color DarkGray
                $nextProcessHeartbeat = (Get-Date).AddSeconds([Math]::Max(5, $ActivityHeartbeatSec))
            }
        }
    }
    catch { throw "PROCESS_WAIT_FAILED: $($_.Exception.Message)" }
    if (-not $finished) {
        try { if ($process.HasExited) { $finished = $true } } catch { }
    }
    $state = 'RUNNING'
    $exitCodeValue = $null
    if ($finished) {
        try { $process.WaitForExit() } catch { }
        for ($codeAttempt = 0; $codeAttempt -lt 3; $codeAttempt++) {
            try { $exitCodeValue = $process.ExitCode } catch { $exitCodeValue = $null }
            if ($null -ne $exitCodeValue) { break }
            Start-Sleep -Milliseconds 200
        }
        if ($null -eq $exitCodeValue) {
            # Неизвестный ExitCode нельзя считать успехом. Ранее здесь
            # подставлялся 0, если процесс уже исчез; теперь остаётся $null и
            # состояние EXIT=UNKNOWN. Потребители обязаны проверять
            # ($null -ne $result.ExitCode -and $result.ExitCode -eq 0).
            $exitCodeValue = $null
        }
        if ($null -eq $exitCodeValue) { $state = 'EXIT=UNKNOWN' }
        else { $state = 'EXIT=' + [string]$exitCodeValue }
    }
    else {
        $same = $false
        try {
            $info = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $process.Id) -ErrorAction Stop
            $expectedName = [IO.Path]::GetFileName($exe)
            $expectedExe = [IO.Path]::GetFullPath($exe)
            if ($info -and $info.Name -ieq $expectedName -and $info.ExecutablePath -and ([IO.Path]::GetFullPath($info.ExecutablePath) -ieq $expectedExe)) {
                if (-not [string]::IsNullOrWhiteSpace($IdentityFragment) -and $info.CommandLine -and $info.CommandLine.IndexOf($IdentityFragment, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $same = $true }
            }
        }
        catch { $same = $false }
        if ($same) {
            # Очистка дерева процессов должна быть verified, а не
            # предполагаемой. Фиксируем известных потомков до kill, завершаем
            # дерево, затем проверяем, что root и потомки мертвы.
            $treeChildPids = @()
            try {
                $treeChildPids = @(
                    Get-CimInstance Win32_Process -Filter ("ParentProcessId={0}" -f $process.Id) -ErrorAction SilentlyContinue |
                        ForEach-Object { [int]$_.ProcessId }
                )
            } catch { $treeChildPids = @() }
            & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $process.Id /T /F | Out-Null
            $null = $process.WaitForExit(10000)
            $treeRemainingPids = New-Object 'System.Collections.Generic.List[int]'
            foreach ($childPid in $treeChildPids) {
                try {
                    if (Get-Process -Id $childPid -ErrorAction SilentlyContinue) { $treeRemainingPids.Add([int]$childPid) }
                } catch { }
            }
            if (Get-Process -Id $process.Id -ErrorAction SilentlyContinue) { $state = 'KILL_FAILED' }
            elseif ($treeRemainingPids.Count -gt 0) { $state = ('PROCESS_TREE_CLEANUP_INCOMPLETE: remaining_pids=' + (($treeRemainingPids | ForEach-Object { [string]$_ }) -join ',')) }
            else { $state = 'TIMEOUT' }
        }
        else { $state = 'TIMEOUT_IDENTITY_UNVERIFIED' }
    }
    $outText = Read-ProcessOutputFile -Path $stdout
    $errText = Read-ProcessOutputFile -Path $stderr
    if ($outText.Length -gt 20000) { $outText = $outText.Substring(0, 20000) + "`n[STDOUT TRUNCATED]" }
    if ($errText.Length -gt 20000) { $errText = $errText.Substring(0, 20000) + "`n[STDERR TRUNCATED]" }
    return [pscustomobject]@{ JobId = (Split-Path -Leaf $jobDir); State = $state; ExitCode = $exitCodeValue; Pid = $process.Id; Executable = $exe; StdOut = $outText; StdErr = $errText; RuntimePath = $jobDir }
}

# TWAI-ARGTRUNC: детект оборванных аргументов команд до исполнения. Малые модели
# иногда закрывают JSON-строку раньше конца (незакрытая кавычка в script/command,
# висячий параметр в uri). Исполнение такой команды дает ParserError с эхо
# обрезанной команды, и модель ложно решает, что инструмент ее режет (ран 024311,
# Occamy: 4 потраченных раунда). Лексер консервативен: ложный пропуск безопаснее
# ложного срабатывания.
function Test-ToolArgTruncated {
    param([string]$ToolName, [string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return $null }
    if ($ToolName -eq 'run_powershell') {
        $inSingle = $false
        $inDouble = $false
        $inComment = $false
        $len = $Value.Length
        for ($i = 0; $i -lt $len; $i++) {
            $ch = $Value[$i]
            if ($inComment) { if ($ch -eq "`n") { $inComment = $false }; continue }
            if ($inSingle) {
                if ($ch -eq "'") {
                    if (($i + 1) -lt $len -and $Value[$i + 1] -eq "'") { $i++ } else { $inSingle = $false }
                }
                continue
            }
            if ($inDouble) {
                if ($ch -eq '`' -and ($i + 1) -lt $len) { $i++; continue }
                if ($ch -eq '"') {
                    if (($i + 1) -lt $len -and $Value[$i + 1] -eq '"') { $i++ } else { $inDouble = $false }
                }
                continue
            }
            if ($ch -eq '`' -and ($i + 1) -lt $len) { $i++; continue }
            if ($ch -eq '#') { $inComment = $true; continue }
            if ($ch -eq "'") { $inSingle = $true; continue }
            if ($ch -eq '"') { $inDouble = $true; continue }
        }
        if ($inSingle) { return 'unterminated single-quoted string' }
        if ($inDouble) { return 'unterminated double-quoted string' }
        return $null
    }
    if ($ToolName -eq 'run_cmd') {
        $quotes = [regex]::Matches($Value, '"').Count
        if (($quotes % 2) -ne 0) { return 'unterminated double quote' }
        return $null
    }
    if ($ToolName -eq 'http_request') {
        if ($Value -match '[=?&%]$') { return 'dangling query parameter at end of URL' }
        return $null
    }
    return $null
}

function Invoke-RunPowerShellTool {
    param([object]$ArgsObject)
    $code = [string](Get-ToolArgValue $ArgsObject 'script' '')
    $timeout = [int](Get-ToolArgValue $ArgsObject 'timeout_sec' 300)
    if ([string]::IsNullOrWhiteSpace($code)) { throw 'PowerShell script is empty.' }
    $truncReason = Test-ToolArgTruncated -ToolName 'run_powershell' -Value $code
    if ($null -ne $truncReason) { return ('ARG_TRUNCATED: the script argument was emitted incomplete ({0}). This is NOT a tool or PowerShell limit - your own generation ended the string early. Do NOT switch tools or sites because of this. Re-emit the COMPLETE script in ONE piece in your next response.' -f $truncReason) }
    Assert-NoSystemPythonLaunch -ToolName 'run_powershell' -Arguments $ArgsObject
    Assert-NoProcessKill -ToolName 'run_powershell' -Arguments $ArgsObject
    Assert-ShellMutationAllowed -Command 'powershell' -Arguments @($code)
    $scriptPath = Join-Path $script:ActiveWorkspaceTempDir ('agent_ps_' + [Guid]::NewGuid().ToString('N') + '.ps1')
    Write-Utf8Bom -Path $scriptPath -Text $code
    $argsLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '"'
    $readOnlyBefore = $null
    if ($RunProfile -eq 'act') { $readOnlyBefore = Get-ReadOnlyDirsManifest -Workspace $script:ActiveWorkspaceRoot }
    $preShellManifest = Get-WorkspaceIntegrityManifest -Workspace $script:ActiveWorkspaceRoot -Light   # FIXMUT07122026
    $job = Invoke-SupervisedProcess -Executable (Join-Path $PSHOME 'powershell.exe') -Arguments $argsLine -WorkingDirectory '.' -TimeoutSec $timeout -IdentityFragment $scriptPath
    $integrityOutcome = Test-WorkspaceIntegrityAfterShell -ToolName 'run_powershell' -Before $preShellManifest -DeclaredReadOnly:(-not (Test-ShellCommandHasMutationOps -Command 'powershell' -Arguments @($code)))   # FIXMUT07122026
    if ($null -ne $integrityOutcome -and $integrityOutcome.Verdict -eq 'violation') { throw $integrityOutcome.Message }
    $readOnlyViolation = Test-ReadOnlyDirsAfterShell -Before $readOnlyBefore -ToolName 'run_powershell'
    if ($null -ne $readOnlyViolation) { throw $readOnlyViolation }
    $toolResult = ("JOB_ID={0}`nPID={1}`nSTATE={2}`nEXIT_CODE={3}`n=== STDOUT ===`n{4}`n=== STDERR ===`n{5}" -f $job.JobId, $job.Pid, $job.State, $job.ExitCode, $job.StdOut, $job.StdErr)
    if ($null -ne $integrityOutcome -and $integrityOutcome.Verdict -eq 'unknown_during_call') { $toolResult = $toolResult + "`n`n" + $integrityOutcome.Message }   # FIXMUT07122026
    return $toolResult
}
function Invoke-RunCmdTool {
    param([object]$ArgsObject)
    $command = [string](Get-ToolArgValue $ArgsObject 'command' '')
    $timeout = [int](Get-ToolArgValue $ArgsObject 'timeout_sec' 300)
    if ([string]::IsNullOrWhiteSpace($command)) { throw 'cmd.exe command is empty.' }
    if ($command -match '[^\x00-\x7F]') { throw '.bat/.cmd source must be ASCII-only.' }
    $truncReason = Test-ToolArgTruncated -ToolName 'run_cmd' -Value $command
    if ($null -ne $truncReason) { return ('ARG_TRUNCATED: the command argument was emitted incomplete ({0}). This is NOT a tool limit - your own generation ended the string early. Do NOT switch tools or sites because of this. Re-emit the COMPLETE command in ONE piece in your next response.' -f $truncReason) }
    Assert-NoSystemPythonLaunch -ToolName 'run_cmd' -Arguments $ArgsObject
    Assert-NoProcessKill -ToolName 'run_cmd' -Arguments $ArgsObject
    Assert-ShellMutationAllowed -Command 'cmd.exe' -Arguments @($command)
    $scriptPath = Join-Path $script:ActiveWorkspaceTempDir ('agent_cmd_' + [Guid]::NewGuid().ToString('N') + '.cmd')
    $body = "@echo off`r`n$command`r`nexit /b %errorlevel%`r`n"
    [IO.File]::WriteAllText($scriptPath, $body, [Text.Encoding]::ASCII)
    $argsLine = '/d /s /c "' + $scriptPath + '"'
    $readOnlyBefore = $null
    if ($RunProfile -eq 'act') { $readOnlyBefore = Get-ReadOnlyDirsManifest -Workspace $script:ActiveWorkspaceRoot }
    $preShellManifest = Get-WorkspaceIntegrityManifest -Workspace $script:ActiveWorkspaceRoot -Light   # FIXMUT07122026
    $job = Invoke-SupervisedProcess -Executable (Join-Path $env:SystemRoot 'System32\cmd.exe') -Arguments $argsLine -WorkingDirectory '.' -TimeoutSec $timeout -IdentityFragment $scriptPath
    $integrityOutcome = Test-WorkspaceIntegrityAfterShell -ToolName 'run_cmd' -Before $preShellManifest -DeclaredReadOnly:(-not (Test-ShellCommandHasMutationOps -Command 'cmd.exe' -Arguments @($command)))   # FIXMUT07122026
    if ($null -ne $integrityOutcome -and $integrityOutcome.Verdict -eq 'violation') { throw $integrityOutcome.Message }
    $readOnlyViolation = Test-ReadOnlyDirsAfterShell -Before $readOnlyBefore -ToolName 'run_cmd'
    if ($null -ne $readOnlyViolation) { throw $readOnlyViolation }
    $toolResult = ("JOB_ID={0}`nPID={1}`nSTATE={2}`nEXIT_CODE={3}`n=== STDOUT ===`n{4}`n=== STDERR ===`n{5}" -f $job.JobId, $job.Pid, $job.State, $job.ExitCode, $job.StdOut, $job.StdErr)
    if ($null -ne $integrityOutcome -and $integrityOutcome.Verdict -eq 'unknown_during_call') { $toolResult = $toolResult + "`n`n" + $integrityOutcome.Message }   # FIXMUT07122026
    return $toolResult
}
function Invoke-StartProcessTool {
    param([object]$ArgsObject)
    $exe = [string](Get-ToolArgValue $ArgsObject 'executable' '')
    $arguments = [string](Get-ToolArgValue $ArgsObject 'arguments' '')
    $work = [string](Get-ToolArgValue $ArgsObject 'working_directory' '.')
    $timeout = [int](Get-ToolArgValue $ArgsObject 'timeout_sec' 300)
    $identity = [string](Get-ToolArgValue $ArgsObject 'identity_fragment' '')
    # identity_fragment обязателен. Без него проверка идентичности
    # при таймаут-очистке слабее: нельзя надёжно отличить свой процесс от чужого.
    if ([string]::IsNullOrWhiteSpace($identity)) {
        throw 'IDENTITY_FRAGMENT_REQUIRED: start_process requires a unique identity_fragment present in the child command line. Timeout cleanup may terminate the child only after executable path, PID, creation time and identity fragment are verified.'
    }
    Assert-NoSystemPythonLaunch -ToolName 'start_process' -Arguments $ArgsObject
    Assert-NoProcessKill -ToolName 'start_process' -Arguments $ArgsObject
    Assert-ShellMutationAllowed -Command $exe -Arguments @($arguments)
    $resolvedExe = Resolve-ExecutablePath -Executable $exe
    $exeLeaf = [IO.Path]::GetFileName($resolvedExe)
    if ($exeLeaf -ieq 'maya.exe') {
        if (-not $script:MayaModuleLoaded) { throw 'FATAL_MAYA_LIBRARY_NOT_LOADED: persistent Maya GUI requires TeamWorkAI.Maya.ps1 loaded. Direct maya.exe execution via start_process is disabled. Use maya_start after the Maya library is loaded.' }
        throw 'MAYA_DIRECT_PROCESS_BLOCKED: use maya_start for a persistent Maya GUI session; start_process is for bounded non-Maya child processes.'
    }
    if ($exeLeaf -match '^(?i:mayapy|mayabatch)\.exe$') {
        # Прямой запуск mayapy/mayabatch обходил контракт управляемой
        # Maya (request ID, write guard, обязательный JSON, независимая
        # верификация сцены, контроль идентичности, очистка дерева процессов).
        # Для model tool - явный отказ; raw-путь остаётся только для ручной
        # отладки разработчиком через переменную окружения вне доступа модели.
        if ($env:TEAMWORKAI_ALLOW_MAYA_RAW -ne '1') {
            throw 'MAYA_RAW_PROCESS_DENIED: direct mayapy/mayabatch execution is disabled. Use managed maya_batch or maya_verify tools only.'
        }
        if (-not $script:MayaModuleLoaded) { throw 'FATAL_MAYA_LIBRARY_NOT_LOADED: direct mayapy/mayabatch execution requires TeamWorkAI.Maya.ps1 loaded so the runner can initialize maya.standalone and verify results. Use maya_batch instead of start_process for standalone Maya Python checks.' }
        return Invoke-TeamWorkAIMayaRawProcess -ResolvedExecutable $resolvedExe -Arguments $arguments -WorkingDirectory $work -TimeoutSec $timeout -IdentityFragment $identity
    }
    $readOnlyBefore = $null
    if ($RunProfile -eq 'act') { $readOnlyBefore = Get-ReadOnlyDirsManifest -Workspace $script:ActiveWorkspaceRoot }
    $preShellManifest = Get-WorkspaceIntegrityManifest -Workspace $script:ActiveWorkspaceRoot -Light   # FIXMUT07122026
    $job = Invoke-SupervisedProcess -Executable $resolvedExe -Arguments $arguments -WorkingDirectory $work -TimeoutSec $timeout -IdentityFragment $identity
    $integrityOutcome = Test-WorkspaceIntegrityAfterShell -ToolName 'start_process' -Before $preShellManifest -DeclaredReadOnly:(-not (Test-ShellCommandHasMutationOps -Command $exe -Arguments @($arguments)))   # FIXMUT07122026
    if ($null -ne $integrityOutcome -and $integrityOutcome.Verdict -eq 'violation') { throw $integrityOutcome.Message }
    $readOnlyViolation = Test-ReadOnlyDirsAfterShell -Before $readOnlyBefore -ToolName 'start_process'
    if ($null -ne $readOnlyViolation) { throw $readOnlyViolation }
    $toolResult = ("JOB_ID={0}`nPID={1}`nSTATE={2}`nEXIT_CODE={3}`nEXECUTABLE={4}`n=== STDOUT ===`n{5}`n=== STDERR ===`n{6}" -f $job.JobId, $job.Pid, $job.State, $job.ExitCode, $job.Executable, $job.StdOut, $job.StdErr)
    if ($null -ne $integrityOutcome -and $integrityOutcome.Verdict -eq 'unknown_during_call') { $toolResult = $toolResult + "`n`n" + $integrityOutcome.Message }   # FIXMUT07122026
    return $toolResult
}
function Test-TeamWorkAIAddressPublic {
    # Публичный ли адрес. Приватные, loopback, link-local,
    # multicast, unspecified и IPv4-mapped IPv6 адреса - не публичные.
    param([System.Net.IPAddress]$Address)
    if ($null -eq $Address) { return $false }
    if ([System.Net.IPAddress]::IsLoopback($address)) { return $false }
    if ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $bytes = $Address.GetAddressBytes()
        if ($bytes[0] -eq 10) { return $false }                                                        # 10.0.0.0/8
        if ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) { return $false }           # 172.16.0.0/12
        if ($bytes[0] -eq 192 -and $bytes[1] -eq 168) { return $false }                                # 192.168.0.0/16
        if ($bytes[0] -eq 127) { return $false }                                                       # 127.0.0.0/8
        if ($bytes[0] -eq 169 -and $bytes[1] -eq 254) { return $false }                                # 169.254.0.0/16
        if ($bytes[0] -eq 0) { return $false }                                                         # 0.0.0.0/8
        if ($bytes[0] -ge 224 -and $bytes[0] -le 239) { return $false }                                # multicast
        if ($bytes[0] -eq 255 -and $bytes[1] -eq 255 -and $bytes[2] -eq 255 -and $bytes[3] -eq 255) { return $false }  # broadcast
        return $true
    }
    if ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
        if ($Address.IsIPv6LinkLocal) { return $false }
        if ($Address.IsIPv6Multicast) { return $false }
        if ($Address.IsIPv6SiteLocal) { return $false }
        $bytes = $Address.GetAddressBytes()
        if (($bytes[0] -band 0xFE) -eq 0xFC) { return $false }                                         # unique local fc00::/7
        if ($Address.IsIPv4MappedToIPv6) { return (Test-TeamWorkAIAddressPublic -Address $Address.MapToIPv4()) }
        if ($Address.ToString() -eq '::') { return $false }                                            # unspecified
        return $true
    }
    return $false
}

function Invoke-HttpRequestTool {
    param([object]$ArgsObject)
    $uri = [string](Get-ToolArgValue $ArgsObject 'uri' '')
    $method = ([string](Get-ToolArgValue $ArgsObject 'method' 'GET')).ToUpperInvariant()
    if ($uri -notmatch '^https?://') { throw 'Only absolute http and https URLs are supported.' }
    if ($method -notin @('GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE')) { throw 'Unsupported HTTP method.' }
    $truncReason = Test-ToolArgTruncated -ToolName 'http_request' -Value $uri
    if ($null -ne $truncReason) { return ('ARG_TRUNCATED: the uri argument was emitted incomplete ({0}). This is NOT a tool limit - your own generation ended the URL early. Do NOT switch tools or sites because of this. Re-emit the COMPLETE URL in ONE piece in your next response.' -f $truncReason) }
    # SSRF-гард. Локальные цели разрешены только
    # политикой AllowLocalNetwork; внешние - только AllowInternet; имена хостов
    # резолвятся заранее, чтобы DNS rebinding не обошёл политику.
    $parsedUri = $null
    try { $parsedUri = [System.Uri]$uri } catch { throw 'Invalid URI value.' }
    $uriHost = $parsedUri.DnsSafeHost
    $isLocalTarget = $false
    $denyReason = $null
    if ($parsedUri.IsLoopback) { $isLocalTarget = $true }
    elseif ($uriHost -ieq 'localhost') { $isLocalTarget = $true }
    elseif ($uriHost -match '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') {
        $octet1 = [int]$Matches[1]
        $octet2 = [int]$Matches[2]
        if ($octet1 -eq 127) { $isLocalTarget = $true }
        elseif ($octet1 -eq 10 -or $octet1 -eq 192 -or $octet1 -eq 172 -or $octet1 -eq 169 -or $octet1 -eq 0) { $isLocalTarget = $true }
    }
    $targetAddresses = @()
    if (-not $isLocalTarget -and $uriHost -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$' -and $uriHost -notmatch ':') {
        # Имя хоста: резолвим заранее и проверяем каждый адрес (DNS rebinding).
        try {
            $targetAddresses = @([System.Net.Dns]::GetHostAddresses($uriHost))
        } catch { throw ('NETWORK_DNS_RESOLUTION_FAILED: ' + $uriHost + ' - домен не разрешается: вероятно, адрес выдуман или устарел. Не гадайте API-домены: извлеките реальный host из HTML страницы (links/XHR) или документации, либо найдите ссылку через search и прочитайте её read_url.') }
        foreach ($address in $targetAddresses) {
            if (-not (Test-TeamWorkAIAddressPublic -Address $address)) {
                if ([System.Net.IPAddress]::IsLoopback($address)) { $isLocalTarget = $true } else { $denyReason = ('resolves to a non-public address ' + [string]$address) }
                break
            }
        }
    }
    elseif (-not $isLocalTarget -and $uriHost -match ':') {
        # IPv6-литерал: проверяем адрес напрямую (unique local, link-local и др.).
        $ipv6Address = $null
        if ([System.Net.IPAddress]::TryParse($uriHost, [ref]$ipv6Address)) {
            if (-not (Test-TeamWorkAIAddressPublic -Address $ipv6Address)) { $isLocalTarget = $true }
        }
    }
    if ($isLocalTarget) {
        if (-not $AllowLocalNetwork) { throw ('NETWORK_POLICY_DENIED: local network target {0} is blocked; AllowLocalNetwork is disabled.' -f $uriHost) }
    }
    else {
        if (-not $AllowInternet) { throw 'Internet access is disabled for this task.' }
    }
    if ($null -ne $denyReason) {
        throw ('NETWORK_POLICY_DENIED: target {0} {1}.' -f $uriHost, $denyReason)
    }
    $headersObject = Get-ToolArgValue $ArgsObject 'headers' $null
    $headers = @{}
    if ($headersObject) {
        foreach ($property in $headersObject.PSObject.Properties) { $headers[$property.Name] = [string]$property.Value }
    }
    # Browser defaults: without them many sites return an anti-bot stub or
    # an empty body. Model-supplied headers always win.
    if (-not $headers.ContainsKey('User-Agent')) { $headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' }
    if (-not $headers.ContainsKey('Accept')) { $headers['Accept'] = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' }
    if (-not $headers.ContainsKey('Accept-Language')) { $headers['Accept-Language'] = 'ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7' }
    if (-not $headers.ContainsKey('Accept-Encoding')) { $headers['Accept-Encoding'] = 'identity' }
    $body = Get-ToolArgValue $ArgsObject 'body' $null
    $contentType = [string](Get-ToolArgValue $ArgsObject 'content_type' 'application/json')
    $params = @{ Method = $method; Uri = $uri; Headers = $headers; TimeoutSec = 60; UseBasicParsing = $true }
    if ($null -ne $body -and $method -in @('POST', 'PUT', 'PATCH')) { $params.Body = [string]$body; $params.ContentType = $contentType }

    # GET/HEAD are idempotent: a suspected anti-bot stub triggers ONE retry
    # with extended browser headers. Other methods are never retried so a
    # side-effecting request cannot fire twice.
    $maxAttempts = 1
    if ($method -in @('GET', 'HEAD')) { $maxAttempts = 2 }
    $attempt = 0
    $content = ''
    $ctHeader = ''
    $rawBytes = $null
    $suspect = $false
    try {
        while ($true) {
            $attempt++
            $response = Invoke-WebRequest @params
            $ctHeader = [string]$response.Headers['Content-Type']
            $content = [string]$response.Content
            $rawBytes = $null
            try { $rawBytes = $response.RawContentStream.ToArray() } catch { $rawBytes = $null }

            # Charset chain (BOM -> Content-Type -> meta -> strict UTF-8 ->
            # windows-1251 heuristic) comes from the search module when it is
            # loaded; without the module keep the original narrow fallback:
            # strict UTF-8 re-decode only for responses without a charset.
            $hasChain = $false
            if ($script:SearchModuleLoaded -and (Get-Command -Name ConvertFrom-TeamWorkAISearchBytesToText -ErrorAction SilentlyContinue)) { $hasChain = $true }
            if ($hasChain -and $null -ne $rawBytes -and $rawBytes.Length -gt 0) {
                $decoded = ConvertFrom-TeamWorkAISearchBytesToText -Bytes $rawBytes -ContentType $ctHeader
                $content = [string]$decoded.Text
            }
            elseif ($ctHeader -notmatch 'charset' -and $null -ne $rawBytes) {
                try {
                    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
                    $content = $strictUtf8.GetString($rawBytes)
                }
                catch { } # Not valid UTF-8 (e.g. windows-1251) - keep the original decoding.
            }

            # HTML -> readable text through the search-module cleaner (loaded with
            # the search module). Raw HTML for a model is noise: head, scripts and
            # ads instead of the answer. JSON and other types stay untouched -
            # the model parses JSON itself.
            if ($ctHeader -match 'text/html|application/xhtml' -or $content -match '(?is)^\s*<(!doctype|html)\b') {
                if ($script:SearchModuleLoaded -and (Get-Command -Name ConvertFrom-TeamWorkAISearchHtmlToText -ErrorAction SilentlyContinue)) {
                    $cleanedText = ConvertFrom-TeamWorkAISearchHtmlToText -Html $content -MaxChars $MaxToolOutputChars
                    if (-not [string]::IsNullOrWhiteSpace($cleanedText)) { $content = $cleanedText }
                }
            }

            # Anti-bot detector: module function when available, otherwise the
            # minimal inline rule (body under 100 bytes or a block page stub).
            $suspect = $false
            if ($hasChain) {
                $suspect = Test-TeamWorkAISearchSuspectBody -Text $content -Bytes $rawBytes
            }
            elseif ($null -ne $rawBytes -and $rawBytes.Length -lt 100) {
                $suspect = $true
            }
            if (-not $suspect -and $content -match '(?i)just a moment|checking your browser|доступ запрещен|капча') { $suspect = $true }
            # A short JSON body is a normal API answer, never an anti-bot stub.
            if ($suspect -and $content -match '^\s*[[{]') { $suspect = $false }

            if ($suspect -and $attempt -lt $maxAttempts) {
                $params.Headers['Cache-Control'] = 'no-cache'
                $params.Headers['Pragma'] = 'no-cache'
                $params.Headers['Upgrade-Insecure-Requests'] = '1'
                $params.Headers['Sec-Fetch-Mode'] = 'navigate'
                $params.Headers['Sec-Fetch-Dest'] = 'document'
                $params.Headers['Sec-Fetch-User'] = '?1'
                $params.Headers['Sec-Fetch-Site'] = 'none'
                continue
            }
            # v2.8.2 diagnostics: count anti-bot retries in diag.log when the
            # search module is loaded; never surface it to the model context.
            if ($attempt -gt 1) {
                if (Get-Command -Name Write-TeamWorkAISearchDiagLog -ErrorAction SilentlyContinue) {
                    Write-TeamWorkAISearchDiagLog ('antibot_retry(http_request): ' + $uri + ' attempt=' + [string]$attempt + ' suspect=' + [string]$suspect)
                }
            }
            break
        }
        if ($content.Length -gt $MaxToolOutputChars) { $content = $content.Substring(0, $MaxToolOutputChars) + "`n[OUTPUT TRUNCATED]" }
        $prefix = ''
        if ($suspect) {
            $byteCount = 0
            if ($null -ne $rawBytes) { $byteCount = $rawBytes.Length }
            $prefix = ('SUSPECTED_ANTIBOT: server returned {0} byte(s) or a block-page stub; content is unreliable. One retry with extended headers has already been performed.' -f $byteCount) + "`n"
        }
        return ("{0}HTTP_STATUS={1}`nCONTENT_TYPE={2}`n{3}" -f $prefix, [int]$response.StatusCode, $ctHeader, $content)
    }
    catch {
        $detail = $_.Exception.Message
        # PS 5.1 Invoke-WebRequest consumes the error body itself and stores it
        # in ErrorDetails.Message; by this point Response's stream reads empty.
        # Prefer ErrorDetails, then fall back to the response stream (S1 fix:
        # API error JSON with "reason" must reach the model context).
        $body = ''
        if ($_.ErrorDetails -and -not [string]::IsNullOrEmpty($_.ErrorDetails.Message)) {
            $body = $_.ErrorDetails.Message
        }
        elseif ($_.Exception.Response) {
            try {
                $reader = New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())
                $body = $reader.ReadToEnd()
                $reader.Dispose()
            }
            catch { }
        }
        if (-not [string]::IsNullOrEmpty($body)) { $detail += "`n" + $body }
        # Error bodies are often full HTML pages (404/500). Strip markup and
        # cap the excerpt so a raw error sheet never reaches the model context.
        if ($detail -match '(?i)<[a-z!/]|^\s*<') {
            $detail = [System.Net.WebUtility]::HtmlDecode(($detail -replace '(?is)<script\b.*?</script\s*>', ' ' -replace '(?is)<style\b.*?</style\s*>', ' ' -replace '<[^>]+>', ' '))
            $detail = ($detail -replace '\s{2,}', ' ').Trim()
        }
        if ($detail.Length -gt 2000) { $detail = $detail.Substring(0, 2000) + '...' }
        return ('HTTP_ERROR: ' + $detail)
    }
}

function Assert-ToolAllowedInProfile {
    param([string]$Name, [object]$Arguments)
    $readOnlyTools = @('list_files','read_file','search_files','read_imports','read_rules','list_symbols','read_symbol','search','parallel_search')
    if ($Name -eq 'maya_status' -and $script:MayaModuleLoaded) { return }
    if ($Name -in $readOnlyTools) { return }
    if ($Name -eq 'http_request') {
        # Сам инструмент дополнительно проверяет каждую цель.
        # Профильный гейт пропускает вызов, если разрешён интернет или локальная сеть.
        if (-not $AllowInternet -and -not $AllowLocalNetwork) { throw 'NETWORK_POLICY_DENIED: internet and local network access are both disabled.' }
        return
    }
    $allProfileTools = @('run_powershell','run_cmd','start_process','write_file','edit_file','delete_file')
    if ($Name -like 'maya_*' -and $script:MayaModuleLoaded) { return }
    if ($Name -in $allProfileTools) { return }
    throw ("UNKNOWN_OR_UNAVAILABLE_TOOL: '{0}' is not enabled by the current tool definition." -f $Name)
}

function Invoke-ParallelSearchCalls {
    param([object]$ArgsObject, [string]$ModulePath)
    $calls = @()
    if ($null -ne $ArgsObject -and $null -ne $ArgsObject.Calls) { $calls = @($ArgsObject.Calls) }
    if ($calls.Count -eq 0) { return 'No parallel search calls provided.' }
    $waitMode = 'all'
    if ($null -ne $ArgsObject -and $ArgsObject.wait_mode) { $waitMode = [string]$ArgsObject.wait_mode }
    # B2: воркеры пула грузят только модуль Search, поэтому в пул уходит только
    # search; search_files исполнен direct-путём через Invoke-AgentTool. Шесть read-only файловых инструментов из схемы
    # (list_files, read_file, read_imports, read_rules, list_symbols, read_symbol),
    # выполняются здесь же (главный ранспейс) через настоящий диспетчер
    # Invoke-AgentTool - иначе их аргументы попадали в Invoke-TeamWorkAISearch и
    # превращались в ошибку "Query is empty.". Имена из схемы теперь исполняются.
    $directNames = @('list_files', 'read_file', 'read_imports', 'read_rules', 'list_symbols', 'read_symbol', 'search_files')
    $searchWork = New-Object System.Collections.ArrayList
    $directWork = New-Object System.Collections.ArrayList
    for ($callIndex = 0; $callIndex -lt $calls.Count; $callIndex++) {
        $oneCall = $calls[$callIndex]
        $oneName = [string]$oneCall.Name
        $oneEntry = [pscustomobject]@{ Call = $oneCall; Index = $callIndex; Name = $oneName }
        if (-not [string]::IsNullOrWhiteSpace($oneName) -and ($directNames -contains $oneName)) {
            [void]$directWork.Add($oneEntry)
        }
        else {
            [void]$searchWork.Add($oneEntry)
        }
    }
    $results = New-Object System.Collections.ArrayList
    foreach ($oneEntry in $directWork) {
        try {
            $r = Invoke-AgentTool -Name $oneEntry.Name -ArgumentsJson ([string]$oneEntry.Call.ArgumentsJson)
            $rText = ''
            if ($null -ne $r) {
                if ($r -is [string]) { $rText = [string]$r }
                else { $rText = ConvertTo-Json -InputObject $r -Depth 30 -Compress }
            }
            [void]$results.Add([pscustomobject]@{ Name = $oneEntry.Name; Result = $rText; Success = $true; Error = ''; Idx = [int]$oneEntry.Index })
        }
        catch {
            [void]$results.Add([pscustomobject]@{ Name = $oneEntry.Name; Result = ''; Success = $false; Error = $_.Exception.Message; Idx = [int]$oneEntry.Index })
        }
        if ($waitMode -eq 'first') {
            # wait_mode=first: первый завершённый под-вызов - ответ и отмена остального.
            $oneResult = $results[0]
            return (ConvertTo-Json -InputObject ([pscustomobject]@{ Name = $oneResult.Name; Result = $oneResult.Result; Success = $oneResult.Success; Error = $oneResult.Error }) -Depth 5 -Compress)
        }
    }
    # Валидация ArgumentsJson каждого поискового под-вызова ДО запуска пула: невалидный
    # JSON (частая ошибка локальных моделей - нарушен баланс кавычек) раньше падал молча
    # в $null и превращался в "Query is empty" со Scope=local - модель не понимала причину.
    # Теперь сломанный под-вызов получает явную INVALID_SUBCALL_ARGUMENTS со сниппетом,
    # валидные под-вызовы выполняются как обычно.
    for ($vi = $searchWork.Count - 1; $vi -ge 0; $vi--) {
        $vEntry = $searchWork[$vi]
        $vName = [string]$vEntry.Name
        $vDisplay = if ([string]::IsNullOrWhiteSpace($vName)) { '(missing)' } else { $vName }
        if ($vName -ne 'search') {
            $vMsg = ('UNSUPPORTED_SUBCALL_NAME: Name ''{0}'' is not supported inside parallel_search. Supported Names: search, search_files, list_files, read_file, read_imports, read_rules, list_symbols, read_symbol. Call ''{0}'' directly as its own tool call, not inside parallel_search.' -f $vDisplay)
            [void]$results.Add([pscustomobject]@{ Name = $vEntry.Name; Result = $vMsg; Success = $false; Error = 'UNSUPPORTED_SUBCALL_NAME'; Idx = [int]$vEntry.Index })
            $searchWork.RemoveAt($vi)
            continue
        }
        if ($vEntry.Call.ArgumentsJson -isnot [string]) {
            $vKind = if ($null -eq $vEntry.Call.ArgumentsJson) { 'null' } else { $vEntry.Call.ArgumentsJson.GetType().Name }
            $vMsg = ('INVALID_SUBCALL_ARGUMENTS: ArgumentsJson must be a JSON-encoded string, got {0}. Re-emit the whole parallel_search call with ArgumentsJson as a quoted JSON string, not as a nested object.' -f $vKind)
            [void]$results.Add([pscustomobject]@{ Name = $vEntry.Name; Result = $vMsg; Success = $false; Error = 'INVALID_SUBCALL_ARGUMENTS'; Idx = [int]$vEntry.Index })
            $searchWork.RemoveAt($vi)
            continue
        }
        $vRaw = [string]$vEntry.Call.ArgumentsJson
        $vBroken = ''
        $vParsed = $null
        if ([string]::IsNullOrWhiteSpace($vRaw)) {
            $vBroken = 'ArgumentsJson is empty.'
        }
        else {
            try { $vParsed = $vRaw | ConvertFrom-Json -ErrorAction Stop }
            catch { $vBroken = $_.Exception.Message }
        }
        if ($vBroken -eq '' -and $null -eq $vParsed) { $vBroken = 'JSON parsed to null.' }
        if ($vBroken -ne '') {
            $vSnippet = $vRaw
            if ($vSnippet.Length -gt 200) { $vSnippet = $vSnippet.Substring(0, 200) }
            $vMsg = ('INVALID_SUBCALL_ARGUMENTS: sub-call ArgumentsJson is not valid JSON. This is NOT a search failure - re-emit the whole parallel_search call with properly escaped ArgumentsJson strings (balanced quotes in every inner JSON). Parser said: {0}. Content starts with: {1}' -f $vBroken, $vSnippet)
            [void]$results.Add([pscustomobject]@{ Name = $vEntry.Name; Result = $vMsg; Success = $false; Error = 'INVALID_SUBCALL_ARGUMENTS'; Idx = [int]$vEntry.Index })
            $searchWork.RemoveAt($vi)
        }
    }
    if ($searchWork.Count -eq 0) {
        # Поисковых вызовов нет - возвращаем только файловые, в исходном порядке.
        $orderedDirect = @($results | Sort-Object { $_.Idx } | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Result = $_.Result; Success = $_.Success; Error = $_.Error } })
        return (@($orderedDirect) | ConvertTo-Json -Depth 5 -Compress)
    }
    $searchModulePath = ''
    if (-not [string]::IsNullOrEmpty($ModulePath)) {
        $searchModulePath = $ModulePath
    }
    if ([string]::IsNullOrEmpty($searchModulePath) -and -not [string]::IsNullOrEmpty($PSScriptRoot)) {
        $searchModulePath = Join-Path $PSScriptRoot 'TeamWorkAI Search.ps1'
    }
    if (([string]::IsNullOrEmpty($searchModulePath) -or -not (Test-Path -LiteralPath $searchModulePath -PathType Leaf)) -and -not [string]::IsNullOrEmpty($PSCommandPath)) {
        $searchModulePath = Join-Path (Split-Path -Parent $PSCommandPath) 'TeamWorkAI Search.ps1'
    }
    if ([string]::IsNullOrEmpty($searchModulePath) -or -not (Test-Path -LiteralPath $searchModulePath -PathType Leaf)) {
        throw 'SEARCH_MODULE_PATH_NOT_FOUND: TeamWorkAI Search.ps1 is not available next to TeamWorkAI.ps1.'
    }
    $defaultMaxParallelReadOnly = 4
    $maxParallel = $defaultMaxParallelReadOnly
    if ($script:MaxParallelReadOnlyCalls) { $maxParallel = [int]$script:MaxParallelReadOnlyCalls }
    if ($maxParallel -lt 1) { $maxParallel = 1 }
    if ($maxParallel -gt $searchWork.Count) { $maxParallel = $searchWork.Count }
    $pool = $null
    $workers = @()
    $parallelOk = $true
    try {
        $pool = Get-TeamWorkAIRunspacePool -MaxSize $maxParallel
        foreach ($oneEntry in $searchWork) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript({
                param($modulePath, $paramsJson, $libMode, $rootDir)
                if ($libMode -eq '1') { $script:LibMode = $true }
                if (-not (Get-Command -Name 'Invoke-TeamWorkAISearch' -ErrorAction SilentlyContinue)) {
                    . $modulePath
                }
                if (-not [string]::IsNullOrWhiteSpace($rootDir)) { $script:ActiveWorkspaceRoot = $rootDir }
                $parsed = $paramsJson | ConvertFrom-Json
                Invoke-TeamWorkAISearch -Params $parsed
            })
            [void]$ps.AddArgument($searchModulePath)
            [void]$ps.AddArgument([string]$oneEntry.Call.ArgumentsJson)
            [void]$ps.AddArgument('1')
            [void]$ps.AddArgument([string]$script:ActiveWorkspaceRoot)
            # Exactly ONE BeginInvoke per pipeline. The second call on an
            # already-started pipeline threw, the outer catch silently degraded the
            # whole parallel path to sequential. WaitAny below reads
            # $worker.Handle.AsyncWaitHandle - the extra WaitHandle field is gone.
            $workers += [pscustomobject]@{
                Pipe   = $ps
                Handle = $ps.BeginInvoke()
                Name   = [string]$oneEntry.Name
                Idx    = [int]$oneEntry.Index
            }
        }

        if ($waitMode -eq 'first') {
            # Use WaitHandle.WaitAny to get the FIRST completed worker,
            # not just the first in array order.
            $waitHandles = @($workers | ForEach-Object { $_.Handle.AsyncWaitHandle })
            $completedIndex = [System.Threading.WaitHandle]::WaitAny($waitHandles, [System.Threading.Timeout]::Infinite)
            $firstWorker = $workers[$completedIndex]
            # In first mode the remaining workers are cancelled
            # instead of running to completion in the background with their
            # results discarded.
            for ($wi = 0; $wi -lt $workers.Count; $wi++) {
                if ($wi -eq $completedIndex) { continue }
                try { if ($workers[$wi].Pipe) { $workers[$wi].Pipe.Stop() } } catch { }
            }
            try {
                $output = $firstWorker.Pipe.EndInvoke($firstWorker.Handle)
                $text = ''
                if ($output -and $output.Count -gt 0) {
                    $last = $output[$output.Count - 1]
                    if ($last -is [string]) { $text = $last }
                    else { $text = ConvertTo-Json -InputObject $last -Depth 30 -Compress }
                }
                [void]$results.Add([pscustomobject]@{ Name = $firstWorker.Name; Result = $text; Success = $true; Error = ''; Idx = [int]$firstWorker.Idx })
            } catch {
                [void]$results.Add([pscustomobject]@{ Name = $firstWorker.Name; Result = ''; Success = $false; Error = $_.Exception.Message; Idx = [int]$firstWorker.Idx })
            }
        } else {
            # wait_mode=all: wait for every worker (original behavior)
            foreach ($worker in $workers) {
                try {
                    $output = $worker.Pipe.EndInvoke($worker.Handle)
                    $text = ''
                    if ($output -and $output.Count -gt 0) {
                        $last = $output[$output.Count - 1]
                        if ($last -is [string]) { $text = $last }
                        else { $text = ConvertTo-Json -InputObject $last -Depth 30 -Compress }
                    }
                    [void]$results.Add([pscustomobject]@{ Name = $worker.Name; Result = $text; Success = $true; Error = ''; Idx = [int]$worker.Idx })
                } catch {
                    [void]$results.Add([pscustomobject]@{ Name = $worker.Name; Result = ''; Success = $false; Error = $_.Exception.Message; Idx = [int]$worker.Idx })
                }
            }
        }

        if ($waitMode -eq 'first' -and $results.Count -gt 0) {
            # wait_mode=first: один первый завершившийся результат, без служебного Idx.
            $firstOne = $results[0]
            return (ConvertTo-Json -InputObject ([pscustomobject]@{ Name = $firstOne.Name; Result = $firstOne.Result; Success = $firstOne.Success; Error = $firstOne.Error }) -Depth 5 -Compress)
        }
        # wait_mode=all: результаты в исходном порядке под-вызовов, без служебного Idx.
        $orderedResults = @($results | Sort-Object { $_.Idx } | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Result = $_.Result; Success = $_.Success; Error = $_.Error } })
        return (@($orderedResults) | ConvertTo-Json -Depth 5 -Compress)
    } catch {
        $parallelOk = $false
    } finally {
        foreach ($worker in $workers) { try { if ($worker.Pipe) { $worker.Pipe.Dispose() } } catch { } }
    }
    if (-not $parallelOk) {
        # Фолбэк: пул не поднялся - поисковые под-вызовы выполняются по одному прямо
        # здесь. Прямые файловые под-вызовы уже выполнены выше, их результаты в $results.
        foreach ($oneEntry in $searchWork) {
            try {
                $parsed = $oneEntry.Call.ArgumentsJson | ConvertFrom-Json
                $r = Invoke-TeamWorkAISearch -Params $parsed
                $rText = ''
                if ($null -ne $r) {
                    if ($r -is [string]) { $rText = [string]$r }
                    else { $rText = ConvertTo-Json -InputObject $r -Depth 30 -Compress }
                }
                [void]$results.Add([pscustomobject]@{ Name = $oneEntry.Name; Result = $rText; Success = $true; Error = ''; Idx = [int]$oneEntry.Index })
            } catch {
                [void]$results.Add([pscustomobject]@{ Name = $oneEntry.Name; Result = ''; Success = $false; Error = $_.Exception.Message; Idx = [int]$oneEntry.Index })
            }
            if ($waitMode -eq 'first' -and $results.Count -gt 0) { break }
        }
        if ($waitMode -eq 'first' -and $results.Count -gt 0) {
            $firstOne = $results[0]
            return (ConvertTo-Json -InputObject ([pscustomobject]@{ Name = $firstOne.Name; Result = $firstOne.Result; Success = $firstOne.Success; Error = $firstOne.Error }) -Depth 5 -Compress)
        }
        $orderedResults = @($results | Sort-Object { $_.Idx } | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Result = $_.Result; Success = $_.Success; Error = $_.Error } })
        return (@($orderedResults) | ConvertTo-Json -Depth 5 -Compress)
    }
}
function Invoke-AgentTool {
    <#
    .SYNOPSIS
        Диспетчер инструментов: выполняет вызов по имени инструмента и JSON-аргументам.
    .DESCRIPTION
        Учитывает эпоху мутаций воркспейса и маршрутизирует вызов к обработчику инструмента.
    #>
    param([string]$Name, [string]$ArgumentsJson)
    $stateEpoch = 0
    if ($Name -in @('read_file','list_files','search_files','list_symbols','read_symbol','read_imports','read_rules','search','parallel_search')) {
        $stateEpoch = [int]$script:WorkspaceMutationEpoch
    }
    elseif ($Name -in @('maya_command','maya_batch','maya_verify','maya_start','maya_status')) {
        # Maya lifecycle probes observe or resume state managed by the Maya library.
        # They bypass generic exact-repeat accounting; the library owns the single-PID
        # startup state machine and its cumulative deadline.
        $stateEpoch = [int]$script:MayaStateEpoch
    }
    $mayaCodeHash = ''
    $isMayaBatchToolCall = ($Name -in @('maya_batch', 'maya_verify'))
    if ($isMayaBatchToolCall) { $script:ConversationStats.maya_batch_attempts++ }
    if ($Name -eq 'start_process') {
        try {
            $processArgsForType = ConvertFrom-Json -InputObject $ArgumentsJson -ErrorAction Stop
            $processExeForType = [string](Get-ToolArgValue $processArgsForType 'executable' '')
            $isMayaBatchToolCall = [IO.Path]::GetFileName($processExeForType) -match '^(?i:mayapy|mayabatch)\.exe$'
        }
        catch { $isMayaBatchToolCall = $false }
        if ($isMayaBatchToolCall -and $Name -eq 'start_process') { $script:ConversationStats.maya_batch_attempts++ }
    }
    if ($Name -in @('maya_command','maya_batch','maya_verify')) {
        try {
            $mayaPreArgs = ConvertFrom-Json -InputObject $ArgumentsJson -ErrorAction Stop
            $mayaRawCode = [string](Get-ToolArgValue $mayaPreArgs 'code' '')
            $mayaNormalizedCode = $mayaRawCode.Replace("`r`n", "`n").Replace("`r", "`n")
            # 2.7.4: engine is a real schema field only for maya_batch; maya_command
            # has no engine parameter, so including a constant 'mayapy' in its
            # fingerprint was misleading. Include engine only for maya_batch.
            $mayaFingerprintEngine = if ($Name -eq 'maya_batch') { ':' + [string](Get-ToolArgValue $mayaPreArgs 'engine' 'mayapy') } else { '' }
if (-not [string]::IsNullOrWhiteSpace($mayaNormalizedCode)) { $mayaCodeHash = ($Name + $mayaFingerprintEngine + ':e' + [string]$script:MayaStateEpoch + ':' + (Get-HashText -Text $mayaNormalizedCode)) }
            # 2.7.6: success-repeat key (NO epoch) to catch identical successful
            # Maya diagnostics repeated without a scene/state change. The failed-
            # code hash above already includes epoch; this one is epoch-free so a
            # re-run after MayaStateEpoch++ is still recognised as the same code.
            $mayaSuccessKey = ($Name + $mayaFingerprintEngine + ':code:' + (Get-HashText -Text $mayaNormalizedCode))
        }
        catch { }
        if ($mayaCodeHash -and $script:MayaFailedCodeHashes.ContainsKey($mayaCodeHash)) {
            $script:ConversationStats.rejected_tool_calls++
            $script:ConversationStats.maya_repeat_blocks++
            return ("TOOL_REJECTED_MAYA_REPEAT: this is a dispatcher guard, NOT an error or refusal by Maya. This exact Maya Python program already failed or failed its verification in this model run. Do not resend it with a different timeout or cosmetic JSON. Change the diagnostic code and test one different condition, or use maya_status, maya_close + maya_start, or maya_batch. Previous outcome: {0}" -f $script:MayaFailedCodeHashes[$mayaCodeHash])
        }
        # 2.7.6: success-repeat guard. 1-2 identical successful runs OK; 3rd
        # gets a nudge appended; 5th+ rejected to stop pure diagnostic loops.
        if ($mayaSuccessKey -and $script:MayaSuccessCodeCounts.ContainsKey($mayaSuccessKey) -and [int]$script:MayaSuccessCodeCounts[$mayaSuccessKey] -ge 5) {
            $script:ConversationStats.rejected_tool_calls++
            $script:ConversationStats.maya_repeat_blocks++
            return ("TOOL_REJECTED_MAYA_SUCCESS_REPEAT: this is a dispatcher guard, NOT an error or refusal by Maya. This exact Maya Python program already succeeded {0} times without a scene mutation or new verification between runs. Stop repeating identical diagnostics. Either perform a mutation, run a different verification (or use maya_status / maya_batch), or finalize from the evidence collected. CAPTURE HINT: if your intent was a screenshot or a Maya viewport frame, maya_command is the wrong tool - the capture lives in the search tool: search with scope=screen (window=..., expect=...) and scope=maya_shot (alias playblast, expect=...) may be sent as TWO calls in ONE response, then read each PNG back." -f [int]$script:MayaSuccessCodeCounts[$mayaSuccessKey])
        }
    }
    # Stateful Maya lifecycle probes are intentionally exempt from the generic
    # exact-repeat guard. maya_start is Start-or-Resume on one tracked PID;
    # maya_status is a read-only probe. The Maya startup state machine enforces
    # the 40/130/250-second checkpoints, one process, total deadline and cleanup.
    # Exact-code repeat protection for maya_command/maya_batch remains unchanged.
    $isMayaLifecycleProbe = ($Name -in @('maya_start','maya_status','maya_close'))
    # Dispatcher-level tool disable from loop breaker escalation.
    if ($script:LoopDisabledToolName -ne '' -and $Name -eq $script:LoopDisabledToolName) {
        $script:ConversationStats.rejected_tool_calls++
        return ("TOOL_REJECTED: '{0}' is disabled for the rest of this run by the loop breaker (repeated rejected calls). This is a dispatcher limit, NOT an error or refusal by Maya. Use a different tool (for Maya work: maya_status, maya_close + maya_start, maya_batch) or write the final answer." -f $Name)
    }
    $fingerprint = ''
    if (-not $isMayaLifecycleProbe) {
        $fingerprint = Get-ToolFingerprint -Name $Name -Arguments $ArgumentsJson -StateEpoch ([int]$stateEpoch)
        if (-not $script:ToolCallCounts.ContainsKey($fingerprint)) { $script:ToolCallCounts[$fingerprint] = 0 }
        $script:ToolCallCounts[$fingerprint]++
        $repeatLimit = if ($Name -in @('read_file','list_files','search_files','list_symbols','read_symbol','read_imports','read_rules')) { if (Test-TeamWorkAIRulesReadCall -Name $Name -ArgumentsJson $ArgumentsJson) { $ReadRulesRepeatLimit } else { $ReadRepeatLimit } } elseif ($Name -in @('maya_command','maya_batch','maya_verify')) { 100000 } else { 2 }
        if ($script:ToolCallCounts[$fingerprint] -gt $repeatLimit) {
            $script:ConversationStats.rejected_tool_calls++
            if ($repeatLimit -eq $ReadRulesRepeatLimit) {
                return ("RULES_REREAD_LIMIT (attempt {0}): this is a dispatcher allowance limit, not a loop detector verdict. The exact same rules-read call was already executed {0} times (allowed {1}); re-reading identical rules content cannot produce new evidence. Use a different doc/section/path if you need another rule, or write the final answer from the rules already in context." -f $script:ToolCallCounts[$fingerprint], $ReadRulesRepeatLimit)
            }
            return ("TOOL_REJECTED (attempt {0}): this is a dispatcher limit, NOT an error or refusal by Maya. The exact same {1} call was already executed in this run; an identical repeat - including reordered, re-spelled or renamed arguments - cannot produce new evidence and will not be executed again. UNIVERSAL RULE: one intent = one query. Whenever you need data spread across MANY files or objects (all occurrences of a word, all functions/classes, all call sites, all matches of anything), do NOT iterate per-file/per-item calls with cosmetic variations: express the intent as ONE query with whole-scope reach - search_files with regex=true over the whole directory, or search scope=local - or batch all independent lookups in parallel_search in ONE response. For Maya work the different method is maya_status, maya_close + maya_start, or maya_batch. Otherwise stop investigating and write the final answer from the evidence already collected." -f $script:ToolCallCounts[$fingerprint], $Name)
        }
        if ($script:FailedToolCalls.ContainsKey($fingerprint)) {
            if ($Name -eq 'maya_command') { $script:ConversationStats.maya_repeat_blocks++ }
            $script:ConversationStats.rejected_tool_calls++
            return 'TOOL_REJECTED: This exact tool call already failed. This is a dispatcher guard, NOT an error or refusal by Maya. Do not repeat it; choose another method or arguments (for Maya work: maya_status, maya_close + maya_start, maya_batch).'
        }
    }

    $argsObject = $null
    try {
        if ([string]::IsNullOrWhiteSpace($ArgumentsJson)) { $argsObject = [pscustomobject]@{} }
        else { $argsObject = ConvertFrom-Json -InputObject $ArgumentsJson -ErrorAction Stop }
        
        Assert-ToolAllowedInProfile -Name $Name -Arguments $argsObject
        $script:LastReadCoverage = $null
        if ($Name -eq 'maya_start') { $script:ConversationStats.maya_start_attempts++ }
        if ($Name -eq 'maya_command') { $script:ConversationStats.maya_command_attempts++ }
        switch ($Name) {
            'list_files'     { $result = Invoke-ListFilesTool $argsObject }
            'read_file'      { $result = Invoke-ReadFileTool $argsObject }
            'search_files'   { $result = Invoke-SearchFilesTool $argsObject }
            'read_rules'     { $result = Invoke-ReadRulesTool $argsObject }
            'list_symbols'   { $result = Invoke-ListSymbolsTool $argsObject }
            'read_symbol'    { $result = Invoke-ReadSymbolTool $argsObject }
            'read_imports'   { $result = Invoke-ReadImportsTool $argsObject }
            'write_file'     { $result = Invoke-WriteFileTool $argsObject }
            'edit_file'      { $result = Invoke-EditFileTool $argsObject }
            'delete_file'    { $result = Invoke-DeleteFileTool $argsObject }
            'run_powershell' { $result = Invoke-RunPowerShellTool $argsObject }
            'run_cmd'        { $result = Invoke-RunCmdTool $argsObject }
            'start_process'  { $result = Invoke-StartProcessTool $argsObject }
            'http_request'   { $result = Invoke-HttpRequestTool $argsObject }
            'search'         {
                if (-not $script:SearchModuleLoaded) { throw 'SEARCH_MODULE_NOT_LOADED: Search library is not available.' }
                $result = Invoke-TeamWorkAISearch -Params $argsObject
                # Op. 11c плана: тихая фильтрация совпадений под скрытыми/отключёнными
                # правилами. Результат search - строка JSON с Matches[].File; парсим,
                # выкидываем невидимые записи, статус при пустоте -> not_found.
                try {
                    $searchParsed = $null
                    if ($result -is [string] -and -not [string]::IsNullOrWhiteSpace($result)) {
                        $searchParsed = $result | ConvertFrom-Json -ErrorAction Stop
                    }
                    elseif ($result -isnot [string]) { $searchParsed = $result }
                    if ($null -ne $searchParsed -and $null -ne $searchParsed.PSObject.Properties['Matches'] -and $null -ne $searchParsed.Matches) {
                        $visibleMatches = @()
                        foreach ($searchMatch in @($searchParsed.Matches)) {
                            $matchFile = [string](Get-ObjectValue -Object $searchMatch -Name 'File' -Default '')
                            if ([string]::IsNullOrWhiteSpace($matchFile)) { $visibleMatches += $searchMatch; continue }
                            try {
                                if (-not [System.IO.Path]::IsPathRooted($matchFile)) { $matchFull = Join-Path ([string]$script:ActiveWorkspaceRoot) $matchFile }
                                else { $matchFull = $matchFile }
                                $matchFull = [System.IO.Path]::GetFullPath($matchFull)
                            }
                            catch { $visibleMatches += $searchMatch; continue }
                            if ((Get-TeamWorkAIRuleVerdict -FullPath $matchFull) -eq 'visible') { $visibleMatches += $searchMatch }
                        }
                        $searchParsed.Matches = @($visibleMatches)
                        if (@($visibleMatches).Count -eq 0 -and [string]$searchParsed.PSObject.Properties['Status'] -and [string]$searchParsed.Status -eq 'found') {
                            $searchParsed.Status = 'not_found'
                        }
                        $result = $searchParsed
                    }
                }
                catch { }
            }
            'parallel_search' {
                # Параллельный поиск: модель передаёт массив вызовов search.
                # Формат ArgumentsJson: {"calls":[{"Name":"search","ArgumentsJson":"..."},...],"wait_mode":"all"}
                if (-not $script:SearchModuleLoaded) { throw 'SEARCH_MODULE_NOT_LOADED: Search library is not available.' }
                $result = Invoke-ParallelSearchCalls -ArgsObject $argsObject
                # Fix03/P4: diagnostic counters - parallel_search usage. calls =
                # sub-calls executed in parallel; rounds = one per invocation.
                $__psSubCalls = 1
                try { $__psSubCalls = @($argsObject.calls).Count } catch { $__psSubCalls = 1 }
                if ($__psSubCalls -lt 1) { $__psSubCalls = 1 }
                $script:ConversationStats.parallel_search_calls = [int]$script:ConversationStats.parallel_search_calls + $__psSubCalls
                $script:ConversationStats.parallel_search_rounds = [int]$script:ConversationStats.parallel_search_rounds + 1
            }
            default {
                if ($Name -like 'maya_*' -and $script:MayaModuleLoaded) { $result = Invoke-TeamWorkAIMayaTool -Name $Name -Arguments $argsObject }
                else { throw "Unknown tool or optional library unavailable: $Name" }
            }
        }
        if ($null -eq $result) { $normalizedResultText = '' }         elseif ($result -is [string]) { $normalizedResultText = [string]$result }         else { $normalizedResultText = ConvertTo-Json -InputObject $result -Depth 30 -Compress }         $result = Limit-ToolOutput -Text $normalizedResultText
        if ($Name -in @('write_file','edit_file','delete_file','run_powershell','run_cmd','start_process','maya_command','maya_batch','maya_verify')) { $script:WorkspaceMutationEpoch++ }
        if ($Name -in @('write_file','edit_file','delete_file','run_powershell','run_cmd','start_process')) {
            # The environment may have changed: earlier failed Maya diagnostics
            # may legitimately be retried after this point.
            $script:MayaStateEpoch++
        }
        if ($Name -eq 'maya_start') {
            if ($result -match 'MAYA_SESSION=(?:READY|ALREADY_READY)' -and $result -match 'MAYA_PYTHON_PORT_HANDSHAKE=PASSED') {
                $script:ConversationStats.maya_start_successes++
                $script:ConversationStats.maya_handshake_successes++
                $script:MayaStateEpoch++
            }
        }
        if ($Name -eq 'maya_status') {
            if ($result -match 'MAYA_PYTHON_PORT_HANDSHAKE=PASSED') { $script:ConversationStats.maya_handshake_successes++ }
            elseif ($result -match 'MAYA_SESSION=PORT_OPEN_BUT_PYTHON_UNRESPONSIVE') { $script:ConversationStats.maya_handshake_failures++ }
        }
        if (($Name -eq 'start_process' -and $isMayaBatchToolCall) -or $Name -in @('maya_batch','maya_verify')) {
            if ($result -match 'MAYA_COMMAND_EXECUTION=SUCCESS_WITH_WARNINGS|^MAYA_BATCH_EXECUTION=EXIT_CODE_ZERO_WITH_WARNINGS') {
                $script:ConversationStats.maya_batch_successes++
                $script:ConversationStats.maya_batch_warnings++
                if ($mayaSuccessKey) {
                    if (-not $script:MayaSuccessCodeCounts.ContainsKey($mayaSuccessKey)) { $script:MayaSuccessCodeCounts[$mayaSuccessKey] = 0 }
                    $script:MayaSuccessCodeCounts[$mayaSuccessKey]++
                    if ([int]$script:MayaSuccessCodeCounts[$mayaSuccessKey] -eq 3) { $result = $result + "`nMAYA_SUCCESS_REPEAT_GUARD: this exact Maya batch code has now succeeded 3 times. Run a different verification or finalize." }
                }
            }
            elseif ($result -match 'MAYA_COMMAND_EXECUTION=SUCCESS|^MAYA_BATCH_EXECUTION=EXIT_CODE_ZERO') {
                $script:ConversationStats.maya_batch_successes++
                if ($mayaSuccessKey) {
                    if (-not $script:MayaSuccessCodeCounts.ContainsKey($mayaSuccessKey)) { $script:MayaSuccessCodeCounts[$mayaSuccessKey] = 0 }
                    $script:MayaSuccessCodeCounts[$mayaSuccessKey]++
                    if ([int]$script:MayaSuccessCodeCounts[$mayaSuccessKey] -eq 3) { $result = $result + "`nMAYA_SUCCESS_REPEAT_GUARD: this exact Maya batch code has now succeeded 3 times. Run a different verification or finalize." }
                }
            }
        }
        if ($Name -eq 'maya_command') {
            if ($result -match 'MAYA_COMMAND_EXECUTION=SUCCESS(?:_WITH_WARNINGS)?(?:\r?\n|$)') {
                $script:ConversationStats.maya_command_executed++
                # 2.7.6: success-repeat tracking. Nudge at the 3rd identical success.
                if ($mayaSuccessKey) {
                    if (-not $script:MayaSuccessCodeCounts.ContainsKey($mayaSuccessKey)) { $script:MayaSuccessCodeCounts[$mayaSuccessKey] = 0 }
                    $script:MayaSuccessCodeCounts[$mayaSuccessKey]++
                    if ([int]$script:MayaSuccessCodeCounts[$mayaSuccessKey] -eq 3) {
                        $result = $result + "`nMAYA_SUCCESS_REPEAT_GUARD: this exact Maya command has now succeeded 3 times without a scene mutation between runs. Repeating it again will not add evidence. Either perform a mutation, run a different verification, or finalize."
                    }
                }
            }
            if ($result -match 'MAYA_COMMAND_EXECUTION=SUCCESS_WITH_WARNINGS') { $script:ConversationStats.maya_command_warnings++ }
        }
        if ($Name -in @('maya_command','maya_batch','maya_verify')) {
            if ($result -match '(?m)^MAYA_VERIFICATION=FAILED\r?$') {
                $script:ConversationStats.maya_verification_failed++
                if ($mayaCodeHash) { $script:MayaFailedCodeHashes[$mayaCodeHash] = 'explicit Maya scene verification returned FAILED' }
            }
            else {
                if ($result -match 'MAYA_COMMAND_EXECUTION=SUCCESS(?:_WITH_WARNINGS)?(?:\r?\n|$)') {
                    # Clean execution without a failed verification: the scene or
                    # plugin state may have changed, so earlier failed Maya
                    # diagnostics may legitimately be retried after this point.
                    $script:MayaStateEpoch++
                }
                # v2.7.11: привязка к началу строки обязательна. Без ^...$ regex
                # матчится внутри футера IMPORTANT=...unless MAYA_VERIFICATION=
                # MODEL_ASSERTION_PASSED... и засчитывает PASS каждой успешной
                # команде независимо от реального статуса верификации.
                if ($result -match '(?m)^MAYA_VERIFICATION=(?:MODEL_ASSERTION_)?PASSED\r?$') { $script:ConversationStats.maya_verification_passed++ }
                elseif ($result -match '(?m)^MAYA_VERIFICATION=NOT_ASSERTED\r?$') { $script:ConversationStats.maya_verification_not_asserted++ }
            }
        }
        # Мягкий нудж против использования maya_command как
        # "читалки". NOT_ASSERTED без поля checks в RESULT_JSON означает, что
        # команда печатала данные, но не проверяла сцену. После 3 таких команд
        # подряд добавляем подсказку прямо в результат.
        if ($Name -eq 'maya_command') {
            if ($result -match '(?m)^MAYA_VERIFICATION=NOT_ASSERTED\r?$' -and $result -notmatch '"checks"') {
                $script:MayaNoVerifyStreak = [int]$script:MayaNoVerifyStreak + 1
                if ($script:MayaNoVerifyStreak -ge 3) {
                    $result += "`nMAYA_TOOL_USAGE_HINT: последние " + $script:MayaNoVerifyStreak + " maya_command вернули данные без проверки сцены. Печать исходников или списков - это диагностика, а не верификация. Внутри maya_command вызови twa.check('имя', actual, expected).done('итог') для инструментальной проверки реального состояния сцены."
                }
            } else { $script:MayaNoVerifyStreak = 0 }
        }
        if ($Name -like 'maya_*') { $null = Update-MayaStateNote -Name $Name -Text ([string]$result) }
            # Мост-лог Maya - каждое реальное обращение к Maya-инструментам
            # (что послано и что Maya ответила) попадает в maya_bridge.log каталога модели.
            if ($script:MayaModuleLoaded) {
                $__mayaBridgeResponse = $normalizedResultText
                if ([string]::IsNullOrWhiteSpace($__mayaBridgeResponse) -and $result -is [string]) { $__mayaBridgeResponse = [string]$result }
                Write-MayaBridgeLog -Tool $Name -ArgumentsObject $argsObject -ResponseText $__mayaBridgeResponse
            }
            $null = Register-ToolEvidenceProgress -Name $Name -Result $result -Coverage $script:LastReadCoverage
        Write-ToolLog -Kind 'tool' -Name $Name -Arguments $argsObject -Result $result
        return $result
    }
    catch {
        $errorText = $_.Exception.Message
        # Мост-лог Maya - исключения Maya-инструментов тоже попадают
        # в maya_bridge.log с классом ERROR (точная причина сбоя из Maya).
        if ($Name -like 'maya_*' -and $script:MayaModuleLoaded) {
            Write-MayaBridgeLog -Tool $Name -ArgumentsObject $argsObject -ResponseText ('EXCEPTION: ' + $errorText) -Severity 'ERROR'
        }
        $mayaExecutionUncertain = $false
        if ($Name -eq 'maya_command' -and $null -ne $script:ActiveMayaSession -and $script:ActiveMayaSession.PSObject.Properties.Name -contains 'ExecutionUncertain') {
            $mayaExecutionUncertain = [bool]$script:ActiveMayaSession.ExecutionUncertain
        }
        $mayaExecutionReachedPort = ($Name -eq 'maya_command' -and ($mayaExecutionUncertain -or $errorText -match 'MAYA_PYTHON_EXCEPTION|MAYA_REPORTED_ERROR|MAYA_COMMAND_TIMEOUT|MAYA_PROCESS_EXITED|MAYA_RESPONSE_INVALID_JSON|MAYA_RESPONSE_ID_MISMATCH|MAYA_RESPONSE_SCHEMA_INVALID'))
        $mayaPathBlocked = ($Name -in @('maya_command','maya_batch','maya_verify') -and $errorText -match 'MAYA_EXTERNAL_PATH_BLOCKED|MAYA_NETWORK_PATH_BLOCKED')
        if ($Name -notin @('maya_command','maya_batch','maya_verify','maya_start','maya_status') -or $mayaExecutionReachedPort -or $mayaPathBlocked -or ($Name -in @('maya_batch','maya_verify') -and $errorText -match 'MAYA_BATCH_(PYTHON_EXCEPTION|REPORTED_ERROR|PROCESS_FAILED|PROCESS_TIMEOUT|RESULT_MISSING|RESULT_INVALID|IDENTITY_MISMATCH|RESULT_SCHEMA_INVALID)|MAYA_VERIFY_')) { if ($fingerprint) { $script:FailedToolCalls[$fingerprint] = $true } }
        if ($Name -eq 'maya_start') { $script:ConversationStats.maya_start_failures++ }
        if (($Name -eq 'start_process' -and $isMayaBatchToolCall) -or $Name -in @('maya_batch','maya_verify')) {
            $script:ConversationStats.maya_batch_failures++
            if ($errorText -match 'MAYA_BATCH_PROCESS_TIMEOUT_OR_STILL_RUNNING') { $script:ConversationStats.maya_batch_timeouts++ }
        }
        if ($Name -in @('maya_command','maya_batch','maya_verify')) {
            if ($mayaPathBlocked) { $script:ConversationStats.maya_path_blocks++ }
            if ($Name -in @('maya_batch','maya_verify') -and $errorText -match 'MAYA_WRITE_GUARD_BLOCKED') { $script:ConversationStats.maya_batch_write_guard_failures++ }
        }
        if ($Name -eq 'maya_command') {
            if ($mayaCodeHash -and ($mayaExecutionReachedPort -or $mayaPathBlocked)) { $script:MayaFailedCodeHashes[$mayaCodeHash] = $errorText.Substring(0, [Math]::Min(500, $errorText.Length)) }
            if ($errorText -match 'MAYA_PYTHON_EXCEPTION') { $script:ConversationStats.maya_python_errors++ }
            elseif ($errorText -match 'MAYA_REPORTED_ERROR') { $script:ConversationStats.maya_reported_errors++ }
            elseif ($errorText -match 'MAYA_COMMAND_TIMEOUT') { $script:ConversationStats.maya_timeouts++ }
            elseif ($errorText -match 'MAYA_CONNECT_TIMEOUT|MAYA_CONNECT|MAYA_SESSION|MAYA_PORT|MAYA_PROCESS|MAYA_RESPONSE|MAYA_IDENTITY|MAYA_START_FAILED|MAYA_PORT_HANDSHAKE_FAILED') { $script:ConversationStats.maya_connection_errors++ }
        }
        if ($Name -in @('maya_batch','maya_verify') -and $mayaCodeHash -and ($mayaPathBlocked -or $errorText -match 'MAYA_(?:PYTHON_EXCEPTION|REPORTED_ERROR)|MAYA_BATCH_(?:PROCESS_FAILED|PROCESS_TIMEOUT_OR_STILL_RUNNING|RESULT_MISSING|RESULT_INVALID_JSON|IDENTITY_MISMATCH|RESULT_SCHEMA_INVALID)|MAYA_VERIFY_')) {
            $script:MayaFailedCodeHashes[$mayaCodeHash] = $errorText.Substring(0, [Math]::Min(500, $errorText.Length))
        }
        if ($Name -in @('maya_start','maya_status') -and $errorText -match 'MAYA_PORT_HANDSHAKE|MAYA_COMMAND_TIMEOUT|MAYA_STARTUP_FATAL_HANDSHAKE|MAYA_RESPONSE_') { $script:ConversationStats.maya_handshake_failures++ }
        if ($Name -in @('maya_start','maya_status') -and $errorText -match 'MAYA_CONNECT|MAYA_PORT_IN_USE|MAYA_IDENTITY_CHECK_FAILED|MAYA_PROCESS_EXITED|MAYA_STARTUP_PORT_OWNER') { $script:ConversationStats.maya_connection_errors++ }
        if ($Name -eq 'maya_start' -and $errorText -match 'MAYA_STARTUP_TIMEOUT') { $script:ConversationStats.maya_timeouts++ }
        $result = 'TOOL_ERROR: ' + $errorText
        if ($Name -like 'maya_*') { $null = Update-MayaStateNote -Name $Name -Text ([string]$result) }
        $null = Register-ToolEvidenceProgress -Name $Name -Result $result -Coverage $null
        Write-ToolLog -Kind 'tool_error' -Name $Name -Arguments $argsObject -Result $result
        return $result
    }
}

# ================ SHARED CORE FUNCTIONS (required without Run) ==============
# Called from core tools and from library mode, where TeamWorkAI.Run.ps1 is
# NOT loaded: Update-LibraryAnchorNote (read_imports), Update-MayaStateNote
# (maya_* dispatch inside Invoke-AgentTool), and the workspace-integrity trio
# (post-shell gate of run_powershell / run_cmd / start_process). Moved
# verbatim from below the old seam; never move them into TeamWorkAI.Run.ps1.
# ============================ WORKSPACE INTEGRITY (T7) =============================
$script:WorkspaceIntegrityBaseline = $null
$script:WorkspaceUnknownChangeCalls = 0   # FIXMUT07122026: diagnostic counter of unattributed call-window changes.

function Get-WorkspaceIntegrityManifest {
    param([string]$Workspace, [switch]$Light)
    $map = @{}
    $workspaceFull = Get-NormalizedFullPath -Path $Workspace
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($workspaceFull)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try { $entries = @(Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop) }
        catch { continue }
        foreach ($entry in $entries) {
            $rel = $entry.FullName.Substring($workspaceFull.Length).TrimStart([char[]]@('\', '/'))
            if (Test-GeneratedRelativePath -RelativePath $rel) { continue }
            if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($entry.PSIsContainer) { $stack.Push($entry.FullName); continue }
            $normalizedRel = $rel.Replace('/', '\').TrimStart('\')
            if ($normalizedRel -ieq 'tmp' -or $normalizedRel.StartsWith('tmp\', [StringComparison]::OrdinalIgnoreCase)) { continue }
            if (Test-ExcludedRelativePath -RelativePath $rel) { continue }
            try {
                $hash = $null
                if (-not $Light) { $hash = Get-FileHashSafe -Path $entry.FullName }
                # FIXMUT07122026: MTime/Length enable fast light snapshots per shell call.
                # MTime is diagnostic only and never proves authorship of a change.
                $map[$rel.ToLowerInvariant()] = @{ Hash = $hash; Relative = $rel; MTime = $entry.LastWriteTimeUtc.Ticks; Length = $entry.Length }
            }
            catch { }
        }
    }
    return $map
}

function Initialize-WorkspaceIntegrityBaseline {
    param([string]$Workspace)
    if ($RunProfile -eq 'act') { $script:WorkspaceIntegrityBaseline = $null; return }
    $script:WorkspaceIntegrityBaseline = Get-WorkspaceIntegrityManifest -Workspace $Workspace
    Write-ActivityEvent -Actor dispatcher -Kind integrity_baseline -Message ('Captured baseline workspace integrity manifest: {0} files outside tmp/.' -f $script:WorkspaceIntegrityBaseline.Count)
}

function Compare-WorkspaceLightManifests {
    # FIXMUT07122026: fast delta between two light manifests (MTime/Length only).
    # MTime-only touches with unchanged content are filtered later by hash checks.
    param($Before, $After)
    $modified = New-Object System.Collections.Generic.List[string]
    $deleted = New-Object System.Collections.Generic.List[string]
    $added = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Before) { $Before = @{} }
    if ($null -eq $After) { $After = @{} }
    foreach ($key in $Before.Keys) {
        $entry = $Before[$key]
        if (-not $After.ContainsKey($key)) { $deleted.Add($entry.Relative); continue }
        $cur = $After[$key]
        if (($entry.MTime -ne $cur.MTime) -or ($entry.Length -ne $cur.Length)) { $modified.Add($entry.Relative) }
    }
    foreach ($key in $After.Keys) {
        if (-not $Before.ContainsKey($key)) { $added.Add($After[$key].Relative) }
    }
    return [pscustomobject]@{ Modified = $modified; Deleted = $deleted; Added = $added }
}

function Test-ShellCommandHasMutationOps {
    # FIXMUT07122026: non-throwing probe mirroring Assert-ShellMutationAllowed
    # detection (AST + textual patterns). Returns $true when the command declares
    # write/mutation operations. Classification only: the Assert remains the sole
    # pre-execution enforcement point.
    param(
        [string]$Command,
        [string[]]$Arguments
    )
    $fullText = ($Command + ' ' + ($Arguments -join ' ')).Trim()
    if ([string]::IsNullOrWhiteSpace($fullText)) { return $false }
    $mutationDetected = $false
    if ($Command -imatch 'powershell') {
        $mutationCmdlets = @('Set-Content', 'Add-Content', 'Remove-Item', 'Copy-Item',
            'Move-Item', 'New-Item', 'Clear-Content', 'Tee-Object',
            'Out-File', 'Stop-Process')
        try {
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($fullText, [ref]$tokens, [ref]$errors)
            if ($null -ne $ast) {
                $commands = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
                foreach ($cmd in $commands) {
                    $cmdName = $null
                    try { $cmdName = $cmd.GetCommandName() } catch { }
                    if ([string]::IsNullOrWhiteSpace($cmdName)) {
                        if ($cmd.CommandElements.Count -gt 0) {
                            $first = [string]$cmd.CommandElements[0]
                            $cmdName = $first.Trim([char[]]@([char]34, [char]39))
                        }
                    }
                    if (-not [string]::IsNullOrWhiteSpace($cmdName)) {
                        foreach ($mutCmd in $mutationCmdlets) {
                            if ($cmdName -ieq $mutCmd) { $mutationDetected = $true; break }
                        }
                    }
                    if ($mutationDetected) { break }
                }
            }
        }
        catch { }
    }
    if (-not $mutationDetected) {
        $mutationPatterns = @(
            '\bSet-Content\b', '\bAdd-Content\b', '\bRemove-Item\b', '\bCopy-Item\b',
            '\bMove-Item\b', '\bNew-Item\b', '\bClear-Content\b', '\bTee-Object\b',
            '\bOut-File\b', '\bStop-Process\b', '\btaskkill\b',
            '\bmkdir\b', '\bdel\b', '\berase\b', '\bcopy\b', '\bmove\b', '\bren\b', '\brename\b',
            '\[IO\.File\]::WriteAll', '\[IO\.File\]::AppendAll', '\[IO\.File\]::Create',
            '\[IO\.File\]::Move', '\[IO\.File\]::Delete', '\[IO\.File\]::Copy',
            '\[System\.IO\.File\]::WriteAll', '\[System\.IO\.File\]::AppendAll',
            '\[System\.IO\.File\]::Create', '\[System\.IO\.File\]::Move',
            '\[System\.IO\.File\]::Delete', '\[System\.IO\.File\]::Copy',
            # Mirrors the Assert-ShellMutationAllowed rule - the old
            # '\b>[>\s]' missed `cmd > file` (no word boundary before '>').
            '(?<![<>])>{1,2}(?!&)(?!=)\s', '\b>>\b', '\b\d+>(?!&)[>&\s]'
        )
        foreach ($pat in $mutationPatterns) {
            if ($fullText -match $pat) { $mutationDetected = $true; break }
        }
    }
    return $mutationDetected
}

function Test-WorkspaceIntegrityAfterShell {
    # FIXMUT07122026: reworked change attribution. Three snapshots are compared:
    #   baseline  - taken once at run start (full manifest with hashes);
    #   $Before   - light snapshot taken immediately before this shell call;
    #   after     - light snapshot taken now, after the call finished.
    # Returns $null (clean/external) or [pscustomobject]@{ Verdict; Message;
    # Modified; Deleted; Added } with Verdict one of:
    #   external_or_earlier - differs from baseline but NOT inside this call
    #                         window: user/editor/sync changed files earlier.
    #                         Logged, baseline rolled forward, model NOT
    #                         blamed, work continues. Returned as $null so
    #                         nothing reaches the model.
    #   unknown_during_call - content changed inside the call window while the
    #                         command declared no write operations: author
    #                         UNKNOWN (a child interpreter started by the
    #                         command could still write). Diagnostic warning
    #                         appended to the tool output; model NOT stopped.
    #   violation           - content changed inside the call window and the
    #                         command DID declare write operations (the Assert
    #                         let them through as tmp/-only): attributed to
    #                         the executed tool run; model stopped.
    # MTime-only touches with unchanged content are dropped by hash checks.
    # MTime never proves authorship; it only narrows the detection window.
    param(
        [string]$ToolName,
        $Before,
        [switch]$DeclaredReadOnly
    )
    if ($RunProfile -eq 'act') { return $null }
    if ($null -eq $script:WorkspaceIntegrityBaseline) { return $null }
    if ($null -eq $Before) { $Before = $script:WorkspaceIntegrityBaseline }
    $after = Get-WorkspaceIntegrityManifest -Workspace $script:ActiveWorkspaceRoot -Light
    $baseline = $script:WorkspaceIntegrityBaseline
    $callDelta = Compare-WorkspaceLightManifests -Before $Before -After $after
    $baseDelta = Compare-WorkspaceLightManifests -Before $baseline -After $after
    $confirmed = New-Object System.Collections.Generic.List[string]
    $confirmedKinds = @{}
    foreach ($kind in @('Modified', 'Deleted', 'Added')) {
        foreach ($rel in $callDelta.$kind) {
            if ($kind -eq 'Deleted') { $confirmed.Add($rel); $confirmedKinds[$rel] = 'deleted'; continue }
            $key = $rel.ToLowerInvariant()
            $currentHash = $null
            try { $currentHash = Get-FileHashSafe -Path (Join-Path $script:ActiveWorkspaceRoot $rel) } catch { }
            if ($kind -eq 'Added' -and -not $baseline.ContainsKey($key)) {
                if ($null -ne $currentHash) { $confirmed.Add($rel); $confirmedKinds[$rel] = 'added' }
                continue
            }
            if ($baseline.ContainsKey($key)) {
                if ($null -eq $currentHash -or $currentHash -ne $baseline[$key].Hash) { $confirmed.Add($rel); $confirmedKinds[$rel] = 'modified' }
            } else {
                $confirmed.Add($rel); $confirmedKinds[$rel] = 'modified'
            }
        }
    }
    if ($confirmed.Count -eq 0) {
        if (($baseDelta.Modified.Count + $baseDelta.Deleted.Count + $baseDelta.Added.Count) -gt 0) {
            # Changed vs baseline, but nothing changed during this specific call:
            # external or earlier change (user, editor, sync). Never blame the model.
            Write-ActivityEvent -Actor dispatcher -Kind integrity_external_change -Message ('Workspace changed outside tmp/ between baseline and {0}, but not during this call (modified={1}, deleted={2}, added={3}). Baseline rolled forward. Attribution: EXTERNAL_OR_EARLIER, ACTOR_UNKNOWN.' -f $ToolName, $baseDelta.Modified.Count, $baseDelta.Deleted.Count, $baseDelta.Added.Count)
            Write-ConversationEvent -Event 'workspace_change_external_or_earlier' -Round ([int]$script:CurrentRoundNumber) -Data @{ tool = $ToolName; actor = 'ACTOR_UNKNOWN'; modified = @($baseDelta.Modified); deleted = @($baseDelta.Deleted); added = @($baseDelta.Added) }
            $script:WorkspaceIntegrityBaseline = Get-WorkspaceIntegrityManifest -Workspace $script:ActiveWorkspaceRoot
        }
        return $null
    }
    $modList = New-Object System.Collections.Generic.List[string]
    $delList = New-Object System.Collections.Generic.List[string]
    $addList = New-Object System.Collections.Generic.List[string]
    foreach ($rel in $confirmed) {
        switch ($confirmedKinds[$rel]) {
            'deleted' { $delList.Add($rel) }
            'added' { $addList.Add($rel) }
            default { $modList.Add($rel) }
        }
    }
    $changedSummary = ('modified={0}, deleted={1}, added={2}' -f $modList.Count, $delList.Count, $addList.Count)
    if (-not $DeclaredReadOnly) {
        # The executed command declared write operations (allowed pre-execution
        # as tmp/-only targets), and files outside tmp/ changed inside the call
        # window: attribute the change to the executed tool run.
        $parts = New-Object System.Collections.Generic.List[string]
        $parts.Add(('WORKSPACE_MUTATION_DETECTED: shell tool {0} changed files outside tmp/ during execution ({1}). Attribution: MODEL_TOOL, because the executed command declared write operations and the change fell inside the call window.' -f $ToolName, $changedSummary))
        if ($modList.Count -gt 0) { $parts.Add(('MODIFIED ({0}): {1}' -f $modList.Count, (($modList | Select-Object -First 20) -join ', '))) }
        if ($delList.Count -gt 0) { $parts.Add(('DELETED ({0}): {1}' -f $delList.Count, (($delList | Select-Object -First 20) -join ', '))) }
        if ($addList.Count -gt 0) { $parts.Add(('ADDED ({0}): {1}' -f $addList.Count, (($addList | Select-Object -First 20) -join ', '))) }
        $parts.Add('This violates the DEV/AUDIT contract: mutations are allowed only under tmp/. Model work stopped.')
        Write-ActivityEvent -Actor dispatcher -Kind integrity_violation -Message ('Attributed workspace mutation after {0}: {1}.' -f $ToolName, $changedSummary)
        Write-ConversationEvent -Event 'workspace_mutation_detected' -Round ([int]$script:CurrentRoundNumber) -Data @{ tool = $ToolName; actor = 'MODEL_TOOL'; modified = @($modList); deleted = @($delList); added = @($addList) }
        return [pscustomobject]@{ Verdict = 'violation'; Message = ($parts -join "`n"); Modified = @($modList); Deleted = @($delList); Added = @($addList) }
    }
    # Command declared no write operations, yet files changed during the call:
    # author unknown, so the model is neither accused nor stopped.
    $script:WorkspaceUnknownChangeCalls++
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add('WORKSPACE_CHANGE_DETECTED')
    $parts.Add(('Detection point: {0}. The executed command declared no write operations.' -f $ToolName))
    $parts.Add(('Changed outside tmp/ during this call: {0}.' -f $changedSummary))
    if ($modList.Count -gt 0) { $parts.Add(('MODIFIED ({0}): {1}' -f $modList.Count, (($modList | Select-Object -First 20) -join ', '))) }
    if ($delList.Count -gt 0) { $parts.Add(('DELETED ({0}): {1}' -f $delList.Count, (($delList | Select-Object -First 20) -join ', '))) }
    if ($addList.Count -gt 0) { $parts.Add(('ADDED ({0}): {1}' -f $addList.Count, (($addList | Select-Object -First 20) -join ', '))) }
    $parts.Add('Change attribution: UNKNOWN')
    $parts.Add('Possible sources: user/editor, external synchronization (Google Drive or similar), another application, or a child interpreter started by the command.')
    $parts.Add('No evidence currently establishes that the model modified these files. Investigation continues; write only under tmp/.')
    Write-ActivityEvent -Actor dispatcher -Kind integrity_unknown_change -Message ('Unattributed workspace change inside call window of {0}: {1}. ACTOR_UNKNOWN; model not stopped.' -f $ToolName, $changedSummary)
    Write-ConversationEvent -Event 'workspace_change_unknown' -Round ([int]$script:CurrentRoundNumber) -Data @{ tool = $ToolName; actor = 'ACTOR_UNKNOWN'; modified = @($modList); deleted = @($delList); added = @($addList); total_unknown_calls = $script:WorkspaceUnknownChangeCalls }
    return [pscustomobject]@{ Verdict = 'unknown_during_call'; Message = ($parts -join "`n"); Modified = @($modList); Deleted = @($delList); Added = @($addList) }
}

# ACT-profile read-only scope. pybm/, dll/ and hash/ are read-only in every
# profile (Assert-WorkspaceMutationAllowed READ_ONLY_DIR), so their manifest
# must stay identical across one shell call. __pycache__ is intentionally NOT
# tracked here: running Python regenerates it as a normal side effect, while
# explicit writes to __pycache__ are blocked by Assert-ShellMutationAllowed.
function Get-ReadOnlyDirsManifest {
    param([string]$Workspace)
    $map = @{}
    $workspaceFull = Get-NormalizedFullPath -Path $Workspace
    foreach ($dirName in @('pybm', 'dll', 'hash')) {
        $dirFull = Join-Path $workspaceFull $dirName
        if (-not (Test-Path -LiteralPath $dirFull -PathType Container)) { continue }
        try { $files = @(Get-ChildItem -LiteralPath $dirFull -Recurse -File -Force -ErrorAction Stop) }
        catch { continue }
        foreach ($file in $files) {
            $rel = $file.FullName.Substring($workspaceFull.Length).TrimStart([char[]]@('\', '/'))
            if ($rel -match '(?i)(^|[\\/])__pycache__([\\/]|$)') { continue }
            if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            try {
                $hash = Get-FileHashSafe -Path $file.FullName
                $map[$rel.ToLowerInvariant()] = @{ Hash = $hash; Relative = $rel }
            }
            catch { }
        }
    }
    return $map
}

function Test-ReadOnlyDirsAfterShell {
    param(
        [hashtable]$Before,
        [string]$ToolName
    )
    if ($RunProfile -ne 'act') { return $null }
    if ($null -eq $Before) { return $null }
    $current = Get-ReadOnlyDirsManifest -Workspace $script:ActiveWorkspaceRoot
    $modified = New-Object System.Collections.Generic.List[string]
    $deleted = New-Object System.Collections.Generic.List[string]
    $added = New-Object System.Collections.Generic.List[string]
    foreach ($key in $Before.Keys) {
        $entry = $Before[$key]
        if (-not $current.ContainsKey($key)) { $deleted.Add($entry.Relative) }
        elseif ($entry.Hash -ne $current[$key].Hash) { $modified.Add($entry.Relative) }
    }
    foreach ($key in $current.Keys) {
        if (-not $Before.ContainsKey($key)) { $added.Add($current[$key].Relative) }
    }
    if (($modified.Count + $deleted.Count + $added.Count) -eq 0) { return $null }
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add(('READ_ONLY_DIR_MUTATION_DETECTED: shell tool {0} changed read-only directories (pybm/, dll/, hash/) in act profile. Model work stopped.' -f $ToolName))
    if ($modified.Count -gt 0) { $parts.Add(('MODIFIED ({0}): {1}' -f $modified.Count, (($modified | Select-Object -First 20) -join ', '))) }
    if ($deleted.Count -gt 0) { $parts.Add(('DELETED ({0}): {1}' -f $deleted.Count, (($deleted | Select-Object -First 20) -join ', '))) }
    if ($added.Count -gt 0) { $parts.Add(('ADDED ({0}): {1}' -f $added.Count, (($added | Select-Object -First 20) -join ', '))) }
    $parts.Add('pybm/, dll/ and hash/ are read-only in all profiles; write only under tmp/.')
    Write-ActivityEvent -Actor dispatcher -Kind integrity_violation -Message ('Read-only dirs mutated after {0}: modified={1}, deleted={2}, added={3}.' -f $ToolName, $modified.Count, $deleted.Count, $added.Count)
    Write-ConversationEvent -Event 'workspace_mutation_detected' -Round ([int]$script:CurrentRoundNumber) -Data @{ tool = $ToolName; modified = @($modified); deleted = @($deleted); added = @($added) }
    return ($parts -join "`n")
}

function Update-LibraryAnchorNote {
    # Sticky-note renderer (same pattern as Update-MayaStateNote). The block
    # is injected into SESSION MEMORY by Update-CompactedMemoryMessage, so it
    # survives compaction. The note is RUN-WIDE: one block for the whole run.
    # file:line is provenance, not alias scope: this project executes modules
    # into one shared global namespace, so entry-file aliases are valid
    # everywhere. The MAYA ALIASES line is a conflict-checked run-wide view.
    $maxFiles = 6
    $maxChars = 750
    if ($null -eq $script:LibraryAnchors -or $script:LibraryAnchors.Count -eq 0) { $script:LibraryAnchorNote = ''; return '' }
    $byAlias = @{}
    foreach ($fileRecord in $script:LibraryAnchors.Values) {
        foreach ($item in @($fileRecord.Items)) {
            if ($item.Class -ne 'maya') { continue }
            if (-not $byAlias.ContainsKey($item.Alias)) { $byAlias[$item.Alias] = [System.Collections.Generic.List[object]]::new() }
            $byAlias[$item.Alias].Add([pscustomobject]@{ Display = $item.Display; Where = ($fileRecord.Path + ':' + $item.Line) })
        }
    }
    $globalParts = [System.Collections.Generic.List[string]]::new()
    foreach ($alias in @($byAlias.Keys | Sort-Object)) {
        $occurrences = @($byAlias[$alias])
        $distinct = @($occurrences | ForEach-Object { $_.Display } | Select-Object -Unique)
        if ($distinct.Count -eq 1) { $globalParts.Add(($alias + '=' + $distinct[0])) }
        else {
            $conflict = @($occurrences | ForEach-Object { $_.Display + '@' + $_.Where } | Select-Object -Unique -First 3) -join ' | '
            $globalParts.Add(($alias + '=CONFLICT(' + $conflict + ')'))
        }
        if ($globalParts.Count -ge 10) { break }
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $used = 0
    if ($globalParts.Count -gt 0) {
        $globalLine = 'MAYA ALIASES (run-wide candidates; provenance below): ' + ($globalParts -join ' ')
        if ($globalLine.Length -gt 240) { $globalLine = $globalLine.Substring(0, 237) + '...' }
        $lines.Add($globalLine)
        $used += $globalLine.Length + 1
    }
    $fileLinesAdded = 0
    $ordered = @($script:LibraryAnchors.Values | Sort-Object -Property @{ Expression = { [int]$_.Priority }; Descending = $true }, @{ Expression = { [int]$_.LastTouch }; Descending = $true })
    foreach ($fileRecord in $ordered) {
        if ($fileLinesAdded -ge $maxFiles) { break }
        $segments = [System.Collections.Generic.List[string]]::new()
        $keyItems = @($fileRecord.Items | Where-Object { $_.Class -in @('maya','unresolved','project') } | Sort-Object -Property Line | Select-Object -First 12)
        foreach ($item in $keyItems) { $segments.Add(('{0}@{1}={2}' -f $item.Alias, $item.Line, $item.Display)) }
        $starItems = @($fileRecord.Items | Where-Object { $_.Class -eq 'star' } | Sort-Object -Property Line | Select-Object -First 4)
        foreach ($item in $starItems) { $segments.Add($item.Display) }
        $stdlibItems = @($fileRecord.Items | Where-Object { $_.Class -eq 'stdlib' })
        if ($stdlibItems.Count -gt 0) {
            $names = @($stdlibItems | ForEach-Object { $(if ($_.Alias -ne $_.Target) { '{0}({1})' -f $_.Target, $_.Alias } else { $_.Target }) } | Select-Object -Unique -First 14)
            $segments.Add('stdlib: ' + ($names -join ' '))
        }
        $memberItems = @($fileRecord.Items | Where-Object { $_.Class -eq 'member' } | Sort-Object -Property Line | Select-Object -First 8)
        if ($memberItems.Count -gt 0) { $segments.Add('members: ' + (($memberItems | ForEach-Object { $_.Display }) -join ' ')) }
        if ($segments.Count -eq 0) { continue }
        $line = $fileRecord.Path + ': ' + ($segments -join '; ')
        if ($line.Length -gt 280) { $line = $line.Substring(0, 277) + '...' }
        if (($used + $line.Length + 1) -gt $maxChars) { break }
        $lines.Add($line)
        $used += $line.Length + 1
        $fileLinesAdded++
    }
    if ($lines.Count -eq 0) { $script:LibraryAnchorNote = ''; return '' }
    $script:LibraryAnchorNote = 'LIBRARY ANCHORS (import-derived, run-wide; file:line is provenance, not alias scope; verify before relying):' + "`n" + ($lines -join "`n")
    return $script:LibraryAnchorNote
}

function Update-MayaStateNote {
    param([string]$Name, [string]$Text)
    $keep = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @($Text -split "`r?`n")) {
    $trim = $line.Trim()
    if ($trim -match '^(MAYA_SESSION=|MAYA_STARTUP_|MAYA_CONNECTION=|MAYA_COMMAND_EXECUTION=|MAYA_VERIFICATION=|MAYA_PYTHON_PORT_HANDSHAKE=|STATE=|STAGE=|PID=|PORT=|INSTALLATION=|ERROR=|TOOL_ERROR:)') {
    if ($trim.Length -gt 200) { $trim = $trim.Substring(0,200) + '...' }
    $keep.Add($trim)
    }
    if ($keep.Count -ge 6) { break }
    }
    $summary = if ($keep.Count -gt 0) { $keep -join '; ' } else { ($Text -replace '[\r\n]+',' ').Trim() }
    if ($summary.Length -gt 400) { $summary = $summary.Substring(0,400) + '...' }
    $script:MayaStateNote = ('MAYA STATE (last {0} on port {1}): {2}' -f $Name, $script:ActiveMayaPort, $summary)
    return $script:MayaStateNote
}

# ========================= LIBRARY HOST / RUN FORK ==========================
# Library mode (TEAMWORKAI_LIB_MODE=1): this file was dot-sourced by
# TeamWorkAI Search.ps1 (direct run or parallel invoker worker). The Search
# module is already in memory in that scenario and must NOT be dot-sourced
# again, and the model run (TeamWorkAI.Run.ps1) must NOT be loaded. Only the
# library host state below is initialized, then control returns to Search.ps1.
# Normal mode: hand control to TeamWorkAI.Run.ps1 (dot-source, shared scope;
# never '&' - a child scope would hide core functions and variables from Run).
# The whole fork sits inside try/finally so run-end cleanup (Maya session
# close, instance mutex release/dispose) keeps its original guarantees.
try {
    $script:CanonicalRoot = Get-CanonicalDirectory -Path $Root
    $script:InstanceMutex = New-Object System.Threading.Mutex($false, 'Local\TeamWorkAI_Router_8080')
    if ($script:LibMode) {
        # Search.ps1 is the dot-sourcing host here: its functions are already
        # loaded and its dispatcher reads this flag, so set it instead of
        # re-dot-sourcing 'TeamWorkAI Search.ps1' (which would re-run the
        # whole module body inside itself).
        $script:SearchModuleLoaded = $true
        $script:SearchLoadError = $null
    if ($null -eq $script:CanonicalRoot) { $script:CanonicalRoot = Get-CanonicalDirectory -Path $Root }
    if ($null -eq $script:ActiveWorkspaceRoot) { $script:ActiveWorkspaceRoot = [string]$script:CanonicalRoot }
    if ($null -eq $script:WorkspaceRoot) { $script:WorkspaceRoot = [string]$script:CanonicalRoot }
    if ($null -eq $script:StackPresetInfo) { $script:StackPresetInfo = Get-StackPreset -Name $StackPreset }
    if ([string]::IsNullOrWhiteSpace($script:EffectiveTaskText)) { $script:EffectiveTaskText = [string]$Task }
    if ([string]::IsNullOrWhiteSpace($script:RunId)) { $script:RunId = 'LIB-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6)) }
    # TWAI-RUNTIME-ROOT1: lib-телеметрия через конструктор (схема v2).
    if ($null -eq $script:RuntimeDir) { $script:RuntimeDir = Get-TeamWorkAILibRoot -WorkspaceRootPath ([string]$script:ActiveWorkspaceRoot) }
    if ($null -eq $script:ModelOutputDir) { $script:ModelOutputDir = [string]$script:RuntimeDir }
    if ($null -eq $script:BackupRoot) { $script:BackupRoot = Get-TeamWorkAIBackupsRoot -WorkspaceRootPath ([string]$script:ActiveWorkspaceRoot) }
    if ($null -eq $script:ProgressEvidenceSignatures) { $script:ProgressEvidenceSignatures = @{} }
    if ($null -eq $script:ReadCoverageByFile) { $script:ReadCoverageByFile = @{} }
    if ($null -eq $script:ConversationStats) { $script:ConversationStats = @{ unverified_pass_claims = 0 } }
    if ($null -eq $script:RoundNovelEvidenceCount) { $script:RoundNovelEvidenceCount = 0 }
    if ($null -eq $script:CurrentRoundNovelEvidence) { $script:CurrentRoundNovelEvidence = $false }
    if ($null -eq $script:ErrorClassCounts) { $script:ErrorClassCounts = @{} }
    if ($null -eq $script:TaskReadCounts) { $script:TaskReadCounts = @{} }
    if ($null -eq $script:MayaSessions) { $script:MayaSessions = @{} }
    if ($null -eq $script:MayaFailedCodeHashes) { $script:MayaFailedCodeHashes = @{} }
    if ($null -eq $script:MayaSuccessCodeCounts) { $script:MayaSuccessCodeCounts = @{} }
    if ($null -eq $script:OutOfStackReads) { $script:OutOfStackReads = @{} }
    if ($null -eq $script:RunDeadline) { $script:RunDeadline = (Get-Date).AddMinutes(5) }
    $libLogStamp = if ([string]::IsNullOrWhiteSpace($script:RunId)) { (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6)) } else { [string]$script:RunId }
    # П15: телеметрия lib-режима перенесена из системного %TEMP% внутрь
    # проекта - в RuntimeDir (tmp/teamworkai/lib), чтобы логи прогона
    # оставались в рабочем дереве и были доступны для разбора.
    $script:ActiveModelOutput = Join-Path ([string]$script:RuntimeDir) ('lib-' + $libLogStamp)
    if (-not (Test-Path -LiteralPath $script:ActiveModelOutput)) { New-Item -ItemType Directory -Path $script:ActiveModelOutput -Force | Out-Null }
    if ($null -eq $script:ActiveWorkspaceTempDir) { $script:ActiveWorkspaceTempDir = Join-Path $script:ActiveModelOutput 'temp' }
    $script:ActiveToolLogPath = Join-Path $script:ActiveModelOutput 'tool-log.jsonl'
    $script:ActiveConversationPath = Join-Path $script:ActiveModelOutput 'conversation.jsonl'
    if (-not (Test-Path -LiteralPath ([string]$script:RuntimeDir))) { New-Item -ItemType Directory -Path ([string]$script:RuntimeDir) -Force | Out-Null }
    $script:ActivityEnabled = $false
    $script:ActivityConsoleEnabled = $false
    return
    }
    else {
        # TWAI-CHAT-TELEMETRY1: включить зеркало консоли ДО загрузки Run.ps1,
        # чтобы были захвачены все строки раннера (диспетчер, раунды, [CHAT]).
        Enable-TeamWorkAIConsoleTee
        . (Join-Path $PSScriptRoot 'TeamWorkAI.Run.ps1')
    }
}
finally {
    try {
        if ($script:MayaModuleLoaded -and $MayaCloseOnModelEnd -and $script:MayaSessions.Count -gt 0) { Close-AllTeamWorkAIMayaSessions -Reason 'run_end_safety' }
    } catch { }
    if ($script:MutexAcquired -and $script:InstanceMutex) {
        try { $script:InstanceMutex.ReleaseMutex() } catch { }
        $script:MutexAcquired = $false
    }
    if ($script:InstanceMutex) {
        try { $script:InstanceMutex.Dispose() } catch { }
        $script:InstanceMutex = $null
    }
}
