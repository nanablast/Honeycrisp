<div align="center">

# Honeycrisp

**在 Finder 拖拽文件时即时呼出于指针旁的 macOS 轻量本地媒体格式转换与工具轮盘。**

[![Platform: macOS 15+](https://img.shields.io/badge/macOS-15%2B-0A84FF?style=flat-square&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org/)
[![On-Device Frameworks](https://img.shields.io/badge/Processing-100%25%20Local-FF6B35?style=flat-square)](#)

[English](README.md) | 简体中文

<br />

<img src="docs/media/format-ring.png" alt="Honeycrisp 格式转换轮盘" width="840" />

</div>

---

## 动态演示

<div align="center">
  <img src="docs/media/demo.gif" alt="Honeycrisp 拖拽转换与裁剪演示" width="800" />
  <br />
  <sub>
    需要更清晰画质？<a href="docs/media/demo.mp4">观看 1280×800 H.264 完整视频 (demo.mp4)</a>
  </sub>
</div>

---

## 界面展示

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/media/format-ring.png" alt="格式转换轮盘" width="100%" />
      <br />
      <sub><strong>格式轮盘（按住 <code>⇧ Shift</code>）</strong> — 在 Finder 拖拽文件时直接贴近光标弹出目标格式扇区。</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/media/tools-ring.png" alt="编辑工具轮盘" width="100%" />
      <br />
      <sub><strong>工具轮盘（<code>⇧ Shift + ⌥ Option</code>）</strong> — 呼出压缩、缩放尺寸、裁剪、旋转或视频截取工具。</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/media/trim-video.png" alt="视频片段截取面板" width="100%" />
      <br />
      <sub><strong>视频截取面板</strong> — 帧级精度起止滑块、缩略图预览条，支持导出 MP4 / MOV / GIF。</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/media/crop-image.png" alt="图片裁剪与完成通知卡片" width="100%" />
      <br />
      <sub><strong>图片裁剪与任务通知</strong> — 比例预设与实时像素预览，无损将结果保存至原文件旁。</sub>
    </td>
  </tr>
</table>

---

## 使用方式

1. 启动 `Honeycrisp.app`，应用会常驻于系统菜单栏。
2. 在 Finder 中拖起一个（或多个同类）文件并按住 **`Shift`**：指针旁即会弹出扇形 **格式轮盘（Format Ring）**。
3. 将文件悬停至目标格式扇区（或用方向键/数字键切换），松开鼠标或松开 **`Shift`** 即可自动完成转换并保存在原文件同目录（重名时自动顺延命名如 `filename (1)`）。
4. 在按住 `Shift` 时同时按住 **`Option`**（或点击轮盘中心切换模式），即可进入 **工具轮盘（Tools Ring）**，弹出图片压缩/调尺寸/裁剪/旋转、视频截取/裁剪/压缩、音频剪辑或 PDF 合并/拆分/压缩面板。

### 完成通知

悬浮任务卡片会实时展示处理进度与完成提示，从打包好的 `.app` 启动时也会注册一次 macOS 系统通知。对于生成单个输出文件的操作，点击结果可在 Finder 中直接定位文件；所有处理均为非破坏性写入，永不覆盖原始文件。

---

## 功能矩阵

| 文件类型 | 格式转换（Format Ring） | 编辑工具（Option / 工具模式） |
|---|---|---|
| **图片** | JPG、PNG、HEIC（取决于硬件/系统编码支持）、TIFF、GIF、WebP*、PDF、TXT（Vision OCR） | 压缩体积（JPG / HEIC）、锁定比例调尺寸、裁剪（支持比例预设）、旋转 / 翻转 / 清除元数据 |
| **视频** | MP4、MOV、GIF、M4A（提取音频） | 截取视频（支持导出 MP4 / MOV / GIF 及帧率、分辨率选择）、画面裁剪、视频压缩 |
| **音频** | M4A、WAV、MP3* | 音频裁剪 |
| **PDF** | 逐页导出图片（PNG / JPG）、提取文本 TXT | 合并多份 PDF、按页码范围拆分 PDF、PDF 体积压缩 |
| **文档 / 文本** | DOCX / RTF / HTML / Markdown / 纯文本互转及导出 PDF | — |

<sub>所有处理均完全本地运行，基于 macOS 原生框架（`ImageIO`、`AVFoundation`、`PDFKit`、`Vision`、`AppKit`、`CoreImage`）。</sub>

---

## 当前限制

- 仅支持 **macOS 15+**。
- 个别编解码器（如 HEIC 编码、WebP 动图或 MP3 编码）受宿主系统或编码器支持情况限制。
- 多文件批量处理默认顺序队列运行以控制内存与磁盘 I/O 峰值；PDF 转图片会按页编号生成多张文件于原文件旁。

---

## 构建与验证

```bash
# 构建 Release 版 .app（输出位于 build/Honeycrisp.app）
bash build.sh

# 构建 Debug 版
bash build.sh debug

# 运行 Core 与 App 测试套件
swift test
```

> 核心转换流水线、几何裁切算法、文件防重名逻辑及编辑面板交互均由 `HoneycrispCoreTests` 与 `HoneycrispAppTests` 覆盖验证。
