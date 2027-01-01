# 模块包说明

> 本文件是模块包内容说明与版本基线校验文件（CI 检查下方基线行），不是更新日志；完整版本改动记录只维护在仓库根目录 `CHANGELOG.md` 一处。

本目录的内容会被打包为模块 ZIP。当前基线：**AutoPurge Pro v5.4.1 (versionCode 5410)**。

## 目录

| 路径 | 内容 |
| --- | --- |
| `module.prop` | 模块 ID、版本、版本码和更新检查地址 |
| `install.sh`、`service.sh`、`uninstall.sh`、`action.sh`、`Main.sh` | 安装、开机启动、卸载、管理器里的操作按钮和定时任务入口 |
| `bin/` | 控制脚本、定时调度、自动触发脚本与 MT 名单入口 |
| `engine/` | 引擎程序、引擎源码、系统垃圾规则表和深度清理规则库 |
| `webroot/` | 模块的 WebUI |
| `Configuration_File/` | 首次安装时复制到配置目录的模板 |
| `LICENSE`、`COPYRIGHT.txt` | 许可条款和版权说明 |

## 构建与打包

- 引擎程序 `engine/autopurge_scan` 由 CI 使用固定版本的 Android NDK 从 `engine/autopurge_scan.c` 重新构建，不能换成其它编译环境的产物。
- 清理、名单执行、日志轮转和调度均由仓库内可审计的 C 与 Shell 源码实现；安装包不包含没有源码的旧版二进制。
- 完整的版本改动记录见仓库根目录的 `CHANGELOG.md`。
