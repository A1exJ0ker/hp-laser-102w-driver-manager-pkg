# HP Laser 102w Driver Manager 1.0.0

> 项目说明：本项目及文档均由 Codex + DeepSeek-v4.1-flash 完成。

HP Laser 102w 打印机在 Apple Silicon Mac 上的驱动安装与维护工具。当前版本为 `1.0.0`，面向 `arm64`，最低要求 macOS 26.0。它以未签名 PKG 分发，包含一个 App、固定路径的根权限 CLI、CUPS 打印过滤器和驱动资源，用来安装打印队列、核验打印配置、诊断问题、恢复过滤器和卸载组件。

本项目不要求加入 Apple Developer Program，不依赖 Team ID、Helper、XPC、LaunchDaemon 或后台服务批准。App 和 CLI 使用 ad-hoc 签名，PKG 本身不签名。macOS 可能因此在首次安装或打开时显示安全提示，处理方式见下文。

> 当前版本是 `1.0.0` 发布草稿。自动化测试和单机受控环境中的安装、打印、过滤器恢复、卸载与重装验收已通过，payload 完整性和签名状态检查也已通过；真实 GitHub 下载与 Gatekeeper 首次打开场景、独立干净环境完整闭环尚未验收，因此不能宣称已经通过完整发布验收。

本项目是非官方兼容工具，与 HP Inc. 不存在隶属、授权、赞助或支持关系。“HP”“Laser 102w”等名称只用于描述兼容的硬件和目标型号，不代表本项目是 HP 官方驱动或经 HP 批准的分发版本。

## 功能

- 扫描局域网中的 HP Laser 102w，保存打印机地址、设备 URI 和队列配置。
- 安装前执行只读预检，生成可审查的安装计划。
- 安装 CUPS 打印过滤器、PPD 和受管打印队列。
- 安装后核验队列、PPD、过滤器和设备 URI，并打印测试页。
- 查看打印队列状态，启用队列、恢复接收任务或移除受管队列。
- 执行系统诊断并导出诊断结果。
- 恢复缺失或损坏的打印过滤器，恢复 PPD。
- 卸载本工具创建的队列、过滤器和安装目录内容。

## 支持环境

- Apple Silicon（arm64）Mac。
- macOS 26.0 或更新版本。
- 与 Mac 处于同一局域网、支持 IPP/IPPS 的 HP Laser 102w。
- 安装和系统写入需要管理员账户授权。

## 发布资产

GitHub Release 应包含以下文件：

- `HP-Laser-102w-Driver-Manager-1.0.0-arm64.pkg`
- `HP-Laser-102w-Driver-Manager-1.0.0-arm64.pkg.sha256`
- `HP-Laser-102w-Driver-Manager-1.0.0-source.tar.gz`
- `HP-Laser-102w-Driver-Manager-1.0.0-source.tar.gz.sha256`
- `README.md`
- `INSTALL.md`
- `CONTRIBUTING.md`
- `SECURITY.md`
- `LICENSE`
- `COPYRIGHT`
- `NOTICE`
- `ASSETS.txt`

源码包包含本项目源码、SpliX 2.0.2 对应源码树、许可证和构建资料。发布时同步提供 `README.md`、`INSTALL.md`、`CONTRIBUTING.md`、`SECURITY.md`、`LICENSE`、`COPYRIGHT` 和 `NOTICE`，便于下载者核对安装、贡献与安全报告方式、版权和第三方来源。`ASSETS.txt` 记录版本号、PKG 和源码包的文件名及 SHA-256，可作为发布资产清单使用。

## 下载与安装

1. 从 GitHub Releases 下载 `HP-Laser-102w-Driver-Manager-1.0.0-arm64.pkg` 和同名 `.sha256` 文件。不要使用第三方转载文件。
2. 可选但建议先校验下载文件：

   ```sh
   shasum -a 256 -c HP-Laser-102w-Driver-Manager-1.0.0-arm64.pkg.sha256
   ```

3. 双击 PKG，按安装器提示完成安装。安装器会把 App、固定 CLI、过滤器和驱动资源放到系统位置，但不会预先创建打印队列。
4. 从“应用程序”打开 **HP Laser 102w Driver Manager**。
5. 在“运行环境”中确认显示“固定 CLI 已就绪”。未就绪时点击“重新检查 CLI”；仍失败时重新运行同一版本 PKG。
6. 在“打印机发现”中点击“扫描打印机”，在结果中点击“使用此地址”。也可以在“我的打印机配置”中手动填写地址并点击“检测地址”。
7. 保存目标打印机配置，点击“检查安装条件”，核对安装计划后点击安装计划生成的执行按钮。首次安装通常显示“安装驱动并创建队列”；恢复、升级等场景会显示对应动作名称。
8. 确认操作范围，并在 macOS 管理员授权对话框中授权。授权成功后才会写入系统。
9. 安装完成后查看“打印配置核验”，核验通过后可以在“测试打印”中打印测试页。建议再用普通 PDF 完成一次文档打印。

