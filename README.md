English | [中文](README.zh.md)

# System Check

The checking apps written for [hakios-alioth](https://github.com/xiongnemo/hakios-alioth) -- iOS 16.5 on the Redmi
K40 / POCO F3 / Xiaomi Mi 11X -- in one app with eight tabs. It has been tried on that port only.

| Tab | Was | What it does |
|---|---|---|
| GPU | GPU Check | Every graphics capability an iOS game may use, one test at a time: OpenGL ES 1/2/3, texture and compressed formats, extensions, presenting, GLKit, CADisplayLink, Core Image, Metal, SceneKit, SpriteKit. Each is PASS / FAIL / SKIP; one that crashes or hangs the app is marked CRASHED / HUNG and skipped from then on |
| Metal | Metal Check | The Metal an app can find (the system, the GPU's kernel service, device discovery, the private parts the port's driver uses). If Metal has no device of its own, the app registers the port's driver, then runs about a hundred small tests: command queues, clears, triangles, compute, textures, blending, depth and stencil, 4x MSAA and its resolves, heaps, function constants, blits, SIMD-group and quad functions (shuffle-and-fill, rotate, ballots and votes checked for the width each thread reports), SIMD-group matrices (8x8 multiply, transposed loads and stores, half precision), sample positions at 4x, atomics, threadgroup memory, occlusion queries, MetalPerformanceShaders image kernels, SpriteKit, SceneKit and MTKView. Most shaders come from [ios-alioth-devtools](https://github.com/xiongnemo/ios-alioth-devtools), some are compiled on the phone. MapKit is not tested: its map data needs Apple's servers (see [Map](https://github.com/xiongnemo/ios-map)) |
| Video | VideoCheck | A 6-second test video (ffmpeg's testsrc2) looped with AVPlayer and AVPlayerLayer, with the player's state |
| Sensors | Sensor Check | Every sensor and hardware input, live: light, proximity, accelerometer, gyroscope, magnetometer, barometer, pedometer, compass, location, battery, microphone, cameras, Bluetooth, orientation, volume buttons, the display's frame rate, touch, haptics |
| Motion | Motion Test | A 3D phone that turns with this one (Core Motion's attitude), with the accelerometer, gyroscope and device-motion values below it |
| GPS | (new) | In the manner of GPS Status: a sky plot of the satellites, a signal bar for each, and the fix (satellites in view and used, accuracy, position, altitude, speed, course). Two sources side by side: iOS's own (Core Location), and the satellites the port's kernel reads from the modem (sysctl `kern.hakios.gnss`; iOS gives apps no satellite list, so other devices have only the first) |
| Effects | (new) | The "frosted glass" of apps such as Telegram on iOS 16, one piece at a time, each run for 10 seconds over moving content: frame rate, late frames, the slowest frame. UIVisualEffectView, CABackdropLayer blurs, colour matrix and variable blur, glass capsules, a spring panel, scrolling thumbnails, the camera's live picture, and the app's own Metal glass shader to compare. Written from public facts, with no Telegram code. The same scenarios can also be shown frozen, one still picture each, for screenshots (see the URLs below) |
| Pixels | (new) | Pixel-by-pixel checks of what Metal draws, and of what Core Image draws through Metal, against references the app computes: about 60 Core Image filters and 3 CIKL kernels against Core Image's software renderer, or where that draws nothing against the filter's arithmetic done in the app (the filters whose formula is documented) or against Core Image on OpenGL ES (`vs GL`) (PSNR, or the largest error for blurs and resampling); every pixel format the device offers (upload, clear, draw, blend, nearest and linear sampling, generated mipmaps, blits, two compressed formats) against per-format arithmetic; the MetalPerformanceShaders image kernels against vImage; triangles, 4x MSAA, depth, stencil and 13 blend modes against a small rasteriser; constant buffers bound at offsets that are not multiples of 64 (both stages, a constant index and one each pixel picks, bytes rewritten between command buffers), exactly; buffers over the app's own memory (`newBufferWithBytesNoCopy`: GPU reads and writes, a texture over such a buffer, `didModifyRange`, a buffer reached only through an argument buffer, when the deallocator runs, misaligned memory refused), exactly, or SKIP where the device makes no such buffer. Each case logs its PSNR, largest error and NaN count; a failure leaves actual, reference and difference PNGs in Documents |

- Nothing runs on its own: GPU, Metal, Video, Effects and Pixels each have a Run button. If the last launch crashed in
  the middle of a run, the first Run goes on after the test that crashed it; Run again starts over. (A Pixels case
  that runs for 90 seconds ends the app, to be skipped the same way.)
- Sensors, Motion and GPS turn their sensors on only while their tab is in front.
- From a computer: `systemcheck://<gpu|metal|video|sensors|motion|gps|effects|pixels>[/run]` opens that tab, `/run`
  starts it. `systemcheck://effects/photos` adds 60 numbered test pictures to Photos.
  `systemcheck://effects/still?scene=NAME` (without `?scene`: every scenario in turn) shows an Effects scenario frozen
  -- animations held at a fixed point, the Metal shader at a fixed time -- and prints `effectscheck: still NAME ready`
  when it has settled, then holds it 2 seconds (`&hold=SECONDS` for longer). The two camera scenarios have no fixed
  picture and are skipped.
- Logs: `Documents/gpucheck.log`, `metalcheck.log`, `gpscheck.log`, `effectscheck.log`, `pixelcheck.log` (file
  sharing is on), and lines starting `gpucheck:`, `metalcheck:`, `videocheck:`, `gpscheck:`, `effectscheck:`,
  `pixelcheck:` on `/dev/console` and in NSLog. The GPS log has satellite counts and accuracy only, no coordinates.
- Once the Metal or Pixels tab has registered the port's driver (for the whole process; it cannot be undone), the GPU tab's
  Metal tests pass too and SpriteKit draws with Metal. If the GPU tab ran SKView / SCNView first, SpriteKit and
  SceneKit stay on OpenGL ES and the Metal tab skips them. To see what an ordinary app gets, reopen the app and run the
  GPU tab first.

Bundle ID `com.anzupop.ios.systemcheck`; iOS 15.0 or later, iPhone, portrait. Objective-C and the system's frameworks
only, one `.m` file per tab.

## Install

Download `SystemCheck-<version>.ipa` from [Releases](https://github.com/xiongnemo/ios-system-check/releases). It is
not signed by Apple. On the port, either

- put it in the `apps` folder of the package the kit's `assemble` made (the folder with `start.bat`): it is installed
  at every boot, over your local network; or
- on the phone, open the **IPA Installer** app and give it the IPA's download link (or open the `.ipa` in Safari or
  Files and share it to IPA Installer).

On the port iOS's data is in RAM by default, so an app installed on the phone is gone after a restart; the `apps`
folder puts it back at every boot. It has not been tried on an iPhone or iPad.

Releases hold the last tagged version; `main` may have more tests.

## Build

```sh
./build.sh                                                   # macOS with Xcode (what GitHub Actions runs)
CC=xnu-clang SDK=$THEOS/sdks/iPhoneOS16.5.sdk ./build.sh     # a clang that targets iOS and links with ld64, an iPhoneOS SDK
```

The IPA is `build/SystemCheck.ipa`. GitHub Actions builds it on macOS on every push (the IPA is the run's artifact);
a tag `v<version>` publishes it on Releases as `SystemCheck-<version>.ipa`. The developer builds it in WSL 1 (Debian)
on Windows 10 with hakios-alioth's toolchain (`xnu-clang` after `source xnu-env.sh`) and Theos' iPhoneOS 16.5 SDK.

- `build.sh` downloads `alioth-tests.metallib` from ios-alioth-devtools' v3 release (`METALLIB=FILE` uses your own).
- With `ldid` on the PATH the app is signed ad hoc with `Entitlements.plist`
  (`com.apple.private.hid.client.event-monitor`, which the light sensor's HID events need); GitHub Actions installs
  ProcursusTeam's ldid for it (Homebrew's `ldid-procursus`). Without ldid the app keeps the linker's signature, and
  the light row uses the port's `kern.hakios.als_millilux` instead.
- OpenGLES is linked (the port gives an app its own OpenGL ES only if the program links it); Metal, MetalKit,
  SpriteKit, SceneKit, MetalPerformanceShaders and Photos are weak. Accelerate (vImage) is the Pixels tab's reference
  for MetalPerformanceShaders.
- The icon is drawn by `mkicon.py` (plain Python).
- The Metal sources the app compiles on the phone are checked in GitHub Actions too: `mslcheck.py` takes them out of
  the `.m` files and compiles each with Xcode's Metal compiler for iOS 16.

## Licence

MIT (`LICENSE`). The test video is ffmpeg's `testsrc2` pattern.
