# Blue Splat

**Walk through a room with your iPhone. Get a 3D copy of it, and an honest answer about which parts came out badly.**

Blue Splat records a room, builds a small preview on the phone and trains a sharper model on your own Mac with Gaussian Splatting. Then it compares the result with photos the model never saw. If a wall came out wrong, it tells you to record it again.

Your photos go from your iPhone to your Mac. No account, no cloud.

> **Experimental.** This is a lab project, tested by one person with one iPhone and one Mac mini. It is not on the App Store and has had no security audit.

*En español: Blue Splat escanea una habitación con el iPhone, la convierte en 3D en tu propio Mac y te dice qué partes salieron mal. Está en pruebas.*

## The same dryer, two scans

![A real photo of a dryer beside a clean 3D render of it](docs/media/good.jpg)

![A real photo of a dryer beside a melted 3D render of it](docs/media/recapture.jpg)

On the left, a real photo that was kept out of training. On the right, the model seen from the same place. Blue Splat marked the first scan as *good* and the second as *recapture*.

## Results so far

Six scans that were scored, all of them, not the best ones. Settings changed between scans, so this is a log, not a benchmark.

| Scan | Training photos | Steps | Width | COLMAP | PSNR | SSIM | Verdict |
|---|---:|---:|---:|:---:|---:|---:|---|
| 1 | 180 | 7,000 | 1920 | no | 25.39 dB | 0.902 | recapture |
| 2 | 405 | 7,000 | 1920 | no | 24.97 dB | 0.875 | recapture |
| 3 | 375 | 20,000 | 960 | no | 27.86 dB | 0.911 | **good** |
| 4 | 159 | 20,000 | 1920 | yes | 26.42 dB | 0.882 | **good** |
| 5 | 403 | 20,000 | 1920 | yes | 24.02 dB | 0.882 | recapture |
| 6 | 99 | 20,000 | 1920 | yes | 25.60 dB | 0.816 | recapture |

*Good* needs at least 26 dB and 0.88 SSIM. *Photo* needs 30 dB and 0.95; no scan has reached it. The limits are targets chosen for this project, not a standard.

## How it works

```mermaid
flowchart LR
  A[iPhone: photos, position, LiDAR] --> B[Preview on the phone]
  A -->|while you record| C[Mac: check every file]
  C --> D[COLMAP corrects the camera positions]
  D --> E[Brush trains the model]
  E --> F[Score it on photos it never saw]
  F -->|3D model + weak walls| A
```

- **Capture.** ARKit gives the position of each photo. Exposure is locked and blurred moments are skipped.
- **Honest scoring.** One in ten photos is held out. Half of those return to training; the rest are used only for the score.
- **Weak walls.** Bad views are traced to the wall they were facing, using RoomPlan.
- **Safe fallback.** If COLMAP places fewer than 90 % of the photos, the phone's own positions are used.
- **Transfers.** Each file carries its SHA-256 and can be sent again after a cut.

## What does not work well yet

- Plain walls and ceilings: with no detail, the model guesses.
- Reflections and glass.
- Fast turns: the photos come out blurred and training cannot fix that.
- The phone preview is small. The good model comes from the Mac.

## Try it

You need an iPhone with LiDAR (iOS 17.2 or later), a Mac with Apple silicon, Xcode, Rust, Node.js and [COLMAP](https://colmap.github.io). Expect to compile things.

1. Get the two engines and apply the changes in `patches/`:

   ```bash
   mkdir -p vendor && cd vendor
   git clone https://github.com/ArthurBrussee/brush.git
   git -C brush checkout d43bd1e6b232c4d85112bdf7ad1c317b3973915e
   git -C brush am ../../patches/brush/*.patch
   git clone -b brush/fixes-68fff47 https://github.com/ArthurBrussee/cubecl.git
   git -C cubecl am ../../patches/cubecl/*.patch
   ```

2. Build Brush for the Mac and for the iPhone:

   ```bash
   cd brush
   cargo build --release -p brush-cli
   rustup target add aarch64-apple-ios
   cargo build --release -p brush-c --target aarch64-apple-ios
   cd ../..
   ```

3. Build the scoring tool and start the worker:

   ```bash
   swiftc -O tools/quality-score.swift -o tools/quality-score
   BS_HOST=127.0.0.1 node worker/server.js
   ```

   The first start creates a private key in `worker/token.txt`. To reach the Mac from the phone, set `BS_HOST` to the Mac's [Tailscale](https://tailscale.com) address. The worker speaks plain HTTP, so keep it inside that private network and never open the port to the internet.

4. Open `ios/BlueSplatLab/BlueSplatLab.xcodeproj`, choose your own signing team and run it on the phone.

5. To link the Mac, put a file named `bluesplat-mac.json` in the app's Documents folder:

   ```json
   {"hosts": ["100.x.y.z"], "port": 4733, "token": "the key from worker/token.txt"}
   ```

A scan contains photos of your home. Look at them before you share a model.

## Built on

[Brush](https://github.com/ArthurBrussee/brush) trains the models, [CubeCL](https://github.com/tracel-ai/cubecl) runs them on the graphics chip and [COLMAP](https://colmap.github.io) corrects the cameras. Blue Splat adds the capture app, the worker, the scoring and the changes in `patches/`.

Made by [Blue Studio Lab](https://github.com/Blue-Studio-Lab) with help from Claude.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE) for the other projects.
