<p align="center">
  <img src="docs/screenshots/icon.png" width="128" alt="QBT Camera icon">
</p>

<h1 align="center">QBT Camera</h1>

<p align="center">
  <b>Your iPhone as a professional webcam for Windows.</b><br>
  USB or Wi‑Fi · a few milliseconds of latency · real depth-based background blur (LiDAR / TrueDepth) ·
  full manual camera control · no watermark, no account, no cloud.
</p>

<p align="center">
  <b>🌐 Language:</b> English · <a href="README_UA.md">Українська</a>
</p>

<p align="center">
  <a href="https://github.com/qbt-studio/qbt-camera/releases/latest"><img src="https://img.shields.io/github/v/release/qbt-studio/qbt-camera?color=0078d4&label=release" alt="Release"></a>
  <img src="https://img.shields.io/badge/platform-Windows%2010%2F11%20%7C%20iOS%2018%2B-7928ca" alt="Platforms">
  <img src="https://img.shields.io/badge/latency-%3C%205%20ms%20(USB)-success" alt="Latency">
  <img src="https://img.shields.io/badge/license-Free%20for%20Use-107c41" alt="License">
</p>

<p align="center">
  <a href="#download">Download</a> ·
  <a href="docs/MANUAL.md">Manual</a> ·
  <a href="#features">Features</a> ·
  <a href="#screenshots">Screenshots</a>
</p>

<p align="center">
  <img src="docs/screenshots/windows-portrait.png" alt="QBT Camera for Windows — portrait background blur computed on the PC">
</p>

---

## Why QBT Camera

The camera in your iPhone is far better than any laptop or USB webcam. QBT Camera brings it to every
Windows app — Zoom, Microsoft Teams, Google Meet, Discord, OBS, browsers — as a regular camera called
**“QBT Camera”**, the way Continuity Camera works on a Mac.

- **Looks like a real lens, not a cut-out.** Background effects use the iPhone’s **LiDAR scanner** and
  **TrueDepth** sensor together with Apple’s person segmentation: blur grows with distance, highlights
  turn into round bokeh, and the edge follows single hairs.
- **Uses your PC’s graphics card.** Edges are refined at full resolution and composited on the GPU of
  your computer — sharper results, and the iPhone stays cool. Or let the iPhone do it all.
- **Instant.** Hardware H.264 on both ends with a low-latency pipeline: a few ms over USB.
- **Yours to control.** ISO, shutter, white balance, focus, zoom, torch and lenses — from the computer.
- **Private.** Everything stays between your iPhone and your PC.

## Features

| | |
|---|---|
| 📷 **Pro camera** | All lenses (0.5×, 1×, telephoto, front), manual ISO / shutter / white balance / focus, zoom, torch, 720p · 1080p · 4K at 30/60 fps |
| 🌫️ **Portrait** | Depth-based lens blur with three blur levels and bokeh, adjustable strength |
| 🖼️ **Replace** | Clean cut-out on studio backdrops, your own picture, or broadcast green for OBS |
| 🟩 **Chroma key** | Automatic screen-color detection, edge softness, green-spill removal |
| 🎨 **Color** | Eight looks plus any `.cube` LUT (DaVinci Resolve, Premiere…) applied on the GPU |
| 🙂 **Face** | Skin smoothing and face-following framing |
| 📜 **Teleprompter** | Text scrolls right next to the front lens — read while looking into the camera; edit it on the PC |
| 🔌 **USB & Wi‑Fi** | Automatic discovery, switches to USB as soon as a cable is plugged in |
| 🎙️ **Audio** | iPhone microphone to the PC |
| 🌓 **Windows 11 design** | Mica, glass panels, light and dark themes, tray mode, starts with Windows |
| 🔋 **Cool and quiet** | Black-screen mode, lighter processing on hot or older iPhones |

## Screenshots

### Windows PC

| Windows — dark | Windows — light |
|---|---|
| ![Camera controls](docs/screenshots/windows-dark.png) | ![Light theme](docs/screenshots/windows-light.png) |
| **Replace background** | **Stream settings & teleprompter** |
| ![Replace](docs/screenshots/windows-replace.png) | ![Stream](docs/screenshots/windows-stream.png) |

### iPhone

| Background & depth | Pro exposure controls | Color looks & retouch |
|:---:|:---:|:---:|
| <img src="docs/screenshots/iphone-background.png" width="260" alt="iPhone background mode with TrueDepth blur"> | <img src="docs/screenshots/iphone-exposure.png" width="260" alt="iPhone manual exposure controls"> | <img src="docs/screenshots/iphone-color.png" width="260" alt="iPhone cinematic color looks and skin smoothing"> |
| **TrueDepth / LiDAR depth blur** | **Manual ISO, shutter & white balance** | **Cinematic looks & skin smoothing** |

