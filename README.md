# auto-github-sync

> 零依赖、可移植的 Windows 项目自动同步到 GitHub 工具。
> 用 PowerShell + Windows 任务计划程序实现，**不依赖任何 AI 助手或第三方运行时**。

## 特性

- **零依赖**：仅需 Windows 内置的 PowerShell + 任务计划程序 + Git（开发环境本就有）
- **可移植**：一次部署，永久生效；任意项目通用
- **静默运行**：后台无窗口执行，自动写入日志
- **智能同步**：检测到变更才提交推送，无变更时静默跳过
- **冲突自愈**：推送失败自动 `pull --rebase` 重试
- **一键安装/卸载**：单命令搞定

## 使用方法

### 前置要求（一次性配置）

1. 已安装 Git 并配置好身份：
   ```powershell
   git config --global user.name "你的名字"
   git config --global user.email "你的邮箱"
   ```
2. 已配置 GitHub 凭据（任选其一）：
   - 安装 [GitHub CLI](https://cli.github.com/) 并 `gh auth login`（推荐，可自动创建仓库）
   - 或手动 `git remote add origin <url>` 并配置好 HTTPS/SSH 推送权限

### 给项目安装自动同步

```powershell
git clone https://github.com/vrbtc/auto-github-sync.git
cd auto-github-sync

# 方式 A：项目已配置好 GitHub 远程
.\install.ps1 -ProjectPath "D:\my-project"

# 方式 B：项目还没 GitHub 仓库，让脚本用 gh CLI 自动创建（私有）
.\install.ps1 -ProjectPath "D:\my-project" -CreateRemoteRepo

# 方式 C：自动创建公开仓库 + 每 5 分钟检查一次
.\install.ps1 -ProjectPath "D:\my-project" -CreateRemoteRepo -RepoVisibility public -IntervalMinutes 5
```

安装后：
- `auto-sync.ps1` 会被复制到目标项目目录
- 创建 Windows 任务计划 `AutoGitHubSync-<项目名>`，按指定频率运行
- 日志写入 `<项目目录>/.auto-sync.log`

### 卸载

```powersell
.\uninstall.ps1 -ProjectPath "D:\my-project"
# 同时删除项目内的 auto-sync.ps1：
.\uninstall.ps1 -ProjectPath "D:\my-project" -RemoveScript
```

### 手动触发一次同步

```powershell
Start-ScheduledTask -TaskName "AutoGitHubSync-my-project"
```

### 查看最近日志

```powershell
Get-Content "D:\my-project\.auto-sync.log" -Tail 20
```

## 参数说明

### install.ps1

| 参数 | 必填 | 默认 | 说明 |
|---|---|---|---|
| `-ProjectPath` | 是 | - | 目标项目根目录 |
| `-IntervalMinutes` | 否 | 10 | 检查频率（分钟） |
| `-CreateRemoteRepo` | 否 | - | 开关，无远程时用 gh CLI 自动建仓库 |
| `-RepoVisibility` | 否 | private | 自动建仓库时的可见性：`public`/`private` |

### auto-sync.ps1（一般不直接调用）

| 参数 | 必填 | 默认 | 说明 |
|---|---|---|---|
| `-ProjectPath` | 是 | - | 项目根目录 |
| `-LogFile` | 否 | `<项目>/.auto-sync.log` | 日志文件路径 |

## 工作原理

```
[Windows 任务计划] --每 N 分钟--> [auto-sync.ps1]
                                        |
                                        v
                            cd 到项目目录
                                        |
                          有变更或未推送提交？
                              |              |
                             否              是
                              |              |
                          静默退出     git add -A → commit → push
                                                          |
                                                  失败？pull --rebase 重试
```

## 文件清单

- `auto-sync.ps1` —— 核心同步脚本（会被复制到目标项目）
- `install.ps1` —— 一键安装脚本
- `uninstall.ps1` —— 卸载脚本
- `README.md` —— 本文档

## 常见问题

**Q: 任务计划无法创建？**
A: 当前用户即可创建任务计划，无需管理员权限。若失败，请检查 PowerShell 执行策略。

**Q: 推送时提示认证失败？**
A: 运行 `gh auth login` 或检查 git 凭据管理器。任务计划以当前用户身份运行，沿用当前用户的凭据。

**Q: 想换频率怎么办？**
A: 先 `uninstall.ps1` 卸载，再用新 `-IntervalMinutes` 重新安装。

**Q: 多个项目都装会冲突吗？**
A: 不会。任务名格式为 `AutoGitHubSync-<项目名>`，按项目名区分。

---

## 给 AI 助手的部署指令

> 当用户说"给这个项目装上自动同步 GitHub 功能"时，AI 助手按以下流程操作：

1. **检查前置条件**：
   ```powershell
   git --version
   gh --version  # 若未安装则提示用户
   gh auth status
   ```

2. **克隆本工具到任意临时位置**：
   ```powershell
   git clone https://github.com/vrbtc/auto-github-sync.git "$env:TEMP\auto-github-sync"
   ```

3. **运行安装**（根据项目是否已有 GitHub 远程选择）：
   ```powershell
   # 已有远程
   powershell -ExecutionPolicy Bypass -File "$env:TEMP\auto-github-sync\install.ps1" -ProjectPath "<用户项目路径>"

   # 无远程且希望自动创建
   powershell -ExecutionPolicy Bypass -File "$env:TEMP\auto-github-sync\install.ps1" -ProjectPath "<用户项目路径>" -CreateRemoteRepo
   ```

4. **验证安装**：
   ```powershell
   Get-ScheduledTask -TaskName "AutoGitHubSync-<项目名>" | Select-Object TaskName, State
   ```

5. **告知用户**：任务名、频率、日志位置即可。

## License

MIT
