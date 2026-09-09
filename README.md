# Honeycrisp

A native macOS menu-bar file converter with real translucent system materials — files stay in Finder, and all conversion happens on your Mac. No workspace window, no dock scene, no third-party engines.

中文版说明见 [README.zh-CN.md](README.zh-CN.md)。

## Highlights

- **Works where your files are.** Hold **Shift** while dragging a file in Finder or on the desktop, drop it on a format petal, and release. A converted copy appears right next to the original — nothing is ever overwritten, and duplicate names are numbered automatically.
- **Genuine native UI.** Transparent panels built on `NSVisualEffectView`, SF Pro, SF Symbols, and standard drag-and-drop — not a simulated backdrop.
- **Conversion stays on-device.** Apple frameworks and built-in system utilities only. No ffmpeg at runtime, no network, no uploads.

## Usage

1. Launch Honeycrisp — a conversion icon appears in the menu bar. There is no main window and no Dock icon.
2. In Finder or on the desktop, hold **Shift** and drag one file onto the format ring, move onto a petal, and release.
3. Hold **Option** during the drag to switch to the tools ring (compress, scale, crop, trim, PDF).
4. Results are saved next to the source file; name collisions get a new numbered name.

You can also start from the menu bar's **Convert a File...** for a native file picker. In the ring, arrow keys select, Return applies, Escape closes, and Option switches modes — only inside Honeycrisp's own ring, so Finder's Return-to-rename keeps working untouched.

**Trim Video** presents a thumbnail filmstrip with two handles: drag them to set Start and End, dimming everything outside the selection; the handles can never cross and always keep at least one source frame. Scrub inside the filmstrip to preview, or edit the seconds fields directly. Play (or Space) previews the selection and stops at End; playing again restarts from Start. Reset restores the full range.

Panels are moved by dragging their title header; the timeline, crop overlay, and other controls respond to mouse drags independently.

## Completion notifications

When a conversion finishes, the progress panel closes and a silent system notification is posted; clicking it reveals the result in Finder. macOS asks for notification permission on your first completed conversion. If notifications are disabled or hidden by Focus, recent results stay reachable from the menu bar, and **Notification Settings...** opens the system settings.

Quick conversions skip the progress panel entirely; longer jobs keep a progress view with cancellation. Errors and unwritable source directories show a compact panel because they need attention — unsaved results can be re-processed from the menu bar.

## Capabilities

| Category | What you can do |
|---|---|
| Images | PNG / JPG / HEIC / TIFF / GIF / PDF — with JPEG quality, scaling, and cropping |
| Video | MP4 / MOV (H.264 or HEVC) — GIF export, audio extraction, trimming, cropping |
| Audio | M4A / WAV / FLAC / CAF |
| PDF | Rasterize all pages at 300 DPI to PNG/JPG, extract text, merge and split, create from images or text |
| Archives | ZIP / TAR / GZIP, plus extraction |

The output list is generated from the encoders your system actually provides.

## Current limits

- **WebP and SVG** are accepted as inputs; there is no WebP encoding or vector SVG output.
- **GIF video export** is capped at 60 seconds.
- **WAV / CAF / FLAC** are 16-bit PCM for now; FLAC uses verbatim frames, so file size is close to uncompressed PCM.
- **Not implemented:** MP3 encoding, MKV, RAR, PDF → DOCX, OCR, or a WebKit fallback for complex SVG.
- Files the system codecs cannot read are reported as errors — no extra decoders are bundled.

No runtime dependency on ffmpeg or other external tools.

## Build

Requires macOS 15+, Swift 6 toolchain (Xcode or Command Line Tools). Developed on Apple Silicon, macOS 26.6.2.

```sh
bash build.sh
```

Produces `build/Honeycrisp.app`, ad-hoc signed for personal use (not notarized). Quit any running copy before launching a fresh build.

Debug builds keep symbols and a separate bundle ID:

```sh
bash build.sh debug
swift test
```

The debug app lives at `build/Debug/Honeycrisp.app` with the same UI — no test switches. Open `Package.swift` in Xcode to inspect and debug the sources.

## Verification

Automated regression tests cover image, video, audio, PDF, archive, and file-safety conversions, clip-preview loading, trim ranges, playback boundaries, and delivery/notification content. Finder drag flows, tool switching, output images, trimming, menu-bar behavior, and notification display were verified by the user on real hardware; native drag-drop and notification permission still need hands-on acceptance.

Interactive design decisions and implementation notes are tracked internally in `DESIGN.md` and `PLAN.md` (not part of this repository).
