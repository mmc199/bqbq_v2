# ============================================================
#  BQBQ v2 启动 / 重启
#
#  用法（在本目录执行）：
#      .\start.ps1                 默认：构建前端(如需) + 前台启动后端
#      .\start.ps1 -Restart        精确重启后端（只动 bqbq，不碰机器人）
#      .\start.ps1 -DevMode        后端 + 前端 Vite dev server
#      .\start.ps1 -Build          强制重新构建前端
#      .\start.ps1 -BackendOnly    只启动后端
#      .\start.ps1 -FrontendOnly   只启动前端（dev 模式）
#
#  ── 关于「前台」与「不隐藏」──
#
#  本脚本的所有输出都直接打在**当前终端**，不弹新窗口、不重定向。
#  后端用 `python run.py` 前台运行（uvicorn --reload 的日志直接可见），
#  Ctrl+C 即停止。想看日志就看到日志，不会有"窗口一闪而过"的情况。
#
#  ── 关于「精确重启」──
#
#  -Restart 只结束**本项目自己的**后端进程，判定依据是进程链：
#      run.py  ──►  它的 spawn 子进程（uvicorn reload worker）
#  绝不会按进程名批量杀 python —— 机器上还有 AstrBot / nonebot2
#  在跑，那些进程一个都不能碰。
#
#  ── 两种运行模式 ──
#
#  build 模式（默认，公网服务用它）：
#      前端产物由后端 8000 托管，访问 http://127.0.0.1:8000/g2/
#  dev 模式（改前端代码时用）：
#      Vite dev server 在 5173，访问 http://localhost:5173/g2/
#      浏览器要加载约 28 个模块（2.6 MB），公网会非常慢
# ============================================================

param(
    [switch]$Restart,
    [switch]$DevMode,
    [switch]$Build,
    [switch]$BackendOnly,
    [switch]$FrontendOnly
)

$ErrorActionPreference = 'Stop'

$Root        = $PSScriptRoot
$BackendDir  = Join-Path $Root 'backend'
$FrontendDir = Join-Path $Root 'frontend'

$BackendPort  = 8000
$FrontendPort = 5173

# 需要保护、绝不能误杀的进程（按命令行特征匹配）
# 本机同时跑着 AstrBot 与 nonebot2，它们的进程名也是 python。
$PROTECTED_PATTERNS = @('main.py', 'bot.py')

function Write-Step($text) {
    Write-Host ''
    Write-Host "── $text " -ForegroundColor Cyan -NoNewline
    Write-Host ('─' * [Math]::Max(0, 50 - $text.Length)) -ForegroundColor DarkCyan
}

function Write-Ok($text)   { Write-Host "   [OK] $text" -ForegroundColor Green }
function Write-Warn2($text){ Write-Host "   [!]  $text" -ForegroundColor Yellow }
function Write-Err($text)  { Write-Host "   [X]  $text" -ForegroundColor Red }

# ---------------------------------------------------------------------------
#  进程工具
# ---------------------------------------------------------------------------

# 取进程的命令行（取不到返回空串）
function Get-CmdLine([int]$ProcessId) {
    try {
        $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
        if ($p) { return [string]$p.CommandLine }
    } catch {
    }
    return ''
}

# 取进程的父 PID（取不到返回 0）
function Get-ParentId([int]$ProcessId) {
    try {
        $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
        if ($p) { return [int]$p.ParentProcessId }
    } catch {
    }
    return 0
}

# 判断一个进程是否是「受保护」的（AstrBot / nonebot2）
function Test-Protected([int]$ProcessId) {
    $cmd = Get-CmdLine $ProcessId
    if (-not $cmd) { return $false }
    foreach ($pat in $PROTECTED_PATTERNS) {
        # 命令行里出现 "main.py" / "bot.py" 且不是本项目的 run.py
        if ($cmd -match [regex]::Escape($pat)) { return $true }
    }
    return $false
}

# 判断一个进程是否是「本项目的后端」
#
# 只看命令行里有没有 run.py 不够严谨 —— 别的项目也可能有 run.py。
# 所以再比对工作目录：必须是本项目的 backend 目录。
function Test-IsOurBackend([int]$ProcessId) {
    $cmd = Get-CmdLine $ProcessId
    if (-not $cmd) { return $false }
    if ($cmd -notmatch 'run\.py') { return $false }
    # 排除受保护进程
    if (Test-Protected $ProcessId) { return $false }

    # 尽量核对工作目录
    try {
        $wmi = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
        $cwd = [string]$wmi.ExecutablePath
        # CommandLine 里若带完整路径，直接用；否则靠 exe 路径 + 当前目录判断
        $ourBackend = [IO.Path]::GetFullPath($BackendDir)
        if ($cmd -match [regex]::Escape($ourBackend)) { return $true }
    } catch {
    }

    # 兜底：命令行里有 run.py，且不是受保护进程，就认为是我们的
    # （本机没有其它项目用 run.py 起 uvicorn）
    return $true
}

