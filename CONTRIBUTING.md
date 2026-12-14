# 贡献指南

感谢你帮助改进这个项目。提交代码、文档或测试前，请先阅读 [README.md](README.md)、
[INSTALL.md](INSTALL.md) 和 [NOTICE](NOTICE)。

## 可以贡献的内容

- 修复 App、CLI、PKG 脚本或 CUPS 队列逻辑中的缺陷。
- 补充不依赖真实系统写入的自动化测试。
- 改进安装、诊断、恢复和卸载的用户指引。
- 核对第三方来源、许可证、版权和商标边界。

## 开发环境

- Apple Silicon Mac。
- macOS 26.0 或更新版本。
- Xcode 和 XcodeGen 2.48.0 或兼容版本。
- 工程以 `project.yml` 为源，不要手工维护生成后的 `.xcodeproj`。

```sh
xcodegen generate
```

开发签名只使用本机忽略文件：

```sh
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
```

真实 Team ID 只能写入 `Config/Signing.local.xcconfig`。不要提交该文件、
证书、私钥、开发者账号信息、内部 `Docs/`、`build/` 或诊断日志。

## 本地验证

至少运行以下检查：

```sh
bash -n Scripts/build-release-pkg.sh
bash -n Scripts/prepare-release-assets.sh
bash -n Scripts/rebuild-ppd.sh
bash -n Scripts/check-public-tree.sh
bash -n Scripts/check-signing.sh
bash -n Scripts/pkg-scripts/postinstall
bash -n Scripts/pkg-scripts/uninstall.sh
```

仓库 CI 使用 GitHub 托管的 `macos-26` arm64 runner。该 runner 必须提供
macOS 26 或更新版本的 SDK；测试工作流会对 SDK 做硬门禁。

运行全部自动化测试：

```sh
xcodebuild \
  -project HPLaser102wDriverManager.xcodeproj \
  -scheme AllTests \
  -configuration Debug \
  -derivedDataPath build/DerivedData \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY= \
  DEVELOPMENT_TEAM= \
  -skipMacroValidation \
  test
```

真实安装、CUPS 写入、管理员授权、打印和卸载只能在明确授权后执行。提交
说明中请区分自动化测试、静态检查和真实系统验收。

## 提交要求

- 不要回显或提交真实 Team ID、证书、私钥、账号或本机绝对路径。
- 不要新增 Helper、XPC、LaunchDaemon、SMAppService 或后台服务批准链路。
- CLI 只接受固定命令和结构化数据，不接受自由 shell 字符串。
- 不要修改 SpliX 上游版权声明或伪造上游来源。
- 不要使用 HP Logo，不要宣称 HP 官方授权、背书或支持。
- 用户可见行为变化时，同步更新 `README.md` 或 `INSTALL.md`。
- 新增外部资源时，说明来源、版本、许可证和对应源码位置。

## 许可证

提交到本项目的贡献默认按 `GPL-2.0-only` 授权。提交前请确认你有权按该
许可证提供代码或文档。第三方代码必须保留原有许可证和版权声明，并更新
[NOTICE](NOTICE) 中对应的来源信息。

## 安全问题

不要用公开 Issue 报告未修复的安全问题。请先阅读 [SECURITY.md](SECURITY.md)。
