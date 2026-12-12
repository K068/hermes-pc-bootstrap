
<#
.SYNOPSIS
    Hermes PC 一键部署：ssh 服务、开机自启、休眠/睡眠计划、电源策略。
.DESCRIPTION
    在 PC 上以管理员身份运行。会创建 C:\ProgramData\Hermes\ 下的常驻脚本与两个计划任务。
    认证脚本请放到 C:\ProgramData\Hermes\auth.ps1（没有就跳过）。
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File deploy_pc.ps1
#>
[CmdletBinding()]
param(
    [int]$HoldMinutes = 0,
    [string]$HibernateAt = '22:50',
    [int]$SleepAfterMinutes = 20,
    [int]$PollIntervalMinutes = 30
)

$ErrorActionPreference = 'Stop'
trap {
    Write-Host ""
    Write-Host ("[FAILED] " + $_.Exception.Message) -ForegroundColor Red
    Write-Host ("          at line " + $_.InvocationInfo.ScriptLineNumber) -ForegroundColor DarkGray
    Read-Host "按回车关闭"
    exit 1
}

$Root = 'C:\ProgramData\Hermes'
$BootScript = Join-Path $Root 'pc_boot.ps1'

function Write-Step([string]$Text) { Write-Host ("[*] " + $Text) -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host ("    OK  " + $Text) -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host ("    !!  " + $Text) -ForegroundColor Yellow }

# ---------- 1. 提权 ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "需要管理员权限，正在重新启动..." -ForegroundColor Yellow
    $argsLine = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -HoldMinutes $HoldMinutes -HibernateAt $HibernateAt -SleepAfterMinutes $SleepAfterMinutes"
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argsLine -Verb RunAs
    exit 0
}

Write-Host ""
Write-Host "===== Hermes PC 一键部署 =====" -ForegroundColor White
Write-Host ""

# ---------- 2. 目录 ----------
Write-Step "创建目录 $Root"
New-Item -ItemType Directory -Path $Root -Force | Out-Null
Write-Ok $Root

# ---------- 3. 开启休眠 ----------
Write-Step "开启休眠（powercfg /h on）"
& powercfg.exe /h on
if ($LASTEXITCODE -ne 0) { Write-Warn "powercfg /h on 返回 $LASTEXITCODE（可能已被组策略接管）" }
$hiber = (& powercfg.exe /a) -join "`n"
if ($hiber -match '休眠|Hibernate') { Write-Ok "休眠可用" } else { Write-Warn "休眠状态未确认，请手动执行 powercfg /a 查看" }

# ---------- 4. OpenSSH Server ----------
Write-Step "检查 OpenSSH Server"
$sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
if (-not $sshd) {
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue
    if ($cap -and $cap.State -ne 'Installed') {
        Write-Host "    安装 OpenSSH.Server ..."
        Add-WindowsCapability -Online -Name $cap.Name | Out-Null
    }
    $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
}
if (-not $sshd) { throw "OpenSSH Server 安装失败" }
Set-Service -Name sshd -StartupType Automatic
if ($sshd.Status -ne 'Running') { Start-Service -Name sshd }
Write-Ok ("sshd " + (Get-Service sshd).Status)

# 防火墙放行 22（规则已存在则跳过）
$fw = Get-NetFirewallRule -DisplayName 'Hermes SSH 22' -ErrorAction SilentlyContinue
if (-not $fw) {
    New-NetFirewallRule -DisplayName 'Hermes SSH 22' -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow | Out-Null
    Write-Ok "已添加防火墙规则 Hermes SSH 22"
} else {
    Write-Ok "防火墙规则已存在"
}

# ---------- 5. 写入常驻脚本 ----------
Write-Step "写入 $BootScript"
$pollContent = @'
# Hermes PC 周期微醒（每 30 分钟醒 2 分钟，供 hub 抓任务窗口）
$ErrorActionPreference = 'Continue'
$Root = 'C:\ProgramData\Hermes'
$LogPath = Join-Path $Root 'poll.log'

function Write-Log([string]$Message) {
    Add-Content -LiteralPath $LogPath -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
}

function Get-ActiveSshCount {
    return (Get-NetTCPConnection -LocalPort 22 -State Established -ErrorAction SilentlyContinue | Measure-Object).Count
}

# 用户正在用这台机器：什么都不做
if (Get-Process -Name explorer -ErrorAction SilentlyContinue) { exit 0 }

