# serve-viewer.ps1
# samjil AI Agent 통합 웹 뷰어 서버 (Delegate 위임 기록 · 실측 통계 · 계정 한도 · 부계정 채팅)
#
# 사용법:
#   .\serve-viewer.ps1                   # 브라우저 실행 및 http://127.0.0.1:8787 서빙
#   .\serve-viewer.ps1 -Port 9000        # 포트 지정
#   .\serve-viewer.ps1 -WatcherCheckSeconds 120   # 워처 자동 점검 주기(초). 0이면 점검 안 함
#   종료: 이 창에서 Ctrl+C
#
# agy 워처(watch-agy.ps1)가 꺼져 있으면 뷰어가 주기적으로(기본 60초) 점검해서 창 없이 다시 켭니다.
# stop-agy 로 일부러 끈 상태(manual_stop.flag)면 켜지 않습니다. 끄려면 -NoAgent 를 쓰세요.

param(
    [string]$HandoffDir = "",
    [string]$DataDir    = "",
    [string]$RuntimeDir = "",
    [string]$WebDir     = "",
    [string]$ClaudeProjectsDir = "",
    [string]$AgyAppDir = "",
    [int]$Port          = 8787,
    [switch]$NoBrowser  = $false,
    [switch]$NoAgent    = $false,
    [int]$WatcherCheckSeconds = 60,
    [switch]$WorkerMode = $false, # 같은 프로세스의 일꾼으로 돌 때. 사용자는 쓰지 않는다
    [switch]$WarmupMode = $false  # 시작할 때 캐시를 미리 채우는 런스페이스. 사용자는 쓰지 않는다
)

$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::InputEncoding  = [System.Text.Encoding]::UTF8

$parentDir = Split-Path $PSScriptRoot -Parent