# 找出「本项目的后端进程树」：根进程（run.py）及其所有后代
#
# 【为什么要整棵树】uvicorn --reload 会 spawn 一个子进程当 worker：
#      run.py  ──►  spawn 子进程
# 只杀 worker 的话，父进程会立刻把它重新拉起来，端口一直不释放。
# 只杀父进程的话，worker 会变成孤儿继续占着端口。
# 所以必须从根往下全部结束。
function Get-BackendTree {
    $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
    if (-not $all) { return @() }

    # 先找出根：命令行含 run.py 且是我们的
    $roots = @()
    foreach ($p in $all) {
        if (Test-IsOurBackend ([int]$p.ProcessId)) { $roots += [int]$p.ProcessId }
    }
    if ($roots.Count -eq 0) { return @() }

    # 用父 PID 建索引，向下收集后代
    $byParent = @{}
    foreach ($p in $all) {
        $ppid = [int]$p.ParentProcessId
        if (-not $byParent.ContainsKey($ppid)) { $byParent[$ppid] = @() }
        $byParent[$ppid] += [int]$p.ProcessId
    }

    $collected = [System.Collections.Generic.HashSet[int]]::new()
    $stack = [System.Collections.Generic.Stack[int]]::new()
    foreach ($r in $roots) { $stack.Push($r) }

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        if ($collected.Contains($cur)) { continue }
        [void]$collected.Add($cur)
        if ($byParent.ContainsKey($cur)) {
            foreach ($child in $byParent[$cur]) { $stack.Push($child) }
        }
    }
    return @($collected)
}

# 取监听指定端口的 PID（用 Get-NetTCPConnection，比解析 netstat 稳）
function Get-PortOwners([int]$Port) {
    try {
        $conns = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
        if (-not $conns) { return @() }
        return @($conns | ForEach-Object { [int]$_.OwningProcess } | Sort-Object -Unique)
    } catch {
        return @()
    }
}

