English | [中文](README.zh.md)

# System Check

The checking apps written for [hakios-alioth](https://github.com/xiongnemo/hakios-alioth) -- iOS 16.5 on the Redmi
K40 / POCO F3 / Xiaomi Mi 11X -- in one app with eleven tabs. It has been tried on that port only.

| Tab | Was | What it does |
|---|---|---|
| GPU | GPU Check | Every graphics capability an iOS game may use, one test at a time: OpenGL ES 1/2/3, texture and compressed formats, extensions, presenting, GLKit, CADisplayLink, Core Image, Metal, SceneKit, SpriteKit. Each is PASS / FAIL / SKIP; one that crashes or hangs the app is marked CRASHED / HUNG and skipped from then on |
| Metal | Metal Check | The Metal an app can find (the system, the GPU's kernel service, device discovery, the private parts the port's driver uses). If Metal has no device of its own, the app registers the port's driver, then runs about a hundred small tests: command queues, clears, triangles, compute, textures, blending, depth and stencil, 4x MSAA and its resolves, heaps, function constants, blits, SIMD-group and quad functions (shuffle-and-fill, rotate, ballots and votes checked for the width each thread reports), SIMD-group matrices (8x8 multiply, transposed loads and stores, half precision), sample positions at 4x, atomics, threadgroup memory, occlusion queries, MetalPerformanceShaders image kernels, SpriteKit, SceneKit and MTKView. Since 1.6 also what a frame costs (`metal.perf.*`, below): a game's scene pass at a Unity game's size and formats (673 x 1458, 4x MSAA RG11B10Float + Depth32Float_Stencil8, 100 draws) with 16 local arrays a pixel, written the way Unity's HLSLcc writes D3D's indexable temporaries, and with a heavy toon-like shader (32 texture samples with a 4x4 PCF shadow, 25 dfdx/dfdy pairs), each timed and checked pixel by pixel; stencil-only texture views (X32_Stencil8, Stencil8), 8- and 16-bit integer vertex formats read into floats (not normalised), local arrays on every road of the port's translator; and, only when asked, 30 seconds of such frames (`metal.stress`). Most shaders come from [ios-alioth-devtools](https://github.com/xiongnemo/ios-alioth-devtools), some are compiled on the phone (all of 1.6's). Since 1.8 there is also a case for each class of driver bug the Scene tab found (`metal.sampler.index`, `metal.varying.matrix`, `metal.target.float`, `metal.sample.edge`, `metal.texture3d`, `metal.packed16`, `metal.gputime`; below), each with exact answers. Since 1.9 also cases from what Yamanote Rush and Apple Maps draw, the K40 port's GPU counters (`gpu.supply`, `gpu.hangs`, `gpu.dropped`) and the precondition of the GPU hang the game met (`metal.prog.overlap`; below). Since 1.9.1 also room for the big allocations Apple Maps makes (`metal.mem.room`; below). MapKit is not tested: its map data needs Apple's servers (see [Map](https://github.com/xiongnemo/ios-map)) |
| Video | VideoCheck | A 6-second test video (ffmpeg's testsrc2) looped with AVPlayer and AVPlayerLayer, with the player's state |
| Sensors | Sensor Check | Every sensor and hardware input, live: light, proximity, accelerometer, gyroscope, magnetometer, barometer, pedometer, compass, location, battery, microphone, cameras, Bluetooth, orientation, volume buttons, the display's frame rate, touch, haptics |
| Motion | Motion Test | A 3D phone that turns with this one (Core Motion's attitude), with the accelerometer, gyroscope and device-motion values below it |
| GPS | (new) | In the manner of GPS Status: a sky plot of the satellites, a signal bar for each, and the fix (satellites in view and used, accuracy, position, altitude, speed, course). Two sources side by side: iOS's own (Core Location), and the satellites the port's kernel reads from the modem (sysctl `kern.hakios.gnss`; iOS gives apps no satellite list, so other devices have only the first) |
| Effects | (new) | The "frosted glass" of apps such as Telegram on iOS 16, one piece at a time, each run for 10 seconds over moving content: frame rate, late frames, the slowest frame. UIVisualEffectView, CABackdropLayer blurs, colour matrix and variable blur, glass capsules, a spring panel, scrolling thumbnails, the camera's live picture, and the app's own Metal glass shader to compare. Written from public facts, with no Telegram code. The same scenarios can also be shown frozen, one still picture each, for screenshots (see the URLs below) |
| Pixels | (new) | Pixel-by-pixel checks of what Metal draws, and of what Core Image draws through Metal, against references the app computes: about 60 Core Image filters and 3 CIKL kernels against Core Image's software renderer, or where that draws nothing against the filter's arithmetic done in the app (the filters whose formula is documented) or against Core Image on OpenGL ES (`vs GL`) (PSNR, or the largest error for blurs and resampling); every pixel format the device offers (upload, clear, draw, blend, nearest and linear sampling, generated mipmaps, blits, two compressed formats) against per-format arithmetic; the MetalPerformanceShaders image kernels against vImage; triangles, 4x MSAA, depth, stencil and 13 blend modes against a small rasteriser; constant buffers bound at offsets that are not multiples of 64 (both stages, a constant index and one each pixel picks, bytes rewritten between command buffers), exactly; buffers over the app's own memory (`newBufferWithBytesNoCopy`: GPU reads and writes, a texture over such a buffer, `didModifyRange`, a buffer reached only through an argument buffer, when the deallocator runs, misaligned memory refused), exactly, or SKIP where the device makes no such buffer. Each case logs its PSNR, largest error and NaN count; a failure leaves actual, reference and difference PNGs in Documents |
| Scene | (new in 1.7) | One game-like Metal frame, full screen, for 30 seconds: a train of six cars on a loop line through a city (terrain from noise, 320 instanced buildings with procedural windows, rails and sleepers, poles and lamps, alpha-tested trees, a sky, dust and sparks), all made by the app -- no assets from any game or store. The frame is shaped like a Unity URP frame on a phone: particles placed by a compute kernel; a 4096 x 2048 shadow atlas (two cascades, Depth32Float, reversed Z); an opaque pass at 0.6 of the screen with 4x MSAA (RG11B10Float + Depth32Float_Stencil8), its shaders written the way Unity's HLSLcc writes them (local arrays read at run-time indices, many constant-buffer reads, 9 to 25 texture samples with PCF shadow compares, derivatives); a transparent pass (glass, stencil-tested glows, blended particles) and the MSAA resolve; a bloom chain (6 levels down and back up); tonemap with a 32^3 3D-texture LUT; FXAA with the upscale; a UI of alpha-blended quads; presented into a full-screen CAMetalLayer. Each part is timed, and frames 120, 600 and 1200 are read back and hashed (below) |
| Flutter | Flutter Check | (1.10) Flutter's own renderer -- Impeller on Metal, the only one Flutter has on an iPhone -- checked by Flutter Check's eight checks (its Dart code, from [ios-alioth-devtools](https://github.com/xiongnemo/ios-alioth-devtools)) in a Flutter engine the app carries for this tab only and starts only when the tab is opened: a moving scene timed, the widget tree read back, shapes, layers, the app's own fragment shader, a blur, an image through PNG, and text, each read back and compared (below) |
| IR | (new in 1.11) | The K40 port's infrared LED -- the IR blaster on the phone's top edge -- through the port's driver, `/dev/hakios-ir` (boot-arg `ir=1`: probe and status only; `ir=2`: frames too): the node, two probes and the driver's status, checked field by field (the engine's firmware and DMA interface, the sample clock, the clock vote and the pins put back, a way through the SMMU), and on a button of its own one short test frame. Without the node (an iPhone, or the port with `ir=0`) every case is SKIP. The port has `ir=2` by default since 2026-12-25 |

- Nothing runs on its own: GPU, Metal, Video, Effects, Pixels, Scene and IR each have a Run button. If the last launch crashed in
  the middle of a run, the first Run goes on after the test that crashed it; Run again starts over. (A Pixels case
  that runs for 90 seconds ends the app, to be skipped the same way.) The Flutter tab, like Flutter Check, runs when
  it is first opened (below); the app never reopens on it.
- The Metal tab's `metal.perf.*` cases are judged on time as well as on pixels. Each pass is 7 frames after one that is
  not timed, each its own command buffer; the time is the GPU's (`GPUStartTime` to `GPUEndTime`), the median. They
  fail when:
  - `metal.perf.control` (100 flat draws, no MSAA) is over 3 ms;
  - `metal.perf.arrays` (the local arrays at 4x) is over 60 ms, over 150 times the control, or over 3 times
    `perf_tables`, the same work read from constant buffers instead of local arrays;
  - `metal.perf.toon` (4x) is over 25 ms or over 40 times the control.

  These gates come from the K40 port (build 35): healthy, the control took 0.61 ms, the arrays 29 ms (the tables
  36 ms) and the toon pass 9.5 ms; with the port's driver putting the arrays in scratch memory
  (`metal_split_locals=0`) the arrays took 558 ms, which fails all three of its gates.

  The ratios keep the GPU's clock out of the verdict. These gates were set from the game's own numbers on the phone
  (its 4x scene pass took ~43 ms; it took ~108 ms while the port kept its local arrays in scratch memory) before the
  cases first ran there, so they are generous. They are the `PERF_*` lines in `metal.m`. Each result gives its raw
  times.
- `metal.stress` runs only from the **Stress** button (top left) or `systemcheck://metal/stress`: `metal.register`,
  then about 30 s of command buffers, each a 100-draw 4x pass (the toon and the arrays shaders in turn) and a compute
  dispatch, at most 3 in flight. The screen does not change meanwhile. It fails on any command buffer that ends with an
  error, takes over 2 s from commit to completion, or computes a wrong result, and on one that never comes back.
  Since build 50, `systemcheck://metal/stress?seconds=N` runs it for N seconds (at most 1800) -- as long as a game took
  to hang the GPU -- and the Stress button runs `gpu.supply` and `gpu.hangs` around it. A GPU hang during the run
  fails it too (the hang count below, read before and after). On the K40 port a 600 s run passed (30551 command
  buffers, no hang) where Yamanote Rush hangs the GPU in 4-6 minutes, so this load alone does not reproduce that hang.
  Since build 51 its draws' vertex shader also computes, once a draw, what the game's vertex shaders compute from their
  uniforms (Mesa runs that part on the Adreno 650 as an early preamble). That was a guess at the hang's cause, and
  it was wrong: the game hangs the GPU with early preambles turned off as well. Since build 52 each frame starts with
  the kind of geometry the game hangs in -- a dense mesh of ~2.5-pixel triangles whose vertices carry what a Unity
  mesh's do (position, normal, tangent, two UV sets, a colour, read through a vertex descriptor) and 7 varyings,
  drawn 6 times back to front over the whole target (2.4 million triangles a frame; the game's scene pass has about
  2.7 million) -- and then the 100 tile draws. Since build 53, four of the 6 layers are drawn with heavy fragment
  shaders, each holding 18-24 vec4 values in registers at once. The reason: when the game hung the GPU, its scene
  shader ran 128 threads wide with a register footprint that filled the Adreno 650's whole register file. On the K40
  port, build 53 ran 900 s without a GPU hang, where the game hangs the GPU within minutes, so it does not reproduce
  that hang. Since build 54 the mesh is drawn as the game's scene is: in draws of 16-bit indices, with back faces
  culled (half of its triangles face away). Two more layers squeeze the whole mesh into rows 800-880, where the game
  hangs: there the triangles are smaller than a pixel, as distant geometry is. Since build 55 three layers also draw
  a very long fragment shader (about 9,000 instructions as the port's compiler builds it, with branches), in turn with
  a short one, draw by draw: the game's scene shader is about 8,500, far more than the GPU's instruction cache
  holds, and it is drawn among short ones. On the K40 port (2026-12-23/24), build 55 first crashed at its first draw
  of that shader (the driver's fixed-size program state: `metal.consts.many`). With that fixed, a 900-s run stopped
  274 s in with four command buffers failed and no GPU hang: the kernel had dropped another app's submission while
  half a second of the stress's work was queued (`gpu.dropped`, build 59). With that fixed too, the whole 900 s
  passed with no GPU hang: like build 53, build 55 does not reproduce the game's hang. On the K40 port the game's hang
  then stopped (2026-12-24) once the driver waited for the GPU to go idle before every draw whose program changes
  (boot-arg `metal_fd_sync_prog`, on by default since then): the hang needs two draws of different programs in flight.
  Build 55's turns changed only the fragment program. Since build 61, the turns change the vertex program and the
  varyings too: `mesh_big` in turn with another vertex program that hands on 2 varyings instead of 7. Since build 63
  layers 2 and 4 and both horizon layers turn that way, in 32 draws a band: 512 changes of the vertex program a frame.
  Tested on the phone with the fix turned off (`metal_fd_sync_prog=0`, 2026-12-24/25): build 61 hung the GPU 100 s in,
  with the game's signature in the kernel's log, and `metal.stress` FAILED (4 command buffers did not finish within
  2 s). Builds 62 and 63 then ran 900 s each with no hang. So the stress can hang the GPU as the game does, but
  rarely: once in about 2,700 s, where the game hung it 3 to 5 times in 30 minutes of play before the fix. A pass does not
  prove that the fix is there. With the fix on (the default), build 63 passed all 900 s (3,888 command buffers; the
  longest took 1.58 s from commit to completion).
- `metal.prog.overlap` (build 65) checks the hang's precondition instead, with an exact answer: are two draws of
  different programs ever on the GPU at once? It runs in a Run (after `metal.msaa.reload`) and in the Stress button's
  run (before `metal.stress`). A 64x64 target, one tile: the left half is drawn by a fragment shader that loops
  4,096 to 131,072 times and then adds one to a counter (2,048 fragments). Then the right half is drawn, and each of
  its fragments writes down what the counter holds as it starts. A count below 2,048 means the second draw ran while
  the first was still running. The control draws the right half with the same program as the left (a mode word picks
  the probe): the fix does not separate those, so they should overlap, and if they never do the probe cannot see
  anything and the case says SKIP. The case draws it with another program (another vertex function too). On the K40
  port it FAILs when they overlap. On any other GPU running them together is fine: SKIP, with what it saw. Tested on
  the phone (2026-12-25, 6 tries each): with the fix on, the same program overlapped every time (the least count 0)
  and another program never did (2,048 every time): PASS. With `metal_fd_sync_prog=0`, another program overlapped
  every time (0): FAIL.
- `gpu.supply` and `gpu.hangs` (build 50) read the K40 port's kernel counters and say SKIP where they are missing.
  `gpu.supply` (`kern.hakios.gpu_supply`) says which speed and supply table the GPU runs on -- the phone's own
  (boot-arg `gpu_opp=1`) or the port's older one -- for information. `gpu.hangs` (`kern.hakios.gpu_hangs`) is always
  the last case of a run but `gpu.dropped` and FAILs when the GPU has hung since the phone started, saying how many of
  those hangs came during the run: each time, the kernel reset the GPU and dropped the work of the app that hung it.
  So a hang in a game played before the run shows here. The count can come seconds late: a command buffer fails 2 s
  after it was given to the GPU, but the kernel calls the GPU hung only once it has stood still for 2 s, and work that
  arrives meanwhile starts that count again. Build 61's `metal.stress` above read the count about 4 s before the
  kernel logged its hang, and `gpu.hangs` said 0. Since build 62, `metal.stress` waits up to 10 s for the kernel's count
  after a failed, slow or stuck command buffer. `gpu.hangs` waits the same way when an earlier case of the run FAILED
  and no hang has been counted yet. Tested on the phone (2026-12-25, build 63) with a hang the port's kernel makes on
  purpose (boot-arg `gpu_test_hang=240`: the GPU given a wait that never ends, here 120 s into a 300-s stress): the
  kernel brought the GPU back within 2 s, and `metal.stress` FAILED ("the GPU hung 1 time during the frames",
  `kern.hakios.gpu_hangs` 0 -> 1), as did `gpu.hangs` ("1 of them during this run") and `gpu.dropped` (one submission
  dropped while the GPU stood still). In that run the count was there long before the stress ended, so the wait itself
  is not exercised on the phone yet.
- `gpu.dropped` (build 59) runs right after `gpu.hangs`, in a Run and in the Stress button's run. It reads
  `kern.hakios.gpu_dropped` (the K40 port's kernel, 2026-12-23 on): the GPU submissions of its clients that the kernel
  never gave to the GPU since the phone started, so their work was never drawn. It FAILs when there is any, saying how
  many, passes at 0, and says SKIP where the kernel does not count them. `gpu.supply` notes the count beside the hang
  count. The port's kernel dropped one whenever another app's work had to wait over 500 ms for a busy GPU (the stress
  above, 2026-12-23); since 2026-12-24 it waits instead (boot-arg `gpu_switch_wait`, on by default). Tested both
  ways on the phone (2026-12-24, build 59's 900-s stress): with the old way one submission was dropped 285 s in, and
  `metal.stress` and `gpu.dropped` both FAILED (`gpu.dropped` had passed at 0 before the stress); with the new way
  the same stress (build 55's) passed all 900 s.
- Since 1.8 (build 41) the Metal tab's Run also has a case for each class of driver bug the Scene tab's known answers
  found on the K40 port. Each checks exact answers worked out in the app, and each failure says what it read and what
  it expected:
  - `metal.sampler.index`: 2D textures sampled through a sampler state bound at an index other than the texture's: 1
    with nothing at 0 (the bug: it read zeros), 2 alone, 3 with 0 bound as a decoy, 15 (the last), two textures with
    swapped sampler indices in one function, and a bound sampler beside a `constexpr` one. Each is sampled at the raw
    varying and at a computed coordinate.
  - `metal.varying.matrix`: vertex-to-fragment varyings of every width -- half to half4 and float to float4, flat and
    smooth (the 4-wide ones also centroid and without perspective), and short, ushort, int and uint (flat) -- into
    RGBA32Float, RGBA16Float, RG11B10Float, RGBA32Sint and RGBA32Uint. (The bug: half4 `[[flat]]` read as packed
    halves.)
  - `metal.target.float`: (1.5, -0.5, 3, 2) into RGBA16Float, RG11B10Float and RGBA32Float, unclamped. The same
    function is drawn into RGBA8Unorm first, and a second function is drawn only into float formats. (The bug: 1.075
    read as 1.0.)
  - `metal.sample.edge`: linear samples at texel centres, between them, at the edges and past them, with
    clamp-to-edge, clamp-to-zero, repeat and mirrored repeat, in a kernel and in a fragment shader. Also a
    full-viewport pass sampling its source at the raw varying, at 1:1 and 2x. (The bug: a blur with a step of 0 read
    0.18 for 0.25.)
  - `metal.texture3d`: a 4x4x4 texture uploaded with `replaceRegion` with padded rows and images (`bytesPerImage`).
    Every texel is read and sampled nearest and linear in a kernel; there are linear and nearest samples in a fragment
    shader, and a 3D texture next to a 2D one in one function.
  - `metal.packed16`: B5G6R5Unorm, A1BGR5Unorm, ABGR4Unorm and BGR5A1Unorm (40-43) in Apple's layout, colour channels
    named from the low bit (B5G6R5Unorm: blue in bits 0-4, red in 11-15). The test samples the words an Apple GPU
    stored for a clear of (0.5, 0.25, 0.75) (0x8217, 0x822e, 0x84b1, 0xc117) and expects the colour back, then clears
    and reads the word back. The Pixels tab's rows for these four formats use the same layout.
  - `metal.gputime`: six command buffers of known work (big and small in turn), then an empty one. Their
    `GPUStartTime`/`GPUEndTime` must be in order, must not overlap, must be above 0 for buffers that did work, and
    each buffer's time must match the size of its work. The K40 port's driver reports when buffers complete, not when
    they ran, so this case is expected to fail there; it reports what it read.
- Since 1.9 (build 47) Run also tests Metal features against expected results, shaped after what a Unity game
  (Yamanote Rush) draws and after Apple's own recorded answers:
  - `metal.msaa.memory`: the game's 4x scene passes at its size, 673x1458: RG11B10Float with Depth32Float_Stencil8,
    cleared and resolved, then loaded, drawn on and resolved twice, with a 4x BGRA8Unorm_sRGB pass on the loaded depth
    and stencil between. It has three variants: the game's store actions, the 4x colour kept with
    StoreAndMultisampleResolve, and the same with a BGRA8Unorm_sRGB colour. Every pixel of every resolve is checked;
    wrong rows are reported as ranges.
  - `metal.ui.text`: Unity's UI/Default text (A8 atlases, 64x64, 512x1024 and 1024x1024, plus (1, 1, 1, 0), times the
    vertex colour, alpha-blended) into BGRA8Unorm_sRGB and RG11B10Float. Then the whole UI chain in one command buffer:
    a 4x RG11B10Float scene, resolved; a 443x959 copy of it; a frosted panel that samples the copy; a 1825x200 sRGB
    banner; text on the panel. The chain goes into a 2048x1536 RGBA8Unorm and a 1080x2400 BGRA8Unorm_sRGB.
  - `metal.apple.stencil.refs`, `metal.apple.stencil.masks`, `metal.apple.ds.copy` and `metal.apple.packed.read`: four
    cases of [metal2vulkan](https://github.com/steelbrain/metal2vulkan)'s conformance suite. The expected answers are
    the ones its recordings hold (an Apple M3 Max): front and back stencil references, stencil read and write masks,
    Depth32Float_Stencil8 copies of both planes, and reads of the packed 16-bit formats through swizzles.
  - `metal.compute.skinning`: Unity's GPU skinning kernel (two bones a vertex, the count from a constant buffer),
    read back and drawn from in several ways. It runs last, because a GPU that hangs on it would stop everything after
    it. Every wait is bounded at 10 s, so a hang FAILs the case and the app keeps running.
  - `metal.compute.skinning.frame` runs only from `systemcheck://metal/skinning`. It builds the game's frame up one step
    at a time: the kernel alone, the kernel with a draw, the whole frame (the dispatch, 300 heavy draws and the 4x
    passes above), and the frame after 30 frames without the kernel. It stops at the first step that hangs and reports
    how far it got.
- Since 1.9 (build 48):
  - `metal.msaa.memory` also runs on recycled memory, the way the game's textures are made. Before each of three
    more variants it draws six 4x textures of the same memory size but another layout (576x1808) with a palette and
    fills three buffers with 0x5a, lets them all go, and only then makes new targets, which then usually get that
    memory. These variants draw a busy picture (noise, gradients, flat blocks) so that UBWC compression has varied
    blocks to handle. With the game's store actions, the first pass resolves in tile memory and never writes the 4x
    samples, so a pixel that only the next pass's load carries can hold only what the memory held before: the
    picture, the palette, the 0x5a fill, zero, or the clear colour. Anything else is noise, as the game's thin strips
    are; it FAILs, and the case reports the rows as ranges. The variant's note counts which of these the loaded
    pixels matched. A third recycled variant keeps the 4x colour, so every pixel counts. The three build 47 variants
    are still there, on fresh memory.
  - `metal.varyings.names`: each fragment input must get the vertex output with the same `[[user(NAME)]]`. The case
    copies Yamanote Rush's UI/Default with a RectMask2D: the vertex stage writes COLOR0, TEXCOORD0, TEXCOORD1 and
    TEXCOORD2, and the fragment stage reads COLOR0, TEXCOORD0 and TEXCOORD2. A second pair declares them in another
    order: TEXCOORD0, 5, 1 in the vertex stage and TEXCOORD0, 1, 5 in the fragment stage. Every value is different,
    so a wrong read names the output it came from.
- Since 1.9 (build 49):
  - `metal.msaa.bins` draws Yamanote Rush's second scene pass the way the game does: a 4x RG11B10Float colour target
    and nothing else (no depth or stencil), cleared, one draw over the whole target, resolved (MultisampleResolve)
    into a one-sample RG11B10Float texture. It does this at 886x1918 and 779x1688, the sizes at which the game showed
    thin horizontal strips in its first seconds, and at 673x1458, where the strips were gone (the control). Every
    pixel gets a colour of its own (x and y spread over red, green and blue, each value exact in RG11B10Float), so a
    block of pixels from anywhere else is wrong in every pixel, and a wrong pixel says whose colour it holds. Every
    pixel of each resolve is checked; a failure gives the size, the wrong rows as ranges, and how many pixels. On the
    K40 port, freedreno lets a bin fill the whole GMEM (5x5 bins of 192x384 at 886x1918, 3x7 of 288x256 at
    779x1688), and the last 48 KB of such a bin lie under the CCU's colour cache, which the 2D engine's resolve of
    RG11B10Float writes through. A driver like that FAILs at the first two sizes: the last rows of every bin are wrong
    (368-383, 752-767, ... at 886x1918; about the last 11 of every 256 at 779x1688). The control passes there,
    because its bins (4x4 of 192x368) stop short of the cache.
- Since 1.9 (build 57):
  - `metal.msaa.reload` reproduces Yamanote Rush's rain: a 4x pass resolved in the tiles, loaded by the next pass. In
    the game's frame (673x1458) a 4x RG11B10Float colour is cleared, drawn and stored with MultisampleResolve into a
    one-sample texture; the next passes load the 4x colour, draw on it (the sky; in rain, a reflection added over the
    whole picture) and resolve it again. The K40 port's driver resolves the first pass inside the GPU's tile memory
    and never writes the 4x samples, so the next pass loads what the frame before left, its added reflection
    included. The sum grows every frame until it is inf or NaN: black blots with white bloom edges in the rain. Metal
    leaves the samples undefined after a store that only resolves, but Unity on this device relies on them being
    kept. The case runs 4 frames on one 4x target with a 4x Depth32Float_Stencil8. Pass A clears to the frame's own
    colour, draws a quad over the left half on whole pixels and resolves; pass B loads it, adds (0, 0.125, 0) over the
    whole target with One/One blending and resolves again. Every pixel of every frame's resolve is checked exactly:
    the last frame must be (1, 0.125, 0) on the left and (0.25, 0.625, 0.75) on the right. A second way gives pass B
    no draw at all; it must then resolve pass A's picture. A wrong pixel says what it holds: an older frame's colour
    or zero, plus the green once for every pass B that added it (samples pass A never wrote), or pass A's colour
    without the green. A driver that never writes the samples there FAILs from the first frame. The port's fix is
    its driver's `metal_tile_unresolve` (on by default since 2026-12-23; `metal_tile_unresolve=0` is the old road),
    which copies the resolve back into every sample before such a load.
- Since 1.9 (build 58):
  - `metal.consts.many`: a fragment shader and a compute kernel, generated by the app, each with 1,400 distinct float
    literals. The K40 port's driver keeps a program's state -- the vertex and fragment shaders' registers and every
    float immediate the shader compiler put in the constant file -- in a block of a fixed 4 KB, and a compute kernel's
    the same way. A shader with that many literals overflows it at its first draw and takes the app down: System
    Check 55's stress shader, with about 1,000, crashed the app that way. Each shader starts from 0 and adds its
    literals one by one with `fma(a, s, literal)`, s = 1 read at run time so that nothing is folded; every literal is
    an odd number of 2^-22 steps between 0.00098 and 0.0025, so each component's sum is exact in float32 in any order.
    The fragment shader is drawn over 64x64 RGBA32Float and the kernel writes 256 float4; every value must be the
    exact sum, and a wrong one names the way, how many are wrong and what the first holds. A driver whose block is too
    small crashes the app here; the next launch marks the case CRASHED and goes on, and the case comes late in a Run
    (only `metal.compute.skinning` and the GPU counters after it), so that a crash hides few other cases. The port's fix (in its alioth branch since 2026-12-23) sizes the block for the shader's immediates: on the phone this case passed with it and crashed without it.
- Since 1.9 (build 60):
  - `metal.maps.satellite` (right after `metal.stencil.edges`) draws Apple Maps' satellite pass as the K40 port's
    driver logged it ([hakios-alioth #11](https://github.com/xiongnemo/hakios-alioth/issues/11): there the roads came
    out as a faint translucent veil with thin straight lines running out from their junctions, and they were right when
    the driver was held to one sample; every other 4x and stencil case passes there). One scene, its picture worked out
    in the app: a 4x BGRA8Unorm colour and a 4x Depth32Float_Stencil8 at the screen's size (1125x2436 on the phone),
    Private, loaded DontCare and resolved into one sample, with a visibility result buffer; cleared by a draw (stencil
    128); a satellite picture of flat colour blocks sampled nearest (stencil 1 everywhere); three concave road shapes,
    each drawn as a triangle fan made a list of triangles (they overlap and wind both ways), into the stencil alone
    (equal to 1, invert, write mask 0x03: every covered sample ends at 2, once); the same triangles writing 1 into
    alpha alone where the stencil is 2; a grey cover blended there into RGB alone; and a pipeline that reads the colour
    attachment (`[[color(0)]]`, programmable blending) and tints where the alpha is set. Every pixel more than 2 pixels
    from the roads' outline and from a block's edge is checked, those along the fans' inner edges included. To find the
    cause it runs eight ways, each its own textures and command buffer: A, Maps' pass; B, the same at 64x64 (one bin);
    C, the 4x textures memoryless; D, loads that clear instead of DontCare; E, no visibility buffer; F, no framebuffer
    read; G, one sample (the control); H, Stencil8 with no depth. A wrong way gives how many of its pixels are wrong
    (on the roads and off them), the first with what it should be and what it holds (the road untinted, the satellite
    with no road, ...), and the rows. On the phone (2026-12-24), before the port's fix: ways A, B, C, D, E and H wrong, F (no framebuffer read)
    and G (one sample) right -- the framebuffer read of a 4x attachment resolved in the tiles. With the fix (the port's
    alioth branch since 2026-12-24) every way is right, and with it turned off (boot-arg `metal_fbread_samples=0`) the
    same six are wrong again; Maps' satellite view came out right with it.
- Since 1.9.1 (build 67):
  - `metal.mem.room` (right after `metal.prog.overlap`) asks for what Apple Maps asked for -- shared buffers of 48 MB,
    one at a time, until 32 (1.5 GB) are held, then Maps' 4x depth texture (1125x2436 Depth32Float_Stencil8, Private)
    -- and FAILs at the first one refused, saying how many it made, because on the K40 port every Metal buffer and
    texture used to be made in one kernel address range for big data buffers (about 2 GB, shared by every app,
    IOSurfaces and the kernel's own data), which after a few Metal apps had no hole big enough, so Maps' requests were
    refused and it drew no map (the port's fix, `gpu_umem`, on by default in its alioth branch since 2026-12-25,
    makes big buffers in the app's own memory instead); each buffer is also checked as it is made: new memory reads
    as zeros, the GPU's copies get the words the
    CPU wrote, and the CPU reads the GPU's 64 KB fill (skipped where the app's memory limit leaves less than all of it
    needs, about 1.8 GB: the system would end the app half way).
- In build 74 (not released yet):
  - `metal.depth.split` (right after `metal.prog.overlap`; [hakios-alioth #19](https://github.com/xiongnemo/hakios-alioth/issues/19))
    draws with a Depth32Float depth attachment and a Stencil8 stencil attachment, two textures in one pass, as Subway
    Surfers, Temple Run and Hungry Shark do. Four columns: pass 1 marks depth and stencil in three of them and draws green
    where both tests pass (column 1 only); pass 2 loads both and draws blue where both pass (column 3 only). It FAILs
    when such a pipeline is refused (what those games met on the K40 port's kit 1.14: black or cyan screens), when a
    test does not cut, or when an aspect is not kept from one pass to the next. On the phone (2026-12-26): FAIL on the port without its fix (the pipeline refused), PASS with it (boot-arg `metal_split_zs`, on by default in its alioth branch since 2026-12-26).
- In build 75 (not released yet), seven checks of the shading language, after `metal.depth.split`. The shader libraries of iOS
  27.2 were put through the K40 port's translator on a PC; what it refused or got wrong is here as shaders of our own:
  - `metal.clip.one`: one clip plane declared as `float d [[clip_distance]]`, not as an array.
  - `metal.lod.query`: `calculate_clamped_lod` and `calculate_unclamped_lod`.
  - `metal.pack.srgb`: `pack_float_to_srgb_unorm4x8` and `unpack_unorm4x8_srgb_to_float`: the curve on the colours, not on alpha.
  - `metal.ints.more`: `abs`, `reverse_bits` (16 bits too), `rotate`, `addsat`, `subsat`, `min3`, `max3`, `median3`, and an
    atomic taken down by eight threads.
  - `metal.quad.index`: a thread's place in its quadgroup and the quadgroup's in the threadgroup.
  - `metal.copy.struct`: a struct of a texture and numbers, copied into a local and changed by a function it is handed to; the
    caller has to see the change (lost, it left the Memoji's lights out).
  - `metal.global.texture`: a texture bound outside any function (Metal 4: iOS 26 and later, else SKIP).
  - On the phone (2026-12-28, the iOS 27 port): 140 PASS, 0 FAIL, 5 SKIP of the Metal page's 145. Its first run said FAIL for
    `metal.ints.more`, `metal.copy.struct` and `metal.global.texture`: two errors of the port, corrected since, and one of
    the check's.
- In build 77 (not released yet), four checks of what an application may count on from an A9 or an A11 on, after the ones above:
  - `metal.signed.base`: an indexed draw whose `baseVertex` is negative (indices 3, 4, 5 with -3).
  - `metal.vertex.stride`: a vertex layout whose stride is given while encoding (iOS 17, else SKIP): two strides in one pass,
    through each of the four calls that set it.
  - `metal.icb.compute` and `metal.icb.render`: indirect command buffers the CPU writes. A part of the buffer is executed
    twice, one command is reset in between; an empty slot and a draw with `instanceCount` 0 must do nothing, and the commands
    outside the range must not run. SKIP on a device that answers for an older chip and makes no such buffer.
  - On the phone (2026-12-28, the iOS 27 port): 144 PASS, 0 FAIL, 5 SKIP of the Metal page's 149. `metal.vertex.stride` said
    FAIL at first, and the port and the check were both wrong: they looked for `MTLBufferLayoutStrideDynamic` as a symbol of
    Metal, and it is a constant of its headers.
- In build 78 (not released yet), twelve checks of what an application may count on from an A9 on:
  - `metal.occlusion.reset`: two render encoders count their fragments into one visibility result buffer.
  - `metal.sampler.compare`: all eight compare functions of a depth sampler, set by the application and written in the shader.
  - `metal.depth.gather`: `gather_compare` on a depth texture, with an offset and a clamped edge.
  - `metal.arrays.direct`: textures and samplers picked from an array with an index of each thread's own.
  - `metal.volume.astc`: 3D textures of ASTC blocks, with their mip levels.
  - `metal.int64.bits`: bit fields and bit reversal of 64-bit integers, across the two halves.
  - `metal.depth.resolve`, `metal.depth.resolve2` and `metal.depth.resolve.s8`: a depth attachment of 4 and of 2 samples resolved to
    sample 0, alone and with a stencil that must stay as it is. `metal.depth.samples` reads the samples by hand (least and greatest).
  - `metal.render.buffer.barrier`: what a vertex and a fragment function write into a buffer, read by the next draw of the pass.
  - `metal.icb.compute.barrier`: four dispatches of an indirect command buffer, each building on the one before.
  - On the phone (2026-12-28, the iOS 27 port with `metal_apple3=SystemCheck`, off by default): 155 PASS, 0 FAIL, 6 SKIP of the Metal
    page's 161. The sixth SKIP is `metal.prog.overlap`: with that switch the port lets no two draws that write a buffer run at once,
    so the check has nothing to look at. The iOS 16.5 port has not run them yet.
- In build 79 (not released yet), one check after `metal.prog.overlap`: `metal.buffer.nocopy`, a buffer made over the application's own
  memory (`newBufferWithBytesNoCopy:`). What the processor writes after the buffer was made is what the GPU reads, what the GPU writes
  is there for the processor when the command buffer has completed, two rounds of 256 KB, and the deallocator is called once.
  - On the phone (2026-12-28, the iOS 27 port with `metal_apple3=SystemCheck metal_nocopy=SystemCheck`, both off by default): 157 PASS,
    0 FAIL, 5 SKIP of the Metal page's 162. `metal.prog.overlap` has something to look at again with that switch, and passes.
- In build 80 (not released yet), three checks after `metal.buffer.nocopy`:
  - `metal.texture.nocopy`: a texture over the application's own memory, written by the processor and read by the GPU and the other way
    round, before the commit and through copies in both directions; the memory is let go once, after its last use.
  - `metal.apple3.patch.triangle`, `metal.apple3.patch.quad`: tessellated triangles and quads, their pixels compared with what the
    factors must give: whole and fractional partitions, scaled factors, index buffers, instances, patches left out by a factor of 0.
  - On the phone (2026-12-29, the iOS 27 port with `metal_apple3=SystemCheck metal_nocopy=SystemCheck metal_nocopy_tex=SystemCheck`, all
    off by default): 160 PASS, 0 FAIL, 5 SKIP of the Metal page's 165.
- In build 81 (not released yet), three checks after `metal.apple3.patch.quad`:
  - `metal.depth.extrema`: a multisampled depth attachment resolved to its least and to its greatest sample by Metal's own
    `depthResolveFilter`, 2 and 4 samples, 43,216 pixels compared with what the samples say.
  - `metal.apple3.textures31`: textures at the places 0, 16 and 30 of both stages, all changed between two draws.
  - `metal.apple3.textures.full`: all 31 places of both stages read by every draw, one of them changed at a time.
  - On the phone (2026-12-29, the iOS 27 port with the three arguments of build 80): 163 PASS, 0 FAIL, 5 SKIP of the Metal page's 168.
- In build 82 (not released yet), ten checks after `metal.apple3.textures.full`:
  - `metal.xr.packed`: the four extended colour formats, values below 0 and above 1, sRGB, the bytes the processor reads, paired views.
  - `metal.apple3.arrays.dimensions`, `metal.apple3.arrays.argument`: arrays of cubes, volumes and depth textures with an index of the
    moment, bound directly and through an argument buffer.
  - `metal.apple3.patch.resources`, `metal.apple3.patch.msaa`: patches whose second stage reads a texture and constants; 2 and 4 samples.
  - `metal.binary.archive`: pipelines put into an archive, written out, opened again, found, and refused when they are not in it.
  - `metal.icb.compute.range`, `metal.icb.render.range`, `metal.icb.compute.encode`, `metal.icb.render.encode`: indirect command buffers
    whose range, and whose commands, the GPU writes.
  - On the phone (2026-12-29, the iOS 27 port with `metal_apple3`, `metal_nocopy`, `metal_nocopy_tex`, `metal_xr`, `metal_archive` and
    `metal_icb_gpu` for SystemCheck, all off by default): 173 PASS, 0 FAIL, 5 SKIP of the Metal page's 178.
- In build 83 (not released yet), three checks after `metal.icb.render.encode`:
  - `metal.binary.archive.payload`: for the iOS 27 port's own driver, whose archives carry the compiled stages: one kernel and two
    render stages are in the file, a file with one bit changed is refused, and a kernel out of an opened archive runs after the file
    is gone (32 words compared).
  - `metal.icb.render.indexed`: indexed draws written by the GPU, 16- and 32-bit indices, an offset, a negative base vertex, a fixed
    range and one the GPU gives (128 pixels compared).
  - `metal.xr.round`: the four extended colour formats rounded at every write: a clear, a draw, eight layers added up, a compute write,
    and the bytes the processor reads.
  - On the phone (2026-12-29, the iOS 27 port with the arguments of build 82 and `metal_xr_round=SystemCheck` in place of `metal_xr`):
    176 PASS, 0 FAIL, 5 SKIP of the Metal page's 181.
- In build 84 (not released yet), thirteen checks after `metal.xr.round`:
  - `metal.depth.transient.mip`: a multisampled depth attachment without memory of its own, resolved into the second level of a texture;
    2 and 4 samples, first sample, least and greatest; the levels beside it stay as they were.
  - `metal.apple3.patch.sparse32`, `metal.apple3.patch.perpatch`: patches of 32 control points and factors up to 16, attributes of two and
    three floats at places far apart, values that belong to a whole patch.
  - `metal.xr.mrt.resolve`: extended colours beside an ordinary one in one pass, each with its own mask and blending; 1, 2 and 4 samples.
  - `metal.icb.compute.slots`, `metal.icb.render.slots`: commands written by the GPU that each have resources of their own, reset and
    used again.
  - `metal.int64.wide`: 64-bit products with their upper halves, quotients, remainders, carries and shifts, signed and unsigned.
  - `metal.limit.width16384`, `metal.limit.height16384`, `metal.limit.shared16384`, `metal.limit.threads512`, `metal.limit.fragment60`,
    `metal.limit.color32`: textures of 16384 on a side, 16 KB of threadgroup memory, 512 threads in a group, 60 numbers into a fragment
    function, 32 bytes of colour a sample.
  - On the phone (2026-12-29, the iOS 27 port as it is by default, no argument for any of it): 189 PASS, 0 FAIL, 5 SKIP of the Metal
    page's 194.
- The **Scene** tab's Run (or `systemcheck://scene/run`, optionally
  `?seconds=N&scale=S&cbs=6|2|1&view=NAME&resolve=opaque`) draws 1 s of warm-up,
  then N seconds (30) measured. Time in the scene is the frame number / 60 and the seeds and the camera path are fixed,
  so frame K is the same picture at every run. Measured: fps; the frame time from one present to the next (p50, p95,
  p99, max); the wait for a drawable; the CPU's encoding time; and the GPU time of each part of the frame -- shadow
  (with the compute kernel), opaque, transparent (with the resolve), bloom, post, final (with the UI) -- each its own
  command buffer, timed by `GPUStartTime` to `GPUEndTime` (`cbs=2`: the frame in two command buffers instead, the
  first five parts and the final, as the game commits it; then only those two are timed). It fails on a command
  buffer that ends with an error or takes over 2 s from commit to completion (as `metal.stress` does), and when a
  frame is not back in 10 s.
  - Then frames 120, 600 and 1200 are drawn again and read back: the screen's picture with its UI (the final pass drawn
    a second time, into a texture) and the resolved scene before post-processing, each hashed (FNV-1a, 64 bits), with
    a 64-pixel-wide PNG of the picture. A frame the measured run reached was drawn twice, and both must be the same
    bytes. The hashes are for comparing runs of the same build on the same phone: a change in the driver's shader
    compiler can change the bytes with no visible difference (then compare the PNGs).
  - `scale` is the 3D passes' share of the screen (0.25 to 1; default 0.6: 675 x 1462 on the K40 port, where `0.5985`
    gives the game's 673 x 1458). `seconds=0` draws only the three checked frames.
  - Known answers (build 38): four small patches at the left edge are drawn first in the opaque pass and checked
    exactly in each read-back scene -- A, a patch drawn behind another must be hidden by the depth test; B, one drawn
    in front must show; C, one drawn through the scene's vertex descriptor (an indexed draw); D, one placed by the
    scene's instance buffer. The sky, drawn last, must not cover them. A wrong patch fails the run and the log says
    what colour it found. Their colour comes from a fragment-stage constant (build 39).
  - Known answers outside the scene (build 39), once before the frames, each a `known:` line in the log: the 32^3
    3D-texture LUT's texels read back (read, sampled nearest and linear at their centres, and linear in a fragment
    shader); one colour through five paths (a fragment constant; half4 and float4 varyings, flat and smooth) into
    RGBA16Float and RG11B10Float, exactly; and the tonemap/LUT pass itself on eight known colours, with and without
    the LUT. A wrong one fails the run. Since build 40 that pass is also taken apart: each piece (the source as it is,
    a constant, ACES alone, the vignette alone, the bloom texture, the LUT, the source's size, the bloom's blur and
    prefilter, the whole pass with and without its 3D texture, and with the target cleared first) is a pipeline of its
    own, run on the same colours into RGBA8Unorm_sRGB, RGBA8Unorm and RGBA16Float, a `known:` line per format.
    `lut=off`, `tonemap=off`, `bloom=off`, `vignette=off` and `fxaa=off` leave that stage out, and each checked
    frame also saves the tonemap/LUT pass's output (`scene-0120-post.png`) with the bloom's mean and maximum in the log.
  - `view=` shows one stage instead of the finished picture: `hdr` (the resolved scene, plainly tonemapped: no bloom,
    LUT, vignette or FXAA), `post` (the tonemap/LUT pass before FXAA), `depth`, `normal`, `albedo`, `nodepth` (flat
    colours with the depth test off: what is drawn at all), `shadow` (the shadow atlas). `resolve=opaque` resolves the
    MSAA in the opaque pass and skips the transparent pass. A thumbnail of the resolved scene is saved next to each
    picture (`scene-0120-hdr.png`), and the log gives its mean, range and how much of it differs from its centre.
  - GPU times: on the K40 port's driver a command buffer's `GPUStartTime`/`GPUEndTime` are taken by the processor
    (from when the work was submitted, or the buffer before it finished, to when this one was seen finished), so the
    time of one part is not that part's own when several finish together. Each frame's span (its first buffer's start
    to its last buffer's end) is logged in every mode; `cbs=1` puts the whole frame in one command buffer. Per-pass GPU
    times come from the driver's `metal_gpu_trace=1`.
  - Written: `Documents/scene.log` (appended), `scene.csv` (one line per frame: the times above, each command buffer's
    GPU time, errors), `scene-0120.png`, `scene-0600.png`, `scene-1200.png`. The summary is one line on the console,
    `scene: PASS ...` or `scene: FAIL ...`, with a line per checked frame (its hashes) before it.
- The test pattern (1.8): `systemcheck://scene/pattern[?seconds=N][&pattern=anim]` shows a fixed picture on the
  Scene tab's full-screen CAMetalLayer (status bar hidden) and copies it into every drawable for N seconds (default 10,
  from 0.5 to 600). A script on a computer can build the same picture and compare it with what the panel scans out.
  The format is BGRA8Unorm (not sRGB, so no conversion), and the drawable is 1125 x 2436 (W x H) on the K40 port; at
  another size the formulas below are applied at that size. Pixel (x, y), counted from the top left starting at 0, is
  (R, G, B) with alpha 255. The first rule that matches applies:
  1. Corner markers, 32 x 32 (x < 32 or x >= W - 32, and y < 32 or y >= H - 32): top left (255, 0, 0), top right
     (0, 255, 0), bottom left (0, 0, 255), bottom right (255, 255, 255).
  2. A 1-pixel border (x = 0, y = 0, x = W - 1 or y = H - 1): (255, 255, 255).
  3. By rows:

     | rows | pixel |
     | --- | --- |
     | y < 32 | (0, 0, 0) |
     | 32 <= y < 432 | colour bars: i = floor(8x / W), c = 7 - i; (255 * bit 1 of c, 255 * bit 2 of c, 255 * bit 0 of c): white, yellow, cyan, green, magenta, red, blue, black from the left |
     | 432 <= y < 1032 | a grid of 1-pixel lines: (255, 255, 255) where x % 16 = 0 or (y - 432) % 16 = 0, otherwise (0, 0, 0) |
     | 1032 <= y < 1132 | single-pixel checkerboard: (255, 255, 255) where x + y is even, otherwise (0, 0, 0) |
     | 1132 <= y < 1532 | ramps: v = floor(256x / W), k = floor((y - 1132) / 100); k = 0: (v, v, v), 1: (v, 0, 0), 2: (0, v, 0), 3: (0, 0, v) |
     | 1532 <= y < 1932 | coordinates: (x % 256, y % 256, floor(x / 256) + 16 * floor(y / 256)) |
     | 1932 <= y < 2132 | the frame counter n: k = floor((y - 1932) / 50), cell = floor(32x / W), b = bit (31 - cell) of the 32-bit word (n for k = 0 and 2, NOT n for k = 1): (255, 255, 255) for a 1, (0, 0, 0) for a 0; k = 3: (n % 256, n % 256, n % 256) |
     | y >= 2132 | (64, 128, 192) |

  In the static pattern n is 0. With `pattern=anim`, n is the number of the drawable being presented, counting from
  0, so each frame changes only the counter band. A torn or partial present shows two different counters: the bands
  at k = 0 and 2 disagree, or k = 1 is not the complement of k = 0. The log gives the size, the FNV-1a 64 hash of frame
  0's bytes (B, G, R, A per pixel, rows of 4W bytes), the time the first drawable was committed, and at the end how
  many drawables were presented and the last value of the counter. The formulas are also in `scene.m`
  (`pattern_pixel`).
- The **Flutter** tab (1.10) runs the checks of [Flutter Check](https://github.com/xiongnemo/ios-alioth-devtools#flutter-check)
  (its `main.dart`, in `flutter/`) in Flutter's engine. The engine (`Flutter.framework`) and the Dart program
  (`App.framework`: the Dart code compiled ahead of time, with its shader) are in the app's `Frameworks` folder, but the
  program does not link them: the tab loads the engine (`dlopen`) and starts it only when the tab is opened or with
  `systemcheck://flutter/run` -- never at launch, never for another tab. Before that it gets the Metal device the way
  the Pixels and Scene tabs do (registering the port's driver if Metal has none); without one it does not start the
  engine, which stops an app that has no Metal device, and the result is `FAIL engine`. It runs when the tab is first
  opened; **Run again** starts a new engine. The checks:
  - `frames`: a moving scene for 5 seconds, frames per second and raster time from Flutter's FrameTiming (FAIL under
    20 frames a second)
  - `tree`: the widget tree read back (`RenderRepaintBoundary.toImage`): stripes, the right half under a
    `BackdropFilter` blur
  - `shapes`, `layers`: rectangles, a circle, a clip path, a linear gradient and a translucent layer, drawn into
    off-screen pictures and compared pixel by pixel
  - `shader`: the app's own fragment shader (`flutter/shaders/quarters.frag`, compiled by impellerc at build time), four
    colours in four quarters, to check orientation
  - `blur`: whether a Gaussian blur's edge goes from dark to light
  - `image`: a small pixel image drawn enlarged, then PNG-encoded, decoded and read back
  - `text`: Latin and Chinese text in the system font, with dark strokes and anti-aliased edges

  The results are on Flutter's page, in a list of the tab's own under it, and in `Documents/fluttercheck.log` in
  Flutter Check's format: a `run` line, one line per check (`PASS` or `FAIL`, the name, the details, separated by
  tabs), then `done` (`done<TAB>-<TAB>N pass, M fail`). When no check could run -- no Metal device, no engine in the
  app, the engine did not start, or its Dart program said nothing for 30 seconds -- the tab writes the log itself, with
  one line named `engine`. A check that takes the app down gets a `CRASHED` line in the log on the way down; the first
  run of a later launch reports it as `CRASHED` again without running it (and `done` adds `, K crashed`), so the other
  checks still give their results, until **Run again** -- as on the Pixels tab. The check running is kept in
  `Documents/fluttercheck.state`, written before it starts, so one during which the app was ended from outside is
  marked the same way. The engine starting counts as a check here (`engine`).

  On the K40 port (2026-12-25, build 72, kit 1.14's kernel): three runs in one launch -- the tab opened, then
  `systemcheck://flutter/run`, then **Run again** tapped -- each 8 pass, 0 fail, 117-121 frames a second, each in a new
  engine. Flutter Check gave the same 8 pass on the same build of the port (build 71's run).
- The **IR** tab (build 73) checks the K40 port's infrared LED through the port's driver, `/dev/hakios-ir`
  ([hakios-alioth](https://github.com/xiongnemo/hakios-alioth)'s `bsd/dev/hakios.ir.c`, boot-arg `ir=N`). The LED
  hangs on the data line of a SPI engine (serial engine 2 of QUP wrapper 0), and the driver sends a frame as a
  1.92 MHz bit stream through the engine's own DMA. `ir=1` makes the node with probe and status only (frames
  refused), `ir=2` sends as well. Without the boot-arg, and on an iPhone, there is no node, and every case is SKIP:
  "no /dev/hakios-ir (not the K40 port, or boot-arg ir= not set)". The ioctls and structures are in `ir.h`, written
  to match the port's `bsd/sys/hakios.ir.h` (branch `w25-ir`), with static asserts on the two structures' sizes
  (2056 and 256 bytes) and on the three ioctl numbers.

  **Run** (or `systemcheck://ir/run`) opens the node and asks the driver to PROBE twice, then reads its STATUS. A
  probe votes the clocks on, reads the engine, the clock's presets and the SMMU, and withdraws the engine's clock
  vote: it writes nothing to the engine, the pins or the SMMU, and nothing is lit. The page shows the status field by
  field: the step and its name, the firmware and protocol, the FIFO and DMA interfaces, the clock's presets and the
  preset and divider chosen, the clock vote and GPIO115-118 as found and after, and the SMMU's match register,
  context and route. The cases:
  - `ir.node`: `/dev/hakios-ir` is a character device and opens read-write. A node that is there but does not open
    FAILs, and the other cases are SKIP.
  - `ir.probe`: both probes end at step 1 (`ok`), and STATUS answers. Any other step FAILs with its name
    (`bus clock`, `protocol`, `dma`, `busy`, `rate`, `engine clock`, `smmu`, `stuck`, ...).
  - `ir.engine`: the engine's firmware is SPI (bits 15:8 of `firmware` are 1) and its own DMA interface is on
    (`dma_on`): the two things a frame sent by DMA needs.
  - `ir.rate`: the clock preset the driver chose (`preset`, `engine_hz`) is one of the presets it read
    (`source_hz`), and `engine_hz` is exactly `divider` x 1.92 MHz x `oversampling`, with a divider from 1 to 0xfff.
    The result also says whether it is the slowest preset that divides, which is the driver's rule.
  - `ir.restore`: bit 12 of the clock vote (GCC 0x52008, serial engine 2's own clock) is back as found
    (`clock_vote_after` against `clock_vote`), and GPIO115-118 are as found (`pins_after` against `pins`; after a
    frame, a pin that was found lent out may be at rest instead, as the driver leaves it). The wrapper's bits 6-9,
    which the driver sets and keeps on because the touch screen and Bluetooth use the same wrapper, are reported but
    not judged.
  - `ir.smmu`: stream 0x5a3 has a way through the SMMU: untranslated (the whole SMMU in bypass, or somebody's match
    register passing the stream untranslated), or a free match register and a free context for the driver's own
    (`smmu_slot`, `smmu_context`); once a frame has set it up, the route it took (`smmu_route`). A match register
    that translates or faults the stream FAILs: the driver leaves it alone and sends nothing.

  **Test flash** (top left, or `systemcheck://ir/flash`) is never part of Run. It sends one frame -- 38 kHz, 5000,
  5000, 5000 µs: lit, dark, lit, about 15 ms -- then reads STATUS. The light is infrared, so the eye does not see
  it: look at the phone's top edge through another phone's camera. `ir.flash` passes when the frame counter went up
  by one, the error counter did not, and the driver's `elapsed_us` is from 14,500 to 25,000 µs. The frame is 900
  words of 32 bits (28,790 samples), which take 15,000 µs at 1.92 MHz, and the time runs from the DMA's start until
  the driver sees the engine idle: a shorter time means the engine ran fast or stopped early. The driver sleeps
  through all but the last 2 ms, so up to 10 ms of late wake-up is allowed (the driver's own limit is 65 ms). With
  `ir=1` the driver refuses frames with `EPERM` before it touches anything: `ir.flash` is SKIP, "frames need
  boot-arg ir=2". Any other error FAILs with its errno and the driver's step.

  The results are on the page and in `Documents/ircheck.log` (appended), in Flutter Check's format: a `run` line
  (Run or Test flash), `note` lines with the driver's numbers (each probe's step, then the status field by field),
  one line per case (`PASS`, `FAIL` or `SKIP`, the name, the details, separated by tabs), then `done`
  (`done<TAB>-<TAB>N pass, M fail, K skipped`). Each is also a console line, `ircheck: ...`.

  On the phone (2026-12-25, the K40 port with `ir=2`): Test flash 17 times, each PASS, the engine's time 15,036 to
  15,046 µs (the ioctl 15.2 ms), and the flash seen at the top edge through another phone's camera; Run 6 pass, 0
  fail, 0 skipped with `ir=2` as the port's default (no `ir=` on the boot line): step 1 (`ok`) at both probes,
  firmware 0x101 (SPI), the DMA interface on, 19.2 MHz / 10 from DFS preset 0, the clock vote and the pins put back
  as found, a free SMMU match register (10) and context (9). Not yet tried on a TV.
- Sensors, Motion and GPS turn their sensors on only while their tab is in front.
- From a computer: `systemcheck://<gpu|metal|video|sensors|motion|gps|effects|pixels|scene|flutter|ir>[/run]` opens
  that tab, `/run` starts it (the Flutter tab starts when it is first opened; after that `/run` is its Run again).
  `systemcheck://ir/flash` is the IR tab's Test flash (one 38 kHz frame, about 15 ms; frames need boot-arg `ir=2`).
  `systemcheck://metal/stress` is the Metal tab's Stress button. `systemcheck://metal/skinning` runs
  `metal.compute.skinning.frame` alone (it may hang the GPU). `systemcheck://scene/pattern` is the
  test pattern above. `systemcheck://effects/photos` adds
  60 numbered test pictures to Photos.
  `systemcheck://effects/still?scene=NAME` (without `?scene`: every scenario in turn) shows an Effects scenario frozen
  -- animations held at a fixed point, the Metal shader at a fixed time -- and prints `effectscheck: still NAME ready`
  when it has settled, then holds it 2 seconds (`&hold=SECONDS` for longer). The two camera scenarios have no fixed
  picture and are skipped.
- Logs: `Documents/gpucheck.log`, `metalcheck.log`, `gpscheck.log`, `effectscheck.log`, `pixelcheck.log`,
  `scene.log`, `fluttercheck.log`, `ircheck.log` (file sharing is on), and lines starting `gpucheck:`, `metalcheck:`,
  `videocheck:`, `gpscheck:`, `effectscheck:`, `pixelcheck:`, `scene:`, `fluttercheck:`, `ircheck:` on `/dev/console`
  and in NSLog. The Flutter tab's console lines are the app's own (the engine started, a run, Run again); the checks'
  results are in `fluttercheck.log`. (Its Dart code also prints them through Flutter's log, as
  `flutter: fluttercheck: ...`; on the K40 port those lines do not reach the console.) The GPS log has satellite
  counts and accuracy only, no coordinates.
- Once the Metal or Pixels tab has registered the port's driver (for the whole process; it cannot be undone), the GPU tab's
  Metal tests pass too and SpriteKit draws with Metal. If the GPU tab ran SKView / SCNView first, SpriteKit and
  SceneKit stay on OpenGL ES and the Metal tab skips them. To see what an ordinary app gets, reopen the app and run the
  GPU tab first.

Bundle ID `com.anzupop.ios.systemcheck`; iOS 15.0 or later, iPhone, portrait. Objective-C and the system's frameworks,
one `.m` file per tab (the IR tab's driver interface in `ir.h`); the Flutter tab adds Flutter's engine and its Dart
code (`flutter/`).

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
bash flutter/build.sh                                        # the Flutter tab's frameworks (macOS, Xcode, Flutter)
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
- The Flutter tab's `Flutter.framework` and `App.framework` are made by `flutter/build.sh`: `flutter/` is a Flutter
  module (`pubspec.yaml`, `lib/main.dart`, the shader) built with `flutter build ios-framework` (release) into
  `build/flutter/`, with the Flutter version `flutter/.fvmrc` names (3.50.2); GitHub Actions clones that version.
  `build.sh` copies them into the app's `Frameworks` (`FLUTTER_FRAMEWORKS=DIR` takes them from elsewhere), without
  their headers, and signs them with ldid as it signs the program. The program does not link them; it has an rpath to
  `Frameworks`. Without them (no macOS or no Flutter, as in the WSL build) the app is built all the same and the
  Flutter tab writes `FAIL engine` (no Flutter.framework in the app). GitHub Actions fails the build unless both
  frameworks are in the app, signed, and the program does not link them.

## Licence

MIT (`LICENSE`). The test video is ffmpeg's `testsrc2` pattern. The Flutter tab's Dart code (`flutter/lib/main.dart`)
and shader are Flutter Check's, from [ios-alioth-devtools](https://github.com/xiongnemo/ios-alioth-devtools) (MIT).
`SystemCheck.ipa` holds Flutter's engine and framework (`Flutter.framework`, and Flutter's Dart framework compiled into
`App.framework`), under Flutter's BSD-3-Clause licence and the notices it ships (in the app:
`Frameworks/App.framework/flutter_assets/NOTICES.Z`).