完整模块说明、系统提示处理、修复和卸载步骤见 [INSTALL.md](INSTALL.md)。

## macOS 提示“已损坏”或无法打开

新版 macOS 会拦截未签名或未公证的应用。按以下顺序尝试：

1. 在 Finder 中右键点击 PKG 或 App，选择“打开”，再在确认对话框中选择“仍要打开”。
2. 如果右键没有“打开”，打开“系统设置 > 隐私与安全性”，在安全提示旁点击“仍要打开”，然后重新打开 PKG 或 App。
3. 如果仍被拦截，可以移除下载隔离属性后重新打开：

   ```sh
   xattr -cr "/Applications/HP Laser 102w Driver Manager.app"
   ```

   对 PKG 也可以对实际下载路径执行同样命令，例如：

   ```sh
   xattr -cr ~/Downloads/HP-Laser-102w-Driver-Manager-1.0.0-arm64.pkg
   ```

   请把路径替换为实际文件路径。路径包含空格时必须加引号。该命令只清除隔离标记，不会修改应用内容或安装包内容。

本项目发布的 PKG 未签名，App 和 CLI 为 ad-hoc 签名；从网络下载或从其他机器拷贝后，仍可能因缺少 Apple Developer ID 签名与公证而触发上述提示。不要为了绕过提示而关闭 Gatekeeper，也不要修改系统文件权限。

## 安全模型

- App 只调用固定路径 `/Library/Printers/HP-Laser-102w/bin/hp102wctl`，不接受任意 shell 命令或自由参数。
- 诊断和预检是只读操作，不申请管理员授权。
- 安装、修复、恢复、移除队列和卸载都是单次显式操作：App 先展示操作范围，再请求 macOS 管理员授权，固定 CLI 在 root 进程中重新校验。
- 取消管理员授权不会执行系统写入。
- 不依赖 Apple Team ID、Developer ID、Helper、XPC、LaunchDaemon 或后台服务批准链路。
- 卸载只处理本工具拥有的队列、过滤器和安装目录内容，不删除 `/Applications` 中的 App，不删除用户偏好，也不执行 `pkgutil --forget`。

## 本地开发与二次打包

### 环境要求

- Apple Silicon（arm64）Mac。
- macOS 26.0 或更新版本，以及对应版本的 Xcode。
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.48.0 或兼容版本。
- Xcode Command Line Tools，提供 `xcodebuild`、`codesign`、`pkgbuild` 和 `pkgutil`。
- 重建 PPD 需要 `ppdc`、`patch` 和 `diff`。

不需要加入 Apple Developer Program。发布脚本会在命令行清空 `DEVELOPMENT_TEAM`，关闭 Release 身份签名，并对 App 和 CLI 使用 ad-hoc 签名。

### 1. 生成工程

工程以 `project.yml` 为源，不要手工维护生成后的 `.xcodeproj`。修改 `project.yml`、增删源码目录或更换 XcodeGen 版本后，重新生成工程：

```sh
xcodegen generate
```

### 2. 配置可选的开发签名

只有需要在 Xcode 中运行带开发身份的 Debug 构建时，才需要这一步。真实 Team ID 只能写入被 `.gitignore` 忽略的本地文件：

```sh
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
```

然后编辑该文件：

```text
DEVELOPMENT_TEAM = 你的_TEAM_ID
```

不要把真实 Team ID、证书、私钥或开发者账号信息写入源码、文档或提交记录。检查本机签名环境和已有发布包状态：

```sh
./Scripts/check-signing.sh
```

### 3. 运行自动化测试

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

当前基线为 `CoreTests` 156 项、`AppCLITests` 64 项，合计 220 项通过。2026-12-14 已在 macOS 26.7.3、Apple Silicon（arm64）环境下复跑通过，0 失败、0 跳过。自动化测试不能替代真实安装、管理员授权和打印验收。

### 4. 构建未签名发布 PKG

```sh
bash Scripts/build-release-pkg.sh
```

脚本会依次完成以下工作：

1. 执行公开树泄漏检查，拒绝本机绝对路径等本地信息。
2. 校验仓库内过滤器和 PPD 的固定 SHA-256。
3. 从 SpliX 上游源码重建 PPD，并与仓库内 PPD 做逐字节比较。
4. 以 Release 配置构建 App 和固定 CLI，关闭身份签名。
5. 组装 App、CLI、过滤器、PPD、许可证和安装脚本的 payload。
6. 对 App 执行 ad-hoc 签名，验证 CLI 的 ad-hoc 签名和 `TeamIdentifier=not set`。
7. 生成未签名组件 PKG，并检查 payload、重定位设置和包签名。

产物位于：

```text
build/GitHubRelease/VerifiedArtifacts/
```

该目录已在 `.gitignore` 中排除。构建脚本不会重新编译 SpliX 过滤器，而是校验仓库内固定版本的 arm64 预编译二进制；如需替换过滤器，必须同时更新源码、构建记录和所有 SHA-256 校验点，不能只替换二进制文件。

