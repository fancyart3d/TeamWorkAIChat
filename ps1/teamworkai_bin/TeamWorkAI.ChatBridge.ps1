#requires -Version 5.1
# Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root

<#
.SYNOPSIS
    Shared file-based bridge between TeamWorkAI Chat and the active model runner.
.DESCRIPTION
    The browser process is the only writer of chat_inbox.jsonl.
    The model-runner process is the only writer of chat_delivery.jsonl and
    chat_run_state.json. Each model has its own output directory and queue.
    TWAI-CHAT-CONTROL1: the browser is the only writer of chat_control.jsonl
    (run-level control commands: interrupt / stop); the runner is the only reader.
#>

if ($script:TeamWorkAIChatBridgeLoaded) {
    return
}

$script:TeamWorkAIChatBridgeLoaded = $true
$script:TeamWorkAIChatBridgeVersion = '3.6.0'
$script:TeamWorkAIChatBridgeUtf8 = [System.Text.UTF8Encoding]::new($false)
$script:TeamWorkAIChatBridgeMaxReadBytes = 2097152
$script:TeamWorkAIChatBridgeState = $null

function Initialize-TeamWorkAIChatBridge {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RunDir,
        [Parameter(Mandatory = $true)]
        [string]$RunId,
        [Parameter(Mandatory = $true)]
        [string]$Model
    )

    $fullRunDir = [System.IO.Path]::GetFullPath($RunDir).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $mustReset = $true

    if ($null -ne $script:TeamWorkAIChatBridgeState) {
        $current = $script:TeamWorkAIChatBridgeState
        $samePath = [string]::Equals([string]$current.RunDir, $fullRunDir, [StringComparison]::OrdinalIgnoreCase)
        $sameRun = [string]::Equals([string]$current.RunId, $RunId, [StringComparison]::Ordinal)
        $sameModel = [string]::Equals([string]$current.Model, $Model, [StringComparison]::OrdinalIgnoreCase)
        $mustReset = -not ($samePath -and $sameRun -and $sameModel)
    }

    if ($mustReset) {
        $script:TeamWorkAIChatBridgeState = @{
            RunDir = $fullRunDir
            RunId = $RunId
            Model = $Model
            DirectoryModel = (Split-Path -Leaf $fullRunDir)
            InboxOffset = [long]0
            IncludedIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            AwaitingAckIds = [System.Collections.Generic.List[string]]::new()
        }
    }

    return $script:TeamWorkAIChatBridgeState
}

