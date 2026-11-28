# 官方开奖数据同步（DATA-SYNC）

> 本文说明「时光选彩」线上官方开奖数据的取数通道、根因结论与日常运维操作。
> 结论先行：**取数只能在国内出口 IP 上执行**——生产服务器与 GitHub Actions runner 都被官方站点 WAF 按 IP 拦截。

## 1. 现象与根因

线上容器每天 21:35 定时拉取，7 个彩种全部报错：

| 彩种 | 官方站点 | 服务器侧返回 |
| --- | --- | --- |
| 双色球 / 福彩3D / 快乐8 / 七乐彩 | `www.cwl.gov.cn` | 403（网宿云安全平台：检测到访问行为异常） |
| 超级大乐透 / 排列3 / 排列5 | `webapi.sporttery.cn` | 567（腾讯云 EO 拦截页） |

已核实的事实（按顺序排除）：

1. 服务器请求官网**首页**也返回 403，不只是接口，说明拦截发生在 IP 层，早于业务逻辑；
2. 补齐浏览器 UA、`Referer`、`X-Requested-With`、`Origin`，或先请求首页拿 Cookie 再带 Cookie 请求接口，全部仍为 403 / 567，无法绕过；
3. 本机（深圳家宽/办公网）直连两个官网返回 200，能正常拉取 30～60 期；
4. GitHub Actions runner 的探测步骤 4 秒内结束（不是 20 秒超时的网络不通），随后拉取步骤在 79 秒后失败——说明 runner 收到的是**服务端的快速拒绝响应**，与服务器侧同构，属境外机房 IP 被拦。

结论：这不是请求头或代码问题，也不是网络不通，而是**出口 IP 无可访问性**。任何境外或机房 IP 节点（含 GitHub runner、香港服务器）都不适合做取数节点。

## 2. 当前数据流

```
[国内出口机器：本机 Windows]
   ① backend/scripts/fetch_to_csv.py  →  data/history_sync.csv（7 彩种 × 60 期）
   ② scp → 服务器 /opt/shiguang/deploy/sync/history_sync.csv
   ③ docker cp + import_history.py --csv  →  Postgres 幂等 upsert（按 game_code+issue 唯一键）
   ④ 校验：CSV 各彩种最新期号 == 线上 /api/data/status 的 latest_issue
```

- 调度：Windows 计划任务 `Shiguang-Lottery-DataSync`，每天 **22:05**，勾选「错过计划后尽快启动」（`StartWhenAvailable`），电脑当天关机则下次登录后自动补跑。
- 服务器侧已关闭容器内无效拉取：`/opt/shiguang/deploy/.env` 中 `AUTO_FETCH_ENABLED=false`（重启/重建容器后读入，已在容器内确认 `auto_fetch_enabled=False`）。
- GitHub Actions `官方数据同步` 改为**探测门禁**：先探测两个官网状态码并写入 Step Summary；200 才继续拉取推送，403/567 则跳过并保持运行成功，不产生失败告警。官方一旦对 runner 放开 IP，无需改代码即可自动恢复全自动链路。

## 3. 日常运维

| 场景 | 操作 |
| --- | --- |
| 查看今日同步日志 | `Get-Content logs\data-sync\$(Get-Date -Format yyyy-MM-dd).log -Tail 30 -Encoding utf8` |
| 查看任务状态 | `Get-ScheduledTaskInfo -TaskName "Shiguang-Lottery-DataSync"`（`LastTaskResult=0` 为成功） |
| 手动补数（漏了几天） | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File ops\sync-official-data.ps1 -Pages 3` |
| 只测通路、不写数据 | 同上加 `-WhatIfFetch` |
| 立即跑一次任务 | `Start-ScheduledTask -TaskName "Shiguang-Lottery-DataSync"` |
| 改执行时间 | `powershell.exe -File ops\register-sync-task.ps1 -Time "22:30"` |
| 停用调度 | `powershell.exe -File ops\register-sync-task.ps1 -Remove` |
| 确认线上最新期号 | `curl https://lottery.aldus.cn/api/data/status` |

脚本行为：失败重试 3 次（间隔 60 秒）；每次尝试都是「拉取→上传→导入」整链重跑，因导入幂等，重跑不会产生重复或脏数据；任何异常都会写入日志并返回非 0 退出码，不会静默失败。

## 4. 已知限制与升级路径

- **本机关机会导致当天数据滞后**：靠 `StartWhenAvailable` 在下次登录时补跑，取 60 期足以覆盖两周内缺口；如果连续关机超过 30 天，需要手动 `-Pages 3` 以上补量。
- 若要 7×24 完全自主，无需改动取数逻辑：把 `backend/scripts/fetch_to_csv.py` + `ops/sync-official-data.ps1` 搬到一台**国内出口**的轻量云服务器（约 30～50 元/月），用 cron 每天 22:05 执行，即可脱离本机开关机状态；服务器侧脚本与密钥配置不变。
- 若将来官方解除 IP 限制（FAQ：`AUTO_FETCH_ENABLED` 重新设为 `true` 并重建 backend 容器），可退回由服务器容器自己拉取，本方案保留不动即可。

## 5. 相关文件

| 文件 | 作用 |
| --- | --- |
| `backend/scripts/fetch_to_csv.py` | 官方接口 → CSV，不依赖数据库，仅需 httpx |
| `backend/scripts/import_history.py` | CSV → Postgres 幂等 upsert（容器内执行） |
| `ops/sync-official-data.ps1` | 本机同步入口（拉取 + 上传 + 导入 + 校验 + 重试 + 日志） |
| `ops/register-sync-task.ps1` | 注册/修改/删除 Windows 计划任务 |
| `.github/workflows/data-sync.yml` | 探测门禁的备用链路（runner 可达时自动启用） |