### 5. 生成本地 Release 资产

```sh
bash Scripts/prepare-release-assets.sh
```

脚本会从已验收的 PKG 生成源码包、校验文件和 `ASSETS.txt`，并集中到：

```text
build/GitHubRelease/DraftRelease/
```

目录包含 PKG、PKG `.sha256`、源码包、源码包 `.sha256`、`README.md`、`INSTALL.md`、`CONTRIBUTING.md`、`SECURITY.md`、`LICENSE`、`COPYRIGHT`、`NOTICE` 和 `ASSETS.txt`。`README.md` 同时作为 GitHub Draft Release 正文。上传前应确认源码包不包含本机签名配置、内部 `Docs/`、构建目录或个人路径。

### 6. 发布前复核

```sh
bash Scripts/check-public-tree.sh
shasum -a 256 -c checksums.sha256
bash Scripts/rebuild-ppd.sh
cd build/GitHubRelease/DraftRelease
shasum -a 256 -c HP-Laser-102w-Driver-Manager-1.0.0-arm64.pkg.sha256
shasum -a 256 -c HP-Laser-102w-Driver-Manager-1.0.0-source.tar.gz.sha256
cd -
bash Scripts/check-signing.sh
```

`check-public-tree.sh` 在 `Config/Signing.local.xcconfig` 存在时，只在本机内存中读取 Team ID 指纹与公开文件比较，不打印、也不写入该值。

本地验收时，可以把构建产物安装到当前 Mac：

```sh
sudo installer -pkg build/GitHubRelease/VerifiedArtifacts/HP-Laser-102w-Driver-Manager-1.0.0-arm64.pkg -target /
```

这是维护者验收命令，不是普通用户的安装步骤。普通用户应按照上面的“下载与安装”或 [INSTALL.md](INSTALL.md) 在 App 界面中完成操作。

### 7. GitHub Actions

仓库提供 `Static checks` 和 `Tests` 两个 GitHub Actions 工作流，均使用提供 macOS 26 SDK 的 `macos-26` runner。`Static checks` 会扫描本地 Team ID、私钥、绝对用户路径、未跟踪的本地签名配置和内部 `Docs/`，执行 `checksums.sha256` 完整性校验，并从上游 SpliX 源码重建 PPD 做逐字节比对。`Tests` 会再次检查 SDK 版本；如果 runner 环境不满足要求，工作流直接失败，不会把未执行的测试显示为通过。

## 已知限制

- PKG 未签名，App 和 CLI 为 ad-hoc 签名，Gatekeeper 可能显示安全提示。
- 当前只支持 Apple Silicon 和 macOS 26.0 或更新版本。
- 发布包尚未在真实 GitHub 下载路径和独立干净用户环境中完成首次安装、配置、打印和卸载闭环，因此不能宣称已经通过完整发布验收。
- 诊断报告可能包含打印机地址、队列名和本机路径。分享前请先检查内容。

## 文档

- [INSTALL.md](INSTALL.md)：安装、配置、修复和卸载的详细步骤。
- [CONTRIBUTING.md](CONTRIBUTING.md)：开发、测试、提交边界和隐私要求。
- [SECURITY.md](SECURITY.md)：安全报告范围、隐私边界和响应说明。
- [ThirdParty/SpliX-2.0.2/BUILD-NOTES.md](ThirdParty/SpliX-2.0.2/BUILD-NOTES.md)：内嵌 SpliX 过滤器和随包 PPD 的构建记录。

缺陷和功能建议请使用仓库的 Issue 模板。提交日志、截图或诊断内容前，请移除证书、私钥、Team ID、账号、真实打印机地址和本机路径。未修复的安全问题不要发到公开 Issue，处理方式见 [SECURITY.md](SECURITY.md)。

## 许可证

本项目自行编写的 App、CLI、脚本和文档采用 GNU General Public License v2.0 only（`GPL-2.0-only`）。项目版权声明见 [COPYRIGHT](COPYRIGHT)，未经修改的许可证全文见 [LICENSE](LICENSE)，第三方组件、上游来源和商标说明见 [NOTICE](NOTICE)。

内嵌打印过滤器基于 SpliX 2.0.2，沿用上游的 GPL v2。SpliX 的版权归其上游贡献者所有，许可证全文见 [ThirdParty/SpliX-2.0.2/COPYING](ThirdParty/SpliX-2.0.2/COPYING)，作者信息见 [ThirdParty/SpliX-2.0.2/AUTHORS](ThirdParty/SpliX-2.0.2/AUTHORS)。发布包含该过滤器的安装包时，应随同提供许可证、对应源码和构建资料。相关文件位于 [ThirdParty/SpliX-2.0.2](ThirdParty/SpliX-2.0.2)。

本项目不包含 HP 专有驱动代码，也不授予任何 HP 商标或品牌使用权。
