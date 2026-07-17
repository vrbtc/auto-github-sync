<#
.SYNOPSIS
    卸载项目的自动同步任务计划
.PARAMETER ProjectPath
    目标项目根目录
.PARAMETER RemoveScript
    是否同时删除项目目录下的 auto-sync.ps1 和 wrapper bat
.EXAMPLE
    .\uninstall.ps1 -ProjectPath "D:\my-project"
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath,
    [switch]$RemoveScript
)

$ErrorActionPreference = "Continue"

if (-not (Test-Path $ProjectPath)) {
    Write-Host "[ERR] 项目路径不存在: $ProjectPath" -ForegroundColor Red
    exit 1
}
$ProjectPath = (Resolve-Path $ProjectPath).Path
$projectName = Split-Path $ProjectPath -Leaf
$taskName = "AutoGitHubSync-$projectName"

# --- 删除任务计划 ---
schtasks /Query /TN $taskName 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
    schtasks /Delete /TN $taskName /F | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "[OK] 已删除任务计划: $taskName" -ForegroundColor Green
    } else {
        Write-Host "[ERR] 删除任务失败: $taskName" -ForegroundColor Red
    }
} else {
    Write-Host "[INFO] 任务计划不存在: $taskName" -ForegroundColor Yellow
}

# --- 可选删除脚本和 wrapper ---
if ($RemoveScript) {
    foreach ($f in @("auto-sync.ps1", ".auto-sync-runner.bat")) {
        $p = Join-Path $ProjectPath $f
        if (Test-Path $p) {
            Remove-Item $p -Force
            Write-Host "[OK] 已删除: $p" -ForegroundColor Green
        }
    }
}

Write-Host ""
Write-Host "卸载完成。" -ForegroundColor Yellow
