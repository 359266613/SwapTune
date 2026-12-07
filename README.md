# SwapTune

iOS 的 swap / memorystatus 调优插件，包名 `com.axs.swaptune`。包含命令行工具、
设置面板和开机守护进程：能写的参数走 `sysctlbyname`，写不动的走运行时定位到的
内核变量（写前校验、段白名单、写后回读），重启后由守护进程自动重新套用。

- 命令行：`/usr/bin/swaptune`（rootless 为 `/var/jb/usr/bin/swaptune`）
- 设置面板：设置 ▸ SwapTune
- 守护进程：`com.axs.swaptune.apply`，执行 `swaptune watch`，开机自启、常驻
- 目标：iOS 15.0+，Dopamine / rootless 与 roothide 构建

## 结构

```text
SwapTune/
|-- .github/workflows/build.yml
|-- Makefile                       # 工具 + 面板
|-- AxsSwapTuneBuild.mk            # SDK、架构、最低系统版本
|-- AxsSwapTuneTool.entitlements   # 工具签名（platform-application 等）
|-- control
|-- build.sh
|-- Sources/
|   |-- AxsSwapTuneBootstrap.h     # jbroot / rootless / rootful 路径
|   |-- AxsSwapTuneVersion.h
|   |-- Tool/AxsSwapTuneMain.m     # 命令解析、apply / status / watch
|   |-- STProbe.*                  # sysctl 探测与 sysctl 写侧
|   |-- STKernel.*                 # libjailbreak 常量与读写原语
|   |-- STLocate.*                 # 内核变量定位与 swap 三元组
|   |-- STBand.*                   # memorystatus band 与保护列表
|   |-- STSwapFiles.*              # swap 文件扫描与清理
|   `-- STStats.*                  # 每进程内存统计
|-- AxsSwapTunePrefs/              # 设置面板
|-- layout/Library/LaunchDaemons/  # com.axs.swaptune.apply.plist
|-- layout/Library/PreferenceLoader/Preferences/AxsSwapTunePrefs.plist
`-- layout/DEBIAN/                # postinst / prerm
```

## 命令

| 命令 | 说明 |
| --- | --- |
| `swaptune` / `info [--json]` | 全部被探测的 sysctl：状态、类型、值、含义 |
| `check` | 这台设备上哪些参数存在 |
| `status [--json]` | 目标值是否已在核内（有待生效项时退出码 70） |
| `set <key> <value> [--dry-run]` | 通过 `sysctlbyname` 写白名单内的 int 参数 |
| `set <key> --info` | 单个参数的说明、范围、当前值 |
| `backup save\|show\|restore [--dry-run]` | 快照与回滚 |
| `klocate` | （root，只读）定位内核变量并与 sysctl 值比对 |
| `kset <key> <value> [--dry-run]` | （root）写单个内核变量，写前校验、写后回读 |
| `apply [--dry-run]` | （root）定位并套用全部目标值 |
| `swapfind` | （root，只读）swap 三元组与 (config, files) 对 |
| `swapset config <n> \| reclaim-max \| reclaim-default` | （root）文件数上限、停止回收、恢复出厂阈值 |
| `clean [--dry-run]` | （root）删除早期开机遗留的 swap 文件 |
| `band <pid> <value>` | （root）设置单个进程的 memorystatus band |
| `protect [list] \| add <id> \| remove <id> \| apply` | 保护列表，运行中进程提到 band 95 |
| `stats [all]` | （root，只读）每个 App 的 footprint、压缩、换出量 |
| `watch [秒]` | （root）apply 一次后常驻，补保护档位并监听设置变化 |
| `settings` | 面板存了什么、内核是否已生效、上次 apply 结果 |
| `report` | 换机型用的一份完整记录 |
| `kwrite <hex> <value>` | （root）在 `__DATA` / `__DATA_CONST` 内写 32 位 |

退出码沿用 `sysexits(3)`：0 成功，64 用法错，70 校验未通过，77 权限不足。

