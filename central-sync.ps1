<#
.SYNOPSIS
    清单化中心同步器：按 inventory.json 的 projects + overrides.json 的人工策略做幂等单项目同步。
.DESCRIPTION
    字段写入权严格隔离：
      - 人工独占（overrides.json）：sync{}、身份语义、git.remote/owner/repo/branch、human_notes、lifecycle
      - daily-watcher 独占：path/status/存在性/mtime/scheduled_tasks[]/startup_items[]/顶层健康字段
      - CentralGitHubSync 独占：git.head_sha/dirty/last_commit_at/pushed/last_backup_at/backup_status
    所有写回均为「读取 → key 级合并仅自有键 → 原子写临时文件再替换」。
    健康闸门：stale_days > 2 或 scan_status != 'ok' 或 last_scan_at == null 时拒绝批量同步，
    除非显式 -AckStale（写审计日志）。
    幂等流程：Test-Path → 校验 remote → 检查 sync.enabled 与 remote（null 仅登记跳过）→
    git fetch → 无变更跳过 → git add -A → 敏感/体积硬闸门 → git commit → git pull --rebase →
    git push → 回写 git.* 结果位。禁止 git clean / reset --hard / push --force。
    不注册或启用任何 Windows 计划任务。
.PARAMETER ProjectId
    仅同步指定项目 id；不传则按策略批量处理全部项目。
.PARAMETER AckStale
    显式确认清单陈旧，允许在健康闸门未通过时继续（写审计日志）。
.PARAMETER DryRun
    只做检查与审计，不执行 commit/push，不写回 git.* 结果位。
.PARAMETER ProxyPort
    本地代理端口探测值，默认 7890；不可用时仅注入 core.excludesfile。
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File central-sync.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$Root,
    [string]$Inventory,
    [string]$Overrides,
    [string]$ProjectId = '',
    [switch]$AckStale,
    [switch]$DryRun,
    [switch]$Quiet,
    [int]$ProxyPort = 7890,
    [int]$FailAlertThreshold = 2
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Definition }
if ([string]::IsNullOrWhiteSpace($Root)) { throw '无法解析脚本根目录 $Root' }
$Root = (Resolve-Path -LiteralPath $Root).Path

if ([string]::IsNullOrWhiteSpace($Inventory)) { $Inventory = Join-Path $Root 'inventory.json' }
if ([string]::IsNullOrWhiteSpace($Overrides)) { $Overrides = Join-Path $Root 'overrides.json' }
$StateFile     = Join-Path $Root '.central-sync-state.json'
$AuditFile     = Join-Path $Root 'sync-audit.log'
$AlertFile     = Join-Path $Root 'sync-alert.log'
$ExcludesFile  = Join-Path $Root '.central-sync-excludes'
$Utf8          = New-Object System.Text.UTF8Encoding($false)
$Now           = Get-Date
$NowStr        = $Now.ToString('yyyy-MM-dd HH:mm:ss')
$script:GitExit = 0

$script:Mutex = New-Object System.Threading.Mutex($false, 'Global\CentralGitHubSyncInventory')
$gotLock = $false
try { $gotLock = $script:Mutex.WaitOne(0) } catch { $gotLock = $true }
if (-not $gotLock) {
    Write-Output 'SKIP: CentralGitHubSyncInventory 锁已被占用'
    exit 0
}

