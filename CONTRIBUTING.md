# 参与贡献

感谢你关注 AutoPurge Pro。这是一个以 Root 权限删除文件的模块，任何改动都要优先考虑用户数据的安全。

## 提交问题

- 清理异常、界面问题或兼容性问题，请使用「问题反馈」模板，并填写机型、系统版本、Root 管理器和模块版本。
- 功能建议请使用「功能建议」模板。
- 可能被利用的安全问题请按 [SECURITY.md](SECURITY.md) 私下反馈。

## 本地检查

提交改动前，请在仓库根目录运行以下检查，它们与 CI 使用相同的命令：

```sh
# Shell 语法（CI 使用 dash，设备上运行的是安卓自带的 mksh）
find source -type f \( -name '*.sh' -o -name 'Main.sh' -o -name 'service.sh' -o -name 'action.sh' \
  -o -path 'source/Service_Config/Service_*' \) -exec sh -n {} \;

# WebUI 语法
node --check source/webroot/app.js

# C 扫描引擎的主机编译检查
cc -O2 -Wall -o /tmp/autopurge_scan_check source/engine/autopurge_scan.c

# 引擎行为测试（需要 root；会临时创建并删除 /data 下的测试目录，不能在真机上运行）
sh tests/engine_tests.sh /tmp/autopurge_scan_check
```

CI 还会在临时目录中运行清理边界、符号链接保护、规则迁移和调度测试，并在 Android NDK 下重建 ARM64 扫描器。CI 通过不代表真机验收，涉及删除行为的改动请在设备上验证后再提交。

## 改动原则

- 不要在未经说明的情况下扩大自动清理的范围。扫描与删除分离、精确路径限制、删除前二次校验和拒绝跟随符号链接，这些约束必须保留。
- 修改删除路径、规则名单或规则迁移逻辑时，请同时补充或更新 `.github/workflows/validate.yml` 中的测试。
- 版本号以 `source/module.prop` 为准。发布新版本时需要同步更新 `CHANGELOG.md`、`source/CHANGELOG.md`、WebUI 页面中的版本显示、`source/install.sh`、`source/bin/interval_daemon.sh`、`source/engine/autopurge_scan.c`、`docs/REPOSITORY_STRUCTURE.md` 和 `assets/readme/autopurge-hero.svg`，CI 会检查这些位置是否一致。
- 提交信息沿用现有的写法，例如 `fix:`、`ci:`、`docs:`、`release:`。

## 发布流程

发布由 tag 触发，并会同步到 KernelSU 模块仓库，发布后不可修改。操作步骤见 [docs/KERNELSU_MODULES.md](docs/KERNELSU_MODULES.md)：先把通过验证的提交推送到 main，等验证和构建成功后，再推送与 `module.prop` 中版本号一致的 tag。

## 许可

本项目使用 [PolyForm Noncommercial License 1.0.0](LICENSE)。提交贡献即表示你同意这些改动以同一许可发布。
