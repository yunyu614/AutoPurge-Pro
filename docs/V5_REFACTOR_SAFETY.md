# AutoPurge Pro v5 安全边界与实现说明

本文记录当前 v5 代码中需要持续保留的安全约束。具体实现以 `source/engine/autopurge_scan.c`、`source/bin/autopurge_ctl.sh` 和 `source/webroot/app.js` 为准。

## 应用缓存

- 仅精确的应用 cache 目录允许进入清理候选。
- CE、DE 与外部缓存路径按包清单、UID 和 Android userId 推导。
- 应用数据根目录、files、databases、shared_prefs、no_backup、code_cache 和媒体目录不属于普通缓存清理目标。
- 多用户路径必须经过同一套路径校验，不得因用户 ID 不同而放宽边界。

## 系统规则

- 扫描结果包含风险等级和 cleanup_allowed。
- 只有满足风险等级策略并命中精确路径 allowlist 的规则才允许执行。
- 宽泛父目录、通配路径和高风险系统目录不得作为递归清理根。
- 白名单必须同时参与扫描展示和执行端校验。

## 规则名单保护

从 v5.1.0 起，黑名单和 MT 名单默认由引擎执行，每一条都经过与其它清理相同的保护检查。下面的迁移规则仍然适用于 `engine_lists=false` 的旧版执行方式：旧版 `MTClear.legacy` 与 `TimingClear` 直接读取共享存储中的 MT 名单和黑名单，不读取白名单。`autopurge_ctl.sh` 在名单或白名单发生变化后执行迁移，移除的规则逐条写入 `Clear.log`：

- MT 名单：指向 `/data/media/0` 下用户数据目录的规则，包括 `TWRP`、`Recordings`、`Alarms`、`Ringtones`、`Audiobooks`、`Podcasts`、`Subtitles`、`backups` 和 `com.*`。
- 两份名单：落在白名单路径型条目之下的规则，覆盖白名单路径上级目录的规则，以及通配符能匹配到白名单路径本身的规则。`/sdcard` 与 `/storage/emulated/0` 前缀按 `/data/media/0` 比较。
- 黑名单：指向系统关键目录（`/system`、`/vendor`、`/product`、`/data/adb`、`/data/system` 等）或共享存储根目录本身的规则。

迁移只移除规则，不会新增。通用的通配规则（如 `/data/data/*/cache/*`）保留；只是通过通配符替换才落到受保护目录内部的规则不会被移除。WebUI 的规则编辑页使用相同的判断拦截这类规则。

## 清理档位与深度规则

- 规则库是模块自带的受信数据，格式见 `source/engine/rules/deep_paths.conf` 文件头。
- 档位：`basic` 随定时任务执行；`deep` 默认开启，自动清理每天最多一次；`special` 只在用户逐类勾选后执行；`list` 用于用户名单。
- 规则只能指向缓存位置。路径中带有 `databases`、`shared_prefs`、`no_backup` 或 `*database*` 的目录任何规则都不会清理；整个 `files` 或 `cache` 目录不能作为深度规则的目标。
- 删除前每个路径都会重新与规则匹配一次，并再过一遍保护检查、白名单和运行状态。应用正在运行时，没有标注 `running=ok` 的深度规则会被跳过。
- 带有时间条件的规则只处理早于该时间的文件，因此没能清空的子目录不算失败。
- 用户名单按 `list` 档位执行，并额外受系统目录保护名单的约束。

## 递归删除

- 使用目录文件描述符相对操作。
- 子目录以 O_DIRECTORY | O_NOFOLLOW 打开，并核验设备号与 inode。
- 文件和目录使用 unlinkat 相对父目录处理。
- 不跟随符号链接；特殊文件拒绝处理。
- 扫描与执行分离，执行端再次验证路径、类型和保护范围。
- 扫描不完整、发生错误、预算截断或超时必须阻止破坏性操作。

## 文件页功能边界

- 存储分析：只读。
- 大文件：仅允许用户逐项选择保护范围外的普通文件手动删除。
- 重复文件：只读识别，不自动删除，也不提供批量删除。
- 安装包扫描：识别 APK / XAPK / APKS / APKM，并检查 ZIP 文件头；不解析签名、包名或版本。
- 安装包手动删除：支持逐项选择与全选，但只允许安全范围内的普通文件；删除前二次确认，错误或不完整扫描时禁止执行。
- 定时 APK 自动清理由独立配置项 `apk_cleaning` 控制，仅处理用户配置的共享存储下载目录，最多向下两层；支持 APK / XAPK / APKS / APKM 及大小写扩展名。执行前校验存储根、下载目录边界、普通文件类型和符号链接，不遍历其他应用私有目录。
- 文件页仍提供安装包扫描与受限手动删除；自动清理与手动删除是两条独立入口，不得混为一谈。

## 验证边界

- CI 静态检查和 ARM64 NDK 构建不等于真机运行验证。
- 目录权限、SELinux、FUSE、挂载命名空间、Root WebUI 桥接和不同 ROM 路径行为仍需设备验证。
- ZIP 文件头检查不等于 ZIP 完整性或 APK 签名验证。
- KernelSU Modules 的 ZIP 结构校验与 SHA-256 锁定不构成代码安全审计。