# 没网就补认证
if (-not (Test-Connection -ComputerName 223.5.5.5 -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
    $AuthScript = Join-Path $Root 'auth.ps1'
    if (Test-Path -LiteralPath $AuthScript) {
        try { & $AuthScript *> (Join-Path $Root 'auth.log'); Write-Log "auth rerun exit=$LASTEXITCODE" }
        catch { Write-Log ("auth failed: " + $_.Exception.Message) }
    }
}

# 唤醒窗口：最多 20 分钟，连续 60 秒无 ssh 才走
& powercfg.exe /change standby-timeout-ac 0 | Out-Null
$start = Get-Date
$idle = 0
while (((Get-Date) - $start).TotalMinutes -lt 20) {
    if ((Get-ActiveSshCount) -gt 0) { $idle = 0 } else { $idle += 30 }
    if ($idle -ge 60) { break }
    Start-Sleep -Seconds 30
}
& powercfg.exe /change standby-timeout-ac 20 | Out-Null
Write-Log "window closed, sleeping"
& rundll32.exe powrprof.dll,SetSuspendState 0,1,0
'@

$bootContent = @'
# Hermes PC 常驻脚本（由 deploy_pc.ps1 生成，开机自动运行）
# 设计前提：PC 来电即开机，此时人不在这台机器前，所以认证完成后直接回睡。
$ErrorActionPreference = 'Continue'
$Root = 'C:\ProgramData\Hermes'
$LogPath = Join-Path $Root 'boot.log'

function Write-Log([string]$Message) {
    $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
}

function Get-ActiveSshCount {
    return (Get-NetTCPConnection -LocalPort 22 -State Established -ErrorAction SilentlyContinue | Measure-Object).Count
}

Write-Log "=== boot watcher start ==="

# 1. 等网络（最多 5 分钟）
$net = $false
for ($i = 0; $i -lt 60; $i++) {
    if (Test-Connection -ComputerName 223.5.5.5 -Count 1 -Quiet -ErrorAction SilentlyContinue) { $net = $true; break }
    Start-Sleep -Seconds 5
}
Write-Log "network=$net"

# 2. 校园网认证（存在才跑）
$AuthScript = Join-Path $Root 'auth.ps1'
if (Test-Path -LiteralPath $AuthScript) {
    try {
        Write-Log "auth: start"
        & $AuthScript *> (Join-Path $Root 'auth.log')
        Write-Log "auth: exit=$LASTEXITCODE"
    } catch {
        Write-Log ("auth: failed " + $_.Exception.Message)
    }
} else {
    Write-Log "auth: no auth.ps1, skipped"
}

# 2b. 上报局域网地址与 MAC（供 Mac 发 WoL）
try {
    $lanIp = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object { $_.IPAddress -match '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' } |
              Select-Object -First 1).IPAddress
    $macAddr = (Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1).MacAddress
    if ($lanIp -and $macAddr) {
        $body = @{ host = $env:COMPUTERNAME; lan_ip = $lanIp; mac = $macAddr; ts = (Get-Date -Format o) } | ConvertTo-Json -Compress
        Invoke-RestMethod -Uri 'http://100.125.133.85:8123/report' -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 10 | Out-Null
        Write-Log "report lan_ip=$lanIp mac=$macAddr"
    } else {
        Write-Log "report skipped: missing lan ip or mac"
    }
} catch {
    Write-Log ("report failed: " + $_.Exception.Message)
}

Start-Sleep -Seconds 5

# 3. 可选监听窗口：默认 0 = 认证完直接睡。设 HERMES_HOLD_MINUTES 才有窗口。
$HoldMinutes = 0
if ($env:HERMES_HOLD_MINUTES) { [int]::TryParse($env:HERMES_HOLD_MINUTES, [ref]$HoldMinutes) | Out-Null }

if ($HoldMinutes -gt 0) {
    & powercfg.exe /change standby-timeout-ac 0 | Out-Null
    $deadline = (Get-Date).AddMinutes($HoldMinutes)
    Write-Log "hold window until $($deadline.ToString('HH:mm:ss'))"
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 30
        $est = Get-ActiveSshCount
        if ($est -gt 0) {
            $deadline = (Get-Date).AddMinutes(5)
            Write-Log "active ssh=$est, extend to $($deadline.ToString('HH:mm:ss'))"
        }
    }
    & powercfg.exe /change standby-timeout-ac 20 | Out-Null
}

# 4. 回睡前看一眼：万一这是用户自己按的开机键（人就在跟前），别把人家的屏幕睡掉
#    来电自启时不会有 explorer，所以这一步只是 60 秒保险，不是监听窗口。
Start-Sleep -Seconds 60
if (Get-Process -Name explorer -ErrorAction SilentlyContinue) {
    Write-Log "user session present, skip sleep"
    exit 0
}
if ((Get-ActiveSshCount) -gt 0) {
    Write-Log "ssh session in flight, skip sleep (trigger sleep later via pc_ops)"
    exit 0
}

