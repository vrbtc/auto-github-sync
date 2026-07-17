<#
.SYNOPSIS
    一键为目标项目安装 GitHub 自动同步任务计划
.PARAMETER ProjectPath
    目标项目根目录（必须已 git init）
.PARAMETER IntervalMinutes
    检查频率（分钟），默认 10
.PARAMETER CreateRemoteRepo
    若项目无 GitHub 远程，是否用 gh CLI 自动创建（开关）
.PARAMETER RepoVisibility
    自动创建仓库时的可见性：public 或 private，默认 private
.EXAMPLE
    .\install.ps1 -ProjectPath "D:\my-project"
    .\install.ps1 -ProjectPath "D:\my-project" -IntervalMinutes 5 -CreateRemoteRepo
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath,
    [int]$IntervalMinutes = 10,
    [switch]$CreateRemoteRepo,
    [ValidateSet("public", "private")]
    [string]$RepoVisibility = "private"
)

# 用 Continue 模式，避免外部命令的 stderr 输出中断脚本
$ErrorActionPreference = "Continue"

function Write-Step { param([string]$Msg) Write-Host "[install] $Msg" -ForegroundColor Cyan }
function Write-OK    { param([string]$Msg) Write-Host "[OK] $Msg" -ForegroundColor Green }
function Write-Err   { param([string]$Msg) Write-Host "[ERR] $Msg" -ForegroundColor Red }

# --- 1. 校验路径 ---
if (-not (Test-Path $ProjectPath)) {
    Write-Err "项目路径不存在: $ProjectPath"
    exit 1
}
$ProjectPath = (Resolve-Path $ProjectPath).Path
$projectName = Split-Path $ProjectPath -Leaf
Write-Step "项目: $projectName ($ProjectPath)"

# --- 2. 校验 git 已初始化 ---
if (-not (Test-Path (Join-Path $ProjectPath ".git"))) {
    Write-Step "项目未 git init，正在初始化..."
    Push-Location $ProjectPath
    git init 2>&1 | Out-Null
    if (-not (Test-Path ".gitignore")) {
        "# 项目自动生成的 .gitignore" | Out-File ".gitignore" -Encoding UTF8
    }
    git add -A 2>&1 | Out-Null
    git commit -m "Initial commit" 2>&1 | Out-Null
    Pop-Location
    Write-OK "git 初始化完成"
}

Push-Location $ProjectPath

# --- 3. 校验 git 身份 ---
$userName = git config user.name 2>$null
$userEmail = git config user.email 2>$null
if (-not $userName -or -not $userEmail) {
    Write-Err "未配置 git user.name / user.email，请先执行："
    Write-Err "  git config --global user.name '你的名字'"
    Write-Err "  git config --global user.email '你的邮箱'"
    Pop-Location
    exit 1
}

# --- 4. 校验/创建远程 ---
$remote = git remote 2>$null
if (-not $remote) {
    if ($CreateRemoteRepo) {
        Write-Step "未配置远程，使用 gh CLI 创建 GitHub 仓库..."
        $ghAvailable = Get-Command gh -ErrorAction SilentlyContinue
        if (-not $ghAvailable) {
            Write-Err "未安装 gh CLI，无法自动创建。请手动创建 GitHub 仓库后运行："
            Write-Err "  git remote add origin https://github.com/USER/REPO.git"
            Pop-Location
            exit 1
        }
        gh repo create $projectName --$RepoVisibility --source=. --remote=origin --push 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Err "gh repo create 失败"
            Pop-Location
            exit 1
        }
        Write-OK "GitHub 仓库已创建并推送"
    } else {
        Write-Err "项目未配置 GitHub 远程。可选方案："
        Write-Err "  1) 手动添加：git remote add origin https://github.com/USER/REPO.git"
        Write-Err "  2) 重新运行并加 -CreateRemoteRepo 参数（需已安装 gh CLI 并 gh auth login）"
        Pop-Location
        exit 1
    }
}

# --- 5. 首次推送（若无上游） ---
$branch = git rev-parse --abbrev-ref HEAD 2>$null
$hasUpstream = $true
git rev-parse "@{u}" 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { $hasUpstream = $false }

if (-not $hasUpstream) {
    Write-Step "首次设置上游并推送..."
    git push --set-upstream origin $branch 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Err "首次推送失败。请检查 GitHub 凭据（gh auth login 或 git credential）"
        Pop-Location
        exit 1
    }
    Write-OK "上游已设置"
}

Pop-Location

# --- 6. 复制 auto-sync.ps1 到项目目录 ---
$sourceScript = Join-Path $PSScriptRoot "auto-sync.ps1"
if (-not (Test-Path $sourceScript)) {
    Write-Err "找不到 auto-sync.ps1，请确保它与 install.ps1 在同一目录"
    exit 1
}
$destScript = Join-Path $ProjectPath "auto-sync.ps1"
Copy-Item $sourceScript $destScript -Force
Write-OK "已复制 auto-sync.ps1 到项目目录"

# --- 7. 生成 wrapper bat（避免 schtasks /TR 引号嵌套问题） ---
$wrapperBat = Join-Path $ProjectPath ".auto-sync-runner.bat"
$batContent = "@echo off`r`npowershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -NoProfile -File `"$destScript`" -ProjectPath `"$ProjectPath`""
Set-Content -Path $wrapperBat -Value $batContent -Encoding ASCII
Write-OK "已生成 wrapper: $wrapperBat"

# --- 8. 创建 Windows 任务计划（用 schtasks.exe，兼容性最佳） ---
$taskName = "AutoGitHubSync-$projectName"

# 先尝试删除同名旧任务（忽略错误，不存在就算了）
$null = & schtasks /Delete /TN $taskName /F 2>&1

$startTime = (Get-Date).AddMinutes(1).ToString("HH:mm:ss")
# 创建任务：/SC MINUTE /MO N 表示每 N 分钟运行一次
$output = & schtasks /Create /TN $taskName /TR $wrapperBat /SC MINUTE /MO $IntervalMinutes /ST $startTime /F 2>&1
$createExit = $LASTEXITCODE
if ($createExit -ne 0) {
    Write-Err "创建任务计划失败（exit $createExit）"
    Write-Err "输出: $output"
    Write-Err "可尝试用管理员权限运行 PowerShell 后重新执行 install.ps1"
    exit 1
}

Write-OK "任务计划已创建: $taskName"
Write-Host ""
Write-Host "=========== 安装完成 ===========" -ForegroundColor Yellow
Write-Host "项目路径 : $ProjectPath"
Write-Host "任务名称 : $taskName"
Write-Host "同步频率 : 每 $IntervalMinutes 分钟"
Write-Host "日志文件 : $(Join-Path $ProjectPath '.auto-sync.log')"
Write-Host "===============================" -ForegroundColor Yellow
Write-Host ""
Write-Host "管理命令："
Write-Host "  查看状态 : schtasks /Query /TN '$taskName'"
Write-Host "  手动触发 : schtasks /Run /TN '$taskName'"
Write-Host "  卸载     : .\uninstall.ps1 -ProjectPath `"$ProjectPath`""