function Read-TeamWorkAIChatInboxDelta {
    [CmdletBinding()]
    param()

    if ($null -eq $script:TeamWorkAIChatBridgeState) {
        return @()
    }

    $state = $script:TeamWorkAIChatBridgeState
    # Операция 5 плана PLAN-Chat-UserMessages-Inbox: мост читает inbox уровня
    # прогона (родитель каталога модели); запись доставляется по фильтру
    # send_mode / models ниже. Смена модели по-прежнему сбрасывает состояние
    # (RunDir меняется), offset перестраивается с начала.
    $runRoot = Split-Path -Parent $state.RunDir
    $path = Join-Path $runRoot 'chat_inbox.jsonl'
    if (-not [System.IO.File]::Exists($path)) {
        return @()
    }

    $stream = $null
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $length = [long]$stream.Length
        if ($length -lt [long]$state.InboxOffset) {
            $state.InboxOffset = [long]0
        }

        $start = [long]$state.InboxOffset
        $available = $length - $start
        if ($available -le 0) {
            return @()
        }

        $take = [int][Math]::Min([double]$available, [double]$script:TeamWorkAIChatBridgeMaxReadBytes)
        [void]$stream.Seek($start, [System.IO.SeekOrigin]::Begin)
        $buffer = New-Object byte[] ($take)
        $totalRead = 0
        while ($totalRead -lt $take) {
            $readNow = $stream.Read($buffer, $totalRead, $take - $totalRead)
            if ($readNow -le 0) {
                break
            }
            $totalRead += $readNow
        }

        if ($totalRead -le 0) {
            return @()
        }

        $lastNewline = -1
        for ($i = $totalRead - 1; $i -ge 0; $i--) {
            if ($buffer[$i] -eq 10) {
                $lastNewline = $i
                break
            }
        }

        if ($lastNewline -lt 0) {
            return @()
        }

        $completeByteCount = $lastNewline + 1
        $state.InboxOffset = $start + $completeByteCount
        $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $completeByteCount)
        $lines = $text -split "`n"
        $records = [System.Collections.Generic.List[object]]::new()

        foreach ($rawLine in $lines) {
            $line = [string]$rawLine
            if ($line.EndsWith("`r")) {
                $line = $line.Substring(0, $line.Length - 1)
            }
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }

            try {
                $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop
            }
            catch {
                Write-Verbose ('CHAT_BRIDGE_INVALID_INBOX_LINE: ' + $_.Exception.Message)
                continue
            }

            $messageId = [string]$record.message_id
            $recordRunId = [string]$record.run_id
            $recordModel = [string]$record.model
            $messageText = [string]$record.text

            if ([string]::IsNullOrWhiteSpace($messageId) -or
                [string]::IsNullOrWhiteSpace($recordRunId) -or
                [string]::IsNullOrWhiteSpace($recordModel) -or
                [string]::IsNullOrWhiteSpace($messageText)) {
                continue
            }

            # Каталог запуска называется outName = RunId + '-' + RunProfile
            # (TeamWorkAI.Run.ps1: $outName = $script:RunId + '-' + $RunProfile),
            # а Chat выводит run_id из имени каталога. Раннер передаёт канонический
            # $script:RunId. Принимаем оба варианта: точное совпадение либо имя
            # с суффиксом профиля строго после границы '-'.
            $runIdMatches = [string]::Equals($recordRunId, [string]$state.RunId, [StringComparison]::Ordinal) -or
                $recordRunId.StartsWith(([string]$state.RunId + '-'), [StringComparison]::Ordinal)
            if (-not $runIdMatches) {
                continue
            }
            # Операция 5 плана PLAN-Chat-UserMessages-Inbox: фильтр по send_mode
            # (решение 2). current/auto (и legacy без поля) доставляются только
            # каталогу текущей модели (Get-SafeName); all/model доставляются
            # отмеченным моделям, пустой models = "все модели" (legacy-совместимость).
            $sendMode = 'auto'
            $sendModeProp = $record.PSObject.Properties['send_mode']
            if ($null -ne $sendModeProp -and -not [string]::IsNullOrWhiteSpace([string]$sendModeProp.Value)) {
                $sendMode = [string]$sendModeProp.Value
            }
            if ($sendMode -eq 'all' -or $sendMode -eq 'model') {
                $deliverToAll = $true
                $targeted = $false
                $modelsProp = $record.PSObject.Properties['models']
                if ($null -ne $modelsProp -and $null -ne $modelsProp.Value) {
                    $recordModels = @($modelsProp.Value | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                    if ($recordModels.Count -gt 0) {
                        $deliverToAll = $false
                        foreach ($recordModelName in $recordModels) {
                            if ([string]::Equals($recordModelName, [string]$state.Model, [StringComparison]::OrdinalIgnoreCase)) {
                                $targeted = $true
                                break
                            }
                        }
                    }
                }
                if ((-not $deliverToAll) -and (-not $targeted)) {
                    continue
                }
            }
            elseif (-not [string]::Equals($recordModel, [string]$state.DirectoryModel, [StringComparison]::OrdinalIgnoreCase)) {
                # The output directory uses Get-SafeName, so compare against its leaf name.
                continue
            }

            $records.Add($record)
        }

        return $records.ToArray()
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

# TWAI-CHAT-CONTROL1: команды управления чата (interrupt/stop) в chat_control.jsonl
# уровня прогона (родитель каталога модели). Пишет только сервер чата
# (TeamWorkAI.Chat.ps1), читает только раннер. Симметрично chat_inbox.jsonl:
# tail-чтение с офсетом, устойчивость к усечению файла (ротация), фильтр по
# run_id, опциональный фильтр по каталогу текущей модели и по времени создания.
$script:TeamWorkAIChatBridgeControlState = $null

