# v5.0 安全重构记录与验收边界

## 已实施的删除安全约束

### 应用私有目录
- 允许候选仅限精确路径 `/data/user/0/<package>/cache`、`/data/user_de/0/<package>/cache`。
- 共享存储应用目录仅限精确的 `Android/data/<package>/cache`。
- 拒绝应用数据根目录、包目录、`files`、`databases`、`shared_prefs`、`no_backup`、`code_cache` 和其他非 cache 子目录。
- `/data/user/0`、`/data/user_de/0`、`/cache` 等父目录不再是允许清理根。

### 递归删除
- 目标根路径在删除前做绝对路径、遍历片段、字符、允许根、保护名单、符号链接和文件类型检查。
- 目录递归通过已打开的目录 fd 进行；子目录使用 `openat(..., O_DIRECTORY | O_NOFOLLOW)`，并比较 `st_dev` 与 `st_ino`。
- 文件与目录通过 `unlinkat` 相对父目录处理；不跟随符号链接。
- 符号链接只移除链接项，不触碰其目标；socket、FIFO、设备节点等特殊文件不处理。
- 删除前的路径检查仍不能替代真机上的挂载命名空间与权限验证；后续应继续将根路径解析改为逐级 fd 打开，进一步缩小中间路径竞态窗口。

## 本轮 CI 验收
- Shell 语法检查。
- 清理预览不得删除 APK / 模块备份候选。
- 原生 C 扫描器主机编译。
- 应用私有数据根目录必须被拒绝。
- 精确 cache 路径可作为清理候选。
- cache 内部的符号链接目标必须保留，链接本身可以被安全移除。
- WebUI JavaScript 语法检查。
- KernelSU 模块元数据与 ZIP 打包检查。

## 多用户应用缓存
- 应用清单容量上限提高至 4096。
- CE 缓存根取自 packages.list 的 dataDir；DE 与外部 Android/data 缓存按 UID 的 Android userId 派生。
- 清理路径校验允许精确的多用户 cache 目录，但仍拒绝包目录本身和 cache 以外的子目录。
- packages.list 的第三字段是 debuggable 标志，不是 userId；Android userId 从 UID 派生。

## 系统规则清理门禁
- 系统扫描结果带有 cleanup_allowed；仅 L1/L2、非通配符且命中清理路径白名单的项目可执行。
- 系统扫描读取白名单，UI 对不满足条件的项目只展示，不提供批量清理。
- 诸如 /data/system/dropbox、/data/misc/logd、/cache、/data/log 等高风险父目录保持拒绝。

## APK 发现能力边界
- 原生扫描器可识别 APK、XAPK、APKS、APKM 后缀，并对文件头做 ZIP magic 检查。
- 文件头检查不是 ZIP 完整性校验，也不是 Android APK v1/v2/v3/v4 签名验证。
- 该功能只读展示，不会自动删除、移动或覆盖安装包。

## 尚未验收的事项
- Android NDK 构建产物必须在 ARM64 真机执行验证。
- HyperOS / MIUI 多用户、工作资料与应用数据路径识别。
- 各厂商系统日志规则逐项确认。
- APK、XAPK、APKS、APKM 包元数据和签名解析。
- 重复文件哈希确认、文件回收站、文件夹级分析。
- 自动维护任务的并发、取消、异常恢复和卸载清理。
- KernelSU、KernelSU Next、APatch、Magisk 及 MMRL / WebUI X 实机兼容性。