## 设置面板

- **虚拟内存**：Swap 容量上限（128–4096 MB，按磁盘实测的单文件大小换算文件数）；
  整应用换出（`kern.memorystatus_swap_all_apps`）。
- **应用保护**：勾选的应用由守护进程每 15 秒把运行中进程的 band 提到 95。
- **运行状态**：守护进程、最近套用结果、版本、容量、Swap 占用、磁盘 swap 文件、
  内核整应用换出、受保护且运行中。

面板与守护进程不通过偏好域交换数据：面板直接写
`/var/mobile/Library/Preferences/com.axs.swaptune.settings.json`，守护进程用
kqueue 监听，约 1 秒内重新套用。保护列表、状态、备份分别是同目录的
`com.axs.swaptune.protect.json`、`.status.json`、`.backup.json`。

## 守护进程

`layout/Library/LaunchDaemons/com.axs.swaptune.apply.plist` 以 root 运行
`swaptune watch`：启动时 apply 一次、清理上次开机遗留的 swap 文件，之后每 15 秒
复核保护列表，每 30 分钟重新核对全部目标值，日志写 `/var/log/swaptune-apply.log`
（超过 2 MiB 自行截断）。

`postinst` 会把 `ProgramArguments` 指向实际安装路径（rootless `/var/jb`、rootful `/`）
并 bootstrap 到系统域；`prerm` 负责 bootout。roothide 每次重新越狱会改名 jbroot，
daemon plist 里的绝对路径会失效，需要重装或手动把路径改成新的 jbroot。

内核变量部分依赖越狱提供的 `libjailbreak.dylib`（`jbclient_initialize_primitives`、
`kreadbuf`、`kwrite32`、`kwrite64`）；没有它时只读命令照常，写内核的命令会报告失败。

## 构建

```sh
sh build.sh            # 默认 rootless
sh build.sh all        # rootful + rootless + roothide
```

CI 使用 `5.2.0-<run_number>` 作为包版本，推到 `main`/`master` 或手动触发时构建并发布 Release。

> `layout/DEBIAN/postinst`、`prerm` 在包里必须是 755，否则 dpkg 会报
> `maintainer script ... bad permissions`。在 Windows 上提交前执行：
> `git add --chmod=+x layout/DEBIAN/postinst layout/DEBIAN/prerm`

## 安装

| 路径（rootless） | 内容 |
| --- | --- |
| `/var/jb/usr/bin/swaptune` | 命令行工具 |
| `/var/jb/Library/PreferenceBundles/AxsSwapTunePrefs.bundle` | 设置面板 |
| `/var/jb/Library/PreferenceLoader/Preferences/AxsSwapTunePrefs.plist` | 设置入口 |
| `/var/jb/Library/LaunchDaemons/com.axs.swaptune.apply.plist` | 守护进程 |

从旧包（`swaptune-system-info` + `SwapTuneSystemInfoPrefs`）升级时，dpkg 不会自动删除
已改名的旧文件，建议先卸载旧包或手动清理：

```sh
rm -f /var/jb/usr/bin/swaptune-system-info
rm -rf /var/jb/Library/PreferenceBundles/SwapTuneSystemInfoPrefs.bundle
rm -f /var/jb/Library/PreferenceLoader/Preferences/SwapTuneSystemInfoPrefs.plist
```

## 安全边界

- 内核变量只在 `__DATA` / `__DATA_CONST` 内写；写前必须与 sysctl 当前值一致；
  写后立即回读，不一致就写回原值。
- 定位不到的项会被跳过并计入 failure，不会猜地址。
- `clean` 只删「修改时间早于本次 `kern.boottime`」且「编号不小于在用文件数」的文件。
- 8 字节参数（如 `memorystatus_freeze_budget_pages_remaining`）不定位、不写入。
- 缩容必须重启才会真正释放 swap 文件；band 95 只挡 freezer / jetsam，不阻止页级换出。
