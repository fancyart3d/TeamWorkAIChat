#requires -Version 5.1
# Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
<#
TeamWorkAI Search.ps1
Version 3.6.0
Unified search module: local files, installed libraries, portion scan,
site whitelist, web search, and page reader (read_url).
Dot-sourced by TeamWorkAI.ps1 during preflight.

Что нового в 3.6.0 (единая версия проекта):
- Все маркеры версий ps1/teamworkai_bin приведены к 3.6.0: шапки файлов,
  $script:Version, версии модулей (run.json), заголовок чата v3.6.0.

Что нового в 2.9.0 (universal-web-instruments, универсальный веб-поиск):
- Категорийные источники с When-гейтом: BingNews (серверная выдача Bing
  News) и CBRDaily (JSON ЦБ, Valute.USD/EUR/CNY) - по живым пробам
  2026-12-21; опрашиваются только при релевантном запросе.
- Доменные рецепты Get-TeamWorkAISearchDomainRecipe в Evidence Search-Sites:
  билеты (aviasales /routes/<IATA1>/<IATA2> SSR), погода (yandex pogoda SSR,
  open-meteo 2 шага), валюты (cbr-xml-daily JSON), новости + универсальная
  лестница запроса.
- Детектор SPA-оболочки Test-TeamWorkAISearchSpaShell: крупный HTML с
  пустым видимым текстом -> пометка SPA_SHELL в read_url с шагами
  (SSR-подстраница, нативный эндпоинт, XHR из HTML, честный отказ);
  флаг кэшируется (readspa|<url>).

Что нового в 2.8.3 (native-search-relevance, универсальный нативный поиск):
- Реестр нативов по универсальному чек-листу (teamworkai.md 9.5): имя
  параметра берется из <form>/opensearch самого сайта - anekdot.ru переведен
  на ?query={q}&rubrika=all (ранее ?q= сервер игнорировал и отдавалась
  страница навигации байт-в-байт для любых запросов); otvet.mail.ru и
  pikabu.ru исключены - живые пробы показали отсутствие серверной выдачи
  (SPA-оболочка / фид популярного).
- Парсер ConvertFrom-TeamWorkAISearchNativeSearch: навигация (nav/header/
  footer/aside + шумовые контейнеры по class/id) вырезается ДО сбора якорей;
  релевантность по ЦЕЛЫМ словам запроса (score = число разных слов,
  strict = мин(2, числу слов)); strict идут первыми по score, контентные
  помечаются "(без слов запроса)"; префиксы слов больше не используются.
- Search-Sites: поле Tier (strict|content) в Matches; hitSources
  (maxHitSources=3) считается ТОЛЬКО по strict - нативный джанк больше
  не глушит универсальные источники (погода, авиабилеты, версии ПО):
  кириллический запрос теперь опрашивает 8+ источников (было 3 и обрыв).
  Фикс двойного счётчика nativeAdded.

Что нового в 2.8.2 (web-search-hardening):
- Цепочка кодировки в GET: BOM -> Content-Type charset -> meta charset
  -> строгий UTF-8 -> эвристика windows-1251 -> UTF-8 с пометкой
  (ConvertFrom-TeamWorkAISearchBytesToText); Charset попадает в результат.
- Анти-бот детектор тела (Test-TeamWorkAISearchSuspectBody): тело <100 байт
  или заглушка блокировки -> один повтор с расширенными браузерными
  заголовками, иначе флаг Suspect и нота в Evidence read_url.
- Фикс Remove-TeamWorkAISearchHtmlTagBlock: пропуск нешумового тега и
  незакрытого контейнера сохраняет пропущенный контент (раньше страницы
  без шумовых class/id читались хвостом - баг 63-символьного окна).
- Нативные поисковые эндпоинты (Kind=native: anekdot.ru, otvet.mail.ru,
  pikabu) фолбэком Search-Sites при меньше чем 3 совпадениях; парсер
  ConvertFrom-TeamWorkAISearchNativeSearch (ссылки + префиксы слов query).
- Wikipedia-ru поднят в топ-10 реестра; Wikipedia и Wikipedia-Extract
  пропускаются для кириллических запросов (пустые ответы en.wikipedia).
- Счётчики diag.log: charset_used, antibot_retry, segments, native_search.
- http_request (TeamWorkAI.ps1): браузерные заголовки по умолчанию
  (модельские в приоритете), та же цепочка кодировки, повтор GET/HEAD,
  префикс SUSPECTED_ANTIBOT в ответе.

Что нового в 2.8.1 (усиление очистки от мусора):
- Схема инструмента search теперь объявляет scope=read_url и параметр url;
  двухшаговый workflow описан прямо в description (раньше модель видела
  подсказку только в Evidence, а enum схемы read_url не содержал).
- http_request (TeamWorkAI.ps1) превращает HTML-ответы в читаемый текст,
  ре-декодирует тело строгим UTF-8, если в Content-Type нет charset, и
  чистит HTML-простыни ошибок в catch (обрезка до 2000 символов).
- Убран мёртвый фолбэк web/auto на Search-Web -> 127.0.0.1:8080/api/v1/search
  (404 + HTML шёл в Evidence как "Сырой ответ"). Интернет-покрытие держит
  SearXNG - первый источник белого списка Search-Sites.
- Диагностика (счётчики формата, фрагменты тел источников, не-JSON ответы)
  пишется в tmp/teamworkai/search/diag.log (фолбэк - temp), а не в Evidence.
- Bing: href декодируется из HTML-сущностей ДО разворота ck/a-редиректа
  (раньше &u=a1 не матчился - модель получала ссылки-редиректы).
- Белый список: HackerNews, Reddit (распаковка data + permalink),
  Wikipedia-ru.

Что нового в 2.8.0 (очистка поиска от мусора):
- Двухэтапный поиск. Этап 1: search(scope=sites|web) возвращает компактный
  список ссылок (заголовок + сниппет). Этап 2: search(scope=read_url,
  url="...", query="...") скачивает выбранную страницу и возвращает
  ОЧИЩЕННЫЙ текст вместо сырого HTML/JSON.
- read_url: вырезаются script/style/head, nav/aside/footer/header,
  рекламные и навигационные контейнеры по class/id, HTML-комментарии и
  сами теги; остаётся основной текст 2000..40000 знаков (по умолчанию
  12000). JSON разворачивается в пары "путь: значение".
- Умное окно при обрезке: начало страницы + фрагмент вокруг совпадения
  с query (Get-TeamWorkAISearchSmartWindow); кэш хранит полный очищенный
  текст, поэтому повторный вызов с другим query не качает страницу заново.
