# 参与贡献

感谢你关注 AutoPurge Pro。这是一个以 Root 权限删除文件的模块，任何改动都要优先考虑用户数据的安全。

## 提交问题

- 清理异常、界面问题或兼容性问题，请使用「问题反馈」模板，并填写机型、系统版本、Root 管理器和模块版本。
- 想要新的清理规则或新功能，请使用「功能建议」模板，并说明它对清理范围的影响。
- 可能被利用的安全问题请按 [安全策略](SECURITY.md) 私下反馈。

## 本地检查

提交改动前，请在仓库根目录运行以下检查：

```sh
# Shell 语法。CI 使用 dash，设备上运行的是 Android 自带的 mksh
find source -type f \( -name '*.sh' -o -name 'Main.sh' -o -name 'service.sh' -o -name 'action.sh' \
  -o -path 'source/bin/MTClear' \) -exec sh -n {} \;

# WebUI 语法
node --check source/webroot/app.js
node --check source/webroot/ui-effects.js

# 引擎的主机编译检查（-Werror 会阻止警告进入主干）
cc -O2 -Wall -Wextra -Werror -o /tmp/autopurge_scan_check source/engine/autopurge_scan.c

# 引擎行为测试。需要 root，会临时创建并删除 /data 下的测试目录，不能在真机上运行
sh tests/engine_tests.sh /tmp/autopurge_scan_check

# 控制脚本回归和规则 lint
sh tests/shell_tests.sh
python3 tests/rules_lint.py

# WebUI 回归（首次需要安装测试依赖）
npm ci --prefix tests/ui
node tests/ui_tests.mjs
```

`tests/ksu_package_check.py` 用于检查构建出的安装包，需要 Python 的 PyYAML：

```sh
(cd source && zip -qr /tmp/AutoPurge_Pro.zip .)
python3 tests/ksu_package_check.py /tmp/AutoPurge_Pro.zip module.yaml
```

CI 运行相同的检查，并用 Android NDK 重新构建 ARM64 引擎、检查 Bionic 链接与 PT_TLS 对齐，再执行安装包规则检查。在真机上验证删除行为时，可以使用 `tests/device_engine_test.sh`，它只在沙箱目录里创建和删除文件。

## 改动原则

- 不要在未经说明的情况下扩大自动清理的范围。需要增加清理的内容时，把它写进规则库并归入合适的档位，同时更新测试和文档。
- 保留这些约束：扫描与删除分开，删除前逐项复核，只清理规则指向的缓存位置，不跟随符号链接。
- 修改删除逻辑、规则库、规则表或名单的处理方式时，同时补充或更新测试。
- 用户可见的行为发生变化时，同步修改描述它的文字：`README.md`、`MODULE_DESCRIPTION.md`、`module.yaml` 的简介、`docs/` 中的相关文档、配置模板里的注释，以及安装向导和界面上的说明。
- 提交信息沿用现有的写法，例如 `feat:`、`fix:`、`docs:`、`ci:`、`release:`。

## 版本号

版本号以 `source/module.prop` 为准。发布新版本时，需要同步修改下面这些位置，CI 会检查它们是否一致：

- `CHANGELOG.md` 开头的发布基线和新增的版本小节
- `source/CHANGELOG.md`
- `source/webroot/index.html` 中的版本标签和资源版本号
- `source/install.sh` 和 `source/bin/interval_daemon.sh` 开头的版本说明
- `source/engine/autopurge_scan.c` 中的 `VERSION`
- `docs/REPOSITORY_STRUCTURE.md` 开头的发布基线
- `assets/readme/autopurge-hero.svg` 中的版本号

## 发布流程

发布由标签触发，发布后不可修改，并且会同步到 KernelSU Modules。步骤见 [KernelSU Modules 发布流程](docs/KERNELSU_MODULES.md)：先把通过验证的提交推送到默认分支，等 CI 成功后，再推送与 `module.prop` 中版本号一致的标签。

## 许可

本项目使用 [PolyForm Noncommercial License 1.0.0](LICENSE)。提交贡献即表示你同意这些改动以同一许可发布。