# 위임 폴더 배치(runtime / data)는 agy-layout.ps1 이 정한다. 설치본 옆 · 저장소 옆 · 내 폴더 순서로 찾는다.
$layoutCands = @(
    (Join-Path $parentDir "delegate-agy\scripts\sub\agy-layout.ps1"),
    (Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\agy-layout.ps1"),
    (Join-Path $PSScriptRoot "runtime\delegate-agy\scripts\sub\agy-layout.ps1")
)
$layoutFile = $layoutCands | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if ($layoutFile) { . $layoutFile } else { Write-Error "agy-layout.ps1 을 찾을 수 없습니다. install.ps1 로 설치돼 있는지 확인하세요."; exit 1 }

if (-not $RuntimeDir) {
    if ($DataDir) {
        $RuntimeDir = Join-Path (Split-Path $DataDir -Parent) "runtime"
    } elseif ($env:AGY_DELEGATE_RUNTIME) {
        $RuntimeDir = $env:AGY_DELEGATE_RUNTIME
    } else {
        $RuntimeDir = Join-Path $env:USERPROFILE ".samjil\delegate-agy\runtime"
        if (-not (Test-Path -LiteralPath $RuntimeDir) -and $parentDir -and (Test-Path -LiteralPath (Join-Path $parentDir "delegate-agy\runtime"))) {
            $RuntimeDir = Join-Path $parentDir "delegate-agy\runtime"
        }
    }
}
# 옛 배치(runtime\outbox · runtime\logs\agy.db 등)면 새 배치로 옮긴다(이미 옮겼으면 아무것도 안 함).
if (Test-Path -LiteralPath $RuntimeDir) { try { Move-AgyLegacyLayout $RuntimeDir | Out-Null } catch {} }
if (-not $DataDir) { $DataDir = Get-AgyDataDir $RuntimeDir }

if (-not $WebDir) {
    $WebDir = Join-Path $PSScriptRoot "web"
}

if (-not $ClaudeProjectsDir) {
    if ($env:CLAUDE_PROJECTS_DIR) {
        $ClaudeProjectsDir = $env:CLAUDE_PROJECTS_DIR
    } else {
        $ClaudeProjectsDir = Join-Path $env:USERPROFILE ".claude\projects"
    }
}

if (-not $AgyAppDir) {
    if ($env:AGY_APP_DATA_DIR) {
        $AgyAppDir = $env:AGY_APP_DATA_DIR
    } else {
        $AgyAppDir = Join-Path $env:USERPROFILE ".gemini\antigravity"
    }
}


New-Item -ItemType Directory -Force -Path $DataDir, (Join-Path $DataDir "cache") | Out-Null



if (-not (Test-Path $WebDir)) {

    Write-Error "web 폴더를 찾을 수 없습니다: $WebDir"

    exit 1

}



# 워처 상태 판정/자동 재시작 헬퍼
. (Join-Path $PSScriptRoot "watcher-health.ps1")
$WatcherRuntimeDir = $RuntimeDir
# 위임 기록·세션 DB(<위임>\data\delegate.db). /data/ 로 내보내는 cache 폴더 밖에 둔다.
$AgyDbPath = Join-Path $DataDir "delegate.db"

# Claude Desktop 세션 및 링크 색인 헬퍼
$claudeSessionsScript = Join-Path $PSScriptRoot "claude-sessions.ps1"
if (Test-Path -LiteralPath $claudeSessionsScript) {
    try {
        . $claudeSessionsScript
    } catch {
        Write-Warning ("claude-sessions.ps1 로드 실패: {0}" -f $_.Exception.Message)
    }
}

# Claude 세션 기록에서 호출별 사용량을 읽는 헬퍼(핸드오프 c2a 카드의 Claude 쪽 토큰). 못 불러와도 그 기능만 빠진다.
$claudeUsageScript = Join-Path $PSScriptRoot "claude-usage.ps1"
if (Test-Path -LiteralPath $claudeUsageScript) {
    try {
        . $claudeUsageScript
    } catch {
        Write-Warning ("claude-usage.ps1 로드 실패: {0}" -f $_.Exception.Message)
    }
}

$RouteMap = [ordered]@{

    "/data/"    = (Resolve-Path (Join-Path $DataDir "cache")).Path

    "/"         = (Resolve-Path $WebDir).Path

}



$MimeTypes = @{

    ".html"  = "text/html; charset=utf-8"

    ".htm"   = "text/html; charset=utf-8"

    ".js"    = "text/javascript; charset=utf-8"

    ".css"   = "text/css; charset=utf-8"

    ".json"  = "application/json; charset=utf-8"

    ".jsonl" = "application/x-ndjson; charset=utf-8"

    ".csv"   = "text/csv; charset=utf-8"

    ".txt"   = "text/plain; charset=utf-8"

    ".md"    = "text/plain; charset=utf-8"

    ".ico"   = "image/x-icon"

    ".svg"   = "image/svg+xml"

    ".png"   = "image/png"

    ".jpg"   = "image/jpeg"

    ".jpeg"  = "image/jpeg"

    ".gif"   = "image/gif"

    ".webp"  = "image/webp"

    ".bmp"   = "image/bmp"

}



function Get-Utf8QueryParams([System.Uri]$uri) {

    $dict = @{}

    $q = $uri.Query

    if (-not [string]::IsNullOrWhiteSpace($q)) {

        $trimmed = $q.TrimStart('?')

        $pairs = $trimmed.Split('&')

        foreach ($p in $pairs) {

            if ($p) {

                $idx = $p.IndexOf('=')

                if ($idx -ge 0) {

                    $k = [System.Uri]::UnescapeDataString($p.Substring(0, $idx))

                    $v = [System.Uri]::UnescapeDataString($p.Substring($idx + 1))

                    $dict[$k] = $v

                } else {

                    $k = [System.Uri]::UnescapeDataString($p)

                    $dict[$k] = ""

                }

            }

        }

    }

    return $dict

}



function Get-ContentType($path) {
    $ext = [System.IO.Path]::GetExtension($path).ToLowerInvariant()
    if ($MimeTypes.ContainsKey($ext)) { return $MimeTypes[$ext] }
    return "application/octet-stream"
}

function Send-ViewerText($Response, [string]$Text, [int]$StatusCode = 200, [string]$Allow = "", [switch]$NoCache) {
    $Response.StatusCode = $StatusCode
    if ($Allow) { $Response.Headers.Add("Allow", $Allow) }
    if ($NoCache) { $Response.Headers.Add("Cache-Control", "no-store") }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $Response.ContentType = "text/plain; charset=utf-8"
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Send-ViewerJson($Response, [string]$Json, [int]$StatusCode = 200) {
    $Response.StatusCode = $StatusCode
    $Response.ContentType = "application/json; charset=utf-8"
    $Response.Headers.Add("Cache-Control", "no-store")
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Json)
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Test-ViewerMethodGuard($Request, $Response, [string]$AllowedMethod, [switch]$RequireCsrf) {
    if ($Request.HttpMethod -ne $AllowedMethod) {
        Send-ViewerText $Response "Method Not Allowed" 405 $AllowedMethod
        return $false
    }
    if ($RequireCsrf -and $Request.Headers["X-Samjil-Viewer"] -ne "1") {
        Send-ViewerText $Response "Forbidden" 403
        return $false
    }
    return $true
}

function Read-ViewerJsonBody($Request, [int]$MaxBytes = 262144) {
    $raw = ""
    try {
        $reader = New-Object System.IO.StreamReader($Request.InputStream, (New-Object System.Text.UTF8Encoding($false)))
        $raw = $reader.ReadToEnd()
    } catch { return $null }
    if ($raw.Length -le 0 -or $raw.Length -gt $MaxBytes) { return $null }
    try { return (ConvertFrom-Json -InputObject $raw) } catch { return $null }
}



function Resolve-SafePath([string]$urlPath) {

    $rootPrefix = "/"

    $root = $RouteMap["/"]

    foreach ($prefix in $RouteMap.Keys) {

        if ($prefix -ne "/" -and $urlPath.StartsWith($prefix)) {

            $rootPrefix = $prefix

            $root = $RouteMap[$prefix]

            break

        }

    }



    $relative = $urlPath.Substring($rootPrefix.Length).TrimStart('/')

    if ([string]::IsNullOrWhiteSpace($relative)) { $relative = "index.html" }

    $relative = [System.Uri]::UnescapeDataString($relative)



    $combined = Join-Path $root $relative

    $full = $null

    try { $full = [System.IO.Path]::GetFullPath($combined) } catch { return $null }



    $rootWithSep = $root.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar

    if ($full -ne $root -and -not $full.StartsWith($rootWithSep, [System.StringComparison]::OrdinalIgnoreCase)) {

        return $null

    }

    return $full

}



# delegate-agy 스크립트를 찾습니다. $RelPath 는 scripts 폴더 기준(예: "start-agy.ps1", "sub\ensure-agy-running.ps1").
# @cwd 값 목록을 중복(대소문자, 끝의 \ 또는 / 무시)·빈 값을 빼고 줄 순서대로 배열로 만든다.
# common.ps1 의 ConvertTo-CwdList 와 같은 규칙의 사본이다(뷰어는 common.ps1 을 불러오지 않는다). tests\delegate-agy\cwd-list.tests.ps1 이 둘이 같은지 확인한다.
function ConvertTo-CwdList($Value) {
    $out = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($v in @($Value)) {
        if ($null -eq $v) { continue }
        $s = ([string]$v).Trim()
        if (-not $s) { continue }
        $key = $s.TrimEnd([char]92, [char]47).ToLowerInvariant()
        if (-not $key) { $key = $s.ToLowerInvariant() }
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$out.Add($s)
    }
    return @($out.ToArray())
}

function Find-DelegateScript([string]$RelPath) {
    $cands = @()
    if ($env:AGY_DELEGATE_SCRIPTS) { $cands += (Join-Path $env:AGY_DELEGATE_SCRIPTS $RelPath) }
    # 이 뷰어와 같은 폴더 구조의 형제 폴더를 먼저 본다: 설치본 뷰어(~/.samjil/viewer) 옆에는 설치본 delegate-agy 가,
    # 저장소의 뷰어(runtime/viewer) 옆에는 저장소의 delegate-agy 가 있어서 두 경우 모두 버전이 맞는다.
    # (설치본을 먼저 보면, 저장소에서 뷰어를 돌릴 때 아직 설치 전인 옛 agy-progress.ps1 을 불러온다.)
    $cands += (Join-Path (Split-Path $PSScriptRoot -Parent) (Join-Path "delegate-agy\scripts" $RelPath))
    $cands += (Join-Path $env:USERPROFILE (Join-Path ".samjil\delegate-agy\scripts" $RelPath))
    $cands += (Join-Path $PSScriptRoot (Join-Path "runtime\delegate-agy\scripts" $RelPath))
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    return $null
}

# 진행 중인 agy 작업이 지금 무엇을 하는지 agy의 대화 기록(transcript_full.jsonl)에서 읽습니다.
# agy는 단계를 하나 끝낼 때마다 이 파일에 한 줄씩 덧붙이므로, 끝부분만 읽어도 현재 단계/최근 동작을 알 수 있습니다.
# 대화를 못 찾거나 모호하면 $null 을 돌려주고, 화면은 진행 상황 줄 없이 기존대로 표시합니다.
# 진행 중인 대화의 과정(도구 호출 목록)을 읽는다. 5초마다 불리는데 대화 기록이 수 MB 까지 커질 수 있어서, 대화마다
# "어디까지 읽었는지(Offset)"와 읽은 단계를 기억해 두고 새로 쌓인 부분만 이어 읽는다(Read-AgyProcessSteps 참고).
# 기억은 최근 8개 대화까지만 둔다.
$script:ProcessCache = @{}
$script:TokenCache = @{}
function Get-AgyProcessStepsCached([string]$ConversationId, $StartedAt = $null, [string]$ExplicitTranscript = "") {
    if (-not (Get-Command Read-AgyProcessSteps -ErrorAction SilentlyContinue)) { return @() }
    $tp = if ($ExplicitTranscript) { $ExplicitTranscript } else { Get-AgyTranscriptPath (Get-AgyHomeDir) $ConversationId }
    if (-not $tp) { return @() }
    $item = Get-Item -LiteralPath $tp -ErrorAction SilentlyContinue
    if (-not $item) { return @() }
    if ($null -eq $script:ProcessCache) { $script:ProcessCache = @{} }
    $startTs = ""
    $startedDt = $null
    if ($StartedAt) {
        try {
            if ($StartedAt -is [datetime]) { $startedDt = $StartedAt }
            elseif ($StartedAt -is [DateTimeOffset]) { $startedDt = $StartedAt.LocalDateTime }
            else { $startedDt = [datetime]::Parse([string]$StartedAt, [System.Globalization.CultureInfo]::InvariantCulture) }
            if ($startedDt -ne [datetime]::MinValue) { $startTs = $startedDt.ToString("yyyyMMddHHmmss") }
        } catch {}
    }
    $baseKey = if ($ExplicitTranscript) { "file:$ExplicitTranscript" } else { $ConversationId }
    $cacheKey = if ($startTs) { "$baseKey|$startTs" } else { $baseKey }
    $c = $script:ProcessCache[$cacheKey]
    if (-not $c -or $item.Length -lt $c.Offset) {
        # 처음 보는 대화이거나, 파일이 더 짧아졌으면(새로 만들어짐) 처음부터 읽는다
        $c = @{ Offset = [long]0; Steps = (New-Object System.Collections.ArrayList); Touched = (Get-Date) }
        $script:ProcessCache[$cacheKey] = $c
        if ($script:ProcessCache.Count -gt 8) {
            $oldest = $script:ProcessCache.GetEnumerator() | Sort-Object { $_.Value.Touched } | Select-Object -First 1
            if ($oldest) { $script:ProcessCache.Remove($oldest.Key) }
        }
    }
    $c.Touched = Get-Date
    $r = Read-AgyProcessSteps $tp $c.Offset 0 500 300 $startedDt
    foreach ($st in @($r.Steps)) { [void]$c.Steps.Add($st) }
    $c.Offset = [long]$r.Offset
    $allCount = $c.Steps.Count
    if ($allCount -le 1500) {
        return @($c.Steps.ToArray())
    }
    $front = @($c.Steps.GetRange(0, 300))
    $marker = [ordered]@{ skipped = ($allCount - 1500) }
    $back = @($c.Steps.GetRange($allCount - 1200, 1200))
    return (@($front) + @($marker) + @($back))
}

# ---- 과정 번역("한글로 번역"): 번역은 agy 호출이라 30초~1분 걸린다. 요청 처리 루프를 막지 않도록 숨김 창의 보조 스크립트
# (sub\process-translate.ps1)가 하고, 여기서는 시작시키고 상태만 읽는다. 결과는 <데이터 폴더>\process-ko\<대화 id>.json 에 캐시된다.
$script:TranslateStaleSeconds = 360   # 실행 표시 파일이 이만큼 오래되면 죽은 것으로 본다

function Get-ProcessTranslationPath([string]$ConversationId, [string]$Since = "") {
    if ($ConversationId -notmatch '^[A-Za-z0-9-]{1,80}$') { return $null }
    $suffix = ""
    if ($Since) {
        $clean = ($Since -replace '[^0-9]', '')
        if ($clean) { $suffix = "_" + $clean }
    }
    return (Join-Path $DataDir ("cache\process-ko\{0}{1}.json" -f $ConversationId, $suffix))
}

# 상태: running(번역 중) | done(끝남) | none(아직 안 함·새 단계가 생김) | error | unavailable(대화 기록이 없어 번역할 수 없음)
# 대화 id 가 올바르지 않으면 $null. items 는 번역해 둔 것(단계 순번 -> label/think/say)이라 상태와 상관없이 함께 준다.
function Get-ProcessTranslationState([string]$ConversationId, [string]$Since = "") {
    $cachePath = Get-ProcessTranslationPath $ConversationId $Since
    if (-not $cachePath) { return $null }
    if ($Since -and -not (Test-Path -LiteralPath $cachePath -PathType Leaf)) {
        $legacyPath = Get-ProcessTranslationPath $ConversationId ""
        if ($legacyPath -and (Test-Path -LiteralPath $legacyPath -PathType Leaf)) {
            $cachePath = $legacyPath
        }
    }
    $cache = @{ Status = ""; Message = ""; StepsCovered = 0; Items = @{}; Model = "" }
    if (Get-Command Read-TranslationCache -ErrorAction SilentlyContinue) { $cache = Read-TranslationCache $cachePath }

    $state = "none"; $message = ""
    $run = Get-Item -LiteralPath "$cachePath.running" -ErrorAction SilentlyContinue
    $transcript = $null
    if (Get-Command Get-AgyTranscriptPath -ErrorAction SilentlyContinue) { $transcript = Get-AgyTranscriptPath (Get-AgyHomeDir) $ConversationId }
    $hasTranscript = [bool]($transcript -and (Test-Path -LiteralPath $transcript -PathType Leaf))

    if ($run -and ((Get-Date) - $run.LastWriteTime).TotalSeconds -lt $script:TranslateStaleSeconds) {
        $state = "running"
    } elseif ($cache.Items.Count -gt 0 -and -not $hasTranscript) {
        $state = "done"      # 대화 기록은 정리됐지만 번역해 둔 것은 남아 있다
    } elseif (-not $hasTranscript) {
        $state = "unavailable"; $message = "Agy 대화 기록이 남아 있지 않아 번역할 수 없습니다"
    } elseif ($cache.Status -eq "unavailable") {
        $state = "none"      # 그때는 없었지만 지금은 있다: 다시 시도할 수 있게 둔다
    } elseif ($cache.Status -eq "done") {
        $sinceDt = $null
        if ($Since) {
            try { $sinceDt = [datetime]::Parse($Since, [System.Globalization.CultureInfo]::InvariantCulture) } catch {}
        }
        $stepList = @(Get-AgyProcessStepsCached $ConversationId $sinceDt)
        $state = if ($cache.StepsCovered -ge $stepList.Count) { "done" } else { "none" }
        # 번역 규칙이 바뀌어(예: 인용문 안의 한글은 한글로 세지 않는다) 예전에 건너뛴 칸이 새로 번역 대상이 되면 이어서 번역할 수 있게 한다
        if ($state -eq "done" -and (Get-Command Get-TranslationTodo -ErrorAction SilentlyContinue) -and @(Get-TranslationTodo $stepList $cache.Items).Count -gt 0) { $state = "none" }
    } elseif ($cache.Status -eq "error") {
        $state = "error"; $message = $cache.Message
    } elseif ($cache.Status -eq "partial") {
        $state = "error"; $message = "번역이 중간에 멈췄습니다. 다시 시도하면 이어서 합니다"
    }
    return [PSCustomObject]@{ id = $ConversationId; state = $state; message = $message; model = $cache.Model; items = $cache.Items }
}

# 번역을 시작한다(이미 하는 중이거나 끝났거나 할 수 없으면 시작하지 않고 상태만 돌려준다).
function Start-ProcessTranslation([string]$ConversationId, [string]$Since = "") {
    $st = Get-ProcessTranslationState $ConversationId $Since
    if (-not $st -or $st.state -in @("running", "done", "unavailable")) { return $st }
    $trScriptPath = Find-DelegateScript "sub\process-translate.ps1"
    if (-not $trScriptPath) {
        $st.state = "error"; $st.message = "번역 스크립트(process-translate.ps1)를 찾지 못했습니다. install.ps1 을 다시 실행해 주세요"
        return $st
    }
    $cachePath = Get-ProcessTranslationPath $ConversationId $Since
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $cachePath) | Out-Null
        # 보조 스크립트가 뜨기까지 1초쯤 걸려서, 그 사이 상태를 물으면 "안 함"으로 보이지 않게 표시 파일을 먼저 만든다
        [System.IO.File]::WriteAllText("$cachePath.running", '{"pid":0}', (New-Object System.Text.UTF8Encoding($false)))
        # 콘솔 창을 아예 만들지 않는 방식(CreateNoWindow)으로 띄운다. Start-Process -WindowStyle Hidden 은 창이 잠깐 깜빡일 수 있다.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "powershell.exe"
        $sinceArg = if ($Since) { " -Since `"$Since`"" } else { "" }
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$trScriptPath`" -ConversationId $ConversationId -OutFile `"$cachePath`"$sinceArg"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        [void][System.Diagnostics.Process]::Start($psi)
    } catch {
        Remove-Item -LiteralPath "$cachePath.running" -Force -ErrorAction SilentlyContinue
        $st.state = "error"; $st.message = "번역을 시작하지 못했습니다: " + $_.Exception.Message
        return $st
    }
    $st.state = "running"; $st.message = ""
    return $st
}

function Get-AgyProgress([string]$ConversationId, $StartedAt, [string]$TaskId = "", [string]$QuestionSnippet = "", [string]$Session = "", [string]$ExplicitTranscript = "") {
    try {
        $agyHome = if ($env:AGY_HOME) { $env:AGY_HOME } else { Join-Path $env:USERPROFILE ".gemini\antigravity-cli" }
        $hasExplicit = [bool]($ExplicitTranscript -and (Test-Path -LiteralPath $ExplicitTranscript -PathType Leaf))
        if ($hasExplicit) {
            if (-not $ConversationId) { $ConversationId = if ($TaskId) { "bridge-$TaskId" } else { "bridge-task" } }
            $tf = $ExplicitTranscript
        } else {
            if (-not $ConversationId) {
                if (-not $StartedAt) { return $null }
                $convDir = Join-Path $agyHome "conversations"
                if (-not (Test-Path -LiteralPath $convDir -PathType Container)) { return $null }
                $from = $StartedAt.AddSeconds(-5); $to = $StartedAt.AddSeconds(180)
                $cands = @(Get-ChildItem -LiteralPath $convDir -Filter '*.db' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.CreationTime -ge $from -and $_.CreationTime -le $to } |
                    Sort-Object CreationTime)
                if ($cands.Count -eq 0) { return $null }
                if ($cands.Count -eq 1) {
                    $ConversationId = $cands[0].BaseName
                } else {
                    $matchedId = ""
                    foreach ($c in $cands) {
                        $candCId = $c.BaseName
                        $candTf = Join-Path $agyHome ("brain\{0}\.system_generated\logs\transcript.jsonl" -f $candCId)
                        if (Test-Path -LiteralPath $candTf) {
                            try {
                                $firstLine = [System.IO.File]::ReadLines($candTf) | Select-Object -First 1
                                if ($firstLine) {
                                    if ($TaskId -and $firstLine -match [regex]::Escape($TaskId)) {
                                        $matchedId = $candCId
                                        break
                                    }
                                    if ($QuestionSnippet -and $firstLine.Contains($QuestionSnippet)) {
                                        $matchedId = $candCId
                                        break
                                    }
                                }
                            } catch {}
                        }
                    }
                    if ($matchedId) {
                        $ConversationId = $matchedId
                    } else {
                        $best = $cands | Sort-Object { [Math]::Abs(($_.CreationTime - $StartedAt).TotalSeconds) } | Select-Object -First 1
                        $ConversationId = $best.BaseName
                    }
                }
            }
            $tf = Join-Path $agyHome ("brain\{0}\.system_generated\logs\transcript_full.jsonl" -f $ConversationId)
        }
        $item = Get-Item -LiteralPath $tf -ErrorAction SilentlyContinue
        if (-not $item) { return $null }

        # 끝 256KB만 읽습니다(파일은 수 MB까지 커질 수 있음). 잘린 첫 줄은 버립니다.
        $tailBytes = 262144
        $fs = New-Object System.IO.FileStream($tf, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            $offset = [Math]::Max(0, $fs.Length - $tailBytes)
            [void]$fs.Seek($offset, [System.IO.SeekOrigin]::Begin)
            $buf = New-Object byte[] ($fs.Length - $offset)
            $read = $fs.Read($buf, 0, $buf.Length)
        } finally { $fs.Dispose() }
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        $lines = @($text -split "\r?\n" | Where-Object { $_ })
        if ($offset -gt 0 -and $lines.Count -gt 0) { $lines = @($lines | Select-Object -Skip 1) }

        $stepFilter = if ($Session) { $StartedAt } else { $null }
        $sinceDt = $null
        if ($stepFilter) {
            try {
                if ($stepFilter -is [datetime]) { $sinceDt = $stepFilter }
                elseif ($stepFilter -is [DateTimeOffset]) { $sinceDt = $stepFilter.LocalDateTime }
                else { $sinceDt = [datetime]::Parse([string]$stepFilter, [System.Globalization.CultureInfo]::InvariantCulture) }
            } catch {}
        }

        $step = $null; $action = ""; $thinking = ""; $say = ""; $tool = ""; $detail = ""; $cwd = ""; $background = $false; $found = $false
        $stepIndexesSince = New-Object System.Collections.Generic.HashSet[int]
        $latestStepIndex = $null
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $o = $null
            try { $o = $lines[$i] | ConvertFrom-Json } catch { continue }
            if ($null -eq $latestStepIndex -and $null -ne $o.step_index) { $latestStepIndex = [int]$o.step_index }
            if ($null -ne $o.step_index -and $sinceDt) {
                $lineDt = $null
                if ($o.created_at) {
                    try {
                        $parsed = [datetime]::Parse([string]$o.created_at, [System.Globalization.CultureInfo]::InvariantCulture,
                            [System.Globalization.DateTimeStyles]::RoundtripKind)
                        $lineDt = $parsed.ToLocalTime()
                    } catch {}
                }
                if ($lineDt -and $lineDt -ge $sinceDt) {
                    [void]$stepIndexesSince.Add([int]$o.step_index)
                }
            }
            if ($o.type -eq 'PLANNER_RESPONSE') {
                $calls = @($o.tool_calls)
                # 마지막 도구 호출은 가장 최근 응답에서 읽고, agy 의 생각은 그 응답에 없으면(생각은 응답 3개 중 1개꼴) 더 앞 응답까지 거슬러 찾는다
                if (-not $found -and $calls.Count -gt 0 -and $calls[-1].args) {
                    $a = $calls[-1].args
                    $action = [string]$a.toolAction
                    if (-not $action) { $action = [string]$a.toolSummary }
                    if (-not $action) { $action = [string]$calls[-1].name }
                    $tool = [string]$calls[-1].name
                    if (Get-Command Get-AgyToolDetail -ErrorAction SilentlyContinue) { $detail = Get-AgyToolDetail $calls[-1] }
                    if ($tool -eq 'run_command') {
                        $cwd = [string]$a.Cwd
                        $background = ([string]$a.IsDaemon -match '^(?i:true|1)$')
                    }
                }
                if (-not $found) {
                    $found = $true
                    if ($o.content -and $calls.Count -gt 0) { $say = (([string]$o.content) -replace '\s+', ' ').Trim() }
                }
                if ($o.thinking) { $thinking = (([string]$o.thinking) -replace '\s+', ' ').Trim(); break }
            }
        }
        $step = if ($sinceDt) { $stepIndexesSince.Count } else { $(if ($null -ne $latestStepIndex) { $latestStepIndex } else { 0 }) }
        if ($thinking.Length -gt 500) { $thinking = $thinking.Substring(0, 500) + "…" }
        if ($say.Length -gt 300) { $say = $say.Substring(0, 300) + "…" }
        $last = $item.LastWriteTime

        # 실시간 토큰 집계 (transcript.jsonl 우선, 없으면 transcript_full.jsonl — 오프셋 기반 증분 읽기)
        # 끝난 뒤 위임 기록과 같은 기준: 총 = 입력(캐시 밖) + 출력. 같은 턴의 줄은 덮어쓰고, 캐시 읽기는 따로 센다. 계산은 agy-progress.ps1 의 공용 함수.
        $tIn = [int64]0; $tOut = [int64]0; $tThink = [int64]0; $tCache = [int64]0; $tCtx = [int64]0; $tTurns = 0; $tModels = @()
        $targetTokenFile = if ($hasExplicit) {
            $ExplicitTranscript
        } else {
            $compactTf = Join-Path $agyHome ("brain\{0}\.system_generated\logs\transcript.jsonl" -f $ConversationId)
            if (Test-Path -LiteralPath $compactTf) { $compactTf } else { $tf }
        }
        $tokenCacheKey = if ($hasExplicit) { "file:$ExplicitTranscript" } else { $ConversationId }
        if ($targetTokenFile -and (Get-Command Update-AgyUsageState -ErrorAction SilentlyContinue)) {
            try {
                if ($null -eq $script:UsageCache) { $script:UsageCache = @{} }
                $us = $script:UsageCache[$tokenCacheKey]
                if (-not $us -or $us.Path -ne $targetTokenFile) {
                    $us = New-AgyUsageState $targetTokenFile
                    $script:UsageCache[$tokenCacheKey] = $us
                    if ($script:UsageCache.Count -gt 16) {
                        $oldestU = $script:UsageCache.GetEnumerator() | Sort-Object { $_.Value.Touched } | Select-Object -First 1
                        if ($oldestU) { $script:UsageCache.Remove($oldestU.Key) }
                    }
                }
                Update-AgyUsageState $us
                $sum = Get-AgyUsageSummary $us 0 $stepFilter
                $tIn = $sum.Input; $tOut = $sum.Output; $tThink = $sum.Thinking; $tCache = $sum.Cache; $tCtx = $sum.Context; $tTurns = $sum.Turns
                if ($sum.ByModel) {
                    $tModels = @($sum.ByModel | ForEach-Object {
                        [PSCustomObject]@{
                            model    = [string]$_.Model
                            total    = [int64]$_.Total
                            input    = [int64]$_.Input
                            cache    = [int64]$_.Cache
                            output   = [int64]$_.Output
                            thinking = [int64]$_.Thinking
                            steps    = [int]$_.Steps
                        }
                    })
                }
            } catch {}
        }

        # 멈춤 판정에 쓸 값. 워처(watch-agy.ps1)와 같은 기준(AGY_STALL_SECONDS, 기본 300초)을 화면에도 알려 줘서, 화면이 "멈춘 것으로 보임"을 같은 잣대로 말하게 한다.
        # 오래 걸리는 명령을 백그라운드로 돌려 두고 기다리는 동안은 새 단계가 없어도 멈춘 게 아니다 - 기록 전체를 훑는 일이라 멈춤 기준에 가까워졌을 때만 확인한다.
        $stallSec = 300
        $stallGraceSec = 300
        if (Get-Command Get-AgySecondsSetting -ErrorAction SilentlyContinue) {
            $stallSec = Get-AgySecondsSetting 'AGY_STALL_SECONDS' 300 30
            $stallGraceSec = Get-AgySecondsSetting 'AGY_STALL_GRACE_SECONDS' 300 30
        }
        $waitingBg = $false
        if (-not $hasExplicit -and (((Get-Date) - $last).TotalSeconds -ge ($stallSec - 60)) -and (Get-Command Get-AgyPendingBackgroundTasks -ErrorAction SilentlyContinue)) {
            try { $waitingBg = (@(Get-AgyPendingBackgroundTasks $agyHome $ConversationId).Count -gt 0) } catch {}
        }
        $stepList = @(Get-AgyProcessStepsCached $ConversationId $stepFilter $(if ($hasExplicit) { $ExplicitTranscript } else { "" }))

        return [PSCustomObject]@{
            conversation_id = $ConversationId
            step            = $step
            action          = $action
            tool            = $tool
            detail          = $detail
            cwd             = $cwd
            background      = $background
            step_count      = $stepList.Count
            stall_seconds   = $stallSec
            stall_grace_seconds = $stallGraceSec
            waiting_background = $waitingBg
            steps           = $stepList
            thinking        = $thinking
            say             = $say
            tokens          = [PSCustomObject]@{
                input    = $tIn
                output   = $tOut
                thinking = $tThink
                total    = ($tIn + $tOut)
                cache    = $tCache
                context  = $tCtx
                turns    = $tTurns
                models   = $tModels
            }
            last_activity   = $last.ToString("yyyy-MM-dd HH:mm:ss")
            last_activity_ms = [int64]([DateTimeOffset]$last).ToUnixTimeMilliseconds()
        }
    } catch {
        return $null
    }
}

# 위임 기록·세션 DB 접근 모듈(agy-db.ps1). 못 찾으면 위임 기록 API 가 503 을 돌려주고 대기 작업의 세션 모델·대화 id 만 빠진다.
$agyDbLib = Find-DelegateScript "sub\agy-db.ps1"
if ($agyDbLib) { . $agyDbLib } else { Write-Warning "agy-db.ps1 을 찾지 못했습니다. 위임 기록을 읽을 수 없습니다." }
# 워처와 같이 쓰는 도구 호출·과정 읽기 코드(agy-progress.ps1). 못 찾으면 진행 표시의 도구 설명과 과정 목록만 빠진다.
$agyProgressLib = Find-DelegateScript "sub\agy-progress.ps1"
if ($agyProgressLib) { . $agyProgressLib }
# 모델 단계 설정(agy-models.ps1)과 자동 선택 규칙(agy-autotier.ps1): 대기 중 작업의 @model(단계 이름)이나 자동 선택을 모델 이름으로 바꿔 보인다.
$agyAutoTierLib = Find-DelegateScript "sub\agy-autotier.ps1"
if ($agyAutoTierLib) { try { . $agyAutoTierLib } catch {} }
# 번역 캐시 읽기 함수(Read-TranslationCache)도 같이 쓴다. 인자 없이 불러서 함수만 정의된다.
$processTranslateLib = Find-DelegateScript "sub\process-translate.ps1"
if ($processTranslateLib) { . $processTranslateLib }
# 실측 통계 수집기(usage-stats.ps1): 인자 없이 불러 함수만 정의한다. 수집 자체는 /api/usage-stats 요청 때 창 없는 별도 프로세스로 돌린다.
$usageStatsLib = Find-DelegateScript "sub\usage-stats.ps1"
if ($usageStatsLib) { try { . $usageStatsLib } catch { $usageStatsLib = $null } }
$failureDoctorLib = Find-DelegateScript "sub\agy-failure-doctor.ps1"
if ($failureDoctorLib) { try { . $failureDoctorLib } catch { $failureDoctorLib = $null } }
# 위임별 Claude 토큰 집계 및 5시간/주간 한도 추정 헬퍼
$claudeTranscriptLib = Find-DelegateScript "sub\claude-transcript.ps1"
if ($claudeTranscriptLib) { try { . $claudeTranscriptLib } catch {} }
$agyQuotaLib = Find-DelegateScript "sub\agy-quota.ps1"
if ($agyQuotaLib) { try { . $agyQuotaLib } catch {} }
$usageHistoryLib = Find-DelegateScript "sub\usage-history.ps1"
if ($usageHistoryLib) { try { . $usageHistoryLib } catch {} }
$limitsEstimateLib = Join-Path $PSScriptRoot "limits-estimate.ps1"
if (Test-Path -LiteralPath $limitsEstimateLib) { try { . $limitsEstimateLib } catch {} }
$subChatLib = Join-Path $PSScriptRoot "sub-chat.ps1"
if (Test-Path -LiteralPath $subChatLib) { try { . $subChatLib } catch {} }
$accountQuotasLib = Find-DelegateScript "sub\agy-account-quotas.ps1"
if ($accountQuotasLib) { try { . $accountQuotasLib } catch {} }
# 업데이트 확인 헬퍼(update-check.ps1): 캐시만 읽어 새 버전 여부를 알린다(요청 경로에서 네트워크 호출 없음). 못 찾으면 조용히 건너뛴다.
$updateCheckLib = Find-DelegateScript "sub\update-check.ps1"
if ($updateCheckLib) { try { . $updateCheckLib } catch { $updateCheckLib = $null } }
$SamjilInstallRoot = if ($env:SAMJIL_INSTALL_ROOT) {
    $env:SAMJIL_INSTALL_ROOT
} elseif ($parentDir -and (Test-Path -LiteralPath (Join-Path $parentDir "VERSION") -PathType Leaf)) {
    $parentDir
} else {
    Join-Path $env:USERPROFILE ".samjil"
}

# 화면 데이터가 바뀌었는지 가늠하는 도장: 위임 기록(updated_seq · 개수)과 task_quota(행 수 · 최신 시각).
# 같은 도장이면 무거운 API(위임 기록 전체)를 다시 만들지 않고 메모리에 둔 응답을 그대로 준다(새 창 · 새로고침이 빨라진다).
# DB 파일 수정 시각은 워처가 수시로 쓰는 기록 때문에 계속 바뀌어 쓰지 않는다.
function Get-ViewerDataStamp([string]$DbPath, [string]$DataDir) {
    try {
        if (-not (Test-Path -LiteralPath $DbPath)) { return "" }
        $sdb = Open-AgyDb $DbPath
        try {
            foreach ($row in @($sdb.Query("SELECT (SELECT MAX(updated_seq) FROM tasks) AS a, (SELECT COUNT(*) FROM tasks) AS b, (SELECT COUNT(*) FROM task_quota) AS qn, (SELECT MAX(measured_at) FROM task_quota) AS qm", $null))) {
                $qm = if ($null -ne $row['qm']) { [string]$row['qm'] } else { "" }
                return ("{0}/{1}|{2}/{3}" -f $row['a'], $row['b'], $row['qn'], $qm)
            }
        } finally { $sdb.Dispose() }
        return ""
    } catch { return "" }
}

function Get-ViewerWarmupLogPath {
    $base = if ($RuntimeDir) { $RuntimeDir } elseif ($DataDir) { Join-Path (Split-Path $DataDir -Parent) "runtime" } else { "" }
    if (-not $base) { return "" }
    foreach ($cand in @(
        (Join-Path $base "logs\viewer.log"),
        (Join-Path $base "viewer.log")
    )) {
        if (Test-Path -LiteralPath $cand -PathType Leaf) { return $cand }
    }
    return (Join-Path $base "viewer-warmup.log")
}

function Write-ViewerWarmupLog([string]$Message) {
    if (-not $Message) { return }
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
        $logPath = Get-ViewerWarmupLogPath
        if ($logPath) {
            $dir = Split-Path $logPath -Parent
            if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
            }
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            # 공유 잠금($ViewerShared.SyncRoot)은 요청 처리도 쓰므로 파일 쓰기 동안 쥐지 않는다. 드물게 겹치면 잠깐 뒤 다시 쓴다.
            for ($try = 0; $try -lt 3; $try++) {
                try {
                    [System.IO.File]::AppendAllText($logPath, ($line + [Environment]::NewLine), $utf8NoBom)
                    break
                } catch [System.IO.IOException] {
                    Start-Sleep -Milliseconds 30
                }
            }
        }
    } catch {}
}

# 무거운 계산(한도 추정 · 위임 기록 전체 · 실측 통계)의 동시 실행을 1개로 제한하는 관문.
# 계산이 이미 진행 중이면 지난 캐시(stale)를 즉시 돌려주고, 캐시도 없을 때는 종류별 대기자 1명만 기다리게 하여
# 정적 파일(index.html · app.js)과 가벼운 API 가 남은 일꾼으로 바로 응답하게 한다.
function Invoke-ViewerHeavy([scriptblock]$TryCache, [scriptblock]$Compute, $Stale, [string]$Kind = "default") {
    if ($null -ne $TryCache) {
        $hit = & $TryCache
        if ($null -ne $hit) { return @{ Value = $hit; Kind = 'hit' } }
    }

    $testDelayMs = 0
    if ($env:SAMJIL_VIEWER_TEST -eq "1" -and $env:SAMJIL_TEST_HEAVY_DELAY_MS -match '^\d+$') {
        $testDelayMs = [Math]::Min(10000, [Math]::Max(0, [int]$env:SAMJIL_TEST_HEAVY_DELAY_MS))
    }

    if ($null -eq $ViewerShared -or $null -eq $ViewerShared['HeavyGate']) {
        if ($testDelayMs -gt 0) { Start-Sleep -Milliseconds $testDelayMs }
        $val = & $Compute
        return @{ Value = $val; Kind = 'fresh' }
    }

    $gate = $ViewerShared['HeavyGate']
    if ($gate.Wait(0)) {
        try {
            if ($null -ne $TryCache) {
                $hit2 = & $TryCache
                if ($null -ne $hit2) { return @{ Value = $hit2; Kind = 'hit' } }
            }
            if ($testDelayMs -gt 0) { Start-Sleep -Milliseconds $testDelayMs }
            $val = & $Compute
            return @{ Value = $val; Kind = 'fresh' }
        } finally {
            [void]$gate.Release()
        }
    }

    if ($null -ne $Stale) {
        return @{ Value = $Stale; Kind = 'stale' }
    }

    $waitKey = if ($Kind) { $Kind } else { "default" }
    $canWait = $false
    [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
    try {
        $waitMap = $ViewerShared['HeavyWaiters']
        if ($null -eq $waitMap -or -not ($waitMap -is [System.Collections.IDictionary])) {
            $waitMap = @{}
            $ViewerShared['HeavyWaiters'] = $waitMap
        }
        $curWaiters = if ($waitMap.Contains($waitKey)) { [int]$waitMap[$waitKey] } else { 0 }
        if ($curWaiters -lt 1) {
            $waitMap[$waitKey] = $curWaiters + 1
            $canWait = $true
        }
    } finally {
        [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
    }

    if (-not $canWait) {
        return @{ Value = $null; Kind = 'busy' }
    }

    $acquired = $false
    try {
        $acquired = $gate.Wait(120000)
    } finally {
        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
        try {
            $waitMap = $ViewerShared['HeavyWaiters']
            if ($null -ne $waitMap -and ($waitMap -is [System.Collections.IDictionary])) {
                $curWaiters = if ($waitMap.Contains($waitKey)) { [int]$waitMap[$waitKey] } else { 0 }
                $waitMap[$waitKey] = [Math]::Max(0, $curWaiters - 1)
            }
        } finally {
            [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
        }
    }

    if (-not $acquired) {
        return @{ Value = $null; Kind = 'busy' }
    }
    try {
        if ($null -ne $TryCache) {
            $hit3 = & $TryCache
            if ($null -ne $hit3) { return @{ Value = $hit3; Kind = 'hit' } }
        }
        if ($testDelayMs -gt 0) { Start-Sleep -Milliseconds $testDelayMs }
        $val = & $Compute
        return @{ Value = $val; Kind = 'fresh' }
    } finally {
        [void]$gate.Release()
    }
}

function Add-ViewerLimitsTail([string]$Json, [string]$LimitsJson) {
    if (-not $Json -or -not $LimitsJson) { return $Json }
    $trimmed = $Json.TrimEnd()
    if ($trimmed.EndsWith('}')) {
        return ($trimmed.Substring(0, $trimmed.Length - 1) + ',"limits":' + $LimitsJson + '}')
    }
    return $Json
}

function Set-UsageStatsCollectingTrue([string]$Json) {
    if (-not $Json) { return $Json }
    $needle = '"collecting":false'
    $idx = $Json.IndexOf($needle, [System.StringComparison]::Ordinal)
    if ($idx -ge 0) {
        return ($Json.Substring(0, $idx) + '"collecting":true' + $Json.Substring($idx + $needle.Length))
    }
    return $Json
}

# 한도 추정 스냅샷(Claude / Gemini)을 지금 계산해 LimitsCache 에 채운다(관문을 이미 잡은 상태에서 호출).
function Update-ViewerLimitsCacheNow([string]$TargetRuntime, [string]$DbPath, [string]$ProjectsDir, [string]$QuotaStamp = "") {
    if (-not (Get-Command Get-LimitsEstimateSnapshot -ErrorAction SilentlyContinue)) {
        return @{ Stamp = ""; Json = ""; QuotaStamp = "" }
    }
    if (-not $QuotaStamp -and (Get-Command Get-AgyTaskQuotaStamp -ErrorAction SilentlyContinue)) {
        $QuotaStamp = Get-AgyTaskQuotaStamp $DbPath
    }
    $now = [datetime]::UtcNow
    $obj = $null
    try {
        $obj = Get-LimitsEstimateSnapshot $TargetRuntime $DbPath $ProjectsDir $now
    } catch {
        Write-ViewerWarmupLog ("한도 추정 계산 실패: {0}" -f $_.Exception.Message)
        $obj = $null
    }

    $histStampAfter = if (Get-Command Get-UsageHistoryStamp -ErrorAction SilentlyContinue) { Get-UsageHistoryStamp $TargetRuntime } else { "" }
    $combinedStampAfter = "{0}|{1}" -f $QuotaStamp, $histStampAfter
    $json = if ($obj -and @($obj.Keys).Count -gt 0) { ConvertTo-Json -InputObject $obj -Depth 6 -Compress } else { "" }
    $entry = @{ ComputedAt = $now; QuotaStamp = $combinedStampAfter; Stamp = ("{0}|{1}" -f $json, $combinedStampAfter); Json = $json }
    if ($null -ne $ViewerShared) {
        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
        try { $ViewerShared['LimitsCache'] = $entry } finally { [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot) }
    }
    return $entry
}

# 한도 추정 스냅샷(Claude / Gemini)을 60초 간격으로 캐시해 돌려준다.
# agy 쪽은 task_quota 행 수·최신 measured_at 이 바뀌면 즉시 다시 계산한다.
function Get-ViewerLimitsCached([string]$TargetRuntime, [string]$DbPath, [string]$ProjectsDir) {
    $empty = @{ Stamp = ""; Json = ""; QuotaStamp = "" }
    if (-not (Get-Command Get-LimitsEstimateSnapshot -ErrorAction SilentlyContinue)) { return $empty }

    $quotaStamp = if (Get-Command Get-AgyTaskQuotaStamp -ErrorAction SilentlyContinue) { Get-AgyTaskQuotaStamp $DbPath } else { "" }
    $histStamp = if (Get-Command Get-UsageHistoryStamp -ErrorAction SilentlyContinue) { Get-UsageHistoryStamp $TargetRuntime } else { "" }
    $combinedStamp = "{0}|{1}" -f $quotaStamp, $histStamp

    $stale = $null
    if ($null -ne $ViewerShared) {
        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
        try {
            $stale = $ViewerShared['LimitsCache']
        } finally {
            [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
        }
    }

    $tryCache = {
        if ($null -ne $ViewerShared) {
            [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
            try {
                $cached = $ViewerShared['LimitsCache']
                if ($cached -and ([datetime]::UtcNow - $cached.ComputedAt).TotalSeconds -lt 60 -and $cached.QuotaStamp -eq $combinedStamp) {
                    return $cached
                }
            } finally {
                [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
            }
        }
        return $null
    }

    $compute = {
        return (Update-ViewerLimitsCacheNow $TargetRuntime $DbPath $ProjectsDir $quotaStamp)
    }

    $res = Invoke-ViewerHeavy $tryCache $compute $stale 'limits'
    if ($null -ne $res -and $null -ne $res.Value) { return $res.Value }
    if ($null -ne $res -and $res.Kind -eq 'busy') { return @{ Stamp = ""; Json = ""; QuotaStamp = ""; Busy = $true } }
    return $empty
}

# 위임 기록 전체 응답(since=0, -NoLimitsTail)을 지금 계산해 QaRecordsCache 에 채운다(관문을 이미 잡은 상태에서 호출).
function Update-ViewerQaRecordsCacheNow([string]$DbPath, [string]$DataDir, [string]$LimitsJson, [string]$ProjectsDir, [string]$QaStamp = "") {
    if (-not $QaStamp) { $QaStamp = Get-ViewerDataStamp $DbPath $DataDir }
    $built = $null
    $isFallback = $false
    try {
        $built = Get-ViewerQaRecordsJson $DbPath $DataDir 0 $LimitsJson $ProjectsDir -NoLimitsTail
    } catch {
        Write-ViewerWarmupLog ("위임 기록 생성 실패(폴백 시도): {0}" -f $_.Exception.Message)
        $isFallback = $true
        try {
            $built = Get-QaRecordsJson $DbPath 0
        } catch {
            Write-ViewerWarmupLog ("위임 기록 폴백도 실패: {0}" -f $_.Exception.Message)
            $built = $null
        }
    }
    if (-not $isFallback -and $QaStamp -and $null -ne $built -and $null -ne $ViewerShared) {
        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
        try { $ViewerShared['QaRecordsCache'] = @{ Stamp = $QaStamp; Json = $built } } finally { [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot) }
    }
    return $built
}

# 실측 통계 캐시 도장을 만든다(요청 처리와 미리 계산이 같은 규칙을 공유).
function Get-ViewerUsageStatsStamp([int]$Days, [int]$RowLimit, [string]$Client, [string]$TargetRuntime) {
    if (-not (Test-Path -LiteralPath $AgyDbPath)) { return "" }
    try {
        $usQuotaSt = if (Get-Command Get-AgyTaskQuotaStamp -ErrorAction SilentlyContinue) { Get-AgyTaskQuotaStamp $AgyDbPath } else { "" }
        $usHistSt = if (Get-Command Get-UsageHistoryStamp -ErrorAction SilentlyContinue) { Get-UsageHistoryStamp $TargetRuntime } else { "" }
        $usLimFile = if ($TargetRuntime) { Join-Path $TargetRuntime "claude-limits.json" } else { "" }
        $usLimSt = if ($usLimFile -and (Test-Path -LiteralPath $usLimFile -PathType Leaf)) {
            $fiLim = Get-Item -LiteralPath $usLimFile -ErrorAction SilentlyContinue
            if ($fiLim) { "{0}|{1}" -f [long]$fiLim.Length, [long]$fiLim.LastWriteTimeUtc.Ticks } else { "" }
        } else { "" }
        $usRunSt = "0|0"
        $usRunDir = if ($TargetRuntime) { Join-Path $TargetRuntime "running" } else { "" }
        if ($usRunDir -and (Test-Path -LiteralPath $usRunDir -PathType Container)) {
            $runFiles = @(Get-ChildItem -LiteralPath $usRunDir -File -ErrorAction SilentlyContinue)
            $maxRunTicks = 0L
            foreach ($rf in $runFiles) {
                $tk = [long]$rf.LastWriteTimeUtc.Ticks
                if ($tk -gt $maxRunTicks) { $maxRunTicks = $tk }
            }
            $usRunSt = "{0}|{1}" -f $runFiles.Count, $maxRunTicks
        }
        $usDb = Open-AgyDb $AgyDbPath
        try {
            return ("{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}" -f $Days, $RowLimit, $Client, (Get-AgyMeta $usDb 'usage_updated_at'), (Get-Date).ToString("yyyy-MM-dd HH"), $usQuotaSt, $usHistSt, $usLimSt, $usRunSt)
        } finally {
            $usDb.Dispose()
        }
    } catch {
        return ""
    }
}

# 뷰어 기동 직후 백그라운드 런스페이스에서 무거운 캐시(한도 추정 · 위임 기록 전체 · 실측 통계 기본값)를 미리 채운다.
function Invoke-ViewerWarmup {
    if ($null -eq $ViewerShared -or $null -eq $ViewerShared['HeavyGate']) { return }
    $gate = $ViewerShared['HeavyGate']
    $warmupDelayMs = 0
    if ($env:SAMJIL_VIEWER_TEST -eq "1" -and $env:SAMJIL_TEST_WARMUP_DELAY_MS -match '^\d+$') {
        $warmupDelayMs = [Math]::Min(30000, [Math]::Max(0, [int]$env:SAMJIL_TEST_WARMUP_DELAY_MS))
    }

    try {
        # 1) 한도 추정 + 위임 기록 전체 응답(since=0)을 관문 한 번으로 연달아 계산
        try {
            Write-ViewerWarmupLog "미리 계산: 기록 준비 시작"
            $sw1 = [System.Diagnostics.Stopwatch]::StartNew()
            $acquired1 = $false
            try {
                $gate.Wait()
                $acquired1 = $true
                if ($warmupDelayMs -gt 0) { Start-Sleep -Milliseconds $warmupDelayMs }
                $limEntry = Update-ViewerLimitsCacheNow $RuntimeDir $AgyDbPath $ClaudeProjectsDir
                $limJson = if ($limEntry -and $limEntry.Json) { [string]$limEntry.Json } else { "" }
                [void](Update-ViewerQaRecordsCacheNow $AgyDbPath $DataDir $limJson $ClaudeProjectsDir)
            } finally {
                if ($acquired1) {
                    try { [void]$gate.Release() } catch {}
                }
            }
            $sw1.Stop()
            Write-ViewerWarmupLog ("미리 계산: 기록 준비 끝({0:F1}초)" -f $sw1.Elapsed.TotalSeconds)
        } catch {
            Write-ViewerWarmupLog ("미리 계산: 기록 준비 실패 ({0})" -f $_.Exception.Message)
        }

        # 2) 실측 통계 기본값(days 7, rowLimit 200, client "") 계산 (수집기 미기동, collecting=false)
        if ($usageStatsLib -and (Get-Command Get-AgyUsageStatsJson -ErrorAction SilentlyContinue)) {
            try {
                Write-ViewerWarmupLog "미리 계산: 실측 통계 준비 시작"
                $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
                $acquired2 = $false
                try {
                    $gate.Wait()
                    $acquired2 = $true
                    $usRuntime = if ($RuntimeDir) { $RuntimeDir } else { Join-Path (Split-Path $DataDir -Parent) "runtime" }
                    $usStamp = Get-ViewerUsageStatsStamp 7 200 "" $usRuntime
                    $built = $null
                    try {
                        $built = Get-AgyUsageStatsJson $AgyDbPath 7 $false 200 $usRuntime ([string]$ClaudeProjectsDir) -Client ""
                    } catch {
                        Write-ViewerWarmupLog ("미리 계산: 실측 통계 계산 실패 ({0})" -f $_.Exception.Message)
                        $built = $null
                    }
                    $usCacheMap = $ViewerShared['UsageStatsCache']
                    if ($null -ne $built -and $null -ne $usCacheMap) {
                        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                        try {
                            if (-not $usCacheMap.ContainsKey("7|200|")) {
                                $usCacheMap["7|200|"] = @{ Stamp = $usStamp; Json = $built }
                            }
                        } finally {
                            [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                        }
                    }
                } finally {
                    if ($acquired2) {
                        try { [void]$gate.Release() } catch {}
                    }
                }
                $sw2.Stop()
                Write-ViewerWarmupLog ("미리 계산: 실측 통계 준비 끝({0:F1}초)" -f $sw2.Elapsed.TotalSeconds)
            } catch {
                Write-ViewerWarmupLog ("미리 계산: 실측 통계 준비 실패 ({0})" -f $_.Exception.Message)
            }
        }
    } finally {
        $ViewerShared['WarmupDone'] = $true
    }
}

function ConvertTo-TaskLimitsSnapshotJson([string]$LimitsJson) {
    if (-not $LimitsJson) { return "" }
    try {
        $obj = ConvertFrom-Json -InputObject $LimitsJson -ErrorAction Stop
        if ($null -eq $obj) { return "" }
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        $schema = [ordered]@{
            claude = @("five_hour", "seven_day")
        }
        $clean = [ordered]@{}
        foreach ($src in $schema.Keys) {
            if (-not $obj.PSObject.Properties[$src] -or $null -eq $obj.$src) { continue }
            $srcObj = $obj.$src
            $srcOut = [ordered]@{}
            foreach ($wk in $schema[$src]) {
                if (-not $srcObj.PSObject.Properties[$wk] -or $null -eq $srcObj.$wk) { continue }
                $e = $srcObj.$wk
                if ($null -eq $e.est -or ($e.est -is [bool]) -or ($e.est -is [string])) { continue }
                $estVal = 0L
                try { $estVal = [long]$e.est } catch { continue }
                if ($estVal -le 0) { continue }
                $wOut = [ordered]@{ est = $estVal }
                if ($e.PSObject.Properties['est_nocache'] -and $null -ne $e.est_nocache -and -not ($e.est_nocache -is [bool]) -and -not ($e.est_nocache -is [string])) {
                    try {
                        $enc = [long]$e.est_nocache
                        if ($enc -gt 0) { $wOut["est_nocache"] = $enc }
                    } catch {}
                }
                if ($e.PSObject.Properties['used_pct'] -and $null -ne $e.used_pct -and -not ($e.used_pct -is [bool]) -and -not ($e.used_pct -is [string])) {
                    try { $wOut["used_pct"] = [math]::Round([double]$e.used_pct, 1) } catch {}
                }
                if ($e.PSObject.Properties['stale'] -and $e.stale -eq $true) {
                    $wOut["stale"] = $true
                }
                if ($e.PSObject.Properties['estimated_at'] -and $e.estimated_at) {
                    $dt = [datetime]::MinValue
                    if ([datetime]::TryParse([string]$e.estimated_at, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dt)) {
                        $wOut["estimated_at"] = $dt.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                    }
                }
                $srcOut[$wk] = $wOut
            }
            if ($srcOut.Count -gt 0) { $clean[$src] = $srcOut }
        }
        if ($clean.Count -eq 0) { return "" }
        return (ConvertTo-Json -InputObject $clean -Depth 5 -Compress)
    } catch {
        return ""
    }
}

function Format-TaskLimitsAtJson([string]$SnapshotJson, [string]$CapturedAt, $GeminiEst = $null, $ClaudeSessions = $null, $GeminiSessions = $null) {
    $geminiJson = ""
    if ($GeminiEst -is [System.Collections.IDictionary]) {
        $gObj = [ordered]@{}
        foreach ($wk in @("five_hour", "weekly")) {
            if (-not $GeminiEst.Contains($wk)) { continue }
            $e = $GeminiEst.Item($wk)
            if (-not $e) { continue }
            $estVal = 0L
            try { $estVal = [long]$e.est } catch { continue }
            if ($estVal -le 0) { continue }
            $wOut = [ordered]@{ est = $estVal }
            if ($e.Contains("est_nocache") -and $null -ne $e.est_nocache) {
                try {
                    $enc = [long]$e.est_nocache
                    if ($enc -gt 0) { $wOut["est_nocache"] = $enc }
                } catch {}
            }
            if ($e.Contains("est_cost") -and $null -ne $e.est_cost) {
                try {
                    $ec = [long]$e.est_cost
                    if ($ec -gt 0) { $wOut["est_cost"] = $ec }
                } catch {}
            }
            if ($e.Contains("used_pct") -and $null -ne $e.used_pct) {
                try { $wOut["used_pct"] = [math]::Round([double]$e.used_pct, 1) } catch {}
            }
            if ($e.Contains("share_pct") -and $null -ne $e.share_pct) {
                try { $wOut["share_pct"] = [math]::Round([double]$e.share_pct, 2) } catch {}
            }
            if ($e.Contains("five_points") -and $null -ne $e.five_points) {
                try { $wOut["five_points"] = [int]$e.five_points } catch {}
            }
            if ($e.Contains("initial") -and $e.initial -eq $true) {
                $wOut["initial"] = $true
            }
            $isBackfill = ($e.Contains("backfill") -and $e.backfill -eq $true)
            $isStale = ($e.Contains("stale") -and $e.stale -eq $true) -or $isBackfill -or ($e.Contains("basis") -and ([string]$e.basis -in @("previous_window", "previous_task")))
            if ($isStale) {
                $wOut["stale"] = $true
                if ($isBackfill) { $wOut["backfill"] = $true }
                if ($e.Contains("estimated_at") -and $e.estimated_at) {
                    $wOut["estimated_at"] = [string]$e.estimated_at
                }
            }
            $gObj[$wk] = $wOut
        }
        if ($gObj.Count -gt 0) {
            if ($GeminiEst.Contains("sessions") -and $null -ne $GeminiEst.Item("sessions")) {
                $gObj["sessions"] = $GeminiEst.Item("sessions")
            } elseif ($null -ne $GeminiSessions) {
                $gObj["sessions"] = $GeminiSessions
            }
            if ($GeminiEst.Contains("measured") -and $null -ne $GeminiEst.Item("measured")) {
                $gObj["measured"] = $GeminiEst.Item("measured")
            }
            $geminiJson = ConvertTo-Json -InputObject $gObj -Depth 6 -Compress
        }
    }

    $base = ""
    if ($SnapshotJson) {
        $trimmed = $SnapshotJson.Trim()
        if ($trimmed.StartsWith("{") -and $trimmed.EndsWith("}") -and $trimmed -notmatch '^\{\s*\}$') {
            $base = $trimmed
            if ($null -ne $ClaudeSessions) {
                try {
                    $bObj = ConvertFrom-Json -InputObject $base -ErrorAction Stop
                    if ($null -ne $bObj -and $bObj.PSObject.Properties['claude'] -and $null -ne $bObj.claude) {
                        $outBase = [ordered]@{}
                        if ($CapturedAt) {
                            $outBase["captured_at"] = $CapturedAt
                        } elseif ($bObj.PSObject.Properties['captured_at'] -and $bObj.captured_at) {
                            $outBase["captured_at"] = [string]$bObj.captured_at
                        }
                        foreach ($p in $bObj.PSObject.Properties) {
                            if ($p.Name -eq 'captured_at') { continue }
                            if ($p.Name -eq 'claude') {
                                $cMap = [ordered]@{}
                                foreach ($cp in $p.Value.PSObject.Properties) {
                                    $cMap[$cp.Name] = $cp.Value
                                }
                                $cMap["sessions"] = $ClaudeSessions
                                $outBase["claude"] = $cMap
                            } else {
                                $outBase[$p.Name] = $p.Value
                            }
                        }
                        $base = ConvertTo-Json -InputObject $outBase -Depth 6 -Compress
                    }
                } catch {}
            }
            if ($CapturedAt -and $base.IndexOf('"captured_at"', [System.StringComparison]::Ordinal) -lt 0) {
                $base = ('{"captured_at":' + (ConvertTo-AgyJsonString $CapturedAt) + ',' + $base.Substring(1))
            }
        }
    }

    if ($base -and $geminiJson) {
        if ($base.IndexOf('"gemini"', [System.StringComparison]::Ordinal) -lt 0) {
            return ($base.Substring(0, $base.Length - 1) + ',"gemini":' + $geminiJson + '}')
        }
        return $base
    }
    if ($base) { return $base }
    if ($geminiJson) {
        $cap = $CapturedAt
        if (-not $cap -and ($GeminiEst -is [System.Collections.IDictionary]) -and $GeminiEst.Contains("measured_at")) {
            $cap = [string]$GeminiEst.Item("measured_at")
        }
        if ($cap) {
            return ('{"captured_at":' + (ConvertTo-AgyJsonString $cap) + ',"gemini":' + $geminiJson + '}')
        }
        return ('{"gemini":' + $geminiJson + '}')
    }
    return ""
}

function Get-TaskClaudeUsageCached($Db, $CacheMap, [string]$TaskId, $MetaObj, [string]$EndTimestamp, [string]$ProjectsDir, [datetime]$NowLocal = [datetime]::MinValue) {
    if (-not $MetaObj -or -not $MetaObj.PSObject.Properties['session'] -or -not $MetaObj.session) { return "" }
    if (-not (Get-Command Get-ClaudeDelegationUsage -ErrorAction SilentlyContinue)) { return "" }

    $cached = if ($CacheMap -and $CacheMap.ContainsKey($TaskId)) { $CacheMap.Item($TaskId) } else { $null }
    if ($cached) {
        $cJson = [string]$cached.json
        if ($cJson -match '"frozen"\s*:\s*true') {
            if ($cJson -match '"(?:main|sub)"\s*:') { return $cJson }
            return ""
        }
    }

    $nowVal = if ($NowLocal -eq [datetime]::MinValue) { [datetime]::Now } else { $NowLocal }
    $past30m = $false
    if ($EndTimestamp) {
        $dtEnd = [datetime]::MinValue
        if ([datetime]::TryParse($EndTimestamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$dtEnd)) {
            if (($nowVal - $dtEnd).TotalMinutes -ge 30.0) { $past30m = $true }
        }
    }

    if ($cached -and $past30m) {
        $cJson = [string]$cached.json
        $frozenJson = if ($cJson -and $cJson.Trim().StartsWith("{") -and $cJson.Trim().EndsWith("}")) {
            $t = $cJson.Trim()
            $t.Substring(0, $t.Length - 1) + ',"frozen":true}'
        } else {
            '{"frozen":true}'
        }
        $nowIso = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        if (Get-Command Set-ClaudeUsageCache -ErrorAction SilentlyContinue) {
            try { Set-ClaudeUsageCache $Db $TaskId $frozenJson ([string]$cached.src_mtime) $nowIso } catch {}
        }
        if ($CacheMap) {
            $CacheMap[$TaskId] = @{ json = $frozenJson; src_mtime = [string]$cached.src_mtime; computed_at = $nowIso }
        }
        if ($frozenJson -match '"(?:main|sub)"\s*:') { return $frozenJson }
        return ""
    }

    $sessId = [string]$MetaObj.session
    $agentId = if ($MetaObj.PSObject.Properties['agent_id'] -and $MetaObj.agent_id) { [string]$MetaObj.agent_id } else { "" }
    $mainPath = Resolve-ClaudeTranscriptPath -SessionId $sessId -ProjectsDir $ProjectsDir
    $subPath = if ($agentId -and $mainPath) { Get-ClaudeSubagentTranscriptPath -MainTranscriptPath $mainPath -AgentId $agentId } else { "" }

    $mainTicks = 0L
    if ($mainPath -and (Test-Path -LiteralPath $mainPath -PathType Leaf)) {
        try { $mainTicks = (Get-Item -LiteralPath $mainPath).LastWriteTimeUtc.Ticks } catch {}
    }
    $subTicks = 0L
    if ($subPath -and (Test-Path -LiteralPath $subPath -PathType Leaf)) {
        try { $subTicks = (Get-Item -LiteralPath $subPath).LastWriteTimeUtc.Ticks } catch {}
    }
    $srcMtime = "{0}|{1}" -f $mainTicks, $subTicks

    if ($cached -and $cached.src_mtime -eq $srcMtime) {
        $cJson = [string]$cached.json
        if ($cJson -match '"(?:main|sub)"\s*:') { return $cJson }
        return ""
    }

    if ($mainTicks -eq 0 -and $subTicks -eq 0) {
        if ($past30m) {
            $nowIso = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            if (Get-Command Set-ClaudeUsageCache -ErrorAction SilentlyContinue) {
                try { Set-ClaudeUsageCache $Db $TaskId '{"frozen":true}' $srcMtime $nowIso } catch {}
            }
            if ($CacheMap) {
                $CacheMap[$TaskId] = @{ json = '{"frozen":true}'; src_mtime = $srcMtime; computed_at = $nowIso }
            }
        }
        return ""
    }

    $u = Get-ClaudeDelegationUsage -MainTranscriptPath $mainPath -TaskId $TaskId -AgentId $agentId
    $shouldFreeze = [bool]($past30m -or ($null -ne $u -and $u.review_found -eq $true))
    $uJson = ""
    if ($null -ne $u) {
        $payload = [ordered]@{
            main = $u.main
            sub  = $u.sub
        }
        if ($shouldFreeze) { $payload["frozen"] = $true }
        $uJson = ConvertTo-Json -InputObject $payload -Depth 5 -Compress
    } elseif ($shouldFreeze) {
        $uJson = '{"frozen":true}'
    }

    $nowIso = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    if (Get-Command Set-ClaudeUsageCache -ErrorAction SilentlyContinue) {
        try {
            Set-ClaudeUsageCache $Db $TaskId $uJson $srcMtime $nowIso
        } catch {}
    }
    if ($CacheMap) {
        $CacheMap[$TaskId] = @{ json = $uJson; src_mtime = $srcMtime; computed_at = $nowIso }
    }
    if ($null -ne $u) { return $uJson }
    return ""
}

function Get-PendingClaudeUsageCached([string]$TaskId, $MetaObj, [string]$ProjectsDir) {
    if (-not $MetaObj -or -not $MetaObj.PSObject.Properties['session'] -or -not $MetaObj.session) { return $null }
    if (-not (Get-Command Get-ClaudeDelegationUsage -ErrorAction SilentlyContinue)) { return $null }

    $sessId = [string]$MetaObj.session
    $agentId = if ($MetaObj.PSObject.Properties['agent_id'] -and $MetaObj.agent_id) { [string]$MetaObj.agent_id } else { "" }
    $mainPath = Resolve-ClaudeTranscriptPath -SessionId $sessId -ProjectsDir $ProjectsDir
    $subPath = if ($agentId -and $mainPath) { Get-ClaudeSubagentTranscriptPath -MainTranscriptPath $mainPath -AgentId $agentId } else { "" }

    # 진행 중에는 대화 기록이 계속 자라 mtime 이 매번 바뀐다. 5초 갱신마다 전체를 다시 읽지 않도록 10초 동안은 이전 계산을 그대로 쓴다.
    $nowTicks = [datetime]::UtcNow.Ticks
    if ($null -ne $ViewerShared) {
        $pc0 = $ViewerShared['PendingClaudeUsageCache']
        if ($pc0) {
            [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
            try {
                if ($pc0.ContainsKey($TaskId) -and $pc0[$TaskId].ComputedTicks -and (($nowTicks - [int64]$pc0[$TaskId].ComputedTicks) -lt 100000000L)) {
                    return $pc0[$TaskId].Usage
                }
            } finally {
                [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
            }
        }
    }

    $mainTicks = 0L
    if ($mainPath -and (Test-Path -LiteralPath $mainPath -PathType Leaf)) {
        try { $mainTicks = (Get-Item -LiteralPath $mainPath).LastWriteTimeUtc.Ticks } catch {}
    }
    $subTicks = 0L
    if ($subPath -and (Test-Path -LiteralPath $subPath -PathType Leaf)) {
        try { $subTicks = (Get-Item -LiteralPath $subPath).LastWriteTimeUtc.Ticks } catch {}
    }
    if ($mainTicks -eq 0 -and $subTicks -eq 0) { return $null }
    $srcMtime = "{0}|{1}" -f $mainTicks, $subTicks

    if ($null -ne $ViewerShared) {
        $pCache = $ViewerShared['PendingClaudeUsageCache']
        if ($pCache) {
            [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
            try {
                if ($pCache.ContainsKey($TaskId) -and $pCache[$TaskId].SrcMtime -eq $srcMtime) {
                    $pCache[$TaskId].ComputedTicks = $nowTicks
                    return $pCache[$TaskId].Usage
                }
            } finally {
                [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
            }
        }
    }

    $u = Get-ClaudeDelegationUsage -MainTranscriptPath $mainPath -TaskId $TaskId -AgentId $agentId
    if ($null -ne $ViewerShared) {
        $pCache = $ViewerShared['PendingClaudeUsageCache']
        if ($pCache) {
            [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
            try {
                if ($pCache.Count -gt 32) { $pCache.Clear() }
                $pCache[$TaskId] = @{ SrcMtime = $srcMtime; Usage = $u; ComputedTicks = [datetime]::UtcNow.Ticks }
            } finally {
                [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
            }
        }
    }
    return $u
}

# 위임 기록 API 의 본문: Get-QaRecordsJson 이 만든 기록에 Claude 모델(claude-meta 파일), Claude 토큰(claude_usage), 대기 시간(wait_sec), 한도 추정치(limits)를 덧붙인다.
function Get-ViewerQaRecordsJson([string]$DbPath, [string]$DataDir = "", [long]$Since = 0, [string]$LimitsJson = "", [string]$ProjectsDir = "", [switch]$NoLimitsTail) {
    $limTail = if ($LimitsJson -and -not $NoLimitsTail) { ',"limits":' + $LimitsJson } else { '' }
    if (-not (Test-Path -LiteralPath $DbPath)) { return ('{{"records":[],"seq":{0},"total":0{1}}}' -f $Since, $limTail) }
    if (-not (Get-Command Open-AgyDb -ErrorAction SilentlyContinue)) {
        return (Get-QaRecordsJson $DbPath $Since)
    }

    $db = Open-AgyDb $DbPath
    try {
        $total = [int64]($db.Query("SELECT COUNT(*) AS n FROM tasks WHERE answer IS NOT NULL AND task_id NOT LIKE 'subchat_%'", $null))[0]['n']
        $rows = $db.Query("SELECT * FROM tasks WHERE answer IS NOT NULL AND task_id NOT LIKE 'subchat_%' AND updated_seq > ? ORDER BY updated_seq", [object[]]@($Since))
        if ($rows.Count -eq 0) {
            return ('{{"records":[],"seq":{0},"total":{1}{2}}}' -f $Since, $total, $limTail)
        }

        $targetRuntime = if ($RuntimeDir) { $RuntimeDir } elseif ($DataDir) { Join-Path (Split-Path $DataDir -Parent) "runtime" } elseif ($env:AGY_DELEGATE_RUNTIME) { $env:AGY_DELEGATE_RUNTIME } else { "" }
        $claudeUsageMap = if (Get-Command Get-ClaudeUsageCacheMap -ErrorAction SilentlyContinue) { (Get-ClaudeUsageCacheMap $db) } else { @{} }
        $taskLimitsMap = if (Get-Command Get-TaskLimitsMap -ErrorAction SilentlyContinue) { (Get-TaskLimitsMap $db) } else { @{} }
        $agyEstMap = if (Get-Command Get-AgyTaskEstimates -ErrorAction SilentlyContinue) { (Get-AgyTaskEstimates $DbPath $targetRuntime) } else { @{} }
        $snapshotJson = ConvertTo-TaskLimitsSnapshotJson $LimitsJson
        $nowCapIso = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        $effProjectsDir = if ($ProjectsDir) { $ProjectsDir } elseif ($ClaudeProjectsDir) { $ClaudeProjectsDir } else { "" }

        $fields = if ($script:QaRecordFields) { $script:QaRecordFields } else { @('timestamp', 'computer_name', 'task_id', 'source', 'model', 'attempts', 'tried_models', 'input_tokens', 'output_tokens', 'thinking_tokens', 'total_tokens', 'elapsed_sec', 'status', 'session', 'session_id', 'account', 'fallback_from', 'account_note', 'question', 'answer', 'process', 'cum_input_tokens', 'cum_output_tokens', 'cum_thinking_tokens', 'cum_total_tokens', 'usage_basis') }
        $seq = $Since
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('{"records":[')
        $first = $true
        foreach ($r in $rows) {
            if ([int64]$r['updated_seq'] -gt $seq) { $seq = [int64]$r['updated_seq'] }
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append('{')
            $firstField = $true
            foreach ($k in $fields) {
                $v = $r[$k]
                if ($null -eq $v -or $v -is [DBNull]) { continue }
                if (-not $firstField) { [void]$sb.Append(',') }
                $firstField = $false
                [void]$sb.Append('"').Append($k).Append('":')
                if ($k -eq 'process') { [void]$sb.Append([string]$v) } else { [void]$sb.Append((ConvertTo-AgyJsonString ([string]$v))) }
            }

            $tId = [string]$r['task_id']
            # 위임을 보낸 Claude 의 모델 · effort: submit-task.ps1 이 남긴 claude-meta 파일이 유일한 출처다
            if ($targetRuntime) {
                $metaFile = Join-Path $targetRuntime ("claude-meta\{0}.json" -f $tId)
                if (Test-Path -LiteralPath $metaFile -PathType Leaf) {
                    try {
                        $metaRaw = [System.IO.File]::ReadAllText($metaFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
                        if ($metaRaw) {
                            $metaObj = ConvertFrom-Json -InputObject $metaRaw
                            if ($null -ne $metaObj) {
                                if ($null -ne $metaObj.model -and [string]$metaObj.model) {
                                    if (-not $firstField) { [void]$sb.Append(',') }
                                    $firstField = $false
                                    [void]$sb.Append('"claude_model":').Append((ConvertTo-AgyJsonString ([string]$metaObj.model)))
                                }
                                if ($null -ne $metaObj.effort -and [string]$metaObj.effort) {
                                    if (-not $firstField) { [void]$sb.Append(',') }
                                    $firstField = $false
                                    [void]$sb.Append('"claude_effort":').Append((ConvertTo-AgyJsonString ([string]$metaObj.effort)))
                                }
                                foreach ($ak in @('agent_model', 'agent_effort', 'agent_type', 'agent_desc', 'src_model', 'src_effort', 'src_client', 'src_session')) {
                                    $prop = $metaObj.PSObject.Properties[$ak]
                                    if ($null -ne $prop -and $null -ne $prop.Value -and [string]$prop.Value) {
                                        if (-not $firstField) { [void]$sb.Append(',') }
                                        $firstField = $false
                                        [void]$sb.Append('"').Append($ak).Append('":').Append((ConvertTo-AgyJsonString ([string]$prop.Value)))
                                    }
                                }
                                $cwdProp = $metaObj.PSObject.Properties['cwd']
                                if ($null -ne $cwdProp -and $null -ne $cwdProp.Value) {
                                    if ($cwdProp.Value -is [System.Array]) {
                                        $cwdArr = @($cwdProp.Value | ForEach-Object { [string]$_ } | Where-Object { $_ })
                                        if ($cwdArr.Count -gt 0) {
                                            if (-not $firstField) { [void]$sb.Append(',') }
                                            $firstField = $false
                                            [void]$sb.Append('"src_cwd":').Append((ConvertTo-Json -InputObject @($cwdArr) -Compress))
                                        }
                                    } elseif ([string]$cwdProp.Value) {
                                        if (-not $firstField) { [void]$sb.Append(',') }
                                        $firstField = $false
                                        [void]$sb.Append('"src_cwd":').Append((ConvertTo-AgyJsonString ([string]$cwdProp.Value)))
                                    }
                                }
                                $cuJson = Get-TaskClaudeUsageCached $db $claudeUsageMap $tId $metaObj ([string]$r['timestamp']) $effProjectsDir
                                if ($cuJson) {
                                    if (-not $firstField) { [void]$sb.Append(',') }
                                    $firstField = $false
                                    [void]$sb.Append('"claude_usage":').Append($cuJson)
                                }
                            }
                        }
                    } catch {}
                }
            }

            # 완료된 위임별 한도 추정 스냅샷: Claude 는 task_limits 에서 1회 저장·재사용하고, agy(gemini) 는 task_quota 기반 결정적 추정치를 붙인다.
            if ($tId) {
                $tlRow = if ($taskLimitsMap.ContainsKey($tId)) { $taskLimitsMap.Item($tId) } else { $null }
                if ($null -eq $tlRow -and $snapshotJson -and (Get-Command Set-TaskLimitsSnapshot -ErrorAction SilentlyContinue)) {
                    try {
                        [void](Set-TaskLimitsSnapshot $db $tId $snapshotJson $nowCapIso)
                        $tlRow = @{ json = $snapshotJson; captured_at = $nowCapIso }
                        $taskLimitsMap[$tId] = $tlRow
                    } catch {}
                }
                $rowAcct = if ($r['account']) { ([string]$r['account']).Trim().ToLowerInvariant() } else { "primary" }
                $isPrimaryTask = ($rowAcct -eq "primary")
                $agyEst = if ($isPrimaryTask -and $agyEstMap -and $agyEstMap.ContainsKey($tId)) { $agyEstMap.Item($tId) } else { $null }
                $snapStr = if ($null -ne $tlRow -and $tlRow.json) { [string]$tlRow.json } else { "" }
                $capStr = if ($null -ne $tlRow -and $tlRow.captured_at) { [string]$tlRow.captured_at } else { "" }
                $claudeSess = $null
                $geminiSess = $null
                if ($targetRuntime -and (Get-Command Get-CachedSessionsRatio -ErrorAction SilentlyContinue)) {
                    $stylesUtc = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
                    if ($snapStr -and $capStr) {
                        $capDt = [datetime]::MinValue
                        if ([datetime]::TryParse($capStr, [System.Globalization.CultureInfo]::InvariantCulture, $stylesUtc, [ref]$capDt)) {
                            $claudeSess = (Get-CachedSessionsRatio -RuntimeDir $targetRuntime -Src "claude" -UntilUtc $capDt.ToUniversalTime())
                        }
                    }
                    if ($isPrimaryTask -and $null -ne $agyEst) {
                        if (($agyEst -is [System.Collections.IDictionary]) -and $agyEst.Contains("cost_units")) {
                            if ($agyEst.Contains("sessions")) { $geminiSess = $agyEst.Item("sessions") }
                        } else {
                            $gemAtStr = if (($agyEst -is [System.Collections.IDictionary]) -and $agyEst.Contains("measured_at") -and $agyEst.Item("measured_at")) { [string]$agyEst.Item("measured_at") } else { $capStr }
                            if ($gemAtStr) {
                                $gemDt = [datetime]::MinValue
                                if ([datetime]::TryParse($gemAtStr, [System.Globalization.CultureInfo]::InvariantCulture, $stylesUtc, [ref]$gemDt)) {
                                    $geminiSess = (Get-CachedSessionsRatio -RuntimeDir $targetRuntime -Src "agy" -UntilUtc $gemDt.ToUniversalTime())
                                }
                            }
                        }
                    }
                }
                $latJson = Format-TaskLimitsAtJson $snapStr $capStr $agyEst $claudeSess $geminiSess
                if ($latJson) {
                    if (-not $firstField) { [void]$sb.Append(',') }
                    $firstField = $false
                    [void]$sb.Append('"limits_at":').Append($latJson)
                }
            }

            # 끝난 위임이 큐에서 기다린 시간(초). 기록에는 저장돼 있지 않아서 작업 ID(claude_<접수 시각 epoch>_N)의 접수 시각을 쓴다:
            #   대기 = (끝난 시각 − 실행 시간) − 접수 시각. 오차는 수 초(agy 가 알리는 실행 시간이 시작·끝을 정확히 재지 않아서)이고,
            #   ID 에 접수 시각이 없거나(핸드오프 등) 값이 말이 안 되면(음수·7일 초과) 필드를 내지 않는다.
            $waitCalcInt = 0
            if ($tId -match '^claude_(\d{9,11})_\d+' -and $r['elapsed_sec'] -ne $null -and $r['elapsed_sec'] -ne [DBNull]::Value) {
                try {
                    $createdEpoch = [double]$Matches[1]
                    $endEpoch = [double]([DateTimeOffset][datetime]::Parse([string]$r['timestamp'], [System.Globalization.CultureInfo]::InvariantCulture)).ToUnixTimeSeconds()
                    $waitCalc = $endEpoch - [double]$r['elapsed_sec'] - $createdEpoch
                    if ($waitCalc -ge 0 -and $waitCalc -lt 604800) {
                        $waitCalcInt = [int][Math]::Round($waitCalc)
                        [void]$sb.Append(',"wait_sec":').Append($waitCalcInt)
                    }
                } catch {}
            }
            $rowStatusUpper = if ($r['status']) { ([string]$r['status']).Trim().ToUpperInvariant() } else { '' }
            if ($rowStatusUpper -in @('ERROR', 'CANCELLED', 'BLOCKED') -and (Get-Command Get-AgyFailureCategory -ErrorAction SilentlyContinue)) {
                try {
                    $diagRec = @{
                        status       = $rowStatusUpper
                        answer       = if ($r['answer']) { [string]$r['answer'] } else { '' }
                        question     = if ($r['question']) { [string]$r['question'] } else { '' }
                        account_note = if ($r['account_note']) { [string]$r['account_note'] } else { '' }
                        elapsed_sec  = $r['elapsed_sec']
                        wait_sec     = $waitCalcInt
                    }
                    $diag = Get-AgyFailureCategory $diagRec
                    if ($null -ne $diag) {
                        $diagObj = [ordered]@{
                            category       = $diag.category
                            label          = $diag.label
                            root_cause     = $diag.root_cause
                            recommendation = $diag.recommendation
                        }
                        [void]$sb.Append(',"diagnosis":').Append((ConvertTo-Json -InputObject $diagObj -Compress))
                    }
                } catch {}
            }

            [void]$sb.Append('}')
        }
        [void]$sb.Append('],"seq":').Append($seq).Append(',"total":').Append($total).Append($limTail).Append('}')
        return $sb.ToString()
    } finally {
        $db.Dispose()
    }
}


# HTTP 리스너 기동 (충돌 시 기존 뷰어 자동 정리 및 대체 포트 탐색)
function Get-ViewerTestDoubleEnv([string]$Name, [double]$DefaultValue) {
    $raw = [Environment]::GetEnvironmentVariable($Name)
    if ($raw -match '^\d+(\.\d+)?$') {
        $parsed = [double]$raw
        if ($parsed -gt 0) { return $parsed }
    }
    return $DefaultValue
}

if (-not $WorkerMode -and -not $WarmupMode) {
    $ViewerShared = [hashtable]::Synchronized(@{})
    $ViewerShared['HeavyGate'] = New-Object System.Threading.SemaphoreSlim(1, 1)
    $ViewerShared['HeavyWaiters'] = [hashtable]::Synchronized(@{})
    $ViewerShared['WarmupDone'] = $false
    $ViewerShared['QaRecordsCache'] = $null
    $ViewerShared['UsageStatsCache'] = [hashtable]::Synchronized(@{})
    $ViewerShared['ClaudeLimitsEstimatesCache'] = [hashtable]::Synchronized(@{})
    $ViewerShared['AgyTaskEstimatesCache'] = [hashtable]::Synchronized(@{})
    $script:ClaudeLimitsEstimatesCache = $ViewerShared['ClaudeLimitsEstimatesCache']
    $script:AgyTaskEstimatesCache = $ViewerShared['AgyTaskEstimatesCache']
    $ViewerShared['lastClaudeScanLaunchAt'] = $null
    $ViewerShared['lastClaudeScanProc'] = $null
    $ViewerShared['LimitsCache'] = $null
    $ViewerShared['AccountQuotaState'] = [hashtable]::Synchronized(@{})
    $ViewerShared['QuotaRefreshAt'] = $null
    $ViewerShared['TestTreeLaunchSec'] = Get-ViewerTestDoubleEnv 'SAMJIL_TEST_TREE_LAUNCH_SEC' 5.0
    $ViewerShared['TestRefreshGapSec'] = Get-ViewerTestDoubleEnv 'SAMJIL_TEST_REFRESH_GAP_SEC' 5.0
    $ViewerShared['PendingClaudeUsageCache'] = @{}
    $ViewerShared['LastFailureDiagUpdateAt'] = $null

    if (Get-Command Initialize-UsageHistorySeed -ErrorAction SilentlyContinue) {
        try { Initialize-UsageHistorySeed -RuntimeDir $RuntimeDir -DbPath $AgyDbPath } catch {}
    }

    $listener = $null
    $prefix = $null
    $started = $false
    $maxAttempts = 10

    # 호출자 프로세스 보호를 위해 PPID 조회
    $ppid = 0
    try {
        $ppid = (Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -ErrorAction SilentlyContinue).ParentProcessId
    } catch {}

    $requestedPort = $Port
    for ($attempt = 0; $attempt -lt $maxAttempts; $attempt++) {
        $currentPort = $Port + $attempt
        $currentPrefix = "http://127.0.0.1:$currentPort/"
        $candidateListener = New-Object System.Net.HttpListener
        $candidateListener.Prefixes.Add($currentPrefix)

        try {
            $candidateListener.Start()
            $listener = $candidateListener
            $prefix = $currentPrefix
            $Port = $currentPort
            $started = $true
            break
        } catch {
            $candidateListener.Close()

            # 첫 번째 시도(기본 포트)에서 충돌 발생 시, 기존 좀비 뷰어 프로세스 정리 후 1회 재시도
            if ($attempt -eq 0) {
                try {
                    $oldViewers = @(Get-CimInstance Win32_Process -Filter "Name like '%powershell%'" -ErrorAction SilentlyContinue | Where-Object {
                        $_.ProcessId -ne $PID -and $_.ProcessId -ne $ppid -and $_.CommandLine -match "serve-viewer\.ps1"
                    })
                    if ($oldViewers.Count -gt 0) {
                        Write-Host "[*] 기존에 실행 중이던 이전 뷰어 세션을 정리하고 포트를 재확보합니다..." -ForegroundColor Yellow
                        foreach ($ov in $oldViewers) {
                            Stop-Process -Id $ov.ProcessId -Force -ErrorAction SilentlyContinue
                        }
                        Start-Sleep -Milliseconds 600

                        # 동일 포트로 재시도
                        $retryListener = New-Object System.Net.HttpListener
                        $retryListener.Prefixes.Add($currentPrefix)
                        try {
                            $retryListener.Start()
                            $listener = $retryListener
                            $prefix = $currentPrefix
                            $started = $true
                            break
                        } catch {
                            $retryListener.Close()
                        }
                    }
                } catch {}
            }
        }
    }

    if (-not $started) {
        Write-Error "HTTP 리스너 시작 실패: 포트 $Port ~ $($Port + $maxAttempts - 1) 번이 모두 사용 중이거나 권한이 없습니다."
        exit 1
    }

    $workerCount = 3
    if ($env:SAMJIL_VIEWER_WORKERS -match '^\d+$') {
        $workerCount = [int]$env:SAMJIL_VIEWER_WORKERS
        if ($workerCount -lt 0) { $workerCount = 0 }
    }

    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  samjil 에이전트 통합 대시보드 (Unified Dashboard)" -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  웹 대시보드     : $prefix" -ForegroundColor Green
    Write-Host ("  동시 처리       : 일꾼 {0}개 (SAMJIL_VIEWER_WORKERS 로 바꿈)" -f $workerCount) -ForegroundColor Green
    Write-Host "  위임 기록(/data): $DataDir" -ForegroundColor White

    # --- agy agent (워처) 자동 연동 ---
    $watcherHealth = $null
    if (-not $NoAgent) {
        # 하트비트만 보지 않고 PID 잠금 파일로 판단합니다(watcher-health.ps1). 명령줄에 watch-agy.ps1 이
        # 남아 있는 빈 -NoExit 창을 "실행 중"으로 오판하지 않습니다.
        $watcherRunning = [bool](Test-WatcherAlive -RuntimeDir $WatcherRuntimeDir).Alive

        $startScript  = Find-DelegateScript "start-agy.ps1"
        $ensureScript = Find-DelegateScript "sub\ensure-agy-running.ps1"

        if ($watcherRunning) {
            Write-Host "  Agy Agent (워처): 이미 실행 중 (정상)" -ForegroundColor Green
        } elseif ($startScript) {
            Write-Host "  Agy Agent (워처): 미실행 감지 -> 창 없이 자동 기동..." -ForegroundColor Yellow
            try {
                # -Hidden: 콘솔 창 없이 백그라운드로. (옵션 없이 부르면 -NoExit 콘솔 창이 뜬다. 숨김 뷰어가 이 창을 띄우면 닫을 수도 끌 수도 없다)
                & $startScript -Hidden -RuntimeDir $WatcherRuntimeDir | Out-Null
                Write-Host "  Agy Agent (워처): 기동 완료" -ForegroundColor Green
            } catch {
                Write-Host "  Agy Agent (워처): 자동 기동 실패 ($($_.Exception.Message))" -ForegroundColor Red
            }
        } else {
            Write-Host "  Agy Agent (워처): start-agy.ps1 스크립트를 찾을 수 없음" -ForegroundColor Gray
        }

        if ($ensureScript) {
            $watcherHealth = New-WatcherHealthState -RuntimeDir $WatcherRuntimeDir -EnsureScript $ensureScript -IntervalSeconds $WatcherCheckSeconds
            if ($WatcherCheckSeconds -gt 0) {
                Write-Host "  워처 자동 점검  : ${WatcherCheckSeconds}초마다 (꺼져 있으면 창 없이 다시 켬, stop-agy 로 끈 상태는 존중)" -ForegroundColor Green
            } else {
                Write-Host "  워처 자동 점검  : 끔 (화면의 켜기 버튼만 사용)" -ForegroundColor Gray
            }
        } else {
            Write-Host "  워처 자동 점검  : ensure-agy-running.ps1 을 찾을 수 없어 끔 (켜기 버튼도 쓸 수 없음)" -ForegroundColor Gray
        }
    }

    Write-Host "  종료 방법       : 이 창에서 Ctrl+C" -ForegroundColor Gray
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ""

    if (-not $NoBrowser) {
        try { Start-Process $prefix } catch {}
    }

    # 워처 상태(자동 점검 · 켜기 버튼)는 부모가 만든 것 하나를 일꾼도 같이 쓴다(/api/status · /api/watcher/start 가 어느 일꾼에 가도 같게)
    $ViewerShared['WatcherHealth'] = $watcherHealth
    $workers = @()
    $viewerScriptPath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
    if (-not $viewerScriptPath) { $viewerScriptPath = Join-Path $PSScriptRoot "serve-viewer.ps1" }
    if ($workerCount -gt 0) {
        for ($wIdx = 0; $wIdx -lt $workerCount; $wIdx++) {
            $rs = [runspacefactory]::CreateRunspace()
            $rs.Open()
            $rs.SessionStateProxy.SetVariable('ViewerSharedListener', $listener)
            $rs.SessionStateProxy.SetVariable('ViewerShared', $ViewerShared)

            $ps = [powershell]::Create()
            $ps.Runspace = $rs
            [void]$ps.AddCommand($viewerScriptPath)
            [void]$ps.AddParameter('WorkerMode')
            [void]$ps.AddParameter('NoBrowser')
            [void]$ps.AddParameter('NoAgent')
            if ($HandoffDir) { [void]$ps.AddParameter('HandoffDir', $HandoffDir) }
            if ($DataDir) { [void]$ps.AddParameter('DataDir', $DataDir) }
            if ($RuntimeDir) { [void]$ps.AddParameter('RuntimeDir', $RuntimeDir) }
            if ($WebDir) { [void]$ps.AddParameter('WebDir', $WebDir) }
            if ($ClaudeProjectsDir) { [void]$ps.AddParameter('ClaudeProjectsDir', $ClaudeProjectsDir) }
            if ($AgyAppDir) { [void]$ps.AddParameter('AgyAppDir', $AgyAppDir) }
            if ($Port) { [void]$ps.AddParameter('Port', $Port) }

            $asyncResult = $ps.BeginInvoke()
            $workers += [pscustomobject]@{ Runspace = $rs; PowerShell = $ps; AsyncResult = $asyncResult }
        }
    }

    # 미리 계산 런스페이스: 요청을 받지 않고(GetContext 미진입) 백그라운드에서 캐시만 채운 뒤 끝난다.
    if ($env:SAMJIL_VIEWER_WARMUP -ne '0') {
        $wRs = [runspacefactory]::CreateRunspace()
        $wRs.Open()
        $wRs.SessionStateProxy.SetVariable('ViewerSharedListener', $listener)
        $wRs.SessionStateProxy.SetVariable('ViewerShared', $ViewerShared)

        $wPs = [powershell]::Create()
        $wPs.Runspace = $wRs
        [void]$wPs.AddCommand($viewerScriptPath)
        [void]$wPs.AddParameter('WarmupMode')
        [void]$wPs.AddParameter('NoBrowser')
        [void]$wPs.AddParameter('NoAgent')
        if ($HandoffDir) { [void]$wPs.AddParameter('HandoffDir', $HandoffDir) }
        if ($DataDir) { [void]$wPs.AddParameter('DataDir', $DataDir) }
        if ($RuntimeDir) { [void]$wPs.AddParameter('RuntimeDir', $RuntimeDir) }
        if ($WebDir) { [void]$wPs.AddParameter('WebDir', $WebDir) }
        if ($ClaudeProjectsDir) { [void]$wPs.AddParameter('ClaudeProjectsDir', $ClaudeProjectsDir) }
        if ($AgyAppDir) { [void]$wPs.AddParameter('AgyAppDir', $AgyAppDir) }
        if ($Port) { [void]$wPs.AddParameter('Port', $Port) }

        $wAsync = $wPs.BeginInvoke()
        $workers += [pscustomobject]@{ Runspace = $wRs; PowerShell = $wPs; AsyncResult = $wAsync; IsWarmup = $true }
    }
} else {
    $listener = $ViewerSharedListener
    $watcherHealth = $ViewerShared['WatcherHealth']
    $script:ClaudeLimitsEstimatesCache = $ViewerShared['ClaudeLimitsEstimatesCache']
    $script:AgyTaskEstimatesCache = $ViewerShared['AgyTaskEstimatesCache']
    $prefix = "http://127.0.0.1:$Port/"
    $workers = @()
}

$ViewerHandleRequest = {

    $request = $context.Request

        $response = $context.Response



        try {

            $rawPath = $request.Url.AbsolutePath

            $urlPath = [System.Uri]::UnescapeDataString($rawPath)



            if ($urlPath -eq "/api/qa/records" -or $urlPath -eq "/api/qa-records") {

                # 위임 완료 기록. 화면은 처음에 since=0 으로 전부 받고, 이후엔 마지막으로 받은 seq 이후만 받는다.
                $params = Get-Utf8QueryParams $request.Url
                $qaSince = [long]0
                if ($params["since"]) { [void][long]::TryParse([string]$params["since"], [ref]$qaSince) }
                $limInfo = if (Get-Command Get-ViewerLimitsCached -ErrorAction SilentlyContinue) { Get-ViewerLimitsCached $RuntimeDir $AgyDbPath $ClaudeProjectsDir } else { @{ Stamp = ""; Json = "" } }
                $qaJson = $null
                $qaBusy = $false
                if ($qaSince -eq 0) {
                    # 처음 전부 받는 요청(since=0)은 tasks 도장만으로 캐시하고, 한도 JSON 은 응답 직전에 덧붙인다.
                    $qaStamp = Get-ViewerDataStamp $AgyDbPath $DataDir
                    $qaStale = $null
                    if ($null -ne $ViewerShared) {
                        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                        try {
                            if ($ViewerShared['QaRecordsCache'] -and $null -ne $ViewerShared['QaRecordsCache'].Json) {
                                $qaStale = [string]$ViewerShared['QaRecordsCache'].Json
                            }
                        } finally {
                            [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                        }
                    }
                    $qaTryCache = {
                        if ($qaStamp -and $null -ne $ViewerShared) {
                            [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                            try {
                                $c = $ViewerShared['QaRecordsCache']
                                if ($c -and $c.Stamp -eq $qaStamp -and $null -ne $c.Json) {
                                    return [string]$c.Json
                                }
                            } finally {
                                [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                            }
                        }
                        return $null
                    }
                    $qaCompute = {
                        return (Update-ViewerQaRecordsCacheNow $AgyDbPath $DataDir $limInfo.Json $ClaudeProjectsDir $qaStamp)
                    }
                    if ($limInfo -and $limInfo['Busy'] -and $null -eq $qaStale -and $null -eq (& $qaTryCache)) {
                        $qaHeavy = @{ Value = $null; Kind = 'busy' }
                    } else {
                        $qaHeavy = Invoke-ViewerHeavy $qaTryCache $qaCompute $qaStale 'qa'
                    }
                    if ($qaHeavy.Kind -eq 'busy') {
                        $qaBusy = $true
                    } else {
                        if ($qaHeavy.Kind -eq 'hit' -or $qaHeavy.Kind -eq 'stale') {
                            $response.Headers.Add("X-Samjil-Cache", $qaHeavy.Kind)
                        }
                        $qaJson = $qaHeavy.Value
                        if ($null -ne $qaJson -and $limInfo.Json) {
                            $qaJson = Add-ViewerLimitsTail $qaJson $limInfo.Json
                        }
                    }
                } else {
                    try { $qaJson = Get-ViewerQaRecordsJson $AgyDbPath $DataDir $qaSince $limInfo.Json $ClaudeProjectsDir } catch { try { $qaJson = Get-QaRecordsJson $AgyDbPath $qaSince } catch { $qaJson = $null } }
                }
                if ($qaBusy) {
                    $response.StatusCode = 503
                    $response.Headers.Add("Retry-After", "2")
                    $response.Headers.Add("X-Samjil-Busy", "1")
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("다른 계산이 끝나면 다시 시도합니다")
                    $response.ContentType = "text/plain; charset=utf-8"
                } elseif ($null -eq $qaJson) {
                    $response.StatusCode = 500
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("위임 기록 DB 를 읽지 못했습니다.")
                    $response.ContentType = "text/plain; charset=utf-8"
                } else {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($qaJson)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.Headers.Add("Cache-Control", "no-store")
                }
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            } elseif ($urlPath -eq "/api/qa/diagnostics") {

                $params = Get-Utf8QueryParams $request.Url
                $diagDays = 14
                if ($params["days"]) {
                    $parsedDays = 0
                    if ([int]::TryParse([string]$params["days"], [ref]$parsedDays)) {
                        $diagDays = [Math]::Min(365, [Math]::Max(1, $parsedDays))
                    }
                }
                $diagLimit = 200
                if ($params["limit"]) {
                    $parsedLimit = 0
                    if ([int]::TryParse([string]$params["limit"], [ref]$parsedLimit)) {
                        $diagLimit = [Math]::Min(1000, [Math]::Max(1, $parsedLimit))
                    }
                }
                if ((Test-Path -LiteralPath $AgyDbPath -PathType Leaf) -and (Get-Command Update-AgyFailureRecords -ErrorAction SilentlyContinue)) {
                    $shouldUpdateDiag = $false
                    $nowDiagUtc = [datetime]::UtcNow
                    if ($null -ne $ViewerShared) {
                        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                        try {
                            $lastDiagUpd = $ViewerShared['LastFailureDiagUpdateAt']
                            if ($null -eq $lastDiagUpd -or ($nowDiagUtc - [datetime]$lastDiagUpd).TotalSeconds -ge 30) {
                                $ViewerShared['LastFailureDiagUpdateAt'] = $nowDiagUtc
                                $shouldUpdateDiag = $true
                            }
                        } finally {
                            [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                        }
                    } else {
                        $shouldUpdateDiag = $true
                    }
                    if ($shouldUpdateDiag) {
                        try { [void](Update-AgyFailureRecords -DbPath $AgyDbPath) } catch {}
                    }
                }
                $diagResult = $null
                if (Get-Command Invoke-AgyFailureDiagnostics -ErrorAction SilentlyContinue) {
                    try {
                        $diagResult = Invoke-AgyFailureDiagnostics -DbPath $AgyDbPath -Days $diagDays -Limit $diagLimit -ViewerBaseUrl $prefix
                    } catch {
                        $diagResult = $null
                    }
                }
                if ($null -eq $diagResult) {
                    $diagResult = [pscustomobject]@{
                        generated_at        = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
                        days                = $diagDays
                        limit               = $diagLimit
                        total_scanned       = 0
                        total_failed        = 0
                        counts_by_status    = [pscustomobject]@{ ERROR = 0; CANCELLED = 0; BLOCKED = 0 }
                        by_category         = @()
                        samples             = @()
                        records             = @()
                        unacked_total       = 0
                        unacked_by_category = @()
                        resolution_summary  = [pscustomobject]@{ total = 0; resolved = 0; failed = 0; remaining = 0 }
                        handled_records     = @()
                        fix_brief           = ''
                    }
                }
                $diagJson = $diagResult | ConvertTo-Json -Depth 6
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($diagJson)
                $response.ContentType = "application/json; charset=utf-8"
                $response.Headers.Add("Cache-Control", "no-store")
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            } elseif ($urlPath -eq "/api/sub-chat/catalog") {
                if (Test-ViewerMethodGuard $request $response "GET") {
                    if (-not (Get-Command Get-SubChatModelCatalog -ErrorAction SilentlyContinue)) {
                        Send-ViewerText $response "sub-chat 모듈을 불러오지 못했습니다." 503
                    } else {
                        $cat = Get-SubChatModelCatalog ""
                        Send-ViewerJson $response (ConvertTo-Json -InputObject $cat -Depth 8 -Compress)
                    }
                }
            } elseif ($urlPath -eq "/api/sub-chat/list") {
                if (Test-ViewerMethodGuard $request $response "GET") {
                    if (-not (Get-Command Get-SubChatList -ErrorAction SilentlyContinue)) {
                        Send-ViewerText $response "sub-chat 모듈을 불러오지 못했습니다." 503
                    } else {
                        $scDir = Get-SubChatDir $DataDir
                        $scPayload = [ordered]@{
                            dir    = $scDir
                            latest = (Join-Path $scDir "latest.md")
                            chats  = @(Get-SubChatList $DataDir $RuntimeDir $AgyDbPath)
                        }
                        Send-ViewerJson $response (ConvertTo-Json -InputObject $scPayload -Depth 6 -Compress)
                    }
                }
            } elseif ($urlPath -eq "/api/sub-chat/get") {
                if (Test-ViewerMethodGuard $request $response "GET") {
                    if (-not (Get-Command Get-SubChatDetail -ErrorAction SilentlyContinue)) {
                        Send-ViewerText $response "sub-chat 모듈을 불러오지 못했습니다." 503
                    } else {
                        $params = Get-Utf8QueryParams $request.Url
                        $scDetail = Get-SubChatDetail $DataDir $RuntimeDir $AgyDbPath ([string]$params["id"])
                        if ($null -eq $scDetail) {
                            Send-ViewerText $response "Not Found" 404
                        } else {
                            Send-ViewerJson $response (ConvertTo-Json -InputObject $scDetail -Depth 10 -Compress)
                        }
                    }
                }
            } elseif ($urlPath -eq "/api/sub-chat/attachment") {
                if (Test-ViewerMethodGuard $request $response "GET") {
                    $params = Get-Utf8QueryParams $request.Url
                    $attChat = [string]$params["chat"]
                    $attFile = [string]$params["file"]
                    $bRoot = if (Get-Command Resolve-SubChatBridgeRoot -ErrorAction SilentlyContinue) { Resolve-SubChatBridgeRoot } else { "C:\ProgramData\samjil\sub-bridge" }
                    $attOk = (Get-Command Test-SubChatSafeId -ErrorAction SilentlyContinue) -and (Test-SubChatSafeId $attChat) -and ($attFile -match '^[A-Za-z0-9가-힣_.-]{1,120}$') -and (-not $attFile.Contains(".."))
                    $attPath = if ($attOk) { Join-Path (Join-Path (Get-SubChatAttachmentRoot $bRoot) $attChat) $attFile } else { "" }
                    if (-not $attPath -or -not (Test-Path -LiteralPath $attPath -PathType Leaf)) {
                        Send-ViewerText $response "Not Found" 404
                    } else {
                        $response.ContentType = Get-ContentType $attPath
                        $response.Headers.Add("Cache-Control", "private, max-age=3600")
                        $bytes = [System.IO.File]::ReadAllBytes($attPath)
                        $response.ContentLength64 = $bytes.Length
                        $response.OutputStream.Write($bytes, 0, $bytes.Length)
                    }
                }
            } elseif ($urlPath -in @("/api/sub-chat/send", "/api/sub-chat/cancel", "/api/sub-chat/rename", "/api/sub-chat/archive", "/api/sub-chat/delete")) {
                if (Test-ViewerMethodGuard $request $response "POST" -RequireCsrf) {
                    if (-not (Get-Command Start-SubChatTurn -ErrorAction SilentlyContinue)) {
                        Send-ViewerText $response "sub-chat 모듈을 불러오지 못했습니다." 503 -NoCache
                    } else {
                        $scReq = Read-ViewerJsonBody $request 16777216
                        if ($null -eq $scReq) {
                            Send-ViewerText $response "Invalid JSON" 400 -NoCache
                        } else {
                            try {
                                $bRoot = Resolve-SubChatBridgeRoot
                                $scCode = 200; $scOutObj = $null; $scErrMsg = ""
                                if ($urlPath -eq "/api/sub-chat/send") {
                                    $pMap = @{}
                                    foreach ($k in @("chat_id", "prompt", "account", "model", "cwd", "attachments")) {
                                        if ($scReq.PSObject.Properties[$k]) { $pMap[$k] = $scReq.$k }
                                    }
                                    $scOutObj = Start-SubChatTurn -DataDir $DataDir -RuntimeDir $RuntimeDir -ConfigDir "" -BridgeRoot $bRoot -Params $pMap
                                } elseif ($urlPath -eq "/api/sub-chat/cancel") {
                                    $cidC = [string](Get-SubChatProp $scReq 'chat_id' '')
                                    $tidC = [string](Get-SubChatProp $scReq 'task_id' '')
                                    $scOutObj = @{ ok = [bool](Stop-SubChatTurn $DataDir $RuntimeDir $cidC $tidC) }
                                } elseif ($urlPath -eq "/api/sub-chat/rename") {
                                    $okR = Rename-SubChat $DataDir ([string](Get-SubChatProp $scReq 'chat_id' '')) ([string](Get-SubChatProp $scReq 'title' ''))
                                    if (-not $okR) { $scCode = 400; $scErrMsg = "이름 변경 실패" } else { $scOutObj = @{ ok = $true } }
                                } elseif ($urlPath -eq "/api/sub-chat/archive") {
                                    $arcA = [bool](Get-SubChatProp $scReq 'archived' $true)
                                    $okA = Set-SubChatArchived $DataDir ([string](Get-SubChatProp $scReq 'chat_id' '')) $arcA
                                    if (-not $okA) { $scCode = 400; $scErrMsg = "보관 상태 변경 실패" } else { $scOutObj = @{ ok = $true; archived = $arcA } }
                                } elseif ($urlPath -eq "/api/sub-chat/delete") {
                                    $okD = Remove-SubChat $DataDir ([string](Get-SubChatProp $scReq 'chat_id' '')) $bRoot
                                    if (-not $okD) { $scCode = 404; $scErrMsg = "대화를 찾을 수 없습니다." } else { $scOutObj = @{ ok = $true } }
                                }
                                if ($scCode -eq 200 -and $null -ne $scOutObj) {
                                    Send-ViewerJson $response (ConvertTo-Json -InputObject $scOutObj -Depth 10 -Compress)
                                } else {
                                    Send-ViewerText $response $scErrMsg $scCode -NoCache
                                }
                            } catch {
                                Send-ViewerText $response $_.Exception.Message 400 -NoCache
                            }
                        }
                    }
                }
            } elseif ($urlPath -eq "/api/qa/diagnostics/ack") {
                if (Test-ViewerMethodGuard $request $response "POST" -RequireCsrf) {
                    $ackReq = Read-ViewerJsonBody $request 262144
                    if ($null -eq $ackReq) {
                        Send-ViewerText $response "Invalid JSON" 400
                    } else {
                        $hasCatProp = ($ackReq.PSObject.Properties['category'] -and $null -ne $ackReq.category)
                        $ackCat = if ($hasCatProp) { [string]$ackReq.category } else { "" }
                        $hasIdsProp = ($ackReq.PSObject.Properties['task_ids'] -and $null -ne $ackReq.task_ids)
                        $ackTaskIds = if ($hasIdsProp) {
                            @($ackReq.task_ids | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne "" })
                        } else { @() }

                        if ($hasCatProp -and $ackCat -ne "" -and $ackCat -cnotmatch '^[a-z_]{1,40}$') {
                            Send-ViewerText $response "Invalid category" 400
                        } elseif ((-not $ackCat) -and ($ackTaskIds.Count -eq 0)) {
                            Send-ViewerText $response "category or task_ids required" 400
                        } else {
                            $ackStatusRaw = if ($ackReq.PSObject.Properties['status'] -and $null -ne $ackReq.status) { ([string]$ackReq.status).Trim().ToLowerInvariant() } else { "resolved" }
                            if ($ackStatusRaw -notin @('resolved', 'failed', 'open')) {
                                Send-ViewerText $response "Invalid status" 400
                            } else {
                                $ackNote = if ($ackReq.PSObject.Properties['note'] -and $null -ne $ackReq.note) { ([string]$ackReq.note).Trim() } else { "" }
                                if ([string]::IsNullOrWhiteSpace($ackNote)) {
                                    $ackNote = if ($ackStatusRaw -eq 'failed') { "뷰어에서 처리 실패 표시" } else { "뷰어에서 처리 표시" }
                                }
                                if ($ackNote.Length -gt 200) { $ackNote = $ackNote.Substring(0, 200) }
                                $ackChanged = 0
                                if (Get-Command Set-AgyFailureAck -ErrorAction SilentlyContinue) {
                                    $ackParams = @{ DbPath = $AgyDbPath; Note = $ackNote; Status = $ackStatusRaw }
                                    if ($ackCat) { $ackParams['Category'] = @($ackCat) }
                                    if ($ackTaskIds.Count -gt 0) { $ackParams['TaskId'] = @($ackTaskIds) }
                                    try { $ackChanged = [int](Set-AgyFailureAck @ackParams) } catch { $ackChanged = 0 }
                                }
                                Send-ViewerJson $response ([ordered]@{ changed = $ackChanged; status = $ackStatusRaw } | ConvertTo-Json -Compress)
                            }
                        }
                    }
                }
            } elseif ($urlPath -eq "/api/qa/source") {

                # 길어서 잘린 기록의 원본 파일(질문 = tasks\processed 의 지시파일, 답변 = tasks\outbox 의 응답 파일)을 그대로 내려 준다.
                # 작업 ID 는 글자·숫자·_ . - 만 허용하고 ".." 는 막아서, 데이터 폴더의 tasks\processed·tasks\outbox 밖 파일은 읽지 못하게 한다.
                $params = Get-Utf8QueryParams $request.Url
                $srcTask = [string]$params["task"]
                $srcKind = [string]$params["kind"]
                                $srcPath = $null
                if ($srcTask -match '^[A-Za-z0-9가-힣_.\-]{1,200}$' -and -not $srcTask.Contains("..")) {
                    if ($srcKind -eq "question") {
                        foreach ($srcExt in @(".md", ".txt")) {
                            $srcCand = Join-Path $DataDir ("tasks\processed\" + $srcTask + $srcExt)
                            if (Test-Path -LiteralPath $srcCand -PathType Leaf) { $srcPath = $srcCand; break }
                        }
                    } elseif ($srcKind -eq "answer") {
                        $srcCand = Join-Path $DataDir ("tasks\outbox\" + $srcTask + ".response.md")
                        if (Test-Path -LiteralPath $srcCand -PathType Leaf) { $srcPath = $srcCand }
                    }
                }
                if (-not $srcPath) {
                    $response.StatusCode = 404
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("원본 파일을 찾을 수 없습니다. 이미 정리됐거나 이 PC 에 없는 작업일 수 있습니다.")
                    $response.ContentType = "text/plain; charset=utf-8"
                } else {
                    $bytes = [System.IO.File]::ReadAllBytes($srcPath)
                    # UTF-8 BOM 은 브라우저에서 글자로 보일 수 있어 뺀다
                    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $bytes = $bytes[3..($bytes.Length - 1)] }
                    $response.ContentType = "text/plain; charset=utf-8"
                    $response.Headers.Add("Cache-Control", "no-store")
                }
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            } elseif ($urlPath -eq "/api/delegate/pending") {

                $runtimeDir = $RuntimeDir
                $inboxDir = Join-Path $runtimeDir "inbox"

                $watcherAlive = [bool](Test-WatcherAlive -RuntimeDir $WatcherRuntimeDir).Alive

                $currentTaskFile = Join-Path $runtimeDir "logs\current_task.json"
                $currentTask = $null
                if (Test-Path -LiteralPath $currentTaskFile) {
                    try {
                        $currentTask = Get-Content -LiteralPath $currentTaskFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    } catch {}
                }

                # 작업마다 있는 표시 파일(running\<작업 ID>.json): 동시에 도는 작업 각각의 작업자 PID·모델·시작 시각·대화 ID.
                # 이 폴더가 아예 없으면 옛 워처(한 번에 하나만 처리)라서 예전 규칙(맨 앞 작업이 처리 중)을 쓴다.
                $runningDir = Join-Path $runtimeDir "running"
                $legacyQueue = -not (Test-Path -LiteralPath $runningDir -PathType Container)

                $pendingList = @()
                if (Test-Path -LiteralPath $inboxDir -PathType Container) {
                    $inboxFiles = @(Get-ChildItem -LiteralPath $inboxDir -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.Extension -match '^\.(md|txt)$' -and $_.BaseName -notlike 'subchat_*' } |
                        Sort-Object CreationTime)

                    foreach ($f in $inboxFiles) {
                        try {
                            $rawText = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
                            if ($rawText.Length -gt 0 -and $rawText[0] -eq [char]0xFEFF) {
                                $rawText = $rawText.Substring(1)
                            }
                            $lines = $rawText -split "\r?\n"
                            $cwdLines = New-Object System.Collections.ArrayList
                            $sessionVal = ""
                            $modelVal = ""
                            $bodyStartIdx = $lines.Length
                            for ($i = 0; $i -lt $lines.Length; $i++) {
                                $trimmed = $lines[$i].Trim()
                                if ([string]::IsNullOrWhiteSpace($trimmed)) {
                                    continue
                                }
                                if ($trimmed -match '^@cwd:\s*(.*)$') {
                                    [void]$cwdLines.Add($Matches[1].Trim())
                                    continue
                                }
                                if ($trimmed -match '^@session:\s*(.*)$') {
                                    $sessionVal = $Matches[1].Trim()
                                    continue
                                }
                                if ($trimmed -match '^@model:\s*(.*)$') {
                                    $modelVal = $Matches[1].Trim()
                                    continue
                                }
                                if ($trimmed -match '^@(cmd|mode|raw|upgrade|account|reason):') {
                                    continue
                                }
                                $bodyStartIdx = $i
                                break
                            }
                            $question = if ($bodyStartIdx -lt $lines.Length) {
                                ($lines[$bodyStartIdx..($lines.Length - 1)] -join "`r`n").Trim()
                            } else {
                                ""
                            }
                            $claim = $null
                            $claimAlive = $false
                            if (-not $legacyQueue) {
                                $claimFile = Join-Path $runningDir ("{0}.json" -f $f.BaseName)
                                if (Test-Path -LiteralPath $claimFile) {
                                    try { $claim = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($claimFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)) } catch {}
                                }
                                if ($claim -and [int]$claim.pid -gt 0) {
                                    $cp = Get-Process -Id ([int]$claim.pid) -ErrorAction SilentlyContinue
                                    $claimAlive = [bool]($cp -and $cp.ProcessName -eq "powershell")
                                }
                            }
                            if ($legacyQueue) {
                                $state = if ($watcherAlive -and $pendingList.Count -eq 0) { "processing" } else { "queued" }
                            } else {
                                $state = if ($claimAlive) { "processing" } else { "queued" }
                            }

                            # 모델 및 세션 ID 해석
                            $resolvedModel = ""
                            $sessionId = ""
                            if ($claimAlive -and $claim.model) {
                                $resolvedModel = [string]$claim.model
                            } elseif ($legacyQueue -and $currentTask -and $currentTask.task_id -eq $f.BaseName -and $currentTask.model) {
                                $resolvedModel = [string]$currentTask.model
                            }
                            if (-not $resolvedModel -and $sessionVal) {
                                try {
                                    $sObj = Get-AgySession $AgyDbPath $sessionVal
                                    if ($sObj) {
                                        if ($sObj.model) { $resolvedModel = [string]$sObj.model }
                                        if ($sObj.conversation_id) { $sessionId = [string]$sObj.conversation_id }
                                    }
                                } catch {}
                            }
                            # @model 이 단계 이름이면 그 단계의 주 모델로, 없으면 워처의 자동 선택(quick/build)과 같은 규칙으로 짐작한다.
                            if (-not $resolvedModel -and $modelVal) {
                                $resolvedModel = $modelVal
                                try {
                                    if (Get-Command Resolve-AgyModelSpec -ErrorAction SilentlyContinue) {
                                        $mSpec = Resolve-AgyModelSpec $modelVal (Get-AgyModelConfig)
                                        if ($mSpec -and $mSpec.Model) { $resolvedModel = [string]$mSpec.Model }
                                    }
                                } catch {}
                            }
                            if (-not $resolvedModel) {
                                try {
                                    if (Get-Command Get-AgyAutoTier -ErrorAction SilentlyContinue) {
                                        $hasCwdLine = [bool](@($lines | Where-Object { $_ -match '^\s*@cwd:' }).Count -gt 0)
                                        $resolvedModel = [string](Get-AgyAutoTier $question $hasCwdLine).Model
                                    }
                                } catch {}
                            }
                            if (-not $resolvedModel) {
                                $resolvedModel = "gemini-4-hydrogen-medium"
                            }

                            # 진행 중인 작업이면 agy 대화 기록에서 현재 단계/최근 동작을 읽어 붙입니다.
                            # 실행 표시 파일은 있는데 그 작업자 프로세스가 사라졌으면 "중단된 것으로 보이는" 작업이다(워처가 죽었거나 작업자가 비정상 종료).
                            # 대기 중과 구별해 화면이 "대기 중"이라고 거짓말하지 않게 하고, 마지막 진행 상황도 같이 읽어 준다.
                            $interrupted = [bool](-not $legacyQueue -and $claim -and [int]$claim.pid -gt 0 -and -not $claimAlive -and $claim.started_at)
                            $claimUsable = [bool]($claim -and $claim.started_at -and ($claimAlive -or $interrupted))
                            $progress = $null
                            $startedText = ""
                            if (($state -eq "processing" -or $interrupted) -and (($claimUsable) -or ($legacyQueue -and $currentTask -and $currentTask.task_id -eq $f.BaseName))) {
                                $convId = ""
                                if ($claimUsable -and $claim.conversation_id) { $convId = [string]$claim.conversation_id }
                                if (-not $convId -and $sessionVal) {
                                    try { $sObj2 = Get-AgySession $AgyDbPath $sessionVal; if ($sObj2) { $convId = [string]$sObj2.conversation_id } } catch {}
                                }
                                if (-not $sessionVal -and $claim -and $claim.session) {
                                    $sessionVal = [string]$claim.session
                                }
                                $startedAt = $null
                                $startedText = ""
                                if ($claimUsable) {
                                    $startedText = if ($claim.started) { [string]$claim.started } elseif ($claim.started_at) { [string]$claim.started_at } else { "" }
                                } elseif ($currentTask) {
                                    $startedText = if ($currentTask.started) { [string]$currentTask.started } elseif ($currentTask.started_at) { [string]$currentTask.started_at } else { "" }
                                }
                                if ($startedText) {
                                    try { $startedAt = [datetime]::ParseExact($startedText, "yyyy-MM-dd HH:mm:ss", $null) } catch {
                                        try { $startedAt = [datetime]::Parse($startedText, [System.Globalization.CultureInfo]::InvariantCulture) } catch {}
                                    }
                                }
                                if (-not $startedAt -and $claimUsable -and $claimFile -and (Test-Path -LiteralPath $claimFile)) {
                                    $startedAt = (Get-Item -LiteralPath $claimFile).CreationTime
                                }
                                $qSnippet = if ($question.Length -gt 40) { $question.Substring(0, 40) } else { $question }
                                $bridgeTr = if ($claim -and $claim.PSObject.Properties['bridge_transcript'] -and $claim.bridge_transcript) { [string]$claim.bridge_transcript } else { "" }
                                $progress = Get-AgyProgress $convId $startedAt $f.BaseName $qSnippet $sessionVal $bridgeTr
                            }

                            # 5초마다 불리는 목록에 단계 전체(최대 1,500개)를 싣지 않는다. 개수만 알려 주고, 단계는 /api/delegate/process?since= 로 새 것만 받아 간다.
                            $liveConvId = ""
                            if ($progress) {
                                $liveConvId = [string]$progress.conversation_id
                                $progress.PSObject.Properties.Remove('steps')
                            }

                            $pendingAcct = if ($claim -and $claim.PSObject.Properties['account'] -and $claim.account) { [string]$claim.account } else { "primary" }
                            $pendingObj = [ordered]@{
                                task_id    = $f.BaseName
                                created    = $f.CreationTime.ToString("yyyy-MM-dd HH:mm:ss")
                                started_at = $(if (($state -eq "processing" -or $interrupted) -and $startedText) { $startedText } else { "" })
                                conversation_id = $liveConvId
                                interrupted = $interrupted
                                question   = $question
                                cwd        = @(ConvertTo-CwdList $cwdLines.ToArray())
                                session    = $sessionVal
                                session_id = $sessionId
                                model      = $resolvedModel
                                state      = $state
                                account    = $pendingAcct
                                progress   = $progress
                            }
                            if ($claim -and $claim.PSObject.Properties['bridge_slot'] -and $claim.bridge_slot) {
                                $pendingObj["bridge_slot"] = [string]$claim.bridge_slot
                            }
                            if ($claim -and $claim.PSObject.Properties['fallback_from'] -and $claim.fallback_from) {
                                $pendingObj["fallback_from"] = [string]$claim.fallback_from
                            }
                            if ($claim -and $claim.tried) {
                                $pendingObj["tried_models"] = [string]$claim.tried
                            }
                            if ($claim -and $claim.PSObject.Properties['probe_state'] -and $claim.probe_state) {
                                $pendingObj["probe_state"] = [string]$claim.probe_state
                            }
                            if ($claim -and $claim.PSObject.Properties['probe_since'] -and $claim.probe_since) {
                                $pendingObj["probe_since"] = [string]$claim.probe_since
                            }
                            if ($claim -and $claim.PSObject.Properties['ask_count'] -and [int]$claim.ask_count -gt 0) {
                                $pendingObj["ask_count"] = [int]$claim.ask_count
                            }
                            $claudeMetaPath = Join-Path $runtimeDir ("claude-meta\{0}.json" -f $f.BaseName)
                            if (Test-Path -LiteralPath $claudeMetaPath -PathType Leaf) {
                                try {
                                    $metaRaw = [System.IO.File]::ReadAllText($claudeMetaPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
                                    if ($metaRaw) {
                                        $metaData = ConvertFrom-Json -InputObject $metaRaw
                                        if ($null -ne $metaData) {
                                            if ($null -ne $metaData.model -and [string]$metaData.model) {
                                                $pendingObj["claude_model"] = [string]$metaData.model
                                            }
                                            if ($null -ne $metaData.effort -and [string]$metaData.effort) {
                                                $pendingObj["claude_effort"] = [string]$metaData.effort
                                            }
                                            foreach ($ak in @('agent_model', 'agent_effort', 'agent_type', 'agent_desc', 'src_model', 'src_effort', 'src_client', 'src_session')) {
                                                $prop = $metaData.PSObject.Properties[$ak]
                                                if ($null -ne $prop -and $null -ne $prop.Value -and [string]$prop.Value) {
                                                    $pendingObj[$ak] = [string]$prop.Value
                                                }
                                            }
                                            $cwdProp = $metaData.PSObject.Properties['cwd']
                                            if ($null -ne $cwdProp -and $null -ne $cwdProp.Value) {
                                                if ($cwdProp.Value -is [System.Array]) {
                                                    $cwdArr = @($cwdProp.Value | ForEach-Object { [string]$_ } | Where-Object { $_ })
                                                    if ($cwdArr.Count -gt 0) { $pendingObj["src_cwd"] = @($cwdArr) }
                                                } elseif ([string]$cwdProp.Value) {
                                                    $pendingObj["src_cwd"] = [string]$cwdProp.Value
                                                }
                                            }
                                            if ($metaData.PSObject.Properties['session'] -and $metaData.session -and (Get-Command Get-PendingClaudeUsageCached -ErrorAction SilentlyContinue)) {
                                                $pCu = Get-PendingClaudeUsageCached $f.BaseName $metaData $ClaudeProjectsDir
                                                if ($null -ne $pCu) { $pendingObj["claude_usage"] = $pCu }
                                            }
                                        }
                                    }
                                } catch {}
                            }
                            $pendingList += [PSCustomObject]$pendingObj
                        } catch {
                            continue
                        }
                    }
                }

                $json = if ($pendingList.Count -eq 0) {
                    "[]"
                } elseif ($pendingList.Count -eq 1) {
                    "[" + ($pendingList[0] | ConvertTo-Json -Depth 6) + "]"
                } else {
                    $pendingList | ConvertTo-Json -Depth 6
                }

                $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                $response.ContentType = "application/json; charset=utf-8"
                $response.ContentLength64 = $bytes.Length
                $response.Headers.Add("Cache-Control", "no-store")
                $response.OutputStream.Write($bytes, 0, $bytes.Length)

            } elseif ($urlPath -eq "/api/status" -or $urlPath -eq "/api/system/status") {

                $runtimeDir = $RuntimeDir
                $heartbeatDir = Join-Path $runtimeDir "heartbeat"
                $inboxDir = Join-Path $runtimeDir "inbox"

                # 켜짐/꺼짐은 하트비트가 아니라 PID 잠금 파일로 판단합니다(agy 를 기다리는 동안은 하트비트가 낡음).
                $aliveInfo = Test-WatcherAlive -RuntimeDir $WatcherRuntimeDir
                $watcherAlive = [bool]$aliveInfo.Alive
                $lastHeartbeat = ""
                if (Test-Path -LiteralPath $heartbeatDir -PathType Container) {
                    $latestHb = Get-ChildItem -LiteralPath $heartbeatDir -Filter "hb_*.txt" -File -ErrorAction SilentlyContinue |
                        Sort-Object LastWriteTime -Descending | Select-Object -First 1
                    if ($latestHb) {
                        $lastHeartbeat = $latestHb.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
                    }
                }

                $inboxCount = 0
                if (Test-Path -LiteralPath $inboxDir -PathType Container) {
                    $inboxFiles = @(Get-ChildItem -LiteralPath $inboxDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(md|txt)$' })
                    $inboxCount = $inboxFiles.Count
                }

                $autoRestart = [PSCustomObject]@{
                    enabled         = [bool]($watcherHealth -and $watcherHealth.IntervalSeconds -gt 0)
                    intervalSeconds = if ($watcherHealth) { [int]$watcherHealth.IntervalSeconds } else { 0 }
                    lastLaunch      = if ($watcherHealth -and $watcherHealth.LastLaunchAt) { $watcherHealth.LastLaunchAt.ToString("yyyy-MM-dd HH:mm:ss") } else { "" }
                    launchCount     = if ($watcherHealth) { [int]$watcherHealth.LaunchCount } else { 0 }
                    lastResult      = if ($watcherHealth) { [string]$watcherHealth.LastResult } else { "" }
                }

                $updateRun = [PSCustomObject]@{ state = ""; message = "" }
                if (Get-Command Get-SamjilUpdateRunState -ErrorAction SilentlyContinue) {
                    try {
                        $urs = Get-SamjilUpdateRunState -InstallRoot $SamjilInstallRoot
                        if ($urs) {
                            $stVal = [string]$urs.State
                            if ($stVal -in @("running", "done", "failed")) {
                                $updateRun = [PSCustomObject]@{
                                    state   = $stVal
                                    message = if ($null -ne $urs.Message) { [string]$urs.Message } else { "" }
                                }
                            }
                        }
                    } catch {}
                }

                $updAvail = $false
                $updInstalled = ""
                $updLatest = ""
                if (Get-Command Get-SamjilUpdateNotice -ErrorAction SilentlyContinue) {
                    try {
                        $un = Get-SamjilUpdateNotice -InstallRoot $SamjilInstallRoot
                        if ($un -and $un.Available) {
                            $updAvail = $true
                            $updInstalled = [string]$un.Installed
                            $updLatest = [string]$un.Latest
                        }
                    } catch {}
                }
                if ($updateRun.state -eq "running") {
                    $updAvail = $true
                }
                $updateInfo = [PSCustomObject]@{
                    available = $updAvail
                    installed = $updInstalled
                    latest    = $updLatest
                    run       = $updateRun
                }

                $statusObj = [PSCustomObject]@{
                    port          = $Port
                    watcherAlive  = $watcherAlive
                    watcherSource = [string]$aliveInfo.Source
                    manualStop    = (Test-WatcherManualStop $WatcherRuntimeDir)
                    canStart      = [bool]$watcherHealth
                    autoRestart   = $autoRestart
                    lastHeartbeat = $lastHeartbeat
                    inboxCount    = $inboxCount
                    dataDir       = $DataDir
                    handoffDir    = $HandoffDir
                    update        = $updateInfo
                }
                $json = $statusObj | ConvertTo-Json -Depth 5
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                $response.ContentType = "application/json; charset=utf-8"
                $response.ContentLength64 = $bytes.Length
                $response.Headers.Add("Cache-Control", "no-store")
                $response.OutputStream.Write($bytes, 0, $bytes.Length)

            } elseif ($urlPath -eq "/api/watcher/start") {
                # 워처를 켜는 동작이라 POST + 전용 헤더만 받습니다.
                if (Test-ViewerMethodGuard $request $response "POST" -RequireCsrf) {
                    $startRes = Invoke-WatcherStartRequest $watcherHealth
                    Write-Host ("[{0}] 화면에서 워처 켜기 요청: {1}" -f (Get-Date -Format 'HH:mm:ss'), $startRes.Result) -ForegroundColor Yellow
                    Send-ViewerJson $response (([PSCustomObject]@{ result = $startRes.Result; message = $startRes.Message }) | ConvertTo-Json -Depth 3)
                }
            } elseif ($urlPath -eq "/api/update/start") {
                # 업데이트 실행 요청: POST + 전용 헤더만 받습니다(요청 본문·URL 매개변수는 사용하지 않음).
                if (Test-ViewerMethodGuard $request $response "POST" -RequireCsrf) {
                    $uResult = "error"
                    $uMsg = ""
                    $hasNotice = [bool](Get-Command Get-SamjilUpdateNotice -ErrorAction SilentlyContinue)
                    $hasStart  = [bool](Get-Command Start-SamjilUpdate -ErrorAction SilentlyContinue)
                    if (-not $hasNotice -or -not $hasStart) {
                        $uMsg = "업데이트 도우미 함수를 찾을 수 없습니다."
                    } else {
                        $curRun = $null
                        if (Get-Command Get-SamjilUpdateRunState -ErrorAction SilentlyContinue) {
                            try { $curRun = Get-SamjilUpdateRunState -InstallRoot $SamjilInstallRoot } catch { $curRun = $null }
                        }
                        $un = $null
                        try { $un = Get-SamjilUpdateNotice -InstallRoot $SamjilInstallRoot } catch { $un = $null }
                        if (-not $un -or -not $un.Available) {
                            if ($curRun -and [string]$curRun.State -eq "running") {
                                $uResult = "running"
                                $uMsg = if ($curRun.Message) { [string]$curRun.Message } else { "이미 업데이트가 진행 중입니다." }
                            } else {
                                $uResult = "none"
                                $uMsg = "업데이트할 새 버전이 없습니다"
                            }
                        } else {
                            try {
                                $sr = Start-SamjilUpdate -InstallRoot $SamjilInstallRoot
                                if ($sr -and $sr.Started) {
                                    $uResult = "started"
                                    $uMsg = if ($sr.Message) { [string]$sr.Message } else { "업데이트를 시작했습니다." }
                                } else {
                                    $runAfter = $null
                                    if (Get-Command Get-SamjilUpdateRunState -ErrorAction SilentlyContinue) {
                                        try { $runAfter = Get-SamjilUpdateRunState -InstallRoot $SamjilInstallRoot } catch { $runAfter = $null }
                                    }
                                    if (($runAfter -and [string]$runAfter.State -eq "running") -or ($curRun -and [string]$curRun.State -eq "running")) {
                                        $uResult = "running"
                                        $uMsg = if ($sr -and $sr.Message) { [string]$sr.Message } elseif ($runAfter -and $runAfter.Message) { [string]$runAfter.Message } else { "이미 업데이트가 진행 중입니다." }
                                    } else {
                                        $uMsg = if ($sr -and $sr.Message) { [string]$sr.Message } else { "업데이트를 시작하지 못했습니다." }
                                    }
                                }
                            } catch {
                                $uMsg = "업데이트 시작 오류: " + $_.Exception.Message
                            }
                        }
                    }
                    Write-Host ("[{0}] 화면에서 업데이트 요청: {1}" -f (Get-Date -Format 'HH:mm:ss'), $uResult) -ForegroundColor Yellow
                    Send-ViewerJson $response (([PSCustomObject]@{ result = $uResult; message = $uMsg }) | ConvertTo-Json -Depth 3)
                }

            } elseif ($urlPath -eq "/api/delegate/process") {

                # 기록에 과정이 저장되지 않은 옛 위임용: agy 의 대화 id 로 대화 기록에서 도구 호출 목록을 읽어 온다.
                # id 는 영문자·숫자·- 만 받는다(경로 문자 차단은 Get-AgyTranscriptPath 가 한다).
                # since=<마지막으로 받은 단계 번호> 를 주면 그 뒤의 새 단계만 돌려준다(진행 중인 작업을 몇 초마다 따라갈 때). 없으면 전부.
                # 대화마다 읽은 위치를 기억하는 캐시(Get-AgyProcessStepsCached)를 거치므로 기록 파일이 안 바뀌었으면 파일을 다시 파싱하지 않는다.
                $params = Get-Utf8QueryParams $request.Url
                $cid = [string]$params["id"]
                $sinceN = -1
                if ($params["since"] -match '^-?\d{1,9}$') { $sinceN = [int]$params["since"] }
                $tp = $null
                $explicitProcTp = ""
                if (Get-Command Get-AgyTranscriptPath -ErrorAction SilentlyContinue) { $tp = Get-AgyTranscriptPath (Get-AgyHomeDir) $cid }
                if ((-not $tp -or -not (Test-Path -LiteralPath $tp -PathType Leaf)) -and $cid -match '^[A-Za-z0-9_-]{1,80}$') {
                    $runningDirP = Join-Path $runtimeDir "running"
                    if (Test-Path -LiteralPath $runningDirP) {
                        foreach ($rf in @(Get-ChildItem -LiteralPath $runningDirP -Filter "*.json" -File -ErrorAction SilentlyContinue)) {
                            try {
                                $rc = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($rf.FullName, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF))
                                if ($rc -and $rc.PSObject.Properties['bridge_transcript'] -and $rc.bridge_transcript) {
                                    $matchConv = ($rc.conversation_id -and [string]$rc.conversation_id -eq $cid)
                                    $matchAlias = ("bridge-" + [string]$rc.task_id) -eq $cid
                                    if (($matchConv -or $matchAlias) -and (Test-Path -LiteralPath ([string]$rc.bridge_transcript) -PathType Leaf)) {
                                        $tp = [string]$rc.bridge_transcript
                                        $explicitProcTp = $tp
                                        break
                                    }
                                }
                            } catch {}
                        }
                    }
                }
                if (-not $tp) {
                    $response.StatusCode = 400
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("Invalid id")
                    $response.ContentType = "text/plain; charset=utf-8"
                } else {
                    $found = Test-Path -LiteralPath $tp -PathType Leaf
                    $stepsOut = @()
                    $total = 0
                    $lastMs = 0
                    if ($found) {
                        $startedDt = $null
                        if ($params["started"]) {
                            try { $startedDt = [datetime]::Parse([string]$params["started"], [System.Globalization.CultureInfo]::InvariantCulture) } catch {}
                        }
                        if (-not $startedDt) {
                            $runningDir = Join-Path $runtimeDir "running"
                            if (Test-Path -LiteralPath $runningDir) {
                                foreach ($rf in @(Get-ChildItem -LiteralPath $runningDir -Filter "*.json" -File -ErrorAction SilentlyContinue)) {
                                    try {
                                        $rc = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($rf.FullName, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF))
                                        if ($rc -and $rc.session -and [string]$rc.conversation_id -eq $cid) {
                                            $sText = if ($rc.started) { [string]$rc.started } elseif ($rc.started_at) { [string]$rc.started_at } else { "" }
                                            if ($sText) {
                                                try { $startedDt = [datetime]::ParseExact($sText, "yyyy-MM-dd HH:mm:ss", $null) } catch {
                                                    try { $startedDt = [datetime]::Parse($sText, [System.Globalization.CultureInfo]::InvariantCulture) } catch {}
                                                }
                                            }
                                            if (-not $startedDt) { $startedDt = $rf.CreationTime }
                                            break
                                        }
                                    } catch {}
                                }
                            }
                        }
                        $all = @(Get-AgyProcessStepsCached $cid $startedDt $explicitProcTp)
                        $total = $all.Count
                        $maxN = -1
                        foreach ($s in $all) { if ($null -ne $s.n -and [int]$s.n -gt $maxN) { $maxN = [int]$s.n } }
                        $hasSkipped = [bool]($all | Where-Object { $null -ne $_.skipped })
                        $reset = ($sinceN -gt $maxN -and $maxN -ge 0)
                        if ($hasSkipped -and $sinceN -ge 0) {
                            $backFirst = $all | Where-Object { $null -eq $_.skipped -and $null -ne $_.n } | Select-Object -Skip 300 -First 1
                            if ($backFirst -and $sinceN -lt [int]$backFirst.n) {
                                $reset = $true
                            }
                        }
                        $stepsOut = @(if ($sinceN -ge 0 -and -not $reset) { $all | Where-Object { $null -ne $_.n -and [int]$_.n -gt $sinceN } } else { $all })
                        $lastMs = [int64]([DateTimeOffset](Get-Item -LiteralPath $tp).LastWriteTime).ToUnixTimeMilliseconds()
                    } else { $reset = $false }
                    $json = ([PSCustomObject]@{ id = $cid; found = $found; steps = $stepsOut; total = $total; reset = [bool]$reset; last_activity_ms = $lastMs }) | ConvertTo-Json -Depth 8
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.Headers.Add("Cache-Control", "no-store")
                }
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)

            } elseif ($urlPath -eq "/api/qa/contexts") {

                # 끝난 위임 카드의 "캐시 읽기"와 "현재 컨텍스트"(그 호출의 마지막 턴이 모델에 보낸 입력 크기). 위임 기록 DB 에는 없는 값이라 대화 기록에서 계산한다.
                # 본문: {"items": [{"id": "<대화 id>", "max": <그 호출의 마지막 단계 번호, 0 이면 전체>}, ...]} -> {"results": {"<id>|<max>": {cache, context, turns}}}
                # 대화 기록을 읽는 동작이라 다른 쓰기 API 와 같이 POST + 전용 헤더만 받는다.
                $cxCode = 200
                $cxPayload = $null
                if ($request.HttpMethod -ne "POST") {
                    $cxCode = 405; $response.Headers.Add("Allow", "POST")
                } elseif ($request.Headers["X-Samjil-Viewer"] -ne "1") {
                    $cxCode = 403
                } else {
                    $cxBody = ""
                    try {
                        $cxReader = New-Object System.IO.StreamReader($request.InputStream, (New-Object System.Text.UTF8Encoding($false)))
                        $cxBody = $cxReader.ReadToEnd()
                    } catch { $cxBody = "" }
                    $cxReq = $null
                    if ($cxBody.Length -gt 0 -and $cxBody.Length -le 262144) { try { $cxReq = $cxBody | ConvertFrom-Json } catch { $cxReq = $null } }
                    if ($null -eq $cxReq -or $null -eq $cxReq.items) {
                        $cxCode = 400
                    } else {
                        if ($null -eq $script:ContextCache) { $script:ContextCache = @{} }
                        $cxHome = if ($env:AGY_HOME) { $env:AGY_HOME } else { Join-Path $env:USERPROFILE ".gemini\antigravity-cli" }
                        $cxResults = [ordered]@{}
                        $cxReqItems = New-Object System.Collections.ArrayList
                        $cxReqTaskIds = New-Object System.Collections.ArrayList
                        $cxCount = 0
                        foreach ($cxItem in @($cxReq.items)) {
                            if ($cxCount -ge 400) { break }
                            $cxId = [string]$cxItem.id
                            $cxMax = 0
                            try { $cxMax = [int]$cxItem.max } catch { $cxMax = 0 }
                            $cxTaskId = if ($cxItem.PSObject.Properties['task_id'] -and $cxItem.task_id) { [string]$cxItem.task_id } else { "" }
                            $cxKey = "$cxId|$cxMax"
                            if (-not $cxId -or $cxResults.Contains($cxKey)) { continue }
                            $cxCount++
                            $cxResults[$cxKey] = $null
                            [void]$cxReqItems.Add(@{ Key = $cxKey; Id = $cxId; Max = $cxMax; TaskId = $cxTaskId })
                            if ($cxTaskId) { [void]$cxReqTaskIds.Add($cxTaskId) }
                        }
                        $dbModelsByTask = @{}
                        if ($cxReqTaskIds.Count -gt 0 -and (Get-Command Get-TaskModelsForIds -ErrorAction SilentlyContinue)) {
                            try { $dbModelsByTask = Get-TaskModelsForIds $AgyDbPath ([string[]]@($cxReqTaskIds.ToArray())) } catch { $dbModelsByTask = @{} }
                        }
                        foreach ($reqIt in $cxReqItems) {
                            $cxKey = $reqIt.Key
                            $cxId = $reqIt.Id
                            $cxMax = $reqIt.Max
                            $cxTaskId = $reqIt.TaskId
                            $dbModels = @(if ($cxTaskId -and $dbModelsByTask.ContainsKey($cxTaskId)) { $dbModelsByTask[$cxTaskId] })
                            $cxVal = $null
                            if (Get-Command Get-AgyTranscriptPath -ErrorAction SilentlyContinue) {
                                $cxFull = Get-AgyTranscriptPath $cxHome $cxId
                                $cxFile = $null
                                if ($cxFull) {
                                    $cxCompact = Join-Path (Split-Path -Parent $cxFull) "transcript.jsonl"
                                    if (Test-Path -LiteralPath $cxCompact -PathType Leaf) { $cxFile = $cxCompact }
                                    elseif (Test-Path -LiteralPath $cxFull -PathType Leaf) { $cxFile = $cxFull }
                                }
                                if ($cxFile) {
                                    $cxStamp = [string](Get-Item -LiteralPath $cxFile).Length + "|" + [string](Get-Item -LiteralPath $cxFile).LastWriteTimeUtc.Ticks
                                    $cached = $script:ContextCache[$cxKey]
                                    if ($cached -and $cached.Stamp -eq $cxStamp) {
                                        $cxVal = $cached.Value
                                    } else {
                                        try {
                                            $cxState = New-AgyUsageState $cxFile
                                            Update-AgyUsageState $cxState
                                            $cxRange = if (Get-Command Resolve-AgyCallStepRange -ErrorAction SilentlyContinue) {
                                                Resolve-AgyCallStepRange $cxState $cxMax
                                            } else {
                                                @{ MinStep = 0; MaxStep = $cxMax }
                                            }
                                            $cxSum = Get-AgyUsageSummary $cxState $cxRange.MaxStep $null $cxRange.MinStep
                                            $cxModels = @()
                                            if ($cxSum.ByModel) {
                                                $cxModels = @($cxSum.ByModel | ForEach-Object {
                                                    [PSCustomObject]@{
                                                        model    = [string]$_.Model
                                                        total    = [int64]$_.Total
                                                        input    = [int64]$_.Input
                                                        cache    = [int64]$_.Cache
                                                        output   = [int64]$_.Output
                                                        thinking = [int64]$_.Thinking
                                                        steps    = [int]$_.Steps
                                                    }
                                                })
                                            }
                                            $cxVal = @{ cache = [int64]$cxSum.Cache; context = [int64]$cxSum.Context; turns = [int]$cxSum.Turns; models = $cxModels }
                                            $script:ContextCache[$cxKey] = @{ Stamp = $cxStamp; Value = $cxVal }
                                        } catch {}
                                    }
                                }
                            }
                            if ($dbModels.Count -gt 0) {
                                $dbModelsOut = @($dbModels | ForEach-Object {
                                    [PSCustomObject]@{
                                        model    = [string]$_.model
                                        total    = [int64]$_.total
                                        input    = [int64]$_.input
                                        cache    = [int64]$_.cache
                                        output   = [int64]$_.output
                                        thinking = [int64]$_.thinking
                                        steps    = [int]$_.steps
                                    }
                                })
                                if ($null -ne $cxVal) {
                                    $cxVal = @{ cache = [int64]$cxVal.cache; context = [int64]$cxVal.context; turns = [int]$cxVal.turns; models = $dbModelsOut }
                                } else {
                                    $dbCache = [int64]0; $dbTurns = 0
                                    foreach ($dm in $dbModelsOut) { $dbCache += $dm.cache; $dbTurns += $dm.steps }
                                    $cxVal = @{ cache = $dbCache; context = [int64]0; turns = $dbTurns; models = $dbModelsOut }
                                }
                            }
                            if ($null -ne $cxVal) { $cxResults[$cxKey] = $cxVal } else { $cxResults.Remove($cxKey) }
                        }
                        $cxPayload = @{ results = $cxResults }
                    }
                }
                $response.StatusCode = $cxCode
                if ($cxPayload) {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($cxPayload | ConvertTo-Json -Depth 6 -Compress))
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.Headers.Add("Cache-Control", "no-store")
                } else {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($(if ($cxCode -eq 403) { "Forbidden" } elseif ($cxCode -eq 405) { "Method Not Allowed" } else { "Bad Request" }))
                    $response.ContentType = "text/plain; charset=utf-8"
                }
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)

            } elseif ($urlPath -eq "/api/delegate/translate") {

                # 과정 창의 "한글로 번역". GET 은 상태와 번역해 둔 것을 읽고, POST 는 번역을 시작한다.
                # 시작은 agy 를 부르는 동작이라 워처 켜기와 같이 POST + 전용 헤더만 받는다.
                $params = Get-Utf8QueryParams $request.Url
                $cid = [string]$params["id"]
                if ($request.HttpMethod -eq "POST" -and $request.Headers["X-Samjil-Viewer"] -ne "1") {
                    $response.StatusCode = 403
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("Forbidden")
                    $response.ContentType = "text/plain; charset=utf-8"
                } elseif ($request.HttpMethod -ne "POST" -and $request.HttpMethod -ne "GET") {
                    $response.StatusCode = 405
                    $response.Headers.Add("Allow", "GET, POST")
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("Method Not Allowed")
                    $response.ContentType = "text/plain; charset=utf-8"
                } else {
                    $sinceStr = [string]$params["since"]
                    $trState = if ($request.HttpMethod -eq "POST") { Start-ProcessTranslation $cid $sinceStr } else { Get-ProcessTranslationState $cid $sinceStr }
                    if (-not $trState) {
                        $response.StatusCode = 400
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes("Invalid id")
                        $response.ContentType = "text/plain; charset=utf-8"
                    } else {
                        if ($request.HttpMethod -eq "POST") {
                            Write-Host ("[{0}] 과정 번역 요청: {1} -> {2}" -f (Get-Date -Format 'HH:mm:ss'), $cid, $trState.state) -ForegroundColor Yellow
                        }
                        $json = $trState | ConvertTo-Json -Depth 6
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                        $response.ContentType = "application/json; charset=utf-8"
                        $response.Headers.Add("Cache-Control", "no-store")
                    }
                }
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)

            } elseif ($urlPath -eq "/image") {

                $params = Get-Utf8QueryParams $request.Url

                $imgParam = $params["path"]

                $cwdParam = $params["cwd"]

                $targetPath = $null

                if (-not [string]::IsNullOrWhiteSpace($imgParam)) {

                    $targetPath = $imgParam.Trim()

                    if (-not [System.IO.Path]::IsPathRooted($targetPath) -and -not [string]::IsNullOrWhiteSpace($cwdParam)) {

                        $targetPath = Join-Path $cwdParam.Trim() $targetPath

                    }

                }



                $fullPath = $null

                try {

                    if ($targetPath) { $fullPath = [System.IO.Path]::GetFullPath($targetPath) }

                } catch { $fullPath = $null }



                $ext = if ($fullPath) { [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant() } else { "" }

                $allowedImageExts = @(".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".bmp", ".ico")



                if (-not $fullPath -or -not ($allowedImageExts -contains $ext) -or -not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {

                    $response.StatusCode = 404

                    $body = [System.Text.Encoding]::UTF8.GetBytes("404 Image Not Found")

                    $response.ContentType = "text/plain; charset=utf-8"

                    $response.ContentLength64 = $body.Length

                    $response.OutputStream.Write($body, 0, $body.Length)

                } else {

                    $bytes = [System.IO.File]::ReadAllBytes($fullPath)

                    $response.ContentType = Get-ContentType $fullPath

                    $response.ContentLength64 = $bytes.Length

                    $response.Headers.Add("Cache-Control", "public, max-age=3600")

                    $response.Headers.Add("Content-Disposition", "inline")

                    $response.OutputStream.Write($bytes, 0, $bytes.Length)

                }

            } elseif ($urlPath -eq "/api/claude/tree") {

                try {
                    $indexFile = Join-Path $DataDir "cache\claude-links.json"
                    $runningFile = "$indexFile.running"
                    $errorFile = "$indexFile.error"

                    $isScanning = $false

                    if (Test-Path -LiteralPath $runningFile) {
                        $runningRaw = $null
                        try {
                            $runningRaw = [System.IO.File]::ReadAllText($runningFile, [System.Text.Encoding]::UTF8)
                        } catch {}

                        $runningJson = $null
                        if ($runningRaw) {
                            try { $runningJson = ConvertFrom-Json -InputObject $runningRaw } catch {}
                        }

                        $rPid = 0
                        if ($runningJson -and $runningJson.pid) {
                            [int]::TryParse([string]$runningJson.pid, [ref]$rPid) | Out-Null
                        }

                        $rItem = Get-Item -LiteralPath $runningFile -ErrorAction SilentlyContinue
                        $isStale = $false

                        if (-not $rItem) {
                            $isStale = $true
                        } else {
                            $ageSec = ((Get-Date) - $rItem.LastWriteTime).TotalSeconds
                            if ($ageSec -ge 600) {
                                $isStale = $true
                            } elseif ($rPid -gt 0) {
                                $proc = Get-Process -Id $rPid -ErrorAction SilentlyContinue
                                if (-not $proc -or $proc.HasExited) {
                                    $isStale = $true
                                }
                            } else {
                                $isStale = $true
                            }
                        }

                        if ($isStale) {
                            Remove-Item -LiteralPath $runningFile -Force -ErrorAction SilentlyContinue
                            $isScanning = $false
                        } else {
                            $isScanning = $true
                        }
                    }

                    $scanProc = $ViewerShared['lastClaudeScanProc']
                    if (-not $isScanning -and $scanProc) {
                        try {
                            if (-not $scanProc.HasExited) {
                                $isScanning = $true
                            }
                        } catch {}
                    }

                    $treeLaunchGapSec = if ($ViewerShared['TestTreeLaunchSec']) { [double]$ViewerShared['TestTreeLaunchSec'] } else { 5.0 }
                    $scanLaunchAt = $ViewerShared['lastClaudeScanLaunchAt']
                    $recentlyLaunched = ($scanLaunchAt -and (((Get-Date) - $scanLaunchAt).TotalSeconds -lt $treeLaunchGapSec))

                    $indexExists = Test-Path -LiteralPath $indexFile
                    $indexStale = $false
                    if ($indexExists) {
                        $indexItem = Get-Item -LiteralPath $indexFile -ErrorAction SilentlyContinue
                        if ($indexItem -and (((Get-Date) - $indexItem.LastWriteTime).TotalSeconds -gt 15)) {
                            $indexStale = $true
                        }
                    }

                    $needScan = (-not $indexExists) -or $indexStale

                    if ($needScan -and (-not $isScanning) -and (-not $recentlyLaunched)) {
                        $scannerScript = Join-Path $PSScriptRoot "scan-claude-links.ps1"
                        if (Test-Path -LiteralPath $scannerScript) {
                            $isScanning = $true
                            [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                            try {
                                $scanProcNow = $ViewerShared['lastClaudeScanProc']
                                $scanLaunchAtNow = $ViewerShared['lastClaudeScanLaunchAt']
                                $procBusy = ($scanProcNow -and -not $scanProcNow.HasExited)
                                $recent = ($scanLaunchAtNow -and (((Get-Date) - $scanLaunchAtNow).TotalSeconds -lt $treeLaunchGapSec))
                                if (-not $procBusy -and -not $recent) {
                                    $ViewerShared['lastClaudeScanLaunchAt'] = Get-Date
                                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                                    $psi.FileName = "powershell.exe"
                                    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$scannerScript`" -IndexFile `"$indexFile`""
                                    $psi.UseShellExecute = $false
                                    $psi.CreateNoWindow = $true
                                    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
                                    $ViewerShared['lastClaudeScanProc'] = [System.Diagnostics.Process]::Start($psi)
                                }
                            } catch {
                                $isScanning = $false
                            } finally {
                                [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                            }
                        }
                    }

                    $tree = $null
                    if (Get-Command Get-ClaudeSessionTree -ErrorAction SilentlyContinue) {
                        try {
                            $tree = Get-ClaudeSessionTree
                        } catch {}
                    }

                    $available = if ($tree -and $tree.Available) { [bool]$tree.Available } else { $false }

                    $projectsList = @()
                    if ($tree -and $tree.Projects) {
                        foreach ($p in $tree.Projects) {
                            $sessList = @()
                            if ($p.sessions) {
                                foreach ($s in $p.sessions) {
                                    $sessList += $s
                                }
                            }
                            $projectsList += [ordered]@{
                                id       = [string]$p.id
                                name     = [string]$p.name
                                sessions = @($sessList)
                            }
                        }
                    }

                    $ungroupedList = @()
                    if ($tree -and $tree.Ungrouped) {
                        foreach ($s in $tree.Ungrouped) {
                            $ungroupedList += $s
                        }
                    }

                    $scanError = ""
                    if (Test-Path -LiteralPath $errorFile) {
                        try {
                            $scanError = [System.IO.File]::ReadAllText($errorFile, [System.Text.Encoding]::UTF8).Trim()
                        } catch {}
                    }

                    $linkInfo = $null
                    if (Get-Command Read-ClaudeLinkIndex -ErrorAction SilentlyContinue) {
                        try {
                            $linkInfo = Read-ClaudeLinkIndex -IndexFile $indexFile
                        } catch {}
                    }

                    $taskLinks = if ($linkInfo -and $linkInfo.Tasks) { $linkInfo.Tasks } else { @{} }
                    $updated = if ($linkInfo -and $linkInfo.Updated) { [string]$linkInfo.Updated } else { "" }

                    $agTree = $null
                    if (Get-Command Get-AntigravitySessionTree -ErrorAction SilentlyContinue) {
                        try {
                            $agTree = Get-AntigravitySessionTree -AppDir $AgyAppDir
                        } catch {}
                    }

                    $outObj = [ordered]@{
                        available    = $available
                        scanning     = $isScanning
                        scanError    = $scanError
                        updated      = $updated
                        projects     = @($projectsList)
                        ungrouped    = @($ungroupedList)
                        taskLinks    = $taskLinks
                        agyAvailable = [bool]($agTree -and $agTree.Available)
                        agyProjects  = if ($agTree -and $agTree.Projects) { @($agTree.Projects) } else { @() }
                        agyUngrouped = if ($agTree -and $agTree.Ungrouped) { @($agTree.Ungrouped) } else { @() }
                        agyParentMap = if ($agTree -and $agTree.ParentMap) { $agTree.ParentMap } else { @{} }
                    }

                    $json = ConvertTo-Json -InputObject $outObj -Depth 6
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.ContentLength64 = $bytes.Length
                    $response.Headers.Add("Cache-Control", "no-store")
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)

                } catch {
                    $errObj = [ordered]@{
                        available    = $false
                        scanning     = $false
                        scanError    = [string]$_.Exception.Message
                        updated      = ""
                        projects     = @()
                        ungrouped    = @()
                        taskLinks    = @{}
                        agyAvailable = $false
                        agyProjects  = @()
                        agyUngrouped = @()
                        agyParentMap = @{}
                    }
                    $json = ConvertTo-Json -InputObject $errObj -Depth 6
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.ContentLength64 = $bytes.Length
                    $response.Headers.Add("Cache-Control", "no-store")
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                }

            } elseif ($urlPath -eq "/api/usage-stats") {

                # 실측 통계: DB 에 모아 둔 질문별 측정값을 기간(7 · 30 · 90일)으로 요약해 준다.
                # 대화 기록 수집은 오래 걸릴 수 있어(처음엔 수십 초) 요청을 붙잡지 않고 별도 프로세스로 띄운 뒤, 지금까지 모인 것과 collecting 표시를 바로 돌려준다.
                $params = Get-Utf8QueryParams $request.Url
                $usDays = 7
                if ($params["days"]) { [void][int]::TryParse([string]$params["days"], [ref]$usDays) }
                if (@(7, 30, 90) -notcontains $usDays) { $usDays = 7 }
                $usRowLimit = 200
                if ($params["limit"]) {
                    $parsedLimit = 0
                    if ([int]::TryParse([string]$params["limit"], [ref]$parsedLimit)) {
                        $usRowLimit = [Math]::Min(1000, [Math]::Max(50, $parsedLimit))
                    }
                }
                $usClient = if ($params["client"]) { ([string]$params["client"]).Trim().ToLowerInvariant() } else { "" }
                if (@("", "claude", "agy", "claude_direct", "agy_direct", "agy_delegate") -notcontains $usClient) { $usClient = "" }
                $usAgyBrain = if ($AgyAppDir) { Join-Path $AgyAppDir "brain" } else { "" }
                $usJson = $null
                $usBusy = $false
                if ($usageStatsLib -and (Get-Command Get-AgyUsageStatsJson -ErrorAction SilentlyContinue)) {
                    $usCollecting = $false
                    try { $usCollecting = Test-AgyUsageCollecting $AgyDbPath } catch {}
                    [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                    try {
                        $usProc = $ViewerShared['lastUsageCollectProc']
                        $usLast = $ViewerShared['lastUsageCollectAt']
                        if ($usProc -and -not $usProc.HasExited) { $usCollecting = $true }
                        # 화면이 열려 있는 동안 60초에 한 번, "지금 갱신"(refresh=1)은 5초에 한 번까지만 새로 수집한다
                        $usRefreshGapSec = if ($ViewerShared['TestRefreshGapSec']) { [double]$ViewerShared['TestRefreshGapSec'] } else { 5.0 }
                        $usGap = if ([string]$params["refresh"] -eq "1") { $usRefreshGapSec } else { 60 }
                        if (-not $usCollecting -and (-not $usLast -or ((Get-Date) - $usLast).TotalSeconds -ge $usGap)) {
                            $ViewerShared['lastUsageCollectAt'] = Get-Date
                            $usRuntime = if ($RuntimeDir) { $RuntimeDir } else { Join-Path (Split-Path $DataDir -Parent) "runtime" }
                            $psi = New-Object System.Diagnostics.ProcessStartInfo
                            $psi.FileName = "powershell.exe"
                            $usArgs = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -UsageCollect -UsageDbPath "{1}" -UsageProjectsDir "{2}" -UsageRuntimeDir "{3}"' -f $usageStatsLib, $AgyDbPath, ([string]$ClaudeProjectsDir).TrimEnd('\'), ([string]$usRuntime).TrimEnd('\')
                            if ($usAgyBrain) {
                                $usCmd = Get-Command $usageStatsLib -ErrorAction SilentlyContinue
                                if ($usCmd -and $usCmd.Parameters -and $usCmd.Parameters.ContainsKey('UsageAgyBrainDir')) {
                                    $usArgs += (' -UsageAgyBrainDir "{0}"' -f ([string]$usAgyBrain).TrimEnd('\'))
                                }
                            }
                            $psi.Arguments = $usArgs
                            $psi.UseShellExecute = $false
                            $psi.CreateNoWindow = $true
                            $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
                            $ViewerShared['lastUsageCollectProc'] = [System.Diagnostics.Process]::Start($psi)
                            $usCollecting = $true
                        }
                    } catch { } finally {
                        [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                    }
                    # days|rowLimit|client 별 캐시에서 지난 응답을 찾는다.
                    $usRuntime = if ($RuntimeDir) { $RuntimeDir } else { Join-Path (Split-Path $DataDir -Parent) "runtime" }
                    $usCacheKey = "{0}|{1}|{2}" -f $usDays, $usRowLimit, $usClient
                    $usCacheMap = $ViewerShared['UsageStatsCache']
                    $usPrevEntry = $null
                    if ($null -ne $usCacheMap) {
                        [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                        try {
                            if ($usCacheMap.ContainsKey($usCacheKey)) { $usPrevEntry = $usCacheMap[$usCacheKey] }
                        } finally {
                            [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                        }
                    }
                    if ($usCollecting -and $null -ne $usPrevEntry -and $null -ne $usPrevEntry.Json) {
                        $usJson = Set-UsageStatsCollectingTrue ([string]$usPrevEntry.Json)
                        $response.Headers.Add("X-Samjil-Cache", "stale")
                    } else {
                        # 수집이 끝나 있고 갱신 시각·한도 이력이 그대로면 지난번에 만든 응답을 그대로 준다(90일치는 만드는 데 몇 초 걸린다)
                        $usStamp = if (-not $usCollecting) { Get-ViewerUsageStatsStamp $usDays $usRowLimit $usClient $usRuntime } else { "" }
                        $usStale = if ($null -ne $usPrevEntry -and $null -ne $usPrevEntry.Json) { [string]$usPrevEntry.Json } else { $null }
                        $usTryCache = {
                            if ($usStamp -and $null -ne $usCacheMap) {
                                [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                                try {
                                    if ($usCacheMap.ContainsKey($usCacheKey)) {
                                        $e = $usCacheMap[$usCacheKey]
                                        if ($e -and $e.Stamp -eq $usStamp -and $null -ne $e.Json) {
                                            return [string]$e.Json
                                        }
                                    }
                                } finally {
                                    [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                                }
                            }
                            return $null
                        }
                        $usCompute = {
                            $built = $null
                            try { $built = Get-AgyUsageStatsJson $AgyDbPath $usDays $usCollecting $usRowLimit $usRuntime ([string]$ClaudeProjectsDir) -Client $usClient } catch { $built = $null }
                            # 수집 중이라 도장이 비어 있어도 저장해 둔다: 도장이 빈 항목은 hit 은 안 되지만 다음 요청의 stale 응답으로 쓰인다.
                            if ($null -ne $built -and $null -ne $usCacheMap) {
                                [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                                try { $usCacheMap[$usCacheKey] = @{ Stamp = $usStamp; Json = $built } } finally { [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot) }
                            }
                            return $built
                        }
                        $usHeavy = Invoke-ViewerHeavy $usTryCache $usCompute $usStale 'usage'
                        if ($usHeavy.Kind -eq 'busy') {
                            $usBusy = $true
                        } else {
                            if ($usHeavy.Kind -eq 'hit' -or $usHeavy.Kind -eq 'stale') {
                                $response.Headers.Add("X-Samjil-Cache", $usHeavy.Kind)
                            }
                            $usJson = $usHeavy.Value
                        }
                    }
                }
                if ($usBusy) {
                    $response.StatusCode = 503
                    $response.Headers.Add("Retry-After", "2")
                    $response.Headers.Add("X-Samjil-Busy", "1")
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("다른 계산이 끝나면 다시 시도합니다")
                    $response.ContentType = "text/plain; charset=utf-8"
                } elseif ($null -eq $usJson) {
                    $response.StatusCode = 500
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes("실측 통계를 읽지 못했습니다.")
                    $response.ContentType = "text/plain; charset=utf-8"
                } else {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($usJson)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.Headers.Add("Cache-Control", "no-store")
                }
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)

            } elseif ($urlPath -eq "/api/quotas") {
                if (Test-ViewerMethodGuard $request $response "GET") {
                    if (-not (Get-Command Get-AgyAccountQuotasSnapshot -ErrorAction SilentlyContinue)) {
                        Send-ViewerText $response "계정 한도 모듈을 불러오지 못했습니다." 503
                    } else {
                        if ($env:SAMJIL_DISABLE_QUOTA_REFRESH -ne '1' -and (Get-Command Request-AgyAccountQuotasRefresh -ErrorAction SilentlyContinue)) {
                            try { [void](Request-AgyAccountQuotasRefresh -RuntimeDir $RuntimeDir -SharedState $ViewerShared['AccountQuotaState']) } catch {}
                        }
                        $qSnap = Get-AgyAccountQuotasSnapshot -RuntimeDir $RuntimeDir -DbPath $AgyDbPath -SharedState $ViewerShared['AccountQuotaState']
                        Send-ViewerJson $response (ConvertTo-Json -InputObject $qSnap -Depth 8 -Compress)
                    }
                }
            } elseif ($urlPath -eq "/api/quotas/refresh") {
                if (Test-ViewerMethodGuard $request $response "POST" -RequireCsrf) {
                    if (-not (Get-Command Get-AgyAccountQuotasSnapshot -ErrorAction SilentlyContinue)) {
                        Send-ViewerText $response "계정 한도 모듈을 불러오지 못했습니다." 503
                    } else {
                        if (Get-Command Request-AgyAccountQuotasRefresh -ErrorAction SilentlyContinue) {
                            try { [void](Request-AgyAccountQuotasRefresh -RuntimeDir $RuntimeDir -SharedState $ViewerShared['AccountQuotaState'] -Force) } catch {}
                        }
                        $qSnap = Get-AgyAccountQuotasSnapshot -RuntimeDir $RuntimeDir -DbPath $AgyDbPath -SharedState $ViewerShared['AccountQuotaState']
                        Send-ViewerJson $response (ConvertTo-Json -InputObject $qSnap -Depth 8 -Compress)
                    }
                }
            } elseif ($env:SAMJIL_VIEWER_TEST -eq "1" -and $urlPath -eq "/api/_test/state") {
                # 시험 전용 상태 조회 (warmup 완료 · 관문 점유 · 종류별 대기자 수)
                $gateFree = $true
                $warmupDone = $false
                $waitCopy = [ordered]@{}
                if ($null -ne $ViewerShared) {
                    if ($null -ne $ViewerShared['HeavyGate']) {
                        $gateFree = ($ViewerShared['HeavyGate'].CurrentCount -gt 0)
                    }
                    $warmupDone = [bool]$ViewerShared['WarmupDone']
                    [System.Threading.Monitor]::Enter($ViewerShared.SyncRoot)
                    try {
                        $wm = $ViewerShared['HeavyWaiters']
                        if ($null -ne $wm -and ($wm -is [System.Collections.IDictionary])) {
                            foreach ($wk in $wm.Keys) { $waitCopy[[string]$wk] = [int]$wm[$wk] }
                        }
                    } finally {
                        [System.Threading.Monitor]::Exit($ViewerShared.SyncRoot)
                    }
                }
                $stObj = [ordered]@{ warmupDone = $warmupDone; heavyHeld = (-not $gateFree); heavyWaiters = $waitCopy }
                Send-ViewerJson $response (ConvertTo-Json -InputObject $stObj -Depth 4 -Compress)
            } elseif ($env:SAMJIL_VIEWER_TEST -eq "1" -and $urlPath -eq "/api/_test/sleep") {
                # 시험용 느린 요청 (동시성 시험 전용)
                $params = Get-Utf8QueryParams $request.Url
                $sleepMs = 0
                if ($params["ms"]) { [void][int]::TryParse([string]$params["ms"], [ref]$sleepMs) }
                $sleepMs = [Math]::Min(5000, [Math]::Max(0, $sleepMs))
                if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
                Send-ViewerJson $response "{`"slept`":$sleepMs}"
            } else {
                $filePath = Resolve-SafePath $urlPath
                if (-not $filePath -or -not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
                    if (-not $urlPath.StartsWith("/data/") -and -not [System.IO.Path]::HasExtension($urlPath)) {
                        $filePath = Join-Path $RouteMap["/"] "index.html"
                    }
                }
                if (-not $filePath -or -not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
                    Send-ViewerText $response "404 Not Found: $urlPath" 404
                } else {
                    $bytes = [System.IO.File]::ReadAllBytes($filePath)
                    $response.ContentType = Get-ContentType $filePath
                    $response.ContentLength64 = $bytes.Length
                    $response.Headers.Add("Cache-Control", "no-store")
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                }
            }
        } catch {
            try { Send-ViewerText $response "500 Server Error: $($_.Exception.Message)" 500 } catch {}
        } finally {
            try { $response.OutputStream.Close() } catch {}
        }
    }