- Новый источник SearXNG (локальный docker-агрегатор, env
  TEAMWORKAI_SEARXNG_URL, по умолчанию http://127.0.0.1:8888) - первый
  в белом списке; Search-Web пробует его до устаревшего роутера 8080.
- Новый источник Wikipedia-Extract: чистый plaintext статей Wikipedia.
- Search-Sites при AllowInternet=false больше не блокируется целиком:
  остаются локальные источники (SearXNG) при включённом AllowLocalNetwork.
- В Evidence найденных результатов sites/web добавлена подсказка модели
  о двухэтапном поиске через read_url.
#>

# ============================ STATE VARIABLES ==============================
param(
    [string]$ToolName,
    [string]$ArgumentsJson,
    [string]$ArgumentsBase64
)

$script:SearchTokensSpent = 0
$script:SearchFilesRead = 0
$script:SearchLastMatches = @()
$script:SearchLastAnchor = $null
$script:SearchCache = @{}
$script:SearchServerDownUntil = $null
# Адаптивный диспетчер источников: состояние здоровья источников белого
# списка и локального роутера (счётчики неудач, кулдауны, подсказки).
$script:SearchSourceHealth = @{}
# П5 (бывший P3-4): счётчики сбоев формата ответов источников в
# диагностике источников. Накапливаются за сессию, сбрасываются при
# смене модели (Reset-TeamWorkAISearchModelState). Не блокируют ничего -
# только видимость сбоев схемы, разметки и пустых ответов.
$script:SearchSourceSchemaFailures = 0
$script:SearchSourceMarkupFailures = 0
$script:SearchSourceEmptyResponses = 0
# Версия модуля для module_versions в run.json.
$script:SearchModuleVersion = '3.6.0'

# Лимит кэша поиска: без него кэш растёт неограниченно за долгую сессию.
# При переполнении удаляется самая старая запись (FIFO-порядок добавления).
$script:SearchCacheMaxSize = 64
$script:SearchCacheOrder = New-Object 'System.Collections.Generic.List[string]'

function Set-TeamWorkAISearchCacheEntry {
    param(
        [string]$Key,
        [object]$Value
    )
    if (-not $script:SearchCache) { $script:SearchCache = @{} }
    if (-not $script:SearchCache.ContainsKey($Key)) {
        $script:SearchCacheOrder.Add($Key)
    }
    $script:SearchCache[$Key] = $Value
    while ($script:SearchCacheOrder.Count -gt [int]$script:SearchCacheMaxSize) {
        $oldest = $script:SearchCacheOrder[0]
        $script:SearchCacheOrder.RemoveAt(0)
        $script:SearchCache.Remove($oldest)
    }
}

# ============================ CLEAR CONTEXT ================================
function Clear-TeamWorkAISearchContext {
    $script:SearchTokensSpent = 0
    $script:SearchFilesRead = 0
    $script:SearchLastMatches = @()
    $script:SearchLastAnchor = $null
    # Принудительный [GC]::Collect() удалён -
    # остановка всего процесса ради сброса контекста поиска избыточна.
    if ($script:ActivityEnabled) {
        Write-ActivityEvent -Actor dispatcher -Kind search -Message 'Контекст поиска очищен: результат не найден, токены сброшены.'
    }
}

# Сброс состояния поиска между моделями. Без этого "независимый"
# аудит может тихо использовать кэш поиска, состояние источников и диагностику
# сети, оставшиеся от предыдущей модели.
function Reset-TeamWorkAISearchModelState {
    param([string]$ModelName)

    $script:SearchTokensSpent = 0
    $script:SearchFilesRead = 0
    $script:SearchLastMatches = @()
    $script:SearchLastAnchor = $null

    $script:SearchCache = @{}
    $script:SearchCacheOrder = New-Object 'System.Collections.Generic.List[string]'

    $script:SearchSourceHealth = @{}
    $script:SearchSourceSchemaFailures = 0
    $script:SearchSourceMarkupFailures = 0
    $script:SearchSourceEmptyResponses = 0
    $script:SearchServerDownUntil = $null

    $script:NetworkDiagnosisCache = $null
    $script:SearchActiveModel = [string]$ModelName
}

# Разделение политики локальной сети и интернета.
function Test-TeamWorkAISearchLocalUri {
    param([string]$Uri)
    try {
        $parsed = [System.Uri]$Uri
        $uriHost = $parsed.Host
        if ($uriHost -match '^(?i)localhost$') { return $true }
        if ($uriHost -eq '127.0.0.1' -or $uriHost -eq '::1') { return $true }
        if ($parsed.IsLoopback) { return $true }
        return $false
    }
    catch { return $false }
}

function Get-TeamWorkAISearchNetworkPolicyState {
    # Возвращает @{ Local = bool; Internet = bool } с учётом env-переопределений
    # из параллельных runspaces (там скоуп TeamWorkAI.ps1 недоступен).
    $internetRaw = [string]$env:TEAMWORKAI_ALLOW_INTERNET
    if ([string]::IsNullOrWhiteSpace($internetRaw)) { $internetRaw = [string]$AllowInternet }
    $localRaw = [string]$env:TEAMWORKAI_ALLOW_LOCAL_NETWORK
    if ([string]::IsNullOrWhiteSpace($localRaw)) { $localRaw = [string]$AllowLocalNetwork }
    $toBool = { param($v) (-not [string]::IsNullOrWhiteSpace([string]$v)) -and (([string]$v -eq 'True') -or ([string]$v -eq '1')) }
    return @{
        Internet = (& $toBool $internetRaw)
        Local    = (& $toBool $localRaw)
    }
}

function Assert-TeamWorkAISearchNetworkPolicy {
    # Единая сетевая политика для HTTP-запросов поиска:
    # локальный endpoint - по AllowLocalNetwork, внешний - по AllowInternet.
    param([string]$Uri)
    $policy = Get-TeamWorkAISearchNetworkPolicyState
    if (Test-TeamWorkAISearchLocalUri -Uri $Uri) {
        if (-not $policy.Local) {
            return 'NETWORK_POLICY_DENIED: local network endpoints are disabled by AllowLocalNetwork.'
        }
    }
    else {
        if (-not $policy.Internet) {
            return 'NETWORK_POLICY_DENIED: internet access is disabled by AllowInternet.'
        }
    }
    return $null
}

# Локальный helper границы пути (Search может загружаться в
# изолированном runspace, где Test-PathInside главной библиотеки недоступен).
function Test-TeamWorkAISearchPathInside {
    param(
        [string]$Candidate,
        [string]$Base
    )
    try {
        $c = [System.IO.Path]::GetFullPath($Candidate)
        $b = [System.IO.Path]::GetFullPath($Base)
        $bTrim = $b.TrimEnd('\', '/')
        if ($c.TrimEnd('\', '/') -ieq $bTrim) { return $true }
        if (-not $c.StartsWith($bTrim + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        return $true
    }
    catch { return $false }
}

# Разрешённые корни локальной документации библиотек.
# Заполняются конфигурацией или путями установки; пустой список означает,
# что библиотека не настроена (статус not_available, а не успех поиска).
$script:LibrarySearchRoots = @{
    cpp        = @('C:\Program Files\cppreference')
    python     = @((Join-Path $env:LOCALAPPDATA 'Python311\Doc'))
    php        = @('C:\PHP\docs')
    html       = @()
    javascript = @()
    css        = @()
    mysql      = @('C:\Program Files\MySQL\MySQL Server 8.0\docs')
    maya       = @()
    mel        = @()
    pymel      = @()
}

# ==================== RECURSIVE FILE TRAVERSAL HELPER ======================
# Обход файлов дерева без Get-ChildItem -Recurse:
# - каталоги исключений (archive, tmp, .git, node_modules, __pycache__,
#   memory-bank\act) не обходятся вовсе;
# - недоступные каталоги пропускаются (эквивалент -ErrorAction SilentlyContinue);
# - точки повторного анализа (reparse point) не обходятся;
# - порядок совпадает с Get-ChildItem -Recurse: файлы текущего уровня
#   в сортировке, затем подкаталоги в сортировке (обход в глубину).
function Get-SearchFilesRecursive {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SearchRoot
    )

    $excludedDirPattern = '(?i)\\(archive|tmp|\.git|node_modules|__pycache__)\\'
    $excludedMemoryBankPattern = '(?i)\\memory-bank\\act\\'
    $separator = [System.IO.Path]::DirectorySeparatorChar

    $pending = New-Object 'System.Collections.Generic.Stack[string]'

    # The ROOT itself must be reparse-checked before traversal, not
    # only subdirectories. A junction/symlink at the root would otherwise escape
    # the workspace: the lexical "path inside workspace" check does not catch it.
    try {
        $searchRootItem = [System.IO.FileInfo]::new($SearchRoot)
        if (($searchRootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return }
    }
    catch { return }

    $pending.Push($SearchRoot)

    while ($pending.Count -gt 0) {
        $currentDir = [string]$pending.Pop()

        $paths = @()
        try {
            $paths = @([System.IO.Directory]::EnumerateFiles($currentDir) | Sort-Object)
        }
        catch {
            $paths = @()
        }

        foreach ($path in $paths) {
            # Файл тоже может быть reparse point (symlink/junction
            # на файл вне workspace). Такие файлы исключаются из выдачи.
            try {
                $fileInfo = [System.IO.FileInfo]::new($path)
                if (-not $fileInfo.Exists) { continue }
                if (($fileInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $fileInfo
            }
            catch { continue }
        }

        $subDirs = @(
            Get-ChildItem -LiteralPath $currentDir -Directory -ErrorAction SilentlyContinue |
                Sort-Object -Property Name
        )

        for ($i = $subDirs.Count - 1; $i -ge 0; $i--) {
            $sub = $subDirs[$i]

            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }

            $subPath = $sub.FullName + $separator

            if ($subPath -match $excludedDirPattern) {
                continue
            }

            if ($subPath -match $excludedMemoryBankPattern) {
                continue
            }

            $pending.Push($sub.FullName)
        }
    }
}


# ============================ SEARCH LOCAL =================================
# Shared text reader for search. Get-Content -Raw without -Encoding
# reads BOM-less UTF-8 with the system ANSI code page on Windows PowerShell
# 5.1, corrupting non-ASCII text (Cyrillic) and producing false not_found.
# Order: BOM -> strict UTF-8 -> system ANSI fallback. Returns $null only when
# the file cannot be read at all. Kept in Search.ps1: parallel workers load
# only this module, the core reader helpers are not available there.
function Read-TeamWorkAISearchFileText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$AllowedRoot = ''
    )

    # Повторная проверка границы непосредственно перед чтением.
    # Файл мог быть заменён на reparse point после обхода дерева.
    if ([string]::IsNullOrWhiteSpace($AllowedRoot)) { return $null }
    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $null }
        if (-not (Test-TeamWorkAISearchPathInside -Candidate $fullPath -Base $AllowedRoot)) { return $null }
    }
    catch { return $null }

    try { $bytes = [System.IO.File]::ReadAllBytes($fullPath) } catch { return $null }
    if ($null -eq $bytes -or $bytes.Length -eq 0) { return '' }

    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        return [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        return [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        return [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
    }

    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    try { return $strictUtf8.GetString($bytes) } catch { }
    return [System.Text.Encoding]::Default.GetString($bytes)
}

function Search-Local {
    param(
        [string]$Query,
        [string]$Language,
        [string]$RootDir,
        [int]$MaxFiles = 200,
        [int]$MaxCharacters = 50000,
        [int]$MaxSeconds = 15,
        # Внутренний переключатель для Search-Libraries: корни документации
        # находятся вне workspace, но граница всё равно задаётся корнем поиска.
        [switch]$SkipWorkspaceBoundary
    )

    $searchResult = @{
        Status = 'not_found'
        Anchor = $null
        Evidence = ''
        CharactersRead = 0
        Scope = 'local'
        Language = $Language
        FilesRead = 0
        UnreadableFiles = 0
        StopReason = 'completed'
        Matches = @()
        Error = $null
    }

    if ([string]::IsNullOrWhiteSpace($Query)) {
        $searchResult.Status = 'error'
        $searchResult.Error = 'Query is empty.'
        return $searchResult
    }

    $workspaceRoot = [string]$script:ActiveWorkspaceRoot

    if ([string]::IsNullOrWhiteSpace($workspaceRoot)) {
        $workspaceRoot = [string]$script:CanonicalRoot
    }

    if ([string]::IsNullOrWhiteSpace($workspaceRoot)) {
        $workspaceRoot = $PSScriptRoot
    }

    if ([string]::IsNullOrWhiteSpace($workspaceRoot)) {
        $workspaceRoot = (Get-Location).ProviderPath
    }

    try {
        $workspaceFull = [System.IO.Path]::GetFullPath($workspaceRoot)
    }
    catch {
        $workspaceFull = [string]$workspaceRoot
    }

    if ([string]::IsNullOrWhiteSpace($RootDir)) {
        $resolvedRoot = $workspaceFull
    }
    elseif ([System.IO.Path]::IsPathRooted($RootDir)) {
        $resolvedRoot = $RootDir
    }
    else {
        $relative = ($RootDir -replace '/', '\')
        $resolvedRoot = Join-Path $workspaceFull $relative
    }

    try {
        $resolvedFull = [System.IO.Path]::GetFullPath($resolvedRoot)
    }
    catch {
        $resolvedFull = [string]$resolvedRoot
    }

    $wsCompare = $workspaceFull.TrimEnd('\', '/')
    $resolvedCompare = $resolvedFull.TrimEnd('\', '/')

    $insideWorkspace = (
        ($resolvedCompare -ieq $wsCompare) -or
        ($resolvedCompare.StartsWith($wsCompare + '\', [System.StringComparison]::OrdinalIgnoreCase))
    )

    if (-not $insideWorkspace -and -not $SkipWorkspaceBoundary) {
        $searchResult.Status = 'error'
        $searchResult.Error = ('ROOT_OUTSIDE_WORKSPACE: local search root must be inside the active workspace. RootDir=' + $RootDir + '; resolved=' + $resolvedFull + '; workspace=' + $workspaceFull)
        return $searchResult
    }

    if (-not (Test-Path -LiteralPath $resolvedFull -PathType Container)) {
        $searchResult.Status = 'error'
        $searchResult.Error = ('ROOT_NOT_FOUND: ' + $resolvedFull)
        return $searchResult
    }

    # BINARY_EXTENSION_EXCLUSION
    $binaryExtensions = @(
        '.mb', '.bm', '.exe', '.dll', '.pyd', '.so',
        '.zip', '.7z', '.rar', '.gz', '.tar',
        '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.webp', '.tiff',
        '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx',
        '.sqlite', '.db', '.mdb', '.accdb',
        '.wmv', '.mp4', '.avi', '.mov', '.mkv', '.mp3', '.wav', '.flac',
        '.pyc', '.class', '.o', '.obj', '.lib', '.a', '.bin', '.dat'
    )

    # Потоковый обход вместо материализации всего списка файлов,
    # с лимитами по файлам, символам и времени и честным StopReason.
    $searchStartedAt = Get-Date
    $charactersRead = 0
    $filesRead = 0
    $unreadableFiles = 0
    $stopReason = 'completed'

    $streamFiles = {
        Get-SearchFilesRecursive -SearchRoot $resolvedFull |
            Where-Object {
                if ($_.PSIsContainer) { return $false }
                if ($_.Name -like '*.bak*') { return $false }
                if ([long]$_.Length -gt 5242880) { return $false }

                $ext = [IO.Path]::GetExtension($_.Name).ToLowerInvariant()
                if ($binaryExtensions -contains $ext) { return $false }

                $fullName = [string]$_.FullName

                if ($fullName -match '(?i)\\(archive|tmp|\.git|node_modules|__pycache__)\\') {
                    return $false
                }

                # MEMORY_BANK_GENERATED_EXCLUSION
                if ($fullName -match '(?i)\\memory-bank\\act\\') {
                    return $false
                }

                return $true
            }
    }

    $escapedQuery = [regex]::Escape($Query)
    # regex компилируется один раз до цикла по файлам; внутри цикла
    # только IsMatch, без повторного разбора шаблона на каждой строке.
    $queryRegex = [regex]::new($escapedQuery, ([Text.RegularExpressions.RegexOptions]::Compiled -bor [Text.RegularExpressions.RegexOptions]::IgnoreCase))

    foreach ($file in (& $streamFiles)) {
        if ($MaxFiles -gt 0 -and $filesRead -ge $MaxFiles) { $stopReason = 'max_files'; break }
        if ($MaxSeconds -gt 0 -and ((Get-Date) - $searchStartedAt).TotalSeconds -ge $MaxSeconds) { $stopReason = 'max_seconds'; break }

        try {
            # BOM-aware, UTF-8-strict read instead of ANSI-guessing Get-Content -Raw.
            # AllowedRoot ограничивает чтение корнем поиска.
            $content = Read-TeamWorkAISearchFileText -Path $file.FullName -AllowedRoot $resolvedFull

            if ($null -eq $content) { $unreadableFiles++; continue }
            if ($content.Length -eq 0) { continue }

            if ($MaxCharacters -gt 0 -and ($charactersRead + $content.Length) -gt $MaxCharacters) {
                $remaining = $MaxCharacters - $charactersRead
                if ($remaining -gt 0) {
                    $content = $content.Substring(0, [Math]::Min($remaining, $content.Length))
                    $stopReason = 'max_characters'
                }
                else {
                    $stopReason = 'max_characters'
                    break
                }
            }

            $filesRead++
            $charactersRead += $content.Length

            if ($queryRegex.IsMatch($content)) {
                $lines = @($content -split "`r?`n")
                $matchIndex = -1

                for ($li = 0; $li -lt $lines.Count; $li++) {
                    $lineForMatch = [string]$lines[$li]

                    if ($queryRegex.IsMatch($lineForMatch)) {
                        $matchIndex = $li
                        break
                    }
                }

                if ($matchIndex -lt 0) {
                    $matchIndex = 0
                }

                $lineText = [string]$lines[$matchIndex]

                if ($lineText.Length -gt 500) {
                    $lineText = $lineText.Substring(0, 500) + '...'
                }

                $searchResult.Status = 'found'
                $searchResult.Anchor = ($file.FullName + ':' + [string]($matchIndex + 1))
                $searchResult.Evidence = $lineText
                $searchResult.FilesRead = $filesRead
                $searchResult.UnreadableFiles = $unreadableFiles
                $searchResult.StopReason = $stopReason
                $searchResult.CharactersRead = $charactersRead
                $searchResult.Matches = @(
                    @{
                        File = $file.FullName
                        Line = [string]($matchIndex + 1)
                        Text = $lineText
                    }
                )

                break
            }
        }
        catch {
            $unreadableFiles++
        }
    }

    if ($searchResult.Status -ne 'found') {
        # Честные статусы. not_found только когда поиск завершён
        # полностью; лимит файлов/символов/времени даёт partial, время - timeout.
        $searchResult.FilesRead = $filesRead
        $searchResult.UnreadableFiles = $unreadableFiles
        $searchResult.CharactersRead = $charactersRead
        if ($stopReason -eq 'max_seconds') { $searchResult.Status = 'timeout'; $searchResult.StopReason = 'max_seconds' }
        elseif ($stopReason -in @('max_files', 'max_characters')) { $searchResult.Status = 'partial'; $searchResult.StopReason = $stopReason }
        else { $searchResult.Status = 'not_found'; $searchResult.StopReason = 'no_matches' }
    }

    return $searchResult
}

# ============================ SEARCH LIBRARIES =============================
function Search-Libraries {
    param(
        [string]$Query,
        [string]$Language,
        [string]$RootDir
    )

    $searchResult = @{
        Status = 'not_found'
        Anchor = $null
        Evidence = ''
        CharactersRead = 0
        Scope = 'libraries'
        Language = $Language
        FilesRead = 0
        UnreadableFiles = 0
        StopReason = 'completed'
        Matches = @()
        Error = $null
    }

    $langLower = if ($Language) { $Language.ToLower() } else { '' }

    # Наличие каталога - не результат поиска. Корни документации
    # задаются в $script:LibrarySearchRoots; поиск по содержимому выполняет
    # Search-Local с внутренним разрешением выйти за границу workspace
    # (границей становится сам корень документации).
    $roots = @()
    if ($script:LibrarySearchRoots -and $script:LibrarySearchRoots.ContainsKey($langLower)) {
        $roots = @($script:LibrarySearchRoots[$langLower])
    }
    elseif (-not [string]::IsNullOrWhiteSpace($RootDir)) {
        # Явный RootDir от вызывающего имеет приоритет как единственный корень.
        $roots = @($RootDir)
    }

    $configuredRoots = @($roots | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($configuredRoots.Count -eq 0) {
        $searchResult.Status = 'not_available'
        $searchResult.Evidence = ("Локальная документация для языка '{0}' не настроена (LibrarySearchRoots пуст). not_available - это не результат поиска." -f $Language)
        return $searchResult
    }

    foreach ($root in $configuredRoots) {
        if (-not (Test-Path -LiteralPath ([string]$root) -PathType Container)) { continue }

        $localResult = Search-Local `
            -Query $Query `
            -Language $Language `
            -RootDir ([string]$root) `
            -MaxFiles 200 `
            -MaxCharacters 50000 `
            -MaxSeconds 15 `
            -SkipWorkspaceBoundary

        $searchResult.FilesRead += [int]$localResult.FilesRead
        $searchResult.UnreadableFiles += [int]$localResult.UnreadableFiles
        $searchResult.CharactersRead += [int]$localResult.CharactersRead

        if ($localResult.Status -eq 'found') {
            $searchResult.Status = 'found'
            $searchResult.Anchor = $localResult.Anchor
            $searchResult.Evidence = ('Локальная документация ' + [string]$root + ': ' + [string]$localResult.Evidence)
            $searchResult.StopReason = [string]$localResult.StopReason
            $searchResult.Matches = @($localResult.Matches)
            break
        }

        if ($localResult.Status -in @('partial', 'timeout')) {
            $searchResult.Status = 'partial'
            $searchResult.StopReason = [string]$localResult.StopReason
            $searchResult.Error = [string]$localResult.Error
        }
        elseif ($localResult.Status -eq 'error' -and $searchResult.Status -notin @('partial', 'timeout')) {
            $searchResult.Status = 'error'
            $searchResult.Error = [string]$localResult.Error
        }
    }

    if ($searchResult.Status -notin @('found', 'partial', 'timeout', 'error')) {
        $searchResult.Status = 'not_found'
        $searchResult.StopReason = 'no_matches'
        if ([string]::IsNullOrWhiteSpace([string]$searchResult.Evidence)) {
            $searchResult.Evidence = ("В настроенных корнях документации для языка '{0}' совпадений не найдено." -f $Language)
        }
    }

    return $searchResult
}

# ============================ SEARCH PORTION ===============================
function Search-Portion {
    param(
        [string]$Query,
        [string]$Language,
        [string]$RootDir,
        [int]$BatchSize = 0,
        [int]$MaxFiles = 0,
        [int]$MaxCharacters = 0
    )

    # PORTION_SEARCH_WORKSPACE_BOUNDARY
    $searchResult = @{
        Status = 'not_found'
        Anchor = $null
        Evidence = ''
        CharactersRead = 0
        Scope = 'portion'
        Language = $Language
        FilesRead = 0
        UnreadableFiles = 0
        StopReason = 'completed'
        Matches = @()
        Error = $null
    }

    if ([string]::IsNullOrWhiteSpace($Query)) {
        $searchResult.Status = 'error'
        $searchResult.Error = 'Query is empty.'
        return $searchResult
    }

    $defaultMaxFiles = 500
    $defaultMaxCharacters = 200000

    $effectiveMaxFiles = $defaultMaxFiles
    if ($MaxFiles -gt 0) {
        $effectiveMaxFiles = $MaxFiles
    }

    if ($BatchSize -gt 0 -and $BatchSize -lt $effectiveMaxFiles) {
        $effectiveMaxFiles = $BatchSize
    }

    $effectiveMaxCharacters = $defaultMaxCharacters
    if ($MaxCharacters -gt 0) {
        $effectiveMaxCharacters = $MaxCharacters
    }

    $workspaceRoot = [string]$script:ActiveWorkspaceRoot

    if ([string]::IsNullOrWhiteSpace($workspaceRoot)) {
        $workspaceRoot = [string]$script:CanonicalRoot
    }

    if ([string]::IsNullOrWhiteSpace($workspaceRoot)) {
        $workspaceRoot = $PSScriptRoot
    }

    if ([string]::IsNullOrWhiteSpace($workspaceRoot)) {
        $workspaceRoot = (Get-Location).ProviderPath
    }

    try {
        $workspaceFull = [System.IO.Path]::GetFullPath($workspaceRoot)
    }
    catch {
        $workspaceFull = [string]$workspaceRoot
    }

    if ([string]::IsNullOrWhiteSpace($RootDir)) {
        $resolvedRoot = $workspaceFull
    }
    elseif ([System.IO.Path]::IsPathRooted($RootDir)) {
        $resolvedRoot = $RootDir
    }
    else {
        $relative = ($RootDir -replace '/', '\')
        $resolvedRoot = Join-Path $workspaceFull $relative
    }

    try {
        $resolvedFull = [System.IO.Path]::GetFullPath($resolvedRoot)
    }
    catch {
        $resolvedFull = [string]$resolvedRoot
    }

    $wsCompare = $workspaceFull.TrimEnd('\', '/')
    $resolvedCompare = $resolvedFull.TrimEnd('\', '/')

    $insideWorkspace = (
        ($resolvedCompare -ieq $wsCompare) -or
        ($resolvedCompare.StartsWith($wsCompare + '\', [System.StringComparison]::OrdinalIgnoreCase))
    )

    if (-not $insideWorkspace) {
        $searchResult.Status = 'error'
        $searchResult.Error = ('ROOT_OUTSIDE_WORKSPACE: portion search root must be inside the active workspace. RootDir=' + $RootDir + '; resolved=' + $resolvedFull + '; workspace=' + $workspaceFull)
        return $searchResult
    }

    if (-not (Test-Path -LiteralPath $resolvedFull -PathType Container)) {
        $searchResult.Status = 'error'
        $searchResult.Error = ('ROOT_NOT_FOUND: ' + $resolvedFull)
        return $searchResult
    }

    $binaryExtensions = @(
        '.mb', '.bm', '.exe', '.dll', '.pyd', '.so',
        '.zip', '.7z', '.rar', '.gz', '.tar',
        '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.webp', '.tiff',
        '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx',
        '.sqlite', '.db', '.mdb', '.accdb',
        '.wmv', '.mp4', '.avi', '.mov', '.mkv', '.mp3', '.wav', '.flac',
        '.pyc', '.class', '.o', '.obj', '.lib', '.a', '.bin', '.dat'
    )

    $files = @(
        Get-SearchFilesRecursive -SearchRoot $resolvedFull |
            Where-Object {
                if ($_.PSIsContainer) { return $false }
                if ($_.Name -like '*.bak*') { return $false }
                if ([long]$_.Length -gt 5242880) { return $false }

                $ext = [IO.Path]::GetExtension($_.Name).ToLowerInvariant()
                if ($binaryExtensions -contains $ext) { return $false }

                $fullName = [string]$_.FullName

                if ($fullName -match '(?i)\\(archive|tmp|\.git|node_modules|__pycache__)\\') {
                    return $false
                }

                if ($fullName -match '(?i)\\memory-bank\\act\\') {
                    return $false
                }

                return $true
            } |
            Sort-Object FullName
    )

    if ($effectiveMaxFiles -gt 0 -and $files.Count -gt $effectiveMaxFiles) {
        $files = @($files | Select-Object -First $effectiveMaxFiles)
    }

    $charactersSpent = 0
    $filesRead = 0
    $unreadableFiles = 0
    $stopReason = 'no_matches'
    $escapedQuery = [regex]::Escape($Query)

    foreach ($file in $files) {
        if ($effectiveMaxCharacters -gt 0 -and $charactersSpent -ge $effectiveMaxCharacters) {
            # The stop is visible in the result instead of looking like a full scan.
            $stopReason = 'max_characters'
            break
        }

        try {
            # BOM-aware, UTF-8-strict read instead of ANSI-guessing Get-Content -Raw.
            # AllowedRoot ограничивает чтение корнем поиска.
            $content = Read-TeamWorkAISearchFileText -Path $file.FullName -AllowedRoot $resolvedFull

            if ($null -eq $content) { $unreadableFiles++; continue }
            if ($content.Length -eq 0) { continue }

            $filesRead++
            $charactersSpent += $content.Length

            if ($content -match $escapedQuery) {
                $lines = @($content -split "`r?`n")
                $matchIndex = -1

                for ($li = 0; $li -lt $lines.Count; $li++) {
                    $lineForMatch = [string]$lines[$li]

                    if ($lineForMatch -match $escapedQuery) {
                        $matchIndex = $li
                        break
                    }
                }

                if ($matchIndex -lt 0) {
                    $matchIndex = 0
                }

                $lineText = [string]$lines[$matchIndex]

                if ($lineText.Length -gt 500) {
                    $lineText = $lineText.Substring(0, 500) + '...'
                }

                $searchResult.Status = 'found'
                $searchResult.Anchor = ($file.FullName + ':' + [string]($matchIndex + 1))
                $searchResult.Evidence = $lineText
                $searchResult.FilesRead = $filesRead
                $searchResult.UnreadableFiles = $unreadableFiles
                $searchResult.StopReason = 'completed'
                $searchResult.CharactersRead = $charactersSpent
                $searchResult.Matches = @(
                    @{
                        File = $file.FullName
                        Line = [string]($matchIndex + 1)
                        Text = $lineText
                    }
                )

                break
            }
        }
        catch {
            $unreadableFiles++
        }
    }

    if ($searchResult.Status -ne 'found') {
        $searchResult.FilesRead = $filesRead
        $searchResult.UnreadableFiles = $unreadableFiles
        $searchResult.StopReason = $stopReason
        $searchResult.CharactersRead = $charactersSpent
    }

    return $searchResult
}

# ============================ SOURCE HEALTH ================================
# Адаптивный диспетчер источников: не рубит модель в процессе исследования,
# а подсказывает, когда сменить эндпоинт или формулировку запроса.
# Правила: сервер ответил (даже без совпадений) - сброс счётчика; неудача
# (404/403/429/5xx/таймаут) - счётчик растёт; 3 неудачи подряд - короткий
# кулдаун 60 секунд, источник пропускается и модель получает подсказку.
# Любое продвижение (found) обнуляет все счётчики: пока есть результаты,
# диспетчер не блокирует следующие запросы.

# Запись здоровья источника (создаётся при первом обращении).
function Get-TeamWorkAISearchSourceHealth {
    param([string]$Name)

    if (-not $script:SearchSourceHealth) { $script:SearchSourceHealth = @{} }
    if (-not $script:SearchSourceHealth.ContainsKey($Name)) {
        $script:SearchSourceHealth[$Name] = @{
            Fails = 0
            SameQueryFails = 0
            LastQuery = ''
            CooldownUntil = $null
            LastErrorKind = ''
        }
    }
    return $script:SearchSourceHealth[$Name]
}

# Источник доступен, если у него нет активного кулдауна.
# Истёкший кулдаун сбрасывается - источнику даётся новый шанс.
function Test-TeamWorkAISearchSourceAvailable {
    param([string]$Name)

    $h = Get-TeamWorkAISearchSourceHealth -Name $Name
    if ($null -eq $h.CooldownUntil) { return $true }
    if ((Get-Date) -ge $h.CooldownUntil) {
        $h.CooldownUntil = $null
        $h.Fails = 0
        $h.SameQueryFails = 0
        return $true
    }
    return $false
}

# Регистрация результата запроса к источнику.
# Success = сервер ответил (эндпоинт жив, даже если совпадений 0).
function Update-TeamWorkAISearchSourceHealth {
    param(
        [string]$Name,
        [string]$Query,
        [bool]$Success,
        [int]$StatusCode = 0
    )

    $h = Get-TeamWorkAISearchSourceHealth -Name $Name

    if ($Success) {
        $h.Fails = 0
        $h.SameQueryFails = 0
        $h.LastQuery = $Query
        $h.CooldownUntil = $null
        $h.LastErrorKind = ''
        return
    }

    $h.Fails++
    if ([string]$h.LastQuery -eq $Query) { $h.SameQueryFails++ } else { $h.SameQueryFails = 1 }
    $h.LastQuery = $Query

    $kind = 'http'
    if ($StatusCode -eq 404) { $kind = 'not_found' }
    elseif ($StatusCode -eq 403 -or $StatusCode -eq 429) { $kind = 'blocked' }
    elseif ($StatusCode -eq 0) { $kind = 'network' }
    $h.LastErrorKind = $kind

    # 3 неудачи подряд - короткий кулдаун, чтобы не долбить мёртвый эндпоинт.
    if ($h.Fails -ge 3) {
        $h.CooldownUntil = (Get-Date).AddSeconds(60)
    }
}

# Подсказка модели: что делать с источником после неудач.
function Get-TeamWorkAISearchSourceHint {
    param(
        [string]$SourceName,
        [object]$Health
    )

    $kind = 'http'
    $same = 0
    $fails = 0
    if ($null -ne $Health) {
        $kind = [string]$Health.LastErrorKind
        $same = [int]$Health.SameQueryFails
        $fails = [int]$Health.Fails
    }

    if ($same -ge 2) {
        return ($SourceName + ': один и тот же запрос отклонён ' + [string]$same + ' раза подряд - измените формулировку запроса (короче, без лишних слов).')
    }

    switch ($kind) {
        'not_found' { return ($SourceName + ': эндпоинт ответил 404 (' + [string]$fails + ' неудач) - измените запрос или смените источник.') }
        'blocked'   { return ($SourceName + ': источник ограничил запрос 403/429 (' + [string]$fails + ' неудач) - смените эндпоинт, например Bing вместо DuckDuckGo, повторите позже.') }
        'network'   { return ($SourceName + ': сетевой обрыв или таймаут (' + [string]$fails + ' неудач) - попробуйте другой источник этой же категории.') }
        default     { return ($SourceName + ': ошибка источника (' + [string]$fails + ' неудач) - попробуйте другой источник или измените запрос.') }
    }
}

# Продвижение найдено: обнуляем все счётчики и кулдауны, чтобы
# диспетчер не блокировал исследование, приносящее результаты.
function Reset-TeamWorkAISearchSourceHealth {
    if (-not $script:SearchSourceHealth) { return }
    foreach ($key in @($script:SearchSourceHealth.Keys)) {
        $h = $script:SearchSourceHealth[$key]
        $h.Fails = 0
        $h.SameQueryFails = 0
        $h.CooldownUntil = $null
        $h.LastErrorKind = ''
    }
}

# ============================ SEARCH SITES =================================
# База локального агрегатора SearXNG (docker). Переопределяется env-
# переменной TEAMWORKAI_SEARXNG_URL. По умолчанию http://127.0.0.1:8888.
# SearXNG сам ходит к Google/Bing/DDG и отдаёт чистый JSON с полями
# url/title/content - модель получает готовые сниппеты без мусора.
function Get-TeamWorkAISearchSearxBase {
    $raw = [string]$env:TEAMWORKAI_SEARXNG_URL
    if ([string]::IsNullOrWhiteSpace($raw)) { $raw = 'http://127.0.0.1:8888' }
    return ([string]$raw).TrimEnd('/')
}

# Детерминированный поиск по белому списку публичных источников.
# Замена нерабочего эндпоинта http://127.0.0.1:8080/api/v1/search (404).
# Источники зафиксированы в Get-TeamWorkAISearchSources: только проверенные
# публичные API и стабильные HTML-страницы. Порядок запросов постоянный,
# User-Agent фиксированный, случайных пауз нет - результат воспроизводим.
# Лимиты: не более 6 источников за вызов, не более 3 совпадений на источник,
# стоп при 8 совпадениях или 3 источниках с результатами.

function Get-TeamWorkAISearchSources {
    # Белый список источников. Kind: json - JSON API, html - HTML-разметка,
    # exact - точное имя пакета (404 для запросов с пробелами).
    # Category: qa - вопросы и ответы, docs - энциклопедия,
    # web - веб-поиск, registry - реестры пакетов.
    # Плейсхолдер {q} заменяется на закодированный запрос.
    return @(
        # v2.9.0 (universal-web-instruments): вертикальные источники по живым
        # пробам 2026-12-21 - в НАЧАЛЕ реестра, чтобы при срабатывании When-гейта
        # они опрашивались до исчерпания лимита maxSources=10 (в хвосте списка
        # цикл до них мог не дойти). When - регулярка-гейт: источник участвует
        # только в релевантном запросе и не тратит слоты остальных запросов.
        # BingNews: карточки class="news-card newsitem" с url="..." - проверено
        # живым запросом (реальные внешние статьи vc.ru и др.).
        @{ Name = 'BingNews'; Category = 'news'; Kind = 'html'; Uri = 'https://www.bing.com/news/search?q={q}'; When = '(?i)новост|news|событи|происшеств' }
        # CBRDaily: daily JSON ЦБ РФ без {q} (словарь Valute разбирается
        # отдельной веткой в ConvertFrom-TeamWorkAISearchSiteJson).
        @{ Name = 'CBRDaily'; Category = 'currency'; Kind = 'json'; Uri = 'https://www.cbr-xml-daily.ru/daily_json.js'; When = '(?i)курс (валют|доллара|евро|юаня|рубля|обмена)|валют|обменн|доллар|евро|юан|currency|exchange' }
        # Локальный агрегатор SearXNG (docker) - первый из универсальных.
        # Запросы к нему идут по локальной сети (AllowLocalNetwork), поэтому
        # он работает даже при AllowInternet=false.
        @{ Name = 'SearXNG';       Category = 'web';      Kind = 'json';  Uri = ((Get-TeamWorkAISearchSearxBase) + '/search?q={q}&format=json') }
        @{ Name = 'StackExchange'; Category = 'qa';       Kind = 'json';  Uri = 'https://api.stackexchange.com/2.3/search/advanced?order=desc&sort=relevance&q={q}&site=stackoverflow&pagesize=5' }
        @{ Name = 'GitHub';        Category = 'qa';       Kind = 'json';  Uri = 'https://api.github.com/search/repositories?q={q}&sort=stars&per_page=5' }
        @{ Name = 'Wikipedia';     Category = 'docs';     Kind = 'json';  Uri = 'https://en.wikipedia.org/w/api.php?action=query&list=search&srsearch={q}&srlimit=5&format=json' }
        # Чистый plaintext-экстракт статей Wikipedia: поле extract без разметки.
        @{ Name = 'Wikipedia-Extract'; Category = 'docs'; Kind = 'json';  Uri = 'https://en.wikipedia.org/w/api.php?action=query&generator=search&gsrsearch={q}&gsrlimit=3&prop=extracts&exintro&explaintext&format=json' }
        @{ Name = 'Wikipedia-ru'; Category = 'docs'; Kind = 'json'; Uri = 'https://ru.wikipedia.org/w/api.php?action=query&list=search&srsearch={q}&srlimit=5&format=json' }
        @{ Name = 'Bing';          Category = 'web';      Kind = 'html';  Uri = 'https://www.bing.com/search?q={q}' }
        @{ Name = 'DuckDuckGo';    Category = 'web';      Kind = 'html';  Uri = 'https://html.duckduckgo.com/html/?q={q}' }
        @{ Name = 'npm';           Category = 'registry'; Kind = 'json';  Uri = 'https://registry.npmjs.org/-/v1/search?text={q}&size=5' }
        @{ Name = 'PyPI';          Category = 'registry'; Kind = 'exact'; Uri = 'https://pypi.org/pypi/{q}/json' }
        @{ Name = 'crates.io';     Category = 'registry'; Kind = 'json';  Uri = 'https://crates.io/api/v1/crates?q={q}&per_page=5' }
        @{ Name = 'NuGet';         Category = 'registry'; Kind = 'json';  Uri = 'https://azuresearch-usnc.nuget.org/query?q={q}&take=5' }
        @{ Name = 'Maven';         Category = 'registry'; Kind = 'json';  Uri = 'https://search.maven.org/solrsearch/select?q={q}&rows=5&wt=json' }
        @{ Name = 'Packagist';     Category = 'registry'; Kind = 'json';  Uri = 'https://packagist.org/search.json?q={q}&per_page=5' }
        @{ Name = 'RubyGems';      Category = 'registry'; Kind = 'json';  Uri = 'https://rubygems.org/api/v1/search.json?query={q}' }
        @{ Name = 'pub.dev';       Category = 'registry'; Kind = 'json';  Uri = 'https://pub.dev/api/search?q={q}' }
        @{ Name = 'Docker Hub';    Category = 'registry'; Kind = 'json';  Uri = 'https://hub.docker.com/v2/search/repositories/?query={q}&page_size=5' }
        # v2.8.1: чистые JSON-API вместо рекламных HTML-выдач.
        @{ Name = 'HackerNews';   Category = 'qa';   Kind = 'json'; Uri = 'https://hn.algolia.com/api/v1/search?query={q}&hitsPerPage=5' }
        @{ Name = 'Reddit';       Category = 'qa';   Kind = 'json'; Uri = 'https://www.reddit.com/search.json?q={q}&limit=5' }
        # v2.8.2: нативные поисковые эндпоинты - серверная выдача доверенных
        # сайтов (Kind=native). Диспетчер подключает их фолбэком, когда
        # обычные источники дали мало совпадений: индексы поисковиков
        # мусорят на разговорных запросах, а серверный поиск сайта нет.
        # v2.8.3 (universal checklist, см. teamworkai.md 9.5): параметр запроса
        # берется из <form>/opensearch самого сайта и проверяется живой пробой -
        # выдача обязана содержать контентные ссылки, а не оболочку. Правило
        # апдейта: ?q= у anekdot.ru оказался НЕ параметром формы (форма
        # использует query + rubrika) - сервер игнорировал запрос и отдавал
        # страницу навигации. otvet.mail.ru и pikabu.ru исключены: живые пробы
        # показали отсутствие серверной выдачи (SPA-оболочка / фид популярного,
        # ноль релевантных ссылок) - по чек-листу такие сайты не включаются.
        @{ Name = 'AnekdotSearch'; Category = 'native'; Kind = 'native'; Uri = 'https://anekdot.ru/search/?query={q}&rubrika=all' }
    )
}

# GET-запрос к источнику без случайных пауз и с фиксированным User-Agent.
function Invoke-TeamWorkAISearchGet {
    param(
        [string]$Uri,
        [int]$TimeoutSec = 8
    )

    $result = @{
        Success = $false
        Content = ''
        Error = $null
        StatusCode = 0
        Charset = ''
        Suspect = $false
    }

    # Каждый HTTP-запрос проходит сетевой гейт:
    # локальный endpoint - по AllowLocalNetwork, внешний - по AllowInternet.
    $policyDenial = Assert-TeamWorkAISearchNetworkPolicy -Uri $Uri
    if ($null -ne $policyDenial) {
        $result.Error = $policyDenial
        return $result
    }

    # Два набора заголовков: базовый (браузерный) и расширенный для
    # повторной попытки, когда тело ответа похоже на анти-бот мусор.
    $headersPrimary = @{
        'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
        'Accept' = 'application/json, text/html;q=0.9, */*;q=0.8'
        'Accept-Language' = 'ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7'
        'Accept-Encoding' = 'identity'
    }
    $headersRetry = $headersPrimary.Clone()
    $headersRetry['Cache-Control'] = 'no-cache'
    $headersRetry['Pragma'] = 'no-cache'
    $headersRetry['Upgrade-Insecure-Requests'] = '1'
    $headersRetry['Sec-Fetch-Mode'] = 'navigate'
    $headersRetry['Sec-Fetch-Dest'] = 'document'
    $headersRetry['Sec-Fetch-User'] = '?1'
    $headersRetry['Sec-Fetch-Site'] = 'none'

    $attempt = 0
    while ($attempt -lt 2) {
        $attempt++
        $headers = $headersPrimary
        if ($attempt -gt 1) { $headers = $headersRetry }
        try {
            $response = Invoke-WebRequest -Uri $Uri -TimeoutSec $TimeoutSec -UseBasicParsing -Headers $headers
        }
        catch {
            $result.Error = $_.Exception.Message
            try {
                if ($_.Exception.Response) { $result.StatusCode = [int]$_.Exception.Response.StatusCode }
            }
            catch {
                $result.StatusCode = 0
            }
            return $result
        }

        # Сырые байты декодируются общей цепочкой кодировок; ответ IWR
        # остаётся запасным вариантом, если поток байтов недоступен.
        $rawBytes = $null
        try { $rawBytes = $response.RawContentStream.ToArray() } catch { $rawBytes = $null }
        $ctText = ''
        try { $ctText = [string]$response.Headers['Content-Type'] } catch { $ctText = '' }
        if ($null -ne $rawBytes -and $rawBytes.Length -gt 0) {
            $decoded = ConvertFrom-TeamWorkAISearchBytesToText -Bytes $rawBytes -ContentType $ctText
            $result.Content = [string]$decoded.Text
            $result.Charset = [string]$decoded.Charset
        }
        else {
            $result.Content = [string]$response.Content
            $result.Charset = 'iwr-default'
        }
        $result.StatusCode = [int]$response.StatusCode
        $result.Success = $true

        # Анти-бот: подозрительное тело - один повтор с расширенным набором
        # заголовков; если мусор остался, результат помечается Suspect.
        $suspect = Test-TeamWorkAISearchSuspectBody -Text $result.Content -Bytes $rawBytes
        if ($suspect -and $attempt -lt 2) { continue }
        $result.Suspect = $suspect
        # Диагностика v2.8.2: повтор после анти-бот мусора и нестандартные
        # пути декодирования - в diag.log, не в контекст модели.
        if ($attempt -gt 1) {
            Write-TeamWorkAISearchDiagLog ('antibot_retry: ' + $Uri + ' attempt=' + [string]$attempt + ' suspect=' + [string]$suspect)
        }
        if ($result.Charset -eq 'windows-1251-heuristic' -or $result.Charset -eq 'utf-8-lossy') {
            Write-TeamWorkAISearchDiagLog ('charset_used: ' + $result.Charset + ' ' + $Uri)
        }
        break
    }

    return $result
}

# Декодирование сырых байтов HTTP-ответа в текст по цепочке определения
# кодировки: BOM -> charset из Content-Type -> <meta charset> первых 4KB ->
# строгий UTF-8 -> эвристика windows-1251 -> UTF-8 с заменой битых байтов.
# Charset возвращается в результате для диагностики (счётчик charset_used).
function ConvertFrom-TeamWorkAISearchBytesToText {
    param(
        [byte[]]$Bytes,
        [string]$ContentType = ''
    )

    $out = @{ Text = ''; Charset = 'unknown' }
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return $out }

    # 1. BOM: UTF-8 и UTF-16LE.
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        try {
            $out.Text = [Text.Encoding]::UTF8.GetString($Bytes, 3, $Bytes.Length - 3)
            $out.Charset = 'utf-8-bom'
            return $out
        } catch { }
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        try {
            $out.Text = [Text.Encoding]::Unicode.GetString($Bytes, 2, $Bytes.Length - 2)
            $out.Charset = 'utf-16le-bom'
            return $out
        } catch { }
    }

    # 2. charset из заголовка Content-Type (приоритетный источник).
    $declared = ''
    if ($ContentType -match '(?i)charset\s*=\s*["'']?([\w\-.]+)') { $declared = $Matches[1] }
    if ($declared -ne '') {
        try {
            $enc = [Text.Encoding]::GetEncoding($declared)
            $out.Text = $enc.GetString($Bytes)
            $out.Charset = $declared.ToLowerInvariant()
            return $out
        } catch { }
    }

    # 3. <meta charset> в первых 4096 байтах (страницы без charset в CT).
    $probeLen = [Math]::Min(4096, $Bytes.Length)
    $headText = [Text.Encoding]::GetEncoding(1252).GetString($Bytes, 0, $probeLen)
    $metaName = ''
    if ($headText -match '(?i)<meta[^>]+charset\s*=\s*["'']?([\w\-.]+)') { $metaName = $Matches[1] }
    if ($metaName -ne '') {
        try {
            $enc = [Text.Encoding]::GetEncoding($metaName)
            $out.Text = $enc.GetString($Bytes)
            $out.Charset = $metaName.ToLowerInvariant()
            return $out
        } catch { }
    }

    # 4. строгий UTF-8.
    try {
        $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $out.Text = $strictUtf8.GetString($Bytes)
        $out.Charset = 'utf-8'
        return $out
    } catch { }

    # 5. эвристика windows-1251: много кириллицы, мало управляющих символов.
    try {
        $c1251 = [Text.Encoding]::GetEncoding(1251).GetString($Bytes)
        $letters = 0
        $cyr = 0
        $ctrl = 0
        $limit = [Math]::Min($c1251.Length, 20000)
        for ($i = 0; $i -lt $limit; $i++) {
            $ch = $c1251[$i]
            if ([char]::IsLetter($ch)) {
                $letters++
                if ($ch -ge [char]0x0410 -and $ch -le [char]0x044F) { $cyr++ }
            }
            elseif ([char]::IsControl($ch) -and $ch -ne "`n" -and $ch -ne "`r" -and $ch -ne "`t") { $ctrl++ }
        }
        if ($letters -gt 30 -and $cyr -gt ($letters * 0.3) -and $ctrl -lt ($limit * 0.02)) {
            $out.Text = $c1251
            $out.Charset = 'windows-1251-heuristic'
            return $out
        }
    } catch { }

    # 6. последний шанс: UTF-8 с заменой битых байтов.
    try {
        $lossy = New-Object System.Text.UTF8Encoding($false, $false)
        $out.Text = $lossy.GetString($Bytes)
        $out.Charset = 'utf-8-lossy'
    } catch {
        $out.Text = [Text.Encoding]::UTF8.GetString($Bytes)
        $out.Charset = 'utf-8-lossy'
    }
    return $out
}

# Детектор анти-бот мусора: тело мельче 100 байт, пустой текст или
# типичная заглушка блокировки (капча, проверка браузера, отказ доступа).
function Test-TeamWorkAISearchSuspectBody {
    param(
        [string]$Text = '',
        [byte[]]$Bytes = $null
    )

    if ($null -ne $Bytes -and $Bytes.Length -gt 0 -and $Bytes.Length -lt 100) { return $true }
    $t = [string]$Text
    if ([string]::IsNullOrWhiteSpace($t)) { return $true }
    if ($t -match '(?i)just a moment|cf-chl|checking your browser|access denied|too many requests|ddos protection') { return $true }
    if ($t -match '(?i)доступ запрещен|капча|проверка (робота|браузера)|защита от автоматических запросов|слишком много запросов') { return $true }
    return $false
}

# Разбор JSON-ответа источника белого списка в формат Matches (File/Line/Text).
# Схемы известны заранее, но поля читаются дефенсивно: берутся только
# типичные имена, лишние данные игнорируются.
function ConvertFrom-TeamWorkAISearchSiteJson {
    param(
        [string]$Content,
        [string]$SourceName,
        [string]$Kind
    )

    $parsed = @{
        Matches = @()
        Summary = ''
    }

    if ([string]::IsNullOrWhiteSpace($Content)) {
        $parsed.Summary = 'Пустой ответ источника.'
        return $parsed
    }

    $obj = $null
    try { $obj = $Content | ConvertFrom-Json } catch { $obj = $null }
    if ($null -eq $obj) {
        $parsed.Summary = 'Ответ источника не является JSON.'
        return $parsed
    }

    # Точное имя пакета (PyPI): ответ - один объект с полем info.
    if ($Kind -eq 'exact') {
        $infoProp = $obj.PSObject.Properties['info']
        if ($infoProp -and $infoProp.Value) {
            $info = $infoProp.Value
            $name = ''
            $summary = ''
            $homeUrl = ''
            $pName = $info.PSObject.Properties['name']
            if ($pName -and $pName.Value) { $name = [string]$pName.Value }
            $pSum = $info.PSObject.Properties['summary']
            if ($pSum -and $pSum.Value) { $summary = [string]$pSum.Value }
            $pHome = $info.PSObject.Properties['home_page']
            if ($pHome -and $pHome.Value) { $homeUrl = [string]$pHome.Value }
            if (-not [string]::IsNullOrWhiteSpace($name)) {
                if ([string]::IsNullOrWhiteSpace($homeUrl)) { $homeUrl = 'https://pypi.org/project/' + $name + '/' }
                $text = $summary
                if ($text.Length -gt 400) { $text = $text.Substring(0, 400) + '...' }
                $parsed.Matches += @{ File = $homeUrl; Line = '1'; Text = ($name + ' - ' + $text) }
                $parsed.Summary = 'Найдено результатов: 1.'
                return $parsed
            }
        }
        $parsed.Summary = 'Пакет с таким именем не найден.'
        return $parsed
    }

    # v2.9.0: ЦБ РФ daily JSON - словарь Valute {CODE: {Name, Value, Nominal}},
    # items-массива нет; синтезируем строки по основным кодам валют.
    $valuteProp = $obj.PSObject.Properties['Valute']
    if ($valuteProp -and $null -ne $valuteProp.Value) {
        $addedVal = 0
        foreach ($code in @('USD', 'EUR', 'CNY', 'GBP', 'JPY', 'CHF', 'TRY')) {
            $cp = $valuteProp.Value.PSObject.Properties[$code]
            if (-not $cp -or $null -eq $cp.Value) { continue }
            $v = $cp.Value
            $vName = ''
            $np = $v.PSObject.Properties['Name']
            if ($np -and $np.Value) { $vName = [string]$np.Value }
            $vValue = ''
            $vp = $v.PSObject.Properties['Value']
            if ($vp -and $null -ne $vp.Value) {
                if ($vp.Value -is [double] -or $vp.Value -is [decimal] -or $vp.Value -is [long] -or $vp.Value -is [int]) {
                    $vValue = ([double]$vp.Value).ToString('0.####', [cultureinfo]::InvariantCulture)
                }
                else { $vValue = [string]$vp.Value }
            }
            $vNom = '1'
            $nop = $v.PSObject.Properties['Nominal']
            if ($nop -and $null -ne $nop.Value) { $vNom = [string]$nop.Value }
            if ([string]::IsNullOrWhiteSpace($vValue)) { continue }
            $parsed.Matches += @{ File = 'https://www.cbr-xml-daily.ru/daily_json.js'; Line = '1'; Text = ($code + ' ' + $vName + ' = ' + $vValue + ' руб. за ' + $vNom) }
            $addedVal++
        }
        if ($addedVal -gt 0) {
            $parsed.Summary = 'Найдено результатов: ' + [string]$addedVal + '.'
            return $parsed
        }
    }

    # Поиск массива результатов в известных полях ответа.
    $items = $null
    foreach ($field in @('items', 'results', 'objects', 'crates', 'data', 'packages', 'rows', 'documents', 'matches', 'links', 'organic')) {
        $prop = $obj.PSObject.Properties[$field]
        if ($prop -and $null -ne $prop.Value) { $items = $prop.Value; break }
    }
    if ($null -eq $items -and $obj -is [array]) { $items = $obj }
    # Wikipedia: массив лежит в query.search.
    if ($null -eq $items) {
        $qProp = $obj.PSObject.Properties['query']
        if ($qProp -and $qProp.Value) {
            $sProp = $qProp.Value.PSObject.Properties['search']
            if ($sProp -and $null -ne $sProp.Value) { $items = $sProp.Value }
        }
    }
    # Maven: массив лежит в response.docs.
    if ($null -eq $items) {
        $rProp = $obj.PSObject.Properties['response']
        if ($rProp -and $rProp.Value) {
            $dProp = $rProp.Value.PSObject.Properties['docs']
            if ($dProp -and $null -ne $dProp.Value) { $items = $dProp.Value }
        }
    }
    # Wikipedia-Extract: массив лежит в query.pages, но pages - это объект-
    # словарь { pageid: {...} }; разворачиваем его значения в массив.
    if ($null -eq $items) {
        $qProp2 = $obj.PSObject.Properties['query']
        if ($qProp2 -and $qProp2.Value) {
            $pProp2 = $qProp2.Value.PSObject.Properties['pages']
            if ($pProp2 -and $null -ne $pProp2.Value) {
                if ($pProp2.Value -is [pscustomobject]) {
                    $items = @($pProp2.Value.PSObject.Properties | ForEach-Object { $_.Value })
                }
                elseif ($pProp2.Value -is [array]) {
                    $items = @($pProp2.Value)
                }
            }
        }
    }

    if ($null -eq $items) {
        $parsed.Summary = 'Схема ответа источника не распознана.'
        return $parsed
    }

    $parsed.Matches = @(Get-TeamWorkAISearchSiteMatches -Items $items -SourceName $SourceName)

    if ($parsed.Matches.Count -gt 0) {
        $parsed.Summary = 'Найдено результатов: ' + [string]$parsed.Matches.Count + '.'
    }
    else {
        $parsed.Summary = 'Массив результатов пуст.'
    }

    return $parsed
}

# Преобразование элементов JSON-массива источника в Matches (File/Line/Text).
# URL, заголовок и сниппет читаются из типичных полей; для источников без
# прямой ссылки строится адрес по имени.
function Get-TeamWorkAISearchSiteMatches {
    param(
        [object]$Items,
        [string]$SourceName
    )

    $out = @()

    foreach ($item in @($Items)) {
        if ($out.Count -ge 5) { break }
        if ($null -eq $item) { continue }

        # npm: данные пакета лежат во вложенном объекте package.
        $node = $item
        $pkgProp = $node.PSObject.Properties['package']
        if ($pkgProp -and $pkgProp.Value) { $node = $pkgProp.Value }
        if ($node -is [string]) {
            if (-not [string]::IsNullOrWhiteSpace($node)) {
                $out += @{ File = ''; Line = '1'; Text = $node }
            }
            continue
        }

        # Reddit: элементы поиска лежат во вложенном объекте data
        # ({kind:'t3', data:{title, permalink, url, selftext, ...}}).
        $dProp = $node.PSObject.Properties['data']
        if ($dProp -and $dProp.Value -and ($dProp.Value -isnot [string])) { $node = $dProp.Value }

        $url = ''
        $title = ''
        $text = ''

        foreach ($f in @('html_url', 'web_url', 'gem_uri', 'project_uri', 'homepage_uri', 'source_code_uri', 'url', 'link', 'href', 'uri', 'projectUrl', 'homepage', 'repository', 'permalink')) {
            $p = $node.PSObject.Properties[$f]
            if ($p -and $p.Value -and ($p.Value -is [string])) { $url = [string]$p.Value; break }
        }
        # npm: ссылки в объекте links.
        if ([string]::IsNullOrWhiteSpace($url)) {
            $linksProp = $node.PSObject.Properties['links']
            if ($linksProp -and $linksProp.Value) {
                foreach ($f in @('npm', 'repository', 'homepage')) {
                    $lp = $linksProp.Value.PSObject.Properties[$f]
                    if ($lp -and $lp.Value) { $url = [string]$lp.Value; break }
                }
            }
        }
        # Относительные пути (Reddit permalink и подобные) -> абсолютный URL.
        if (-not [string]::IsNullOrWhiteSpace($url) -and $url.StartsWith('/')) { $url = 'https://www.reddit.com' + $url }
        foreach ($f in @('title', 'full_name', 'name', 'repo_name', 'heading', 'id')) {
            $p = $node.PSObject.Properties[$f]
            if ($p -and $p.Value) { $title = [string]$p.Value; break }
        }
        foreach ($f in @('snippet', 'description', 'short_description', 'summary', 'extract', 'content', 'body', 'text', 'excerpt')) {
            $p = $node.PSObject.Properties[$f]
            if ($p -and $p.Value) { $text = [string]$p.Value; break }
        }

        if ([string]::IsNullOrWhiteSpace($title) -and [string]::IsNullOrWhiteSpace($url) -and [string]::IsNullOrWhiteSpace($text)) { continue }

        # Сниппет может содержать HTML - вырезаем теги и декодируем сущности.
        if ($text -match '<[^>]+>') { $text = [regex]::Replace($text, '<[^>]+>', ' ') }
        $text = [System.Net.WebUtility]::HtmlDecode($text)
        $text = ($text -replace '\s+', ' ').Trim()
        $title = [System.Net.WebUtility]::HtmlDecode($title)

        # Запасные ссылки для источников без прямого URL.
        if ([string]::IsNullOrWhiteSpace($url)) {
            $url = switch ($SourceName) {
                'Wikipedia' { if ($title) { 'https://en.wikipedia.org/wiki/' + ($title -replace ' ', '_') } else { '' } }
                'Wikipedia-Extract' { if ($title) { 'https://en.wikipedia.org/wiki/' + ($title -replace ' ', '_') } else { '' } }
                'Wikipedia-ru' { if ($title) { 'https://ru.wikipedia.org/wiki/' + ($title -replace ' ', '_') } else { '' } }
                'HackerNews' { if ($title) { 'https://hn.algolia.com/?query=' + [uri]::EscapeDataString($title) } else { '' } }
                'Maven'     { if ($title) { 'https://search.maven.org/search?q=' + $title } else { '' } }
                'NuGet'     { if ($title) { 'https://www.nuget.org/packages/' + $title } else { '' } }
                'crates.io' { if ($title) { 'https://crates.io/crates/' + $title } else { '' } }
                'pub.dev'   { if ($title) { 'https://pub.dev/packages/' + $title } else { '' } }
                'Docker Hub'{ if ($title) { 'https://hub.docker.com/search?q=' + $title } else { '' } }
                default { '' }
            }
        }

        $combined = (@($title, $text) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' - '
        if ($combined.Length -gt 400) { $combined = $combined.Substring(0, 400) + '...' }

        $out += @{
            File = $url
            Line = '1'
            Text = $combined
        }
    }

    return $out
}

# Разбор HTML-ответа поисковых систем (Bing, DuckDuckGo) в Matches.
# Парсеры опираются на стабильные маркеры разметки, проверенные вживую:
# Bing - блоки class="b_algo" с заголовком <h2><a href>,
# DuckDuckGo - ссылки class="result__a" с параметром uddg.
function ConvertFrom-TeamWorkAISearchSiteHtml {
    param(
        [string]$Content,
        [string]$SourceName
    )

    $parsed = @{
        Matches = @()
        Summary = ''
    }

    if ([string]::IsNullOrWhiteSpace($Content)) {
        $parsed.Summary = 'Пустой ответ источника.'
        return $parsed
    }

    $out = @()

    if ($SourceName -eq 'Bing') {
        $chunks = $Content -split 'class="b_algo"'
        foreach ($chunk in ($chunks | Select-Object -Skip 1)) {
            if ($out.Count -ge 5) { break }
            $m = [regex]::Match([string]$chunk, '<h2><a[^>]+href="([^"]+)"[^>]*>(.*?)</a></h2>')
            if (-not $m.Success) { continue }
            $url = $m.Groups[1].Value
            # v2.8.1: HTML-сущности декодируются ДО разворота редиректа - в живой
            # разметке href экранирован (&u=a1), и regex [?&]u=a1 его не видел.
            $url = [System.Net.WebUtility]::HtmlDecode($url)
            $title = [regex]::Replace($m.Groups[2].Value, '<[^>]+>', '')
            # Bing прячет конечные ссылки за редиректом ck/a с параметром u=a1<base64>.
            if ($url -match '[?&]u=a1([^&"]+)') {
                $b64 = $Matches[1] -replace '-', '+' -replace '_', '/'
                while ($b64.Length % 4) { $b64 += '=' }
                try {
                    $bytes = [Convert]::FromBase64String($b64)
                    $url = [System.Text.Encoding]::UTF8.GetString($bytes)
                }
                catch {
                    $url = ''
                }
            }
            $snip = ''
            $sm = [regex]::Match([string]$chunk, '(?s)<div class="b_caption">.*?<p[^>]*>(.*?)</p>')
            if ($sm.Success) { $snip = [regex]::Replace($sm.Groups[1].Value, '<[^>]+>', ' ') }
            $title = [System.Net.WebUtility]::HtmlDecode($title)
            $snip = [System.Net.WebUtility]::HtmlDecode($snip)
            $snip = ($snip -replace '\s+', ' ').Trim()
            $combined = (@($title, $snip) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' - '
            if ($combined.Length -gt 400) { $combined = $combined.Substring(0, 400) + '...' }
            if ([string]::IsNullOrWhiteSpace($combined)) { continue }
            $out += @{ File = $url; Line = '1'; Text = $combined }
        }
    }
    elseif ($SourceName -eq 'DuckDuckGo') {
        $chunks = $Content -split 'class="result__a"'
        foreach ($chunk in ($chunks | Select-Object -Skip 1)) {
            if ($out.Count -ge 5) { break }
            $m = [regex]::Match([string]$chunk, 'href="([^"]+)"[^>]*>(.*?)</a>')
            if (-not $m.Success) { continue }
            $url = $m.Groups[1].Value
            $title = [regex]::Replace($m.Groups[2].Value, '<[^>]+>', '')
            # DuckDuckGo прячет ссылки за редиректом с параметром uddg.
            if ($url -match '[?&]uddg=([^&"]+)') {
                try { $url = [System.Net.WebUtility]::UrlDecode($Matches[1]) } catch { $url = '' }
            }
            $snip = ''
            $sm = [regex]::Match([string]$chunk, '(?s)class="result__snippet"[^>]*>(.*?)</a>')
            if ($sm.Success) { $snip = [regex]::Replace($sm.Groups[1].Value, '<[^>]+>', ' ') }
            $title = [System.Net.WebUtility]::HtmlDecode($title)
            $snip = [System.Net.WebUtility]::HtmlDecode($snip)
            $snip = ($snip -replace '\s+', ' ').Trim()
            $combined = (@($title, $snip) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' - '
            if ($combined.Length -gt 400) { $combined = $combined.Substring(0, 400) + '...' }
            if ([string]::IsNullOrWhiteSpace($combined)) { continue }
            $out += @{ File = $url; Line = '1'; Text = $combined }
        }
    }
    elseif ($SourceName -eq 'BingNews') {
        # v2.9.0: Bing News - карточки class="news-card newsitem" с атрибутом
        # url="..." и заголовком в data-title (живая разметка 2026-12-21).
        $chunks = $Content -split 'class="news-card newsitem'
        foreach ($chunk in ($chunks | Select-Object -Skip 1)) {
            if ($out.Count -ge 5) { break }
            $url = ''
            $um = [regex]::Match([string]$chunk, '\burl="([^"]+)"')
            if ($um.Success) { $url = $um.Groups[1].Value }
            $title = ''
            $tm = [regex]::Match([string]$chunk, '\bdata-title="([^"]*)"')
            if ($tm.Success) { $title = $tm.Groups[1].Value }
            if ([string]::IsNullOrWhiteSpace($url)) {
                $am = [regex]::Match([string]$chunk, '<a[^>]+class="title"[^>]+href="([^"]+)"')
                if ($am.Success) { $url = $am.Groups[1].Value }
            }
            if ([string]::IsNullOrWhiteSpace($title)) {
                $hm = [regex]::Match([string]$chunk, '<h2[^>]*>(.*?)</h2>')
                if ($hm.Success) { $title = [regex]::Replace($hm.Groups[1].Value, '<[^>]+>', '') }
            }
            $url = [System.Net.WebUtility]::HtmlDecode($url)
            $title = [System.Net.WebUtility]::HtmlDecode($title)
            if ($url -match '^(#|javascript:|mailto:)') { continue }
            $title = ($title -replace '\s+', ' ').Trim()
            if ($title.Length -gt 300) { $title = $title.Substring(0, 300) + '...' }
            if ([string]::IsNullOrWhiteSpace($title)) { continue }
            $out += @{ File = $url; Line = '1'; Text = ('BingNews: ' + $title) }
        }
    }

    $parsed.Matches = $out
    if ($out.Count -gt 0) {
        $parsed.Summary = 'Найдено результатов: ' + [string]$out.Count + '.'
    }
    else {
        $parsed.Summary = 'Разметка результатов не распознана.'
    }

    return $parsed
}

# Диагностический лог поиска (v2.8.1): счётчики и фрагменты тел источников
# пишутся в файл tmp/teamworkai/search/diag.log рабочего дерева (фолбэк -
# каталог temp), а не в Evidence: модели они только засоряют контекст.
function Write-TeamWorkAISearchDiagLog {
    param(
        [string]$Message
    )

    if ([string]::IsNullOrWhiteSpace($Message)) { return }
    try {
        $root = ''
        try { $root = [string]$script:ActiveWorkspaceRoot } catch { }
        if (-not [string]::IsNullOrWhiteSpace($root)) {
            $dir = Join-Path $root 'tmp\teamworkai\search'
        }
        else {
            $dir = Join-Path ([System.IO.Path]::GetTempPath()) 'teamworkai_search'
        }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' | ' + ($Message -replace '[\r\n]+', ' ')
        [System.IO.File]::AppendAllText((Join-Path $dir 'diag.log'), $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    }
    catch { }
}

# Детальное сообщение о сбое источника белого списка для отчёта модели.
# Включает имя источника, HTTP-статус, характер сбоя (транспорт, формат
# ответа) и адрес запроса. Фрагмент тела ответа (Snippet) v2.8.1 уходит
# только в лог диагностики - в сообщение модели он не попадает.
function Format-TeamWorkAISearchSourceFailure {
    param(
        [string]$SourceName,
        [string]$Uri,
        [int]$StatusCode = 0,
        [string]$Kind = 'http',
        [string]$Detail = '',
        [string]$Snippet = ''
    )

    $statusText = if ($StatusCode -gt 0) { 'HTTP ' + [string]$StatusCode } else { 'без HTTP-статуса' }

    $kindText = switch ($Kind) {
        'http'    { 'транспортная ошибка запроса' }
        'empty'   { 'пустое тело ответа' }
        'notjson' { 'тело ответа не является JSON' }
        'schema'  { 'схема ответа не распознана - формат ответа источника изменился' }
        'markup'  { 'HTML-разметка не распознана - формат ответа источника изменился' }
        default   { 'сбой источника' }
    }

    $msg = [string]$SourceName + ' [' + $statusText + ']: ' + $kindText
    if (-not [string]::IsNullOrWhiteSpace($Detail)) { $msg += ' - ' + $Detail }
    $msg += '. Адрес: ' + [string]$Uri

    if (-not [string]::IsNullOrWhiteSpace($Snippet)) {
        $clean = $Snippet -replace '[\r\n\t]+', ' '
        $clean = $clean -replace '\s{2,}', ' '
        $clean = $clean.Trim()
        if ($clean.Length -gt 200) { $clean = $clean.Substring(0, 200) + '...' }
        if (-not [string]::IsNullOrWhiteSpace($clean)) {
            Write-TeamWorkAISearchDiagLog ('Source failure body [' + [string]$SourceName + '] ' + [string]$Uri + ': ' + $clean)
        }
    }

    return $msg
}

# Основная функция детерминированного поиска по белому списку сайтов.
# Обходит нерабочий эндпоинт 127.0.0.1:8080/api/v1/search: запросы идут
# Разбор серверной выдачи нативного поискового эндпоинта (Kind=native):
# универсальные правила (без site-specific паттернов): только те же хосты;
# навигационные блоки (nav/header/footer/aside + шумовые контейнеры по
# class/id) вырезаются ДО сбора якорей; релевантность - по ЦЕЛЫМ словам
# запроса: score = число разных слов, strict = мин(2, числу слов запроса),
# строгие идут первыми по score. Контентные ссылки отфильтрованной сервером
# выдачи без слов запроса помечаются в Text и НЕ считаются hit для
# диспетчера - иначе навигационный джанк глушит универсальные источники.
function ConvertFrom-TeamWorkAISearchNativeSearch {
    param(
        [string]$Content,
        [string]$SourceName = '',
        [string]$BaseUri = '',
        [string]$Query = ''
    )

    $parsed = @{ Matches = @(); Summary = '' }
    if ([string]::IsNullOrWhiteSpace($Content)) {
        $parsed.Summary = 'Пустой ответ источника.'
        return $parsed
    }

    $baseHost = ''
    try { $baseHost = ([uri]$BaseUri).Host } catch { $baseHost = '' }

    # Целые слова запроса (>=3 символов). Раньше матчился 4-символьный префикс:
    # "шутка про новый год" совпадал с "все новые за день" и "лучшие прошлых
    # лет" - навигация сайта проходила как результат. Теперь только целые слова.
    $words = @()
    if (-not [string]::IsNullOrWhiteSpace($Query)) {
        $words = @([regex]::Split($Query, '\W+') | Where-Object { $_.Length -ge 3 } | Select-Object -Unique)
    }
    # Строгий порог: 2 целых слова, но не больше, чем слов в запросе -
    # однословный запрос требует 1 совпадения, многословный - 2.
    $strictNeed = 1
    if ($words.Count -ge 2) { $strictNeed = 2 }

    # Universal preprocessing: навигационные блоки вырезаются ДО сбора якорей
    # (та же логика, что в ConvertFrom-TeamWorkAISearchHtmlToText для read_url).
    # Без этого меню любого сайта попадает в результаты в порядке документа -
    # именно так топ-1 всех запросов был /release/anekdot/day/.
    $work = $Content
    $work = [regex]::Replace($work, '(?s)<!--.*?-->', ' ')
    $work = [regex]::Replace($work, '(?is)<(script|style|noscript|svg|iframe|object|template|form|button|select)\b.*?</\1\s*>', ' ')
    foreach ($tagName in @('nav', 'aside', 'footer', 'header')) {
        $work = Remove-TeamWorkAISearchHtmlTagBlock -Html $work -TagName $tagName
    }
    $nativeNoiseTokens = 'nav|navbar|navigation|menu|submenu|sidebar|breadcrumb|cookie|banner|advert|advertisement|promo|social|share|related|popup|modal|pagination|pager|comment|topbar|toolbar|dropdown|footer|copyright|legal|disclaimer|rubric|catalog'
    foreach ($tagName in @('div', 'section', 'ul', 'ol')) {
        $work = Remove-TeamWorkAISearchHtmlTagBlock -Html $work -TagName $tagName -NoiseTokens $nativeNoiseTokens
    }

    $seen = @{}
    # Два слоя результатов: strict - целые слова запроса (сами по себе ответы
    # поиска), content - контентные ссылки отфильтрованной сервером выдачи без
    # слов запроса (помечаются в Text, НЕ считаются hit для диспетчера).
    $strictItems = New-Object 'System.Collections.Generic.List[hashtable]'
    $contentItems = New-Object 'System.Collections.Generic.List[hashtable]'
    $anchorRx = '(?is)<a\b[^>]*?href\s*=\s*(?:"([^"]*)"|''([^'']*)''|([^\s>]+))[^>]*>(.*?)</a\s*>'
    foreach ($am in [regex]::Matches($work, $anchorRx)) {
        if ($strictItems.Count -ge 5 -and $contentItems.Count -ge 3) { break }
        $href = [string]$am.Groups[1].Value
        if ([string]::IsNullOrWhiteSpace($href)) { $href = [string]$am.Groups[2].Value }
        if ([string]::IsNullOrWhiteSpace($href)) { $href = [string]$am.Groups[3].Value }
        if ([string]::IsNullOrWhiteSpace($href)) { continue }
        $href = [System.Net.WebUtility]::HtmlDecode($href)
        if ($href -match '^(#|javascript:|mailto:|tel:|data:)') { continue }
        $text = [System.Net.WebUtility]::HtmlDecode(($am.Groups[4].Value -replace '(?s)<[^>]+>', ' '))
        $text = ($text -replace '\s+', ' ').Trim()

        $abs = $href
        if ($href -match '^(?i)https?://') {
            try {
                if (([uri]$href).Host -ne $baseHost) { continue }
            }
            catch { continue }
        }
        else {
            if ([string]::IsNullOrWhiteSpace($baseHost)) { continue }
            try { $abs = ([uri]::new([uri]$BaseUri, $href)).AbsoluteUri } catch { continue }
        }
        if ($seen.ContainsKey($abs)) { continue }

        $haystack = ($text + ' ' + $abs).ToLowerInvariant()
        $score = 0
        foreach ($w in $words) {
            $wl = $w.ToLowerInvariant()
            # Целое слово: границы (?<!\w)/(?!\w); \w в .NET включает кириллицу,
            # поэтому "про" не совпадает внутри "прошлых", а "год" - в "годовому".
            if ($haystack -match ('(?<!\w)' + [regex]::Escape($wl) + '(?!\w)')) { $score++ }
        }

        if ($words.Count -gt 0 -and $score -ge $strictNeed) {
            if ($strictItems.Count -ge 5) { continue }
            if ($text.Length -lt 5) { continue }
            $seen[$abs] = $true
            $snippet = $text
            if ($snippet.Length -gt 200) { $snippet = $snippet.Substring(0, 200) + '...' }
            $strictItems.Add(@{ Idx = $strictItems.Count; Score = $score; File = $abs; Text = ($SourceName + ': ' + $snippet) })
        }
        elseif ($text.Length -ge 20) {
            if ($contentItems.Count -ge 3) { continue }
            $seen[$abs] = $true
            $snippet = $text
            if ($snippet.Length -gt 200) { $snippet = $snippet.Substring(0, 200) + '...' }
            $contentItems.Add(@{ Idx = $contentItems.Count; File = $abs; Text = ($SourceName + ': ' + $snippet + ' (без слов запроса)') })
        }
    }

    # Строгие - первыми, по числу совпадений слов запроса, при равенстве - по
    # порядку документа; контентные (помеченные) - только после них.
    $ordered = @($strictItems | Sort-Object -Property @{Expression = 'Score'; Descending = $true}, @{Expression = 'Idx'; Descending = $false})
    foreach ($it in $ordered) {
        $parsed.Matches += @{ File = [string]$it.File; Text = [string]$it.Text; Tier = 'strict' }
    }
    foreach ($it in $contentItems) {
        $parsed.Matches += @{ File = [string]$it.File; Text = [string]$it.Text; Tier = 'content' }
    }

    if (@($parsed.Matches).Count -eq 0) {
        $parsed.Summary = 'Разметка результатов не распознана.'
    }
    else {
        $parsed.Summary = 'Разобрано: строгих совпадений ' + [string]$strictItems.Count + ', контентных ' + [string]$contentItems.Count + '.'
    }
    return $parsed
}

# v2.9.0: доменные рецепты - универсальная лестница произвольного веб-запроса.
# Рецепты строятся только по живым проверенным SSR-эндпоинтам (пробы
# 2026-12-21). Пустая лестница для нерелевантных запросов, Рецепты - для
# билетов/погоды/валют/новостей. Добавляется в Evidence Search-Sites
# (ветки found и not_found).
function Get-TeamWorkAISearchDomainRecipe {
    param([string]$Query)

    if ([string]::IsNullOrWhiteSpace($Query)) { return '' }
    $out = @()

    if ($Query -match '(?i)авиабилет|авиа.билет|деш[её]в[ыаые] билет|билет[аы]? (?:на самол|из |в |туда)|перел[её]т|aviasales|flight') {
        $out += 'Билеты: у Авиасейлс есть SSR-страницы цен https://www.aviasales.ru/routes/<IATA1>/<IATA2> (Москва=mow, СПб=led, Анталия=ayt, Стамбул=ist; IATA незнакомого города найдите через search) - там цены, прямые рейсы, динамика; главная https://www.aviasales.ru/ - популярные направления с ценами. НЕ читайте https://www.aviasales.ru/search/ и Google Flights - это SPA-оболочки без цен.'
    }
    if ($Query -match '(?i)погод|weather|температур|прогноз|дожд|снег') {
        $out += 'Погода: read_url https://yandex.ru/pogoda/ru/<latin-city> (Москва=moscow; SSR с текстом прогноза) ИЛИ open-meteo JSON в 2 шага: 1) https://geocoding-api.open-meteo.com/v1/search?name=<город> -> координаты; 2) https://api.open-meteo.com/v1/forecast?latitude=..&longitude=..&current=temperature_2m.'
    }
    if ($Query -match '(?i)курс (валют|доллара|евро|юаня|рубля|обмена)|валют|обменн|currency|exchange rate|доллар|евро|юан') {
        $out += 'Валюты: read_url https://www.cbr-xml-daily.ru/daily_json.js - JSON курсов ЦБ (Valute.USD/EUR/CNY -> Value).'
    }
    if ($Query -match '(?i)новост|news') {
        $out += 'Новости: в белом списке есть BingNews (серверная выдача Bing News) - обычный search(scope=sites) с этим запросом уже опрашивает её.'
    }
    if ($out.Count -eq 0) {
        return ' Лестница: search -> (нативный эндпоинт или рецепт, если есть) -> read_url на SSR-страницу -> если SPA_SHELL: XHR/JSON из HTML либо честный ответ с причиной.'
    }
    return (' Рецепты: ' + (@($out) -join ' '))
}

# напрямую к источникам в фиксированном порядке. Категория all - все
# источники; qa, docs, web, registry - только выбранная группа.
function Search-Sites {
    param(
        [string]$Query,
        [string]$Category = 'all'
    )

    $searchResult = @{
        Status = 'not_found'
        Anchor = $null
        Evidence = ''
        CharactersRead = 0
        Scope = 'sites'
        Language = ''
        FilesRead = 0
        UnreadableFiles = 0
        StopReason = 'completed'
        Matches = @()
        Error = $null
    }

    if ([string]::IsNullOrWhiteSpace($Query)) {
        $searchResult.Status = 'error'
        $searchResult.Error = 'Query is empty.'
        return $searchResult
    }

    # sites ALWAYS query external sources, so this scope must respect
    # the same network gate as web. Without it the dispatcher
    # fallbacks (web->sites, auto->sites) bypassed the refusal.
    # Политика 2.8.0: при AllowInternet=false скоуп не блокируется целиком -
    # остаются локальные источники (SearXNG), если разрешён AllowLocalNetwork.
    # Финальная фильтрация источников по политике - ниже, после выборки категории.
    $sitesPolicy = Get-TeamWorkAISearchNetworkPolicyState
    $sitesInternetAllowed = [bool]$sitesPolicy.Internet

    if (-not $script:SearchCache) { $script:SearchCache = @{} }

    $categoryKey = if ([string]::IsNullOrWhiteSpace($Category)) { 'all' } else { $Category.Trim().ToLower() }

    $cacheKey = "sites|$categoryKey|$Query"
    if ($script:SearchCache.ContainsKey($cacheKey)) {
        $cached = $script:SearchCache[$cacheKey]
        # A cache hit restores the STORED status. 'found' only with
        # actual matches; an empty cached answer must not look like a find and
        # stop the auto dispatcher.
        if ($cached -is [hashtable]) {
            $searchResult.Status = [string]$cached.Status
            $searchResult.Evidence = $cached.Evidence
            $searchResult.Matches = $cached.Matches
        }
        else {
            # Legacy string-only entries carried evidence only, never matches.
            $searchResult.Status = 'not_found'
            $searchResult.Evidence = [string]$cached
        }
        if ([string]::IsNullOrWhiteSpace([string]$searchResult.Status)) { $searchResult.Status = 'not_found' }
        if ($searchResult.Status -eq 'found' -and @($searchResult.Matches).Count -eq 0) { $searchResult.Status = 'not_found' }
        $searchResult.CharactersRead = $Query.Length
        return $searchResult
    }

    $allSources = Get-TeamWorkAISearchSources
    $sources = @($allSources | Where-Object { $categoryKey -eq 'all' -or ([string]$_.Category) -eq $categoryKey })

    # v2.8.2: нативные эндпоинты (Kind=native) исключаются из основного
    # цикла - они подключаются только фолбэком ниже, когда обычные
    # источники дали мало совпадений.
    $nativeSources = @($allSources | Where-Object { [string]$_.Kind -eq 'native' -and ($categoryKey -eq 'all' -or [string]$_.Category -eq $categoryKey) })
    $sources = @($sources | Where-Object { [string]$_.Kind -ne 'native' })

    if ($sources.Count -eq 0 -and $nativeSources.Count -eq 0) {
        $searchResult.Status = 'error'
        $searchResult.Error = 'Unknown category: ' + $Category
        return $searchResult
    }

    # Политика сети на уровне источников: без интернета остаются только
    # локальные источники (SearXNG), и только при включённой локальной сети.
    if (-not $sitesInternetAllowed) {
        $localSources = @($sources | Where-Object { Test-TeamWorkAISearchLocalUri -Uri ([string]$_.Uri) })
        if ($sitesPolicy.Local -and $localSources.Count -gt 0) {
            $sources = $localSources
        }
        else {
            $searchResult.Status = 'error'
            $searchResult.Error = 'NETWORK_POLICY_DENIED: internet access is disabled by AllowInternet, и локальные источники (SearXNG) недоступны (не установлен или выключен AllowLocalNetwork).'
            $searchResult.Evidence = 'Internet access disabled by AllowInternet.'
            return $searchResult
        }
    }

    $encoded = [uri]::EscapeDataString($Query)
    # Расширение покрытия источников после починки сети и бюджетов.
    $maxSources = 10
    $maxPerSource = 3
    $maxMatches = 8
    $maxHitSources = 3
    $queried = 0
    $hitSources = 0
    $usedNames = @()
    $errors = @()
    $hints = @()
    $skippedNames = @()

    # Адаптивный диспетчер: источники в кулдауне не долбим, но даём
    # модели подсказку сменить эндпоинт или запрос.
    $queryHasCyrillic = ($Query -match '[\u0410-\u044F\u0401\u0451]')
    $nativeQueried = 0
    $nativeAdded = 0
    $candidates = @()
    # v2.8.2: кириллический запрос - нативные эндпоинты ПЕРВЫМИ: серверная
    # выдача русскоязычных сайтов точнее индексов поисковиков (проверено
    # вручную). Для латиницы нативы не участвуют - их контент
    # в основном русскоязычный.
    if ($queryHasCyrillic) { $candidates += $nativeSources }
    foreach ($source in $sources) {
        # Точное имя пакета имеет смысл искать только если запрос похож на него.
        if ([string]$source.Kind -eq 'exact' -and $Query -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { continue }
        # v2.9.0: When-гейт категорийных источников (BingNews/CBRDaily) -
        # опрос только при релевантном запросе.
        if (-not [string]::IsNullOrWhiteSpace([string]$source.When) -and $Query -notmatch [string]$source.When) { continue }
        # Кириллица в запросе: en.wikipedia даёт пустые страницы и ложные
        # сбои схемы - их покрывает Wikipedia-ru (в топ-10 реестра).
        if ($Query -match '[\u0410-\u044F\u0401\u0451]' -and ([string]$source.Name -eq 'Wikipedia' -or [string]$source.Name -eq 'Wikipedia-Extract')) { continue }
        if (Test-TeamWorkAISearchSourceAvailable -Name ([string]$source.Name)) {
            $candidates += $source
        }
        else {
            $skippedNames += [string]$source.Name
            $hints += (Get-TeamWorkAISearchSourceHint -SourceName ([string]$source.Name) -Health (Get-TeamWorkAISearchSourceHealth -Name ([string]$source.Name)))
        }
    }

    # Гарантия "не рубить": если все в кулдауне, берём один с
    # наименьшим остатком - запрос всё равно уходит наружу.
    if ($candidates.Count -eq 0 -and $sources.Count -gt 0) {
        $earliest = $null
        foreach ($source in $sources) {
            if ([string]$source.Kind -eq 'exact' -and $Query -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { continue }
            $h = Get-TeamWorkAISearchSourceHealth -Name ([string]$source.Name)
            if ($null -eq $h.CooldownUntil) { $earliest = $source; break }
            if ($null -eq $earliest) { $earliest = $source }
            else {
                $hE = Get-TeamWorkAISearchSourceHealth -Name ([string]$earliest.Name)
                if ($h.CooldownUntil -lt $hE.CooldownUntil) { $earliest = $source }
            }
        }
        if ($null -ne $earliest) {
            $candidates = @($earliest)
            $skippedNames = @($skippedNames | Where-Object { $_ -ne [string]$earliest.Name })
        }
    }

    foreach ($source in $candidates) {
        if ($queried -ge $maxSources) { break }
        if ($searchResult.Matches.Count -ge $maxMatches) { break }
        if ($hitSources -ge $maxHitSources) { break }

        $uri = ([string]$source.Uri).Replace('{q}', $encoded)
        $queried++
        if ([string]$source.Kind -eq 'native') { $nativeQueried++ }
        $http = Invoke-TeamWorkAISearchGet -Uri $uri

        if (-not $http.Success) {
            # Неудача: растим счётчик, при 3 подряд - короткий кулдаун.
            Update-TeamWorkAISearchSourceHealth -Name ([string]$source.Name) -Query $Query -Success $false -StatusCode ([int]$http.StatusCode)
            $errors += (Format-TeamWorkAISearchSourceFailure -SourceName ([string]$source.Name) -Uri $uri -StatusCode ([int]$http.StatusCode) -Kind 'http' -Detail ([string]$http.Error))
            $h = Get-TeamWorkAISearchSourceHealth -Name ([string]$source.Name)
            if ([int]$h.Fails -ge 2) {
                $hints += (Get-TeamWorkAISearchSourceHint -SourceName ([string]$source.Name) -Health $h)
            }
            continue
        }

        # Сервер ответил - эндпоинт жив, даже если совпадений нет.
        Update-TeamWorkAISearchSourceHealth -Name ([string]$source.Name) -Query $Query -Success $true -StatusCode ([int]$http.StatusCode)

        $parsed = if ([string]$source.Kind -eq 'html') {
            ConvertFrom-TeamWorkAISearchSiteHtml -Content $http.Content -SourceName ([string]$source.Name)
        }
        elseif ([string]$source.Kind -eq 'native') {
            ConvertFrom-TeamWorkAISearchNativeSearch -Content $http.Content -SourceName ([string]$source.Name) -BaseUri $uri -Query $Query
        }
        else {
            ConvertFrom-TeamWorkAISearchSiteJson -Content $http.Content -SourceName ([string]$source.Name) -Kind ([string]$source.Kind)
        }

        # Диагностика формата ответа: сервер ответил, но разбор не дал
        # совпадений из-за изменения схемы или разметки источника.
        # Такой сбой фиксируется с фрагментом тела ответа, чтобы модель
        # могла назвать конкретный фейл в отчёте.
        if (@($parsed.Matches).Count -eq 0 -and ([string]$parsed.Summary -match 'не распознана|не является JSON|Пустой ответ')) {
            $failKind = 'schema'
            if ([string]$source.Kind -eq 'html') { $failKind = 'markup' }
            if ([string]$parsed.Summary -match 'не является JSON') { $failKind = 'notjson' }
            if ([string]$parsed.Summary -match 'Пустой ответ') { $failKind = 'empty' }
            # П5 (бывший P3-4): рост счётчиков сбоев формата. notjson
            # считается сбоем схемы (тело не разобрано как JSON).
            switch ($failKind) {
                'markup' { $script:SearchSourceMarkupFailures++ }
                'empty'  { $script:SearchSourceEmptyResponses++ }
                default  { $script:SearchSourceSchemaFailures++ }
            }
            $errors += (Format-TeamWorkAISearchSourceFailure -SourceName ([string]$source.Name) -Uri $uri -StatusCode ([int]$http.StatusCode) -Kind $failKind -Detail ([string]$parsed.Summary) -Snippet ([string]$http.Content))
        }

        $added = 0
        $addedStrict = 0
        foreach ($siteMatch in @($parsed.Matches)) {
            if ($added -ge $maxPerSource) { break }
            if ($searchResult.Matches.Count -ge $maxMatches) { break }
            $matchTier = [string]$siteMatch.Tier
            if ([string]::IsNullOrWhiteSpace($matchTier)) { $matchTier = 'strict' }
            $searchResult.Matches += @{
                File = [string]$siteMatch.File
                Line = '1'
                Text = [string]$siteMatch.Text
                Tier = $matchTier
            }
            $added++
            # v2.8.3: hit диспетчера (maxHitSources=3) считается ТОЛЬКО по
            # строгим совпадениям (целые слова запроса). Контентные ссылки без
            # слов запроса не должны прерывать опрос универсальных источников:
            # иначе нативный джанк глушит погоду/билеты/версии для кириллицы
            # (прогон 20261221-160156: 3 источника - все нативы, Bing не опрошен).
            if ($matchTier -eq 'strict') { $addedStrict++ }
        }

        if ($addedStrict -gt 0) { $hitSources++ }
        if ($added -gt 0) {
            $usedNames += [string]$source.Name
        }
    }

    # v2.8.2: фолбэк нативных поисковых эндпоинтов - серверная выдача
    # доверенных сайтов, когда обычные источники дали меньше 3 совпадений.
    # Индексы поисковиков мусорят на разговорных запросах, а серверный
    # поиск сайта отдаёт релевантные страницы. Счётчик уходит в diag.log.
    # v2.8.2: дозапрос нативов, если кириллический запрос всё ещё имеет
    # меньше 3 совпадений (в основном цикле нативы уже участвовали).
    if ($queryHasCyrillic -and $searchResult.Matches.Count -lt 3 -and $sitesInternetAllowed) {
        foreach ($source in $nativeSources) {
            if ($usedNames -contains [string]$source.Name) { continue }
            if ($searchResult.Matches.Count -ge $maxMatches) { break }
            if ($nativeQueried -ge 6) { break }
            if (-not (Test-TeamWorkAISearchSourceAvailable -Name ([string]$source.Name))) { continue }
            $uri = ([string]$source.Uri).Replace('{q}', $encoded)
            $queried++
            $nativeQueried++
            $http = Invoke-TeamWorkAISearchGet -Uri $uri
            if (-not $http.Success) {
                Update-TeamWorkAISearchSourceHealth -Name ([string]$source.Name) -Query $Query -Success $false -StatusCode ([int]$http.StatusCode)
                continue
            }
            Update-TeamWorkAISearchSourceHealth -Name ([string]$source.Name) -Query $Query -Success $true -StatusCode ([int]$http.StatusCode)
            $parsed = ConvertFrom-TeamWorkAISearchNativeSearch -Content $http.Content -SourceName ([string]$source.Name) -BaseUri $uri -Query $Query
            if (@($parsed.Matches).Count -eq 0) {
                $script:SearchSourceMarkupFailures++
                $errors += (Format-TeamWorkAISearchSourceFailure -SourceName ([string]$source.Name) -Uri $uri -StatusCode ([int]$http.StatusCode) -Kind 'markup' -Detail ([string]$parsed.Summary) -Snippet ([string]$http.Content))
            }
            $added = 0
            foreach ($siteMatch in @($parsed.Matches)) {
                if ($added -ge $maxPerSource) { break }
                if ($searchResult.Matches.Count -ge $maxMatches) { break }
                $matchTier = [string]$siteMatch.Tier
                if ([string]::IsNullOrWhiteSpace($matchTier)) { $matchTier = 'strict' }
                $searchResult.Matches += @{
                    File = [string]$siteMatch.File
                    Line = '1'
                    Text = [string]$siteMatch.Text
                    Tier = $matchTier
                }
                $added++
            }
            $nativeAdded += $added
            if ($added -gt 0) {
                $usedNames += [string]$source.Name
            }
        }
    }
    if ($nativeQueried -gt 0) {
        Write-TeamWorkAISearchDiagLog ('native_search: queried=' + [string]$nativeQueried + ' added=' + [string]$nativeAdded + ' matches_total=' + [string]$searchResult.Matches.Count + ' names=' + (@($usedNames) -join ',') + ' query=' + $Query)
    }

    # Подсказки диспетчера по кулдаунам и ошибкам.
    $hintText = ''
    if ($hints.Count -gt 0) {
        $hintText = ' Подсказки диспетчера: ' + (@($hints | Select-Object -Unique) -join ' ')
    }
    $skipText = ''
    if ($skippedNames.Count -gt 0) {
        $skipText = ' Источники в кулдауне (пропущены): ' + ($skippedNames -join ', ') + '.'
    }

    # Сводный текст детальных сбоев источников: имя, HTTP-статус, причина,
    # адрес и фрагмент ответа - для отчёта модели о конкретном фейле.
    $errText = ''
    if ($errors.Count -gt 0) {
        $errText = @($errors) -join ' | '
        if ($errText.Length -gt 1500) { $errText = $errText.Substring(0, 1500) + '...' }
    }

    # v2.8.1: счётчики сбоев формата уходят в лог диагностики, а не в
    # Evidence модели. $formatDiagText остаётся пустым - существующие
    # конкатенации в Evidence (found/not_found) добавляют ноль символов.
    $formatDiagText = ''
    if ([int]$script:SearchSourceSchemaFailures -gt 0 -or [int]$script:SearchSourceMarkupFailures -gt 0 -or [int]$script:SearchSourceEmptyResponses -gt 0) {
        Write-TeamWorkAISearchDiagLog ('Search-Sites format counters: search_source_schema_failures=' + [string][int]$script:SearchSourceSchemaFailures + ', search_source_markup_failures=' + [string][int]$script:SearchSourceMarkupFailures + ', search_source_empty_responses=' + [string][int]$script:SearchSourceEmptyResponses + '.')
    }

    # v2.9.0: доменные рецепты/лестница добавляются в обе ветки Evidence.
    $recipeText = Get-TeamWorkAISearchDomainRecipe -Query $Query

    if ($searchResult.Matches.Count -gt 0) {
        # Продвижение найдено: сбрасываем счётчики, чтобы не рубить
        # приносящее результаты исследование.
        Reset-TeamWorkAISearchSourceHealth
        $searchResult.Status = 'found'
        $sourcesText = if ($usedNames.Count -gt 0) { $usedNames -join ', ' } else { '-' }
        $warnText = ''
        if (-not [string]::IsNullOrWhiteSpace($errText)) {
            $warnText = ' Предупреждения по источникам: ' + $errText
        }
        $searchResult.Evidence = 'ПОИСК ПО САЙТАМ: запрос "' + $Query + '". Белый список, порядок фиксирован. Источники с результатами: ' + $sourcesText + '. Запрошено источников: ' + [string]$queried + '. Найдено совпадений: ' + [string]$searchResult.Matches.Count + '. Прямые запросы к источникам вместо эндпоинта 127.0.0.1:8080/api/v1/search. Следующий шаг (двухэтапный поиск): выберите 1-2 лучшие ссылки из Matches и вызовите search(scope=read_url, url="<ссылка>", query="<что искать на странице>") - страница будет прочитана целиком и очищена от скриптов, навигации и рекламы.' + $skipText + $hintText + $warnText + $formatDiagText + $recipeText
        $searchResult.CharactersRead = $Query.Length
        Set-TeamWorkAISearchCacheEntry -Key $cacheKey -Value @{
            # The ORIGINAL status is stored, not an unconditional 'found'.
            Status = $searchResult.Status
            Evidence = $searchResult.Evidence
            Matches = $searchResult.Matches
        }
    }
    else {
        if ([string]::IsNullOrWhiteSpace($errText)) { $errText = 'Источники не вернули результатов.' }
        $searchResult.Status = 'not_found'
        $searchResult.Evidence = 'ПОИСК ПО САЙТАМ: результатов нет. Запрошено источников: ' + [string]$queried + '. Ошибки: ' + $errText + $skipText + $hintText + $formatDiagText + $recipeText + ' Подсказка: если адрес страницы уже известен, читайте его напрямую через search(scope=read_url, url="..."); иначе повторите поиск с более короткой формулировкой.'
        $searchResult.Error = $errText
    }

    return $searchResult
}

# ============================ NETWORK DIAGNOSIS =============================
# Диагностика состояния сети для внешних скоупов поиска.
# Возвращает текст, объясняющий модели одно из состояний:
# - AllowInternet = false: заглушка в настройках TeamWorkAI.ps1, интернет запрещён проектом;
# - интернет разрешён, но локальной сети нет вообще;
# - интернет разрешён, локальная сеть есть, но выход на внешний IP заблокирован
#   (возможно, на роутере запрещён выход для этого компьютера);
# - сеть работает, причина сбоя поиска не в сети.
# Результат кэшируется на 60 секунд, чтобы не задерживать каждый запрос.

function Test-TeamWorkAISearchTcpEndpoint {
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

function Get-TeamWorkAISearchNetworkDiagnosis {
    # Кэш на 60 секунд: повторные падения поиска не должны каждый раз ждать таймауты.
    if ($null -ne $script:NetworkDiagnosisCache) {
        if (((Get-Date) - $script:NetworkDiagnosisCache.When).TotalSeconds -lt 60) {
            return [string]$script:NetworkDiagnosisCache.Text
        }
    }

    # Значение AllowInternet: сначала env-переменная (надёжна для runspace и
    # дочерних процессов), затем прямое чтение переменной из скоупа TeamWorkAI.ps1.
    $allowRaw = [string]$env:TEAMWORKAI_ALLOW_INTERNET
    if ([string]::IsNullOrWhiteSpace($allowRaw)) {
        $allowValue = $AllowInternet
        if ($null -ne $allowValue) { $allowRaw = [string]$allowValue }
    }

    $allowKnown = -not [string]::IsNullOrWhiteSpace($allowRaw)
    $allowAllowed = $allowKnown -and (($allowRaw -eq 'True') -or ($allowRaw -eq '1'))

    $diagText = ''
    if ($allowKnown -and -not $allowAllowed) {
        $diagText = 'ДИАГНОСТИКА СЕТИ: доступ в интернет запрещён настройкой проекта AllowInternet = ' + $allowRaw + ' (заглушка в TeamWorkAI.ps1). Внешние запросы не выполняются по политике проекта.'
    }
    else {
        $allowLabel = 'AllowInternet неизвестен в этой сессии'
        if ($allowKnown) { $allowLabel = 'AllowInternet = ' + $allowRaw }

        $localNet = $false
        try {
            $localNet = [System.Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable()
        }
        catch {
            $localNet = $false
        }

        if (-not $localNet) {
            $diagText = 'ДИАГНОСТИКА СЕТИ: ' + $allowLabel + ', но локальной сети нет вообще - сетевые адаптеры неактивны. Проверьте кабель или Wi-Fi подключение.'
        }
        else {
            $externalOk = (Test-TeamWorkAISearchTcpEndpoint -HostName '1.1.1.1' -Port 443 -TimeoutMs 2000) -or (Test-TeamWorkAISearchTcpEndpoint -HostName '8.8.8.8' -Port 53 -TimeoutMs 2000)
            if ($externalOk) {
                $diagText = 'ДИАГНОСТИКА СЕТИ: ' + $allowLabel + ', локальная сеть и внешний IP доступны - сеть работает, причина сбоя поиска не в сети.'
            }
            else {
                $diagText = 'ДИАГНОСТИКА СЕТИ: ' + $allowLabel + ', локальная сеть есть, но выход на внешний IP заблокирован (1.1.1.1:443 и 8.8.8.8:53 недоступны). Возможно, на роутере или в брандмауэре запрещён выход в интернет для этого компьютера.'
            }
        }
    }

    $script:NetworkDiagnosisCache = @{
        When = Get-Date
        Text = $diagText
    }
    return $diagText
}

# ============================ PAGE READER (read_url) ========================
# Двухэтапный поиск, этап 2. Этап 1 - search(scope=sites|web) возвращает
# список ссылок (Matches, поле File = URL). Этап 2 - search(scope=read_url,
# url="...", query="...") скачивает выбранную страницу и ОЧИЩАЕТ её:
# вырезаются script/style/head, nav/aside/footer/header, рекламные и
# навигационные контейнеры по class/id, HTML-комментарии и сами теги;
# JSON-ответы разворачиваются в пары "путь: значение". Модель получает
# читаемый текст ограниченного размера вместо сырого HTML/JSON - именно
# это устраняет "мусорные ответы" от инструментов поиска.

# Проверка class/id атрибутов открывающего тега на шумовые ключевые слова
# (реклама, навигация, куки, соцсети). Границы слов обязательны: токен 'ads'
# не должен срабатывать внутри 'downloads'.
function Test-TeamWorkAISearchNoiseAttrs {
    param(
        [string]$OpenTag,
        [string]$Tokens
    )

    if ([string]::IsNullOrWhiteSpace($Tokens)) { return $false }

    $attrMatches = [regex]::Matches($OpenTag, '(?i)\b(?:class|id)\s*=\s*(?:"([^"]*)"|''([^'']*)'')')
    foreach ($am in $attrMatches) {
        $value = [string]$am.Groups[1].Value
        if ([string]::IsNullOrWhiteSpace($value)) { $value = [string]$am.Groups[2].Value }
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        if ($value -match ('(?i)(?:^|[^a-zA-Z])(?:' + $Tokens + ')(?:s)?(?:[^a-zA-Z]|$)')) { return $true }
    }
    return $false
}

# Удаление контейнеров <tag ...>...</tag> целиком (с содержимым).
# NoiseTokens пуст - удаляются ВСЕ блоки этого тега; иначе - только блоки,
# у которых class/id совпадает с шумовым токеном. Вложенность одноимённых
# тегов учитывается поиском парной закрывающей скобки.
function Remove-TeamWorkAISearchHtmlTagBlock {
    param(
        [string]$Html,
        [string]$TagName,
        [string]$NoiseTokens = ''
    )

    if ([string]::IsNullOrWhiteSpace($Html)) { return $Html }

    $openRegex = [regex]::new('<' + [regex]::Escape($TagName) + '\b[^>]*>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $closeRegex = [regex]::new('</' + [regex]::Escape($TagName) + '\s*>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

    $builder = New-Object System.Text.StringBuilder
    $pos = 0
    while ($true) {
        $m = $openRegex.Match($Html, $pos)
        if (-not $m.Success) { break }

        if ($NoiseTokens -ne '') {
            $isNoise = $false
            try { $isNoise = Test-TeamWorkAISearchNoiseAttrs -OpenTag $m.Value -Tokens $NoiseTokens } catch { $isNoise = $false }
            if (-not $isNoise) {
                # Пропущенный тег сохраняется вместе с контентом перед ним:
                # иначе при отсутствии шумовых блоков на странице теряется
                # всё до последнего открытого тега (баг 63-символьного окна).
                $null = $builder.Append($Html.Substring($pos, $m.Index + $m.Length - $pos))
                $pos = $m.Index + $m.Length
                continue
            }
        }

        # Парная закрывающая скобка с учётом вложенности одноимённых тегов.
        $depth = 1
        $scan = $m.Index + $m.Length
        $closeEnd = -1
        while ($depth -gt 0) {
            $nextOpen = $openRegex.Match($Html, $scan)
            $nextClose = $closeRegex.Match($Html, $scan)
            if (-not $nextClose.Success) { break }
            if ($nextOpen.Success -and $nextOpen.Index -lt $nextClose.Index) {
                $depth++
                $scan = $nextOpen.Index + $nextOpen.Length
            }
            else {
                $depth--
                $scan = $nextClose.Index + $nextClose.Length
                if ($depth -eq 0) { $closeEnd = $scan }
            }
        }

        if ($closeEnd -lt 0) {
            # Незакрытый контейнер: содержимое не трогаем, идём дальше.
            # Открытый тег и текст перед ним сохраняются - как в ветке
            # нешумового тега выше.
            $null = $builder.Append($Html.Substring($pos, $m.Index + $m.Length - $pos))
            $pos = $m.Index + $m.Length
            continue
        }

        $null = $builder.Append($Html.Substring($pos, $m.Index - $pos))
        $pos = $closeEnd
    }

    if ($pos -eq 0) { return $Html }
    $null = $builder.Append($Html.Substring($pos))
    return $builder.ToString()
}

# Разметка -> текст: блочные теги в переводы строк, остальные теги вырезаются,
# сущности декодируются, пустые/дублирующиеся строки и типовой мусор удаляются.
function Get-TeamWorkAISearchTextFromMarkup {
    param([string]$Markup)

    if ([string]::IsNullOrWhiteSpace($Markup)) { return '' }

    $t = [regex]::Replace($Markup, '(?i)<(p|div|section|article|main|header|footer|nav|aside|ul|ol|li|table|thead|tbody|tfoot|tr|td|th|dl|dt|dd|blockquote|pre|h[1-6]|figure|figcaption|hr|br)\b[^>]*>', "`n")
    $t = [regex]::Replace($t, '(?i)</(p|div|section|article|main|header|footer|nav|aside|ul|ol|li|table|thead|tbody|tfoot|tr|td|th|dl|dt|dd|blockquote|pre|h[1-6]|figure|figcaption|hr)\s*>', "`n")
    $t = [regex]::Replace($t, '(?i)<br\s*/?>', "`n")
    $t = [regex]::Replace($t, '<[^>]+>', ' ')
    $t = [System.Net.WebUtility]::HtmlDecode($t)
    $t = ($t -replace '\r', '')
    $t = ($t -replace '[ \t\u00A0]+', ' ')
    $t = ($t -replace '\n[ \t]+', "`n")
    $t = ($t -replace '\n{3,}', "`n\n")

    $lines = @($t -split "`n")
    $out = New-Object 'System.Collections.Generic.List[string]'
    $previous = ''
    foreach ($line in $lines) {
        $l = $line.Trim()
        if ($l.Length -eq 0) { continue }
        if ($l.Length -le 2 -and $l -notmatch '^\d+$') { continue }
        if ($l -eq $previous) { continue }
        if ($l -match '^(\u00A9|\(c\)|Copyright)') { continue }
        if ($l -match '(?i)^(accept all|accept cookies|we use cookies|cookie policy|manage cookies|all rights reserved|skip to (main )?content|jump to (main )?content)') { continue }
        $out.Add($l)
        $previous = $l
    }
    return (@($out) -join "`n")
}

# Очистка HTML-страницы в читаемый текст. Возвращает '' если текста нет.
function ConvertFrom-TeamWorkAISearchHtmlToText {
    param(
        [string]$Html,
        [int]$MaxChars = 12000,
        [string]$Query = ''
    )

    if ([string]::IsNullOrWhiteSpace($Html)) { return '' }

    # Шумовые токены class/id: реклама, навигация, куки, соцсети, всплывашки.
    # Голые 'header'/'footer' НЕ в списке нарочно: классы вида 'article-header'
    # часто содержат заголовок статьи. Структурные <header>/<footer> удаляются
    # отдельно по имени тега, а site-header/site-footer/page-header/page-footer -
    # по токену; 'footer' в списке есть, 'header' - нет.
    $noiseTokens = 'nav|navbar|navigation|menu|submenu|sidebar|side-bar|breadcrumb|crumbs|cookie|banner|advert|advertisement|advertising|promotional|ads|adsbygoogle|adsense|promo|sponsor|social|share|subscribe|newsletter|related|recommend|recommended|recommendation|popup|modal|consent|gdpr|skip-link|skipnav|pagination|pager|comment|signup|paywall|donate|tracking|tracker|analytics|widget|topbar|toolbar|dropdown|carousel|masthead|site-header|site-footer|page-header|page-footer|footer|copyright|legal|disclaimer'

    $text = $Html
    # Лимит входа: очень большие страницы режем до 1.5 МБ - дальше всё равно мусор.
    if ($text.Length -gt 1572864) { $text = $text.Substring(0, 1572864) }

    # 1. Комментарии и заведомо нетекстовые блоки.
    $text = [regex]::Replace($text, '(?s)<!--.*?-->', ' ')
    $text = [regex]::Replace($text, '(?is)<(script|style|noscript|svg|canvas|iframe|object|embed|template|form|button|select|datalist|dialog|audio|video)\b.*?</\1\s*>', ' ')

    # 2. Заголовок страницы сохраняем - в <title> часто суть вопроса.
    $pageTitle = ''
    $titleMatch = [regex]::Match($text, '(?is)<title[^>]*>(.*?)</title\s*>')
    if ($titleMatch.Success) {
        $pageTitle = [regex]::Replace($titleMatch.Groups[1].Value, '<[^>]+>', ' ')
        $pageTitle = ([System.Net.WebUtility]::HtmlDecode($pageTitle) -replace '\s+', ' ').Trim()
    }

    # 3. <head> целиком и структурные шумовые блоки.
    $text = [regex]::Replace($text, '(?is)<head\b.*?</head\s*>', ' ')
    foreach ($tagName in @('nav', 'aside', 'footer', 'header')) {
        $text = Remove-TeamWorkAISearchHtmlTagBlock -Html $text -TagName $tagName
    }

    # 4. Рекламные и навигационные контейнеры div/section/ul/ol/table по class/id.
    foreach ($tagName in @('div', 'section', 'ul', 'ol', 'table')) {
        $text = Remove-TeamWorkAISearchHtmlTagBlock -Html $text -TagName $tagName -NoiseTokens $noiseTokens
    }

    # 5. Приоритет основного контента: <article> и <main>. Берём вариант
    # с самым длинным очищенным текстом; кандидат короче 600 знаков означает,
    # что основной контент лежит вне article/main - берём всю страницу.
    $bestText = ''
    $articleMatches = [regex]::Matches($text, '(?is)<article\b[^>]*>(.*?)</article\s*>')
    foreach ($am in $articleMatches) {
        $candidateText = Get-TeamWorkAISearchTextFromMarkup -Markup $am.Groups[1].Value
        if ($candidateText.Length -gt $bestText.Length) { $bestText = $candidateText }
    }
    $mainMatch = [regex]::Match($text, '(?is)<main\b[^>]*>(.*?)</main\s*>')
    if ($mainMatch.Success) {
        $candidateText = Get-TeamWorkAISearchTextFromMarkup -Markup $mainMatch.Groups[1].Value
        if ($candidateText.Length -gt $bestText.Length) { $bestText = $candidateText }
    }

    if ($bestText.Length -ge 600) {
        $text = $bestText
    }
    else {
        $text = Get-TeamWorkAISearchTextFromMarkup -Markup $text
    }

    # 6. Заголовок страницы - первой строкой, если его нет в тексте.
    if ($pageTitle.Length -gt 0) {
        $needle = $pageTitle.Substring(0, [Math]::Min(60, $pageTitle.Length))
        $foundTitle = $false
        try { $foundTitle = ($text.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) } catch { $foundTitle = $false }
        if (-not $foundTitle) { $text = $pageTitle + "`n" + $text }
    }

    # 7. Лимит размера: умное окно (начало + фрагмент вокруг совпадения с query).
    if ($text.Length -gt $MaxChars) {
        $text = Get-TeamWorkAISearchSmartWindow -Text $text -MaxChars $MaxChars -Query $Query
    }

    return $text
}

# Умное окно при обрезке длинного текста: начало страницы (половина бюджета)
# плюс фрагмент вокруг первого вхождения слова из query за пределами начала
# (вторая половина). Модель видит и вступление, и релевантный кусок середины.
# Если слова запроса за пределами начала не найдены - только начало и подсказка
# вызвать read_url снова с более конкретным query (текст в кэше, без загрузки).
function Get-TeamWorkAISearchSmartWindow {
    param(
        [string]$Text,
        [int]$MaxChars = 12000,
        [string]$Query = ''
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    if ($Text.Length -le $MaxChars) { return $Text }
    if ($MaxChars -lt 500) { return $Text.Substring(0, $MaxChars) }

    $headLength = [int]($MaxChars * 0.5)
    $head = $Text.Substring(0, $headLength)
    $tailBudget = $MaxChars - $headLength

    $words = @()
    if (-not [string]::IsNullOrWhiteSpace($Query)) {
        $words = @([regex]::Split($Query, '\W+') | Where-Object { $_.Length -ge 3 } | Select-Object -Unique)
    }

    $bestPos = -1
    foreach ($word in $words) {
        $idx = -1
        try { $idx = $Text.IndexOf($word, $headLength, [System.StringComparison]::OrdinalIgnoreCase) } catch { $idx = -1 }
        if ($idx -ge 0 -and ($bestPos -lt 0 -or $idx -lt $bestPos)) { $bestPos = $idx }
    }

    if ($bestPos -ge 0) {
        $windowStart = [Math]::Max($headLength, $bestPos - [int]($tailBudget * 0.25))
        if ($windowStart + $tailBudget -gt $Text.Length) { $windowStart = [Math]::Max(0, $Text.Length - $tailBudget) }
        $tail = '... ' + ($Text.Substring($windowStart, [Math]::Min($tailBudget, $Text.Length - $windowStart)))
        return ($head + "`n`n[... страница длиннее лимита, средний фрагмент пропущен ...]`n`n" + $tail)
    }

    return ($head + "`n`n[... страница длиннее лимита и слова запроса не найдены за пределами начала; вызовите read_url снова с более конкретным query - окно пересчитается из кэша без повторной загрузки ...]")
}

# JSON -> читаемый текст вида "путь: значение". Убирает "стену JSON" с
# экранированием и кавычками: модель видит плоские пары ключ-значение.
# Возвращает $null, если контент не разбирается как JSON.
function ConvertFrom-TeamWorkAISearchJsonToText {
    param(
        [string]$Content,
        [int]$MaxChars = 12000
    )

    if ([string]::IsNullOrWhiteSpace($Content)) { return $null }

    $obj = $null
    try { $obj = $Content | ConvertFrom-Json } catch { return $null }
    if ($null -eq $obj) { return $null }

    $lines = New-Object 'System.Collections.Generic.List[string]'

    $walk = {
        param($Node, [string]$Path, [int]$Depth)

        if ($lines.Count -ge 500) { return }
        if ($null -eq $Node) { return }

        $displayPath = $Path
        if ($displayPath.Length -gt 1 -and $displayPath.StartsWith('.')) { $displayPath = $displayPath.Substring(1) }

        if ($Depth -gt 7) {
            $lines.Add($displayPath + ': [...]')
            return
        }

        if ($Node -is [string]) {
            $v = ($Node -replace '\s+', ' ').Trim()
            if ($v.Length -gt 300) { $v = $v.Substring(0, 300) + '...' }
            if ($v -ne '') { $lines.Add($displayPath + ': ' + $v) }
            return
        }

        if ($Node -is [pscustomobject]) {
            foreach ($prop in $Node.PSObject.Properties) {
                & $walk $prop.Value ($Path + '.' + [string]$prop.Name) ($Depth + 1)
            }
            return
        }

        if ($Node -is [System.Collections.IDictionary]) {
            foreach ($key in $Node.Keys) {
                & $walk $Node[$key] ($Path + '.' + [string]$key) ($Depth + 1)
            }
            return
        }

        if ($Node -is [System.Collections.IEnumerable]) {
            $index = 0
            foreach ($item in @($Node)) {
                & $walk $item ($Path + '[' + [string]$index + ']') ($Depth + 1)
                $index++
            }
            return
        }

        $lines.Add($displayPath + ': ' + [string]$Node)
    }

    & $walk $obj '' 0

    if ($lines.Count -eq 0) { return $null }
    $text = (@($lines) -join "`n")
    if ($text.Length -gt $MaxChars) {
        $text = $text.Substring(0, $MaxChars) + "`n[... JSON длиннее лимита; уточните запрос или используйте другой URL ...]"
    }
    return $text
}

# v2.9.1: путь к headless-браузеру (env приоритет, затем дефолт машины).
function Get-TeamWorkAISearchBrowserPath {
    $envRaw = ''
    try { $envRaw = [string]$env:TEAMWORKAI_BROWSER_PATH } catch { $envRaw = '' }
    if (-not [string]::IsNullOrWhiteSpace($envRaw)) { return $envRaw }
    return 'd:\Total Commander Extended\Soft\Opera\opera.exe'
}

# Свободный loopback-порт под --remote-debugging-port.
function Get-TeamWorkAISearchFreeTcpPort {
    $portListener = $null
    try {
        $portListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $portListener.Start()
        return ([System.Net.IPEndPoint]$portListener.LocalEndpoint).Port
    }
    catch { return 9222 }
    finally { if ($null -ne $portListener) { try { $portListener.Stop() } catch { } } }
}

# Остановка процессов рендера строго по признаку изолированного профиля
# (не по имени образа): в командной строке должен быть наш --user-data-dir.
function Stop-TeamWorkAISearchRenderProcess {
    param([string]$ProfileDir)
    if ([string]::IsNullOrWhiteSpace($ProfileDir)) { return }
    try {
        $renderProcs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='opera.exe'" -ErrorAction SilentlyContinue)
        foreach ($renderPr in $renderProcs) {
            $renderCl = [string]$renderPr.CommandLine
            if (-not [string]::IsNullOrWhiteSpace($renderCl) -and $renderCl.IndexOf($ProfileDir, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                try { Stop-Process -Id ([int]$renderPr.ProcessId) -Force -ErrorAction Stop } catch { }
            }
        }
    }
    catch { }
}

# Основная функция scope=read_url: скачать страницу и вернуть очищенный текст.
# Поля результата совместимы с остальными скоупами поиска (Status/Anchor/
# Evidence/CharactersRead/Matches/...), диспетчер обрабатывает его как обычный
# результат search.
#
# v2.9.0: детектор SPA-оболочки. Крупный HTML с почти пустым видимым текстом -
# страница рендерится на JavaScript, повторные чтения бессмысленны.
# Пороги проверены на живых страницах: aviasales /search/ (648904 байт /
# 1721 символ текста) и Google Flights (1.4 МБ без цен) - обе оболочки.
function Test-TeamWorkAISearchSpaShell {
    param(
        [string]$Raw = '',
        [string]$Clean = ''
    )

    if (([string]$Raw).Length -lt 30000) { return $false }
    if (([string]$Clean).Length -ge 2500) { return $false }
    if (([string]$Raw) -match '(?i)<script') { return $true }
    return $false
}

# v2.9.1: один вызов CDP Runtime.evaluate через WebSocket (ClientWebSocket).
# Возвращает @{Success; Value; Detail}; текст ошибки/таймаута - в Detail.
function Invoke-TeamWorkAISearchCdpEvaluate {
    param(
        [string]$WsUrl,
        [string]$Expression = '',
        [int]$TimeoutMs = 8000,
        [string]$RequestJson = '',
        [switch]$Raw,
        [int]$BufferBytes = 4194304
    )
    $res = @{ Success = $false; Value = ''; Detail = '' }
    if ([string]::IsNullOrWhiteSpace($WsUrl)) { $res.Detail = 'CDP_WS_URL_EMPTY'; return $res }
    $ws = $null
    try {
        $ws = New-Object System.Net.WebSockets.ClientWebSocket
        $ct = [System.Threading.CancellationToken]::None
        $connectTask = $ws.ConnectAsync([Uri]$WsUrl, $ct)
        if (-not $connectTask.Wait(3000)) { $res.Detail = 'CDP_WS_CONNECT_TIMEOUT'; return $res }
        if ($ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) { $res.Detail = 'CDP_WS_STATE_' + [string]$ws.State; return $res }
        # v2.9.1: RequestJson - готовый CDP-запрос (для Page.* команд), иначе
        # строим Runtime.evaluate из Expression.
        $json = $RequestJson
        if ([string]::IsNullOrWhiteSpace($json)) {
            $json = '{"id":1,"method":"Runtime.evaluate","params":{"expression":' + ($Expression | ConvertTo-Json) + ',"returnByValue":true}}'
        }
        $cdpBytes = [Text.Encoding]::UTF8.GetBytes($json)
        $sendSeg = New-Object System.ArraySegment[byte] -ArgumentList @(, $cdpBytes)
        $sendTask = $ws.SendAsync($sendSeg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $ct)
        if (-not $sendTask.Wait($TimeoutMs)) { $res.Detail = 'CDP_SEND_TIMEOUT'; return $res }
        $cdpBuf = New-Object byte[] $BufferBytes
        $recvSeg = New-Object System.ArraySegment[byte] -ArgumentList @(, $cdpBuf)
        $cdpSb = New-Object Text.StringBuilder
        $cdpDone = $false
        while (-not $cdpDone) {
            $recvTask = $ws.ReceiveAsync($recvSeg, $ct)
            if (-not $recvTask.Wait($TimeoutMs)) { $res.Detail = 'CDP_RECV_TIMEOUT'; return $res }
            $recvRes = $recvTask.Result
            [void]$cdpSb.Append([Text.Encoding]::UTF8.GetString($cdpBuf, 0, $recvRes.Count))
            $cdpDone = $recvRes.EndOfMessage
        }
        $cdpObj = $null
        try { $cdpObj = ($cdpSb.ToString() | ConvertFrom-Json) } catch { $res.Detail = 'CDP_JSON_PARSE_FAILED'; return $res }
        # Raw: возвращаем весь текст ответа (для Page.captureScreenshot и т.п.,
        # у которых контейнер результата отличается от Runtime.evaluate).
        if ([bool]$Raw) {
            if ($null -ne $cdpObj.error) { $res.Detail = 'CDP_CMD_ERROR: ' + ($cdpObj.error | ConvertTo-Json -Compress); return $res }
            $res.Value = $cdpSb.ToString()
            $res.Success = $true
            return $res
        }
        if ($null -eq $cdpObj.result) { $res.Detail = 'CDP_NO_RESULT'; return $res }
        if ($null -ne $cdpObj.result.result) {
            $cdpEval = $cdpObj.result.result
            if ($cdpEval.PSObject.Properties['subtype'] -and [string]$cdpEval.subtype -eq 'error') {
                $res.Detail = 'CDP_EVAL_ERROR: ' + [string]$cdpEval.description
                return $res
            }
            $res.Value = [string]$cdpEval.value
            $res.Success = $true
            return $res
        }
        $res.Detail = 'CDP_EMPTY_RESULT'
        return $res
    }
    catch { $res.Detail = 'CDP_EXCEPTION: ' + $_.Exception.Message; return $res }
    finally { if ($null -ne $ws) { try { $ws.Dispose() } catch { } } }
}

# v2.9.1: headless-рендер страницы. Opera (Chromium) --headless +
# --remote-debugging-port: ждём таргет URL в /json/list, затем WS
# Runtime.evaluate document.body.innerText со стабилизацией длины.
# --dump-dom/--screenshot/--virtual-time-budget в текущей сборке Opera
# НЕ работают (пробы 2026-12-21), поэтому вывод ТОЛЬКО через CDP.
# Процессы останавливаются по изолированному профилю (не по имени образа),
# профиль и логи удаляются в finally.
function Invoke-TeamWorkAISearchRender {
    param(
        [string]$Url,
        [int]$TimeoutSec = 20
    )
    $out = @{ Success = $false; Text = ''; Detail = '' }
    if ([string]::IsNullOrWhiteSpace($Url)) { $out.Detail = 'RENDER_URL_EMPTY'; return $out }

    $browser = Get-TeamWorkAISearchBrowserPath
    if (-not (Test-Path -LiteralPath $browser -PathType Leaf)) { $out.Detail = 'BROWSER_NOT_FOUND: ' + $browser; return $out }

    $root = ''
    try { $root = [string]$script:ActiveWorkspaceRoot } catch { $root = '' }
    if ([string]::IsNullOrWhiteSpace($root)) { $root = [System.IO.Path]::GetTempPath() }
    $renderRoot = Join-Path $root 'tmp\teamworkai\render'
    try { if (-not (Test-Path -LiteralPath $renderRoot -PathType Container)) { New-Item -ItemType Directory -Path $renderRoot -Force | Out-Null } } catch { }
    $port = Get-TeamWorkAISearchFreeTcpPort
    $profileDir = Join-Path $renderRoot ([string]$port)
    $stdoutFile = Join-Path $renderRoot ('cdp_' + [string]$port + '.out')
    $stderrFile = Join-Path $renderRoot ('cdp_' + [string]$port + '.err')

    $argList = @('--headless', ('--remote-debugging-port=' + [string]$port), '--disable-gpu', '--no-first-run', '--no-default-browser-check', ('--user-data-dir=' + $profileDir), $Url)
    try {
        Start-Process -FilePath $browser -ArgumentList $argList -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile -WindowStyle Hidden -PassThru | Out-Null
    }
    catch { $out.Detail = 'RENDER_LAUNCH_FAILED: ' + $_.Exception.Message; return $out }

    $target = $null
    $deadline = (Get-Date).AddSeconds([Math]::Max(5, $TimeoutSec))
    try {
        $urlHost = ''
        try { $urlHost = ([Uri]$Url).Host } catch { $urlHost = '' }
        while ((Get-Date) -lt $deadline -and $null -eq $target) {
            try {
                $targets = Invoke-RestMethod -Uri ('http://127.0.0.1:' + [string]$port + '/json/list') -TimeoutSec 2
                foreach ($tg in @($targets)) {
                    if ([string]$tg.type -ne 'page') { continue }
                    $tgUrl = [string]$tg.url
                    if ([string]::IsNullOrWhiteSpace($urlHost) -or $tgUrl -match ('(?i)^https?://' + [regex]::Escape($urlHost) + '(/|$)')) { $target = $tg; break }
                }
            }
            catch { }
            if ($null -eq $target) { Start-Sleep -Milliseconds 400 }
        }
        if ($null -eq $target) { $out.Detail = 'RENDER_TARGET_TIMEOUT: страница не появилась в /json/list за ' + [string]$TimeoutSec + 'с'; return $out }

        $best = ''
        $prevLen = -1
        for ($i = 0; $i -lt 3; $i++) {
            $ev = Invoke-TeamWorkAISearchCdpEvaluate -WsUrl ([string]$target.webSocketDebuggerUrl) -Expression 'document.body ? document.body.innerText : ""' -TimeoutMs 8000
            if (-not $ev.Success) {
                if ([string]::IsNullOrWhiteSpace($out.Detail)) { $out.Detail = [string]$ev.Detail }
                if ($i -ge 1) { break }
                Start-Sleep -Milliseconds 700
                continue
            }
            if ($ev.Value.Length -gt $best.Length) { $best = $ev.Value }
            if ($ev.Value.Length -eq $prevLen) { break }
            $prevLen = $ev.Value.Length
            if ((Get-Date) -ge $deadline) { break }
            Start-Sleep -Milliseconds 900
        }
        if ($best.Length -eq 0) {
            if ([string]::IsNullOrWhiteSpace($out.Detail)) { $out.Detail = 'RENDER_EMPTY_TEXT' }
            return $out
        }
        $out.Text = $best
        $out.Success = $true
        Write-TeamWorkAISearchDiagLog ('render_ok: port=' + [string]$port + ' chars=' + [string]$best.Length + ' url=' + $Url)
        return $out
    }
    finally {
        Stop-TeamWorkAISearchRenderProcess -ProfileDir $profileDir
        try { if (Test-Path -LiteralPath $profileDir) { Remove-Item -LiteralPath $profileDir -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
        try { if (Test-Path -LiteralPath $stdoutFile) { Remove-Item -LiteralPath $stdoutFile -Force -ErrorAction SilentlyContinue } } catch { }
        try { if (Test-Path -LiteralPath $stderrFile) { Remove-Item -LiteralPath $stderrFile -Force -ErrorAction SilentlyContinue } } catch { }
    }
}

# v2.9.1: скриншот страницы через CDP Page.captureScreenshot (PNG под tmp).
# Каркас браузера общий с Invoke-TeamWorkAISearchRender. Результат несет
# ПРОТОКОЛ VISION: модель сама проверяет, воспринимает ли она PNG, и без
# vision не использует scope=screenshot.
function Invoke-TeamWorkAISearchScreenshot {
    param(
        [string]$Url,
        [int]$TimeoutSec = 20,
        [int]$WaitSec = 3,
        [switch]$FullPage
    )
    $out = @{ Status = 'error'; Success = $false; Path = ''; Bytes = 0; Evidence = ''; Error = ''; Detail = '' }
    $urlClean = ([string]$Url).Trim()
    if ([string]::IsNullOrWhiteSpace($urlClean)) {
        $out.Error = 'SCREENSHOT_URL_EMPTY: нужен url=http(s)://... страницы.'
        $out.Evidence = [string]$out.Error
        return $out
    }
    if ($urlClean -notmatch '(?i)^https?://') {
        $out.Error = ('UNSUPPORTED_SCHEME: только http/https. Получено: ' + $urlClean)
        $out.Evidence = [string]$out.Error
        return $out
    }
    # Политика сети: локальный хост - AllowLocalNetwork, внешний - AllowInternet.
    $policyDenial = Assert-TeamWorkAISearchNetworkPolicy -Uri $urlClean
    if ($null -ne $policyDenial) {
        $out.Error = [string]$policyDenial
        $out.Evidence = [string]$policyDenial
        return $out
    }
    $browser = Get-TeamWorkAISearchBrowserPath
    if (-not (Test-Path -LiteralPath $browser -PathType Leaf)) {
        $out.Detail = 'BROWSER_NOT_FOUND: ' + $browser
        $out.Evidence = 'СКРИНШОТ: ' + [string]$out.Detail + '. Работайте по DOM/тексту.'
        return $out
    }

    $root = ''
    try { $root = [string]$script:ActiveWorkspaceRoot } catch { $root = '' }
    if ([string]::IsNullOrWhiteSpace($root)) { $root = [System.IO.Path]::GetTempPath() }
    $renderRoot = Join-Path $root 'tmp\teamworkai\render'
    try { if (-not (Test-Path -LiteralPath $renderRoot -PathType Container)) { New-Item -ItemType Directory -Path $renderRoot -Force | Out-Null } } catch { }
    $port = Get-TeamWorkAISearchFreeTcpPort
    $profileDir = Join-Path $renderRoot ([string]$port)
    $stdoutFile = Join-Path $renderRoot ('cdp_' + [string]$port + '.out')
    $stderrFile = Join-Path $renderRoot ('cdp_' + [string]$port + '.err')

    $argList = @('--headless', ('--remote-debugging-port=' + [string]$port), '--disable-gpu', '--no-first-run', '--no-default-browser-check', ('--user-data-dir=' + $profileDir), $urlClean)
    try {
        Start-Process -FilePath $browser -ArgumentList $argList -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile -WindowStyle Hidden -PassThru | Out-Null
    }
    catch {
        $out.Detail = 'SHOT_LAUNCH_FAILED: ' + $_.Exception.Message
        $out.Evidence = 'СКРИНШОТ: ' + [string]$out.Detail
        return $out
    }

    $target = $null
    $deadline = (Get-Date).AddSeconds([Math]::Max(5, $TimeoutSec))
    try {
        $urlHost = ''
        try { $urlHost = ([Uri]$urlClean).Host } catch { $urlHost = '' }
        while ((Get-Date) -lt $deadline -and $null -eq $target) {
            try {
                $targets = Invoke-RestMethod -Uri ('http://127.0.0.1:' + [string]$port + '/json/list') -TimeoutSec 2
                foreach ($tg in @($targets)) {
                    if ([string]$tg.type -ne 'page') { continue }
                    $tgUrl = [string]$tg.url
                    if ([string]::IsNullOrWhiteSpace($urlHost) -or $tgUrl -match ('(?i)^https?://' + [regex]::Escape($urlHost) + '(/|$)')) { $target = $tg; break }
                }
            }
            catch { }
            if ($null -eq $target) { Start-Sleep -Milliseconds 400 }
        }
        if ($null -eq $target) {
            $out.Detail = 'SHOT_TARGET_TIMEOUT: страница не появилась в /json/list за ' + [string]$TimeoutSec + 'с'
            $out.Evidence = 'СКРИНШОТ: ' + [string]$out.Detail
            return $out
        }
        $waitNow = 0
        if ($WaitSec -gt 0) { $waitNow = [Math]::Min($WaitSec, 15) }
        if ($waitNow -gt 0) { Start-Sleep -Seconds $waitNow }

        $capJson = '{"id":1,"method":"Page.captureScreenshot","params":{"format":"png","fromSurface":true'
        if ([bool]$FullPage) { $capJson += ',"captureBeyondViewport":true' }
        $capJson += '}}'
        $ev = Invoke-TeamWorkAISearchCdpEvaluate -WsUrl ([string]$target.webSocketDebuggerUrl) -RequestJson $capJson -TimeoutMs 15000 -BufferBytes 33554432 -Raw
        if (-not $ev.Success) {
            $out.Detail = [string]$ev.Detail
            $out.Evidence = 'СКРИНШОТ: ' + [string]$ev.Detail
            return $out
        }
        $capObj = $null
        try { $capObj = ($ev.Value | ConvertFrom-Json) } catch { $out.Detail = 'SHOT_JSON_PARSE_FAILED'; $out.Evidence = [string]$out.Detail; return $out }
        $b64 = ''
        if ($null -ne $capObj.result) { $b64 = [string]$capObj.result.data }
        if ([string]::IsNullOrWhiteSpace($b64)) { $out.Detail = 'SHOT_NO_DATA'; $out.Evidence = [string]$out.Detail; return $out }
        $pngBytes = $null
        try { $pngBytes = [Convert]::FromBase64String($b64) } catch { $out.Detail = 'SHOT_BASE64_FAILED'; $out.Evidence = [string]$out.Detail; return $out }
        if ($null -eq $pngBytes -or $pngBytes.Length -lt 100) { $out.Detail = 'SHOT_TOO_SMALL'; $out.Evidence = [string]$out.Detail; return $out }

        # TWAI-VISION-SHOTS1 (V1): PNG goes to the personal folder of the current
# model inside the run (runs/<run_id>/<model>/screenshots/). Worker runspaces
# and lib mode have no ActiveModelOutput - keep the shared folder as fallback.
        $shotDir = $null
        try { if (-not [string]::IsNullOrWhiteSpace([string]$script:ActiveModelOutput)) { $shotDir = Join-Path ([string]$script:ActiveModelOutput) 'screenshots' } } catch { $shotDir = $null }
        if ([string]::IsNullOrWhiteSpace($shotDir)) { $shotDir = Join-Path $root 'tmp\teamworkai\screenshots' }
        try { if (-not (Test-Path -LiteralPath $shotDir -PathType Container)) { New-Item -ItemType Directory -Path $shotDir -Force | Out-Null } } catch { }
        $hostSafe = ($urlHost -replace '[^A-Za-z0-9]', '_')
        if ([string]::IsNullOrWhiteSpace($hostSafe)) { $hostSafe = 'page' }
        $shotFile = Join-Path $shotDir ($hostSafe + '_' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.png')
        [System.IO.File]::WriteAllBytes($shotFile, $pngBytes)

        $out.Status = 'found'
        $out.Success = $true
        $out.Path = $shotFile
        $out.Bytes = $pngBytes.Length
        $out.Evidence = ('СКРИНШОТ (scope=screenshot): ' + $shotFile + ' (' + [string]$pngBytes.Length + ' байт, PNG; URL: ' + $urlClean + '). ПРОТОКОЛ VISION (обязателен): прочитайте этот PNG своим инструментом чтения - если изображение воспринимается и вы можете описать содержимое, работайте визуально (веб/UI-разработка, проверка интерфейсов); если файл возвращается байтами, чтение отклоняется или картинку вы не воспринимаете, НЕ используйте scope=screenshot - работайте по DOM/тексту и не заявляйте визуальных наблюдений. Браузерный скриншот окно Maya не покрывает (Maya GUI - отдельный будущий OS-инструмент).')
        Write-TeamWorkAISearchDiagLog ('screenshot_ok: port=' + [string]$port + ' bytes=' + [string]$pngBytes.Length + ' file=' + $shotFile)
        return $out
    }
    finally {
        Stop-TeamWorkAISearchRenderProcess -ProfileDir $profileDir
        try { if (Test-Path -LiteralPath $profileDir) { Remove-Item -LiteralPath $profileDir -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
        try { if (Test-Path -LiteralPath $stdoutFile) { Remove-Item -LiteralPath $stdoutFile -Force -ErrorAction SilentlyContinue } } catch { }
        try { if (Test-Path -LiteralPath $stderrFile) { Remove-Item -LiteralPath $stderrFile -Force -ErrorAction SilentlyContinue } } catch { }
    }
}

function Invoke-TeamWorkAIScreenCapture {
    # v2.9.3 (PLAN-printscreen-capture): системный ПртСкр рабочего стола.
    # Stage A: Шаг 1 при window - подготовка целевого окна (foreground, restore
    # из свёрнутого, растягивание на монитор, topmost), затем CopyFromScreen всего
    # рабочего стола в PNG + объективные автопроверки (найдено окно, не свёрнуто,
    # границы, PNG >= 100 байт).
    [CmdletBinding()]
    param([string]$Window = '')

    $out = [ordered]@{ Success = $false; Path = ''; Bytes = 0; StageA = ''; Detail = '' }
    if (-not ('TWA' -as [type])) {
        $src = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
public struct TWACand { public IntPtr H; public string T; }
public static class TWA {
  public delegate bool CB(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(CB f, IntPtr l);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int cx, int cy, uint f);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr h, uint f);
  [DllImport("user32.dll")] public static extern bool GetMonitorInfo(IntPtr h, ref MONITORINFO m);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, Rt, B; }
  [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
  public static List<TWACand> Find(string proc, string sub) {
    var res = new List<TWACand>();
    string pn = (proc ?? "").Trim().ToLower();
    string subl = (sub ?? "").Trim().ToLower();
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(512);
      GetWindowText(h, sb, 512);
      string t = sb.ToString();
      if (t.Length == 0) return true;
      bool ok = false;
      if (subl.Length > 0 && t.ToLower().Contains(subl)) ok = true;
      if (!ok && pn.Length > 0) {
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        try {
          using (var pr = System.Diagnostics.Process.GetProcessById((int)pid)) {
            if (pr.ProcessName.ToLower() == pn) ok = true;
          }
        } catch { }
      }
      if (ok) res.Add(new TWACand { H = h, T = t });
      return true;
    }, IntPtr.Zero);
    return res;
  }
  public static string MinimizeAll() {
    // Step 0 of prep (PLAN-capture-refine): system-wide minimize-all so the
    // target later sits on an EMPTY desktop instead of stacking over other
    // windows. Shell.Application.MinimizeAll is the OS command; the EnumWindows
    // + ShowWindow(SW_MINIMIZE=6) loop is the fallback when COM is unavailable.
    // Minimizes the target too - Prep restores it right afterwards.
    try {
      Type t = Type.GetTypeFromProgID("Shell.Application");
      if (t != null) {
        object shell = Activator.CreateInstance(t);
        t.InvokeMember("MinimizeAll", System.Reflection.BindingFlags.InvokeMethod, null, shell, null);
        System.Threading.Thread.Sleep(250);
        return "min_all=com";
      }
    } catch { }
    int cnt = 0;
    EnumWindows(delegate(IntPtr w, IntPtr l) {
      if (!IsWindowVisible(w)) return true;
      var sb = new StringBuilder(512);
      GetWindowText(w, sb, 512);
      if (sb.Length == 0) return true;
      if (ShowWindow(w, 6)) cnt++;
      return true;
    }, IntPtr.Zero);
    System.Threading.Thread.Sleep(250);
    return "min_all=enum" + cnt;
  }
  public static string Prep(IntPtr h) {
    var n = new StringBuilder();
    // v2.9.4: FIRST minimize every window with a system command, THEN restore
    // the target onto the empty desktop - never over leftover windows.
    n.Append(MinimizeAll()).Append(";");
    bool min = IsIconic(h);
    n.Append("minimized=").Append(min ? "1" : "0").Append(";");
    if (min) ShowWindow(h, 9);
    SetForegroundWindow(h);
    IntPtr m = MonitorFromWindow(h, 2);
    MONITORINFO mi = new MONITORINFO();
    mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
    if (GetMonitorInfo(m, ref mi)) {
      SetWindowPos(h, new IntPtr(-1), mi.rcMonitor.L, mi.rcMonitor.T,
        mi.rcMonitor.Rt - mi.rcMonitor.L, mi.rcMonitor.B - mi.rcMonitor.T, 0x0040);
      n.Append("topmost_fullscreen=1;");
    }
    System.Threading.Thread.Sleep(350);
    RECT r;
    if (GetWindowRect(h, out r)) {
      n.Append("bounds=").Append(r.L).Append(',').Append(r.T).Append(',').Append(r.Rt).Append(',').Append(r.B).Append(";");
    }
    return n.ToString();
  }
  public static byte[] Cap(ref string err) {
    err = "";
    // FIX (PLAN-capture-refine): headless/RDP box is 4K with 200% DPI scaling.
    // A DPI-unaware process gets virtualized 1920x1080 from GetSystemMetrics
    // and CopyFromScreen crops the desktop to a corner. Opt in to per-monitor
    // DPI awareness (-4) BEFORE reading metrics; harmless when already set.
    try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch { }
    int x = GetSystemMetrics(76), y = GetSystemMetrics(77);
    int w = GetSystemMetrics(78), h = GetSystemMetrics(79);
    if (w <= 0 || h <= 0) { err = "VIRTUAL_SCREEN_ZERO"; return null; }
    try {
      using (var b = new Bitmap(w, h)) {
        using (var g = Graphics.FromImage(b)) { g.CopyFromScreen(x, y, 0, 0, b.Size); }
        using (var ms = new MemoryStream()) { b.Save(ms, ImageFormat.Png); return ms.ToArray(); }
      }
    } catch (Exception e) { err = e.Message; return null; }
  }
}
'@
        try { Add-Type -TypeDefinition $src -ReferencedAssemblies 'System', 'System.Drawing' -ErrorAction Stop }
        catch { $out.Detail = 'ADDTYPE_FAILED: ' + $_.Exception.Message; return [pscustomobject]$out }
    }
    $notes = ''
    $w = ([string]$Window).Trim()
    if ($w.Length -gt 0) {
        try {
            $cands = @([TWA]::Find($w, $w))
            if ($cands.Count -eq 0) {
                $out.Detail = 'WINDOW_NOT_FOUND: нет видимого окна, подходящего под "' + $w + '" (имя процесса или подстрока заголовка).'
                return [pscustomobject]$out
            }
            # Основное окно - обычно с самым длинным заголовком.
            $best = $cands | Sort-Object { ([string]$_.T).Length } | Select-Object -Last 1
            $notes = 'window="' + [string]$best.T + '";' + [string][TWA]::Prep($best.H)
        }
        catch {
            $out.Detail = 'WINDOW_PREP_FAILED: ' + $_.Exception.Message
            return [pscustomobject]$out
        }
    }
    else { $notes = 'window=none(raw desktop);' }

    # FIX (PLAN-screen-capture-retry): transient desktop-DC failures are one-shot
    # hiccups (live case 2026-12-23 16:02:01 - "The handle is invalid", the same
    # call succeeded at 16:11:53 in the SAME process/session). One automatic
    # retry with a 700ms pause absorbs this class; a final failure carries
    # session + screen metrics so the incident is attributable from the log.
    $pngErr = ''
    $png = $null
    $capAttempt = 0
    while ($capAttempt -lt 2) {
        $capAttempt++
        $pngErr = ''
        $png = $null
        try { $png = [TWA]::Cap([ref]$pngErr) }
        catch { $pngErr = $_.Exception.Message }
        if ($null -ne $png -and $png.Length -gt 0) { break }
        if ($capAttempt -lt 2) { Start-Sleep -Milliseconds 700 }
    }
    if ($null -eq $png -or $png.Length -eq 0) {
        $capDiag = 'diag_unavailable'
        try { $capDiag = 'session=' + [string](Get-Process -Id $PID).SessionId + ';metrics=76:' + [string][TWA]::GetSystemMetrics(76) + ',77:' + [string][TWA]::GetSystemMetrics(77) + ',78:' + [string][TWA]::GetSystemMetrics(78) + ',79:' + [string][TWA]::GetSystemMetrics(79) } catch { $capDiag = 'diag_unavailable: ' + $_.Exception.Message }
        $out.Detail = 'COPY_FROM_SCREEN_FAILED: ' + $pngErr + ' (after 1 retry; ' + $capDiag + ')'
        $out.StageA = $notes
        return [pscustomobject]$out
    }
    if ($png.Length -lt 100) {
        $out.Detail = 'PNG_TOO_SMALL: ' + [string]$png.Length + ' bytes'
        $out.StageA = $notes
        return [pscustomobject]$out
    }

    # Каталог - та же политика, что у scope=screenshot.
    $shotDir = ''
    try { if (-not [string]::IsNullOrWhiteSpace([string]$script:ActiveModelOutput)) { $shotDir = Join-Path ([string]$script:ActiveModelOutput) 'screenshots' } } catch { $shotDir = '' }
    if ([string]::IsNullOrWhiteSpace($shotDir)) {
        $wsRoot = ''
        try { $wsRoot = [string]$script:ActiveWorkspaceRoot } catch { $wsRoot = '' }
        if ([string]::IsNullOrWhiteSpace($wsRoot)) { $wsRoot = [System.IO.Path]::GetTempPath() }
        $shotDir = Join-Path $wsRoot 'tmp\teamworkai\screenshots'
    }
    try { if (-not (Test-Path -LiteralPath $shotDir -PathType Container)) { New-Item -ItemType Directory -Path $shotDir -Force | Out-Null } } catch { }
    $file = Join-Path $shotDir ('screen_' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.png')
    try { [System.IO.File]::WriteAllBytes($file, $png) }
    catch { $out.Detail = 'PNG_WRITE_FAILED: ' + $_.Exception.Message; $out.StageA = $notes; return [pscustomobject]$out }
    $len = (Get-Item -LiteralPath $file).Length
    $out.Success = $true
    $out.Path = $file
    $out.Bytes = [int]$len
    $out.StageA = $notes + 'png_bytes=' + [string]$len + ';checks=ok'
    $out.Detail = ''
    return [pscustomobject]$out
}
function Invoke-TeamWorkAISearchReadUrl {
    param(
        [string]$Url,
        [string]$Query = '',
        [int]$MaxChars = 12000,
        [bool]$Render = $false
    )

    $result = @{
        Status = 'not_found'
        Anchor = $null
        Evidence = ''
        CharactersRead = 0
        Scope = 'read_url'
        Language = ''
        FilesRead = 0
        UnreadableFiles = 0
        StopReason = 'completed'
        Matches = @()
        Error = $null
    }

    if ($MaxChars -lt 2000) { $MaxChars = 2000 }
    if ($MaxChars -gt 40000) { $MaxChars = 40000 }

    $urlClean = ([string]$Url).Trim()
    if ([string]::IsNullOrWhiteSpace($urlClean)) {
        $result.Status = 'error'
        $result.Error = 'URL is empty. Пример двухэтапного поиска: 1) search(scope=sites, query="...") -> список ссылок в Matches; 2) search(scope=read_url, url="<ссылка из Matches>", query="<что искать на странице>").'
        return $result
    }

    if ($urlClean -notmatch '(?i)^https?://') {
        $result.Status = 'error'
        $result.Error = ('UNSUPPORTED_SCHEME: читать можно только http/https ссылки. Получено: ' + $urlClean)
        return $result
    }

    $uriHost = ''
    try { $uriHost = ([uri]$urlClean).Host } catch { $uriHost = '' }
    $healthName = 'read-url|' + $uriHost

    # Кулдаун по хосту: несколько сбоев подряд - хост пропускается 60 секунд,
    # модель сразу получает подсказку взять другую ссылку.
    if (-not (Test-TeamWorkAISearchSourceAvailable -Name $healthName)) {
        $result.Status = 'not_found'
        $result.Error = 'READ_URL_HOST_COOLDOWN'
        $result.Evidence = ('ЧТЕНИЕ СТРАНИЦЫ: хост ' + $uriHost + ' в кулдауне после нескольких сбоев. Подсказка: возьмите другую ссылку из Matches предыдущего search(scope=sites|web) или повторите позже.')
        return $result
    }

    # Политика сети: локальный хост - AllowLocalNetwork, внешний - AllowInternet.
    $policyDenial = Assert-TeamWorkAISearchNetworkPolicy -Uri $urlClean
    if ($null -ne $policyDenial) {
        $result.Status = 'error'
        $result.Error = $policyDenial
        $result.Evidence = $policyDenial
        return $result
    }

    # Кэш хранит ОЧИЩЕННЫЙ полный текст: окно вокруг query пересчитывается
    # при каждом вызове, поэтому сменить query можно без повторной загрузки.
    $cacheKey = 'readtext|' + $urlClean.ToLowerInvariant()
    $clean = $null
    $suspectNote = ''
    # v2.9.1: явный рендер (параметр render) - до обычного кэша/загрузки.
    if ([bool]$Render -and -not $script:SearchCache.ContainsKey($cacheKey)) {
        $forcedRes = Invoke-TeamWorkAISearchRender -Url $urlClean
        if ($forcedRes.Success -and $forcedRes.Text.Length -ge 200) {
            Set-TeamWorkAISearchCacheEntry -Key $cacheKey -Value ([string]$forcedRes.Text)
            Set-TeamWorkAISearchCacheEntry -Key ('readrendered|' + $urlClean.ToLowerInvariant()) -Value '1'
        }
    }
    if ($script:SearchCache.ContainsKey($cacheKey)) {
        $clean = [string]$script:SearchCache[$cacheKey]
    }
    else {
        $http = Invoke-TeamWorkAISearchGet -Uri $urlClean -TimeoutSec 20
        if (-not $http.Success) {
            Update-TeamWorkAISearchSourceHealth -Name $healthName -Query $urlClean -Success $false -StatusCode ([int]$http.StatusCode)
            $statusText = if ([int]$http.StatusCode -gt 0) { 'HTTP ' + [string]$http.StatusCode } else { 'без HTTP-статуса' }
            $result.Status = 'not_found'
            $result.Error = [string]$http.Error
            $result.Evidence = ('ЧТЕНИЕ СТРАНИЦЫ: ' + $urlClean + ' - сбой (' + $statusText + ', ' + [string]$http.Error + '). Подсказка: возьмите другую ссылку из Matches предыдущего search(scope=sites|web) или повторите позже.')
            return $result
        }
        Update-TeamWorkAISearchSourceHealth -Name $healthName -Query $urlClean -Success $true -StatusCode ([int]$http.StatusCode)

        if ($http.Suspect) {
            $suspectNote = ' ВНИМАНИЕ: сервер отдал подозрительно короткий или мусорный ответ (возможна анти-бот защита) - основной текст может отсутствовать. При пустом тексте возьмите другую ссылку из Matches.'
        }
        $raw = [string]$http.Content
        if ($raw.Length -gt 3145728) { $raw = $raw.Substring(0, 3145728) }

        # Тип контента: JSON -> плоские пары ключ-значение; HTML -> очистка
        # разметки; остальное - обычный текст с чисткой пробелов.
        $clean = $null
        $trimmedHead = $raw.TrimStart()
        if ($trimmedHead.StartsWith('{') -or $trimmedHead.StartsWith('[')) {
            $clean = ConvertFrom-TeamWorkAISearchJsonToText -Content $raw -MaxChars 20000
        }
        if ([string]::IsNullOrWhiteSpace($clean)) {
            if ($raw -match '(?i)<html|<!doctype|<body\b|<div\b|<title\b|<p[\s>]') {
                # В кэш кладём ПОЛНЫЙ очищенный текст (200000 знаков хватает
                # почти любой статье): окно вокруг query строится ниже при
                # каждом вызове, поэтому смена query не требует перезагрузки,
                # а повторный запрос не возвращает окно прошлого запроса.
                $clean = ConvertFrom-TeamWorkAISearchHtmlToText -Html $raw -MaxChars 200000 -Query $Query
            }
            else {
                $plain = [System.Net.WebUtility]::HtmlDecode($raw)
                $plain = ($plain -replace '\r', '')
                $plain = ($plain -replace '\n{3,}', "`n\n")
                $clean = $plain
            }
        }

        if ([string]::IsNullOrWhiteSpace($clean)) {
            # v2.9.1: пустой текст + SPA -> авто-рендер в headless-браузере (CDP).
            $spaTest2 = Test-TeamWorkAISearchSpaShell -Raw $raw -Clean $clean
            $renderRes2 = $null
            if ($spaTest2) { $renderRes2 = Invoke-TeamWorkAISearchRender -Url $urlClean }
            if ($null -ne $renderRes2 -and $renderRes2.Success -and $renderRes2.Text.Length -ge 200) {
                $clean = $renderRes2.Text
                Set-TeamWorkAISearchCacheEntry -Key $cacheKey -Value ([string]$clean)
                Set-TeamWorkAISearchCacheEntry -Key ('readrendered|' + $urlClean.ToLowerInvariant()) -Value '1'
            }
            else {
                $spaNote2 = ''
                if ($spaTest2) {
                    $spaNote2 = ' SPA_SHELL: крупная JS-оболочка (сырьё ' + [string]$raw.Length + ' байт, текста после очистки нет). Шаги: (1) не повторяйте этот URL; (2) SSR-подстраница или нативный эндпоинт - рецепты выдает search; (3) найдите в HTML XHR-эндпоинт (window.__, __NEXT_DATA__, ссылки .json); (4) принудительный рендер: read_url с render=true.'
                    if ($null -ne $renderRes2 -and -not [string]::IsNullOrWhiteSpace([string]$renderRes2.Detail)) {
                        $spaNote2 += ' Рендер: ' + [string]$renderRes2.Detail + '.'
                    }
                }
                $result.Status = 'not_found'
                $result.Evidence = ('ЧТЕНИЕ СТРАНИЦЫ: ' + $urlClean + ' - страница получена, но после очистки текст пуст. Чаще всего это SPA на JavaScript, капча или страница входа.' + $spaNote2 + ' Подсказка: используйте другой источник из Matches или поиск scope=sites.')
                return $result
            }
        }

        # v2.9.1: SPA-оболочка -> авто-рендер; побеждает больший текст (если рендер
        # не дал больше, чем curl, остаётся пометка SPA_SHELL).
        if (Test-TeamWorkAISearchSpaShell -Raw $raw -Clean $clean) {
            $renderRes = Invoke-TeamWorkAISearchRender -Url $urlClean
            if ($renderRes.Success -and $renderRes.Text.Length -gt ([string]$clean).Length) {
                $clean = $renderRes.Text
                Set-TeamWorkAISearchCacheEntry -Key $cacheKey -Value ([string]$clean)
                Set-TeamWorkAISearchCacheEntry -Key ('readrendered|' + $urlClean.ToLowerInvariant()) -Value '1'
            }
            else {
                Set-TeamWorkAISearchCacheEntry -Key ('readspa|' + $urlClean.ToLowerInvariant()) -Value '1'
                if ($null -ne $renderRes -and -not [string]::IsNullOrWhiteSpace([string]$renderRes.Detail)) {
                    Set-TeamWorkAISearchCacheEntry -Key ('readrenderdetail|' + $urlClean.ToLowerInvariant()) -Value ([string]$renderRes.Detail)
                }
            }
        }
    }

    # Окно вокруг запроса вычисляется из кэшированного полного текста.
    $window = Get-TeamWorkAISearchSmartWindow -Text ([string]$clean) -MaxChars $MaxChars -Query $Query
    $totalChars = ([string]$clean).Length
    $cutNote = ''
    if ($window.Length -lt $totalChars) {
        $cutNote = ' Показан фрагмент (начало + окно вокруг совпадения с query); всего символов после очистки: ' + [string]$totalChars + '. Повторный вызов read_url с другим query даст другое окно из кэша без повторной загрузки.'
        Write-TeamWorkAISearchDiagLog ('segments: window shown chars=' + [string]$window.Length + ' total=' + [string]$totalChars + ' url=' + $urlClean)
    }

    $preview = ($window -replace '\s+', ' ').Trim()
    if ($preview.Length -gt 200) { $preview = $preview.Substring(0, 200) + '...' }

    $result.Status = 'found'
    $result.Anchor = $urlClean
    $result.CharactersRead = $window.Length
    $result.Matches = @(@{
        File = $urlClean
        Line = '1'
        Text = $preview
    })
    # v2.9.0: пометка SPA_SHELL (флаг ставится при загрузке из сырья, читается
    # и из кэшированного пути). Идёт ПЕРЕД окном текста, чтобы модель увидела
    # её сразу, а не после 12000 символов.
    $spaNote = ''
    if ($script:SearchCache.ContainsKey('readspa|' + $urlClean.ToLowerInvariant())) {
        $spaNote = ' ВНИМАНИЕ: SPA_SHELL - страница крупная, но видимого текста почти нет: данные грузятся динамически; авто-рендер в headless-браузере уже пробовался и не дал больше текста (детали ниже). Не тратьте повторы: (1) SSR-подстраница или нативный эндпоинт - рецепты выдает search; (2) XHR из HTML (window.__, __NEXT_DATA__, .json); (3) принудительный рендер: read_url с render=true; (4) если данных нигде нет - честный ответ с причиной.'
        if ($script:SearchCache.ContainsKey('readrenderdetail|' + $urlClean.ToLowerInvariant())) {
            $spaNote += ' Детали рендера: ' + [string]$script:SearchCache['readrenderdetail|' + $urlClean.ToLowerInvariant()] + '.'
        }
    }
    $renderNote = ''
    if ($script:SearchCache.ContainsKey('readrendered|' + $urlClean.ToLowerInvariant())) {
        $renderNote = ' RENDERED_HEADLESS: текст получен через headless-рендер браузера (Opera, CDP) - обычная HTTP-загрузка отдавала только JS-оболочку.'
    }
    $result.Evidence = 'ЧТЕНИЕ СТРАНИЦЫ (read_url): ' + $urlClean + '. HTML, скрипты, навигация и реклама удалены, остался основной текст.' + $cutNote + $suspectNote + $renderNote + $spaNote + "`n`n" + $window

    return $result
}

# ============================ DISPATCHER ===================================
function Get-TeamWorkAISearchLocalMissFile {
    # Счётчик промахов search(scope=local): файл лежит в рабочем дереве проекта
    # (tmp/teamworkai/search), он межпрогонный и должен переживать прогоны.
    # Если корень неизвестен (воркер-процесс без контекста) - фолбэк на %TEMP%.
    $root = ''
    try { $root = [string]$script:ActiveWorkspaceRoot } catch { }
    if ([string]::IsNullOrWhiteSpace($root)) { try { $root = [string]$script:CanonicalRoot } catch { } }
    if ([string]::IsNullOrWhiteSpace($root)) { try { $root = [string](Get-Location).Path } catch { } }
    $key = 'default'
    try {
        if (-not [string]::IsNullOrWhiteSpace($root)) {
            $md5 = [System.Security.Cryptography.MD5]::Create()
            $hashBytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant()))
            $key = ([System.BitConverter]::ToString($hashBytes) -replace '-', '').Substring(0, 12).ToLowerInvariant()
        }
    } catch { $key = 'default' }
    $missFileName = 'TeamWorkAI_SearchLocalMisses_' + $key + '.txt'
    if (-not [string]::IsNullOrWhiteSpace($root)) {
        $counterDir = Join-Path $root 'tmp/teamworkai/search'
        try {
            if (-not (Test-Path -LiteralPath $counterDir -PathType Container)) { New-Item -ItemType Directory -Path $counterDir -Force | Out-Null }
            return (Join-Path $counterDir $missFileName)
        } catch { }
    }
    return (Join-Path ([System.IO.Path]::GetTempPath()) $missFileName)
}

function Invoke-TeamWorkAISearchLocalScanEngine {
    # SE v3.2: параллельный скан рабочей директории до первого совпадения.
    # 10 потоков (RunspacePool), батчи по 10 файлов; порядок обхода: расширения текущего
    # языка -> конфиги -> остальные. Возвращает объект той же формы, что Search-Portion
    # (Status/Anchor/Evidence/CharactersRead/Scope/Language/FilesRead/UnreadableFiles/
    # StopReason/Matches{File,Line,Text}), поэтому диспетчер обрабатывает его как обычный
    # результат search(scope=local).
    param([string]$Query, [string]$Language, [string]$RootDir)
    $result = @{
        Status = 'not_found'; Anchor = $null; Evidence = ''
        CharactersRead = 0; Scope = 'local-escalation'; Language = $Language
        FilesRead = 0; UnreadableFiles = 0; StopReason = 'completed'
        Matches = @(); Error = $null
    }
    if ([string]::IsNullOrWhiteSpace($Query)) {
        $result.Status = 'error'
        $result.Error = 'SE_SCAN: Query is empty.'
        return $result
    }
    $root = [string]$RootDir
    if ([string]::IsNullOrWhiteSpace($root)) {
        try { $root = [string]$script:ActiveWorkspaceRoot } catch { }
    }
    if ([string]::IsNullOrWhiteSpace($root)) {
        try { $root = [string]$script:CanonicalRoot } catch { }
    }
    if ([string]::IsNullOrWhiteSpace($root)) {
        try { $root = (Get-Location).ProviderPath } catch { $root = (Get-Location).Path }
    }
    try { $rootFull = [System.IO.Path]::GetFullPath($root) } catch { $rootFull = [string]$root }
    if (-not (Test-Path -LiteralPath $rootFull -PathType Container)) {
        $result.Status = 'error'
        $result.Error = ('SE_SCAN: root not found: ' + $rootFull)
        return $result
    }

    $binaryExtensions = @(
        '.mb', '.bm', '.exe', '.dll', '.pyd', '.so', '.dylib', '.pdb', '.lib', '.a',
        '.zip', '.7z', '.rar', '.gz', '.tar', '.xz', '.bz2',
        '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.webp', '.tif', '.tiff',
        '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx',
        '.sqlite', '.db', '.mdb', '.accdb',
        '.wmv', '.mp4', '.avi', '.mov', '.mkv', '.mp3', '.wav', '.flac',
        '.pyc', '.class', '.o', '.obj', '.bin', '.dat',
        '.woff', '.woff2', '.ttf', '.eot', '.otf', '.jar', '.war'
    )
    $configExtensions = @('.ini', '.cfg', '.conf', '.config', '.env', '.json', '.yaml', '.yml', '.toml', '.xml', '.properties')
    $langMap = @{
        'python'     = @('.py', '.pyw', '.pyi')
        'cpp'        = @('.cpp', '.cc', '.cxx', '.c', '.h', '.hpp', '.hh', '.hxx')
        'c++'        = @('.cpp', '.cc', '.cxx', '.c', '.h', '.hpp', '.hh', '.hxx')
        'php'        = @('.php', '.phtml')
        'html'       = @('.html', '.htm', '.css', '.js', '.mjs', '.ts', '.jsx', '.tsx', '.vue', '.scss', '.less')
        'javascript' = @('.html', '.htm', '.css', '.js', '.mjs', '.ts', '.jsx', '.tsx', '.vue', '.scss', '.less')
        'css'        = @('.html', '.htm', '.css', '.js', '.mjs', '.ts', '.jsx', '.tsx', '.vue', '.scss', '.less')
        'mysql'      = @('.sql')
        'sql'        = @('.sql')
        'powershell' = @('.ps1', '.psm1', '.psd1', '.bat', '.cmd')
        'ps1'        = @('.ps1', '.psm1', '.psd1', '.bat', '.cmd')
    }
    $langLower = if ($Language) { $Language.ToLowerInvariant() } else { '' }
    $langExtensions = @()
    if ($langMap.ContainsKey($langLower)) { $langExtensions = @($langMap[$langLower]) }

    $allFiles = @()
    try {
        $allFiles = @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -ErrorAction SilentlyContinue)
    } catch { }
    if ($allFiles.Count -eq 0) {
        $result.Evidence = 'SE_SCAN: в рабочей директории не найдено ни одного файла.'
        return $result
    }

    $tier1 = New-Object System.Collections.Generic.List[string]
    $tier2 = New-Object System.Collections.Generic.List[string]
    $tier3 = New-Object System.Collections.Generic.List[string]
    foreach ($f in $allFiles) {
        try {
            if ($f.Name -like '*.bak*') { continue }
            if ([long]$f.Length -gt 5242880) { continue }
            $ext = [System.IO.Path]::GetExtension($f.Name).ToLowerInvariant()
            if ($binaryExtensions -contains $ext) { continue }
            $fullName = [string]$f.FullName
            if ($fullName -match '(?i)\\(archive|tmp|\.git|\.svn|\.hg|node_modules|__pycache__|venv|\.venv)\\') { continue }
            if ($langExtensions -contains $ext) { $tier1.Add($fullName) }
            elseif ($configExtensions -contains $ext) { $tier2.Add($fullName) }
            else { $tier3.Add($fullName) }
        } catch { }
    }
    $orderedList = New-Object System.Collections.Generic.List[string]
    foreach ($p in ($tier1.ToArray() | Sort-Object)) { $orderedList.Add([string]$p) }
    foreach ($p in ($tier2.ToArray() | Sort-Object)) { $orderedList.Add([string]$p) }
    foreach ($p in ($tier3.ToArray() | Sort-Object)) { $orderedList.Add([string]$p) }
    $ordered = $orderedList.ToArray()
    if ($ordered.Count -eq 0) {
        $result.Evidence = 'SE_SCAN: после фильтрации бинарников и служебных каталогов файлов не осталось.'
        return $result
    }

    $maxFiles = 10000
    $maxSeconds = 120
    $batchSize = 10
    $note = 'АВТОЭСКАЛАЦИЯ (SE): 3 промаха локального поиска подряд - принудительный параллельный скан рабочей директории (10 потоков, приоритет: язык текущего запроса, затем конфиги, затем остальные файлы).'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $worker = {
        param([string]$Path, [string]$Pattern)
        $out = @{ Found = $false; Path = $Path; Line = 0; Text = ''; Chars = 0 }
        try {
            $content = [System.IO.File]::ReadAllText($Path)
            if ([string]::IsNullOrEmpty($content)) { return $out }
            $out.Chars = $content.Length
            $idx = $content.IndexOf($Pattern, [System.StringComparison]::OrdinalIgnoreCase)
            if ($idx -lt 0) { return $out }
            $before = $content.Substring(0, $idx)
            $lineNum = ($before -split "`n").Count
            $start = $before.LastIndexOf("`n") + 1
            $lineEnd = $content.IndexOf("`n", $idx)
            if ($lineEnd -lt 0) { $lineEnd = $content.Length }
            $lineText = $content.Substring($start, $lineEnd - $start).TrimEnd("`r").Trim()
            if ($lineText.Length -gt 500) { $lineText = $lineText.Substring(0, 500) + '...' }
            $out.Found = $true
            $out.Line = $lineNum
            $out.Text = $lineText
        } catch { }
        return $out
    }

    $pool = $null
    try {
        $pool = [runspacefactory]::CreateRunspacePool(1, $batchSize)
        $pool.Open()
    } catch { $pool = $null }

    $filesRead = 0
    $unreadable = 0
    $charsRead = 0
    $stopReason = 'no_matches'
    $hit = $null

    try {
        for ($i = 0; $i -lt $ordered.Count; $i += $batchSize) {
            if ($filesRead -ge $maxFiles) { $stopReason = 'max_files'; break }
            if ($sw.Elapsed.TotalSeconds -ge $maxSeconds) { $stopReason = 'max_seconds'; break }
            $end = [Math]::Min($i + $batchSize, $ordered.Count)
            $batchPaths = @($ordered[$i..($end - 1)])
            $jobs = @()
            foreach ($p in $batchPaths) {
                if ($null -ne $pool) {
                    $ps = [powershell]::Create()
                    $ps.RunspacePool = $pool
                    $null = $ps.AddScript($worker.ToString()).AddArgument([string]$p).AddArgument([string]$Query)
                    $jobs += ,@{ PS = $ps; Handle = $ps.BeginInvoke() }
                } else {
                    $jobs += ,@{ PS = $null; Handle = $null; Path = [string]$p }
                }
            }
            foreach ($job in $jobs) {
                $out = $null
                try {
                    if ($null -ne $job.PS) {
                        $out = $job.PS.EndInvoke($job.Handle)
                    } else {
                        $out = & $worker $job.Path $Query
                    }
                } catch {
                    $out = $null
                    $unreadable++
                }
                finally {
                    if ($null -ne $job.PS) { try { $job.PS.Dispose() } catch { } }
                }
                if ($null -ne $out) {
                    $filesRead++
                    try { $charsRead += [int]$out.Chars } catch { }
                    if ($out.Found -and $null -eq $hit) { $hit = $out }
                }
            }
            if ($null -ne $hit) { break }
        }
    } finally {
        if ($null -ne $pool) { try { $pool.Close() } catch { } }
    }

    $result.FilesRead = $filesRead
    $result.UnreadableFiles = $unreadable
    $result.CharactersRead = $charsRead

    if ($null -ne $hit) {
        $result.Status = 'found'
        $result.Anchor = (([string]$hit.Path) + ':' + [string]$hit.Line)
        $result.Evidence = ($note + ' ' + [string]$hit.Text)
        $result.StopReason = 'completed'
        $result.Matches = @(@{
            File = [string]$hit.Path
            Line = [string]$hit.Line
            Text = [string]$hit.Text
        })
    } else {
        if ($stopReason -eq 'no_matches') {
            $result.Status = 'not_found'
            $result.Evidence = ($note + ' Просканировано файлов: ' + [string]$filesRead + ' (' + [string]$unreadable + ' нечитаемых). Совпадений нет - попробуй search(scope=libraries), search(scope=web) или переформулируй запрос.')
        } else {
            $result.Status = 'partial'
            $result.StopReason = $stopReason
            $result.Evidence = ($note + ' Скан прерван лимитом (' + $stopReason + '). Просканировано файлов: ' + [string]$filesRead + '. Совпадений нет - можно повторить search(scope=local) позже, либо попробовать search(scope=libraries)/search(scope=web).')
        }
    }
    return $result
}

function Invoke-TeamWorkAISearchLocalEscalation {
    # 3 промаха подряд search(scope=local) по рабочей директории ->
    # принудительный ПАРАЛЛЕЛЬНЫЙ скан директории (10 потоков RunspacePool, батчи по 10
    # файлов, до 10000 файлов / 120 секунд) ДО ПЕРВОГО совпадения. Порядок обхода:
    # расширения текущего языка -> конфиги (ini/cfg/json/yaml/xml/...) -> остальные файлы.
    # Найденное возвращается как результат поиска (далее сохранится в якорь); модель
    # видит только строку-улику, окно контекста не расходуется. Счётчик сбрасывается при
    # found/partial и после срабатывания. Промахи 1-2 только добавляют подсказку в Evidence.
    param([string]$Query, [string]$Language, [string]$RootDir, [string]$ScopeLower, [object]$Result)
    if ($null -eq $Result) { return $null }
    if ($ScopeLower -ne 'local') { return $null }
    $status = [string]$Result.Status
    if ($status -eq 'found' -or $status -eq 'partial') {
        try { Remove-Item -LiteralPath (Get-TeamWorkAISearchLocalMissFile) -Force -ErrorAction SilentlyContinue } catch { }
        return $null
    }
    if ($status -ne 'not_found') { return $null }
    $misses = 0
    try {
        $missFile = Get-TeamWorkAISearchLocalMissFile
        if (Test-Path -LiteralPath $missFile) {
            $raw = Get-Content -LiteralPath $missFile -TotalCount 1 -ErrorAction SilentlyContinue
            $null = [int]::TryParse([string]$raw, [ref]$misses)
        }
    } catch { $misses = 0 }
    $misses++
    if ($misses -lt 3) {
        try { Set-Content -LiteralPath (Get-TeamWorkAISearchLocalMissFile) -Value ([string]$misses) -ErrorAction Stop } catch { }
        try {
            $hint = ' [Local search: miss ' + [string]$misses + ' of 3. After the 3rd miss a batch scan of project files until the first match is force-enabled.]'
            $Result.Evidence = ([string]$Result.Evidence + $hint)
        } catch { }
        return $null
    }
    try { Remove-Item -LiteralPath (Get-TeamWorkAISearchLocalMissFile) -Force -ErrorAction SilentlyContinue } catch { }
    $scan = $null
    try {
        $scan = Invoke-TeamWorkAISearchLocalScanEngine -Query $Query -Language $Language -RootDir $RootDir
    } catch {
        return $null
    }
    if ($null -eq $scan) { return $null }
    try { $scan.Scope = 'local-escalation' } catch { }
    return $scan
}
function Invoke-TeamWorkAISearch {
    param([object]$Params)

    # Convert PSCustomObject to hashtable if needed.
    $p = @{}
    if ($Params -is [System.Collections.IDictionary]) {
        $p = $Params
    }
    elseif ($null -ne $Params) {
        foreach ($prop in $Params.PSObject.Properties) {
            $p[$prop.Name] = $prop.Value
        }
    }

    # Normalize parameters using if/else (NOT -or, which returns boolean).
    $Query = if ($p.ContainsKey('Query') -and $p.Query) { [string]$p.Query } else { '' }
    $ScopeRaw = if ($p.ContainsKey('Scope') -and $p.Scope) { [string]$p.Scope } else { 'local' }
    $Scope = $ScopeRaw.Trim()
    $Language = if ($p.ContainsKey('Language') -and $p.Language) { [string]$p.Language } else { '' }
    $RootDir = if ($p.ContainsKey('RootDir') -and $p.RootDir) { [string]$p.RootDir } else { '.' }
    $BatchSize = if ($p.ContainsKey('BatchSize') -and $p.BatchSize) { [int]$p.BatchSize } else { 10 }
    $MaxFiles = if ($p.ContainsKey('MaxFiles') -and $p.MaxFiles) { [int]$p.MaxFiles } else { 200 }
    # Бюджет поиска измеряется в символах, а не в токенах модели.
    # Новое имя max_characters; legacy max_tokens принимается для совместимости.
    $MaxCharacters = if ($p.ContainsKey('MaxCharacters') -and $p.MaxCharacters) { [int]$p.MaxCharacters }
        elseif ($p.ContainsKey('max_characters') -and $p.max_characters) { [int]$p.max_characters }
        elseif ($p.ContainsKey('MaxTokens') -and $p.MaxTokens) { [int]$p.MaxTokens }
        elseif ($p.ContainsKey('max_tokens') -and $p.max_tokens) { [int]$p.max_tokens }
        else { 50000 }
    # URL для scope=read_url (двухэтапный поиск, этап 2). Ключи регистро-
    # независимы: Hashtable в PowerShell сравнивает ключи без учёта регистра.
    $Url = if ($p.ContainsKey('Url') -and $p.Url) { [string]$p.Url }
        elseif ($p.ContainsKey('Link') -and $p.Link) { [string]$p.Link }
        elseif ($p.ContainsKey('Href') -and $p.Href) { [string]$p.Href }
        else { '' }
    # Лимит символов очищенной страницы для read_url: 2000..40000, по умолчанию 12000.
    $ReadUrlMaxChars = 12000
    if ($p.ContainsKey('MaxCharacters') -and $p.MaxCharacters) { $ReadUrlMaxChars = [int]$p.MaxCharacters }
    elseif ($p.ContainsKey('max_characters') -and $p.max_characters) { $ReadUrlMaxChars = [int]$p.max_characters }
    elseif ($p.ContainsKey('MaxTokens') -and $p.MaxTokens) { $ReadUrlMaxChars = [int]$p.MaxTokens }
    elseif ($p.ContainsKey('max_tokens') -and $p.max_tokens) { $ReadUrlMaxChars = [int]$p.max_tokens }
    if ($ReadUrlMaxChars -lt 2000) { $ReadUrlMaxChars = 2000 }
    if ($ReadUrlMaxChars -gt 40000) { $ReadUrlMaxChars = 40000 }

    # v2.9.1: форс-рендер для scope=read_url (аргумент render, bool).
    $ReadUrlRender = $false
    foreach ($renderKey in @('Render', 'render')) {
        if ($p.ContainsKey($renderKey)) {
            $renderVal = $p[$renderKey]
            if ($renderVal -is [bool]) { $ReadUrlRender = $renderVal }
            else { $ReadUrlRender = ([string]$renderVal -match '^(?i)(true|1|yes)$') }
            break
        }
    }

    # v2.9.2: полный скриншот по умолчанию (требование: снимать страницу целиком).
    # fullpage=false - снять только вьюпорт (обратная совместимость).
    $FullPage = $true
    foreach ($fpKey in @('FullPage', 'fullpage')) {
        if ($p.ContainsKey($fpKey)) {
            $fpVal = $p[$fpKey]
            if ($fpVal -is [bool]) { $FullPage = $fpVal }
            else { $FullPage = ([string]$fpVal -match '^(?i)(true|1|yes)$') }
            break
        }
    }

    # v2.9.3 (PLAN-printscreen-capture): аргументы новых scope screen/maya_shot.
    # window - целевое окно для подготовки (имя процесса или подстрока заголовка),
    # пусто = захват всего рабочего стола без подготовки окна. expect - ОБЯЗАТЕЛЕН
    # для screen/maya_shot: что обязано быть видно на PNG; без него вызов
    # отклоняется ДО снимка (MISSING_EXPECT).
    $Window = if ($p.ContainsKey('Window') -and $p.Window) { [string]$p.Window } else { '' }
    $Expect = if ($p.ContainsKey('Expect') -and $p.Expect) { [string]$p.Expect } else { '' }

    # v2.9.3 (PLAN-printscreen-capture): Stage B-протокол для ЛЮБОГО снимка
    # (screen/maya_shot): PNG на диске - это ещё НЕ доказательство. Модель обязана
    # прочитать его назад и сверить видимое с expect (CAPTURE_MISMATCH при расхождении).
    $CaptureProtocol = 'CAPTURE IS NOT PROOF: факт создания PNG ещё ничего не доказывает. ОБЯЗАТЕЛЬНО прочитайте файл назад (read_file), опишите что реально видно и сверьте с EXPECTED=' + [string]$Expect + '. Расхождение -> CAPTURE_MISMATCH, успех по одному факту наличия файла не заявляйте. READ_BACK: путь к PNG берите ДОСЛОВНО из поля Path этого результата и передавайте его в read_file как есть - не пересобирайте путь из памяти (галлюцинация run-id или имени файла даёт Путь не существует и обрыв цепочки проверки).'

    # P4 (ран 20261221-173353): вызов с url, но БЕЗ scope, уходил в scope=local
    # (локальный поиск по файлам) и ветка read_url не срабатывала. Теперь пустой
    # или отсутствующий scope при наличии url однозначно читает страницу.
    # Явно заданный scope не меняется - обратная совместимость.
    if ((-not $p.ContainsKey('Scope') -or [string]::IsNullOrWhiteSpace([string]$p.Scope)) -and
        -not [string]::IsNullOrWhiteSpace($Url) -and
        $Url -match '(?i)^https?://') {
        $Scope = 'read_url'
    }

    $scopeLower = $Scope.ToLower()
    # FIX (PLAN-capture-refine): scope=playblast is a friendly alias for maya_shot.
    # The maya_ prefix made small models emit a non-existent maya_shot TOOL name;
    # normalizing here (before the switch) keeps the case label and tests intact.
    if ($scopeLower -eq 'playblast') { $scopeLower = 'maya_shot' }

    $result = switch -regex ($scopeLower) {
        'local' {
            Search-Local -Query $Query -Language $Language -RootDir $RootDir
        }
        'libraries' {
            Search-Libraries -Query $Query -Language $Language -RootDir $RootDir
        }
        'portion' {
            Search-Portion -Query $Query -Language $Language -RootDir $RootDir -BatchSize $BatchSize -MaxFiles $MaxFiles -MaxCharacters $MaxCharacters
        }
        'web' {
            # v2.8.1: dead fallback removed. Search-Web ended at the non-existent
            # router endpoint 127.0.0.1:8080/api/v1/search (404 + HTML) and its
            # raw body went into Evidence as junk JSON. SearXNG already runs
            # inside Search-Sites as the first whitelist source, so web keeps
            # its internet coverage without the router stage.
            Search-Sites -Query $Query
        }
        'sites' {
            Search-Sites -Query $Query
        }
        'read_url|^url$|^fetch$' {
            # Двухэтапный поиск, этап 2: чтение одной страницы по URL с очисткой
            # от скриптов, навигации и рекламы. Query используется для умного окна.
            $r = Invoke-TeamWorkAISearchReadUrl -Url $Url -Query $Query -MaxChars $ReadUrlMaxChars -Render $ReadUrlRender
            $r
        }
        'vision_check' {
            # v2.9.2 capability-first + TWAI-VISION-GATE: СНАЧАЛА живой пробник
            # сервера (Test-TeamWorkAIServerImageSupport: POST 1x1 PNG в
            # endpoint input_tokens). Строка mmproj в ini НЕ проверяется -
            # она не доказывает ни наличие, ни отсутствие зрительных весов.
            $verdict = $null
            if (Get-Command -Name Get-TeamWorkAIImageReadability -ErrorAction SilentlyContinue) {
                $verdict = Get-TeamWorkAIImageReadability
            }
            $serverSupport = $null
            if (Get-Command -Name Test-TeamWorkAIServerImageSupport -ErrorAction SilentlyContinue) {
                try { $serverSupport = Test-TeamWorkAIServerImageSupport } catch { $serverSupport = $null }
            }
            if ($serverSupport -is [bool] -and -not $serverSupport) {
                @{
                    Status = 'error'
                    Error = 'VISION_UNAVAILABLE'
                    Evidence = 'VISION_UNAVAILABLE: живой пробник сервера отклонил изображения (endpoint input_tokens ответил "image input is not supported") - зрительных весов у этой сессии нет. Канала зрения нет: scope=screenshot НЕ вызывайте, PNG не будут созданы. Честно сообщите об этом в ответе и решите задачу другим способом (текст, API, скрипты, числовые проверки). Визуальные наблюдения не заявляйте.'
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'vision_check'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            elseif ($null -eq $verdict) {
                @{
                    Status = 'error'
                    Error = 'VISION_CHECK_UNAVAILABLE'
                    Evidence = 'VISION_CHECK_UNAVAILABLE: функция проверки конфига недоступна в этом окружении. Считайте vision не подтверждённым: scope=screenshot НЕ вызывайте, работайте по DOM/тексту и не заявляйте визуальных наблюдений.'
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'vision_check'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            elseif ($serverSupport -ne $true) {
                # Пробник не смог подтвердить приём изображений (401/404/таймаут/
                # обрыв). Честнее придерживаться текстового пути, чем обещать
                # VISION_OK непроверенному серверу.
                @{
                    Status = 'error'
                    Error = 'VISION_UNAVAILABLE'
                    Evidence = 'VISION_UNAVAILABLE: живой пробник не смог подтвердить поддержку изображений этой сессией сервера (сервер не ответил на проверку). Не утверждайте зрение и не вызывайте scope=screenshot: работайте текстом/API/скриптами. Если нужна визуальная проверка - подтвердите факт скриптом с числовым/текстовым выводом.'
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'vision_check'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            elseif ($verdict.Allowed) {
                @{
                    Status = 'found'
                    Error = ''
                    Evidence = ('VISION_OK: живой пробник сервера подтвердил приём изображений; ' + [string]$verdict.Reason + ' Порядок: теперь можно вызывать scope=screenshot (PNG будет создан и читаем); после съёмки подтвердите perception чтением PNG - если картинку не воспринимаете, визуальные наблюдения не заявляйте. MULTI-CAPTURE MANDATORY (зрение подтверждено): чтобы получить однозначный ответ ДА/НЕТ, подтверждает ли изображение факт, НЕ опирайтесь на один PNG - В ОДНОМ ответе отправьте ДВА независимых вызова search на одну цель (работа в Maya: scope=screen c window=<приложение> И scope=maya_shot либо scope=playblast; браузер или обычные окна: scope=screenshot И scope=screen; допускается и три снимка), прочитайте КАЖДЫЙ PNG назад дословно по READ_BACK из этого же результата (не пересобирайте путь из памяти), сравните каждый с expect и выносите вердикт ТОЛЬКО когда все снимки согласны; расхождение -> CAPTURE_MISMATCH с указанием расхождения.')
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'vision_check'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            else {
                @{
                    Status = 'error'
                    Error = 'VISION_UNAVAILABLE'
                    Evidence = ('VISION_UNAVAILABLE: ' + [string]$verdict.Reason + ' Слой отказа: ' + [string]$verdict.Layer + '. scope=screenshot в этом ране запрещён (гейт не пропустит, браузер не запустится). Работайте по DOM/тексту и не заявляйте визуальных наблюдений.')
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'vision_check'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
        }
        'screenshot' {
            # v2.9.2 + TWAI-VISION-GATE: ГЕЙТ до запуска браузера. Живой
            # пробник (кэш): $false - мгновенный отказ без PNG, даже если слои
            # чтения формально разрешают. Пустой Url достаём из query: модели
            # кладут ссылку туда, а аргумент url может отсутствовать в вызове.
            if ([string]::IsNullOrWhiteSpace($Url) -and $Query -match '(?i)(https?://\S+)') {
                $Url = $Matches[1].TrimEnd('.', ',', ')', ']', '"', "'")
            }
            $serverSupport = $null
            if (Get-Command -Name Test-TeamWorkAIServerImageSupport -ErrorAction SilentlyContinue) {
                try { $serverSupport = Test-TeamWorkAIServerImageSupport } catch { $serverSupport = $null }
            }
            if ($serverSupport -is [bool] -and -not $serverSupport) {
                @{
                    Status = 'error'
                    Error = 'VISION_UNAVAILABLE'
                    Evidence = 'VISION_GATE: scope=screenshot заблокирован - живой пробник подтвердил, что сервер этой сессии не принимает изображения. PNG не создаётся, браузер не запускается. Вызовите search(scope=vision_check) - там честный VISION_UNAVAILABLE - и решите задачу текстом/API/скриптами; визуальные наблюдения не заявляйте.'
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'screenshot'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            else {
            $gate = $null
            if (Get-Command -Name Get-TeamWorkAIImageReadability -ErrorAction SilentlyContinue) {
                $gate = Get-TeamWorkAIImageReadability
            }
            if ($null -eq $gate -or -not $gate.Allowed) {
                $gateReason = if ($null -eq $gate) { 'конфиг проверить не удалось' } else { [string]$gate.Reason }
                @{
                    Status = 'error'
                    Error = 'VISION_UNAVAILABLE'
                    Evidence = ('VISION_GATE: scope=screenshot заблокирован: ' + $gateReason + ' Сначала вызовите search(scope=vision_check) и получите VISION_OK; при VISION_UNAVAILABLE не вызывайте screenshot - работайте по DOM/тексту и не заявляйте визуальных наблюдений.')
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'screenshot'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            else {
                # Снимок страницы целиком по умолчанию (fullpage=false - вьюпорт).
                $r = Invoke-TeamWorkAISearchScreenshot -Url $Url -FullPage:$FullPage
                # v2.9.3 Stage B: CAPTURE IS NOT PROOF распространён и на браузерный
                # снимок - PNG читается назад и сверяется с ожиданиями модели.
                if ($null -ne $r -and [bool]$r.Success) { $r.Evidence = ([string]$r.Evidence + ' READ_BACK= ' + [string]$r.Path + ' (pass EXACTLY this path to read_file; never rebuild it). ' + $CaptureProtocol) }
                $r
            }
            }
        }
        'screen' {
            # v2.9.3 TWAI-SCREEN-CAPTURE: системный ПртСкр рабочего стола (PrintScreen).
            # С.window сначала выполняется ШАГ 1 - подготовка целевого окна (foreground,
            # restore из свёрнутого, fullscreen, topmost) - внутри Invoke-TeamWorkAIScreenCapture.
            if ([string]::IsNullOrWhiteSpace($Expect)) {
                @{
                    Status = 'error'
                    Error = 'MISSING_EXPECT'
                    Evidence = 'MISSING_EXPECT: scope=screen требует обязательный аргумент expect - что ОБЯЗАТЕЛЬНО должно быть видно на PNG. Вызов отклонён ДО снимка. Повторите вызов с expect="..." (опишите ожидаемое содержимое кадра); после снимка выполняйте протокол CAPTURE IS NOT PROOF из Evidence.'
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'screen'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            else {
                $serverSupport = $null
                if (Get-Command -Name Test-TeamWorkAIServerImageSupport -ErrorAction SilentlyContinue) {
                    try { $serverSupport = Test-TeamWorkAIServerImageSupport } catch { $serverSupport = $null }
                }
                $gateBlocked = ($serverSupport -is [bool] -and -not $serverSupport)
                $gateReason = if ($gateBlocked) { 'живой пробник сервера отклонил изображения' } else { '' }
                if (-not $gateBlocked) {
                    $gate = $null
                    if (Get-Command -Name Get-TeamWorkAIImageReadability -ErrorAction SilentlyContinue) {
                        $gate = Get-TeamWorkAIImageReadability
                    }
                    if ($null -eq $gate -or -not $gate.Allowed) {
                        $gateBlocked = $true
                        $gateReason = if ($null -eq $gate) { 'конфиг проверить не удалось' } else { [string]$gate.Reason }
                    }
                }
                if ($gateBlocked) {
                    @{
                        Status = 'error'
                        Error = 'VISION_UNAVAILABLE'
                        Evidence = ('VISION_GATE: scope=screen заблокирован: ' + $gateReason + '. PNG не создаётся. Вызовите search(scope=vision_check) - там честный VISION_UNAVAILABLE - и решите задачу текстом/API/скриптами; визуальные наблюдения не заявляйте.')
                        Anchor = $null
                        CharactersRead = 0
                        Scope = 'screen'
                        Language = $Language
                        FilesRead = 0
                        UnreadableFiles = 0
                        StopReason = 'completed'
                        Matches = @()
                    }
                }
                else {
                    $cap = $null
                    $capError = ''
                    if (Get-Command -Name Invoke-TeamWorkAIScreenCapture -ErrorAction SilentlyContinue) {
                        try { $cap = Invoke-TeamWorkAIScreenCapture -Window $Window } catch { $capError = ('исключение: ' + $_.Exception.Message) }
                    }
                    else { $capError = 'функция Invoke-TeamWorkAIScreenCapture не найдена в модуле Search' }
                    if ($null -ne $cap -and [bool]$cap.Success) {
                        @{
                            Status = 'found'
                            Success = $true
                            Path = [string]$cap.Path
                            Bytes = [int]$cap.Bytes
                            Evidence = ('SCREEN_CAPTURE_OK (scope=screen): ' + [string]$cap.Path + ' (' + [string]$cap.Bytes + ' байт, PNG). Stage A: ' + [string]$cap.StageA + '. READ_BACK= ' + [string]$cap.Path + ' (pass EXACTLY this path to read_file; never rebuild it). ' + $CaptureProtocol)
                            Anchor = $null
                            CharactersRead = 0
                            Scope = 'screen'
                            Language = $Language
                            FilesRead = 0
                            UnreadableFiles = 0
                            StopReason = 'completed'
                            Matches = @()
                        }
                    }
                    else {
                        $failDetail = if ($null -ne $cap -and -not [string]::IsNullOrWhiteSpace([string]$cap.Detail)) { [string]$cap.Detail } else { $capError }
                        @{
                            Status = 'error'
                            Error = 'SCREEN_CAPTURE_FAILED'
                            Evidence = ('SCREEN_CAPTURE_FAILED: ' + $failDetail + '. PNG не создан - содержимое экрана НЕ заявляйте. При визуальных ограничениях вызовите search(scope=vision_check) и работайте текстом/API. Диспетчер уже сделал ОДИН автоматический повтор Cap - если ошибка всё же повторилась, просто вызовите scope=screen ЕЩЁ РАЗ (транзиентный сбой десктопа бывает однократным), а при повторной неудаче возьмите scope=maya_shot/playblast (кадр вьюпорта Maya) и продолжите по нему.')
                            Anchor = $null
                            CharactersRead = 0
                            Scope = 'screen'
                            Language = $Language
                            FilesRead = 0
                            UnreadableFiles = 0
                            StopReason = 'completed'
                            Matches = @()
                        }
                    }
                }
            }
        }
        'maya_shot' {
            # v2.9.3 TWAI-MAYA-SHOT: playblast одного кадра вьюпорта Maya в PNG
            # через maya_command (GUI-сессия). Stage A = PNG создан и непуст.
            if ([string]::IsNullOrWhiteSpace($Expect)) {
                @{
                    Status = 'error'
                    Error = 'MISSING_EXPECT'
                    Evidence = 'MISSING_EXPECT: scope=maya_shot требует обязательный аргумент expect - что ОБЯЗАТЕЛЬНО должно быть видно на кадре (например "Maya viewport с полисферой"). Вызов отклонён ДО снимка. ПРОТОКОЛ КАДРА: (1) maya_command: cmds.currentTime(1) - нужный кадр; (2) выделите объект интереса (или оставьте выделение пустым - камера встанет на всю сцену); (3) повторите вызов с expect="...". Инструмент сам выполнит viewFit + refresh + playblast ОДНОГО кадра в JPG без альфа-канала; после снимка выполняйте протокол CAPTURE IS NOT PROOF из Evidence.'
                    Anchor = $null
                    CharactersRead = 0
                    Scope = 'maya_shot'
                    Language = $Language
                    FilesRead = 0
                    UnreadableFiles = 0
                    StopReason = 'completed'
                    Matches = @()
                }
            }
            else {
                $serverSupport = $null
                if (Get-Command -Name Test-TeamWorkAIServerImageSupport -ErrorAction SilentlyContinue) {
                    try { $serverSupport = Test-TeamWorkAIServerImageSupport } catch { $serverSupport = $null }
                }
                $gateBlocked = ($serverSupport -is [bool] -and -not $serverSupport)
                $gateReason = if ($gateBlocked) { 'живой пробник сервера отклонил изображения' } else { '' }
                if (-not $gateBlocked) {
                    $gate = $null
                    if (Get-Command -Name Get-TeamWorkAIImageReadability -ErrorAction SilentlyContinue) {
                        $gate = Get-TeamWorkAIImageReadability
                    }
                    if ($null -eq $gate -or -not $gate.Allowed) {
                        $gateBlocked = $true
                        $gateReason = if ($null -eq $gate) { 'конфиг проверить не удалось' } else { [string]$gate.Reason }
                    }
                }
                if ($gateBlocked) {
                    @{
                        Status = 'error'
                        Error = 'VISION_UNAVAILABLE'
                        Evidence = ('VISION_GATE: scope=maya_shot заблокирован: ' + $gateReason + '. PNG не создаётся. Вызовите search(scope=vision_check) - там честный VISION_UNAVAILABLE - и решите задачу текстом/API/скриптами; визуальные наблюдения не заявляйте.')
                        Anchor = $null
                        CharactersRead = 0
                        Scope = 'maya_shot'
                        Language = $Language
                        FilesRead = 0
                        UnreadableFiles = 0
                        StopReason = 'completed'
                        Matches = @()
                    }
                }
                else {
                    # Каталог - та же политика, что у scope=screenshot: личная папка
                    # модели внутри рана, fallback - общий tmp/teamworkai/screenshots.
                    $shotDir = ''
                    try { if (-not [string]::IsNullOrWhiteSpace([string]$script:ActiveModelOutput)) { $shotDir = Join-Path ([string]$script:ActiveModelOutput) 'screenshots' } } catch { $shotDir = '' }
                    if ([string]::IsNullOrWhiteSpace($shotDir)) {
                        $wsRoot = ''
                        try { $wsRoot = [string]$script:ActiveWorkspaceRoot } catch { $wsRoot = '' }
                        if ([string]::IsNullOrWhiteSpace($wsRoot)) { $wsRoot = [System.IO.Path]::GetTempPath() }
                        $shotDir = Join-Path $wsRoot 'tmp\teamworkai\screenshots'
                    }
                    try { if (-not (Test-Path -LiteralPath $shotDir -PathType Container)) { New-Item -ItemType Directory -Path $shotDir -Force | Out-Null } } catch { }
                    $stampMs = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
                    $prefix = Join-Path $shotDir ('mayashot_' + $stampMs)
                    # v3.0 TWAI-MAYA-SHOT: JPG без альфы (решение 2026-12-23):
                    # - compression='jpg' - у playblast НЕТ флага отключения альфы
                    #   (проверено cmds.help('playblast') в Maya 2026), PNG всегда
                    #   RGBA (COLOR_TYPE=6); BMP даёт 32bpp + 3.7MB. JPG: FF D8 FF,
                    #   без альфы, ~140KB на 1280x720.
                    # - viewFit: камера обязана смотреть на объект интереса
                    #   (выделение, иначе вся сцена) - иначе кадр пустой.
                    # - Кадр = текущий кадр таймлайна; для первого кадра модель
                    #   вызывает maya_command cmds.currentTime(1) ДО этого скоупа.
                    $py = "import maya.cmds as _c`n_out = r'" + $prefix + "'`n_sel = _c.ls(sl=True)`nif _sel:`n    _c.viewFit(_sel)`nelse:`n    _c.viewFit(all=True)`n_c.refresh(f=True)`n_c.playblast(format='image', filename=_out, compression='jpg', frame=_c.currentTime(q=True), forceOverwrite=True, sequenceTime=False, clearCache=True, viewer=False, showOrnaments=False, offScreen=True, framePadding=4, percent=100, widthHeight=[1280,720])"
                    $mayaErr = ''
                    if (Get-Command -Name Invoke-MayaCommandTool -ErrorAction SilentlyContinue) {
                        try {
                            $null = Invoke-MayaCommandTool -ArgsObject @{ code = $py; timeout_sec = 120; purpose = 'maya_shot playblast single frame'; success_criteria = 'JPEG file (FF D8 FF) created in screenshots dir' }
                        }
                        catch { $mayaErr = $_.Exception.Message }
                    }
                    else { $mayaErr = 'модуль TeamWorkAI.Maya.ps1 не загружен (maya_command недоступен)' }
                    $made = $null
                    if ([string]::IsNullOrWhiteSpace($mayaErr)) {
                        $made = Get-ChildItem -LiteralPath $shotDir -Filter ('mayashot_' + $stampMs + '*') -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
                    }
                    if ($null -ne $made -and $made.Length -gt 0) {
                        @{
                            Status = 'found'
                            Success = $true
                            Path = [string]$made.FullName
                            Bytes = [int]$made.Length
                            Evidence = ('MAYA_SHOT_OK (scope=maya_shot): ' + [string]$made.FullName + ' (' + [string]$made.Length + ' байт, JPEG без альфа-канала, playblast одного кадра вьюпорта после viewFit объекта). Stage A: файл создан и непуст. READ_BACK= ' + [string]$made.FullName + ' (pass EXACTLY this path to read_file; never rebuild it). ' + $CaptureProtocol)
                            Anchor = $null
                            CharactersRead = 0
                            Scope = 'maya_shot'
                            Language = $Language
                            FilesRead = 0
                            UnreadableFiles = 0
                            StopReason = 'completed'
                            Matches = @()
                        }
                    }
                    else {
                        $fail = if (-not [string]::IsNullOrWhiteSpace($mayaErr)) { $mayaErr } else { 'playblast не создал JPEG в ' + $shotDir }
                        @{
                            Status = 'error'
                            Error = 'MAYA_SHOT_FAILED'
                            Evidence = ('MAYA_SHOT_FAILED: ' + $fail + '. Кадр НЕ снят - содержимое вьюпорта не заявляйте. Проверьте maya_status/maya_start и повторите; при визуальных ограничениях вызовите search(scope=vision_check).')
                            Anchor = $null
                            CharactersRead = 0
                            Scope = 'maya_shot'
                            Language = $Language
                            FilesRead = 0
                            UnreadableFiles = 0
                            StopReason = 'completed'
                            Matches = @()
                        }
                    }
                }
            }
        }
        'auto' {
            # Auto order is local-first: local -> libraries -> portion -> sites.
            # v2.8.1: the trailing Search-Web stage was removed (dead router).
            $r = Search-Local -Query $Query -Language $Language -RootDir $RootDir
            if ($r.Status -ne 'found') {
                $r = Search-Libraries -Query $Query -Language $Language -RootDir $RootDir
            }
            if ($r.Status -ne 'found') {
                $r = Search-Portion -Query $Query -Language $Language -RootDir $RootDir -BatchSize $BatchSize -MaxFiles $MaxFiles -MaxCharacters $MaxCharacters
            }
            if ($r.Status -ne 'found') {
                $r = Search-Sites -Query $Query
            }
            # v2.8.1: dead Search-Web fallback removed here as well (see 'web');
            # Search-Sites (SearXNG first) is the final internet stage of auto.
            $r
        }
        default {
            @{
                Status = 'error'
                Error = "Unknown Scope: $Scope"
                Evidence = 'Неизвестный Scope. Доступны: local, libraries, portion, sites, web, read_url (параметр url="..."), vision_check, screenshot (только после vision_check; ПРОТОКОЛ CAPTURE IS NOT PROOF), screen (системный ПртСкр; ОБЯЗАТЕЛЕН expect; до снимка подготовка окна), maya_shot (playblast вьюпорта; алиас playblast; ОБЯЗАТЕЛЕН expect), auto. ВАЖНО: screen/maya_shot/playblast/screenshot/vision_check - это НЕ отдельные инструменты, а значения параметра scope инструмента search - вызывать можно только как search c scope=.'
                Anchor = $null
                CharactersRead = 0
                Scope = $scopeLower
                Language = $Language
                FilesRead = 0
                UnreadableFiles = 0
                StopReason = 'completed'
                Matches = @()
            }
        }
    }

    # Диагностика сети: если внешний скоуп не нашёл результат, объясняем модели
    # причину - запрет настройки AllowInternet, отсутствие сети или блокировку
    # выхода на внешний IP (заглушка / локальная сеть есть / сети нет вообще).
    if ($result.Status -ne 'found') {
        $internetScopes = @('web', 'sites', 'auto', 'read_url')
        if ($scopeLower -in $internetScopes) {
            $diagText = Get-TeamWorkAISearchNetworkDiagnosis
            if (-not [string]::IsNullOrWhiteSpace($diagText)) {
                $result.Evidence = ([string]$result.Evidence + ' ' + $diagText).Trim()
            }
        }
    }

    # После 3 промахов search(scope=local) -> принудительный параллельный скан директории до первого совпадения.
    try {
        $escalated = Invoke-TeamWorkAISearchLocalEscalation -Query $Query -Language $Language -RootDir $RootDir -ScopeLower $scopeLower -Result $result
        if ($null -ne $escalated) { $result = $escalated }
    } catch { }

    # Cleanup after unsuccessful search.
    if ($result.Status -ne 'found') {
        Clear-TeamWorkAISearchContext
    }

    return $result
}

# Module initialized.

# ============================ PARALLEL INVOKER (встроен из Invoke-TeamWorkAITool.ps1) ============================
# При прямом запуске через powershell.exe -File выполняет один read-only инструмент и возвращает JSON.
# При dot-source из TeamWorkAI.ps1 (InvocationName = '.') блок пропускается, чтобы не прервать основной цикл.
if ($MyInvocation.InvocationName -ne '.') {
    if (-not [string]::IsNullOrWhiteSpace($ArgumentsBase64)) {
        $ArgumentsJson = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($ArgumentsBase64))
    }

    # Устанавливаем режим библиотеки, чтобы не выполнялся основной цикл TeamWorkAI.ps1
    $allowedParallelTools = @(
        'read_file',
        'list_files',
        'list_symbols',
        'read_symbol',
        'read_imports',
        'read_rules',
        'search',
        'search_files'
    )

    if ($ToolName -notin $allowedParallelTools) {
        $denied = [pscustomobject]@{
            ToolName = $ToolName
            Result   = $null
            Success  = $false
            Error    = 'TOOL_NOT_ALLOWED_IN_PARALLEL_INVOKER'
        }

        $denied | ConvertTo-Json -Depth 3 -Compress
        exit 2
    }
    $env:TEAMWORKAI_LIB_MODE = '1'

    $scriptDir = Split-Path -Path $PSCommandPath -Parent
    $teamWorkAiPath = Join-Path $scriptDir 'TeamWorkAI.ps1'

    if (-not (Test-Path -LiteralPath $teamWorkAiPath)) {
        Write-Error "TeamWorkAI.ps1 not found at $teamWorkAiPath"
        exit 1
    }

    try {
        . $teamWorkAiPath
        $result = Invoke-AgentTool -Name $ToolName -ArgumentsJson $ArgumentsJson

        if ($null -eq $result) { $resultText = '' }
        elseif ($result -is [string]) { $resultText = [string]$result }
        else { $resultText = ConvertTo-Json -InputObject $result -Depth 30 -Compress }
        $toolResultText = $resultText
        $toolSuccess = $true
        $toolError = $null
        if ($toolResultText -like 'TOOL_ERROR*' -or $toolResultText -like 'TOOL_REJECTED*') {
            $toolSuccess = $false
            $toolError = $toolResultText
        }

        if ($toolSuccess -and $toolResultText -match '\"Status\"\\s*:\\s*\"error\"') {
            $toolSuccess = $false
            $toolError = $toolResultText
        }

        $output = [pscustomobject]@{
            ToolName = $ToolName
            Result   = $resultText
            Success = $toolSuccess
            Error = $toolError
        }
        $output | ConvertTo-Json -Depth 30 -Compress
    }
    catch {
        $output = [pscustomobject]@{
            ToolName = $ToolName
            Result   = $null
            Success  = $false
            Error    = $_.Exception.Message
        }
        $output | ConvertTo-Json -Depth 30 -Compress
        exit 1
    }
}
