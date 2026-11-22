<div align="center">

# Honeycrisp

**A lightweight macOS media utility anchored around the pointer during Finder file drags.**

[![Platform: macOS 15+](https://img.shields.io/badge/macOS-15%2B-0A84FF?style=flat-square&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org/)
[![On-Device Frameworks](https://img.shields.io/badge/Processing-100%25%20Local-FF6B35?style=flat-square)](#)

English | [简体中文](README.zh-CN.md)

<br />

<img src="docs/media/format-ring.png" alt="Honeycrisp Radial Format Ring" width="840" />

</div>

---

## Live Demo

<div align="center">
  <img src="docs/media/demo.gif" alt="Honeycrisp Drag-and-Drop Conversion Demo" width="800" />
  <br />
  <sub>
    Prefer full resolution? <a href="docs/media/demo.mp4">Watch full 1280×800 H.264 video (demo.mp4)</a>
  </sub>
</div>

---

## Gallery

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/media/format-ring.png" alt="Format Conversion Ring" width="100%" />
      <br />
      <sub><strong>Format Ring (<code>⇧ Shift</code>)</strong> — Hold Shift while dragging files to snap directly to target formats.</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/media/tools-ring.png" alt="Tools Ring" width="100%" />
      <br />
      <sub><strong>Tools Ring (<code>⇧ Shift + ⌥ Option</code>)</strong> — Compress, resize, crop, transform, or trim right at the cursor.</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/media/trim-video.png" alt="Trim Video Panel" width="100%" />
      <br />
      <sub><strong>Trim Video</strong> — Frame-accurate start/end handles, filmstrip scrubber, and MP4 / MOV / GIF export.</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/media/crop-image.png" alt="Crop Image & Job Notification" width="100%" />
      <br />
      <sub><strong>Crop & Completion Card</strong> — Interactive aspect presets & dimensions with non-destructive outputs beside originals.</sub>
    </td>
  </tr>
</table>

---

## Usage

1. Run `Honeycrisp.app`. It lives in the menu bar (`Honeycrisp` icon).
2. Drag a file (or several files of matching kinds) in Finder and press **`Shift`**: the radial **Format Ring** opens near the pointer.
3. Hover over a format petal (or press Tab / number keys) and release the drag or **`Shift`** to convert and save beside the original file (`filename (1)` if a file with that name exists).
4. Hold **`Option`** (`⌥`) while pressing `Shift` (`⇧`)—or switch modes from the center tile—to open the **Tools Ring** for size/compression, resizing, cropping, transforming, video trimming/compression, audio trimming, or PDF merge/split/compress panels.

### Completion Notifications

The floating job card displays completion notifications, and macOS notification banners are requested once when launched from a bundled `.app`. For single-file exports (or multi-file operations producing a single output such as PDF merge), selecting **Show in Finder** opens the resulting file in Finder. All conversions write new files next to originals and never overwrite source files.

---

## Capabilities

| File Type | Convert (`Format Ring`) | Tools (`Option / Tools Mode`) |
|---|---|---|
| **Images** | JPG, PNG, HEIC (when supported by hardware/OS), TIFF, GIF, WebP*, PDF, TXT (Vision OCR) | Compress (JPG / HEIC), Resize (aspect lock), Crop (aspect presets), Rotate / Flip / Strip Metadata |
| **Video** | MP4, MOV, GIF, M4A (audio extraction) | Trim Video (MP4 / MOV / GIF with FPS & resolution options), Crop Video, Compress Video |
| **Audio** | M4A, WAV, MP3* | Trim Audio |
| **PDF** | Images (PNG/JPG per page), TXT (text extraction) | Merge PDFs, Split PDF (page ranges), Compress PDF |
| **Documents / Text** | DOCX / RTF / HTML / Markdown / Plain Text cross-conversion & PDF | — |

<sub>All conversions run locally on macOS using native Apple frameworks (`ImageIO`, `AVFoundation`, `PDFKit`, `Vision`, `AppKit`, `CoreImage`).</sub>

---

## Current Limits

- Requires **macOS 15+** on Apple Silicon or Intel Macs supported by macOS 15.
- Certain output formats (such as encoding HEIC, animated WebP, or MP3) depend on OS/codec availability on the host Mac.
- Large batch operations run sequentially to keep disk I/O and memory bounded; multi-page PDF exports write numbered pages alongside the source document.

---

## Build & Verification

```bash
# Release .app build (outputs to build/Honeycrisp.app)
bash build.sh

# Debug build
bash build.sh debug

# Run unit & app test suites
swift test
```

> All core conversion pipelines, geometry calculations, filename collision helpers, and UI editor flows are covered by `HoneycrispCoreTests` and `HoneycrispAppTests` via `swift test`.
