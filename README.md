# SwapTune

只读的 iOS swap / memory 诊断插件，包名 `com.axs.swaptune`。

- 命令行 `/usr/bin/swaptune`：机型、系统 build、Darwin、物理内存、swap 用量、
  `kern.memorystatus_swap_all_apps` 读值。
- 设置面板：设置 ▸ SwapTune，展示同样的信息，带刷新和关于我们。
- 不注入进程、不写内核、不改 sysctl、不含守护进程。

内核调优版（`dev.pear.swaptune`）仍处于未适配状态，其源码不参与本工程编译。

## 结构

```text
SwapTune/
|-- .github/workflows/build.yml
|-- Makefile                     # 命令行工具 + 面板
|-- AxsSwapTuneBuild.mk          # SDK、架构、最低系统版本
|-- control
|-- build.sh
|-- Sources/
|   |-- AxsSwapTuneSystemInfo.h  # sysctl / uname 只读封装
|   `-- Tool/AxsSwapTuneMain.c   # 命令行入口
|-- AxsSwapTunePrefs/
|   |-- Makefile
|   |-- AxsSwapTuneRootListController.h/.m
|   `-- Resources/               # Info.plist、Root.plist、图标
`-- layout/Library/PreferenceLoader/Preferences/AxsSwapTunePrefs.plist
```

## 构建

```sh
sh build.sh            # 默认 rootless
sh build.sh all        # rootful + rootless + roothide
```

Rootless 产物：`packages/com.axs.swaptune_5.2.0_iphoneos-arm64.deb`。
CI 使用 `5.2.0-<run_number>` 作为包版本，推到 `main`/`master` 或手动触发时发布 Release。

## 安装内容

| 路径（rootless） | 内容 |
| --- | --- |
| `/var/jb/usr/bin/swaptune` | 命令行工具 |
| `/var/jb/Library/PreferenceBundles/AxsSwapTunePrefs.bundle` | 设置面板 |
| `/var/jb/Library/PreferenceLoader/Preferences/AxsSwapTunePrefs.plist` | 设置入口 |

从旧包（`swaptune-system-info` + `SwapTuneSystemInfoPrefs`）升级时，dpkg 不会自动删除
已改名的旧文件；建议先卸载旧包，或手动删除：

```sh
rm -f /var/jb/usr/bin/swaptune-system-info
rm -rf /var/jb/Library/PreferenceBundles/SwapTuneSystemInfoPrefs.bundle
rm -f /var/jb/Library/PreferenceLoader/Preferences/SwapTuneSystemInfoPrefs.plist
```

## 命令行输出

```text
Model: iPhone15,2
Darwin: 22.5.0
Build: 20F66
Physical memory: 5918539776 bytes
Swap total: ... bytes
Swap used: ... bytes
Swap available: ... bytes
Swap all apps (readback only): 1
```
