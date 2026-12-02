# ibdata1-Mysql5.5-Clear

**Windows 老 MySQL 现场回收 `ibdata1` 的一体化工具**

把涨到几百 GB 的共享表空间真正还给操作系统——不是再写一篇「Dump → 删 ibdata1 → Import」教程，而是 **GUI + 分阶段脚本 + 断点续跑 + 回滚说明**，照着点就能干完。

[英文速览 / English](#english-overview) · [详细 RUNBOOK](RUNBOOK-mysql55-ibdata1.md)

---

## 痛点

MySQL 5.5 默认 `innodb_file_per_table=OFF` 时，所有 InnoDB 数据挤在一个 `ibdata1` 里：

- 删表、删库、清历史之后，**文件几乎不缩小**
- 盘满了，备份慢了，运维只能干瞪眼
- 网上步骤散落在 SO / 博客，**Windows 服务、my.ini 路径、半完成中断、导入时配置未生效** 这些坑全靠人肉记

本仓库把真实产线翻车经验固化成可交付工具。

---

## 30 秒上手

1. 把本仓库文件拷到目标机（或 `git clone`）
2. **右键 / 双击** [`start-gui.bat`](start-gui.bat)（自动 UAC 提权）
3. 启动后自动扫描：服务名、`MysqlBin`、`my.ini`、`datadir`、推荐 `DumpDir`
4. **一般只需填 root 密码**，然后按按钮：

```text
1 诊断 → 2 导出 → 3 重建 → 4 导入 → 5 校验 → 6 删旧目录
（可选）7 迁日志  ← 划好独立日志盘后再做
```

危险步骤会弹确认；下方实时打日志。

> 命令行党可直接跑 [`mysql55-reclaim-ibdata1.ps1`](mysql55-reclaim-ibdata1.ps1)，参数见 [RUNBOOK](RUNBOOK-mysql55-ibdata1.md)。

---

## 仓库文件

| 文件 | 作用 |
|------|------|
| [`start-gui.bat`](start-gui.bat) | 一键启动（自动管理员） |
| [`mysql55-reclaim-gui.ps1`](mysql55-reclaim-gui.ps1) | WinForms 图形界面 + 路径自动扫描 |
| [`mysql55-reclaim-ibdata1.ps1`](mysql55-reclaim-ibdata1.ps1) | 执行引擎：Diagnose / Dump / Rebuild / Import / MoveLogs / Verify |
| [`RUNBOOK-mysql55-ibdata1.md`](RUNBOOK-mysql55-ibdata1.md) | 完整操作手册、时间窗、回滚步骤 |

---

## 为什么不是「又一个 dump 脚本」

| 能力 | 常见教程 / bash | 本工具 |
|------|-----------------|--------|
| Windows 服务启停 + UAC | 少 | 内置 |
| 自动找 `bin` / `my.ini` / 空闲盘 | 无 | GUI 扫描 |
| 分阶段、可确认、可停机外先 Dump | 多为一把梭 | 七步流水线 |
| Rebuild 中途失败后续跑 | 几乎没有 | 检测 `data_old` 自动续跑 |
| `my.ini` 填成目录 / CR-only 粘行 | 现场常见翻车 | 自动补全、ANSI+CRLF、写后校验 |
| Import 前强制 `innodb_file_per_table=ON` | 靠人记 | 断言失败直接停 |
| 大 dump 完整性 | 弱 | 读文件尾 `Dump completed on` |
| 日志盘迁移（redo / binlog / error / slow） | 另写文档 | `MoveLogs` 阶段 |
| 回滚指引 | 口头 | 生成 `ROLLBACK.txt` |

流程本质仍是业界标准：

```text
Dump → 停库移走旧 datadir → 启库生成新小 ibdata1 → Import → 校验 → 再删备份
```

差异在于：**按 Windows 5.5 现场把坑填平了。**

---

## 适用 / 不适用

**适用**

- Windows 上的 MySQL ≈ **5.5**（同类老环境思路可参考）
- `ibdata1` 已膨胀到数百 GB，需要**真正释放磁盘**
- 能接受重建 + 导入的停机窗口（导出可提前做）

**不适用 / 请先评估**

- 已是 `innodb_file_per_table=ON` 且主要是单表 `.ibd` 膨胀（那是另一类问题）
- 强依赖主从复制、极短 RPO 且未做切换预案
- MySQL 8+ / 纯 Linux 生产（请用对应生态工具；本仓库专注 Windows 老库）

---

## 安全提醒

- Rebuild / 启停服务 / 删旧目录需要 **管理员权限**
- **确认业务正常前，不要删 `OldData` 备份目录**
- 密码仅用于本机 `mysql.exe` 调用；请在可信机器上操作
- 首次建议在测试机或副本上走通一遍

---

## 典型时间窗（约 100–200GB 有效数据）

| 步骤 | 粗估 |
|------|------|
| Dump | 0.5–1.5 h（可在停机前完成） |
| Rebuild 移文件 | 0.2–1 h（同盘改名快） |
| Import | 0.5–1.5 h |

完整步骤、参数示例与回滚见 → **[RUNBOOK-mysql55-ibdata1.md](RUNBOOK-mysql55-ibdata1.md)**

---

## 永久建议（做完之后）

1. 保持 `innodb_file_per_table=1`
2. 控制 `expire_logs_days`，避免 binlog 再次撑爆盘
3. 有条件就把 redo / binlog / error / slow 放到独立日志盘（工具第 7 步）

---

## Star / 分享

如果你也在 concurrent 维护 Windows 上的老 MySQL，盘被 `ibdata1` 吃光过——给个 **Star**，让后来人少踩坑。

Issue / PR 欢迎：路径扫描边界、5.6/5.7 Windows 适配、文案与 RUNBOOK 补强。

---

## English Overview

**One-stop Windows toolkit to reclaim a bloated MySQL 5.5 `ibdata1`.**

`ibdata1` does not shrink in place. The only reliable fix is dump → move the old datadir aside → let MySQL create a fresh small `ibdata1` → import → verify. This project turns that into:

- A **GUI** (`start-gui.bat`) with auto-discovery of service / bin / `my.ini` / free disks
- A **phased PowerShell engine** with confirmations, mid-rebuild resume, `file_per_table` guards, dump-tail checks, log-disk migration, and `ROLLBACK.txt`
- A Chinese **RUNBOOK** written from real production failures (wrong `my.ini` path, CR-only line glue, import with `file_per_table` still OFF, etc.)

Not a generic MySQL Swiss Army knife — a **field tool for Windows + MySQL ~5.5 shared tablespace reclaim**.

```bat
start-gui.bat
```

Then: Diagnose → Dump → Rebuild → Import → Verify → Delete old backup → (optional) Move logs.

---

## License

现场运维工具，按需使用。提交 Issue 前请先读完 RUNBOOK 中的风险与回滚章节。若你需要明确开源协议（MIT / Apache-2.0），可开 Issue 说明使用场景。
