# MySQL 5.5 · ibdata1 回收 + 日志分盘 RUNBOOK

适用：目标机 MySQL ≈ 5.5，`ibdata1` 涨到数百 GB。  
**推荐用图形界面**；命令行脚本仍可用。

## 图形界面（推荐）

同目录文件：

| 文件 | 作用 |
|------|------|
| [`start-gui.bat`](start-gui.bat) | 双击启动界面 |
| [`mysql55-reclaim-gui.ps1`](mysql55-reclaim-gui.ps1) | 界面 |
| [`mysql55-reclaim-ibdata1.ps1`](mysql55-reclaim-ibdata1.ps1) | 实际执行引擎 |

1. 把整个 `mysql` 文件夹拷到目标机  
2. 双击 `start-gui.bat`（会自动 UAC 提权）  
3. 启动后**自动扫描**服务 / MysqlBin / my.ini / datadir / DumpDir / OldData；一般**只需填密码**（不对可点「重新扫描」）  
4. 按按钮顺序：**1 诊断 → 2 导出 → 3 重建 → 4 导入 → 5 校验 → 6 删旧目录**  
5. 有独立日志盘后再点 **7 迁日志**

危险步骤会弹确认框；日志显示在窗口下方。

### 常见翻车（已在脚本里加固）

| 现象 | 原因 | 脚本行为 |
|------|------|----------|
| 无法停止/启动 MySQL55 服务 | 非管理员 | `start-gui.bat` 自提权；Rebuild 开头断言管理员 |
| `Get-Content` 访问被拒绝 / 备份成 `Server 5.5.bak_*` 目录 | my.ini 只填了**文件夹** | 自动补全为 `...\my.ini`；拒绝把目录当文件读写 |
| Rebuild 改名成功后改 ini 失败，再点 3 报「备份目标已存在」 | 半完成状态无续跑 | 检测到 `data_old` 已在且新 datadir 无 ibdata1 → **自动续跑** |
| 导入后 `innodb_file_per_table=OFF`、无 `.ibd` | 配置未生效就导入 | Import **开始前强制要求 ON**，否则直接失败 |
| 手工改 my.ini 后行粘在一起 / 服务起不来 | CR-only 换行损坏 | `Set-IniKey` 用 ANSI+CRLF 写入并校验；丢弃损坏行 |

**my.ini 正确示例：** `C:\ProgramData\MySQL\MySQL Server 5.5\my.ini`  
**错误示例：** `C:\ProgramData\MySQL\MySQL Server 5.5`（少了 `\my.ini`）

## 为什么必须导出重建

`ibdata1` **不能原地缩小**。删表后「空洞」仍留在文件里，只有：

`Dump → 停库移走旧 datadir → 启库生成新 ibdata1 → Import`

才能把空间还给操作系统。

## 总流程

```text
A. 不停库删历史数据（有效数据尽量小）
B. 诊断 → 导出 →（停机）重建 → 导入 → 校验 → 删 data_old
C. （可选）划 ~100GB 日志盘 → 迁日志
```

停机窗口主要在 **重建 + 导入**。导出可在停机前做完。

---

## 阶段 A：手工瘦身（不停库）

1. 查各库体积，删可丢的历史库/表/分区，目标 **100–200GB 有效数据**。
2. 注意：此阶段 **`ibdata1` 文件几乎不缩小**，只是让后面 Dump/Import 更快。

```powershell
cd <脚本目录>
.\mysql55-reclaim-ibdata1.ps1 -Phase Diagnose `
  -MysqlBin "C:\Program Files\MySQL\MySQL Server 5.5\bin" `
  -DefaultsFile "C:\ProgramData\MySQL\MySQL Server 5.5\my.ini" `
  -ServiceName MySQL55 `
  -User root -Password "你的密码"
```

按实际修改 `-MysqlBin` / `-DefaultsFile` / `-ServiceName`。

---

## 阶段 B：回收 ibdata1

### B1. Dump（可在停机前）

`DumpDir` 必须在 **空闲足够** 的盘（建议 ≥ 预计 dump × 1.2），且尽量 **不要** 和 datadir 挤同一快满的盘。

```powershell
.\mysql55-reclaim-ibdata1.ps1 -Phase Dump `
  -MysqlBin "C:\Program Files\MySQL\MySQL Server 5.5\bin" `
  -ServiceName MySQL55 `
  -User root -Password "你的密码" `
  -DumpDir "E:\mysql_dump" `
  -PerSchema
