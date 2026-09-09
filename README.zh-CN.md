# Honeycrisp

原生 macOS 菜单栏文件转换器。使用真正的半透明系统材质,文件始终留在 Finder,转换全部在本机完成。没有 workspace 窗口,没有 Dock 场景,不依赖任何第三方引擎。

English version: [README.md](README.md)

## 使用

1. 打开 Honeycrisp,菜单栏出现转换图标。没有主窗口,Dock 也没有图标。
2. 在 Finder 或桌面上按住 **Shift** 拖动一个文件,移到格式花瓣上松开即可转换。
3. 拖动时加按 **Option** 切换到工具环(压缩、缩放、裁剪、剪辑、PDF)。
4. 新文件保存到原文件旁;重名自动编号,绝不覆盖原文件。

也可从菜单栏的 **Convert a File...** 用原生文件选择器开始。格式环中方向键选择、Return 应用、Escape 关闭,Option 只在 Honeycrisp 自己的环内切换模式——Finder 的 Return 重命名功能不受影响。

**Trim Video(视频剪辑)** 提供带缩略图的双端时间轴:拖动左右把手设置 Start / End,选区外变暗,两端不能交叉且始终保留至少一帧源画面。在时间轴内拖动可预览选区画面,也可直接编辑秒数。按播放按钮或 Space 预览选区,播放到 End 停止,再次播放从 Start 重新开始;Reset 恢复完整范围。

窗口通过顶部标题区拖动;时间轴、裁剪选框等控件独立响应鼠标,互不干扰。

## 完成通知

转换成功后关闭进度面板,发送静音 macOS 系统通知;点击通知可在 Finder 中定位结果。首次完成转换时系统会请求通知权限。通知被关闭或受专注模式影响时,仍可从菜单栏的最近记录找到结果,**Notification Settings...** 提供系统通知设置入口。

快速转换不显示进度面板;较长的任务保留进度和取消操作。错误或源目录不可写时显示必要的提示面板,待保存的结果也可从菜单栏重新处理。

## 能力

| 类别 | 支持内容 |
|---|---|
| 图像 | PNG / JPG / HEIC / TIFF / GIF / PDF,带 JPEG 质量、缩放、裁剪 |
| 视频 | MP4 / MOV(H.264 或 HEVC),GIF 导出、提取音频、剪辑、画面裁剪 |
| 音频 | M4A / WAV / FLAC / CAF |
| PDF | 全部页面 300 DPI 导出 PNG/JPG、文本提取、合并与分割、由图像或文本生成 |
| 压缩包 | ZIP / TAR / GZIP 与解压 |

输出列表按系统实际提供的编码器生成。

## 当前限制

- **WebP 与 SVG** 仅支持输入,没有 WebP 编码或矢量 SVG 输出。
- **GIF 视频导出**最长 60 秒。
- **WAV / CAF / FLAC** 目前为 16-bit PCM;FLAC 使用 verbatim 帧,体积接近未压缩音频。
- **未实现:** MP3 编码、MKV、RAR、PDF → DOCX、OCR,以及复杂 SVG 的 WebKit 回退。
- 系统编解码器无法读取的文件会报错,不捆绑额外解码器。

运行时不需要 ffmpeg 或其他外部工具。

## 构建

需要 macOS 15+ 与 Swift 6 工具链(Xcode 或 Command Line Tools)。当前在 Apple Silicon、macOS 26.6.2 上开发。

```sh
bash build.sh
```

生成 `build/Honeycrisp.app`,ad-hoc 签名,自用构建,未做公证。更新后先退出旧进程,再打开新应用。

Debug 构建保留符号并使用独立的 bundle ID:

```sh
bash build.sh debug
swift test
```

Debug 包位于 `build/Debug/Honeycrisp.app`,界面与 Release 一致,没有测试开关。可用 Xcode 打开 `Package.swift` 查看和调试源码。

## 验证

自动回归覆盖图片、视频、音频、PDF、归档与文件安全的转换、剪辑预览加载、时间范围、播放边界,以及交付与通知内容。Finder 拖动流程、工具切换、图片输出、剪辑、菜单栏与系统通知显示已经用户实机验收;原生拖放与通知权限仍需人工复测。

交互设计决策与实现记录见内部文档 `DESIGN.md` 与 `PLAN.md`(不在本仓库中)。