function Read-TeamWorkAIChatControlCommands {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ControlPath,
        [string]$RunId = '',
        [string]$ModelDirLeaf = '',
        [datetime]$MinCreatedUtc = [datetime]::MinValue
    )

    $records = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrWhiteSpace($ControlPath) -or -not [System.IO.File]::Exists($ControlPath)) {
        return @()
    }

    if ($null -eq $script:TeamWorkAIChatBridgeControlState -or
        -not [string]::Equals([string]$script:TeamWorkAIChatBridgeControlState.Path, $ControlPath, [StringComparison]::OrdinalIgnoreCase)) {
        $script:TeamWorkAIChatBridgeControlState = @{
            Path   = $ControlPath
            Offset = [long]0
        }
    }
    $state = $script:TeamWorkAIChatBridgeControlState

    $stream = $null
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($ControlPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $length = [long]$stream.Length
        if ($length -lt [long]$state.Offset) {
            # Файл усечён или пересоздан (ротация) - читаем заново с начала.
            $state.Offset = [long]0
        }

        $start = [long]$state.Offset
        $available = $length - $start
        if ($available -le 0) {
            return @()
        }

        $take = [int][Math]::Min([double]$available, [double]$script:TeamWorkAIChatBridgeMaxReadBytes)
        [void]$stream.Seek($start, [System.IO.SeekOrigin]::Begin)
        $buffer = New-Object byte[] ($take)
        $totalRead = 0
        while ($totalRead -lt $take) {
            $readNow = $stream.Read($buffer, $totalRead, $take - $totalRead)
            if ($readNow -le 0) {
                break
            }
            $totalRead += $readNow
        }

        if ($totalRead -le 0) {
            return @()
        }

        $lastNewline = -1
        for ($i = $totalRead - 1; $i -ge 0; $i--) {
            if ($buffer[$i] -eq 10) {
                $lastNewline = $i
                break
            }
        }

        if ($lastNewline -lt 0) {
            # Неполная строка в хвосте - не продвигаем офсет, дождёмся дописки.
            return @()
        }

        $completeByteCount = $lastNewline + 1
        $state.Offset = $start + $completeByteCount
        $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $completeByteCount)
        $lines = $text -split "`n"

        foreach ($rawLine in $lines) {
            $line = [string]$rawLine
            if ($line.EndsWith("`r")) {
                $line = $line.Substring(0, $line.Length - 1)
            }
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }

            try {
                $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop
            }
            catch {
                Write-Verbose ('CHAT_BRIDGE_INVALID_CONTROL_LINE: ' + $_.Exception.Message)
                continue
            }

            $action = [string]$record.action
            if ($action -ne 'interrupt' -and $action -ne 'stop') {
                continue
            }

            # Фильтр по run_id: команда должна принадлежать этому прогону.
            # Имя каталога запуска может нести суффикс профиля (RunId + '-' + RunProfile).
            $recordRunId = [string]$record.run_id
            if (-not [string]::IsNullOrWhiteSpace($RunId) -and -not [string]::IsNullOrWhiteSpace($recordRunId)) {
                $runIdMatches = [string]::Equals($recordRunId, $RunId, [StringComparison]::Ordinal) -or
                    $recordRunId.StartsWith(([string]$RunId + '-'), [StringComparison]::Ordinal)
                if (-not $runIdMatches) {
                    continue
                }
            }

            # Фильтр по каталогу модели: команда адресована той модели, чья
            # сессия была активна в чате в момент нажатия. Не даёт "зависшей"
            # команде остановить следующую модель того же прогона.
            if (-not [string]::IsNullOrWhiteSpace($ModelDirLeaf)) {
                $recordModel = [string]$record.model
                if ([string]::IsNullOrWhiteSpace($recordModel) -or
                    -not [string]::Equals($recordModel, $ModelDirLeaf, [StringComparison]::OrdinalIgnoreCase)) {
                    continue
                }
            }

            $commandCreatedUtc = [datetime]::MinValue
            $createdText = [string]$record.created_utc
            if (-not [string]::IsNullOrWhiteSpace($createdText)) {
                try {
                    $commandCreatedUtc = [datetime]::Parse($createdText, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
                }
                catch {
                    $commandCreatedUtc = [datetime]::MinValue
                }
            }
            if ($commandCreatedUtc -lt $MinCreatedUtc) {
                continue
            }

            $records.Add($record)
        }

        return $records.ToArray()
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}


