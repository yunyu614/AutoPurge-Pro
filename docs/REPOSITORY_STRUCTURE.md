# 仓库结构与分层治理

本文以 v5.1.2（VersionCode 5008）发布基线为准，说明仓库里每个目录的职责、文中使用的名称、已有的架构问题，以及后续整理时要遵守的规则。

## 术语

仓库里的文档、界面和注释统一使用下面的名称。

| 名称 | 含义 |
| --- | --- |
| 引擎 | `source/engine/autopurge_scan`，由 `autopurge_scan.c` 编译而成，负责扫描、复核和删除 |
| 控制脚本 | `source/bin/autopurge_ctl.sh`，WebUI、定时任务和系统入口都通过它调用引擎 |
| 清理档位 | 清理内容的分组：基础清理、深度清理、专项清理 |
| 基础清理 | 应用缓存、系统日志和崩溃记录、系统错误报告、一天前的应用日志、升级安装包、缩略图缓存 |
| 深度清理 | 规则库中标注为 `deep` 的规则，处理可以重新下载或重新生成的缓存 |
| 专项清理 | 规则库中标注为 `special` 的规则，处理需要用户逐类勾选的聊天媒体和系统回收站 |
| 规则表 | `source/engine/rules/system_paths.conf`，系统垃圾的规则，带风险级别 |
| 规则库 | `source/engine/rules/deep_paths.conf`，深度清理和专项清理的规则，带档位和类别 |
| 名单 | 用户维护的黑名单、MT 名单和白名单，保存在共享存储的配置目录 |
| 一键清理 | 首页的清理入口，处理基础清理和已开启的深度清理 |
| 自动清理 | 由定时任务、熄屏触发或空间不足触发的清理，执行内容与一键清理相同 |
| 候选 | 扫描找出的、尚未删除的条目 |
| 保护检查 | 删除前对每一条路径执行的规则匹配、目录保护、白名单和运行状态判断 |

## 目录职责

| 路径 | 职责 | 整理原则 |
| --- | --- | --- |
| `README.md` | 项目入口：功能、安全边界、默认设置、安装、文档索引 | 只写用户需要知道的内容，细节放到 `docs/` |
| `MODULE_DESCRIPTION.md` | 面向用户的完整说明，同时是 KernelSU Modules 的详情页 | 与 README 的说法保持一致 |
| `module.yaml` | KernelSU Modules 的目录元数据 | `id` 与 `source/module.prop` 一致 |
| `CHANGELOG.md` | 每个版本的改动，同时作为 Release 的更新说明 | 当前版本写在最前面 |
| `.github/workflows/` | CI 检查、ARM64 构建和发布 | 只负责验证、构建和发布 |
| `.github/ISSUE_TEMPLATE/`、`PULL_REQUEST_TEMPLATE.md` | 问题反馈、功能建议和合并请求的模板 | 引导反馈者提供定位问题所需的信息 |
| `assets/readme/` | README 的展示素材 | 只放文档使用的静态素材 |
| `docs/` | 结构、安全边界、测试、审查报告和发布流程 | 每篇文档只回答一个问题；内容必须与当前代码一致 |
| `source/install.sh` | 安装和首次配置向导 | 只处理安装、配置迁移和权限，不包含清理逻辑 |
| `source/service.sh` | 开机启动入口 | 等待系统就绪后调用控制脚本 |
| `source/uninstall.sh` | 卸载时停止模块的进程 | 只处理模块自己的进程和锁，保留用户配置与历史 |
| `source/bin/autopurge_ctl.sh` | 控制脚本：配置、统计、任务锁、服务编排、状态查询、命令分发 | 对 WebUI 暴露的命令名称和 JSON 字段保持稳定 |
| `source/bin/Timing_Settings.sh` | 定时调度入口 | 随模块安装，只从模块目录执行；模块目录按脚本位置推导 |
| `source/bin/interval_daemon.sh` | 按间隔调度的守护进程 | 与每天定时共用同一个清理入口 |
| `source/bin/auto_trigger.sh` | 熄屏和空间不足触发的守护进程 | 只调用统一的清理入口 |
| `source/bin/MTClear` | MT 名单的执行入口脚本 | 默认交给引擎；`engine_lists=false` 时调用 `MTClear.legacy` |
| `source/bin/MainControl`、`SmartClear`、`LogClear`、`TimingClear`、`MTClear.legacy` | 没有源码的旧版程序 | 按兼容层管理，见下文“已有的架构问题” |
| `source/engine/autopurge_scan.c` | 引擎源码 | 扫描与删除分开；保护检查必须在执行端 |
| `source/engine/rules/` | 规则表和规则库 | 规则是数据，不在 WebUI 或控制脚本里重复维护 |
| `source/webroot/` | WebUI 的页面、交互和样式 | 只负责展示、选择和调用控制脚本，不直接删除文件 |
| `source/Configuration_File/` | 首次安装时复制到配置目录的模板 | 只是模板；运行期的配置以配置目录为准 |
| `source/lib/` | 旧版程序运行需要的库 | 只保留运行必需的库 |
| `tests/` | 引擎行为测试、真机沙箱测试、安装包检查 | 改动删除逻辑时同步更新测试 |

