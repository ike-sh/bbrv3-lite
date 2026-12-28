# bbrv3-lite v8.0.10 — Hyper-V / MQ Compatibility Fix

[v8.0.10](https://github.com/ike-sh/bbrv3-lite/releases/tag/v8.0.10) 于 2026-12-28 发布，修复部分 Debian / Ubuntu 主机在安装或刷新 BBR + FQ 时被 MQ 队列检查误拦截的问题。没有新增命令、驱动模式、常驻服务或运行时依赖。

## 哪些机器会受益

例如，Hyper-V 的 `hv_netvsc` 可以同时呈现 1 个活动 TX、1 个可见叶子和 64 个 MQ Class。v8.0.9 会拒绝这种网卡。现在工具会核对 `tx-0`、`parent :1`、全部 Class 以及 `ip -d link` 提供的 `numtxqueues`。满足条件时，菜单 2 和 `bbr install` 可以正常应用 root FQ。自动调优、HTB + FQ、逐网卡管理和开机应用共用这些检查。

- `bbr doctor` 对 MQ 接口显示驱动、活动 TX、可见叶子、Class 总数、非活动数及分配容量。缺少独立容量证据时只接受完整等量映射。
- 保留首次基线中的全部 qdisc、Class 和 sysctl。新增 MQ 证据，不改写旧版有效基线。回滚与恢复前复核身份、队列和外部 filter，再由内核重新建立隐式 `0:` 队列。
- 缺失或重复映射、显式非活动 leaf、未知层级、无法安全重放的自定义频带参数及采集漂移仍会中止操作。不可通过手动替换 root 来消除这些检查。
- 调优模型、测速、带宽计算、XanMod、DNS、IPv6、路由、Offload 和持久化服务结构保持原样。

## 实机验证范围

一台 Debian 13、XanMod 6.18.71、`hv_netvsc` 的 Hyper-V VPS 已通过首次安装、重复安装和整机重启验收。开机日志确认 1 个活动 TX、1 个可见叶子和 64 个 MQ Class。服务自动应用 root FQ，两项 verify 和首装基线校验均通过。恢复与卸载已在独立 Linux 测试环境通过，同驱动 Hyper-V 副本尚未实测。

## 升级与回退

发布附件为 [net-tcp-tune.sh](https://github.com/ike-sh/bbrv3-lite/releases/download/v8.0.10/net-tcp-tune.sh)、[install-alias.sh](https://github.com/ike-sh/bbrv3-lite/releases/download/v8.0.10/install-alias.sh) 和 [SHA256SUMS](https://github.com/ike-sh/bbrv3-lite/releases/download/v8.0.10/SHA256SUMS)。下载到同一目录后运行 `sha256sum -c SHA256SUMS`，确认两个脚本均为 OK。

已有可信基线请保留，使用 `bbr baseline info` 检查。若当前由独立服务维持手工 root FQ，请先参照[生产迁移和验收方案](https://github.com/ike-sh/bbrv3-lite/blob/v8.0.10/docs/v8.0.10-hyperv-acceptance.md)在副本上确认冷启动 MQ，避免把临时 FQ 固化到首次基线。

需要回退时，先使用本版 `bbr restore` 或普通 `bbr uninstall` 恢复并验证，再考虑切回旧版。v8.0.9 无法处理扩展 MQ 基线。回滚失败须保留状态目录、事务快照及日志，暂停写入。不要清空基线后重装。

[技术依据、测试结果和限制](https://github.com/ike-sh/bbrv3-lite/blob/v8.0.10/docs/v8.0.10-hyperv-mq-compatibility-report.md) · [变更记录](https://github.com/ike-sh/bbrv3-lite/blob/v8.0.10/CHANGELOG.md) · [对比 v8.0.9](https://github.com/ike-sh/bbrv3-lite/compare/v8.0.9...v8.0.10)