# TWAI-CHAT-LEDGER1 (шаг S1 плана PLAN-ChatSessionLifecycle): tombstone'ы
# удалённых сообщений из chat_ledger.jsonl (<RuntimeRoot>\chat\). Мост сверяется
# с реестром перед инъекцией: удалённые сообщения НЕ попадают в контекст модели.
function Get-TeamWorkAIChatLedgerDeletedIds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RuntimeRoot
    )
    $deletedIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    try {
        $ledgerPath = Join-Path (Join-Path $RuntimeRoot 'chat') 'chat_ledger.jsonl'
        if (-not [System.IO.File]::Exists($ledgerPath)) { return $deletedIds }
        $ledgerShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $ledgerStream = [System.IO.File]::Open($ledgerPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $ledgerShare)
        try {
            $ledgerReader = New-Object System.IO.StreamReader($ledgerStream, [System.Text.Encoding]::UTF8)
            while ($null -ne ($ledgerLine = $ledgerReader.ReadLine())) {
                if ([string]::IsNullOrWhiteSpace($ledgerLine)) { continue }
                try {
                    $ledgerRecord = ConvertFrom-Json -InputObject $ledgerLine -ErrorAction Stop
                    $kindProp = $ledgerRecord.PSObject.Properties['kind']
                    if ($null -eq $kindProp -or [string]$kindProp.Value -ne 'delete') { continue }
                    $delIdProp = $ledgerRecord.PSObject.Properties['message_id']
                    if ($null -ne $delIdProp -and -not [string]::IsNullOrWhiteSpace([string]$delIdProp.Value)) {
                        [void]$deletedIds.Add([string]$delIdProp.Value)
                    }
                } catch { }
            }
        }
        finally { $ledgerStream.Dispose() }
    }
    catch { }
    return $deletedIds
}

function Add-TeamWorkAIChatMessagesToContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.List[object]]$Messages,
        [Parameter(Mandatory = $true)]
        [string]$RunDir,
        [Parameter(Mandatory = $true)]
        [string]$RunId,
        [Parameter(Mandatory = $true)]
        [string]$Model
    )

    $null = Initialize-TeamWorkAIChatBridge -RunDir $RunDir -RunId $RunId -Model $Model
    # TWAI-CHAT-LEDGER1: RuntimeRoot = три уровня выше каталога модели
    # (<RuntimeRoot>\runs\<outName>\<model>); tombstone'ы из ledger.
    $ledgerDeletedIds = $null
    try {
        $twaiRunRootDir = Split-Path -Parent ([string]$RunDir)
        if (-not [string]::IsNullOrWhiteSpace($twaiRunRootDir)) {
            $twaiRuntimeRootDir = Split-Path -Parent (Split-Path -Parent $twaiRunRootDir)
            if (-not [string]::IsNullOrWhiteSpace($twaiRuntimeRootDir)) {
                $ledgerDeletedIds = Get-TeamWorkAIChatLedgerDeletedIds -RuntimeRoot $twaiRuntimeRootDir
            }
        }
    } catch { $ledgerDeletedIds = $null }
    $records = @(Read-TeamWorkAIChatInboxDelta)
    if ($records.Count -eq 0) {
        return @()
    }

    $addedIds = [System.Collections.Generic.List[string]]::new()
    foreach ($record in $records) {
        $messageId = [string]$record.message_id
        $messageText = [string]$record.text

        if ([string]::IsNullOrWhiteSpace($messageId) -or [string]::IsNullOrWhiteSpace($messageText)) {
            continue
        }
        if ($script:TeamWorkAIChatBridgeState.IncludedIds.Contains($messageId)) {
            continue
        }
        # TWAI-CHAT-LEDGER1: сообщение удалено в чате - инъекция отменяется,
        # событие дублируется в conversation.jsonl (телеметрия синхронизирована).
        if ($null -ne $ledgerDeletedIds -and $ledgerDeletedIds.Contains($messageId)) {
            if (Get-Command -Name 'Write-ConversationEvent' -ErrorAction SilentlyContinue) {
                try { Write-ConversationEvent -Event 'chat_message_deleted' -Round 0 -Data @{ message_id = $messageId; stage = 'injection_cancelled' } } catch { }
            }
            continue
        }

        # Append a genuine OpenAI-compatible user message to the live context.
        $Messages.Add(@{
            role = 'user'
            content = $messageText
        })

        [void]$script:TeamWorkAIChatBridgeState.IncludedIds.Add($messageId)
        $script:TeamWorkAIChatBridgeState.AwaitingAckIds.Add($messageId)
        $addedIds.Add($messageId)
    }

    return $addedIds.ToArray()
}

