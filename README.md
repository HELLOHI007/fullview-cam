# FullView Cam

A lightweight native macOS app for viewing the **widest uncropped video stream macOS exposes** for any webcam — built-in, USB/UVC, Continuity Camera, or Desk View.

> **Important macOS hardware limitation (Center Stage cameras)**
>
> On Apple Silicon Macs with a built-in 12MP Center Stage webcam (e.g., M4 MacBook Air/Pro), **macOS does not expose the raw 12MP sensor to any third-party app** — neither through `AVFoundation` nor through public `CoreMediaIO`. Apple's system camera pipeline sits upstream and only exposes pre-processed `420v` streams (e.g., `1552×1552`, `1760×1328`, `1920×1080`, `1328×1760`, `1080×1920`, `1280×720`, `640×480` on M4 MacBook Air, with `availableRawPhotoPixelFormatTypes == []`).
>
> FullView Cam locks `centerStageControlMode = .app` with `isCenterStageEnabled = false` by default (restoring Control Center on quit) to stop dynamic tracking/zooming where macOS honors it, applies zero app-side cropping, and reports truthfully when macOS still flags Center Stage as active upstream.

## Features

- **Sensor Privacy Map (reconstruct visible FOV)**:
  - **Sweep Formats**: Automatically cycles through the largest resolution of each aspect ratio (`1:1`, `4:3`, `16:9`, `3:4`, `9:16`, etc.) with Center Stage off and aligns their exact footprints onto a single canvas.
  - **Center Stage Pan Map**: Turns Center Stage ON and uses `Vision` person segmentation (`VNGeneratePersonSegmentationRequest`) + corner ZNCC matching + upright RANSAC similarity alignment to stitch newly revealed background pixels as you move around and steer Center Stage's pan/zoom window.
  - Exports the stitched map as PNG (`Save Map PNG`) and shows a live green crop box moving inside the revealed area.
- **Guaranteed no app-side cropping**: Uses `AVCaptureVideoPreviewLayer` with `.resizeAspect` and zero software cropping or scaling.
- **Sensor format explorer**: Lists every format exposed by the camera (pixel dimensions, aspect ratio, megapixels, FPS range, pixel format FourCC) and auto-highlights **`MAX`** (largest pixel area), **`TALLEST`**, and **`WIDEST`** modes so you can spot when a 4:3/3:2 mode reveals more vertical space than 16:9.
- **Crop comparison overlay**: Toggle `16:9`, `16:10`, `3:2`, `4:3`, `5:4`, `1:1`, `4:5`, `9:16`, or `21:9` guides directly on the live feed to see the exact percentage and pixels hidden by standard crops.
- **System effect detection**: Detects active macOS Center Stage, Portrait Effect, Studio Light, and Background Replacement — and lets you turn Center Stage off directly (handing control back to Control Center on quit).
- **Live ground-truth diagnostics**: Displays actual delivered `CVPixelBuffer` dimensions, FourCC, and measured FPS alongside the requested format.
- **Raw uncropped snapshots**: Save full-resolution PNG (`⌘S`) or copy to clipboard (`⇧⌘C`).
- **Window sizing**: Fit window to the camera's exact aspect ratio (`⇧⌘F`), resize to 100% native pixels (`⌘1`), or enter Full Screen.

## Build & Run

```bash
chmod +x build.sh
./build.sh
open "FullView Cam.app"
```

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⌘E` | Select max sensor area format |
| `⌘R` | Refresh connected cameras |
| `⌘S` | Save uncropped snapshot (PNG) |
| `⇧⌘C` | Copy frame to clipboard |
| `⇧⌘F` | Fit window to exact aspect ratio |
| `⌘1` | 100% native pixel size |
| `⌘I` | Toggle inspector sidebar |
| `⌘\` | Toggle floating HUD |
| `⇧⌘B` | Toggle sensor edge border & brackets |
| `⇧⌘G` | Toggle rule-of-thirds grid & crosshair |
| `⇧⌘M` | Mirror preview horizontally |