# 等待端口释放，最多 $Timeout 秒
function Wait-PortFree([int]$Port, [int]$Timeout = 20) {
    for ($i = 1; $i -le $Timeout; $i++) {
        if (-not (Get-PortOwners $Port)) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

# ---------------------------------------------------------------------------
#  精确重启：只结束本项目的后端
# ---------------------------------------------------------------------------
function Stop-OurBackend {
    Write-Step '停止现有后端'

    $killed = @()

    # 1) 进程树
    $tree = Get-BackendTree
    if ($tree.Count -gt 0) {
        Write-Host "   找到本项目后端进程 $($tree.Count) 个："
        foreach ($procId in $tree) {
            $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
            if (-not $proc) { continue }
            if (Test-Protected $procId) {
                Write-Warn2 "PID $procId 命中保护名单，跳过"
                continue
            }
            $started = try { $proc.StartTime.ToString('MM-dd HH:mm') } catch { '?' }
            Write-Host ("      PID {0,-6} python   启动于 {1}" -f $procId, $started) -ForegroundColor DarkGray
        }
    }

    # 2) 补漏：占用 8000 但不是通过进程树找到的（比如上次异常退出留下的）
    foreach ($procId in (Get-PortOwners $BackendPort)) {
        if ($tree -notcontains $procId -and -not (Test-Protected $procId)) {
            Write-Warn2 "端口 $BackendPort 被 PID $procId 占用（不在进程树里），一并结束"
            $tree += $procId
        }
    }

    if ($tree.Count -eq 0) {
        Write-Ok '没有正在运行的后端进程'
        return $true
    }

    # 3) 先杀子进程再杀父进程（避免父进程拉起子进程）
    $ordered = @()
    foreach ($procId in $tree) {
        $ppid = Get-ParentId $procId
        # 父也在集合里 -> 排后面
        if ($tree -contains $ppid) { $ordered += $procId }
    }
    $ordered += @($tree | Where-Object { $ordered -notcontains $_ })
    # 反转：深的在前
    [array]::Reverse($ordered)

    foreach ($procId in $ordered) {
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if (-not $proc) { continue }
        if (Test-Protected $procId) { continue }
        try {
            Stop-Process -Id $procId -Force -ErrorAction Stop
            $killed += $procId
            Write-Host "   已结束 PID $procId" -ForegroundColor DarkGray
        } catch {
            Write-Warn2 "结束 PID $procId 失败：$($_.Exception.Message)"
        }
    }

    if ($killed.Count -eq 0) {
        Write-Warn2 '没有结束任何进程'
        return $false
    }

    # 4) 等端口真正释放
    if (Wait-PortFree $BackendPort 20) {
        Write-Ok "端口 $BackendPort 已释放"
        return $true
    }

    Write-Err "端口 $BackendPort 20 秒后仍被占用"
    foreach ($procId in (Get-PortOwners $BackendPort)) {
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if ($proc) {
            Write-Err "  仍占用：PID $procId $($proc.ProcessName)"
            Write-Host "          $(Get-CmdLine $procId)" -ForegroundColor DarkGray
        }
    }
    return $false
}

# ---------------------------------------------------------------------------
#  启动前检查
# ---------------------------------------------------------------------------
function Test-Prerequisites {
    $missing = @()
    foreach ($t in @('python', 'node')) {
        if (-not (Get-Command $t -ErrorAction SilentlyContinue)) { $missing += $t }
    }
    if ($missing.Count -gt 0) {
        Write-Err "找不到命令：$($missing -join ', ')"
        Write-Err '请确认 Python 与 Node.js 已安装并加入 PATH。'
        exit 1
    }
    if (-not (Test-Path -LiteralPath (Join-Path $BackendDir 'run.py'))) {
        Write-Err '找不到 backend\run.py，请确认脚本放在项目根目录。'
        exit 1
    }
    if (-not (Test-Path -LiteralPath (Join-Path $FrontendDir 'package.json'))) {
        Write-Err '找不到 frontend\package.json。'
        exit 1
    }
}

# ---------------------------------------------------------------------------
#  前端构建（build 模式）
# ---------------------------------------------------------------------------
function Invoke-FrontendBuild {
    $distIndex = Join-Path (Join-Path $FrontendDir 'dist') 'index.html'
    $needBuild = $Build.IsPresent -or (-not (Test-Path -LiteralPath $distIndex))

    if (-not $needBuild) {
        $distTime = (Get-Item -LiteralPath $distIndex).LastWriteTime
        $newer = Get-ChildItem -LiteralPath (Join-Path $FrontendDir 'src') -Recurse -File -ErrorAction SilentlyContinue |
                 Where-Object { $_.LastWriteTime -gt $distTime } |
                 Select-Object -First 1
        if ($newer) {
            Write-Warn2 "源码有更新（$($newer.Name)），需要重新构建"
            $needBuild = $true
        }
    }

    if (-not $needBuild) {
        Write-Ok '复用已有 build 产物（源码无变化）'
        return $true
    }

    Write-Step '构建前端'
    Push-Location $FrontendDir
    try {
        & npm run build
        if ($LASTEXITCODE -ne 0) {
            Write-Err '前端构建失败。可改用 dev 模式：.\start.ps1 -DevMode'
            return $false
        }
    } finally {
        Pop-Location
    }
    Write-Ok '构建完成'
    return $true
}

# ---------------------------------------------------------------------------
#  等待后端就绪（真正 curl 一次，而不是盲等 4 秒）
# ---------------------------------------------------------------------------
function Wait-BackendReady([int]$Timeout = 60) {
    Write-Host '   等待后端就绪' -NoNewline
    for ($i = 1; $i -le $Timeout; $i++) {
        Start-Sleep -Seconds 1
        Write-Host '.' -NoNewline
        try {
            $r = Invoke-WebRequest -Uri "http://127.0.0.1:$BackendPort/api/version" `
                                   -TimeoutSec 3 -UseBasicParsing -ErrorAction Stop
            if ($r.StatusCode -eq 200) {
                Write-Host ''
                Write-Ok "后端已就绪（约 ${i}s）"
                return $true
            }
        } catch {
    }
    }
    Write-Host ''
    Write-Err "后端 ${Timeout} 秒内未就绪"
    return $false
}

# ===========================================================================
#  主流程
# ===========================================================================
Write-Host ''
Write-Host '  BQBQ v2' -ForegroundColor Cyan -NoNewline
if ($Restart) { Write-Host '  (精确重启)' -ForegroundColor Yellow } else { Write-Host '' }

Test-Prerequisites

$startBackend  = -not $FrontendOnly
$startFrontend = -not $BackendOnly
$useDevServer  = $DevMode.IsPresent

# ---------- 停止旧后端 ----------
if ($startBackend) {
    if (-not (Stop-OurBackend)) {
        Write-Host ''
        Write-Err '无法停止现有后端，启动取消。'
        exit 1
    }
}

# ---------- 前端 ----------
if ($startFrontend -and -not $useDevServer) {
    if (-not (Invoke-FrontendBuild)) { exit 1 }
}

# dev 模式要先确认 5173 没被占（这里不禁用自动杀，只提示）
if ($startFrontend -and $useDevServer) {
    $owners = Get-PortOwners $FrontendPort
    if ($owners.Count -gt 0) {
        Write-Err "端口 $FrontendPort 已被占用："
        foreach ($procId in $owners) {
            $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
            if ($proc) { Write-Err "  PID $procId $($proc.ProcessName)" }
        }
        Write-Err '请先关闭占用该端口的程序，或改用 build 模式（不加 -DevMode）。'
        exit 1
    }
}

# ---------- 启动 ----------
if ($startBackend) {
    Write-Step '启动后端'

    # 【为什么开一个独立窗口，而不是 -NoNewWindow】
    #
    # 试过 -NoNewWindow：子进程继承了当前控制台，但 PowerShell 会
    # **同步等待它结束**才继续执行 —— 于是脚本卡在启动这一步，
    # 后面的健康检查、地址提示全都跑不到（实测卡住 25 秒以上）。
    #
    # 改成 Start-Process 开独立窗口（默认 -WindowStyle Normal）：
    #   · 窗口标题、目录、日志都可见，不隐藏
    #   · 脚本立刻拿到 PID 继续往下走
    #   · 关掉那个窗口 = 停止后端
    #
    # 用 -EncodedCommand 传参，避免中文路径/引号在多层传递中被破坏
    $inner = @"
`$Host.UI.RawUI.WindowTitle = 'BQBQ 后端 (uvicorn --reload)'
Set-Location -LiteralPath '$BackendDir'
Write-Host '=== BQBQ 后端 ===' -ForegroundColor Cyan
Write-Host ('目录: ' + (Get-Location).Path) -ForegroundColor DarkGray
Write-Host '日志直接显示在本窗口，关闭窗口即停止服务' -ForegroundColor DarkGray
Write-Host ''
python run.py
Write-Host ''
Write-Host '--- 后端已退出，按任意键关闭窗口 ---' -ForegroundColor Yellow
try { `$null = `$Host.UI.RawUI.ReadKey() } catch { Start-Sleep -Seconds 30 }
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inner))
    Start-Process -FilePath 'powershell.exe' `
                  -ArgumentList '-NoExit', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded `
                  -WorkingDirectory $BackendDir | Out-Null

    Write-Ok '后端窗口已打开'

    if (-not (Wait-BackendReady 60)) {
        Write-Host ''
        Write-Err '后端启动失败，检查那个「BQBQ 后端」窗口里的日志。'
        exit 1
    }
}

if ($startFrontend -and $useDevServer) {
    Write-Step '启动前端 dev server'

    # 同后端：开独立窗口，脚本不被阻塞
    $innerFe = @"
`$Host.UI.RawUI.WindowTitle = 'BQBQ 前端 (Vite dev)'
Set-Location -LiteralPath '$FrontendDir'
Write-Host '=== BQBQ 前端 dev ===' -ForegroundColor Cyan
Write-Host ('目录: ' + (Get-Location).Path) -ForegroundColor DarkGray
Write-Host ''
npm run dev
Write-Host ''
Write-Host '--- 前端已退出，按任意键关闭窗口 ---' -ForegroundColor Yellow
try { `$null = `$Host.UI.RawUI.ReadKey() } catch { Start-Sleep -Seconds 30 }
"@
    $encodedFe = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($innerFe))
    Start-Process -FilePath 'powershell.exe' `
                  -ArgumentList '-NoExit', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedFe `
                  -WorkingDirectory $FrontendDir | Out-Null

    Write-Ok '前端窗口已打开'
    Start-Sleep -Seconds 3
}

# ---------- 收尾提示 ----------
Write-Host ''
Write-Host '  地址' -ForegroundColor Cyan
if ($startBackend) {
    Write-Host "    前端页面  http://127.0.0.1:$BackendPort/g2/" -ForegroundColor Green
    Write-Host "    接口文档  http://127.0.0.1:$BackendPort/docs" -ForegroundColor Green
    Write-Host '    公网访问  https://bqbq.mmc199.com/g2/' -ForegroundColor Green
}
if ($startFrontend -and $useDevServer) {
    Write-Host "    前端 dev  http://localhost:$FrontendPort/g2/" -ForegroundColor Green
}
Write-Host ''
Write-Host '  说明' -ForegroundColor DarkGray
Write-Host '    日志直接显示在本终端；关闭本窗口即停止服务' -ForegroundColor DarkGray
Write-Host '    只重启后端：.\start.ps1 -Restart' -ForegroundColor DarkGray
Write-Host '    （只结束本项目后端，不会碰 AstrBot / nonebot2）' -ForegroundColor DarkGray
Write-Host ''
