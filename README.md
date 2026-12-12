# hermes-pc-bootstrap

Hermes 的 Windows PC 一键部署脚本（SSH 常驻 + 开机自启 + 夜间休眠）。

## 用法

在 PC 上以普通用户打开 PowerShell，执行：

```powershell
iwr https://cdn.jsdelivr.net/gh/K068/hermes-pc-bootstrap@main/deploy_pc.ps1 -OutFile $env:TEMP\deploy_pc.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File $env:TEMP\deploy_pc.ps1
```

如果 jsDelivr 不通：

```powershell
iwr https://raw.githubusercontent.com/K068/hermes-pc-bootstrap/main/deploy_pc.ps1 -OutFile $env:TEMP\deploy_pc.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File $env:TEMP\deploy_pc.ps1
```

脚本会自动提权，然后：

1. 开启休眠（`powercfg /h on`）
2. 安装/启动 OpenSSH Server，设为自动，放行 22 端口
3. 写入 `C:\ProgramData\Hermes\pc_boot.ps1`（开机自启的常驻监视器）
4. 注册计划任务 `Hermes-PC-Boot`（开机 30 秒后）与 `Hermes-PC-Night`（每天 22:50 休眠）
5. 配置电源策略：待机 20 分钟、关闭快速启动、允许唤醒定时器

## 行为

开机（来电自启）→ 等网络 → 跑认证 → **直接回睡**。不设监听窗口，省电优先。

睡眠前有两道保险：用户已登录（explorer 在跑）→ 不睡；有 SSH 连接进行中 → 不睡。

需要给远程留窗口时，注册计划任务时加环境变量 `HERMES_HOLD_MINUTES=10`，或在 `C:\ProgramData\Hermes\pc_boot.ps1` 里改默认值。

## 可选

把校园网认证脚本放到 `C:\ProgramData\Hermes\auth.ps1`，开机时会自动执行。

## BIOS 需要手动设置（七彩虹）

高级模式 → 高级 → 电源管理设置：

- 交流电源恢复后处理 = **开机**
- EUP 功能 = **禁用**

启动 → 快速启动 = **禁用**

## 日志

`C:\ProgramData\Hermes\boot.log`