function Write-Audit {
    param([string]$Level, [string]$Project = '-', [string]$Message)
    $line = "[$NowStr] $Level project=$Project $Message"
    try { [System.IO.File]::AppendAllText($AuditFile, $line + "`r`n", $script:Utf8) } catch { }
    if (-not $Quiet) { Write-Output $line }
}
function Write-AlertOnce {
    param([string]$Project, [string]$Message)
    try { [System.IO.File]::AppendAllText($AlertFile, "[$NowStr] project=$Project consecutive_failures>=threshold $Message`r`n", $script:Utf8) } catch { }
    Write-Audit -Level 'ALERT' -Project $Project -Message $Message
}
function Write-Utf8Atomic {
    param([string]$Path, [string]$Text)
    $tmp = "$Path.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $Text, $script:Utf8)
    try {
        [System.IO.File]::Replace($tmp, $Path, $null)
    } catch {
        [System.IO.File]::Copy($tmp, $Path, $true)
        try { [System.IO.File]::Delete($tmp) } catch { }
    }
}
function Read-Text {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return '' }
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}
function Load-JsonFile {
    param([string]$Path)
    $text = Read-Text $Path
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return ConvertFrom-Json -InputObject $text } catch { return $null }
}
function Load-State {
    $doc = Load-JsonFile $StateFile
    if ($null -eq $doc) { return @{} }
    $map = @{}
    foreach ($prop in $doc.PSObject.Properties) {
        if ($prop.Value -and $prop.Value.PSObject.Properties['consecutive_failures']) {
            $map[[string]$prop.Name] = [int]$prop.Value.consecutive_failures
        }
    }
    return $map
}
function Save-State {
    param([hashtable]$StateMap)
    $obj = [ordered]@{}
    foreach ($k in ($StateMap.Keys | Sort-Object)) {
        $obj[$k] = [ordered]@{ consecutive_failures = [int]$StateMap[$k]; updated_at = $NowStr }
    }
    Write-Utf8Atomic $StateFile ((ConvertTo-Json -InputObject $obj -Depth 6) -replace "`r`n", "`n")
}
function Write-InventoryGitResult {
    param([string]$Id, [hashtable]$Fields)
    $doc = Load-JsonFile $Inventory
    if ($null -eq $doc -or -not $doc.PSObject.Properties['projects']) { return }
    $projects = @($doc.projects)
    $changed = $false
    foreach ($p in $projects) {
        if ($null -eq $p -or [string]$p.id -ne $Id) { continue }
        if (-not $p.PSObject.Properties['git'] -or $null -eq $p.git) {
            $p | Add-Member -NotePropertyName git -NotePropertyValue ([pscustomobject][ordered]@{}) -Force
        }
        foreach ($key in $Fields.Keys) {
            $p.git | Add-Member -NotePropertyName $key -NotePropertyValue $Fields[$key] -Force
        }
        $changed = $true
        break
    }
    if ($changed) {
        $doc | Add-Member -NotePropertyName projects -NotePropertyValue $projects -Force
        Write-Utf8Atomic $Inventory ((ConvertTo-Json -InputObject $doc -Depth 12) -replace "`r`n", "`n")
    }
}
function Invoke-Git {
    param([string]$WorkDir, [string[]]$GitArgs)
    $script:GitExit = 0
    # Windows PowerShell 5.1 下 $ErrorActionPreference='Stop' 与 2>&1 会把 git 的信息性 stderr
    # （如 pull --rebase 的 From ... 横幅、LF/CRLF 警告）变成 NativeCommandError 终止异常；
    # 仅在调用原生命令期间临时降级，成败一律以 $LASTEXITCODE 判定。
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& git -C $WorkDir @GitArgs 2>&1)
        $script:GitExit = [int]$LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    return ($out | ForEach-Object { [string]$_ })
}
function Normalize-Remote {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $u = $Url.Trim() -replace '(?i)\.git$', ''
    $u = $u -replace '(?i)^https?://[^/@]+@', 'https://'
    return $u.ToLowerInvariant()
}
function Initialize-ProxyEnv {
    # 仅通过 GIT_CONFIG_COUNT 注入进程级配置，绝不修改用户全局 gitconfig
    $excludes = @(
        '.env', '.env.*', '*.key', '*.pem', '*.token', '*.db', '*.sqlite*', '*.bak',
        '*.log', 'watcher.log', 'last-run.log', '.daily-scan-state', '.lastrun',
        '.workbuddy/', 'task-backups/', 'crash-analysis/', 'sync-state.json',
        '.central-sync-state.json', 'sync-audit.log', 'sync-alert.log', 'auths/'
    )
    [System.IO.File]::WriteAllText($ExcludesFile, (($excludes -join "`n") + "`n"), $script:Utf8)
    $proxyOk = $false
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect('127.0.0.1', $ProxyPort, $null, $null)
        $proxyOk = $iar.AsyncWaitHandle.WaitOne(300, $false)
        if ($proxyOk) { $proxyOk = $client.Connected }
        $client.Close()
    } catch { $proxyOk = $false }

    if ($proxyOk) {
        $env:GIT_CONFIG_COUNT = '3'
        $proxy = "http://127.0.0.1:$ProxyPort"
        $env:GIT_CONFIG_KEY_0 = 'http.proxy';   $env:GIT_CONFIG_VALUE_0 = $proxy
        $env:GIT_CONFIG_KEY_1 = 'https.proxy';  $env:GIT_CONFIG_VALUE_1 = $proxy
        $env:GIT_CONFIG_KEY_2 = 'core.excludesfile'; $env:GIT_CONFIG_VALUE_2 = $ExcludesFile.Replace('\', '/')
        Write-Audit -Level 'INFO' -Message "proxy=enabled($proxy) excludesfile=injected"
    } else {
        $env:GIT_CONFIG_COUNT = '1'
        $env:GIT_CONFIG_KEY_0 = 'core.excludesfile'; $env:GIT_CONFIG_VALUE_0 = $ExcludesFile.Replace('\', '/')
        Write-Audit -Level 'INFO' -Message "proxy=unavailable($ProxyPort) excludesfile=injected"
    }
}
function Clear-ProxyEnv {
    foreach ($k in @('GIT_CONFIG_COUNT','GIT_CONFIG_KEY_0','GIT_CONFIG_VALUE_0','GIT_CONFIG_KEY_1','GIT_CONFIG_VALUE_1','GIT_CONFIG_KEY_2','GIT_CONFIG_VALUE_2')) {
        Remove-Item Env:$k -ErrorAction SilentlyContinue
    }
}

$globalSensitive = @(
    '(?i)(^|/)\.env(\.|$)', '(?i)(^|/)\.env$', '(?i)(^|/)(token|tokens|secret|secrets|credential|credentials)(\.|/|$)',
    '(?i)\.(key|pem|token|pfx|p12|db|sqlite|sqlite3|bak|log)$', '(?i)(^|/)(watcher\.log|last-run\.log|sync-state\.json|sync-audit\.log|sync-alert\.log)$',
    '(?i)(^|/)(\.daily-scan-state|\.lastrun)$', '(?i)(^|/)(\.workbuddy|task-backups|crash-analysis|logs|auths|__pycache__)/',
    '(?i)(^|/)(backup|backups)/', '(?i)(^|/)watcher\.log$'
)
$secretContentPattern = '(?i)(gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9_-]{16,}|AT_[A-Za-z0-9]{16,}|xox[baprs]-[A-Za-z0-9-]{12,}|(?:token|secret|password|passwd|api[_-]?key|private[_-]?key)\s*[:=]\s*["'']?[A-Za-z0-9_\-./+]{12,})'

function Test-SensitiveFile {
    param([string]$WorkDir, [string]$RelPath, [string[]]$ExcludePatterns, [long]$MaxBytes)
    $rel = $RelPath.Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($rel)) { return $true }
    $full = Join-Path $WorkDir $rel
    foreach ($pat in $globalSensitive) {
        if ($rel -match $pat -or $rel.Replace('\', '/') -match $pat) { return $true }
    }
    foreach ($pat in @($ExcludePatterns)) {
        if ([string]::IsNullOrWhiteSpace([string]$pat)) { continue }
        try {
            if ($rel -like [string]$pat -or $rel.Replace('\', '/') -like [string]$pat) { return $true }
            if ($rel -match [string]$pat) { return $true }
        } catch { }
    }
    if (Test-Path -LiteralPath $full -PathType Leaf) {
        try {
            $fi = Get-Item -LiteralPath $full -ErrorAction Stop
            if ($fi.Length -gt $MaxBytes) { return $true }
            if ($fi.Length -gt 0 -and $fi.Length -le 1048576) {
                $stream = [System.IO.File]::OpenRead($full)
                try {
                    $len = [int][Math]::Min($stream.Length, 65536)
                    $bytes = New-Object byte[] $len
                    [void]$stream.Read($bytes, 0, $len)
                    $sample = [System.Text.Encoding]::UTF8.GetString($bytes)
                    if ($sample -match $secretContentPattern) { return $true }
                } finally { $stream.Dispose() }
            }
        } catch { return $true }
    }
    return $false
}

try {
    $invDoc = Load-JsonFile $Inventory
    if ($null -eq $invDoc) {
        Write-Audit -Level 'ERROR' -Message "inventory.json 缺失或解析失败: $Inventory"
        exit 1
    }
    $ovDoc = Load-JsonFile $Overrides
    $ovMap = @{}
    if ($null -ne $ovDoc) {
        foreach ($op in @($ovDoc.projects)) {
            if ($op -and $op.id) { $ovMap[[string]$op.id] = $op }
        }
    }
    $stateMap = Load-State

    # ---- 健康闸门 ----
    $scanStatus = if ($invDoc.PSObject.Properties['scan_status']) { [string]$invDoc.scan_status } else { '' }
    $lastScanAt = if ($invDoc.PSObject.Properties['last_scan_at']) { [string]$invDoc.last_scan_at } else { '' }
    $staleDays = if ($invDoc.PSObject.Properties['stale_days']) { [int]$invDoc.stale_days } else { 999 }
    $scannerError = if ($invDoc.PSObject.Properties['scanner_error']) { [string]$invDoc.scanner_error } else { '' }
    $unhealthy = ($staleDays -gt 2) -or ($scanStatus -ne 'ok') -or [string]::IsNullOrWhiteSpace($lastScanAt)
    if ($unhealthy) {
        $reason = "health_gate scan_status=$scanStatus stale_days=$staleDays last_scan_at=$lastScanAt scanner_error=$scannerError"
        if ($AckStale) {
            Write-Audit -Level 'WARN' -Message "$reason ack_stale=true（人工确认后继续）"
        } else {
            Write-Audit -Level 'BLOCK' -Message "$reason 拒绝批量同步；如需继续请显式传 -AckStale"
            exit 2
        }
    }

    Initialize-ProxyEnv

    $projects = @($invDoc.projects)
    if (-not [string]::IsNullOrWhiteSpace($ProjectId)) {
        $projects = @($projects | Where-Object { $_ -and [string]$_.id -eq $ProjectId })
        if ($projects.Count -eq 0) {
            Write-Audit -Level 'WARN' -Message "未找到项目 $ProjectId"
            exit 1
        }
    }

    $stats = [ordered]@{ total = 0; skipped = 0; synced = 0; up_to_date = 0; blocked = 0; failed = 0 }
    foreach ($p in $projects) {
        if ($null -eq $p -or [string]::IsNullOrWhiteSpace([string]$p.id)) { continue }
        $id = [string]$p.id
        $stats.total++
        try {
            $ov = if ($ovMap.ContainsKey($id)) { $ovMap[$id] } else { $null }
            $sync = if ($ov -and $ov.PSObject.Properties['sync']) { $ov.sync } elseif ($p.PSObject.Properties['sync']) { $p.sync } else { $null }
            $gitInfo = if ($ov -and $ov.PSObject.Properties['git']) { $ov.git } elseif ($p.PSObject.Properties['git']) { $p.git } else { $null }

            $enabled = $false
            if ($sync -and $sync.PSObject.Properties['enabled']) { $enabled = [bool]$sync.enabled }
            $remote = ''
            if ($gitInfo -and $gitInfo.PSObject.Properties['remote']) { $remote = [string]$gitInfo.remote }
            $branch = 'main'
            if ($gitInfo -and $gitInfo.PSObject.Properties['branch'] -and -not [string]::IsNullOrWhiteSpace([string]$gitInfo.branch)) {
                $branch = [string]$gitInfo.branch
            }
            $owner = if ($gitInfo -and $gitInfo.PSObject.Properties['owner']) { [string]$gitInfo.owner } else { '' }
            $repoName = if ($gitInfo -and $gitInfo.PSObject.Properties['repo']) { [string]$gitInfo.repo } else { '' }
            $visibility = if ($sync -and $sync.PSObject.Properties['visibility']) { [string]$sync.visibility } else { 'private' }
            $excludePatterns = @()
            if ($sync -and $sync.PSObject.Properties['exclude'] -and $null -ne $sync.exclude) { $excludePatterns = @($sync.exclude) }
            $maxFileBytes = 5242880
            if ($sync -and $sync.PSObject.Properties['maxFileBytes'] -and $sync.maxFileBytes) { $maxFileBytes = [long]$sync.maxFileBytes }
            $maxCommitBytes = 52428800
            if ($sync -and $sync.PSObject.Properties['maxCommitBytes'] -and $sync.maxCommitBytes) { $maxCommitBytes = [long]$sync.maxCommitBytes }

            $workDir = if ($p.PSObject.Properties['path']) { [string]$p.path } else { '' }
            if (-not $enabled -or [string]::IsNullOrWhiteSpace($remote) -or [string]::IsNullOrWhiteSpace($workDir)) {
                $stats.skipped++
                Write-Audit -Level 'SKIP' -Project $id -Message "enabled=$enabled remote=$([bool]$remote) path_exists=$(Test-Path -LiteralPath $workDir)"
                continue
            }
            # 硬边界：D:\PC TEST 严禁 git add -A 全量入库
            $resolvedWork = (Resolve-Path -LiteralPath $workDir -ErrorAction SilentlyContinue).Path
            if ([string]::IsNullOrWhiteSpace($resolvedWork) -or $resolvedWork.TrimEnd('\') -eq 'D:\PC TEST') {
                $stats.skipped++
                Write-Audit -Level 'BLOCK' -Project $id -Message '危险路径（不存在或 D:\PC TEST），禁止全量同步'
                continue
            }
            if (-not (Test-Path -LiteralPath (Join-Path $resolvedWork '.git'))) {
                $stats.skipped++
                Write-Audit -Level 'SKIP' -Project $id -Message '目录无 .git，跳过'
                continue
            }
            $curRemote = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('remote', 'get-url', 'origin'))
            $curRemoteStr = if ($curRemote.Count -gt 0) { [string]$curRemote[0] } else { '' }
            if ((Normalize-Remote $curRemoteStr) -ne (Normalize-Remote $remote)) {
                $stats.blocked++
                Write-Audit -Level 'BLOCK' -Project $id -Message 'origin 与清单 remote 不一致，跳过'
                continue
            }

            Invoke-Git -WorkDir $resolvedWork -GitArgs @('fetch', 'origin') | Out-Null
            if ($script:GitExit -ne 0) { throw "git fetch origin 失败 (exit=$script:GitExit)" }

            $head = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('rev-parse', 'HEAD'))
            $upstream = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('rev-parse', "origin/$branch"))
            $porcelain = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('status', '--porcelain'))
            $dirty = ($porcelain.Count -gt 0 -and (@($porcelain | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })).Count -gt 0)
            $headSha = if ($head.Count -gt 0) { [string]$head[0] } else { '' }
            $upstreamSha = if ($upstream.Count -gt 0) { [string]$upstream[0] } else { '' }
            $lastCommitOut = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('log', '-1', '--format=%cI'))
            $lastCommitAt = if ($lastCommitOut.Count -gt 0) { [string]$lastCommitOut[0] } else { '' }

            if (-not $dirty -and $headSha -eq $upstreamSha) {
                $stats.up_to_date++
                $stateMap[$id] = 0
                Write-InventoryGitResult -Id $id -Fields @{
                    head_sha = $headSha; dirty = $false; last_commit_at = $lastCommitAt
                    pushed = $true; last_backup_at = $NowStr; backup_status = 'up_to_date'
                }
                Write-Audit -Level 'INFO' -Project $id -Message 'up_to_date'
                continue
            }
            if ($DryRun) {
                $stats.skipped++
                Write-Audit -Level 'DRYRUN' -Project $id -Message "dirty=$dirty head=$headSha upstream=$upstreamSha"
                continue
            }

            Invoke-Git -WorkDir $resolvedWork -GitArgs @('add', '-A') | Out-Null
            if ($script:GitExit -ne 0) { throw "git add -A 失败 (exit=$script:GitExit)" }
            $stagedOut = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('diff', '--cached', '--name-only'))
            $staged = @($stagedOut | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $blockedNames = New-Object 'System.Collections.Generic.List[string]'
            $totalStagedBytes = [long]0
            foreach ($rel in $staged) {
                if (Test-SensitiveFile -WorkDir $resolvedWork -RelPath $rel -ExcludePatterns $excludePatterns -MaxBytes $maxFileBytes) {
                    [void]$blockedNames.Add($rel)
                    Invoke-Git -WorkDir $resolvedWork -GitArgs @('restore', '--staged', '--', $rel) | Out-Null
                    if ($script:GitExit -ne 0) {
                        Invoke-Git -WorkDir $resolvedWork -GitArgs @('reset', 'HEAD', '--', $rel) | Out-Null
                    }
                    continue
                }
                $full = Join-Path $resolvedWork $rel
                if (Test-Path -LiteralPath $full -PathType Leaf) {
                    try { $totalStagedBytes += (Get-Item -LiteralPath $full -ErrorAction Stop).Length } catch { }
                }
            }
            if ($blockedNames.Count -gt 0) {
                $stats.blocked++
                $names = @($blockedNames | Select-Object -First 20) -join ', '
                Write-Audit -Level 'BLOCKED' -Project $id -Message "敏感/体积硬闸门拦截 $($blockedNames.Count) 个文件（仅文件名）：$names"
                Write-InventoryGitResult -Id $id -Fields @{
                    head_sha = $headSha; dirty = $true; last_commit_at = $lastCommitAt
                    pushed = $false; last_backup_at = $NowStr; backup_status = 'blocked_sensitive_or_size'
                }
                continue
            }
            if ($totalStagedBytes -gt $maxCommitBytes) {
                $stats.blocked++
                Write-Audit -Level 'BLOCKED' -Project $id -Message "提交体积 $totalStagedBytes 超过上限 $maxCommitBytes"
                Invoke-Git -WorkDir $resolvedWork -GitArgs @('reset', 'HEAD') | Out-Null
                Write-InventoryGitResult -Id $id -Fields @{
                    head_sha = $headSha; dirty = $true; last_commit_at = $lastCommitAt
                    pushed = $false; last_backup_at = $NowStr; backup_status = 'blocked_size'
                }
                continue
            }
            $remaining = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('diff', '--cached', '--name-only') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($remaining.Count -eq 0) {
                $stats.up_to_date++
                Write-Audit -Level 'INFO' -Project $id -Message '无可提交变更'
                continue
            }

            $commitMsg = "chore: manifest sync $id $($Now.ToString('yyyy-MM-dd HH:mm'))"
            Invoke-Git -WorkDir $resolvedWork -GitArgs @('commit', '-m', $commitMsg) | Out-Null
            if ($script:GitExit -ne 0) { throw "git commit 失败 (exit=$script:GitExit)" }
            Invoke-Git -WorkDir $resolvedWork -GitArgs @('pull', '--rebase', 'origin', $branch) | Out-Null
            if ($script:GitExit -ne 0) {
                Invoke-Git -WorkDir $resolvedWork -GitArgs @('rebase', '--abort') | Out-Null
                throw "git pull --rebase 失败 (exit=$script:GitExit)"
            }
            # 用 HEAD:$branch 推送：即便本地分支名与清单 branch 不同，pull --rebase origin $branch 之后的
            # HEAD 也精确落在目标分支上，避免 src refspec 不匹配
            Invoke-Git -WorkDir $resolvedWork -GitArgs @('push', 'origin', "HEAD:$branch") | Out-Null
            if ($script:GitExit -ne 0) { throw "git push 失败 (exit=$script:GitExit)" }

            $visibilityNote = ''
            if (-not [string]::IsNullOrWhiteSpace($owner) -and -not [string]::IsNullOrWhiteSpace($repoName)) {
                try {
                    $prevEap = $ErrorActionPreference
                    $ErrorActionPreference = 'Continue'
                    try {
                        $isPrivate = (& gh api "repos/$owner/$repoName" --jq '.private' 2>$null | Select-Object -First 1).Trim()
                    } finally {
                        $ErrorActionPreference = $prevEap
                    }
                    if ($isPrivate -eq 'false' -and $visibility -eq 'private') {
                        $visibilityNote = " WARN_PUBLIC_REPO=$owner/$repoName 期望 private，请人工复核可见性"
                        Write-Audit -Level 'WARN' -Project $id -Message "仓库 $owner/$repoName 为 public，与 sync.visibility=private 不符（不自动修改可见性）"
                    }
                } catch { }
            }

            $newHead = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('rev-parse', 'HEAD'))
            $newHeadSha = if ($newHead.Count -gt 0) { [string]$newHead[0] } else { $headSha }
            $newCommitAt = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('log', '-1', '--format=%cI'))
            $newCommitTime = if ($newCommitAt.Count -gt 0) { [string]$newCommitAt[0] } else { $NowStr }
            $postStatus = @(Invoke-Git -WorkDir $resolvedWork -GitArgs @('status', '--porcelain'))
            $postDirty = (@($postStatus | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })).Count -gt 0
            $backupStatus = 'pushed'
            if ($visibilityNote -ne '') { $backupStatus = 'pushed_visibility_warn' }
            Write-InventoryGitResult -Id $id -Fields @{
                head_sha = $newHeadSha; dirty = $postDirty; last_commit_at = $newCommitTime
                pushed = $true; last_backup_at = $NowStr; backup_status = $backupStatus
            }
            $stateMap[$id] = 0
            $stats.synced++
            Write-Audit -Level 'SYNCED' -Project $id -Message "files=$($remaining.Count) head=$newHeadSha$visibilityNote"
        } catch {
            $errMsg = $_.Exception.Message
            $stats.failed++
            $failCount = 0
            if ($stateMap.ContainsKey($id)) { $failCount = [int]$stateMap[$id] }
            $failCount++
            $stateMap[$id] = $failCount
            Write-Audit -Level 'ERROR' -Project $id -Message "同步失败（连续 $failCount 次）：$errMsg"
            if ($failCount -ge $FailAlertThreshold) {
                Write-AlertOnce -Project $id -Message "连续失败 $failCount 次：$errMsg"
            }
        }
    }
    Save-State $stateMap
    Write-Audit -Level 'SUMMARY' -Message ("total=$($stats.total) skipped=$($stats.skipped) up_to_date=$($stats.up_to_date) synced=$($stats.synced) blocked=$($stats.blocked) failed=$($stats.failed) dryrun=$DryRun")
} catch {
    Write-Audit -Level 'FATAL' -Message $_.Exception.Message
    exit 1
} finally {
    Clear-ProxyEnv
    try { if ($gotLock) { $script:Mutex.ReleaseMutex() } } catch { }
    try { $script:Mutex.Dispose() } catch { }
}