```

- `-PerSchema`：按库拆分，大库更稳、失败好重跑。  
- 成功后会生成 `DumpDir\LATEST_MANIFEST.txt`。  
- 确认各 `.sql` 末尾有 `Dump completed on`。

### B2. Rebuild（停机 · 危险）

会 **Stop 服务**，把 datadir 内容移到备份目录，改 `my.ini` 打开 `innodb_file_per_table=1`，再启动生成新的小 `ibdata1`。

```powershell
.\mysql55-reclaim-ibdata1.ps1 -Phase Rebuild `
  -MysqlBin "C:\Program Files\MySQL\MySQL Server 5.5\bin" `
  -DefaultsFile "C:\ProgramData\MySQL\MySQL Server 5.5\my.ini" `
  -ServiceName MySQL55 `
  -User root -Password "你的密码" `
  -DumpDir "E:\mysql_dump" `
  -OldDataBackupDir "E:\mysql_data_old_20251123"
```

- 需输入 `REBUILD` 以及服务名两次确认。  
- 同盘极速改名可用：`-RenameDatadirInsteadOfCopy`（要求备份目录与 datadir **同一父目录**）。  
- 回滚说明写入：`DumpDir\ROLLBACK.txt`。

### B3. Import

```powershell
.\mysql55-reclaim-ibdata1.ps1 -Phase Import `
  -MysqlBin "C:\Program Files\MySQL\MySQL Server 5.5\bin" `
  -ServiceName MySQL55 `
  -User root -Password "你的密码" `
  -DumpDir "E:\mysql_dump"
```

### B4. Verify

```powershell
.\mysql55-reclaim-ibdata1.ps1 -Phase Verify `
  -MysqlBin "C:\Program Files\MySQL\MySQL Server 5.5\bin" `
  -ServiceName MySQL55 `
  -User root -Password "你的密码"
```

核对：`ibdata1` 远小于原来；`innodb_file_per_table=ON`；业务库目录下有 `.ibd`；应用读写正常。

**确认无误前不要删 `OldDataBackupDir`。**

---

## 阶段 C：划日志盘并迁日志

1. 在磁盘管理中划出约 **100GB** 卷（例如 `L:`）。
2. 执行 MoveLogs（会停库、改 `my.ini`，**不拷贝旧 redo**，由 5.5 重建）：

```powershell
.\mysql55-reclaim-ibdata1.ps1 -Phase MoveLogs `
  -DefaultsFile "C:\ProgramData\MySQL\MySQL Server 5.5\my.ini" `
  -ServiceName MySQL55 `
  -LogRoot "L:\MySQL" `
  -ExpireLogsDays 7
```

默认布局：

| 用途 | 路径 |
|------|------|
| Redo | `L:\MySQL\Redo` |
| Binlog | `L:\MySQL\Binlog\mysql-bin` |
| Error | `L:\MySQL\Logs\error.log` |
| Slow | `L:\MySQL\Logs\slow.log` |

3. 再跑 `-Phase Verify`，确认 `innodb_log_group_home_dir` / `log_bin` 指向日志盘。  
4. 业务正常后：归档删除旧 datadir 下的 `mysql-bin.*`、旧 error log；**最后**再删 `OldDataBackupDir` 释放约 700GB。

---

## 回滚（Import 失败、需回到旧库）

1. `Stop-Service MySQL55`
2. 把当前 datadir 改名为 `data_failed_*`
3. 把 `OldDataBackupDir` 移回原 `datadir` 路径（或改 `my.ini` 的 `datadir` 指向备份）
4. 如改过 `my.ini`，用同目录 `my.ini.bak_*` 恢复
5. `Start-Service MySQL55`

详见当次 `DumpDir\ROLLBACK.txt`。

---

## 时间与风险（约 3 小时窗口）

| 步骤 | 粗估 |
|------|------|
| Dump 100–200GB | 0.5–1.5 h（可提前做） |
| Rebuild 移文件 | 0.2–1 h（同盘 Move/改名快；跨盘慢） |
| Import | 0.5–1.5 h |

不够就再删数据、用 `-PerSchema`、或只导必要库（`-IncludeSchemas`）。

**永久建议：** 保持 `innodb_file_per_table=1`；控制 `expire_logs_days`，避免 binlog 撑满 100GB 日志盘。
