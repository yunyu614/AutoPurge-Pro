# 仓库结构与分层治理

本文以 v5.1.0（VersionCode 5006）发布基线为准，说明实际目录职责、兼容层边界和后续整理规则。它不是对尚未完成迁移的功能承诺。

## 当前目录职责

| 路径 | 当前职责 | 整理原则 |
| --- | --- | --- |
| `.github/workflows/` | CI、ARM64 构建、KernelSU Release 发布 | 工作流只负责验证、构建和发布；版本号与发布资产规则保持单一来源 |
| `assets/readme/` | README 展示素材 | 只放项目文档使用的静态素材 |
| `docs/` | 架构、安全、测试、发行说明 | 所有文档必须对应当前实现，区分 CI 已验证与真机已验证 |
| `source/install.sh` | 模块安装与首次配置向导 | 仅处理安装、配置迁移和权限，不承载清理业务逻辑 |
| `source/service.sh` | 开机生命周期入口 | 只等待系统就绪并调用统一控制入口 |
| `source/uninstall.sh` | 卸载时停止本模块任务 | 只处理模块拥有的进程与锁，保留用户配置和历史 |
| `source/bin/autopurge_ctl.sh` | Shell 控制层、配置、任务编排、兼容清理 | 作为现有统一命令入口，包含 APK 定时清理与旧清理程序调用；后续按配置/调度/任务/兼容清理职责拆分 |
| `source/bin/auto_trigger.sh` | 熄屏与空间不足触发的守护 | 每分钟醒来一次；只调用统一的清理入口，不产生第二套删除逻辑 |
| `source/bin/Timing_Settings.sh` | 定时调度入口（每天固定时间或按间隔） | 随模块安装，只从模块目录执行；模块目录按脚本位置推导，不写死路径 |
| `source/bin/interval_daemon.sh` | 间隔调度守护 | 与每日 crond 调度共用同一清理入口，不能产生第二套删除逻辑 |
| `source/engine/autopurge_scan.c` | C 扫描与安全执行实现 | 扫描发现与删除执行分离；安全校验必须留在执行端 |
| `source/engine/rules/` | 系统垃圾规则表与深度清理规则库（`deep_paths.conf`） | 规则是数据，不在 WebUI 或 Shell 中复制维护 |
| `source/webroot/` | WebUI 页面、交互与样式 | 页面只负责展示、选择和调用控制接口，不直接执行文件删除 |
| `source/Configuration_File/` | 首次安装时复制到用户配置目录的模板 | 仅作为默认模板；运行期配置以共享配置目录为准 |
| `source/lib/` | Android 运行时依赖库 | 仅保留经依赖审计确认的运行必需库 |
| `source/bin/MTClear` | MT 名单执行入口脚本 | 默认交给引擎执行；`engine_lists=false` 时调用 `MTClear.legacy` |
| `source/bin/LogClear`、`MTClear.legacy`、`TimingClear` 等 | 历史原生组件 | 暂按兼容层管理；未完成替代与真机回归前禁止直接删除 |
| `tests/` | 引擎行为测试 | `engine_tests.sh` 在 CI 和容器中运行；`device_engine_test.sh` 只在真机的沙箱目录里运行 |

## 已确认的架构债务

### 1. Shell 控制脚本职责过重

`autopurge_ctl.sh` 当前同时处理配置读写、统计、清理任务锁、后台任务、服务编排、状态查询、扫描命令分发和旧清理程序调用。后续应逐步拆为可独立测试的脚本库/命令模块，但第一阶段不改变对 WebUI 暴露的命令名称与 JSON 字段。

### 2. 新旧清理链并存

C 引擎负责应用缓存、系统规则、卸载残留、存储分析、重复文件和 APK 等新扫描/执行路径；旧的 `TimingClear`、`MTClear` 仍参与历史黑名单/MT 清理流程，`MainControl`、`SmartClear`、`LogClear` 仍由服务编排启动。

从 v5.1.0 起，黑名单和 MT 名单默认由引擎执行（`engine_lists=true`），`TimingClear` 和 `MTClear.legacy` 只在用户切回旧方式时才会运行。这些 ELF 文件目前没有可在仓库中独立重建的对应源码。它们不能仅凭“旧版本遗留”标签删除。迁移前必须：
- 确认其功能、配置格式、输入输出和运行时依赖；
- 为替代实现补齐行为测试；
- 确保升级保留现有用户配置；
- 在测试设备完成定时、手动、开关切换、重启和卸载回归；
- 最后才移除对应二进制、启动器、权限规则和卸载逻辑。

### 3. 构建入口必须统一为 Android NDK

Release 工作流使用固定版本 Android NDK 和 Android API 目标构建 ARM64 ELF。不能使用宿主机 GCC 默认产物覆盖仓库内 Android 二进制。日常本地构建脚本应与 Release 工作流使用相同的 Android ABI 与 API 目标。

### 4. 版本与模块身份

- 模块 ID：`Clear_Rubbish`，上架后不得随意更改。
- 安装包内版本：以 `source/module.prop` 为准。
- 官方目录元数据：以根目录 `module.yaml` 为准。
- Release 资产命名：与 `module.yaml` 的 `assetPattern` 一致。
- 每次正式发布递增 versionCode，并同步 CHANGELOG；不要在多个文档中维护互相冲突的版本事实。

## 目标结构（渐进式，不一次性搬迁）

后续可以按以下逻辑组织源码，但必须逐批迁移并保留兼容入口：

```text
source/
├── install.sh
├── service.sh
├── uninstall.sh
├── action.sh
├── Main.sh
├── bin/
│   ├── autopurge_ctl.sh        # 兼容命令入口
│   ├── lib/                    # 配置、JSON、路径、日志公共函数
│   ├── commands/               # scan、clean、status、config、task
│   ├── scheduler/              # daily / interval
│   └── legacy/                 # 尚未替代的历史二进制与启动器
├── engine/
│   ├── autopurge_scan.c
│   └── rules/
├── webroot/
├── Configuration_File/
└── lib/
```

目标结构是迁移方向，不代表这些目录目前都已存在。不要为追求目录整齐而移动运行时路径、模块入口或共享配置目录。

## 每次整理必须通过的门槛

1. 变更前记录文件路径、调用方、配置文件和外部接口。
2. 同一路径的 GitHub 文件更新必须串行执行，避免覆盖。
3. Shell 通过 `sh -n`，JS 通过 `node --check`，C 通过主机静态检查和 Android NDK ARM64 构建。
4. ZIP 根目录结构、module.prop、module.yaml、权限与 Release 资产规则一致。
5. 重点回归：首次安装、覆盖升级、旧配置迁移、开关切换、定时任务、手动清理、后台任务、卸载。
6. CI 结果与真机结果分开记录，不把模拟测试描述为设备验收。