try {
    if ($WarmupMode) {
        Invoke-ViewerWarmup
    } elseif ($WorkerMode) {
        while ($listener.IsListening) {
            $context = $null
            try { $context = $listener.GetContext() } catch { break }
            if ($context) { . $ViewerHandleRequest }
        }
    } else {
        $pendingContext = $null
        $waitTickMs = 1000
        if ($env:SAMJIL_TEST_WATCHER_CHECK_MS -match '^\d+$' -and [int]$env:SAMJIL_TEST_WATCHER_CHECK_MS -gt 0) {
            $waitTickMs = [Math]::Min(1000, [Math]::Max(50, [int]$env:SAMJIL_TEST_WATCHER_CHECK_MS))
        }

        while ($listener.IsListening) {
            # 워처 주기 점검. 점검 시각이 아니면 바로 돌아옵니다(점검 자체가 예외를 내도 서버는 계속 돕니다).
            if ($watcherHealth) {
                try {
                    $tickResult = Invoke-WatcherHealthTick $watcherHealth
                    if ($tickResult -eq 'restart') {
                        Write-Host ("[{0}] Agy 워처가 꺼져 있어 자동으로 다시 켭니다 (창 없이 실행, 20초 뒤 재확인)." -f (Get-Date -Format 'HH:mm:ss')) -ForegroundColor Yellow
                    } elseif ($tickResult -like 'launch-failed*') {
                        Write-Host ("[{0}] Agy 워처 자동 재시작 실패: {1}" -f (Get-Date -Format 'HH:mm:ss'), $tickResult) -ForegroundColor Red
                    }
                } catch {}
            }

            $context = $null
            try {
                # 요청이 없어도 1초마다 깨어나 위 점검을 챙깁니다(GetContext 는 요청이 올 때까지 막혀서 쓸 수 없음).
                if ($null -eq $pendingContext) { $pendingContext = $listener.GetContextAsync() }
                if (-not $pendingContext.Wait($waitTickMs)) { continue }
                $context = $pendingContext.GetAwaiter().GetResult()
                $pendingContext = $null
            } catch {
                break
            }

            if ($context) { . $ViewerHandleRequest }
        }
    }
} finally {
    if (-not $WorkerMode -and -not $WarmupMode) {
        if ($listener) {
            try { $listener.Stop() } catch {}
            try { $listener.Close() } catch {}
        }
        foreach ($w in $workers) {
            if ($w.PSObject.Properties['IsWarmup'] -and $w.IsWarmup -and $w.AsyncResult -and $w.AsyncResult.IsCompleted) {
                try { [void]$w.PowerShell.EndInvoke($w.AsyncResult) } catch {}
            } else {
                try { $w.PowerShell.Stop() } catch {}
            }
            try { $w.PowerShell.Dispose() } catch {}
            try { $w.Runspace.Close() } catch {}
            try { $w.Runspace.Dispose() } catch {}
        }
        if ($ViewerShared -and $ViewerShared['HeavyGate']) {
            try { $ViewerShared['HeavyGate'].Dispose() } catch {}
        }
        Write-Host "`n웹 뷰어 서버를 종료했습니다."
    }
}