## 运行时的文件位置

| 位置 | 内容 | 是否随模块安装 |
| --- | --- | --- |
| `/data/adb/modules/Clear_Rubbish/` | 模块自身的程序、规则和界面 | 是 |
| `/data/media/0/Android/Clear/清理垃圾/` | 用户的开关配置、三份名单、定时设置、日志和统计 | 否，升级时保留 |

配置目录位于共享存储。控制脚本只接受其中取值受限的配置项，名单在执行前会经过保护检查。

## 已有的架构问题

### 1. 控制脚本职责过多

`autopurge_ctl.sh` 同时处理配置读写、统计、任务锁、后台任务、服务编排、状态查询和命令分发。后续可以按配置、调度、任务、兼容清理逐步拆分，但拆分时不要改变对 WebUI 暴露的命令名称与 JSON 字段。

### 2. 旧版程序仍然存在

`MainControl`、`SmartClear`、`LogClear` 三个常驻程序和 `TimingClear`、`MTClear.legacy` 两个清理程序没有源码，仓库无法重新构建它们。

- 三个常驻程序仍由服务编排启动：`MainControl` 按配置开关启动和停止另外两个，`SmartClear` 在 MT 管理器进入前台时调用 `MTClear`，`LogClear` 按大小清理日志。
- 黑名单和 MT 名单默认由引擎执行（`engine_lists=true`）。只有用户把它设为 `false` 时，`TimingClear` 和 `MTClear.legacy` 才会运行。

移除这些程序之前，需要先确认它们的行为、为替代实现补齐测试、保证升级保留用户配置，并在测试设备上完成定时、手动、开关切换、重启和卸载的回归。

### 3. 引擎只能在 Android 上运行

引擎是 ARM64 的 Android 程序，用 Android NDK 编译。发布工作流使用固定版本的 NDK；`source/engine/build.sh` 用于本地构建，需要相同的目标平台。不要用其它编译环境的产物替换仓库里的引擎。

### 4. 版本号写在多个文件里

模块 ID 是 `Clear_Rubbish`，上架后不能更改。版本号以 `source/module.prop` 为准，同时出现在更新记录、界面版本标签、安装脚本、间隔调度脚本、引擎源码、本文和 README 的头图中，CI 会检查它们是否一致。需要同步的位置列在 [参与贡献](../CONTRIBUTING.md) 里。

## 后续整理的方向

下面的结构是整理方向，这些目录目前并不存在。迁移时逐批进行，并保留现有的入口路径。

```text
source/
├── install.sh
├── service.sh
├── uninstall.sh
├── action.sh
├── Main.sh
├── bin/
│   ├── autopurge_ctl.sh        # 对外的命令入口
│   ├── lib/                    # 配置、路径、日志的公共函数
│   ├── commands/               # 扫描、清理、状态、配置、任务
│   ├── scheduler/              # 每天定时与按间隔调度
│   └── legacy/                 # 尚未替代的旧版程序
├── engine/
│   ├── autopurge_scan.c
│   └── rules/
├── webroot/
├── Configuration_File/
└── lib/
```

不要为了目录整齐而移动运行时路径、模块入口或配置目录。

## 每次整理要满足的条件

1. 变更前记录涉及的文件路径、调用方、配置文件和对外接口。
2. Shell 脚本通过 `sh -n`，JavaScript 通过 `node --check`，引擎通过主机编译和 Android NDK 构建。
3. 安装包的结构、`module.prop`、`module.yaml`、文件权限符合 [KernelSU Modules 发布流程](KERNELSU_MODULES.md) 的要求。
4. 首次安装、覆盖升级、旧配置迁移、开关切换、定时任务、手动清理、后台任务和卸载都要回归。
5. CI 的结果和真机的结果分开记录，不把自动化测试当作真机验收。