| Stream settings & audio | Teleprompter | Black-screen mode |
|:---:|:---:|:---:|
| <img src="docs/screenshots/iphone-stream.png" width="260" alt="iPhone stream presets and audio monitor"> | <img src="docs/screenshots/iphone-prompter.png" width="260" alt="iPhone teleprompter near the camera lens"> | <img src="docs/screenshots/iphone-black-screen.png" width="260" alt="iPhone cool and quiet black screen mode"> |
| **4K/1080p, audio meter & latency** | **Look into camera while reading script** | **Display off, keeps phone cool & streaming** |

## Download

| Platform | Ready file | Alternative / Installer |
|---|---|---|
| 🪟 **Windows** | **[QBTCamera.exe](release/QBTCamera.exe)** | **[QBTCamera-Windows-1.0.zip](release/QBTCamera-Windows-1.0.zip)** (installer package) |
| 📱 **iOS** | **[QBTCamera.ipa](release/QBTCamera.ipa)** | Build from source with Xcode (free Apple ID) |

**Windows installation:** get `QBTCamera-Windows-1.0.zip` (or download from **[Releases](../../releases)**), unzip and run **`Install QBT Camera.cmd`**. You can also run **`QBTCamera.exe`** directly. Details in the **[manual](docs/MANUAL.md)**.

**iPhone installation:**
- **AltStore (Recommended, no Mac needed):** download **`release/QBTCamera.ipa`** and install with **[AltStore](docs/MANUAL.md#option-a-install-via-altstore-windows--mac)** or **[Sideloadly](docs/MANUAL.md#option-b-install-via-sideloadly-windows--mac)**. Free with any Apple ID; AltStore refreshes automatically over home Wi‑Fi.
- **TrollStore:** download `QBTCamera.ipa` and open in TrollStore (permanent install, iOS 14–17.0).
- **From source:** open `ios/QBTCamera.xcodeproj` in Xcode on a Mac and press Run with a free Apple ID — see [Install on iPhone](docs/MANUAL.md#option-d-build-from-source-code-with-xcode-mac-only).
- **App Store:** App Store release coming soon.

### Requirements

- **iPhone:** any model that runs **iOS 18 or later** (iPhone XS / XR and newer, iPhone SE 2nd gen and
  newer), up to iOS 27. LiDAR (Pro models) and Face ID (TrueDepth) give real depth; other cameras use
  the silhouette.
- **Windows:** Windows 10 or 11 (64‑bit) with a DirectX 11 GPU.
- **Connection:** the same Wi‑Fi network, or a USB cable with **Apple Devices** (Microsoft Store) installed.

## Remote camera control

The iPhone app is authoritative for camera capabilities and applies capture changes through
AVFoundation. The Windows studio sends typed commands and follows the phone's confirmed state.
The Stream tab exposes Standard / Depth / Cinematic capture modes and H.264 / HEVC codec selection;
unsupported modes are disabled based on the connected iPhone's capability report. Depth capture and
Cinematic capture are mutually exclusive AVFoundation configurations. USB uses the existing
Apple-device/usbmux path; Wi-Fi uses the local TCP service. This controls QBT Camera's capture
session, not arbitrary iOS system settings.

## How it works

```
iPhone                                              Windows PC
 camera ─► effects ─► H.264 ─┐                    ┌─► GPU decode ─► background compositor ─► preview
 LiDAR / TrueDepth + person ─┤  USB (usbmux)      │      (D3D11 compute: guided filter,        │
   mask ─► matte stream ─────┼──── or Wi‑Fi ──────┤       depth blur, keying, LUT)             ▼
 microphone ─────────────────┘                    └─► audio              “QBT Camera” in every app
```

Only system frameworks are used — AVFoundation, VideoToolbox, Vision, Core Image and Metal on iOS;
Media Foundation, Direct3D 11, Direct2D, DirectComposition, WASAPI and WIC on Windows. No third-party
code.

Developer notes: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Native front-camera framing and codec support

On compatible iOS 26+ front Center Stage formats, the phone app can switch between native 9:16 and 16:9 sensor crops without rotating the handset. The control appears only when the active front-camera format reports both dynamic aspect ratios. Cinematic capture uses the supported TrueDepth / Dual Wide device and Apple's required metadata types; it is not combined with the Center Stage crop path.

The Windows receiver accepts Annex-B H.264 and HEVC elementary streams. HEVC uses the Media Foundation HEVC_ES input subtype and is initialized with the negotiated frame dimensions and frame rate. HEVC playback still depends on a compatible Windows HEVC decoder being installed.

## License

QBT Camera is **free for personal and commercial use as a webcam** (streams, calls, recordings).
The source code is **not** open source: copying, modifying or redistributing it, or publishing apps
built from it, is not allowed without permission. See [LICENSE](LICENSE) and [PRIVACY](PRIVACY.md).

---

<sub>Keywords: iPhone webcam for Windows, use iPhone as webcam PC, Continuity Camera for Windows,
iPhone virtual camera Windows 11, iPhone camera for Zoom / Teams / OBS, LiDAR background blur,
TrueDepth portrait webcam, green screen chroma key webcam, LUT webcam, teleprompter webcam,
Camo alternative, EpocCam alternative.</sub>