# 5. 回睡
Write-Log "sleeping"
& rundll32.exe powrprof.dll,SetSuspendState 0,1,0
'@
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText($BootScript, $bootContent, $utf8Bom)
Write-Ok ("pc_boot.ps1  " + (Get-Item $BootScript).Length + " bytes")

$PollScript = Join-Path $Root 'pc_poll.ps1'
[System.IO.File]::WriteAllText($PollScript, $pollContent, $utf8Bom)
Write-Ok ("pc_poll.ps1  " + (Get-Item $PollScript).Length + " bytes")

# ---------- 6. 计划任务：开机运行 ----------
Write-Step "注册计划任务 Hermes-PC-Boot（开机 30 秒后）"
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ("-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$BootScript`"")
$trigger = New-ScheduledTaskTrigger -AtStartup
$trigger.Delay = 'PT30S'
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2)
Register-ScheduledTask -TaskName 'Hermes-PC-Boot' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Write-Ok "Hermes-PC-Boot 已注册"

# ---------- 7. 计划任务：夜间休眠 ----------
Write-Step "注册计划任务 Hermes-PC-Night（每天 $HibernateAt 休眠）"
$action2 = New-ScheduledTaskAction -Execute 'shutdown.exe' -Argument '/h'
$trigger2 = New-ScheduledTaskTrigger -Daily -At $HibernateAt
$settings2 = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -WakeToRun -StartWhenAvailable
Register-ScheduledTask -TaskName 'Hermes-PC-Night' -Action $action2 -Trigger $trigger2 -Principal $principal -Settings $settings2 -Force | Out-Null
Write-Ok "Hermes-PC-Night 已注册"

# ---------- 7b. 计划任务：周期微醒 ----------
Write-Step "注册计划任务 Hermes-PC-Poll（每 $PollIntervalMinutes 分钟唤醒一次）"
$action3 = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ("-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PollScript`"")
$trigger3 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes $PollIntervalMinutes) -RepetitionDuration (New-TimeSpan -Days 3650)
$settings3 = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -WakeToRun -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
Register-ScheduledTask -TaskName 'Hermes-PC-Poll' -Action $action3 -Trigger $trigger3 -Principal $principal -Settings $settings3 -Force | Out-Null
Write-Ok "Hermes-PC-Poll 已注册"

# ---------- 8. 电源策略 ----------
Write-Step "配置电源策略"
& powercfg.exe /change standby-timeout-ac $SleepAfterMinutes
& powercfg.exe /change hibernate-timeout-ac 0
& powercfg.exe /change monitor-timeout-ac 10
& powercfg.exe /change disk-timeout-ac 0
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -Value 0 -Type DWord
Write-Ok ("待机 " + $SleepAfterMinutes + " 分钟 / 休眠关闭 / 显示器 10 分钟 / 快速启动已关闭")

# 允许唤醒定时器（笔记本/部分主板需要）
$sub = '2a737441-1930-4402-8d77-b2bebba308a3'
$set = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
& powercfg.exe /setacvalueindex SCHEME_CURRENT $sub $set 1 | Out-Null
& powercfg.exe /setactive SCHEME_CURRENT | Out-Null
Write-Ok "已允许唤醒定时器"

# ---------- 9. 回读 ----------
Write-Step "回读验证"
Get-ScheduledTask -TaskName 'Hermes-PC-Boot','Hermes-PC-Night','Hermes-PC-Poll' |
    Select-Object TaskName, State |
    ForEach-Object { Write-Host ("    " + $_.TaskName + " = " + $_.State) }
Write-Host ("    pc_boot.ps1 exists = " + (Test-Path -LiteralPath $BootScript)) -ForegroundColor Green
Write-Host ("    auth.ps1 exists    = " + (Test-Path -LiteralPath (Join-Path $Root 'auth.ps1'))) -ForegroundColor Gray

Write-Host ""
Write-Host "===== 完成 =====" -ForegroundColor White
Write-Host ""
Write-Host "还需要你手动做两件事：" -ForegroundColor Yellow
Write-Host "  1) 校园网认证脚本放到 C:\ProgramData\Hermes\auth.ps1（没有就跳过）"
Write-Host "  2) 进 BIOS 改三项："
Write-Host "     高级模式 > 高级 > 电源管理设置"
Write-Host "       - 交流电源恢复后处理 = 开机"
Write-Host "       - EUP 功能 = 禁用"
Write-Host "     启动 > 快速启动 = 禁用"
Write-Host ""
Write-Host "日志：C:\ProgramData\Hermes\boot.log" -ForegroundColor DarkGray
Write-Host ""
Read-Host "按回车关闭"
