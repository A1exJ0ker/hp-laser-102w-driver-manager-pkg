# SpliX 2.0.2 构建记录

## 1. 上游源码

- 项目：SpliX
- 上游仓库：https://github.com/OpenPrinting/splix
- 版本：2.0.2
- Git tag：2.0.2
- Git commit：9bde257882a1ebcf15a97ff4685d34053383e3f8
- 许可证：GNU General Public License v2.0

随项目发布的上游源码位于 `source/`，包含上游许可证和作者信息。上方的 Git tag 和 commit 用于追溯源码版本。

## 2. 首发过滤器

- 文件：`rastertoqpdl`
- 目标架构：Apple Silicon / arm64
- 文件位置：`Drivers/HP-Laser-102w/arm64/rastertoqpdl`
- SHA256：

  `ed253f2635016ac09815506d83cfd15a7d4f9db2318f65032e667b1604dfb4b0`

该文件为 Mach-O 64-bit arm64 可执行文件。

## 3. 构建源码核查

对上游源码目录与构建源码目录进行比较后，未发现源码文件差异。

已发现的目录差异为：

- 构建源码目录额外包含 `.defs.mk`
- 构建源码目录包含 `optimized/` 构建产物目录

关键源码文件 `src/rastertoqpdl.cpp`、`src/document.cpp` 和 `src/compress.cpp` 未发现未提交修改。

## 4. 已知构建配置

根据项目构建操作记录，构建时使用过以下选项：

- `DISABLE_JBIG=1`
- `DISABLE_THREADS=1`

源码中的 `module.mk` 显示，这些选项会影响相应功能宏定义及链接配置。

**证据限制：** 当前未保留完整的历史构建命令和构建日志。上述选项来自项目操作记录，无法仅凭现存文件独立还原或验证完整编译过程。其他编译参数、工具链版本及 SDK 版本也尚未完整记录。

因此，当前记录不构成可重复构建证明。

## 5. 动态依赖核查

通过 `otool -L` 检查，过滤器包含以下动态依赖：

- `/usr/lib/libcups.2.dylib`
- `/usr/lib/libcupsimage.2.dylib`
- `/usr/lib/libc++.1.dylib`
- `/usr/lib/libSystem.B.dylib`

未发现第三方动态库依赖。

该检查不能排除静态链接的第三方代码。

### 5.1 发布构建不会重新编译过滤器

`Scripts/build-release-pkg.sh` 不重新编译 SpliX。它会先校验仓库内
`Drivers/HP-Laser-102w/arm64/rastertoqpdl` 的固定 SHA-256，再把该文件放入 PKG。
因此本仓库可以复核包装、签名和 payload，但不能仅凭发布脚本从上游源码
重新生成同一份过滤器二进制。

如需替换过滤器，必须同时完成以下工作：

1. 保留生成该二进制的源码、编译选项、工具链版本和构建日志；
2. 更新 `Drivers/HP-Laser-102w/arm64/rastertoqpdl`；
3. 更新 `Drivers/HP-Laser-102w/manifest.json`、本文件和 `checksums.sha256` 中的摘要；
4. 更新 `Scripts/build-release-pkg.sh` 与 `Scripts/pkg-scripts/postinstall` 中固定校验的 SHA-256；
5. 重新执行安装、打印、诊断、修复和卸载验收。

只替换二进制而不更新上述校验点，发布脚本或安装脚本会拒绝继续。

## 6. 首发 PPD

- 文件：`HP-Laser-102w.ppd`
- 来源：上游 SpliX 的 `ppd/hp.drv.in` 中的「HP Laser 10x Series」驱动块，
  经上游 `source/ppd/compile.sh` 预处理后用 `ppdc` 编译，再由本项目做受控裁剪。
- SHA256：

  `181eec621b0ec3cfbd4a503e08f17755fac69fb28c2cda2e312ad1c502671475`

### 6.1 可重现重建

`hp.drv.in` 使用上游自定义的 `#import` 指令，`ppdc` 不能直接读取该模板。
正确入口是先运行上游 `compile.sh` 展开 `#import`，再交给 `ppdc` 生成 PPD。

重建并校验：

```sh
Scripts/rebuild-ppd.sh
```

脚本会：

1. 把上游 `.in`、`.defs` 和 `compile.sh` 复制到临时目录；
2. 运行 `sh ./compile.sh hp.drv.in -I . -d ./` 生成 `laser10x.ppd`；
3. 应用 `patch/HP-Laser-102w.ppd.patch`；
4. 与仓库内 `Drivers/HP-Laser-102w/PPD/HP-Laser-102w.ppd` 做逐字节 `cmp`。

### 6.2 相对上游生成结果的本地改动

完整改动记录在 `patch/HP-Laser-102w.ppd.patch`，主要包括：

- 默认分辨率从上游的 1200 dpi 改为 300 dpi（`*DefaultResolution: 300dpi`）。
  上游生成结果包含 600 dpi 和 1200 dpi，本机型按 300 dpi 出图更稳定，
  因此裁剪为单一的 300 dpi 选项。
- 因为 PPD 用绝对路径引用过滤器，而本项目把过滤器装到
  `/usr/local/libexec/cups/filter/rastertoqpdl`，`*cupsFilter` 行按该绝对路径
  写入。
- 按 HP Laser 102w 的实际能力裁剪纸张列表，只保留 Letter、Legal、A4、
  Executive、Env10、EnvMonarch、EnvC5、EnvDL、B5、A5 和 Oficio。
- 移除上游模板自动带入的手动双面标记和双面打印选项。

主要配置包括：

- 默认分辨率：300 dpi
- 色彩模式：Gray
- QPDL 版本：3
- PacketSize：512
- 使用绝对路径 `/usr/local/libexec/cups/filter/rastertoqpdl` 指定过滤器

上游源码树 `source/src/` 未做改动；改动集中在 PPD 文本层，未改动 SpliX 的
C++ 源码，因此随包提供的 `source/` 即对应二进制所需的可对应源码。PPD 本身
按衍生作品处理，适用 GPL v2；其原文可对照 `source/ppd/hp.drv.in` 和
`patch/HP-Laser-102w.ppd.patch` 复核。

## 7. 实机验证记录

此前对修改后的过滤器方案进行过真实打印测试，覆盖：

- A4 图形 PDF：文字、线条、矩形、灰度和几何图形
- Word 综合文档：正文、表格、图片和常规页面

已观察到上述测试内容能够正常打印，未发现黑块、内容缺失或明显错位。

页眉、页脚的小字号文字清晰度一般，具体原因尚未确认。

以上是既有实机测试结果，不代表所有打印场景均已验证，也不代表新安装工具的安装、修复和卸载流程已经通过测试。