function Confirm-TeamWorkAIChatMessagesDelivered {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RunDir,
        [Parameter(Mandatory = $true)]
        [string]$RunId,
        [Parameter(Mandatory = $true)]
        [string]$Model,
        [int]$Round = 0
    )

    $null = Initialize-TeamWorkAIChatBridge -RunDir $RunDir -RunId $RunId -Model $Model
    $state = $script:TeamWorkAIChatBridgeState
    if ($state.AwaitingAckIds.Count -eq 0) {
        return @()
    }

    $now = [DateTime]::UtcNow.ToString('o')
    $lines = [System.Collections.Generic.List[string]]::new()
    $ids = @($state.AwaitingAckIds.ToArray())

    foreach ($messageId in $ids) {
        $event = [ordered]@{
            schema = 1
            event = 'delivery'
            status = 'delivered'
            message_id = $messageId
            run_id = $RunId
            model = $Model
            round = [int]$Round
            delivered_utc = $now
        }
        $lines.Add((ConvertTo-Json -InputObject $event -Depth 4 -Compress))
    }

    $path = Join-Path $state.RunDir 'chat_delivery.jsonl'
    $payload = ($lines -join "`n") + "`n"
    $bytes = $script:TeamWorkAIChatBridgeUtf8.GetBytes($payload)
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, $share)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
    }
    finally {
        $stream.Dispose()
    }

    $state.AwaitingAckIds.Clear()
    return $ids
}

function Set-TeamWorkAIChatRunState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RunDir,
        [Parameter(Mandatory = $true)]
        [string]$RunId,
        [Parameter(Mandatory = $true)]
        [string]$Model,
        [ValidateSet('running', 'finished')]
        [string]$Status,
        [string]$FinalStatus = '',
        [int]$Round = 0
    )

    $fullRunDir = [System.IO.Path]::GetFullPath($RunDir)
    $null = [System.IO.Directory]::CreateDirectory($fullRunDir)
    $path = Join-Path $fullRunDir 'chat_run_state.json'
    $tempPath = $path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    $record = [ordered]@{
        schema = 1
        run_id = $RunId
        model = $Model
        status = $Status
        final_status = $FinalStatus
        round = [int]$Round
        updated_utc = [DateTime]::UtcNow.ToString('o')
    }
    $json = ConvertTo-Json -InputObject $record -Depth 4 -Compress
    $bytes = $script:TeamWorkAIChatBridgeUtf8.GetBytes($json)

    $stream = [System.IO.File]::Open($tempPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
    }
    finally {
        $stream.Dispose()
    }

    try {
        if ([System.IO.File]::Exists($path)) {
            [System.IO.File]::Replace($tempPath, $path, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($tempPath, $path)
        }
    }
    finally {
        if ([System.IO.File]::Exists($tempPath)) {
            [System.IO.File]::Delete($tempPath)
        }
    }

    return [pscustomobject]$record
}
