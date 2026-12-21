// System Check's Scene tab: one game-like Metal frame, drawn for half a minute, timed pass by pass, and pictures of it
// hashed -- the K40 port's Metal driver tested the way a game uses it rather than a feature at a time. A Unity game
// (Yamanote Rush, 12-21) showed what no small case had: a shader's local arrays in scratch memory, a full-screen layer
// flickering on the panel, a GPU that hung, thin strips of wrong pixels for a while after the start. Everything drawn
// here is made by this file -- no game's or store's assets: a train of six cars on a loop line through a city (terrain
// from noise, 320 instanced buildings with procedural windows, rails and sleepers, 96 poles and their lamps, 288
// alpha-tested trees, a dusk sky, dust and sparks), with time = frame / 60, fixed seeds and a fixed camera path, so that
// frame K is the same picture at every run.
//
// A frame, shaped like a URP frame on a phone; each group its own command buffer, timed by its GPUStartTime / GPUEndTime:
//   shadow       a compute kernel places 2048 particles for the frame's time (from the time alone: no state); a
//                depth-only pass into a 4096 x 2048 Depth32Float atlas, two cascades of 2048 x 2048 (reversed Z, as
//                Unity's on Metal; depth bias; the leaves alpha-tested)
//   opaque       the screen's size times the render scale (0.6, the game's), 4x MSAA RG11B10Float + Depth32Float_Stencil8,
//                ~70 draws -- the toon train and its outline (writing the stencil), the buildings, poles, trees, track,
//                terrain, sky -- with shaders written the way Unity's HLSLcc writes them: local arrays read at run-time
//                indices (336 bytes in the buildings' shader), many constant-buffer reads, 9 to 25 samples with PCF shadow
//                compares, derivatives; the samples and the depth stored
//   transparent  the same targets loaded: glass, lamp halos (stencil-tested), dust (premultiplied), sparks (additive);
//                resolved into a one-sample RG11B10Float
//   bloom        a prefilter at half size, five levels down (a 9-tap blur, two passes a level), five up
//   post         ACES (fitted) tonemap, a 32^3 3D-texture LUT, vignette, into RGBA8Unorm_sRGB with luma in alpha
//   final        FXAA and the upscale into the drawable (BGRA8Unorm_sRGB, the screen's size, a full-screen opaque
//                CAMetalLayer, as a game's), the UI over it (alpha-blended quads: a panel, text, a bar, a gauge); presented
// With systemcheck://scene/run?cbs=2 the frame is committed in two command buffers instead, as the game commits it (the
// first five groups, then the final): then only the two are timed.
//
// Run (or systemcheck://scene/run[?seconds=N][&scale=S][&cbs=2]): 1 s of warm-up, N s measured (30), then frames 120,
// 600 and 1200 drawn again and read back. Measured: fps, the frame time from one present to the next (p50, p95, p99,
// max), the wait for a drawable, the processor's encoding, each command buffer's GPU time, and command buffers that end
// with an error or take over 2 s from commit to completion (FAIL, as metal.stress); a frame not back in 10 s ends the
// run (FAIL: the GPU hung?). Checked: each of those frames read back -- the drawable's picture with its UI (the final
// pass drawn a second time, into a texture of its own) and the resolved scene before post -- and hashed (FNV-1a, 64
// bits), with a 64-pixel-wide PNG; one that the measured run reached is then drawn twice, and both must be the same bytes.
// Written: Documents/scene.log (appended), scene.csv (a line a frame), scene-0120.png, scene-0600.png, scene-1200.png;
// "scene: ..." lines on /dev/console and in NSLog. The Metal tab's Run is not changed by any of it.
//
// (build 38) The K40 port's first run of build 37 drew no 3D world at all -- a flat field, the UI over it -- with no
// error anywhere, so what follows tells an application's bug from a driver's:
//   - four known-answer patches drawn first in the opaque pass, at the left edge, read back from the resolved scene at
//     the checked frames and compared exactly (their colours are exact in RG11B10Float): A, the depth test rejecting
//     a patch behind one already drawn (Greater, reversed Z); B, letting one in front through; C, a patch whose
//     corners and colour come through the scene's vertex descriptor (buffer 6, an indexed draw); D, one placed by an
//     instance's rows in the scene's 47 KB instance buffer. The sky, drawn last at depth 0, must cover none of them;
//     the transparent pass is scissored off their column. A wrong one is a FAIL that says what it got.
//   - ?view=hdr (the resolved scene, plainly tonemapped: no bloom, LUT, vignette or FXAA), post (the uber pass's output
//     before FXAA and the upscale), depth, normal, albedo, nodepth (albedo with the depth test off: what is rasterised at
//     all), shadow (the shadow atlas); the four debug views draw the world with one debug fragment function and no sky.
//     ?resolve=opaque: the opaque pass resolves, no transparent pass (the 4x samples are not stored and loaded again).
//   - a thumbnail of the resolved scene as well (scene-0120-hdr.png ...) and its statistics in the log.
//   - ?cbs=1: the whole frame in one command buffer. The port's driver takes a buffer's GPUStartTime / GPUEndTime from
//     when it saw the work flushed (or the buffer before done) and done: a buffer's time is a completion interval, not
//     its passes' GPU time, and when several finish together one carries the frame -- said in the log. Each frame's
//     span (the first buffer's start to the last one's end) is given in every mode; per-pass GPU times: the driver's
//     metal_gpu_trace=1.
//
// (build 39) Build 38's run: the resolved scene right (the city, its windows, the train), its known answers in place
// (the depth test, the vertex descriptor and the instance buffer all right) but every one of them green -- (0, 1.75, 0)
// for (0.5, 0.25, 0.125) -- which is exactly the colour's 32-bit floats read back as 16-bit halves: their half4
// [[flat]] varying written 32 bits a component by the vertex stage, read 16 bits a component by the fragment stage.
// The probes now take their colour from a fragment-stage constant; the varying kinds are tested apart. The finished
// pictures were a flat wash over a right scene, so before the frames, once, against arithmetic done here:
//   - the 32^3 RGBA16Float LUT's texels read, sampled nearest and linear at their centres (a kernel) and in a fragment
//     shader;
//   - one colour by five paths (a fragment constant, half4 and float4 varyings, flat and smooth) into RGBA16Float and
//     RG11B10Float, exact;
//   - the uber pass itself on eight known colours, with the LUT and without (within 3 of 255).
// Each a "known:" line; a wrong one FAILs the run. And ?lut=off, ?tonemap=off, ?bloom=off, ?vignette=off, ?fxaa=off
// leave a stage out; at the checked frames the post pass's output (scene-NNNN-post.png) and the bloom's numbers too.
//
// (build 40) Build 39's run: the LUT right every way it was read, the colour paths right but half4 [[flat]] (the
// driver's, as build 38's probes showed), and the uber pass writing 0 0 0 on every known colour, with the LUT and
// without -- while in the scene its output was a near-uniform pink and the bloom it added near-uniform too (mean 0.006,
// max 0.0074, under a scene whose highlights reach 113). So its pieces, each a pipeline of its own on the same known
// colours, the same bindings (source texture 0, bloom 1, LUT 2, the sampler state at 1, constants 0..2), each into
// RGBA8Unorm_sRGB, RGBA8Unorm and RGBA16Float: the whole pass; the whole pass without its 3D texture; the source as it
// is, by the bound sampler and by a constexpr one; a constant from a function with the pass's arguments and from a
// one-line pipeline; ACES alone; the vignette alone; the bloom texture as it is; the LUT on the source (a 2D and a 3D
// texture in one function); the source's get_width / get_height (the bloom's prefilter and upsample space their taps
// by them); the bloom's blur with a step of 0 and its prefilter; and the whole pass and the constant again with the
// target cleared first (the scene's pass does not load its target). A line a format.
//
// (build 41) The driver bugs these known answers found are cases of the Metal tab's own now (metal.sampler.index,
// metal.varying.matrix, metal.target.float, metal.sample.edge, metal.texture3d, metal.packed16, metal.gputime). And
// systemcheck://scene/pattern[?seconds=N][&pattern=anim]: a fixed test pattern on the full-screen CAMetalLayer,
// BGRA8Unorm, a drawable a frame for N s (10), every pixel a formula of (x, y) (below, at pattern_pixel; README), so
// that a computer can compare it with the panel's scan-out; anim: a band of it counts the drawables presented.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <simd/simd.h>
#include <time.h>
#include <unistd.h>
#import "check.h"

#pragma mark the numbers

#define SCENE_SECONDS           30.0    /* measured, after the warm-up (?seconds=N; 0: the checked frames only) */
#define SCENE_WARMUP            1.0     /* first, not measured */
#define SCENE_SCALE             0.6     /* the 3D passes' size, of the screen's (?scale=S, 0.25..1): the game's */
#define SCENE_SLOW_S            2.0     /* a command buffer longer than this from commit to completion: FAIL */
#define SCENE_STUCK_S           10.0    /* no frame back in this long: the GPU is taken for hung, the run ends */
#define SCENE_IN_FLIGHT         3       /* frames committed and not completed, at most */
#define SCENE_FPS_ROOM          240     /* the per-frame record's room: (warm-up + seconds) x this */
#define SCENE_SHADOW_W          4096u   /* the shadow atlas: two cascades of 2048 x 2048 (the game's 4096 x 2048) */
#define SCENE_SHADOW_H          2048u
#define SCENE_BLOOM             6       /* bloom levels: half the 3D passes' size, then halves */
#define SCENE_LUT               32      /* the grading LUT: 32^3 */
#define SCENE_PARTICLES         2048u   /* the first 1536 dust, the rest sparks (the kernel's numbers too) */
#define SCENE_DUST              1536u
#define SCENE_CARS              6
#define SCENE_LIGHTS            8       /* lamps lighting a frame (the shaders' arrays): the nearest of SCENE_LAMPS */
#define SCENE_LAMPS             24
#define SCENE_BUILDINGS         320     /* the instances: buildings, poles, trees, then identities */
#define SCENE_POLES             96
#define SCENE_TREES             288
#define SCENE_IDENTITY          704
#define SCENE_INSTANCES         736     /* (the shaders' UnityInstancing array: the same number) */
#define SCENE_TRACK_TABLE       512     /* the track for the kernel: points evenly spaced along it */
#define SCENE_DRAW_SLOT         256     /* a draw's constants in the frame's ring, this far apart */
#define SCENE_DRAWS_MAX         320
#define SCENE_UI_MAX            64
#define SCENE_GROUPS            6
#define SCENE_CHECKS            3

static const unsigned kSceneChecks[SCENE_CHECKS] = { 120, 600, 1200 };
static const char *const kGroupNames[SCENE_GROUPS] = { "shadow", "opaque", "transparent", "bloom", "post", "final" };

/* (build 38) ?view=: what the drawable shows */
enum { VIEW_FINAL, VIEW_HDR, VIEW_DEPTH, VIEW_NORMAL, VIEW_ALBEDO, VIEW_NODEPTH, VIEW_SHADOW, VIEW_POST, VIEW_COUNT };
static const char *const kViewNames[VIEW_COUNT] = { "final", "hdr", "depth", "normal", "albedo", "nodepth", "shadow",
	"post" };
#define VIEW_DEBUG(v)           ((v) >= VIEW_DEPTH && (v) <= VIEW_NODEPTH)     /* the world drawn by fs_debug */

/* the known-answer patches, in NDC at the left edge: A (depth rejects), B (depth passes), C (vertex descriptor),
   D (instance buffer); each one colour exact in RG11B10Float */
#define PROBES                  4
#define PROBE_X0                -0.98f
#define PROBE_X1                -0.84f
#define PROBE_INSTANCE          (SCENE_INSTANCES - 1)
static const float kProbeY[PROBES][2] = { { 0.30f, 0.40f }, { 0.16f, 0.26f }, { 0.02f, 0.12f }, { -0.12f, -0.02f } };
static const float kProbeWant[PROBES][3] = {
	{ 0.5f, 0.25f, 0.125f }, { 0.25f, 0.125f, 0.5f }, { 0.25f, 0.5f, 0.125f }, { 0.125f, 0.25f, 0.5f } };
static const char *const kProbeWhat[PROBES] = {
	"A (a patch behind one drawn: rejected by Greater)", "B (a patch in front: let through)",
	"C (through the vertex descriptor, buffer 6, indexed)", "D (placed by the instance buffer)" };

/* (build 39) the known answers outside the scene: one colour by five paths into an RGBA16Float and an RG11B10Float
   target (a pixel each), exact in both; the LUT's texels read back; the uber pass on known input */
#define KNOWN_PATHS             5
static const struct {
	const char *vs, *fs, *what;
} kKnownPaths[KNOWN_PATHS] = {
	{ "vs_probe", "fs_probe_k", "a fragment-stage constant" },
	{ "vs_probe", "fs_probe", "a half4 [[flat]] varying" },
	{ "vs_known_h", "fs_known_h", "a half4 varying" },
	{ "vs_known_ff", "fs_known_ff", "a float4 [[flat]] varying" },
	{ "vs_known_f", "fs_known_f", "a float4 varying" },
};
static const float kKnownColour[4] = { 0.5f, 0.25f, 0.125f, 1.0f };
#define LUT_PROBES              12
static const unsigned kLutProbe[LUT_PROBES][3] = { { 0, 0, 0 }, { 31, 31, 31 }, { 31, 0, 0 }, { 0, 31, 0 }, { 0, 0, 31 },
	{ 16, 8, 4 }, { 5, 20, 27 }, { 10, 10, 10 }, { 31, 15, 0 }, { 3, 29, 12 }, { 24, 24, 8 }, { 1, 2, 3 } };
/* (build 40) the uber pass taken apart: each piece on the 8 known colours, into each of three formats */
#define UBER_PIECES             13
#define UBER_FORMATS            3
static const struct {
	const char *fs, *what;
} kUberPieces[UBER_PIECES] = {
	{ "fs_uber", "the whole pass (ACES, the LUT)" },
	{ "fs_kv_nolut", "the whole pass without its 3D texture" },
	{ "fs_kv_src", "the source as it is" },
	{ "fs_kv_src_k", "the source by a constexpr sampler" },
	{ "fs_kv_const", "a constant (the pass's arguments unused)" },
	{ "fs_trivial", "a constant (a one-line pipeline)" },
	{ "fs_kv_aces", "ACES alone" },
	{ "fs_kv_vig", "the vignette alone" },
	{ "fs_kv_bloom", "the bloom texture as it is" },
	{ "fs_kv_lut", "the LUT on the source (a 2D and a 3D texture)" },
	{ "fs_kv_size", "the source's get_width and get_height" },
	{ "fs_blur", "the bloom's blur, its step 0 (the source again)" },
	{ "fs_prefilter", "the bloom's prefilter (its taps a texel apart by get_width)" },
};
static const MTLPixelFormat kUberFormat[UBER_FORMATS] = { MTLPixelFormatRGBA8Unorm_sRGB, MTLPixelFormatRGBA8Unorm,
	MTLPixelFormatRGBA16Float };
static const char *const kUberFormatName[UBER_FORMATS] = { "RGBA8Unorm_sRGB", "RGBA8Unorm", "RGBA16Float" };
static const float kUberBloom[3] = { 0.25f, 0.5f, 0.125f };
/* the rows: every piece with the target not loaded (as the scene's pass), then the whole pass and the one-line constant
   with the target cleared first */
#define UBER_ROWS               (UBER_PIECES + 2)

static int
uber_row_piece(int row)
{
	return row < UBER_PIECES ? row : row == UBER_PIECES ? 0 : 5;
}

static BOOL
uber_row_cleared(int row)
{
	return row >= UBER_PIECES;
}
#define UBER_PROBES             8
static const float kUberIn[UBER_PROBES][3] = { { 0, 0, 0 }, { 0.25f, 0.25f, 0.25f }, { 0.5f, 0.25f, 0.125f }, { 1, 1, 1 },
	{ 2, 1, 0.5f }, { 0.125f, 0.5f, 1 }, { 4, 4, 4 }, { 0.0625f, 0.03125f, 0.25f } };

/* the world, in metres */
#define TRACK_RX                420.0   /* the loop: an ellipse, 2.2 km round */
#define TRACK_RZ                260.0
#define TRACK_N                 4096    /* points of it, for its length */
#define TRAIN_SPEED             22.0    /* m/s (79 km/h) */
#define TRAIN_START             40.0    /* where the head is at t = 0 */
#define CAR_PITCH               20.5    /* one car's centre to the next's */

#pragma mark the record: Documents/scene.log, /dev/console and NSLog

#define LINE_BYTES              260     /* a console line, after "scene: ", at most */

static int g_log = -1, g_console = -1;
static volatile sig_atomic_t g_running;         /* a run is going on (for the crash hooks) */
static volatile sig_atomic_t g_frame;           /* the frame being encoded */

static NSString *
docs_path(NSString *name)
{
	NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?:
	    NSTemporaryDirectory();

	[NSFileManager.defaultManager createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil
	    error:nil];
	return [documents stringByAppendingPathComponent:name];
}

/* a line into scene.log (with the time, flushed), NSLog, and /dev/console as "scene: TEXT" in pieces of LINE_BYTES */
static void say(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

static void
say(NSString *format, ...)
{
	va_list arguments;
	NSString *text;
	char stamp[16];
	time_t now = time(NULL);
	struct tm tm;

	va_start(arguments, format);
	text = [[NSString alloc] initWithFormat:format arguments:arguments];
	va_end(arguments);
	text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
	localtime_r(&now, &tm);
	strftime(stamp, sizeof(stamp), "%H:%M:%S", &tm);
	if (g_log >= 0) {
		NSData *line = [[NSString stringWithFormat:@"%s %@\n", stamp, text] dataUsingEncoding:NSUTF8StringEncoding];

		(void)write(g_log, line.bytes, line.length);
		(void)fsync(g_log);
	}
	NSLog(@"scene: %@", text);
	if (g_console >= 0) {
		NSData *bytes = [text dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:YES];
		const char *p = bytes.bytes;
		size_t left = bytes.length;
		BOOL first = YES;

		do {
			const char *head = first ? "scene: " : "scene: ... ";
			size_t h = strlen(head), n = MIN(left, (size_t)LINE_BYTES);
			char line[LINE_BYTES + 32];

			memcpy(line, head, h);
			memcpy(line + h, p, n);
			line[h + n] = '\n';
			(void)write(g_console, line, h + n + 1);
			p += n;
			left -= n;
			first = NO;
		} while (left > 0);
	}
}

/* (main.m's crash handler calls these on the way down) the frame it was at, into the log and onto the console */
static void
scene_crashed(int signal_number)
{
	char line[1400];
	int n;

	if (!g_running) {
		return;
	}
	n = snprintf(line, sizeof(line), "CRASHED: signal %d at frame %d: %s%s", signal_number, (int)g_frame,
	    check_crash_where, check_crash_where[0] != '\0' ? "" : "\n");
	if (g_log >= 0 && n > 0) {
		(void)write(g_log, line, (size_t)MIN(n, (int)sizeof(line) - 1));
		(void)fsync(g_log);
	}
	n = snprintf(line, sizeof(line), "scene: CRASHED: signal %d at frame %d\n", signal_number, (int)g_frame);
	if (g_console >= 0 && n > 0) {
		(void)write(g_console, line, (size_t)n);
	}
}

static void
scene_uncaught(NSException *exception)
{
	if (g_running) {
		say(@"CRASHED at frame %d: %@: %@ (%@)", (int)g_frame, exception.name, exception.reason, check_backtrace(exception));
	}
}

#pragma mark the shaders: compiled on the phone (newLibraryWithSource:), checked by mslcheck.py in CI

/*
 * Every member of the constant buffers a float4 (or int4), so that the structs below are the same bytes. The shaders
 * are ours, written the way Unity's HLSLcc writes a game's (u_xlat temporaries, ImmCB_ and TempArray local arrays,
 * hlslcc_mtx4x4 column arrays, a constexpr compare sampler): the names after it, nothing of any game's.
 */
static NSString *const kSceneSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- what the frame shares: constant buffers named and laid out the way Unity's HLSLcc writes them (the content our\n"
"   own). Every member a float4 (or int4), so that the CPU's struct is the same bytes. ---- */\n"
"struct FrameGlobals_Type {\n"
"    float4 hlslcc_mtx4x4unity_MatrixVP[4];\n"
"    float4 hlslcc_mtx4x4unity_MatrixV[4];\n"
"    float4 hlslcc_mtx4x4unity_MatrixInvVP[4];\n"
"    float4 hlslcc_mtx4x4_MainLightVP[8];\n"
"    float4 hlslcc_mtx4x4_MainLightWorldToShadow[12];\n"
"    float4 hlslcc_mtx4x4_CarToWorld[24];\n"
"    float4 _WorldSpaceCameraPos;\n"
"    float4 _TimeParameters;\n"
"    float4 _MainLightPosition;\n"
"    float4 _MainLightColor;\n"
"    float4 _CascadeShadowSplitSpheres0;\n"
"    float4 _CascadeShadowSplitSpheres1;\n"
"    float4 _CascadeShadowSplitSphereRadii;\n"
"    float4 _MainLightShadowParams;\n"
"    float4 _MainLightShadowmapSize;\n"
"    float4 _AdditionalLightsCount;\n"
"    float4 _AdditionalLightsPosition[8];\n"
"    float4 _AdditionalLightsColor[8];\n"
"    float4 _AmbientSky;\n"
"    float4 _AmbientGround;\n"
"    float4 _FogColor;\n"
"    float4 _FogParams;\n"
"    float4 _SunParams;\n"
"    float4 _ScreenParams;\n"
"    float4 _TrainParams;\n"
"};\n"
"\n"
"struct UnityPerDraw_Type {\n"
"    float4 hlslcc_mtx4x4unity_ObjectToWorld[4];\n"
"    float4 _BaseColor;\n"
"    float4 _MaterialParams;\n"
"    int4 _DrawInfo;\n"
"};\n"
"\n"
"struct unity_Builtins0Array_Type {\n"
"    float4 unity_ObjectToWorldRows[3];\n"
"    float4 unity_InstanceParams;\n"
"};\n"
"\n"
"struct UnityInstancing_PerDraw0_Type {\n"
"    unity_Builtins0Array_Type unity_Builtins0Array[736];\n"
"};\n"
"\n"
"struct Mtl_VertexIn {\n"
"    float3 POSITION0 [[ attribute(0) ]];\n"
"    float4 NORMAL0 [[ attribute(1) ]];\n"
"    float2 TEXCOORD0 [[ attribute(2) ]];\n"
"    half4 COLOR0 [[ attribute(3) ]];\n"
"};\n"
"\n"
"struct Mtl_VertexOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float3 TEXCOORD0;\n"
"    float3 TEXCOORD1;\n"
"    float4 TEXCOORD2;\n"
"    half4 COLOR0;\n"
"    float4 TEXCOORD3 [[ flat ]];\n"
"};\n"
"\n"
"struct Mtl_FragmentOut {\n"
"    half4 SV_Target0 [[ color(0) ]];\n"
"};\n"
"\n"
"struct Mtl_ShadowOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float2 TEXCOORD0;\n"
"};\n"
"\n"
"struct Particle_Type {\n"
"    float4 position_size;\n"
"    float4 colour;\n"
"};\n"
"\n"
"/* ---- helpers ---- */\n"
"\n"
"static inline uint scene_hash(uint x)\n"
"{\n"
"    x ^= x >> 16u;\n"
"    x *= 0x7feb352du;\n"
"    x ^= x >> 15u;\n"
"    x *= 0x846ca68bu;\n"
"    x ^= x >> 16u;\n"
"    return x;\n"
"}\n"
"\n"
"static inline float scene_rand(uint x)\n"
"{\n"
"    return float(scene_hash(x) >> 8u) * (1.0 / 16777216.0);\n"
"}\n"
"\n"
"/* p through a matrix of four float4 columns (HLSLcc's hlslcc_mtx4x4 arrays) */\n"
"static inline float4 scene_mul(constant float4 *m, float3 p)\n"
"{\n"
"    float4 r = p.yyyy * m[1];\n"
"    r = m[0] * p.xxxx + r;\n"
"    r = m[2] * p.zzzz + r;\n"
"    return r + m[3];\n"
"}\n"
"\n"
"/* the fog every surface ends with: by distance, thinner with height */\n"
"static inline float3 scene_fog(constant FrameGlobals_Type& FrameGlobals, float3 colour, float3 wpos)\n"
"{\n"
"    float3 d = wpos - FrameGlobals._WorldSpaceCameraPos.xyz;\n"
"    float dist = length(d);\n"
"    float h = exp(-max(wpos.y, 0.0) * FrameGlobals._FogParams.y);\n"
"    float f = 1.0 - exp(-max(dist - FrameGlobals._FogParams.z, 0.0) * FrameGlobals._FogParams.x * h);\n"
"    return mix(colour, FrameGlobals._FogColor.xyz, saturate(f));\n"
"}\n"
"\n"
"/* the cascade a point is in, by Unity's split spheres: 0, 1, or 2 for none */\n"
"static inline int scene_cascade(constant FrameGlobals_Type& FrameGlobals, float3 wpos)\n"
"{\n"
"    float3 a = wpos - FrameGlobals._CascadeShadowSplitSpheres0.xyz;\n"
"    float3 b = wpos - FrameGlobals._CascadeShadowSplitSpheres1.xyz;\n"
"    float w0 = dot(a, a) < FrameGlobals._CascadeShadowSplitSphereRadii.x ? 1.0 : 0.0;\n"
"    float w1 = dot(b, b) < FrameGlobals._CascadeShadowSplitSphereRadii.y ? 1.0 : 0.0;\n"
"    w1 = saturate(w1 - w0);\n"
"    return int(2.0 - (w0 + w1));\n"
"}\n"
"\n"
"/* a point into cascade c's half of the atlas: uv, and the depth to compare with (reversed, as Unity's on Metal) */\n"
"static inline float3 scene_shadow_coord(constant FrameGlobals_Type& FrameGlobals, float3 p, int c)\n"
"{\n"
"    return scene_mul(FrameGlobals.hlslcc_mtx4x4_MainLightWorldToShadow + c * 4, p).xyz;\n"
"}\n"
"\n"
"/* the main light's shadow: four compares half a texel apart (URP's mobile soft shadows) */\n"
"static inline float scene_shadow4(constant FrameGlobals_Type& FrameGlobals, depth2d<float, access::sample> map,\n"
"    float3 wpos, float3 n)\n"
"{\n"
"    constexpr sampler _mtl_xl_shadow_sampler(address::clamp_to_edge, filter::linear, compare_func::greater_equal);\n"
"    int c = scene_cascade(FrameGlobals, wpos);\n"
"    if (c >= 2) {\n"
"        return 1.0;\n"
"    }\n"
"    float3 sc = scene_shadow_coord(FrameGlobals, wpos + n * (0.05 + 0.1 * float(c)), c);\n"
"    float2 t = FrameGlobals._MainLightShadowmapSize.xy * 0.5;\n"
"    float s = map.sample_compare(_mtl_xl_shadow_sampler, sc.xy + float2(-t.x, -t.y), sc.z, level(0.0));\n"
"    s += map.sample_compare(_mtl_xl_shadow_sampler, sc.xy + float2(t.x, -t.y), sc.z, level(0.0));\n"
"    s += map.sample_compare(_mtl_xl_shadow_sampler, sc.xy + float2(-t.x, t.y), sc.z, level(0.0));\n"
"    s += map.sample_compare(_mtl_xl_shadow_sampler, sc.xy + float2(t.x, t.y), sc.z, level(0.0));\n"
"    return mix(1.0, s * 0.25, FrameGlobals._MainLightShadowParams.x);\n"
"}\n"
"\n"
"/* a point on the track, s metres along it (the table: 512 points evenly spaced along its length L) */\n"
"static inline float3 scene_track(constant float4 *track, float s, float L, thread float3& tangent)\n"
"{\n"
"    float u = (s - L * floor(s / L)) / L * 512.0;\n"
"    float f = fract(u);\n"
"    int i0 = int(u) & 511;\n"
"    int i1 = (i0 + 1) & 511;\n"
"    tangent = normalize(track[i1].xyz - track[i0].xyz);\n"
"    return mix(track[i0].xyz, track[i1].xyz, f);\n"
"}\n"
"\n"
"/* a train car's vertex in the world: swaying (roll and bounce), its pantograph (COLOR0.z) going up and down, pushed\n"
"   out along its normal by _MaterialParams.w (the outline), then through the car's matrix */\n"
"static inline float3 scene_train_world(constant FrameGlobals_Type& FrameGlobals,\n"
"    constant UnityPerDraw_Type& UnityPerDraw,\n"
"    Mtl_VertexIn input, thread float3& n)\n"
"{\n"
"    int car = UnityPerDraw._DrawInfo.y;\n"
"    float t = FrameGlobals._TimeParameters.x;\n"
"    float fc = float(car);\n"
"    float roll = sin(t * 2.1 + fc * 1.3) * 0.012 + sin(t * 5.3 + fc * 0.7) * 0.004;\n"
"    float bounce = sin(t * 7.7 + fc * 2.1) * 0.015;\n"
"    float3 p = input.POSITION0;\n"
"    p.y += float(input.COLOR0.z) * (sin(t * 3.0 + fc) * 0.15 + 0.1);\n"
"    float cr = cos(roll);\n"
"    float sr = sin(roll);\n"
"    float3 q = float3(p.x * cr - (p.y - 0.8) * sr, p.x * sr + (p.y - 0.8) * cr + 0.8 + bounce, p.z);\n"
"    float3 m = float3(input.NORMAL0.x * cr - input.NORMAL0.y * sr, input.NORMAL0.x * sr + input.NORMAL0.y * cr,\n"
"        input.NORMAL0.z);\n"
"    q += m * UnityPerDraw._MaterialParams.w;\n"
"    constant float4 *M = FrameGlobals.hlslcc_mtx4x4_CarToWorld + car * 4;\n"
"    n = normalize(M[0].xyz * m.x + M[1].xyz * m.y + M[2].xyz * m.z);\n"
"    return M[0].xyz * q.x + M[1].xyz * q.y + M[2].xyz * q.z + M[3].xyz;\n"
"}\n"
"\n"
"/* ---- the particles: where each is at this frame's time, a function of the time alone (no state kept) ---- */\n"
"\n"
"kernel void k_particles(\n"
"    device Particle_Type* particles [[ buffer(0) ]],\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(1) ]],\n"
"    constant float4* track [[ buffer(2) ]],\n"
"    uint id [[ thread_position_in_grid ]])\n"
"{\n"
"    if (id >= 2048u) {\n"
"        return;\n"
"    }\n"
"    float t = FrameGlobals._TimeParameters.x;\n"
"    float r0 = scene_rand(id * 4u + 1u);\n"
"    float r1 = scene_rand(id * 4u + 2u);\n"
"    float r2 = scene_rand(id * 4u + 3u);\n"
"    float r3 = scene_rand(id * 4u + 4u);\n"
"    float L = FrameGlobals._TrainParams.z;\n"
"    float3 up = float3(0.0, 1.0, 0.0);\n"
"    float3 tangent;\n"
"    Particle_Type p;\n"
"    if (id < 1536u) {\n"
"        /* dust from under the cars, rising and spreading */\n"
"        float life = 2.5 + r0 * 1.5;\n"
"        float age = fract(t / life + r1) * life;\n"
"        float ts = t - age;\n"
"        float s = FrameGlobals._TrainParams.x + FrameGlobals._TrainParams.y * ts - (float(id % 6u) + 0.5) * 20.5 +\n"
"            (r2 - 0.5) * 16.0;\n"
"        float3 base = scene_track(track, s, L, tangent);\n"
"        float3 right = normalize(cross(tangent, up));\n"
"        float3 pos = base + right * ((r3 - 0.5) * (3.4 + age * 0.8)) + up * (0.35 + age * 0.55);\n"
"        float a = (1.0 - age / life) * smoothstep(0.0, 0.25, age) * 0.32;\n"
"        p.position_size = float4(pos, 0.35 + age * 0.75);\n"
"        p.colour = float4(0.56, 0.52, 0.47, a);\n"
"    } else {\n"
"        /* sparks off the first car's pantograph, falling */\n"
"        float life = 0.35 + r0 * 0.45;\n"
"        float age = fract(t / life + r1) * life;\n"
"        float ts = t - age;\n"
"        float s = FrameGlobals._TrainParams.x + FrameGlobals._TrainParams.y * ts - 10.25 + 4.0;\n"
"        float3 base = scene_track(track, s, L, tangent);\n"
"        float3 right = normalize(cross(tangent, up));\n"
"        float3 v = tangent * (FrameGlobals._TrainParams.y * 0.9) + right * ((r2 - 0.5) * 5.0) + up * (1.5 + r3 * 3.0);\n"
"        float3 pos = base + up * 5.45 + v * age - up * (4.9 * age * age);\n"
"        float fade = 1.0 - age / life;\n"
"        p.position_size = float4(pos, 0.05 + 0.05 * fade);\n"
"        p.colour = float4(float3(7.0, 3.8, 1.3) * fade, fade);\n"
"    }\n"
"    particles[id] = p;\n"
"}\n"
"\n"
"/* ---- the shadow casters: depth only, into one cascade of the 4096 x 2048 atlas (_DrawInfo.w) ---- */\n"
"\n"
"vertex Mtl_ShadowOut vs_shadow(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    constant UnityInstancing_PerDraw0_Type& UnityInstancing_PerDraw0 [[ buffer(2) ]],\n"
"    uint mtl_InstanceID [[ instance_id ]],\n"
"    Mtl_VertexIn input [[ stage_in ]])\n"
"{\n"
"    Mtl_ShadowOut output;\n"
"    int u_xlati0 = int(mtl_InstanceID) + UnityPerDraw._DrawInfo.x;\n"
"    float4 u_xlat1 = float4(input.POSITION0, 1.0);\n"
"    float3 u_xlat2;\n"
"    u_xlat2.x = dot(UnityInstancing_PerDraw0.unity_Builtins0Array[u_xlati0].unity_ObjectToWorldRows[0], u_xlat1);\n"
"    u_xlat2.y = dot(UnityInstancing_PerDraw0.unity_Builtins0Array[u_xlati0].unity_ObjectToWorldRows[1], u_xlat1);\n"
"    u_xlat2.z = dot(UnityInstancing_PerDraw0.unity_Builtins0Array[u_xlati0].unity_ObjectToWorldRows[2], u_xlat1);\n"
"    float u_xlat3 = input.POSITION0.y * input.POSITION0.y * UnityPerDraw._MaterialParams.z;\n"
"    float u_xlat4 = FrameGlobals._TimeParameters.x * 1.7 + dot(u_xlat2.xz, float2(0.13, 0.07));\n"
"    u_xlat2.x = sin(u_xlat4) * u_xlat3 + u_xlat2.x;\n"
"    u_xlat2.z = cos(u_xlat4 * 0.83) * u_xlat3 * 0.6 + u_xlat2.z;\n"
"    output.mtl_Position = scene_mul(FrameGlobals.hlslcc_mtx4x4_MainLightVP + UnityPerDraw._DrawInfo.w * 4, u_xlat2);\n"
"    output.TEXCOORD0 = input.TEXCOORD0;\n"
"    return output;\n"
"}\n"
"\n"
"vertex Mtl_ShadowOut vs_shadow_train(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    Mtl_VertexIn input [[ stage_in ]])\n"
"{\n"
"    Mtl_ShadowOut output;\n"
"    float3 n;\n"
"    float3 w = scene_train_world(FrameGlobals, UnityPerDraw, input, n);\n"
"    output.mtl_Position = scene_mul(FrameGlobals.hlslcc_mtx4x4_MainLightVP + UnityPerDraw._DrawInfo.w * 4, w);\n"
"    output.TEXCOORD0 = input.TEXCOORD0;\n"
"    return output;\n"
"}\n"
"\n"
"/* the leaves' shadow: alpha-tested, as their colour is */\n"
"fragment void fs_shadow_cut(\n"
"    sampler sampler_BaseMap [[ sampler (0) ]],\n"
"    texture2d<half, access::sample > _BaseMap [[ texture(0) ]] ,\n"
"    Mtl_ShadowOut input [[ stage_in ]])\n"
"{\n"
"    half4 u_xlat16_0 = _BaseMap.sample(sampler_BaseMap, input.TEXCOORD0);\n"
"    if (u_xlat16_0.w < half(0.5)) {\n"
"        discard_fragment();\n"
"    }\n"
"}\n"
"\n"
"/* ---- the opaque pass (4x, RG11B10Float + Depth32Float_Stencil8) ---- */\n"
"\n"
"vertex Mtl_VertexOut vs_world(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    constant UnityInstancing_PerDraw0_Type& UnityInstancing_PerDraw0 [[ buffer(2) ]],\n"
"    uint mtl_InstanceID [[ instance_id ]],\n"
"    Mtl_VertexIn input [[ stage_in ]])\n"
"{\n"
"    Mtl_VertexOut output;\n"
"    float4 u_xlat0;\n"
"    float4 u_xlat1;\n"
"    float4 u_xlat2;\n"
"    float3 u_xlat3;\n"
"    int u_xlati4;\n"
"    u_xlati4 = int(mtl_InstanceID) + UnityPerDraw._DrawInfo.x;\n"
"    constant float4 *R = UnityInstancing_PerDraw0.unity_Builtins0Array[u_xlati4].unity_ObjectToWorldRows;\n"
"    u_xlat1 = float4(input.POSITION0, 1.0);\n"
"    u_xlat0.x = dot(R[0], u_xlat1);\n"
"    u_xlat0.y = dot(R[1], u_xlat1);\n"
"    u_xlat0.z = dot(R[2], u_xlat1);\n"
"    /* wind: the higher a vertex the more it sways (the foliage's _MaterialParams.z; 0 elsewhere) */\n"
"    u_xlat2.x = input.POSITION0.y * input.POSITION0.y * UnityPerDraw._MaterialParams.z;\n"
"    u_xlat2.y = FrameGlobals._TimeParameters.x * 1.7 + dot(u_xlat0.xz, float2(0.13, 0.07));\n"
"    u_xlat0.x = sin(u_xlat2.y) * u_xlat2.x + u_xlat0.x;\n"
"    u_xlat0.z = cos(u_xlat2.y * 0.83) * u_xlat2.x * 0.6 + u_xlat0.z;\n"
"    output.TEXCOORD0 = u_xlat0.xyz;\n"
"    u_xlat1 = u_xlat0.yyyy * FrameGlobals.hlslcc_mtx4x4unity_MatrixVP[1];\n"
"    u_xlat1 = FrameGlobals.hlslcc_mtx4x4unity_MatrixVP[0] * u_xlat0.xxxx + u_xlat1;\n"
"    u_xlat1 = FrameGlobals.hlslcc_mtx4x4unity_MatrixVP[2] * u_xlat0.zzzz + u_xlat1;\n"
"    output.mtl_Position = u_xlat1 + FrameGlobals.hlslcc_mtx4x4unity_MatrixVP[3];\n"
"    u_xlat3.x = dot(R[0].xyz, input.NORMAL0.xyz);\n"
"    u_xlat3.y = dot(R[1].xyz, input.NORMAL0.xyz);\n"
"    u_xlat3.z = dot(R[2].xyz, input.NORMAL0.xyz);\n"
"    output.TEXCOORD1 = normalize(u_xlat3);\n"
"    /* a building's face (_DrawInfo.z 1): its coordinates in metres -- the unit box's times the instance's scale */\n"
"    if (UnityPerDraw._DrawInfo.z == 1) {\n"
"        float3 s = float3(length(float3(R[0].x, R[1].x, R[2].x)), length(float3(R[0].y, R[1].y, R[2].y)),\n"
"            length(float3(R[0].z, R[1].z, R[2].z)));\n"
"        float3 m = (input.POSITION0 + float3(0.5, 0.0, 0.5)) * s;\n"
"        float3 an = abs(input.NORMAL0.xyz);\n"
"        output.TEXCOORD2.xy = an.x > 0.5 ? float2(m.zy) : (an.z > 0.5 ? float2(m.xy) : float2(m.xz));\n"
"        output.TEXCOORD2.zw = an.x > 0.5 ? float2(s.zy) : (an.z > 0.5 ? float2(s.xy) : float2(s.xz));\n"
"    } else {\n"
"        output.TEXCOORD2 = float4(input.TEXCOORD0, 0.0, 0.0);\n"
"    }\n"
"    output.COLOR0 = input.COLOR0;\n"
"    output.TEXCOORD3 = UnityInstancing_PerDraw0.unity_Builtins0Array[u_xlati4].unity_InstanceParams;\n"
"    return output;\n"
"}\n"
"\n"
"/*\n"
" * The buildings: a facade atlas sampled by gradient, a normal map on a frame made from derivatives, a window grid\n"
" * smoothed by fwidth, lit windows, the sky's reflection, the sun through a 3x3 tent of shadow compares and the eight\n"
" * lamps -- with HLSLcc's local arrays: an immediate constant buffer (per style), the tent's weights and places, the\n"
" * lamps' terms, each read at an index the pixel decides (336 bytes of them).\n"
" */\n"
"fragment Mtl_FragmentOut fs_building(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    sampler sampler_BaseMap [[ sampler (0) ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    sampler sampler_LinearRepeat [[ sampler (2) ]],\n"
"    texture2d<half, access::sample > _BaseMap [[ texture(0) ]] ,\n"
"    texture2d<half, access::sample > _BumpMap [[ texture(1) ]] ,\n"
"    texture2d<float, access::sample > _NoiseTex [[ texture(2) ]] ,\n"
"    texturecube<half, access::sample > _GlossyEnvironmentCubeMap [[ texture(3) ]] ,\n"
"    depth2d<float, access::sample > _MainLightShadowmapTexture [[ texture(4) ]] ,\n"
"    Mtl_VertexOut input [[ stage_in ]])\n"
"{\n"
"    constexpr sampler _mtl_xl_shadow_sampler(address::clamp_to_edge, filter::linear, compare_func::greater_equal);\n"
"    Mtl_FragmentOut output;\n"
"    float4 ImmCB_0[4];\n"
"    float4 u_xlat_TempArray0[8];\n"
"    float4 u_xlat_TempArray1[9];\n"
"    float4 u_xlat_TempArray2[9];\n"
"    float4 u_xlat0;\n"
"    float4 u_xlat1;\n"
"    float4 u_xlat2;\n"
"    float4 u_xlat3;\n"
"    float4 u_xlat4;\n"
"    float4 u_xlat5;\n"
"    float4 u_xlat6;\n"
"    float4 u_xlat7;\n"
"    half4 u_xlat16_0;\n"
"    half4 u_xlat16_1;\n"
"    half4 u_xlat16_2;\n"
"    int u_xlati0;\n"
"    int u_xlati1;\n"
"    int u_xlati2;\n"
"    uint u_xlatu0;\n"
"    float u_xlat8;\n"
"    float u_xlat9;\n"
"    ImmCB_0[0].x = 0.20; ImmCB_0[0].y = 0.30; ImmCB_0[0].z = 1.00; ImmCB_0[0].w = 0.55;\n"
"    ImmCB_0[1].x = 0.12; ImmCB_0[1].y = 0.20; ImmCB_0[1].z = 0.85; ImmCB_0[1].w = 0.70;\n"
"    ImmCB_0[2].x = 0.65; ImmCB_0[2].y = 0.85; ImmCB_0[2].z = 0.60; ImmCB_0[2].w = 0.25;\n"
"    ImmCB_0[3].x = 0.18; ImmCB_0[3].y = 0.25; ImmCB_0[3].z = 1.10; ImmCB_0[3].w = 0.60;\n"
"    u_xlati0 = int(input.TEXCOORD3.x) & 3;\n"
"    u_xlat7 = ImmCB_0[u_xlati0];\n"
"\n"
"    /* the face's normal from the position's derivatives (a box: flat), turned to the vertex normal's side */\n"
"    float3 wpos = input.TEXCOORD0;\n"
"    float3 dpx = dfdx(wpos);\n"
"    float3 dpy = dfdy(wpos);\n"
"    float3 cr = cross(dpy, dpx);\n"
"    u_xlat0.xyz = cr * rsqrt(max(dot(cr, cr), 1e-20));\n"
"    u_xlat8 = dot(u_xlat0.xyz, input.TEXCOORD1);\n"
"    u_xlat0.xyz = u_xlat8 < 0.0 ? -u_xlat0.xyz : float3(u_xlat0.xyz);\n"
"\n"
"    /* the window grid, in metres, its edges smoothed by fwidth; none on the roof nor in the bottom metre */\n"
"    float2 fuv = input.TEXCOORD2.xy;\n"
"    u_xlat1.xy = fuv * float2(1.0 / 2.6, 1.0 / 3.4);\n"
"    u_xlat1.zw = floor(u_xlat1.xy);\n"
"    u_xlat2.xy = fract(u_xlat1.xy);\n"
"    u_xlat2.zw = fwidth(u_xlat1.xy);\n"
"    u_xlat3.xy = smoothstep(float2(0.22) - u_xlat2.zw, float2(0.22) + u_xlat2.zw, u_xlat2.xy);\n"
"    u_xlat3.zw = smoothstep(float2(0.78) - u_xlat2.zw, float2(0.78) + u_xlat2.zw, u_xlat2.xy);\n"
"    u_xlat3.xy = u_xlat3.xy * (float2(1.0) - u_xlat3.zw);\n"
"    u_xlat8 = u_xlat3.x * u_xlat3.y;\n"
"    u_xlat8 = u_xlat8 * (abs(u_xlat0.y) < 0.5 ? 1.0 : 0.0) * step(1.0, fuv.y);\n"
"\n"
"    /* the style's quarter of the atlas, every 6 m, sampled with the gradients of the coordinates before they wrap */\n"
"    u_xlat4.xy = fuv * (1.0 / 6.0);\n"
"    u_xlat4.zw = float2(float(u_xlati0 & 1), float(u_xlati0 >> 1)) * 0.5;\n"
"    u_xlat5.xy = fract(u_xlat4.xy) * 0.49 + u_xlat4.zw + 0.005;\n"
"    u_xlat16_0 = _BaseMap.sample(sampler_BaseMap, u_xlat5.xy, gradient2d(dfdx(u_xlat4.xy) * 0.49,\n"
"        dfdy(u_xlat4.xy) * 0.49));\n"
"\n"
"    /* panels: a tangent-space normal map on a frame from the derivatives (the mesh has no tangents) */\n"
"    u_xlat16_1 = _BumpMap.sample(sampler_LinearRepeat, fuv * (1.0 / 3.4), bias(0.5));\n"
"    u_xlat2.xyz = float3(u_xlat16_1.xyz) * 2.0 - 1.0;\n"
"    float2 duvx = dfdx(fuv);\n"
"    float2 duvy = dfdy(fuv);\n"
"    float3 dp2perp = cross(dpy, u_xlat0.xyz);\n"
"    float3 dp1perp = cross(u_xlat0.xyz, dpx);\n"
"    float3 T = dp2perp * duvx.x + dp1perp * duvy.x;\n"
"    float3 B = dp2perp * duvx.y + dp1perp * duvy.y;\n"
"    u_xlat9 = rsqrt(max(max(dot(T, T), dot(B, B)), 1e-20));\n"
"    u_xlat3.xyz = T * (u_xlat9 * u_xlat2.x) + B * (u_xlat9 * u_xlat2.y) + u_xlat0.xyz * u_xlat2.z;\n"
"    u_xlat3.xyz = u_xlat3.xyz * rsqrt(max(dot(u_xlat3.xyz, u_xlat3.xyz), 1e-20));\n"
"\n"
"    /* grime: two scales of noise */\n"
"    u_xlat4.x = _NoiseTex.sample(sampler_LinearRepeat, wpos.xz * 0.031 + wpos.yy * 0.017).x;\n"
"    u_xlat4.y = _NoiseTex.sample(sampler_LinearRepeat, fuv * 0.23).x;\n"
"    u_xlat4.z = mix(1.0, u_xlat4.x * 0.6 + 0.6, u_xlat7.w) * (0.85 + 0.3 * u_xlat4.y);\n"
"\n"
"    /* a window lit or not: a hash of its cell and the building's seed against the building's share */\n"
"    u_xlatu0 = (uint(int(u_xlat1.z) + 8192) * 73856093u) ^ (uint(int(u_xlat1.w) + 8192) * 19349663u) ^\n"
"        uint(input.TEXCOORD3.y * 16777216.0);\n"
"    u_xlat9 = scene_rand(u_xlatu0);\n"
"    u_xlat5.z = scene_rand(u_xlatu0 + 17u);\n"
"    u_xlat5.w = (u_xlat9 < input.TEXCOORD3.z ? 1.0 : 0.0) * u_xlat8;\n"
"\n"
"    /* the sun, through a 3x3 tent of compares: the weights and places made a pixel at a time, then read in an order\n"
"       the pixel decides */\n"
"    float shadow = 1.0;\n"
"    u_xlati1 = scene_cascade(FrameGlobals, wpos);\n"
"    if (u_xlati1 < 2) {\n"
"        u_xlat6.xyz = scene_shadow_coord(FrameGlobals, wpos + u_xlat0.xyz * (0.05 + 0.1 * float(u_xlati1)), u_xlati1);\n"
"        u_xlat2.xy = u_xlat6.xy * FrameGlobals._MainLightShadowmapSize.zw - 0.5;\n"
"        u_xlat2.zw = fract(u_xlat2.xy);\n"
"        float3 wx = float3((1.0 - u_xlat2.z) * (1.0 - u_xlat2.z), 1.0 + 2.0 * u_xlat2.z * (1.0 - u_xlat2.z),\n"
"            u_xlat2.z * u_xlat2.z) * 0.5;\n"
"        float3 wy = float3((1.0 - u_xlat2.w) * (1.0 - u_xlat2.w), 1.0 + 2.0 * u_xlat2.w * (1.0 - u_xlat2.w),\n"
"            u_xlat2.w * u_xlat2.w) * 0.5;\n"
"        for (int j = 0; j < 3; j++) {\n"
"            for (int i = 0; i < 3; i++) {\n"
"                u_xlat_TempArray1[j * 3 + i].x = wx[i] * wy[j];\n"
"                u_xlat_TempArray2[j * 3 + i].xy = u_xlat6.xy + float2(float(i - 1), float(j - 1)) *\n"
"                    FrameGlobals._MainLightShadowmapSize.xy;\n"
"            }\n"
"        }\n"
"        u_xlati2 = int(u_xlat2.z * 9.0);\n"
"        u_xlati2 = u_xlati2 > 8 ? 8 : u_xlati2;\n"
"        shadow = 0.0;\n"
"        for (int k = 0; k < 9; k++) {\n"
"            int u_xlati3 = u_xlati2 + k;\n"
"            u_xlati3 = u_xlati3 >= 9 ? u_xlati3 - 9 : u_xlati3;\n"
"            shadow += u_xlat_TempArray1[u_xlati3].x * _MainLightShadowmapTexture.sample_compare(_mtl_xl_shadow_sampler,\n"
"                u_xlat_TempArray2[u_xlati3].xy, u_xlat6.z, level(0.0));\n"
"        }\n"
"        shadow = mix(1.0, shadow, FrameGlobals._MainLightShadowParams.x);\n"
"    }\n"
"\n"
"    float3 V = normalize(FrameGlobals._WorldSpaceCameraPos.xyz - wpos);\n"
"    float3 L = FrameGlobals._MainLightPosition.xyz;\n"
"    float3 H = normalize(L + V);\n"
"    u_xlat2.x = saturate(dot(u_xlat3.xyz, L));\n"
"    u_xlat2.y = pow(saturate(dot(u_xlat3.xyz, H)), exp2(u_xlat7.y * 9.0 + 1.0)) * u_xlat7.x;\n"
"    float3 albedo = float3(u_xlat16_0.xyz) * UnityPerDraw._BaseColor.xyz * u_xlat4.z;\n"
"    float3 ambient = mix(FrameGlobals._AmbientGround.xyz, FrameGlobals._AmbientSky.xyz, u_xlat3.y * 0.5 + 0.5);\n"
"    float3 colour = albedo * (ambient + FrameGlobals._MainLightColor.xyz * (u_xlat2.x * shadow)) +\n"
"        FrameGlobals._MainLightColor.xyz * (u_xlat2.y * shadow);\n"
"\n"
"    /* the lamps: each one's terms into the array by component, then read back from where the pixel says */\n"
"    for (int i = 0; i < 8; i++) {\n"
"        float3 lv = FrameGlobals._AdditionalLightsPosition[i].xyz - wpos;\n"
"        float d2 = max(dot(lv, lv), 1e-4);\n"
"        float3 l = lv * rsqrt(d2);\n"
"        float att = saturate(1.0 - d2 * FrameGlobals._AdditionalLightsPosition[i].w);\n"
"        att = att * att / (1.0 + d2 * 0.04);\n"
"        u_xlat_TempArray0[i].x = att * saturate(dot(u_xlat3.xyz, l));\n"
"        u_xlat_TempArray0[i].y = att * pow(saturate(dot(u_xlat3.xyz, normalize(l + V))), 24.0) * u_xlat7.x;\n"
"        u_xlat_TempArray0[i].z = float(i);\n"
"        u_xlat_TempArray0[i].w = d2;\n"
"    }\n"
"    u_xlati2 = int(u_xlat5.z * 8.0) & 7;\n"
"    int count = int(FrameGlobals._AdditionalLightsCount.x);\n"
"    for (int i = 0; i < count; i++) {\n"
"        u_xlat1 = u_xlat_TempArray0[(u_xlati2 + i) & 7];\n"
"        int ci = int(u_xlat1.z);\n"
"        colour += FrameGlobals._AdditionalLightsColor[ci].xyz * (albedo * u_xlat1.x + float3(u_xlat1.y));\n"
"    }\n"
"\n"
"    /* the windows: glass reflecting the sky (by fresnel), lit ones warm or cool */\n"
"    half4 env = _GlossyEnvironmentCubeMap.sample(sampler_LinearClamp, reflect(-V, u_xlat3.xyz),\n"
"        level(1.0 + 3.0 * (1.0 - u_xlat7.y)));\n"
"    float fres = pow(1.0 - saturate(dot(u_xlat3.xyz, V)), 5.0) * 0.85 + 0.15;\n"
"    float3 glass = float3(env.xyz) * fres + float3(0.015, 0.02, 0.03);\n"
"    float3 warm = mix(float3(1.0, 0.82, 0.55), float3(0.75, 0.85, 1.0), step(u_xlat7.z, u_xlat5.z));\n"
"    glass += warm * (u_xlat5.w * UnityPerDraw._MaterialParams.y * (0.6 + 0.8 * u_xlat5.z));\n"
"    colour = mix(colour, glass, u_xlat8);\n"
"    colour = scene_fog(FrameGlobals, colour, wpos);\n"
"    u_xlat16_2 = half4(half3(colour), half(1.0));\n"
"    output.SV_Target0 = u_xlat16_2;\n"
"    return output;\n"
"}\n"
"\n"
"/* the ground, the track (ballast, sleepers, rails by vertex colour) and the poles: _MaterialParams.x says which */\n"
"fragment Mtl_FragmentOut fs_terrain(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    sampler sampler_BaseMap [[ sampler (0) ]],\n"
"    sampler sampler_LinearRepeat [[ sampler (2) ]],\n"
"    texture2d<half, access::sample > _BaseMap [[ texture(0) ]] ,\n"
"    texture2d<half, access::sample > _RockMap [[ texture(1) ]] ,\n"
"    texture2d<float, access::sample > _NoiseTex [[ texture(2) ]] ,\n"
"    depth2d<float, access::sample > _MainLightShadowmapTexture [[ texture(4) ]] ,\n"
"    Mtl_VertexOut input [[ stage_in ]])\n"
"{\n"
"    Mtl_FragmentOut output;\n"
"    float3 wpos = input.TEXCOORD0;\n"
"    float3 N = normalize(input.TEXCOORD1);\n"
"    float3 V = normalize(FrameGlobals._WorldSpaceCameraPos.xyz - wpos);\n"
"    float3 L = FrameGlobals._MainLightPosition.xyz;\n"
"    int style = int(UnityPerDraw._MaterialParams.x);\n"
"    float macro = _NoiseTex.sample(sampler_LinearRepeat, wpos.xz * 0.0047).x;\n"
"    float3 albedo;\n"
"    float specular = 0.04;\n"
"    float smoothness = 0.2;\n"
"    if (style == 0) {\n"
"        /* grass on the flat, rock on the slopes, two scales of each; paved in the city */\n"
"        float3 g = float3(_BaseMap.sample(sampler_BaseMap, wpos.xz * 0.21).xyz) * 0.6 +\n"
"            float3(_BaseMap.sample(sampler_BaseMap, wpos.xz * 0.037).xyz) * 0.4;\n"
"        float3 r = float3(_RockMap.sample(sampler_BaseMap, wpos.xz * 0.13 + wpos.yy * 0.05).xyz) * 0.5 +\n"
"            float3(_RockMap.sample(sampler_BaseMap, float2(wpos.x + wpos.z, wpos.y) * 0.09).xyz) * 0.5;\n"
"        float slope = saturate((1.0 - N.y) * 4.0 + (macro - 0.5) * 0.8);\n"
"        albedo = mix(g, r, slope) * (0.75 + 0.5 * macro);\n"
"        float paved = 1.0 - smoothstep(0.1, 0.6, abs(wpos.y + 0.05));\n"
"        albedo = mix(albedo, float3(0.30, 0.29, 0.28) * (0.8 + 0.4 * macro), paved * 0.85);\n"
"    } else if (style == 1) {\n"
"        float part = float(input.COLOR0.x);\n"
"        float n = _NoiseTex.sample(sampler_LinearRepeat, wpos.xz * 1.7).x;\n"
"        float3 ballast = float3(0.38, 0.35, 0.32) * (0.6 + 0.8 * n);\n"
"        float3 sleeper = float3(0.22, 0.18, 0.15) * (0.8 + 0.4 * n);\n"
"        float3 rail = float3(0.55, 0.55, 0.58);\n"
"        albedo = part < 0.25 ? ballast : (part < 0.75 ? sleeper : rail);\n"
"        specular = part > 0.75 ? 0.9 : 0.04;\n"
"        smoothness = part > 0.75 ? 0.8 : 0.2;\n"
"    } else {\n"
"        albedo = UnityPerDraw._BaseColor.xyz * (0.85 + 0.3 * macro);\n"
"        specular = 0.3;\n"
"        smoothness = 0.5;\n"
"    }\n"
"    float shadow = scene_shadow4(FrameGlobals, _MainLightShadowmapTexture, wpos, N);\n"
"    float ndl = saturate(dot(N, L));\n"
"    float3 H = normalize(L + V);\n"
"    float spec = pow(saturate(dot(N, H)), exp2(smoothness * 10.0 + 1.0)) * specular;\n"
"    float3 ambient = mix(FrameGlobals._AmbientGround.xyz, FrameGlobals._AmbientSky.xyz, N.y * 0.5 + 0.5);\n"
"    float3 colour = albedo * (ambient + FrameGlobals._MainLightColor.xyz * (ndl * shadow)) +\n"
"        FrameGlobals._MainLightColor.xyz * (spec * shadow);\n"
"    /* the lamps: as many as the constant buffer says, read from it at the loop's index */\n"
"    int count = int(FrameGlobals._AdditionalLightsCount.x);\n"
"    for (int i = 0; i < count; i++) {\n"
"        float3 lv = FrameGlobals._AdditionalLightsPosition[i].xyz - wpos;\n"
"        float d2 = max(dot(lv, lv), 1e-4);\n"
"        float att = saturate(1.0 - d2 * FrameGlobals._AdditionalLightsPosition[i].w);\n"
"        att = att * att / (1.0 + d2 * 0.04);\n"
"        colour += albedo * FrameGlobals._AdditionalLightsColor[i].xyz * (att * saturate(dot(N, lv * rsqrt(d2))));\n"
"    }\n"
"    colour = scene_fog(FrameGlobals, colour, wpos);\n"
"    output.SV_Target0 = half4(half3(colour), half(1.0));\n"
"    return output;\n"
"}\n"
"\n"
"/* the trees: alpha-tested (discard), both sides lit, the sun through them from behind */\n"
"fragment Mtl_FragmentOut fs_foliage(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    sampler sampler_BaseMap [[ sampler (0) ]],\n"
"    texture2d<half, access::sample > _BaseMap [[ texture(0) ]] ,\n"
"    depth2d<float, access::sample > _MainLightShadowmapTexture [[ texture(4) ]] ,\n"
"    Mtl_VertexOut input [[ stage_in ]],\n"
"    bool mtl_FrontFace [[ front_facing ]])\n"
"{\n"
"    Mtl_FragmentOut output;\n"
"    half4 u_xlat16_0 = _BaseMap.sample(sampler_BaseMap, input.TEXCOORD2.xy);\n"
"    if (u_xlat16_0.w < half(0.5)) {\n"
"        discard_fragment();\n"
"    }\n"
"    float3 wpos = input.TEXCOORD0;\n"
"    float3 N = normalize(input.TEXCOORD1);\n"
"    N = mtl_FrontFace ? N : float3(-N.x, N.y, -N.z);\n"
"    float3 L = FrameGlobals._MainLightPosition.xyz;\n"
"    float3 V = normalize(FrameGlobals._WorldSpaceCameraPos.xyz - wpos);\n"
"    float shadow = scene_shadow4(FrameGlobals, _MainLightShadowmapTexture, wpos, N);\n"
"    float ndl = saturate(dot(N, L)) * 0.7 + 0.3;\n"
"    float trans = pow(saturate(dot(-V, L)), 4.0) * 0.6;\n"
"    float3 albedo = float3(u_xlat16_0.xyz) * UnityPerDraw._BaseColor.xyz * (0.8 + 0.4 * input.TEXCOORD3.y);\n"
"    float3 ambient = mix(FrameGlobals._AmbientGround.xyz, FrameGlobals._AmbientSky.xyz, 0.6);\n"
"    float3 colour = albedo * (ambient + FrameGlobals._MainLightColor.xyz * ((ndl + trans) * shadow));\n"
"    colour = scene_fog(FrameGlobals, colour, wpos);\n"
"    output.SV_Target0 = half4(half3(colour), half(1.0));\n"
"    return output;\n"
"}\n"
"\n"
"vertex Mtl_VertexOut vs_train(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    Mtl_VertexIn input [[ stage_in ]])\n"
"{\n"
"    Mtl_VertexOut output;\n"
"    float3 n;\n"
"    float3 w = scene_train_world(FrameGlobals, UnityPerDraw, input, n);\n"
"    output.mtl_Position = scene_mul(FrameGlobals.hlslcc_mtx4x4unity_MatrixVP, w);\n"
"    output.TEXCOORD0 = w;\n"
"    output.TEXCOORD1 = n;\n"
"    output.TEXCOORD2 = float4(input.TEXCOORD0, 0.0, 0.0);\n"
"    output.COLOR0 = input.COLOR0;\n"
"    output.TEXCOORD3 = float4(float(UnityPerDraw._DrawInfo.y), 0.0, 0.0, 0.0);\n"
"    return output;\n"
"}\n"
"\n"
"/*\n"
" * The train, toon-shaded the way a mobile game does it: a ramp through a 4x4 PCF shadow (16 compares, in an order the\n"
" * pixel decides, from an immediate constant buffer), the livery by gradient, four octaves of hatching by gradient,\n"
" * dirt, specular and rim as steps smoothed by fwidth, windows with lit interiors -- 25 samples.\n"
" */\n"
"fragment Mtl_FragmentOut fs_toon(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    sampler sampler_BaseMap [[ sampler (0) ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    sampler sampler_LinearRepeat [[ sampler (2) ]],\n"
"    texture2d<half, access::sample > _BaseMap [[ texture(0) ]] ,\n"
"    texture2d<half, access::sample > _RampMap [[ texture(1) ]] ,\n"
"    texture2d<float, access::sample > _NoiseTex [[ texture(2) ]] ,\n"
"    texturecube<half, access::sample > _GlossyEnvironmentCubeMap [[ texture(3) ]] ,\n"
"    depth2d<float, access::sample > _MainLightShadowmapTexture [[ texture(4) ]] ,\n"
"    Mtl_VertexOut input [[ stage_in ]])\n"
"{\n"
"    constexpr sampler _mtl_xl_shadow_sampler(address::clamp_to_edge, filter::linear, compare_func::greater_equal);\n"
"    Mtl_FragmentOut output;\n"
"    float4 ImmCB_1[8];\n"
"    float4 u_xlat0;\n"
"    half4 u_xlat16_0;\n"
"    half4 u_xlat16_1;\n"
"    int u_xlati0;\n"
"    float u_xlat5;\n"
"    float u_xlat6;\n"
"    ImmCB_1[0] = float4(-1.5, -1.5, -0.5, -1.5);\n"
"    ImmCB_1[1] = float4(0.5, -1.5, 1.5, -1.5);\n"
"    ImmCB_1[2] = float4(-1.5, -0.5, -0.5, -0.5);\n"
"    ImmCB_1[3] = float4(0.5, -0.5, 1.5, -0.5);\n"
"    ImmCB_1[4] = float4(-1.5, 0.5, -0.5, 0.5);\n"
"    ImmCB_1[5] = float4(0.5, 0.5, 1.5, 0.5);\n"
"    ImmCB_1[6] = float4(-1.5, 1.5, -0.5, 1.5);\n"
"    ImmCB_1[7] = float4(0.5, 1.5, 1.5, 1.5);\n"
"    float3 wpos = input.TEXCOORD0;\n"
"    float3 N = normalize(input.TEXCOORD1);\n"
"    float3 V = normalize(FrameGlobals._WorldSpaceCameraPos.xyz - wpos);\n"
"    float3 L = FrameGlobals._MainLightPosition.xyz;\n"
"    float shadow = 1.0;\n"
"    int c = scene_cascade(FrameGlobals, wpos);\n"
"    if (c < 2) {\n"
"        float3 sc = scene_shadow_coord(FrameGlobals, wpos + N * (0.04 + 0.08 * float(c)), c);\n"
"        u_xlati0 = int(scene_hash(uint(input.mtl_Position.x) * 1973u + uint(input.mtl_Position.y) * 9277u) & 7u);\n"
"        shadow = 0.0;\n"
"        for (int k = 0; k < 8; k++) {\n"
"            u_xlat0 = ImmCB_1[(u_xlati0 + k) & 7] * FrameGlobals._MainLightShadowmapSize.xyxy;\n"
"            shadow += _MainLightShadowmapTexture.sample_compare(_mtl_xl_shadow_sampler, sc.xy + u_xlat0.xy, sc.z,\n"
"                level(0.0));\n"
"            shadow += _MainLightShadowmapTexture.sample_compare(_mtl_xl_shadow_sampler, sc.xy + u_xlat0.zw, sc.z,\n"
"                level(0.0));\n"
"        }\n"
"        shadow = mix(1.0, shadow * 0.0625, FrameGlobals._MainLightShadowParams.x);\n"
"    }\n"
"    u_xlat5 = dot(N, L) * 0.5 + 0.5;\n"
"    u_xlat16_0 = _RampMap.sample(sampler_LinearClamp, float2(u_xlat5 * shadow, float(input.COLOR0.y) * 0.5 + 0.25));\n"
"    float2 uv = input.TEXCOORD2.xy;\n"
"    u_xlat16_1 = _BaseMap.sample(sampler_BaseMap, uv, gradient2d(dfdx(uv), dfdy(uv)));\n"
"    float3 base = float3(u_xlat16_1.xyz) * UnityPerDraw._BaseColor.xyz * mix(1.0, 0.18, float(input.COLOR0.x));\n"
"    float2 hp = uv * float2(40.0, 8.0);\n"
"    float2 hx = dfdx(hp);\n"
"    float2 hy = dfdy(hp);\n"
"    float hatch = _NoiseTex.sample(sampler_LinearRepeat, hp, gradient2d(hx, hy)).x;\n"
"    hatch += _NoiseTex.sample(sampler_LinearRepeat, hp * 2.03 + 0.37, gradient2d(hx * 2.03, hy * 2.03)).x * 0.5;\n"
"    hatch += _NoiseTex.sample(sampler_LinearRepeat, hp * 4.01 + 0.71, gradient2d(hx * 4.01, hy * 4.01)).x * 0.25;\n"
"    hatch += _NoiseTex.sample(sampler_LinearRepeat, hp * 7.97 + 0.13, gradient2d(hx * 7.97, hy * 7.97)).x * 0.125;\n"
"    hatch = mix(1.0, smoothstep(0.55, 1.2, hatch), (1.0 - u_xlat5 * shadow) * 0.35);\n"
"    float dirt = _NoiseTex.sample(sampler_LinearRepeat, uv * float2(3.0, 1.0), bias(1.0)).x * 0.5 +\n"
"        _NoiseTex.sample(sampler_LinearRepeat, wpos.xz * 0.2, bias(1.0)).x * 0.5;\n"
"    base = base * mix(1.0, dirt * 0.5 + 0.6, saturate(1.0 - uv.y * 3.0));\n"
"    float3 H = normalize(L + V);\n"
"    u_xlat6 = dot(N, H);\n"
"    float fw = fwidth(u_xlat6);\n"
"    float spec = smoothstep(0.94 - fw, 0.94 + fw, u_xlat6) * shadow;\n"
"    float rimv = 1.0 - saturate(dot(N, V));\n"
"    float fr = fwidth(rimv);\n"
"    float rim = smoothstep(0.62 - fr, 0.62 + fr, rimv) * (u_xlat5 * 0.6 + 0.4);\n"
"    float2 wg = float2(uv.x * 9.0, (uv.y - 0.46) * 3.4);\n"
"    float2 wf = fract(wg);\n"
"    float2 ww = fwidth(wg);\n"
"    float2 wm = smoothstep(float2(0.1) - ww, float2(0.1) + ww, wf) * (float2(1.0) - smoothstep(float2(0.9) - ww,\n"
"        float2(0.9) + ww, wf));\n"
"    float win = wm.x * wm.y * step(0.0, wg.y) * step(wg.y, 1.0) * (1.0 - float(input.COLOR0.x)) * step(0.5, abs(N.x));\n"
"    uint wid = uint(int(floor(wg.x)) + 64) + uint(UnityPerDraw._DrawInfo.y) * 131u;\n"
"    float lit = scene_rand(wid * 7919u) < 0.6 ? 1.0 : 0.0;\n"
"    half4 env = _GlossyEnvironmentCubeMap.sample(sampler_LinearClamp, reflect(-V, N), level(2.0));\n"
"    float3 colour = base * float3(u_xlat16_0.xyz) * hatch * FrameGlobals._MainLightColor.xyz * 0.55 +\n"
"        base * mix(FrameGlobals._AmbientGround.xyz, FrameGlobals._AmbientSky.xyz, N.y * 0.5 + 0.5) +\n"
"        FrameGlobals._MainLightColor.xyz * (spec * 0.6) + FrameGlobals._AmbientSky.xyz * (rim * 0.8) +\n"
"        float3(env.xyz) * 0.08;\n"
"    float3 glass = float3(env.xyz) * 0.25 + float3(2.4, 2.0, 1.4) * (lit * UnityPerDraw._MaterialParams.y);\n"
"    colour = mix(colour, glass, win);\n"
"    colour = scene_fog(FrameGlobals, colour, wpos);\n"
"    output.SV_Target0 = half4(half3(colour), half(1.0));\n"
"    return output;\n"
"}\n"
"\n"
"/* the toon outline: the car again, pushed out along its normals, front faces culled, one dark colour */\n"
"fragment Mtl_FragmentOut fs_outline(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    Mtl_VertexOut input [[ stage_in ]])\n"
"{\n"
"    Mtl_FragmentOut output;\n"
"    float3 colour = UnityPerDraw._BaseColor.xyz * 0.12 + FrameGlobals._AmbientGround.xyz * 0.05;\n"
"    output.SV_Target0 = half4(half3(scene_fog(FrameGlobals, colour, input.TEXCOORD0)), half(1.0));\n"
"    return output;\n"
"}\n"
"\n"
"struct Mtl_SkyOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float3 TEXCOORD0;\n"
"};\n"
"\n"
"/* the sky: a triangle over the screen at the far plane (depth 0: reversed) */\n"
"vertex Mtl_SkyOut vs_sky(\n"
"    uint mtl_VertexID [[ vertex_id ]],\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]])\n"
"{\n"
"    Mtl_SkyOut output;\n"
"    float2 p = float2(float((mtl_VertexID << 1u) & 2u), float(mtl_VertexID & 2u)) * 2.0 - 1.0;\n"
"    output.mtl_Position = float4(p, 0.0, 1.0);\n"
"    float4 w = FrameGlobals.hlslcc_mtx4x4unity_MatrixInvVP[0] * p.x +\n"
"        FrameGlobals.hlslcc_mtx4x4unity_MatrixInvVP[1] * p.y +\n"
"        FrameGlobals.hlslcc_mtx4x4unity_MatrixInvVP[2] * 0.5 + FrameGlobals.hlslcc_mtx4x4unity_MatrixInvVP[3];\n"
"    output.TEXCOORD0 = w.xyz / w.w - FrameGlobals._WorldSpaceCameraPos.xyz;\n"
"    return output;\n"
"}\n"
"\n"
"fragment Mtl_FragmentOut fs_sky(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    sampler sampler_LinearRepeat [[ sampler (2) ]],\n"
"    texture2d<float, access::sample > _NoiseTex [[ texture(2) ]] ,\n"
"    Mtl_SkyOut input [[ stage_in ]])\n"
"{\n"
"    Mtl_FragmentOut output;\n"
"    float3 d = normalize(input.TEXCOORD0);\n"
"    float3 L = FrameGlobals._MainLightPosition.xyz;\n"
"    float h = d.y;\n"
"    float3 zenith = float3(0.10, 0.20, 0.48);\n"
"    float3 horizon = float3(1.05, 0.62, 0.36);\n"
"    float3 colour = mix(horizon, zenith, pow(saturate(h), 0.45));\n"
"    colour = h < 0.0 ? mix(horizon, FrameGlobals._FogColor.xyz, saturate(-h * 6.0)) : colour;\n"
"    float sd = dot(d, L);\n"
"    colour += FrameGlobals._MainLightColor.xyz * (smoothstep(FrameGlobals._SunParams.x,\n"
"        FrameGlobals._SunParams.x + 0.0004,\n"
"        sd) * 18.0 + pow(saturate(sd), 64.0) * 0.6 + pow(saturate(sd), 6.0) * 0.25);\n"
"    /* clouds on a plane above: four octaves of the noise, drifting with the time (sampled everywhere, kept above\n"
"       the horizon: no implicit derivatives in a branch) */\n"
"    float2 cp = d.xz / (max(h, 0.01) + 0.12) * FrameGlobals._SunParams.z +\n"
"        float2(FrameGlobals._TimeParameters.x * 0.004, 0.0);\n"
"    float n = _NoiseTex.sample(sampler_LinearRepeat, cp).x * 0.5;\n"
"    n += _NoiseTex.sample(sampler_LinearRepeat, cp * 2.1 + 0.3).x * 0.25;\n"
"    n += _NoiseTex.sample(sampler_LinearRepeat, cp * 4.3 + 0.7).x * 0.125;\n"
"    n += _NoiseTex.sample(sampler_LinearRepeat, cp * 8.7 + 0.1).x * 0.0625;\n"
"    float cover = smoothstep(FrameGlobals._SunParams.y, FrameGlobals._SunParams.y + 0.25, n) * saturate(h * 8.0);\n"
"    float3 cloud = mix(float3(0.35, 0.30, 0.38), FrameGlobals._MainLightColor.xyz * 0.55,\n"
"        pow(saturate(sd * 0.5 + 0.5), 3.0));\n"
"    colour = mix(colour, cloud, cover * 0.85);\n"
"    output.SV_Target0 = half4(half3(colour), half(1.0));\n"
"    return output;\n"
"}\n"
"\n"
"/* ---- the transparent pass: the 4x targets loaded, blended draws, then resolved ---- */\n"
"\n"
"struct Mtl_ParticleOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float2 TEXCOORD0;\n"
"    half4 COLOR0;\n"
"    float3 TEXCOORD1;\n"
"};\n"
"\n"
"vertex Mtl_ParticleOut vs_particle(\n"
"    uint mtl_VertexID [[ vertex_id ]],\n"
"    uint mtl_InstanceID [[ instance_id ]],\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    const device Particle_Type* particles [[ buffer(3) ]])\n"
"{\n"
"    Mtl_ParticleOut output;\n"
"    Particle_Type p = particles[int(mtl_InstanceID) + UnityPerDraw._DrawInfo.x];\n"
"    uint c = mtl_VertexID % 6u;\n"
"    float2 k = float2((c == 1u || c == 2u || c == 4u) ? 1.0 : -1.0, (c == 2u || c == 4u || c == 5u) ? 1.0 : -1.0);\n"
"    float3 right = float3(FrameGlobals.hlslcc_mtx4x4unity_MatrixV[0].x, FrameGlobals.hlslcc_mtx4x4unity_MatrixV[1].x,\n"
"        FrameGlobals.hlslcc_mtx4x4unity_MatrixV[2].x);\n"
"    float3 up = float3(FrameGlobals.hlslcc_mtx4x4unity_MatrixV[0].y, FrameGlobals.hlslcc_mtx4x4unity_MatrixV[1].y,\n"
"        FrameGlobals.hlslcc_mtx4x4unity_MatrixV[2].y);\n"
"    float3 w = p.position_size.xyz + (right * k.x + up * k.y) * p.position_size.w;\n"
"    output.mtl_Position = scene_mul(FrameGlobals.hlslcc_mtx4x4unity_MatrixVP, w);\n"
"    output.TEXCOORD0 = k;\n"
"    output.COLOR0 = half4(p.colour);\n"
"    output.TEXCOORD1 = w;\n"
"    return output;\n"
"}\n"
"\n"
"/* dust: premultiplied alpha */\n"
"fragment half4 fs_smoke(\n"
"    Mtl_ParticleOut input [[ stage_in ]],\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    sampler sampler_LinearRepeat [[ sampler (2) ]],\n"
"    texture2d<float, access::sample > _NoiseTex [[ texture(2) ]])\n"
"{\n"
"    float r = length(input.TEXCOORD0);\n"
"    float n = _NoiseTex.sample(sampler_LinearRepeat, input.TEXCOORD0 * 0.23 + input.TEXCOORD1.xz * 0.05).x;\n"
"    float a = saturate(1.0 - r) * (0.6 + 0.8 * n) * float(input.COLOR0.w);\n"
"    float3 c = float3(input.COLOR0.xyz) * (FrameGlobals._AmbientSky.xyz + FrameGlobals._MainLightColor.xyz * 0.35);\n"
"    c = scene_fog(FrameGlobals, c, input.TEXCOORD1);\n"
"    return half4(half3(c * a), half(a));\n"
"}\n"
"\n"
"/* sparks: additive */\n"
"fragment half4 fs_spark(Mtl_ParticleOut input [[ stage_in ]])\n"
"{\n"
"    float r = length(input.TEXCOORD0);\n"
"    float a = saturate(1.0 - r);\n"
"    a = a * a;\n"
"    return input.COLOR0 * half(a);\n"
"}\n"
"\n"
"/* the cars' windows: glass, alpha-blended, reflecting the sky by fresnel */\n"
"fragment half4 fs_glass(\n"
"    Mtl_VertexOut input [[ stage_in ]],\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texturecube<half, access::sample > _GlossyEnvironmentCubeMap [[ texture(3) ]])\n"
"{\n"
"    float3 N = normalize(input.TEXCOORD1);\n"
"    float3 V = normalize(FrameGlobals._WorldSpaceCameraPos.xyz - input.TEXCOORD0);\n"
"    float f = pow(1.0 - saturate(abs(dot(N, V))), 4.0);\n"
"    half4 env = _GlossyEnvironmentCubeMap.sample(sampler_LinearClamp, reflect(-V, N), level(1.0));\n"
"    float3 c = float3(env.xyz) * (0.3 + 0.7 * f) + float3(0.03, 0.05, 0.06);\n"
"    float a = 0.28 + 0.6 * f;\n"
"    return half4(half3(scene_fog(FrameGlobals, c, input.TEXCOORD0)), half(a));\n"
"}\n"
"\n"
"struct Mtl_HaloOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float2 TEXCOORD0;\n"
"    half3 COLOR0;\n"
"};\n"
"\n"
"/* the lamps' glow: additive, not over the train (the stencil it wrote) */\n"
"vertex Mtl_HaloOut vs_halo(\n"
"    uint mtl_VertexID [[ vertex_id ]],\n"
"    uint mtl_InstanceID [[ instance_id ]],\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]])\n"
"{\n"
"    Mtl_HaloOut output;\n"
"    uint c = mtl_VertexID % 6u;\n"
"    float2 k = float2((c == 1u || c == 2u || c == 4u) ? 1.0 : -1.0, (c == 2u || c == 4u || c == 5u) ? 1.0 : -1.0);\n"
"    float3 centre = FrameGlobals._AdditionalLightsPosition[mtl_InstanceID].xyz;\n"
"    float3 toCam = normalize(FrameGlobals._WorldSpaceCameraPos.xyz - centre);\n"
"    float3 right = float3(FrameGlobals.hlslcc_mtx4x4unity_MatrixV[0].x, FrameGlobals.hlslcc_mtx4x4unity_MatrixV[1].x,\n"
"        FrameGlobals.hlslcc_mtx4x4unity_MatrixV[2].x);\n"
"    float3 up = float3(FrameGlobals.hlslcc_mtx4x4unity_MatrixV[0].y, FrameGlobals.hlslcc_mtx4x4unity_MatrixV[1].y,\n"
"        FrameGlobals.hlslcc_mtx4x4unity_MatrixV[2].y);\n"
"    float3 w = centre + toCam * 0.8 + (right * k.x + up * k.y) * 2.4;\n"
"    output.mtl_Position = scene_mul(FrameGlobals.hlslcc_mtx4x4unity_MatrixVP, w);\n"
"    output.TEXCOORD0 = k;\n"
"    output.COLOR0 = half3(FrameGlobals._AdditionalLightsColor[mtl_InstanceID].xyz);\n"
"    return output;\n"
"}\n"
"\n"
"fragment half4 fs_halo(Mtl_HaloOut input [[ stage_in ]])\n"
"{\n"
"    float r2 = dot(input.TEXCOORD0, input.TEXCOORD0);\n"
"    float a = exp(-r2 * 5.0) * saturate(1.0 - r2) * 0.22;\n"
"    return half4(input.COLOR0 * half(a), half(0.0));\n"
"}\n"
"\n"
"/* ---- post: bloom down and up, the uber pass (tonemap, 3D LUT, vignette), FXAA with the upscale, the UI ---- */\n"
"\n"
"struct Mtl_BlitOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float2 TEXCOORD0;\n"
"};\n"
"\n"
"vertex Mtl_BlitOut vs_blit(uint mtl_VertexID [[ vertex_id ]])\n"
"{\n"
"    Mtl_BlitOut output;\n"
"    float2 p = float2(float((mtl_VertexID << 1u) & 2u), float(mtl_VertexID & 2u));\n"
"    output.mtl_Position = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"    output.TEXCOORD0 = float2(p.x, 1.0 - p.y);\n"
"    return output;\n"
"}\n"
"\n"
"/* the bloom's first level, half the size: a 4-tap box, then the threshold with a soft knee (x threshold, y knee,\n"
"   z the largest value let through) */\n"
"fragment float4 fs_prefilter(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    float2 t = 1.0 / float2(float(_SourceTex.get_width()), float(_SourceTex.get_height()));\n"
"    float3 c = _SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0 + t * float2(-1.0, -1.0)).xyz;\n"
"    c += _SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0 + t * float2(1.0, -1.0)).xyz;\n"
"    c += _SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0 + t * float2(-1.0, 1.0)).xyz;\n"
"    c += _SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0 + t * float2(1.0, 1.0)).xyz;\n"
"    c = min(c * 0.25, float3(_Params.z));\n"
"    float br = max(c.x, max(c.y, c.z));\n"
"    float soft = clamp(br - _Params.x + _Params.y, 0.0, 2.0 * _Params.y);\n"
"    soft = soft * soft / (4.0 * _Params.y + 1e-4);\n"
"    float contrib = max(soft, br - _Params.x) / max(br, 1e-4);\n"
"    return float4(c * contrib, 1.0);\n"
"}\n"
"\n"
"/* a 9-tap binomial blur along _Params.xy (one texel of the target: down the chain, two of the source) */\n"
"fragment float4 fs_blur(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    float2 uv = input.TEXCOORD0;\n"
"    float2 d = _Params.xy;\n"
"    float3 c = _SourceTex.sample(sampler_LinearClamp, uv).xyz * 0.2734375;\n"
"    c += (_SourceTex.sample(sampler_LinearClamp, uv + d).xyz +\n"
"        _SourceTex.sample(sampler_LinearClamp, uv - d).xyz) * 0.21875;\n"
"    c += (_SourceTex.sample(sampler_LinearClamp, uv + d * 2.0).xyz +\n"
"        _SourceTex.sample(sampler_LinearClamp, uv - d * 2.0).xyz) * 0.109375;\n"
"    c += (_SourceTex.sample(sampler_LinearClamp, uv + d * 3.0).xyz +\n"
"        _SourceTex.sample(sampler_LinearClamp, uv - d * 3.0).xyz) * 0.03125;\n"
"    c += (_SourceTex.sample(sampler_LinearClamp, uv + d * 4.0).xyz +\n"
"        _SourceTex.sample(sampler_LinearClamp, uv - d * 4.0).xyz) * 0.00390625;\n"
"    return float4(c, 1.0);\n"
"}\n"
"\n"
"/* up the chain: this level's own blur and the one below it, a 4-tap tent of it, mixed by the scatter (_Params.x) */\n"
"fragment float4 fs_upsample(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    texture2d<float, access::sample > _SourceTexLowMip [[ texture(1) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    float2 uv = input.TEXCOORD0;\n"
"    float2 t = 0.5 / float2(float(_SourceTexLowMip.get_width()), float(_SourceTexLowMip.get_height()));\n"
"    float3 hi = _SourceTex.sample(sampler_LinearClamp, uv).xyz;\n"
"    float3 lo = _SourceTexLowMip.sample(sampler_LinearClamp, uv + float2(-t.x, -t.y)).xyz;\n"
"    lo += _SourceTexLowMip.sample(sampler_LinearClamp, uv + float2(t.x, -t.y)).xyz;\n"
"    lo += _SourceTexLowMip.sample(sampler_LinearClamp, uv + float2(-t.x, t.y)).xyz;\n"
"    lo += _SourceTexLowMip.sample(sampler_LinearClamp, uv + float2(t.x, t.y)).xyz;\n"
"    return float4(mix(hi, lo * 0.25, _Params.x), 1.0);\n"
"}\n"
"\n"
"/* the scene and its bloom, exposed (x), tonemapped (ACES, fitted), graded through the 32^3 LUT (w its size),\n"
"   vignetted (z); perceptual luma in alpha for FXAA */\n"
"fragment float4 fs_uber(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    texture2d<float, access::sample > _Bloom_Texture [[ texture(1) ]] ,\n"
"    texture3d<float, access::sample > _InternalLut [[ texture(2) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]],\n"
"    constant float4& _Bloom_Tint [[ buffer(1) ]],\n"
"    constant float4& _Switches [[ buffer(2) ]])\n"
"{\n"
"    float2 uv = input.TEXCOORD0;\n"
"    float3 c = _SourceTex.sample(sampler_LinearClamp, uv).xyz * _Params.x;\n"
"    c += _Bloom_Texture.sample(sampler_LinearClamp, uv).xyz * (_Params.y * _Params.x) * _Bloom_Tint.xyz;\n"
"    /* (build 39) _Switches: x the LUT, y the tonemap (1 on, 0 off: ?lut=off, ?tonemap=off) */\n"
"    c = _Switches.y > 0.5 ? saturate((c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14)) : saturate(c);\n"
"    float n = _Params.w;\n"
"    if (_Switches.x > 0.5) {\n"
"        c = _InternalLut.sample(sampler_LinearClamp, c * ((n - 1.0) / n) + 0.5 / n, level(0.0)).xyz;\n"
"    }\n"
"    float2 v = uv - 0.5;\n"
"    c = c * saturate(1.0 - _Params.z * dot(v, v) * 2.0);\n"
"    float luma = dot(sqrt(max(c, float3(0.0))), float3(0.299, 0.587, 0.114));\n"
"    return float4(c, luma);\n"
"}\n"
"\n"
"/* FXAA (the console kind: four corners, then two or four taps along the edge) at the source's texels (x, y: one over\n"
"   its size; z the span, w the reduce) -- the upscale to the screen is the same sampling */\n"
"fragment float4 fs_final(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    float2 uv = input.TEXCOORD0;\n"
"    float2 rcp = _Params.xy;\n"
"    float lNW = _SourceTex.sample(sampler_LinearClamp, uv + float2(-0.5, -0.5) * rcp).w;\n"
"    float lNE = _SourceTex.sample(sampler_LinearClamp, uv + float2(0.5, -0.5) * rcp).w;\n"
"    float lSW = _SourceTex.sample(sampler_LinearClamp, uv + float2(-0.5, 0.5) * rcp).w;\n"
"    float lSE = _SourceTex.sample(sampler_LinearClamp, uv + float2(0.5, 0.5) * rcp).w;\n"
"    float4 M = _SourceTex.sample(sampler_LinearClamp, uv);\n"
"    float lMin = min(M.w, min(min(lNW, lNE), min(lSW, lSE)));\n"
"    float lMax = max(M.w, max(max(lNW, lNE), max(lSW, lSE)));\n"
"    float2 dir = float2(-((lNW + lNE) - (lSW + lSE)), (lNW + lSW) - (lNE + lSE));\n"
"    float reduce = max((lNW + lNE + lSW + lSE) * (0.25 * _Params.w), 1.0 / 128.0);\n"
"    float rcpMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + reduce);\n"
"    dir = clamp(dir * rcpMin, float2(-_Params.z), float2(_Params.z)) * rcp;\n"
"    float3 a = (_SourceTex.sample(sampler_LinearClamp, uv + dir * (1.0 / 3.0 - 0.5)).xyz +\n"
"        _SourceTex.sample(sampler_LinearClamp, uv + dir * (2.0 / 3.0 - 0.5)).xyz) * 0.5;\n"
"    float3 b = a * 0.5 + (_SourceTex.sample(sampler_LinearClamp, uv - dir * 0.5).xyz +\n"
"        _SourceTex.sample(sampler_LinearClamp, uv + dir * 0.5).xyz) * 0.25;\n"
"    float lB = dot(sqrt(max(b, float3(0.0))), float3(0.299, 0.587, 0.114));\n"
"    float3 c = (lB < lMin || lB > lMax) ? a : b;\n"
"    c = (lMax - lMin) < max(1.0 / 24.0, lMax * 0.125) ? float3(M.xyz) : c;\n"
"    return float4(c, 1.0);\n"
"}\n"
"\n"
"struct UIQuad_Type {\n"
"    float4 rect;\n"
"    float4 uv;\n"
"    float4 colour;\n"
"    float4 params;\n"
"};\n"
"\n"
"struct Mtl_UIOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float2 TEXCOORD0;\n"
"    float2 TEXCOORD1;\n"
"    float4 COLOR0;\n"
"    float4 TEXCOORD2 [[ flat ]];\n"
"    float2 TEXCOORD3 [[ flat ]];\n"
"};\n"
"\n"
"/* the UI: quads in the drawable's pixels (rect x y w h) */\n"
"vertex Mtl_UIOut vs_ui(\n"
"    uint mtl_VertexID [[ vertex_id ]],\n"
"    uint mtl_InstanceID [[ instance_id ]],\n"
"    const device UIQuad_Type* quads [[ buffer(0) ]],\n"
"    constant float4& _Screen [[ buffer(1) ]])\n"
"{\n"
"    Mtl_UIOut output;\n"
"    UIQuad_Type q = quads[mtl_InstanceID];\n"
"    uint c = mtl_VertexID % 6u;\n"
"    float2 k = float2((c == 1u || c == 2u || c == 4u) ? 1.0 : 0.0, (c == 2u || c == 4u || c == 5u) ? 1.0 : 0.0);\n"
"    float2 px = q.rect.xy + k * q.rect.zw;\n"
"    output.mtl_Position = float4(px.x * _Screen.z * 2.0 - 1.0, 1.0 - px.y * _Screen.w * 2.0, 0.0, 1.0);\n"
"    output.TEXCOORD0 = mix(q.uv.xy, q.uv.zw, k);\n"
"    output.TEXCOORD1 = k;\n"
"    output.COLOR0 = q.colour;\n"
"    output.TEXCOORD2 = q.params;\n"
"    output.TEXCOORD3 = q.rect.zw;\n"
"    return output;\n"
"}\n"
"\n"
"/* params.x: 0 a rounded panel (z its radius), 1 a glyph of the font, 2 a bar filled to y, 3 a ring filled to y */\n"
"fragment float4 fs_ui(\n"
"    Mtl_UIOut input [[ stage_in ]],\n"
"    sampler sampler_Point [[ sampler (0) ]],\n"
"    texture2d<float, access::sample > _FontTex [[ texture(0) ]])\n"
"{\n"
"    int mode = int(input.TEXCOORD2.x);\n"
"    float a;\n"
"    if (mode == 0) {\n"
"        float2 p = (input.TEXCOORD1 - 0.5) * input.TEXCOORD3;\n"
"        float2 q = abs(p) - (input.TEXCOORD3 * 0.5 - input.TEXCOORD2.z);\n"
"        float d = length(max(q, float2(0.0))) - input.TEXCOORD2.z;\n"
"        a = saturate(0.5 - d);\n"
"    } else if (mode == 1) {\n"
"        a = _FontTex.sample(sampler_Point, input.TEXCOORD0, level(0.0)).x;\n"
"    } else if (mode == 2) {\n"
"        a = input.TEXCOORD1.x < input.TEXCOORD2.y ? 1.0 : 0.25;\n"
"    } else {\n"
"        float2 p = input.TEXCOORD1 * 2.0 - 1.0;\n"
"        float r = length(p);\n"
"        float ang = atan2(p.x, -p.y) * (1.0 / 6.2831853) + 0.5;\n"
"        float ring = saturate((0.12 - abs(r - 0.8)) * input.TEXCOORD3.x * 0.5);\n"
"        a = ring * (ang < input.TEXCOORD2.y ? 1.0 : 0.3);\n"
"    }\n"
"    return float4(input.COLOR0.xyz, input.COLOR0.w * a);\n"
"}\n"
"\n"
"/* ---- (build 38) what tells an application's bug from a driver's: known answers and views of the buffers ---- */\n"
"\n"
"/* a known-answer patch: rect (x0 y0 x1 y1, NDC) at depth.x, of one colour; info.x the instance its transform is in */\n"
"struct Probe_Type {\n"
"    float4 rect;\n"
"    float4 colour;\n"
"    float4 depth;\n"
"    int4 info;\n"
"};\n"
"\n"
"struct Mtl_ProbeOut {\n"
"    float4 mtl_Position [[ position ]];\n"
"    half4 COLOR0 [[ flat ]];\n"
"};\n"
"\n"
"/* from the vertex number alone (no vertex descriptor, no buffers of the scene's) */\n"
"vertex Mtl_ProbeOut vs_probe(\n"
"    uint mtl_VertexID [[ vertex_id ]],\n"
"    constant Probe_Type& probe [[ buffer(1) ]])\n"
"{\n"
"    Mtl_ProbeOut output;\n"
"    float2 k = float2(float(mtl_VertexID & 1u), float((mtl_VertexID >> 1u) & 1u));\n"
"    output.mtl_Position = float4(mix(probe.rect.xy, probe.rect.zw, k), probe.depth.x, 1.0);\n"
"    output.COLOR0 = half4(probe.colour);\n"
"    return output;\n"
"}\n"
"\n"
"/* through the scene's vertex descriptor (buffer 6, an indexed draw): the corners and their colour (white) are the\n"
"   mesh's own, in NDC */\n"
"vertex Mtl_ProbeOut vs_probe_vd(\n"
"    constant Probe_Type& probe [[ buffer(1) ]],\n"
"    Mtl_VertexIn input [[ stage_in ]])\n"
"{\n"
"    Mtl_ProbeOut output;\n"
"    output.mtl_Position = float4(input.POSITION0, 1.0);\n"
"    output.COLOR0 = half4(probe.colour * float4(input.COLOR0));\n"
"    return output;\n"
"}\n"
"\n"
"/* through the scene's instance buffer (as vs_world reads it): a unit quad placed in NDC by the instance's rows */\n"
"vertex Mtl_ProbeOut vs_probe_inst(\n"
"    constant Probe_Type& probe [[ buffer(1) ]],\n"
"    constant UnityInstancing_PerDraw0_Type& UnityInstancing_PerDraw0 [[ buffer(2) ]],\n"
"    uint mtl_InstanceID [[ instance_id ]],\n"
"    Mtl_VertexIn input [[ stage_in ]])\n"
"{\n"
"    Mtl_ProbeOut output;\n"
"    int i = int(mtl_InstanceID) + probe.info.x;\n"
"    float4 p = float4(input.POSITION0, 1.0);\n"
"    constant float4 *R = UnityInstancing_PerDraw0.unity_Builtins0Array[i].unity_ObjectToWorldRows;\n"
"    output.mtl_Position = float4(dot(R[0], p), dot(R[1], p), dot(R[2], p), 1.0);\n"
"    output.COLOR0 = half4(probe.colour);\n"
"    return output;\n"
"}\n"
"\n"
"fragment half4 fs_probe(Mtl_ProbeOut input [[ stage_in ]])\n"
"{\n"
"    return input.COLOR0;\n"
"}\n"
"\n"
"/* the debug views of the opaque pass (_View.x): 1 depth (red: the window depth x 100, reversed so near is bright;\n"
"   green: rings every 25 m from the camera), 2 the world normal, 3 albedo-like flat colours (the draw's tint by the\n"
"   vertex colour, a checker of the uv), 4 the same with no depth test (what is rasterised at all) */\n"
"fragment Mtl_FragmentOut fs_debug(\n"
"    constant FrameGlobals_Type& FrameGlobals [[ buffer(0) ]],\n"
"    constant UnityPerDraw_Type& UnityPerDraw [[ buffer(1) ]],\n"
"    constant int4& _View [[ buffer(4) ]],\n"
"    Mtl_VertexOut input [[ stage_in ]])\n"
"{\n"
"    Mtl_FragmentOut output;\n"
"    float3 c;\n"
"    if (_View.x == 1) {\n"
"        float d = length(input.TEXCOORD0 - FrameGlobals._WorldSpaceCameraPos.xyz);\n"
"        c = float3(saturate(input.mtl_Position.z * 100.0), fract(d / 25.0), 0.15);\n"
"    } else if (_View.x == 2) {\n"
"        c = normalize(input.TEXCOORD1) * 0.5 + 0.5;\n"
"    } else {\n"
"        float2 g = floor(input.TEXCOORD2.xy * 4.0);\n"
"        float checker = fmod(abs(g.x + g.y), 2.0) * 0.25 + 0.75;\n"
"        c = UnityPerDraw._BaseColor.xyz * (float3(input.COLOR0.xyz) * 0.5 + 0.5) * checker;\n"
"        c = float3(c.x * 0.6 + 0.2 * float(UnityPerDraw._DrawInfo.z), c.y, c.z * 0.6 + 0.08 * float(UnityPerDraw._DrawInfo.y));\n"
"    }\n"
"    output.SV_Target0 = half4(half3(c), half(1.0));\n"
"    return output;\n"
"}\n"
"\n"
"/* a buffer onto the screen as it is (_View.x): 0 as it is (the debug views), 1 the shadow atlas (raw depth, point\n"
"   sampled), 2 the resolved scene tonemapped plainly (x / (1 + x): no bloom, no LUT, no vignette, no FXAA) */\n"
"fragment float4 fs_view(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_Point [[ sampler (0) ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    depth2d<float, access::sample > _ShadowTex [[ texture(1) ]] ,\n"
"    constant int4& _View [[ buffer(0) ]])\n"
"{\n"
"    if (_View.x == 1) {\n"
"        float d = _ShadowTex.sample(sampler_Point, input.TEXCOORD0);\n"
"        return float4(d, d * d, d > 0.0 ? 0.25 : 0.0, 1.0);\n"
"    }\n"
"    float3 c = _SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0).xyz;\n"
"    if (_View.x == 2) {\n"
"        c = c / (1.0 + c);\n"
"    }\n"
"    return float4(c, 1.0);\n"
"}\n"
"\n"
"/* ---- (build 39) known answers outside the scene: the LUT, the colour paths into a render target ---- */\n"
"\n"
"/* the LUT at texel coords[id]: read, sampled nearest and linear at the texel's centre */\n"
"kernel void k_lut_probe(\n"
"    texture3d<float, access::read > _LutRead [[ texture(0) ]] ,\n"
"    texture3d<float, access::sample > _Lut [[ texture(1) ]] ,\n"
"    constant uint4* coords [[ buffer(0) ]],\n"
"    device float4* out [[ buffer(1) ]],\n"
"    uint id [[ thread_position_in_grid ]])\n"
"{\n"
"    constexpr sampler nearestS(coord::normalized, filter::nearest, address::clamp_to_edge);\n"
"    constexpr sampler linearS(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    uint3 t = coords[id].xyz;\n"
"    float3 c = (float3(t) + 0.5) / 32.0;\n"
"    out[id * 3u] = _LutRead.read(t);\n"
"    out[id * 3u + 1u] = _Lut.sample(nearestS, c, level(0.0));\n"
"    out[id * 3u + 2u] = _Lut.sample(linearS, c, level(0.0));\n"
"}\n"
"\n"
"/* the same linear sample from a fragment shader: pixel x samples coords[x] */\n"
"fragment float4 fs_lut_probe(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    texture3d<float, access::sample > _Lut [[ texture(0) ]] ,\n"
"    constant uint4* coords [[ buffer(0) ]])\n"
"{\n"
"    constexpr sampler linearS(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    uint i = uint(input.mtl_Position.x);\n"
"    float3 c = (float3(coords[i].xyz) + 0.5) / 32.0;\n"
"    return _Lut.sample(linearS, c, level(0.0));\n"
"}\n"
"\n"
"/* a colour from a fragment-stage constant (the scene's probes, from build 39) */\n"
"fragment half4 fs_probe_k(\n"
"    Mtl_ProbeOut input [[ stage_in ]],\n"
"    constant float4& _Colour [[ buffer(5) ]])\n"
"{\n"
"    return half4(_Colour);\n"
"}\n"
"\n"
"/* a colour through a varying of each kind: half4 smooth, float4 flat, float4 smooth (half4 flat: vs_probe) */\n"
"struct Mtl_KnownHalf {\n"
"    float4 mtl_Position [[ position ]];\n"
"    half4 COLOR0;\n"
"};\n"
"\n"
"struct Mtl_KnownFloatFlat {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float4 COLOR0 [[ flat ]];\n"
"};\n"
"\n"
"struct Mtl_KnownFloat {\n"
"    float4 mtl_Position [[ position ]];\n"
"    float4 COLOR0;\n"
"};\n"
"\n"
"static inline float4 scene_known_position(constant Probe_Type& probe, uint vid)\n"
"{\n"
"    float2 k = float2(float(vid & 1u), float((vid >> 1u) & 1u));\n"
"    return float4(mix(probe.rect.xy, probe.rect.zw, k), probe.depth.x, 1.0);\n"
"}\n"
"\n"
"vertex Mtl_KnownHalf vs_known_h(uint mtl_VertexID [[ vertex_id ]], constant Probe_Type& probe [[ buffer(1) ]])\n"
"{\n"
"    Mtl_KnownHalf output;\n"
"    output.mtl_Position = scene_known_position(probe, mtl_VertexID);\n"
"    output.COLOR0 = half4(probe.colour);\n"
"    return output;\n"
"}\n"
"\n"
"fragment half4 fs_known_h(Mtl_KnownHalf input [[ stage_in ]])\n"
"{\n"
"    return input.COLOR0;\n"
"}\n"
"\n"
"vertex Mtl_KnownFloatFlat vs_known_ff(uint mtl_VertexID [[ vertex_id ]], constant Probe_Type& probe [[ buffer(1) ]])\n"
"{\n"
"    Mtl_KnownFloatFlat output;\n"
"    output.mtl_Position = scene_known_position(probe, mtl_VertexID);\n"
"    output.COLOR0 = probe.colour;\n"
"    return output;\n"
"}\n"
"\n"
"fragment float4 fs_known_ff(Mtl_KnownFloatFlat input [[ stage_in ]])\n"
"{\n"
"    return input.COLOR0;\n"
"}\n"
"\n"
"vertex Mtl_KnownFloat vs_known_f(uint mtl_VertexID [[ vertex_id ]], constant Probe_Type& probe [[ buffer(1) ]])\n"
"{\n"
"    Mtl_KnownFloat output;\n"
"    output.mtl_Position = scene_known_position(probe, mtl_VertexID);\n"
"    output.COLOR0 = probe.colour;\n"
"    return output;\n"
"}\n"
"\n"
"fragment float4 fs_known_f(Mtl_KnownFloat input [[ stage_in ]])\n"
"{\n"
"    return input.COLOR0;\n"
"}\n"
"/* ---- (build 40) the uber pass taken apart: each piece alone, on the known colours, into three formats ---- */\n"
"\n"
"/* the source as it is */\n"
"fragment float4 fs_kv_src(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]])\n"
"{\n"
"    return float4(_SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0).xyz, 1.0);\n"
"}\n"
"\n"
"/* a constant, from a function with the uber pass's arguments (unused) */\n"
"fragment float4 fs_kv_const(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    texture3d<float, access::sample > _InternalLut [[ texture(2) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    return float4(0.5, 0.25, 0.125, 1.0);\n"
"}\n"
"\n"
"/* ACES alone, on the source times the exposure */\n"
"fragment float4 fs_kv_aces(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    float3 c = _SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0).xyz * _Params.x;\n"
"    c = saturate((c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14));\n"
"    return float4(c, 1.0);\n"
"}\n"
"\n"
"/* the vignette alone (_Params.z) */\n"
"fragment float4 fs_kv_vig(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    float2 v = input.TEXCOORD0 - 0.5;\n"
"    return float4(float3(saturate(1.0 - _Params.z * dot(v, v) * 2.0)), 1.0);\n"
"}\n"
"\n"
"/* the bloom texture as it is (texture 1) */\n"
"fragment float4 fs_kv_bloom(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _Bloom_Texture [[ texture(1) ]])\n"
"{\n"
"    return float4(_Bloom_Texture.sample(sampler_LinearClamp, input.TEXCOORD0).xyz, 1.0);\n"
"}\n"
"\n"
"/* the LUT on the source: a 2D and a 3D texture in one function */\n"
"fragment float4 fs_kv_lut(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    texture3d<float, access::sample > _InternalLut [[ texture(2) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]])\n"
"{\n"
"    float3 c = saturate(_SourceTex.sample(sampler_LinearClamp, input.TEXCOORD0).xyz);\n"
"    float n = _Params.w;\n"
"    return float4(_InternalLut.sample(sampler_LinearClamp, c * ((n - 1.0) / n) + 0.5 / n, level(0.0)).xyz, 1.0);\n"
"}\n"
"\n"
"/* the whole uber pass without its 3D texture (no LUT): source and bloom, exposure, ACES, vignette, luma in alpha */\n"
"fragment float4 fs_kv_nolut(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    sampler sampler_LinearClamp [[ sampler (1) ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]] ,\n"
"    texture2d<float, access::sample > _Bloom_Texture [[ texture(1) ]] ,\n"
"    constant float4& _Params [[ buffer(0) ]],\n"
"    constant float4& _Bloom_Tint [[ buffer(1) ]])\n"
"{\n"
"    float2 uv = input.TEXCOORD0;\n"
"    float3 c = _SourceTex.sample(sampler_LinearClamp, uv).xyz * _Params.x;\n"
"    c += _Bloom_Texture.sample(sampler_LinearClamp, uv).xyz * (_Params.y * _Params.x) * _Bloom_Tint.xyz;\n"
"    c = saturate((c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14));\n"
"    float2 v = uv - 0.5;\n"
"    c = c * saturate(1.0 - _Params.z * dot(v, v) * 2.0);\n"
"    float luma = dot(sqrt(max(c, float3(0.0))), float3(0.299, 0.587, 0.114));\n"
"    return float4(c, luma);\n"
"}\n"
"\n"
"/* the source's size, as the bloom's prefilter and upsample ask for it: width / 16, height / 16 */\n"
"fragment float4 fs_kv_size(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]])\n"
"{\n"
"    return float4(float(_SourceTex.get_width()) / 16.0, float(_SourceTex.get_height()) / 16.0, 0.0, 1.0);\n"
"}\n"
"\n"
"/* the source through a sampler declared in the shader (constexpr): no sampler state bound */\n"
"fragment float4 fs_kv_src_k(\n"
"    Mtl_BlitOut input [[ stage_in ]],\n"
"    texture2d<float, access::sample > _SourceTex [[ texture(0) ]])\n"
"{\n"
"    constexpr sampler linearS(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    return float4(_SourceTex.sample(linearS, input.TEXCOORD0).xyz, 1.0);\n"
"}\n"
"\n"
"/* a pipeline of its own, one line: a constant */\n"
"fragment float4 fs_trivial()\n"
"{\n"
"    return float4(0.5, 0.25, 0.125, 1.0);\n"
"}\n"
;

#pragma mark what the CPU gives the shaders (the same layout as theirs)

typedef struct {
	simd_float4 matrixVP[4], matrixV[4], matrixInvVP[4], lightVP[8], worldToShadow[12], carToWorld[24];
	simd_float4 cameraPos, time, lightPosition, lightColor, sphere0, sphere1, sphereRadii, shadowParams, shadowmapSize;
	simd_float4 lightsCount, lightsPosition[SCENE_LIGHTS], lightsColor[SCENE_LIGHTS];
	simd_float4 ambientSky, ambientGround, fogColor, fogParams, sunParams, screenParams, trainParams;
} SceneGlobals;                         /* FrameGlobals_Type */
_Static_assert(sizeof(SceneGlobals) == 89 * 16, "FrameGlobals_Type is 89 float4");

typedef struct {
	simd_float4 objectToWorld[4];
	simd_float4 baseColor, materialParams;  /* materialParams: x style, y emission, z wind, w outline width */
	simd_int4 drawInfo;                     /* x first instance, y car, z kind (1: a building), w cascade */
} ScenePerDraw;                         /* UnityPerDraw_Type */
_Static_assert(sizeof(ScenePerDraw) == 112, "UnityPerDraw_Type is 112 bytes");

typedef struct {
	simd_float4 rows[3];                    /* object to world, the 3x4 matrix's rows */
	simd_float4 params;                     /* x style, y seed, z share of windows lit, w height */
} SceneInstance;                        /* unity_Builtins0Array_Type */

typedef struct {
	float p[3];
	int8_t n[4];                            /* Char4Normalized */
	__fp16 uv[2];                           /* Half2 */
	uint8_t c[4];                           /* UChar4Normalized: x part (0 body/ballast, 0.5 sleeper, 1 dark/rail), y the
	                                           toon ramp's row, z moves (the pantograph) */
} SceneVertex;
_Static_assert(sizeof(SceneVertex) == 24, "the vertex descriptor's stride");

typedef struct {
	simd_float4 rect, uv, colour, params;   /* rect in the drawable's pixels; params x mode, y fill, z radius */
} SceneUIQuad;

typedef struct {
	uint32_t first, count;                  /* in the index buffer (32-bit, absolute vertex numbers) */
} SceneRange;

typedef struct {
	simd_float4 rect, colour, depth;        /* rect x0 y0 x1 y1 in NDC; depth.x */
	simd_int4 info;                         /* x the instance (vs_probe_inst) */
} SceneProbe;                           /* Probe_Type */

/* what a frame took (seconds) */
typedef struct {
	double start;                           /* its slot free: its encoding starts */
	double slot_wait, drawable_wait, encode;
	double present;                         /* when its last command buffer (with the present) was committed */
	double presented;                       /* the drawable's presentedTime; 0: never said */
	double gpu[SCENE_GROUPS];               /* each command buffer's GPUEndTime - GPUStartTime; < 0: none */
	double gs[SCENE_GROUPS], ge[SCENE_GROUPS];      /* ... its GPUStartTime and GPUEndTime themselves (0: none) */
	double longest;                         /* its command buffers' longest commit to completion */
	int status;                             /* 0, or the first status of a command buffer that did not complete */
	unsigned frame;
	unsigned char phase;                    /* 0 warm-up, 1 measured, 2 a checked frame drawn again */
	unsigned char capture, drawable;
} SceneFrame;

#pragma mark small arithmetic

static uint32_t
h32(uint32_t x)
{
	x ^= x >> 16;
	x *= 0x7feb352du;
	x ^= x >> 15;
	x *= 0x846ca68bu;
	x ^= x >> 16;
	return x;
}

static float
r01(uint32_t x)
{
	return (float)(h32(x) >> 8) * (1.0f / 16777216.0f);
}

static uint8_t
u8(float v)
{
	return (uint8_t)lrintf(fminf(fmaxf(v, 0), 255));
}

static float
smooth01(float a, float b, float x)
{
	float t = fminf(fmaxf((x - a) / (b - a), 0), 1);

	return t * t * (3 - 2 * t);
}

/* value noise on a lattice that repeats every `period` cells, and its octaves */
static float
lattice(int x, int y, int period, uint32_t seed)
{
	x %= period;
	y %= period;
	x += x < 0 ? period : 0;
	y += y < 0 ? period : 0;
	return r01((uint32_t)x * 73856093u ^ (uint32_t)y * 19349663u ^ seed);
}

static float
vnoise(float x, float y, int period, uint32_t seed)
{
	float fx = floorf(x), fy = floorf(y), u = x - fx, v = y - fy;
	int ix = (int)fx, iy = (int)fy;
	float a = lattice(ix, iy, period, seed), b = lattice(ix + 1, iy, period, seed);
	float c = lattice(ix, iy + 1, period, seed), d = lattice(ix + 1, iy + 1, period, seed);

	u = u * u * (3 - 2 * u);
	v = v * v * (3 - 2 * v);
	return a + (b - a) * u + (c - a) * v + (a - b - c + d) * u * v;
}

static float
fbm(float x, float y, int period, uint32_t seed, int octaves)
{
	float s = 0, amp = 0.5f, norm = 0;

	for (int k = 0; k < octaves; k++) {
		s += vnoise(x, y, period, seed + (uint32_t)k * 101u) * amp;
		norm += amp;
		x *= 2;
		y *= 2;
		period *= 2;
		amp *= 0.5f;
	}
	return s / norm;
}

static uint64_t
fnv1a64(const uint8_t *p, size_t n)
{
	uint64_t h = 0xcbf29ce484222325ULL;

	for (size_t i = 0; i < n; i++) {
		h ^= p[i];
		h *= 0x100000001b3ULL;
	}
	return h;
}

/* one of RG11B10Float's unsigned small floats (5 bits of exponent over `bits` of mantissa), and a texel of it */
static float
small_float(unsigned v, unsigned bits)
{
	unsigned e = v >> bits, m = v & ((1u << bits) - 1);

	if (e == 31) {
		return m != 0 ? NAN : INFINITY;
	}
	return e == 0 ? ldexpf((float)m, -14 - (int)bits) : ldexpf((float)(m | 1u << bits), (int)e - 15 - (int)bits);
}

static void
rg11b10(uint32_t w, float c[3])
{
	c[0] = small_float(w & 0x7ff, 6);
	c[1] = small_float((w >> 11) & 0x7ff, 6);
	c[2] = small_float(w >> 22, 5);
}

static const simd_float3 kUp = { 0, 1, 0 };

/* right-handed, looking down -z (the Metal tab's engine's) */
static simd_float4x4
m_look_at(simd_float3 eye, simd_float3 center, simd_float3 up)
{
	simd_float3 f = simd_normalize(center - eye), s = simd_normalize(simd_cross(f, up)), u = simd_cross(s, f);

	return (simd_float4x4){ { { s.x, u.x, -f.x, 0 }, { s.y, u.y, -f.y, 0 }, { s.z, u.z, -f.z, 0 },
	    { -simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1 } } };
}

/* reversed Z, as Unity's on Metal: depth 1 at the near plane, 0 at the far one */
static simd_float4x4
m_perspective(float fovy, float aspect, float n, float f)
{
	float ys = 1.0f / tanf(fovy * 0.5f), xs = ys / aspect;

	return (simd_float4x4){ { { xs, 0, 0, 0 }, { 0, ys, 0, 0 }, { 0, 0, n / (f - n), -1 }, { 0, 0, n * f / (f - n), 0 } } };
}

static void
put4x4(simd_float4 *dst, simd_float4x4 m)
{
	for (int k = 0; k < 4; k++) {
		dst[k] = m.columns[k];
	}
}

static int
order_doubles(const void *a, const void *b)
{
	double x = *(const double *)a, y = *(const double *)b;

	return x < y ? -1 : x > y ? 1 : 0;
}

/* the nearest-rank percentile p (0..1) of n values, sorted in place */
static double
percentile(double *v, int n, double p)
{
	int k;

	if (n <= 0) {
		return 0;
	}
	qsort(v, (size_t)n, sizeof(*v), order_doubles);
	k = (int)ceil(p * n) - 1;
	return v[k < 0 ? 0 : k >= n ? n - 1 : k];
}

#pragma mark the track: a loop, and a point s metres along it

static double g_track_s[TRACK_N + 1], g_track_len;
static simd_float3 g_track_p[TRACK_N + 1];

static void
track_make(void)
{
	double x0 = TRACK_RX, z0 = 0;

	if (g_track_len > 0) {
		return;
	}
	g_track_p[0] = (simd_float3){ (float)TRACK_RX, 0, 0 };
	for (int k = 1; k <= TRACK_N; k++) {
		double a = 2 * M_PI * k / TRACK_N, x = TRACK_RX * cos(a), z = TRACK_RZ * sin(a);

		g_track_p[k] = (simd_float3){ (float)x, 0, (float)z };
		g_track_s[k] = g_track_s[k - 1] + sqrt((x - x0) * (x - x0) + (z - z0) * (z - z0));
		x0 = x;
		z0 = z;
	}
	g_track_len = g_track_s[TRACK_N];
}

static simd_float3
track_at(double s, simd_float3 *tangent)
{
	int lo = 0, hi = TRACK_N;
	double f;

	s = fmod(s, g_track_len);
	s += s < 0 ? g_track_len : 0;
	while (hi - lo > 1) {
		int mid = (lo + hi) / 2;

		if (g_track_s[mid] <= s) {
			lo = mid;
		} else {
			hi = mid;
		}
	}
	f = (s - g_track_s[lo]) / (g_track_s[lo + 1] - g_track_s[lo]);
	if (tangent != NULL) {
		*tangent = simd_normalize(g_track_p[lo + 1] - g_track_p[lo]);
	}
	return g_track_p[lo] + (g_track_p[lo + 1] - g_track_p[lo]) * (float)f;
}

/* the track's sideways axis there: up x tangent (a right-handed basis with up and the tangent) */
static simd_float3
track_side(simd_float3 tangent)
{
	return simd_normalize(simd_cross(kUp, tangent));
}

#pragma mark the meshes, made here

typedef struct {
	SceneVertex *v;
	uint32_t nv, cv;
	uint32_t *ix;
	uint32_t ni, ci;
} Mesh;

static uint32_t
mesh_vertex(Mesh *m, simd_float3 p, simd_float3 n, simd_float2 uv, const uint8_t c[4])
{
	SceneVertex *o;

	if (m->nv == m->cv) {
		m->cv = m->cv != 0 ? m->cv * 2 : 8192;
		m->v = realloc(m->v, m->cv * sizeof(*m->v));
	}
	o = &m->v[m->nv];
	n = simd_normalize(n);
	o->p[0] = p.x;
	o->p[1] = p.y;
	o->p[2] = p.z;
	o->n[0] = (int8_t)lrintf(n.x * 127);
	o->n[1] = (int8_t)lrintf(n.y * 127);
	o->n[2] = (int8_t)lrintf(n.z * 127);
	o->n[3] = 0;
	o->uv[0] = (__fp16)uv.x;
	o->uv[1] = (__fp16)uv.y;
	memcpy(o->c, c, 4);
	return m->nv++;
}

static void
mesh_index(Mesh *m, uint32_t i)
{
	if (m->ni == m->ci) {
		m->ci = m->ci != 0 ? m->ci * 2 : 16384;
		m->ix = realloc(m->ix, m->ci * sizeof(*m->ix));
	}
	m->ix[m->ni++] = i;
}

/* a, b, c, d counter-clockwise seen from the front */
static void
mesh_quad(Mesh *m, uint32_t a, uint32_t b, uint32_t c, uint32_t d)
{
	mesh_index(m, a);
	mesh_index(m, b);
	mesh_index(m, c);
	mesh_index(m, a);
	mesh_index(m, c);
	mesh_index(m, d);
}

/* a box: centre c, axes x y z (unit, right-handed), half sizes h; four vertices a face, counter-clockwise from outside,
   uv 0..1 a face (v up the sides) */
static void
mesh_box(Mesh *m, simd_float3 c, simd_float3 ax, simd_float3 ay, simd_float3 az, simd_float3 h, const uint8_t col[4])
{
	const simd_float3 axis[3] = { ax, ay, az };
	static const struct {
		int n, u, v;
		float sn, su, sv;
	} faces[6] = {
		{ 0, 2, 1, 1, -1, 1 }, { 0, 2, 1, -1, 1, 1 }, { 1, 0, 2, 1, 1, -1 },
		{ 1, 0, 2, -1, 1, 1 }, { 2, 0, 1, 1, 1, 1 }, { 2, 0, 1, -1, -1, 1 },
	};
	static const float corner[4][2] = { { -1, -1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } };

	for (int f = 0; f < 6; f++) {
		simd_float3 n = axis[faces[f].n] * faces[f].sn, u = axis[faces[f].u] * faces[f].su, v = axis[faces[f].v] * faces[f].sv;
		float hn = h[faces[f].n], hu = h[faces[f].u], hv = h[faces[f].v];
		uint32_t q[4];

		for (int k = 0; k < 4; k++) {
			simd_float3 p = c + n * hn + u * (hu * corner[k][0]) + v * (hv * corner[k][1]);

			q[k] = mesh_vertex(m, p, n, (simd_float2){ (corner[k][0] + 1) * 0.5f, (corner[k][1] + 1) * 0.5f }, col);
		}
		mesh_quad(m, q[0], q[1], q[2], q[3]);
	}
}

static void
mesh_abox(Mesh *m, simd_float3 c, simd_float3 h, const uint8_t col[4])
{
	mesh_box(m, c, (simd_float3){ 1, 0, 0 }, kUp, (simd_float3){ 0, 0, 1 }, h, col);
}

/* a quad facing n: centre c, half axes u and v (u x v along n), uv rectangle uv0 (at -u, -v) to uv1 */
static void
mesh_card(Mesh *m, simd_float3 c, simd_float3 u, simd_float3 v, simd_float3 n, simd_float2 uv0, simd_float2 uv1,
    const uint8_t col[4])
{
	uint32_t a = mesh_vertex(m, c - u - v, n, (simd_float2){ uv0.x, uv0.y }, col);
	uint32_t b = mesh_vertex(m, c + u - v, n, (simd_float2){ uv1.x, uv0.y }, col);
	uint32_t d = mesh_vertex(m, c + u + v, n, (simd_float2){ uv1.x, uv1.y }, col);
	uint32_t e = mesh_vertex(m, c - u + v, n, (simd_float2){ uv0.x, uv1.y }, col);

	mesh_quad(m, a, b, d, e);
}

static SceneRange
mesh_since(const Mesh *m, uint32_t first)
{
	return (SceneRange){ first, m->ni - first };
}

/* the ground: hills away from the line, flat (paved) along it */
static float
terrain_height(float x, float z)
{
	float re = sqrtf((x / (float)TRACK_RX) * (x / (float)TRACK_RX) + (z / (float)TRACK_RZ) * (z / (float)TRACK_RZ));
	float flat = smooth01(150, 330, fabsf(re - 1) * 330);

	return fmaxf(flat * (fbm(x * 0.0035f, z * 0.0035f, 1 << 20, 7u, 5) * 85 - 14), 0) - 0.05f;
}

#pragma mark the textures, made here

/* a 2D texture from level 0 (bpp 1 or 4 bytes a texel), its mipmaps box-filtered here */
static id<MTLTexture>
tex2d(id<MTLDevice> dev, MTLPixelFormat format, unsigned w, unsigned h, unsigned bpp, uint8_t *px, BOOL mips)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h
	    mipmapped:mips];
	id<MTLTexture> t;
	uint8_t *cur = px;
	unsigned cw = w, ch = h;

	d.usage = MTLTextureUsageShaderRead;
	if ((t = [dev newTextureWithDescriptor:d]) == nil) {
		return nil;
	}
	for (NSUInteger l = 0; l < t.mipmapLevelCount; l++) {
		[t replaceRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:l withBytes:cur bytesPerRow:cw * bpp];
		if (l + 1 == t.mipmapLevelCount) {
			break;
		}
		unsigned nw = MAX(1u, cw / 2), nh = MAX(1u, ch / 2);
		uint8_t *next = malloc((size_t)nw * nh * bpp);

		for (unsigned y = 0; y < nh; y++) {
			for (unsigned x = 0; x < nw; x++) {
				unsigned x0 = MIN(2 * x, cw - 1), x1 = MIN(2 * x + 1, cw - 1), y0 = MIN(2 * y, ch - 1),
				    y1 = MIN(2 * y + 1, ch - 1);

				for (unsigned c = 0; c < bpp; c++) {
					unsigned s = cur[(y0 * cw + x0) * bpp + c] + cur[(y0 * cw + x1) * bpp + c] +
					    cur[(y1 * cw + x0) * bpp + c] + cur[(y1 * cw + x1) * bpp + c];

					next[(y * nw + x) * bpp + c] = (uint8_t)((s + 2) / 4);
				}
			}
		}
		if (cur != px) {
			free(cur);
		}
		cur = next;
		cw = nw;
		ch = nh;
	}
	if (cur != px) {
		free(cur);
	}
	return t;
}

/* a facade's texel: x, y in its 256 x 256 quarter of the atlas (6 m of wall) */
static void
facade_texel(int style, int x, int y, uint8_t *o)
{
	float n = fbm(x / 32.0f, y / 32.0f, 8, 11u + (uint32_t)style, 4), r, g, b, a;

	switch (style) {
	case 0: {       /* concrete panels */
		float k = (x % 64 < 2 || y % 85 < 2) ? 0.72f : 1;

		r = (172 + (n - 0.5f) * 50) * k;
		g = r - 3 * k;
		b = r - 9 * k;
		a = 90;
		break;
	}
	case 1: {       /* brick */
		int row = y / 10, off = (row & 1) * 11, bx = (x + off) / 22;
		float hb = r01((uint32_t)(bx * 131 + row * 977 + 5));

		if (y % 10 < 2 || (x + off) % 22 < 2) {
			r = 188, g = 182, b = 172;
		} else {
			r = 128 + hb * 40 + n * 20, g = 56 + hb * 20, b = 42 + hb * 14;
		}
		a = 40;
		break;
	}
	case 2:         /* a curtain wall: mullions, spandrels */
		r = 92 + n * 30, g = 108 + n * 30, b = 124 + n * 30;
		if (x % 32 < 3) {
			r = 58, g = 62, b = 68;
		} else if (y % 85 < 6) {
			r = 70, g = 76, b = 84;
		}
		a = 220;
		break;
	default: {      /* plaster, stained */
		float s = fbm(x / 64.0f, y / 64.0f, 4, 23u, 3), k = 1 - 0.25f * s * s;

		r = (204 + (n - 0.5f) * 45) * k, g = (184 + (n - 0.5f) * 40) * k, b = (150 + (n - 0.5f) * 30) * k;
		a = 60;
		break;
	}
	}
	o[0] = u8(r);
	o[1] = u8(g);
	o[2] = u8(b);
	o[3] = u8(a);
}

/* the font: 5 x 7 glyphs, a row of 5 bits each (the leftmost the highest), in 8 x 8 cells of a 64 x 64 texture */
static const char kGlyphs[] = "0123456789ACEFHIKLMNOPRSTY/:.";
static const uint8_t kGlyphBits[][7] = {
	{ 0x0e, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0e }, { 0x04, 0x0c, 0x04, 0x04, 0x04, 0x04, 0x0e },
	{ 0x0e, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1f }, { 0x1f, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0e },
	{ 0x02, 0x06, 0x0a, 0x12, 0x1f, 0x02, 0x02 }, { 0x1f, 0x10, 0x1e, 0x01, 0x01, 0x11, 0x0e },
	{ 0x06, 0x08, 0x10, 0x1e, 0x11, 0x11, 0x0e }, { 0x1f, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08 },
	{ 0x0e, 0x11, 0x11, 0x0e, 0x11, 0x11, 0x0e }, { 0x0e, 0x11, 0x11, 0x0f, 0x01, 0x02, 0x0c },
	{ 0x0e, 0x11, 0x11, 0x1f, 0x11, 0x11, 0x11 }, { 0x0e, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0e },
	{ 0x1f, 0x10, 0x10, 0x1e, 0x10, 0x10, 0x1f }, { 0x1f, 0x10, 0x10, 0x1e, 0x10, 0x10, 0x10 },
	{ 0x11, 0x11, 0x11, 0x1f, 0x11, 0x11, 0x11 }, { 0x0e, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0e },
	{ 0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11 }, { 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1f },
	{ 0x11, 0x1b, 0x15, 0x15, 0x11, 0x11, 0x11 }, { 0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11 },
	{ 0x0e, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0e }, { 0x1e, 0x11, 0x11, 0x1e, 0x10, 0x10, 0x10 },
	{ 0x1e, 0x11, 0x11, 0x1e, 0x14, 0x12, 0x11 }, { 0x0f, 0x10, 0x10, 0x0e, 0x01, 0x01, 0x1e },
	{ 0x1f, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04 }, { 0x11, 0x11, 0x0a, 0x04, 0x04, 0x04, 0x04 },
	{ 0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10 }, { 0x00, 0x0c, 0x0c, 0x00, 0x0c, 0x0c, 0x00 },
	{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x0c, 0x0c },
};
_Static_assert(sizeof(kGlyphBits) / sizeof(kGlyphBits[0]) == sizeof(kGlyphs) - 1, "a bitmap a glyph");

/* the sky's colour along d (the sky shader's, without its clouds): what the reflections see */
static simd_float3
sky_colour(simd_float3 d, simd_float3 light, simd_float3 sun)
{
	simd_float3 zenith = { 0.10f, 0.20f, 0.48f }, horizon = { 1.05f, 0.62f, 0.36f }, ground = { 0.12f, 0.10f, 0.09f };
	simd_float3 c = d.y >= 0 ? horizon + (zenith - horizon) * powf(d.y, 0.45f) :
	    horizon + (ground - horizon) * fminf(-d.y * 6, 1);
	float sd = fmaxf(simd_dot(d, light), 0);

	return c + sun * (powf(sd, 64) * 0.6f + powf(sd, 6) * 0.25f);
}

#pragma mark the renderer

@interface SceneRenderer : NSObject {
@public
	id<MTLDevice> _dev;
	id<MTLCommandQueue> _queue;
	id<MTLLibrary> _lib;
	unsigned _sw, _sh, _rw, _rh;            /* the drawable; the 3D passes */
	NSString *_problem;
	unsigned _pipelineCount, _textureCount;
	double _libraryTime;
	id<MTLComputePipelineState> _kParticles;
	id<MTLRenderPipelineState> _pShadow, _pShadowCut, _pShadowTrain, _pToon, _pOutline, _pBuilding, _pTerrain, _pFoliage;
	id<MTLRenderPipelineState> _pSky, _pGlass, _pHalo, _pSmoke, _pSpark, _pPrefilter, _pBlur, _pUpsample, _pUber, _pFinal;
	id<MTLRenderPipelineState> _pUI;
	/* (build 38) the known answers and the views */
	int _view;
	BOOL _resolveOpaque;
	/* (build 39) the post stages that can be left out (?lut=off ...), and the known answers outside the scene */
	BOOL _lutOff, _tonemapOff, _bloomOff, _vignetteOff, _fxaaOff;
	id<MTLComputePipelineState> _kLutProbe;
	id<MTLRenderPipelineState> _pLutFrag, _pKnown[KNOWN_PATHS][2], _pPiece[UBER_PIECES][UBER_FORMATS];
	NSData *_lutData;                      /* what was put into the LUT, its texels' four halves */
	NSMutableArray<NSString *> *_knownLines;
	unsigned _knownWrong;
	id<MTLRenderPipelineState> _pProbe, _pProbeVD, _pProbeInst, _pDebugWorld, _pDebugTrain, _pView;
	SceneRange _probeQuad, _unitQuad;
	id<MTLDepthStencilState> _dsAlways;
	id<MTLDepthStencilState> _dsShadow, _dsOpaque, _dsTrain, _dsSky, _dsTransparent, _dsHalo;
	id<MTLSamplerState> _sAniso, _sClamp, _sRepeat, _sPoint;
	id<MTLTexture> _tFacade, _tNormal, _tNoise, _tLeaf, _tGrass, _tRock, _tLivery, _tRamp, _tFont, _tSky, _tLut;
	id<MTLTexture> _shadow, _msaaColour, _msaaDepth, _hdr, _ldr, _capture;
	id<MTLTexture> _down[SCENE_BLOOM], _temp[SCENE_BLOOM], _up[SCENE_BLOOM];
	id<MTLBuffer> _vertices, _indices, _instances, _trackTable;
	id<MTLBuffer> _globals[SCENE_IN_FLIGHT], _draws[SCENE_IN_FLIGHT], _particles[SCENE_IN_FLIGHT], _ui[SCENE_IN_FLIGHT];
	unsigned _uiCount[SCENE_IN_FLIGHT];
	unsigned _drawUsed, _drawsMost, _triangles;
	SceneRange _box, _pole, _tree, _car, _carPanto, _glass, _terrain[16], _track[8];
	simd_float3 _lamps[SCENE_LAMPS];
	simd_float4 _buildingTint[16], _treeTint[4];
}
- (NSString *)setUp:(id<MTLDevice>)device drawable:(CGSize)drawable scale:(double)scale;
- (void)prepare:(unsigned)slot frame:(unsigned)frame;
- (void)encodeGroup:(int)group into:(id<MTLCommandBuffer>)b slot:(unsigned)slot;
- (void)encodeFinal:(id<MTLCommandBuffer>)b into:(id<MTLTexture>)target slot:(unsigned)slot label:(NSString *)label;
- (void)knownAnswers;
@end

@implementation SceneRenderer

/* a render pipeline of the library's functions; nil with _problem said when refused (labelled with the function's
   name: the port's driver names the pipelines of a command buffer the GPU did not finish) */
- (id<MTLRenderPipelineState>)pipe:(NSString *)vs fragment:(NSString *)fs colour:(MTLPixelFormat)cf samples:(NSUInteger)n
    depth:(MTLPixelFormat)df vertices:(MTLVertexDescriptor *)vd blend:(int)blend
{
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> state;
	NSError *error = nil;

	if (_problem != nil) {
		return nil;
	}
	p.label = [NSString stringWithFormat:@"scene.%@", fs ?: vs];
	p.vertexFunction = [_lib newFunctionWithName:vs];
	p.fragmentFunction = fs != nil ? [_lib newFunctionWithName:fs] : nil;
	if (p.vertexFunction == nil || (fs != nil && p.fragmentFunction == nil)) {
		_problem = [NSString stringWithFormat:@"no function %@ in the library", p.vertexFunction == nil ? vs : fs];
		return nil;
	}
	p.vertexDescriptor = vd;
	p.rasterSampleCount = n;
	if (cf != MTLPixelFormatInvalid) {
		MTLRenderPipelineColorAttachmentDescriptor *c = p.colorAttachments[0];

		c.pixelFormat = cf;
		if (blend != 0) {
			/* 1: alpha, 2: premultiplied alpha, 3: additive */
			c.blendingEnabled = YES;
			c.sourceRGBBlendFactor = blend == 1 ? MTLBlendFactorSourceAlpha : MTLBlendFactorOne;
			c.sourceAlphaBlendFactor = MTLBlendFactorOne;
			c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = blend == 3 ? MTLBlendFactorOne :
			    MTLBlendFactorOneMinusSourceAlpha;
		}
	}
	p.depthAttachmentPixelFormat = df;
	if (df == MTLPixelFormatDepth32Float_Stencil8) {
		p.stencilAttachmentPixelFormat = df;
	}
	state = [_dev newRenderPipelineStateWithDescriptor:p error:&error];
	if (state == nil) {
		_problem = [NSString stringWithFormat:@"the %@ pipeline was refused: %@", p.label,
		    error.localizedDescription ?: @"nil, no error"];
	}
	_pipelineCount++;
	return state;
}

- (id<MTLDepthStencilState>)depth:(MTLCompareFunction)compare write:(BOOL)write stencil:(MTLCompareFunction)stencil
    pass:(MTLStencilOperation)pass
{
	MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];

	d.depthCompareFunction = compare;
	d.depthWriteEnabled = write;
	if (stencil != MTLCompareFunctionAlways || pass != MTLStencilOperationKeep) {
		MTLStencilDescriptor *s = [MTLStencilDescriptor new];

		s.stencilCompareFunction = stencil;
		s.depthStencilPassOperation = pass;
		s.readMask = 0xff;
		s.writeMask = pass != MTLStencilOperationKeep ? 0xff : 0;
		d.frontFaceStencil = s;
		d.backFaceStencil = s;
	}
	return [_dev newDepthStencilStateWithDescriptor:d];
}

- (id<MTLTexture>)target:(MTLPixelFormat)format width:(unsigned)w height:(unsigned)h samples:(NSUInteger)n
    usage:(MTLTextureUsage)usage
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:MAX(1u, w)
	    height:MAX(1u, h) mipmapped:NO];
	id<MTLTexture> t;

	if (n > 1) {
		d.textureType = MTLTextureType2DMultisample;
		d.sampleCount = n;
	}
	d.usage = usage;
	d.storageMode = MTLStorageModePrivate;
	if ((t = [_dev newTextureWithDescriptor:d]) == nil && _problem == nil) {
		_problem = [NSString stringWithFormat:@"no %ux%u %@ texture of format %lu", w, h, n > 1 ? @"4x" : @"one-sample",
		    (unsigned long)format];
	}
	_textureCount++;
	return t;
}

- (void)makePipelines
{
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	const MTLPixelFormat hdr = MTLPixelFormatRG11B10Float, ds = MTLPixelFormatDepth32Float_Stencil8;
	const MTLPixelFormat none = MTLPixelFormatInvalid, d32 = MTLPixelFormatDepth32Float;
	NSError *error = nil;

	/* the meshes' vertices at buffer 6 (the constant buffers take 0 to 3): float3, char4 and uchar4 normalized, half2 */
	vd.attributes[0].format = MTLVertexFormatFloat3;
	vd.attributes[0].offset = 0;
	vd.attributes[0].bufferIndex = 6;
	vd.attributes[1].format = MTLVertexFormatChar4Normalized;
	vd.attributes[1].offset = 12;
	vd.attributes[1].bufferIndex = 6;
	vd.attributes[2].format = MTLVertexFormatHalf2;
	vd.attributes[2].offset = 16;
	vd.attributes[2].bufferIndex = 6;
	vd.attributes[3].format = MTLVertexFormatUChar4Normalized;
	vd.attributes[3].offset = 20;
	vd.attributes[3].bufferIndex = 6;
	vd.layouts[6].stride = sizeof(SceneVertex);
	vd.layouts[6].stepFunction = MTLVertexStepFunctionPerVertex;

	id<MTLFunction> k = [_lib newFunctionWithName:@"k_particles"];

	_kParticles = k != nil ? [_dev newComputePipelineStateWithFunction:k error:&error] : nil;
	if (_kParticles == nil) {
		_problem = [NSString stringWithFormat:@"the k_particles pipeline was refused: %@",
		    k == nil ? @"no function" : error.localizedDescription ?: @"nil, no error"];
		return;
	}
	_pShadow = [self pipe:@"vs_shadow" fragment:nil colour:none samples:1 depth:d32 vertices:vd blend:0];
	_pShadowCut = [self pipe:@"vs_shadow" fragment:@"fs_shadow_cut" colour:none samples:1 depth:d32 vertices:vd blend:0];
	_pShadowTrain = [self pipe:@"vs_shadow_train" fragment:nil colour:none samples:1 depth:d32 vertices:vd blend:0];
	_pToon = [self pipe:@"vs_train" fragment:@"fs_toon" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pOutline = [self pipe:@"vs_train" fragment:@"fs_outline" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pBuilding = [self pipe:@"vs_world" fragment:@"fs_building" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pTerrain = [self pipe:@"vs_world" fragment:@"fs_terrain" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pFoliage = [self pipe:@"vs_world" fragment:@"fs_foliage" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pSky = [self pipe:@"vs_sky" fragment:@"fs_sky" colour:hdr samples:4 depth:ds vertices:nil blend:0];
	_pGlass = [self pipe:@"vs_train" fragment:@"fs_glass" colour:hdr samples:4 depth:ds vertices:vd blend:1];
	_pHalo = [self pipe:@"vs_halo" fragment:@"fs_halo" colour:hdr samples:4 depth:ds vertices:nil blend:3];
	_pSmoke = [self pipe:@"vs_particle" fragment:@"fs_smoke" colour:hdr samples:4 depth:ds vertices:nil blend:2];
	_pSpark = [self pipe:@"vs_particle" fragment:@"fs_spark" colour:hdr samples:4 depth:ds vertices:nil blend:3];
	_pPrefilter = [self pipe:@"vs_blit" fragment:@"fs_prefilter" colour:hdr samples:1 depth:none vertices:nil blend:0];
	_pBlur = [self pipe:@"vs_blit" fragment:@"fs_blur" colour:hdr samples:1 depth:none vertices:nil blend:0];
	_pUpsample = [self pipe:@"vs_blit" fragment:@"fs_upsample" colour:hdr samples:1 depth:none vertices:nil blend:0];
	_pUber = [self pipe:@"vs_blit" fragment:@"fs_uber" colour:MTLPixelFormatRGBA8Unorm_sRGB samples:1 depth:none
	    vertices:nil blend:0];
	_pFinal = [self pipe:@"vs_blit" fragment:@"fs_final" colour:MTLPixelFormatBGRA8Unorm_sRGB samples:1 depth:none
	    vertices:nil blend:0];
	_pUI = [self pipe:@"vs_ui" fragment:@"fs_ui" colour:MTLPixelFormatBGRA8Unorm_sRGB samples:1 depth:none vertices:nil
	    blend:1];
	/* (build 39: their colour from a fragment-stage constant -- build 38's half4 [[flat]] varying came out wrong) */
	_pProbe = [self pipe:@"vs_probe" fragment:@"fs_probe_k" colour:hdr samples:4 depth:ds vertices:nil blend:0];
	_pProbeVD = [self pipe:@"vs_probe_vd" fragment:@"fs_probe_k" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pProbeInst = [self pipe:@"vs_probe_inst" fragment:@"fs_probe_k" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pLutFrag = [self pipe:@"vs_blit" fragment:@"fs_lut_probe" colour:MTLPixelFormatRGBA32Float samples:1 depth:none
	    vertices:nil blend:0];
	for (int up = 0; up < UBER_PIECES; up++) {
		for (int f = 0; f < UBER_FORMATS; f++) {
			_pPiece[up][f] = [self pipe:@"vs_blit" fragment:@(kUberPieces[up].fs) colour:kUberFormat[f] samples:1
			    depth:none vertices:nil blend:0];
		}
	}
	for (int kp = 0; kp < KNOWN_PATHS; kp++) {
		for (int f = 0; f < 2; f++) {
			_pKnown[kp][f] = [self pipe:@(kKnownPaths[kp].vs) fragment:@(kKnownPaths[kp].fs) colour:f == 0 ?
			    MTLPixelFormatRGBA16Float : MTLPixelFormatRG11B10Float samples:1 depth:none vertices:nil blend:0];
		}
	}
	{
		id<MTLFunction> lp = [_lib newFunctionWithName:@"k_lut_probe"];

		_kLutProbe = lp != nil ? [_dev newComputePipelineStateWithFunction:lp error:&error] : nil;
		if (_kLutProbe == nil && _problem == nil) {
			_problem = [NSString stringWithFormat:@"the k_lut_probe pipeline was refused: %@", lp == nil ? @"no function" :
			    error.localizedDescription ?: @"nil, no error"];
		}
		_pipelineCount++;
	}
	_pDebugWorld = [self pipe:@"vs_world" fragment:@"fs_debug" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pDebugTrain = [self pipe:@"vs_train" fragment:@"fs_debug" colour:hdr samples:4 depth:ds vertices:vd blend:0];
	_pView = [self pipe:@"vs_blit" fragment:@"fs_view" colour:MTLPixelFormatBGRA8Unorm_sRGB samples:1 depth:none
	    vertices:nil blend:0];
	_pipelineCount++;       /* (the kernel's) */

	/* reversed Z: cleared to 0, nearer is greater */
	_dsShadow = [self depth:MTLCompareFunctionGreater write:YES stencil:MTLCompareFunctionAlways
	    pass:MTLStencilOperationKeep];
	_dsOpaque = _dsShadow;
	_dsTrain = [self depth:MTLCompareFunctionGreater write:YES stencil:MTLCompareFunctionAlways
	    pass:MTLStencilOperationReplace];
	_dsSky = [self depth:MTLCompareFunctionGreaterEqual write:NO stencil:MTLCompareFunctionAlways
	    pass:MTLStencilOperationKeep];
	_dsTransparent = [self depth:MTLCompareFunctionGreater write:NO stencil:MTLCompareFunctionAlways
	    pass:MTLStencilOperationKeep];
	_dsHalo = [self depth:MTLCompareFunctionGreater write:NO stencil:MTLCompareFunctionNotEqual
	    pass:MTLStencilOperationKeep];
	_dsAlways = [self depth:MTLCompareFunctionAlways write:NO stencil:MTLCompareFunctionAlways
	    pass:MTLStencilOperationKeep];

	MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];

	s.minFilter = s.magFilter = MTLSamplerMinMagFilterLinear;
	s.mipFilter = MTLSamplerMipFilterLinear;
	s.sAddressMode = s.tAddressMode = s.rAddressMode = MTLSamplerAddressModeRepeat;
	s.maxAnisotropy = 4;
	_sAniso = [_dev newSamplerStateWithDescriptor:s];
	s.maxAnisotropy = 1;
	_sRepeat = [_dev newSamplerStateWithDescriptor:s];
	s.sAddressMode = s.tAddressMode = s.rAddressMode = MTLSamplerAddressModeClampToEdge;
	_sClamp = [_dev newSamplerStateWithDescriptor:s];
	s.minFilter = s.magFilter = MTLSamplerMinMagFilterNearest;
	s.mipFilter = MTLSamplerMipFilterNotMipmapped;
	_sPoint = [_dev newSamplerStateWithDescriptor:s];
}

- (void)makeWorld
{
	Mesh m = { 0 };
	SceneInstance *in;
	simd_float4 *table;
	uint32_t first;
	const uint8_t plain[4] = { 0, 0, 0, 255 }, dark[4] = { 255, 0, 0, 255 }, roof[4] = { 0, 255, 0, 255 };
	const uint8_t moving[4] = { 255, 0, 255, 255 }, sleeper[4] = { 128, 0, 0, 255 };

	track_make();

	/* a building: the unit box on the ground (its faces' metres come from the instance's scale, in the shader) */
	first = m.ni;
	mesh_abox(&m, (simd_float3){ 0, 0.5f, 0 }, (simd_float3){ 0.5f, 0.5f, 0.5f }, plain);
	_box = mesh_since(&m, first);
	/* a pole: the post, its arm over the track (+x), the lamp at its end */
	first = m.ni;
	mesh_abox(&m, (simd_float3){ 0, 3.6f, 0 }, (simd_float3){ 0.11f, 3.6f, 0.11f }, plain);
	mesh_abox(&m, (simd_float3){ 1.4f, 6.9f, 0 }, (simd_float3){ 1.4f, 0.06f, 0.06f }, plain);
	mesh_abox(&m, (simd_float3){ 2.75f, 6.8f, 0 }, (simd_float3){ 0.25f, 0.08f, 0.15f }, plain);
	_pole = mesh_since(&m, first);
	/* a tree: a trunk (the bark at the bottom of the leaves' texture), two crossed cards of leaves */
	first = m.ni;
	{
		uint32_t v0 = m.nv;

		mesh_abox(&m, (simd_float3){ 0, 1.1f, 0 }, (simd_float3){ 0.15f, 1.1f, 0.15f }, plain);
		for (uint32_t i = v0; i < m.nv; i++) {
			m.v[i].uv[1] = (__fp16)(0.88f + 0.12f * (float)m.v[i].uv[1]);
		}
	}
	mesh_card(&m, (simd_float3){ 0, 4.0f, 0 }, (simd_float3){ 2.2f, 0, 0 }, (simd_float3){ 0, 2.4f, 0 },
	    (simd_float3){ 0, 0.5f, 1 }, (simd_float2){ 0, 0.86f }, (simd_float2){ 1, 0 }, plain);
	mesh_card(&m, (simd_float3){ 0, 4.0f, 0 }, (simd_float3){ 0, 0, -2.2f }, (simd_float3){ 0, 2.4f, 0 },
	    (simd_float3){ 1, 0.5f, 0 }, (simd_float2){ 0, 0.86f }, (simd_float2){ 1, 0 }, plain);
	_tree = mesh_since(&m, first);
	/* a car: body, roof, two bogies; and one with a pantograph (cars 0 and 3) whose arm and pan move */
	for (int panto = 0; panto < 2; panto++) {
		first = m.ni;
		mesh_abox(&m, (simd_float3){ 0, 2.4f, 0 }, (simd_float3){ 1.5f, 1.5f, 9.75f }, plain);
		mesh_abox(&m, (simd_float3){ 0, 4.05f, 0 }, (simd_float3){ 1.2f, 0.15f, 9.3f }, roof);
		mesh_abox(&m, (simd_float3){ 0, 0.55f, 6.5f }, (simd_float3){ 1.15f, 0.35f, 1.2f }, dark);
		mesh_abox(&m, (simd_float3){ 0, 0.55f, -6.5f }, (simd_float3){ 1.15f, 0.35f, 1.2f }, dark);
		if (panto) {
			mesh_abox(&m, (simd_float3){ 0, 4.3f, 4.0f }, (simd_float3){ 0.5f, 0.1f, 0.6f }, dark);
			mesh_abox(&m, (simd_float3){ 0, 4.75f, 4.0f }, (simd_float3){ 0.06f, 0.35f, 0.06f }, moving);
			mesh_abox(&m, (simd_float3){ 0, 5.12f, 4.0f }, (simd_float3){ 0.9f, 0.04f, 0.12f }, moving);
			_carPanto = mesh_since(&m, first);
		} else {
			_car = mesh_since(&m, first);
		}
	}
	/* the cars' windows: a pane each side, just outside the body */
	first = m.ni;
	mesh_card(&m, (simd_float3){ 1.53f, 2.65f, 0 }, (simd_float3){ 0, 0, -8.6f }, (simd_float3){ 0, 0.5f, 0 },
	    (simd_float3){ 1, 0, 0 }, (simd_float2){ 0, 0 }, (simd_float2){ 1, 1 }, plain);
	mesh_card(&m, (simd_float3){ -1.53f, 2.65f, 0 }, (simd_float3){ 0, 0, 8.6f }, (simd_float3){ 0, 0.5f, 0 },
	    (simd_float3){ -1, 0, 0 }, (simd_float2){ 0, 0 }, (simd_float2){ 1, 1 }, plain);
	_glass = mesh_since(&m, first);
	/* (build 38) the known answers' meshes: patch C's corners in NDC at depth 0.5, white (the vertex descriptor's own);
	   a unit quad for patch D, which the instance's rows place */
	{
		const uint8_t white[4] = { 255, 255, 255, 255 };
		const float y0 = kProbeY[2][0], y1 = kProbeY[2][1];
		uint32_t q[4];

		first = m.ni;
		q[0] = mesh_vertex(&m, (simd_float3){ PROBE_X0, y0, 0.5f }, kUp, (simd_float2){ 0, 0 }, white);
		q[1] = mesh_vertex(&m, (simd_float3){ PROBE_X1, y0, 0.5f }, kUp, (simd_float2){ 1, 0 }, white);
		q[2] = mesh_vertex(&m, (simd_float3){ PROBE_X1, y1, 0.5f }, kUp, (simd_float2){ 1, 1 }, white);
		q[3] = mesh_vertex(&m, (simd_float3){ PROBE_X0, y1, 0.5f }, kUp, (simd_float2){ 0, 1 }, white);
		mesh_quad(&m, q[0], q[1], q[2], q[3]);
		_probeQuad = mesh_since(&m, first);
		first = m.ni;
		q[0] = mesh_vertex(&m, (simd_float3){ 0, 0, 0 }, kUp, (simd_float2){ 0, 0 }, white);
		q[1] = mesh_vertex(&m, (simd_float3){ 1, 0, 0 }, kUp, (simd_float2){ 1, 0 }, white);
		q[2] = mesh_vertex(&m, (simd_float3){ 1, 1, 0 }, kUp, (simd_float2){ 1, 1 }, white);
		q[3] = mesh_vertex(&m, (simd_float3){ 0, 1, 0 }, kUp, (simd_float2){ 0, 1 }, white);
		mesh_quad(&m, q[0], q[1], q[2], q[3]);
		_unitQuad = mesh_since(&m, first);
	}
	/* the ground: 4 x 4 chunks of 400 m, 33 x 33 vertices each */
	for (int c = 0; c < 16; c++) {
		float x0 = -800 + (float)(c % 4) * 400, z0 = -800 + (float)(c / 4) * 400;
		uint32_t base = m.nv;

		first = m.ni;
		for (int j = 0; j <= 32; j++) {
			for (int i = 0; i <= 32; i++) {
				float x = x0 + i * 12.5f, z = z0 + j * 12.5f, e = 6.25f;
				simd_float3 n = { terrain_height(x - e, z) - terrain_height(x + e, z), 2 * e,
				    terrain_height(x, z - e) - terrain_height(x, z + e) };

				mesh_vertex(&m, (simd_float3){ x, terrain_height(x, z), z }, n, (simd_float2){ i / 32.0f, j / 32.0f },
				    plain);
			}
		}
		for (int j = 0; j < 32; j++) {
			for (int i = 0; i < 32; i++) {
				uint32_t a = base + (uint32_t)(j * 33 + i);

				mesh_quad(&m, a, a + 33, a + 34, a + 1);
			}
		}
		_terrain[c] = mesh_since(&m, first);
	}
	/* the track: 2048 stations, in 8 chunks -- the ballast's three faces and each rail's three as strips, a sleeper at
	   every other station */
	static const float profile[3][4][2] = {
		{ { -2.3f, 0 }, { -1.7f, 0.33f }, { 1.7f, 0.33f }, { 2.3f, 0 } },
		{ { -0.755f, 0.33f }, { -0.755f, 0.5f }, { -0.685f, 0.5f }, { -0.685f, 0.33f } },
		{ { 0.685f, 0.33f }, { 0.685f, 0.5f }, { 0.755f, 0.5f }, { 0.755f, 0.33f } },
	};
	for (int c = 0; c < 8; c++) {
		uint32_t base = m.nv;

		first = m.ni;
		for (int k = 0; k <= 256; k++) {
			simd_float3 t, p = track_at((c * 256 + k) * g_track_len / 2048, &t), x = track_side(t);

			for (int part = 0; part < 3; part++) {
				for (int seg = 0; seg < 3; seg++) {
					const float *a = profile[part][seg], *b = profile[part][seg + 1];
					simd_float3 n = x * (a[1] - b[1]) + kUp * (b[0] - a[0]);

					mesh_vertex(&m, p + x * a[0] + kUp * a[1], n, (simd_float2){ 0, 0 }, part != 0 ? dark : plain);
					mesh_vertex(&m, p + x * b[0] + kUp * b[1], n, (simd_float2){ 1, 0 }, part != 0 ? dark : plain);
				}
			}
		}
		for (int k = 0; k < 256; k++) {
			for (int s = 0; s < 9; s++) {
				uint32_t a = base + (uint32_t)(k * 18 + s * 2), b = a + 1, a2 = a + 18, b2 = b + 18;

				mesh_quad(&m, a, a2, b2, b);
			}
		}
		for (int k = 0; k < 256; k += 2) {
			simd_float3 t, p = track_at((c * 256 + k) * g_track_len / 2048, &t);

			mesh_box(&m, p + kUp * 0.39f, track_side(t), kUp, t, (simd_float3){ 1.25f, 0.06f, 0.125f }, sleeper);
		}
		_track[c] = mesh_since(&m, first);
	}
	_triangles = m.ni / 3;
	_vertices = [_dev newBufferWithBytes:m.v length:m.nv * sizeof(*m.v) options:MTLResourceStorageModeShared];
	_indices = [_dev newBufferWithBytes:m.ix length:m.ni * sizeof(*m.ix) options:MTLResourceStorageModeShared];
	free(m.v);
	free(m.ix);

	/* the instances: buildings both sides of the line, poles on one with a lamp at every fourth, trees between */
	_instances = [_dev newBufferWithLength:SCENE_INSTANCES * sizeof(SceneInstance) options:MTLResourceStorageModeShared];
	in = _instances.contents;
#define PLACE(i, pos, ax, ay, az, scale, prm) do { \
		simd_float3 X_ = (ax) * (scale).x, Y_ = (ay) * (scale).y, Z_ = (az) * (scale).z; \
		in[i].rows[0] = (simd_float4){ X_.x, Y_.x, Z_.x, (pos).x }; \
		in[i].rows[1] = (simd_float4){ X_.y, Y_.y, Z_.y, (pos).y }; \
		in[i].rows[2] = (simd_float4){ X_.z, Y_.z, Z_.z, (pos).z }; \
		in[i].params = (prm); \
	} while (0)
	for (int k = 0; k < SCENE_BUILDINGS; k++) {
		uint32_t q = (uint32_t)k * 8u;
		float side = (k & 1) ? 1 : -1, offset = 17 + r01(q + 1) * 22, depth = 8 + r01(q + 2) * 8;
		float width = 8 + r01(q + 3) * 6, height = 9 + powf(r01(q + 4), 1.6f) * 52;
		simd_float3 t, p = track_at((k / 2) * g_track_len / (SCENE_BUILDINGS / 2) + r01(q + 5) * 3, &t), x = track_side(t);
		float style = height > 42 ? 2 : (float)(h32(q + 6) % 4);

		PLACE(k, p + x * (side * (offset + depth / 2)), x, kUp, t, ((simd_float3){ depth, height, width }),
		    ((simd_float4){ style, r01(q + 7), 0.2f + r01(q + 8) * 0.45f, height }));
	}
	for (int k = 0; k < SCENE_POLES; k++) {
		simd_float3 t, p = track_at(k * g_track_len / SCENE_POLES, &t), x = track_side(t), pos = p - x * 3.8f;

		PLACE(SCENE_BUILDINGS + k, pos, x, kUp, t, ((simd_float3){ 1, 1, 1 }), ((simd_float4){ 0, r01(9000u + k), 0, 0 }));
		if (k % 4 == 0) {
			_lamps[k / 4] = pos + x * 2.75f + kUp * 6.6f;
		}
	}
	for (int k = 0; k < SCENE_TREES; k++) {
		uint32_t q = 20000u + (uint32_t)k * 8u;
		simd_float3 t, p = track_at(k * g_track_len / SCENE_TREES + r01(q + 1) * 4, &t), x = track_side(t);
		float side = (h32(q + 2) & 1) ? 1 : -1, off = 9.5f + r01(q + 3) * 3.5f, a = r01(q + 4) * 6.2831853f;
		float s = 0.85f + r01(q + 5) * 0.5f;

		PLACE(SCENE_BUILDINGS + SCENE_POLES + k, p + x * (side * off), ((simd_float3){ cosf(a), 0, -sinf(a) }), kUp,
		    ((simd_float3){ sinf(a), 0, cosf(a) }), ((simd_float3){ s, s, s }), ((simd_float4){ 0, r01(q + 6), 0, 0 }));
	}
	for (int k = SCENE_IDENTITY; k < SCENE_INSTANCES; k++) {
		PLACE(k, ((simd_float3){ 0, 0, 0 }), ((simd_float3){ 1, 0, 0 }), kUp, ((simd_float3){ 0, 0, 1 }),
		    ((simd_float3){ 1, 1, 1 }), ((simd_float4){ 0, 0, 0, 0 }));
	}
#undef PLACE
	/* (build 38) patch D's: the unit quad onto its rectangle in NDC, at depth 0.5 */
	in[PROBE_INSTANCE].rows[0] = (simd_float4){ PROBE_X1 - PROBE_X0, 0, 0, PROBE_X0 };
	in[PROBE_INSTANCE].rows[1] = (simd_float4){ 0, kProbeY[3][1] - kProbeY[3][0], 0, kProbeY[3][0] };
	in[PROBE_INSTANCE].rows[2] = (simd_float4){ 0, 0, 0, 0.5f };
	for (int d = 0; d < 16; d++) {
		_buildingTint[d] = (simd_float4){ 0.84f + 0.16f * r01(30000u + d), 0.82f + 0.15f * r01(30100u + d),
		    0.80f + 0.16f * r01(30200u + d), 1 };
	}
	for (int d = 0; d < 4; d++) {
		_treeTint[d] = (simd_float4){ 0.85f + 0.2f * r01(31000u + d), 0.9f + 0.15f * r01(31100u + d),
		    0.8f + 0.15f * r01(31200u + d), 1 };
	}
	/* the track for the kernel: 512 points evenly spaced along it */
	_trackTable = [_dev newBufferWithLength:SCENE_TRACK_TABLE * sizeof(simd_float4) options:MTLResourceStorageModeShared];
	table = _trackTable.contents;
	for (int k = 0; k < SCENE_TRACK_TABLE; k++) {
		simd_float3 p = track_at(k * g_track_len / SCENE_TRACK_TABLE, NULL);

		table[k] = (simd_float4){ p.x, p.y, p.z, 0 };
	}
}

- (void)makeTextures
{
	uint8_t *px;
	simd_float3 light = simd_normalize((simd_float3){ 0.62f, 0.30f, 0.42f }), sun = { 2.6f, 2.0f, 1.45f };

	/* the facades: four styles in the quarters of a 512 x 512 sRGB atlas */
	px = malloc(512 * 512 * 4);
	for (int y = 0; y < 512; y++) {
		for (int x = 0; x < 512; x++) {
			facade_texel((x >= 256) + 2 * (y >= 256), x % 256, y % 256, px + (y * 512 + x) * 4);
		}
	}
	_tFacade = tex2d(_dev, MTLPixelFormatRGBA8Unorm_sRGB, 512, 512, 4, px, YES);
	free(px);
	/* the panels' normal map: bevelled 64 x 64 squares, a little noise */
	{
		float *h = malloc(256 * 256 * sizeof(float));

		for (int y = 0; y < 256; y++) {
			for (int x = 0; x < 256; x++) {
				int fx = x % 64, fy = y % 64, d = MIN(MIN(fx, 63 - fx), MIN(fy, 63 - fy));

				h[y * 256 + x] = fminf((float)d, 5) / 5 + fbm(x / 16.0f, y / 16.0f, 16, 41u, 3) * 0.08f;
			}
		}
		px = malloc(256 * 256 * 4);
		for (int y = 0; y < 256; y++) {
			for (int x = 0; x < 256; x++) {
				simd_float3 n = simd_normalize((simd_float3){ (h[y * 256 + (x + 255) % 256] - h[y * 256 + (x + 1) % 256]) * 2,
				    (h[((y + 255) % 256) * 256 + x] - h[((y + 1) % 256) * 256 + x]) * 2, 1 });

				px[(y * 256 + x) * 4] = u8((n.x * 0.5f + 0.5f) * 255);
				px[(y * 256 + x) * 4 + 1] = u8((n.y * 0.5f + 0.5f) * 255);
				px[(y * 256 + x) * 4 + 2] = u8((n.z * 0.5f + 0.5f) * 255);
				px[(y * 256 + x) * 4 + 3] = 255;
			}
		}
		free(h);
		_tNormal = tex2d(_dev, MTLPixelFormatRGBA8Unorm, 256, 256, 4, px, YES);
		free(px);
	}
	/* noise: five octaves, repeating */
	px = malloc(256 * 256);
	for (int y = 0; y < 256; y++) {
		for (int x = 0; x < 256; x++) {
			px[y * 256 + x] = u8(fbm(x / 32.0f, y / 32.0f, 8, 7u, 5) * 255);
		}
	}
	_tNoise = tex2d(_dev, MTLPixelFormatR8Unorm, 256, 256, 1, px, YES);
	free(px);
	/* the leaves (discs inside a crown, alpha 0 around them) above the bark */
	px = calloc(256 * 256, 4);
	for (int k = 0; k < 90; k++) {
		float cx = 128 + (r01(40000u + k * 3) - 0.5f) * 200, cy = 110 + (r01(40001u + k * 3) - 0.5f) * 180;
		float rad = 10 + r01(40002u + k * 3) * 14, g = 85 + r01(41000u + k) * 60, r = 30 + r01(42000u + k) * 40;
		float b = 25 + r01(43000u + k) * 25;

		if (((cx - 128) / 108) * ((cx - 128) / 108) + ((cy - 110) / 98) * ((cy - 110) / 98) > 1) {
			continue;
		}
		for (int y = MAX(0, (int)(cy - rad)); y <= MIN(219, (int)(cy + rad)); y++) {
			for (int x = MAX(0, (int)(cx - rad)); x <= MIN(255, (int)(cx + rad)); x++) {
				float d = sqrtf((x - cx) * (x - cx) + (y - cy) * (y - cy)), shade = 0.75f + 0.25f * (1 - d / rad);
				uint8_t *o = px + (y * 256 + x) * 4;

				if (d <= rad) {
					o[0] = u8(r * shade);
					o[1] = u8(g * shade);
					o[2] = u8(b * shade);
					o[3] = 255;
				}
			}
		}
	}
	for (int y = 224; y < 256; y++) {
		for (int x = 0; x < 256; x++) {
			float n = fbm(x / 16.0f, y / 4.0f, 16, 44u, 3);
			uint8_t *o = px + (y * 256 + x) * 4;

			o[0] = u8(88 * (0.8f + 0.4f * n));
			o[1] = u8(64 * (0.8f + 0.4f * n));
			o[2] = u8(46 * (0.8f + 0.4f * n));
			o[3] = 255;
		}
	}
	_tLeaf = tex2d(_dev, MTLPixelFormatRGBA8Unorm_sRGB, 256, 256, 4, px, YES);
	free(px);
	/* grass and rock */
	px = malloc(256 * 256 * 4);
	for (int y = 0; y < 256; y++) {
		for (int x = 0; x < 256; x++) {
			float n1 = fbm(x / 16.0f, y / 16.0f, 16, 31u, 4), n2 = fbm(x / 64.0f, y / 64.0f, 4, 37u, 2);
			uint8_t *o = px + (y * 256 + x) * 4;

			o[0] = u8(62 + n1 * 40 + n2 * 20);
			o[1] = u8(98 + n1 * 45);
			o[2] = u8(40 + n1 * 25);
			o[3] = 255;
		}
	}
	_tGrass = tex2d(_dev, MTLPixelFormatRGBA8Unorm_sRGB, 256, 256, 4, px, YES);
	for (int y = 0; y < 256; y++) {
		for (int x = 0; x < 256; x++) {
			float n = fbm(x / 32.0f, y / 32.0f, 8, 51u, 5), strata = sinf(y * 0.15f + n * 6) * 0.5f + 0.5f;
			uint8_t *o = px + (y * 256 + x) * 4;

			o[0] = u8(118 + n * 50 - strata * 15);
			o[1] = u8(112 + n * 45 - strata * 12);
			o[2] = u8(104 + n * 40 - strata * 10);
			o[3] = 255;
		}
	}
	_tRock = tex2d(_dev, MTLPixelFormatRGBA8Unorm_sRGB, 256, 256, 4, px, YES);
	/* the livery (rows up the car's side, the bottom first): a dark skirt, cream, a green band and line, the doors */
	for (int y = 0; y < 256; y++) {
		for (int x = 0; x < 256; x++) {
			float t = y / 255.0f, u = x / 255.0f, n = fbm(x / 32.0f, y / 32.0f, 8, 61u, 3), r = 226, g = 220, b = 204;
			uint8_t *o = px + (y * 256 + x) * 4;

			if (t < 0.1f) {
				r = 58, g = 60, b = 64;
			} else if ((t >= 0.39f && t < 0.44f) || (t >= 0.80f && t < 0.815f)) {
				r = 36, g = 146, b = 82;
			}
			for (int k = 0; k < 3; k++) {
				float e = fabsf(u - (0.2f + 0.25f * k));

				if (e >= 0.032f && e < 0.04f && t >= 0.1f && t < 0.76f) {
					r = 90, g = 92, b = 96;
				}
			}
			o[0] = u8(r * (0.96f + 0.08f * n));
			o[1] = u8(g * (0.96f + 0.08f * n));
			o[2] = u8(b * (0.96f + 0.08f * n));
			o[3] = 255;
		}
	}
	_tLivery = tex2d(_dev, MTLPixelFormatRGBA8Unorm_sRGB, 256, 256, 4, px, YES);
	free(px);
	/* the toon ramp: cool shade, mid, lit, in soft steps (the roof's row darker) */
	px = malloc(256 * 2 * 4);
	for (int x = 0; x < 256; x++) {
		float v = x / 255.0f, a = smooth01(0.35f, 0.42f, v), b2 = smooth01(0.70f, 0.75f, v);
		float r = 92 + (196 - 92) * a + (255 - 196) * b2, g = 104 + (192 - 104) * a + (250 - 192) * b2;
		float bl = 150 + (206 - 150) * a + (242 - 206) * b2;

		for (int row = 0; row < 2; row++) {
			float k = row == 0 ? 1 : 0.8f;
			uint8_t *o = px + (row * 256 + x) * 4;

			o[0] = u8(r * k);
			o[1] = u8(g * k);
			o[2] = u8(bl * k);
			o[3] = 255;
		}
	}
	_tRamp = tex2d(_dev, MTLPixelFormatRGBA8Unorm_sRGB, 256, 2, 4, px, NO);
	free(px);
	/* the font */
	px = calloc(64 * 64, 1);
	for (size_t g = 0; g < sizeof(kGlyphs) - 1; g++) {
		for (int y = 0; y < 7; y++) {
			for (int x = 0; x < 5; x++) {
				if (kGlyphBits[g][y] & (0x10 >> x)) {
					px[((g / 8) * 8 + y) * 64 + (g % 8) * 8 + x] = 255;
				}
			}
		}
	}
	_tFont = tex2d(_dev, MTLPixelFormatR8Unorm, 64, 64, 1, px, NO);
	free(px);
	/* the sky as a cube (RGBA16Float, 64 a side, its mipmaps averaged here) for the reflections */
	{
		MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
		    size:64 mipmapped:YES];
		__fp16 *face = malloc(64 * 64 * 8);
		float *f = malloc(64 * 64 * 16), *g = malloc(32 * 32 * 16);

		d.usage = MTLTextureUsageShaderRead;
		_tSky = [_dev newTextureWithDescriptor:d];
		for (int s = 0; s < 6 && _tSky != nil; s++) {
			for (int y = 0; y < 64; y++) {
				for (int x = 0; x < 64; x++) {
					float sc = (x + 0.5f) / 32 - 1, tc = (y + 0.5f) / 32 - 1;
					simd_float3 dirs[6] = { { 1, -tc, -sc }, { -1, -tc, sc }, { sc, 1, tc }, { sc, -1, -tc }, { sc, -tc, 1 },
					    { -sc, -tc, -1 } };
					simd_float3 c = sky_colour(simd_normalize(dirs[s]), light, sun);

					f[(y * 64 + x) * 4] = c.x;
					f[(y * 64 + x) * 4 + 1] = c.y;
					f[(y * 64 + x) * 4 + 2] = c.z;
					f[(y * 64 + x) * 4 + 3] = 1;
				}
			}
			for (unsigned l = 0, size = 64; l < _tSky.mipmapLevelCount; l++, size /= 2) {
				for (unsigned i = 0; i < size * size * 4; i++) {
					face[i] = (__fp16)f[i];
				}
				[_tSky replaceRegion:MTLRegionMake2D(0, 0, size, size) mipmapLevel:l slice:(NSUInteger)s withBytes:face
				    bytesPerRow:size * 8 bytesPerImage:0];
				if (size == 1) {
					break;
				}
				for (unsigned y = 0; y < size / 2; y++) {
					for (unsigned x = 0; x < size / 2; x++) {
						for (unsigned c = 0; c < 4; c++) {
							g[(y * (size / 2) + x) * 4 + c] = (f[(2 * y * size + 2 * x) * 4 + c] +
							    f[(2 * y * size + 2 * x + 1) * 4 + c] + f[((2 * y + 1) * size + 2 * x) * 4 + c] +
							    f[((2 * y + 1) * size + 2 * x + 1) * 4 + c]) * 0.25f;
						}
					}
				}
				memcpy(f, g, (size / 2) * (size / 2) * 16);
			}
		}
		free(face);
		free(f);
		free(g);
	}
	/* the grade: a 32^3 LUT (RGBA16Float) -- contrast, cool shadows, warm highlights, a little saturation */
	{
		MTLTextureDescriptor *d = [MTLTextureDescriptor new];
		__fp16 *lut = malloc(SCENE_LUT * SCENE_LUT * SCENE_LUT * 8);
		__fp16 *o = lut;

		d.textureType = MTLTextureType3D;
		d.pixelFormat = MTLPixelFormatRGBA16Float;
		d.width = d.height = d.depth = SCENE_LUT;
		d.usage = MTLTextureUsageShaderRead;
		for (int b = 0; b < SCENE_LUT; b++) {
			for (int g = 0; g < SCENE_LUT; g++) {
				for (int r = 0; r < SCENE_LUT; r++) {
					simd_float3 p = { powf(r / 31.0f, 1 / 2.2f), powf(g / 31.0f, 1 / 2.2f), powf(b / 31.0f, 1 / 2.2f) };
					float l = simd_dot(p, (simd_float3){ 0.2126f, 0.7152f, 0.0722f });

					p = (p - 0.5f) * 1.08f + 0.5f;
					p += (simd_float3){ -0.01f, 0.015f, 0.04f } * ((1 - l) * (1 - l));
					p += (simd_float3){ 0.04f, 0.012f, -0.03f } * (l * l);
					p = l + (p - l) * 1.12f;
					p = simd_clamp(p, (simd_float3){ 0, 0, 0 }, (simd_float3){ 1, 1, 1 });
					*o++ = (__fp16)powf(p.x, 2.2f);
					*o++ = (__fp16)powf(p.y, 2.2f);
					*o++ = (__fp16)powf(p.z, 2.2f);
					*o++ = (__fp16)1.0f;
				}
			}
		}
		_tLut = [_dev newTextureWithDescriptor:d];
		_lutData = [NSData dataWithBytes:lut length:SCENE_LUT * SCENE_LUT * SCENE_LUT * 8];
		[_tLut replaceRegion:MTLRegionMake3D(0, 0, 0, SCENE_LUT, SCENE_LUT, SCENE_LUT) mipmapLevel:0 slice:0 withBytes:lut
		    bytesPerRow:SCENE_LUT * 8 bytesPerImage:SCENE_LUT * SCENE_LUT * 8];
		free(lut);
	}
	_textureCount += 11;
	if ((_tFacade == nil || _tNormal == nil || _tNoise == nil || _tLeaf == nil || _tGrass == nil || _tRock == nil ||
	    _tLivery == nil || _tRamp == nil || _tFont == nil || _tSky == nil || _tLut == nil) && _problem == nil) {
		_problem = [NSString stringWithFormat:@"a texture was not made: facade %d normal %d noise %d leaves %d grass %d "
		    "rock %d livery %d ramp %d font %d sky cube %d LUT (3D) %d", _tFacade != nil, _tNormal != nil, _tNoise != nil,
		    _tLeaf != nil, _tGrass != nil, _tRock != nil, _tLivery != nil, _tRamp != nil, _tFont != nil, _tSky != nil,
		    _tLut != nil];
	}
}

- (NSString *)setUp:(id<MTLDevice>)device drawable:(CGSize)drawable scale:(double)scale
{
	NSError *error = nil;
	CFTimeInterval began;

	_dev = device;
	_sw = (unsigned)drawable.width;
	_sh = (unsigned)drawable.height;
	_rw = (unsigned)lround(_sw * scale);
	_rh = (unsigned)lround(_sh * scale);
	if (![_dev supportsTextureSampleCount:4]) {
		return @"the device offers no 4x MSAA";
	}
	if ((_queue = [_dev newCommandQueue]) == nil) {
		return @"no command queue";
	}
	began = CACurrentMediaTime();
	_lib = [_dev newLibraryWithSource:kSceneSource options:nil error:&error];
	_libraryTime = CACurrentMediaTime() - began;
	if (_lib == nil) {
		return [NSString stringWithFormat:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
	}
	[self makePipelines];
	if (_problem != nil) {
		return _problem;
	}
	[self makeWorld];
	[self makeTextures];
	if (_problem != nil) {
		return _problem;
	}
	_shadow = [self target:MTLPixelFormatDepth32Float width:SCENE_SHADOW_W height:SCENE_SHADOW_H samples:1
	    usage:MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead];
	_msaaColour = [self target:MTLPixelFormatRG11B10Float width:_rw height:_rh samples:4 usage:MTLTextureUsageRenderTarget];
	_msaaDepth = [self target:MTLPixelFormatDepth32Float_Stencil8 width:_rw height:_rh samples:4
	    usage:MTLTextureUsageRenderTarget];
	_hdr = [self target:MTLPixelFormatRG11B10Float width:_rw height:_rh samples:1
	    usage:MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead];
	_ldr = [self target:MTLPixelFormatRGBA8Unorm_sRGB width:_rw height:_rh samples:1
	    usage:MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead];
	_capture = [self target:MTLPixelFormatBGRA8Unorm_sRGB width:_sw height:_sh samples:1
	    usage:MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead];
	for (unsigned i = 0, w = _rw / 2, h = _rh / 2; i < SCENE_BLOOM; i++, w = MAX(1u, w / 2), h = MAX(1u, h / 2)) {
		const MTLTextureUsage u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

		/* (down: the chain's levels; temp: each level's horizontal half, from 1; up: the way back, to the last but one) */
		_down[i] = [self target:MTLPixelFormatRG11B10Float width:w height:h samples:1 usage:u];
		if (i > 0) {
			_temp[i] = [self target:MTLPixelFormatRG11B10Float width:w height:h samples:1 usage:u];
		}
		if (i < SCENE_BLOOM - 1) {
			_up[i] = [self target:MTLPixelFormatRG11B10Float width:w height:h samples:1 usage:u];
		}
	}
	for (int s = 0; s < SCENE_IN_FLIGHT; s++) {
		_globals[s] = [_dev newBufferWithLength:sizeof(SceneGlobals) options:MTLResourceStorageModeShared];
		_draws[s] = [_dev newBufferWithLength:SCENE_DRAWS_MAX * SCENE_DRAW_SLOT options:MTLResourceStorageModeShared];
		_particles[s] = [_dev newBufferWithLength:SCENE_PARTICLES * 32 options:MTLResourceStorageModeShared];
		_ui[s] = [_dev newBufferWithLength:SCENE_UI_MAX * sizeof(SceneUIQuad) options:MTLResourceStorageModeShared];
		if (_globals[s] == nil || _draws[s] == nil || _particles[s] == nil || _ui[s] == nil) {
			return @"no buffers for the frames";
		}
	}
	if (_vertices == nil || _indices == nil || _instances == nil || _trackTable == nil) {
		return @"no buffers for the world";
	}
	return _problem;
}

/* the glyphs of s, `px` pixels a font pixel, from (x, y) */
static unsigned
ui_text(SceneUIQuad *q, unsigned n, const char *s, float x, float y, float px, simd_float4 colour)
{
	for (; *s != '\0' && n < SCENE_UI_MAX; s++, x += 6 * px) {
		const char *at = strchr(kGlyphs, *s);
		unsigned g;

		if (*s == ' ' || at == NULL) {
			continue;
		}
		g = (unsigned)(at - kGlyphs);
		q[n++] = (SceneUIQuad){ { x, y, 5 * px, 7 * px }, { (g % 8) * 8 / 64.0f, (g / 8) * 8 / 64.0f,
		    ((g % 8) * 8 + 5) / 64.0f, ((g / 8) * 8 + 7) / 64.0f }, colour, { 1, 0, 0, 0 } };
	}
	return n;
}

/* what frame `frame` shows (a function of it alone) into slot's buffers: the constants, the UI */
- (void)prepare:(unsigned)slot frame:(unsigned)frame
{
	SceneGlobals *g = _globals[slot].contents;
	const double t = frame / 60.0, head = TRAIN_START + TRAIN_SPEED * t;
	const float aspect = (float)_rw / (float)_rh, fovy = 1.05f;
	simd_float3 light = simd_normalize((simd_float3){ 0.62f, 0.30f, 0.42f }), tangent, eye, target;
	int mode = ((int)(t / 8)) % 3;

	memset(g, 0, sizeof(*g));
	_drawsMost = MAX(_drawsMost, _drawUsed);
	_drawUsed = 0;
	/* the cars: their centres along the track, the basis (side, up, tangent) */
	for (int i = 0; i < SCENE_CARS; i++) {
		simd_float3 p = track_at(head - (i + 0.5) * CAR_PITCH, &tangent), x = track_side(tangent);

		g->carToWorld[i * 4] = (simd_float4){ x.x, x.y, x.z, 0 };
		g->carToWorld[i * 4 + 1] = (simd_float4){ 0, 1, 0, 0 };
		g->carToWorld[i * 4 + 2] = (simd_float4){ tangent.x, tangent.y, tangent.z, 0 };
		g->carToWorld[i * 4 + 3] = (simd_float4){ p.x, p.y + 0.35f, p.z, 1 };     /* (on the rails) */
	}
	/* the camera: a cut every 8 s -- behind the last car and above; low, ahead and to the side, looking back along the
	   cars (clear of the poles at -3.8 m and the trees from 9.5 m); high over the track ahead, looking back (the
	   buildings reach 61 m). All six cars are in sight in each (the nearest partly, from behind). */
	if (mode == 0) {
		simd_float3 p = track_at(head - 150, &tangent);

		eye = p + track_side(tangent) * -6.0f + kUp * 16;
		target = track_at(head - 25, NULL) + kUp * 2.0f;
	} else if (mode == 1) {
		simd_float3 p = track_at(head + 22, &tangent);

		eye = p + track_side(tangent) * 7.5f + kUp * 3.2f;
		target = track_at(head - 45, NULL) + kUp * 2.4f;
	} else {
		simd_float3 p = track_at(head + 70, &tangent);

		eye = p + track_side(tangent) * -2.0f + kUp * 52;
		target = track_at(head - 25, NULL);
	}
	simd_float4x4 view = m_look_at(eye, target, kUp), proj = m_perspective(fovy, aspect, 0.3f, 1600);
	simd_float4x4 vp = simd_mul(proj, view);

	put4x4(g->matrixVP, vp);
	put4x4(g->matrixV, view);
	put4x4(g->matrixInvVP, simd_inverse(vp));
	/* the sun's two cascades: spheres around [0.3, 40] m and [40, 220] m of the view, fitted to texels of 2048 */
	{
		simd_float3 fwd = simd_normalize(target - eye), side = simd_normalize(simd_cross(fwd, kUp));
		simd_float3 upv = simd_cross(side, fwd);
		simd_float4x4 lightView = m_look_at(light * 1500.0f, (simd_float3){ 0, 0, 0 }, kUp);
		const float splits[3] = { 0.3f, 40, 220 };

		for (int c = 0; c < 2; c++) {
			simd_float3 corners[8], centre = { 0, 0, 0 };
			float r = 0;

			for (int k = 0; k < 8; k++) {
				float d = splits[c + (k >> 2)], hh = d * tanf(fovy * 0.5f), hw = hh * aspect;

				corners[k] = eye + fwd * d + side * (k & 1 ? hw : -hw) + upv * (k & 2 ? hh : -hh);
				centre += corners[k] * 0.125f;
			}
			for (int k = 0; k < 8; k++) {
				r = fmaxf(r, simd_distance(corners[k], centre));
			}
			r = ceilf(r);
			simd_float4 cv = simd_mul(lightView, (simd_float4){ centre.x, centre.y, centre.z, 1 });
			float texel = 2 * r / 2048, cx = floorf(cv.x / texel) * texel, cy = floorf(cv.y / texel) * texel;
			simd_float4x4 ortho = { { { 1 / r, 0, 0, 0 }, { 0, 1 / r, 0, 0 }, { 0, 0, 1.0f / 3000, 0 },
			    { -cx / r, -cy / r, 1, 1 } } };
			simd_float4x4 atlas = { { { 0.25f, 0, 0, 0 }, { 0, -0.5f, 0, 0 }, { 0, 0, 1, 0 }, { 0.25f + 0.5f * c, 0.5f, 0, 1 } } };
			simd_float4x4 lvp = simd_mul(ortho, lightView);

			put4x4(g->lightVP + c * 4, lvp);
			put4x4(g->worldToShadow + c * 4, simd_mul(atlas, lvp));
			if (c == 0) {
				g->sphere0 = (simd_float4){ centre.x, centre.y, centre.z, r };
				g->sphereRadii.x = (r - 2 * texel) * (r - 2 * texel);
			} else {
				g->sphere1 = (simd_float4){ centre.x, centre.y, centre.z, r };
				g->sphereRadii.y = (r - 2 * texel) * (r - 2 * texel);
			}
		}
		/* (beyond both: a place every compare passes) */
		g->worldToShadow[11] = (simd_float4){ 0.5f, 0.5f, 2, 1 };
	}
	/* the lamps: the eight nearest the camera (the lower number first when two are as near) */
	{
		BOOL taken[SCENE_LAMPS] = { 0 };

		for (int i = 0; i < SCENE_LIGHTS; i++) {
			int best = -1;
			float bd = 0;

			for (int k = 0; k < SCENE_LAMPS; k++) {
				float d = simd_distance_squared(_lamps[k], eye);

				if (!taken[k] && (best < 0 || d < bd)) {
					best = k;
					bd = d;
				}
			}
			taken[best] = YES;
			g->lightsPosition[i] = (simd_float4){ _lamps[best].x, _lamps[best].y, _lamps[best].z, 1.0f / (22 * 22) };
			g->lightsColor[i] = (simd_float4){ 3.0f, 2.1f, 1.2f, 1 };
		}
		g->lightsCount = (simd_float4){ SCENE_LIGHTS, 0, 0, 0 };
	}
	g->cameraPos = (simd_float4){ eye.x, eye.y, eye.z, 1 };
	g->time = (simd_float4){ (float)t, (float)sin(t), (float)cos(t), (float)frame };
	g->lightPosition = (simd_float4){ light.x, light.y, light.z, 0 };
	g->lightColor = (simd_float4){ 2.6f, 2.0f, 1.45f, 1 };
	g->shadowParams = (simd_float4){ 0.85f, 0, 0, 0 };
	g->shadowmapSize = (simd_float4){ 1.0f / SCENE_SHADOW_W, 1.0f / SCENE_SHADOW_H, SCENE_SHADOW_W, SCENE_SHADOW_H };
	g->ambientSky = (simd_float4){ 0.32f, 0.36f, 0.50f, 1 };
	g->ambientGround = (simd_float4){ 0.16f, 0.12f, 0.10f, 1 };
	g->fogColor = (simd_float4){ 0.62f, 0.48f, 0.42f, 1 };
	g->fogParams = (simd_float4){ 0.0016f, 0.02f, 30, 0 };
	g->sunParams = (simd_float4){ 0.9994f, 0.55f, 0.45f, 0 };
	g->screenParams = (simd_float4){ _rw, _rh, 1.0f / _rw, 1.0f / _rh };
	g->trainParams = (simd_float4){ (float)TRAIN_START, (float)TRAIN_SPEED, (float)g_track_len, 0 };

	/* the UI, in the drawable's pixels (k of them a point of a 375-point-wide screen): what it says is the frame's */
	{
		SceneUIQuad *q = _ui[slot].contents;
		const float k = _sw / 375.0f, W = _sw, H = _sh;
		const simd_float4 white = { 0.95f, 0.95f, 0.95f, 0.95f }, amber = { 1.0f, 0.72f, 0.32f, 0.95f };
		unsigned n = 0, lap = (unsigned)(head / g_track_len) + 1;
		char line[32];

		q[n++] = (SceneUIQuad){ { 12 * k, 52 * k, W - 24 * k, 64 * k }, { 0, 0, 1, 1 }, { 0.02f, 0.03f, 0.05f, 0.55f },
		    { 0, 0, 14 * k, 0 } };
		n = ui_text(q, n, "SYSTEM CHECK SCENE", 24 * k, 62 * k, 1.6f * k, white);
		snprintf(line, sizeof(line), "FRAME %04u", frame % 10000);
		n = ui_text(q, n, line, 24 * k, 80 * k, 1.3f * k, white);
		snprintf(line, sizeof(line), "LAP %u", lap % 100);
		n = ui_text(q, n, line, W - 90 * k, 80 * k, 1.3f * k, white);
		q[n++] = (SceneUIQuad){ { 24 * k, 99 * k, W - 48 * k, 5 * k }, { 0, 0, 1, 1 }, { 0.4f, 0.8f, 1.0f, 0.9f },
		    { 2, (float)(fmod(head, g_track_len) / g_track_len), 0, 0 } };
		q[n++] = (SceneUIQuad){ { W - 112 * k, H - 150 * k, 96 * k, 96 * k }, { 0, 0, 1, 1 }, amber,
		    { 3, (float)(TRAIN_SPEED * 3.6 / 120), 0, 0 } };
		snprintf(line, sizeof(line), "%03d", (int)lround(TRAIN_SPEED * 3.6));
		n = ui_text(q, n, line, W - 82 * k, H - 112 * k, 2.2f * k, amber);
		n = ui_text(q, n, "KM/H", W - 76 * k, H - 90 * k, 1.1f * k, white);
		q[n++] = (SceneUIQuad){ { 16 * k, H - 112 * k, 150 * k, 44 * k }, { 0, 0, 1, 1 }, { 0.02f, 0.03f, 0.05f, 0.5f },
		    { 0, 0, 10 * k, 0 } };
		n = ui_text(q, n, "LOOP LINE", 28 * k, H - 97 * k, 1.8f * k, white);
		for (int b = 0; b < 3; b++) {
			q[n++] = (SceneUIQuad){ { (16 + 46 * b) * k, H - 60 * k, 38 * k, 38 * k }, { 0, 0, 1, 1 },
			    { 1, 1, 1, b == (int)(t / 8) % 3 ? 0.55f : 0.22f }, { 0, 0, 9 * k, 0 } };
		}
		_uiCount[slot] = n;
	}
}

/* a draw of the meshes' range r, n instances from `first`, with its constants in the frame's ring (bound once an
   encoder, then moved by offset, as an engine binds its per-draw buffer) */
- (void)draw:(id<MTLRenderCommandEncoder>)e range:(SceneRange)r instances:(unsigned)n first:(unsigned)first
    colour:(simd_float4)colour params:(simd_float4)params car:(int)car kind:(int)kind cascade:(int)cascade
    slot:(unsigned)slot bound:(BOOL *)bound
{
	ScenePerDraw d;
	NSUInteger off;

	if (_drawUsed >= SCENE_DRAWS_MAX) {
		return;
	}
	off = (NSUInteger)_drawUsed++ * SCENE_DRAW_SLOT;
	d.objectToWorld[0] = (simd_float4){ 1, 0, 0, 0 };
	d.objectToWorld[1] = (simd_float4){ 0, 1, 0, 0 };
	d.objectToWorld[2] = (simd_float4){ 0, 0, 1, 0 };
	d.objectToWorld[3] = (simd_float4){ 0, 0, 0, 1 };
	d.baseColor = colour;
	d.materialParams = params;
	d.drawInfo = (simd_int4){ (int)first, car, kind, cascade };
	memcpy((uint8_t *)_draws[slot].contents + off, &d, sizeof(d));
	if (!*bound) {
		[e setVertexBuffer:_draws[slot] offset:off atIndex:1];
		[e setFragmentBuffer:_draws[slot] offset:off atIndex:1];
		*bound = YES;
	} else {
		[e setVertexBufferOffset:off atIndex:1];
		[e setFragmentBufferOffset:off atIndex:1];
	}
	[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:r.count indexType:MTLIndexTypeUInt32
	    indexBuffer:_indices indexBufferOffset:r.first * sizeof(uint32_t) instanceCount:n];
}

/* the world's draw lists (cascade: the shadow's, else 0) */
- (void)buildings:(id<MTLRenderCommandEncoder>)e cascade:(int)c slot:(unsigned)s bound:(BOOL *)b
{
	for (int d = 0; d < 16; d++) {
		[self draw:e range:_box instances:20 first:(unsigned)d * 20 colour:_buildingTint[d]
		    params:(simd_float4){ 0, 3.2f, 0, 0 } car:0 kind:1 cascade:c slot:s bound:b];
	}
}

- (void)poles:(id<MTLRenderCommandEncoder>)e cascade:(int)c slot:(unsigned)s bound:(BOOL *)b
{
	for (int d = 0; d < 4; d++) {
		[self draw:e range:_pole instances:24 first:SCENE_BUILDINGS + (unsigned)d * 24
		    colour:(simd_float4){ 0.30f, 0.32f, 0.35f, 1 } params:(simd_float4){ 2, 0, 0, 0 } car:0 kind:0 cascade:c slot:s
		    bound:b];
	}
}

- (void)trees:(id<MTLRenderCommandEncoder>)e cascade:(int)c slot:(unsigned)s bound:(BOOL *)b
{
	for (int d = 0; d < 12; d++) {
		[self draw:e range:_tree instances:24 first:SCENE_BUILDINGS + SCENE_POLES + (unsigned)d * 24 colour:_treeTint[d % 4]
		    params:(simd_float4){ 0, 0, 0.010f, 0 } car:0 kind:0 cascade:c slot:s bound:b];
	}
}

- (void)ground:(id<MTLRenderCommandEncoder>)e cascade:(int)c slot:(unsigned)s bound:(BOOL *)b
{
	for (int d = 0; d < 16; d++) {
		[self draw:e range:_terrain[d] instances:1 first:SCENE_IDENTITY colour:(simd_float4){ 1, 1, 1, 1 }
		    params:(simd_float4){ 0, 0, 0, 0 } car:0 kind:0 cascade:c slot:s bound:b];
	}
}

- (void)track:(id<MTLRenderCommandEncoder>)e slot:(unsigned)s bound:(BOOL *)b
{
	for (int d = 0; d < 8; d++) {
		[self draw:e range:_track[d] instances:1 first:SCENE_IDENTITY colour:(simd_float4){ 1, 1, 1, 1 }
		    params:(simd_float4){ 1, 0, 0, 0 } car:0 kind:0 cascade:0 slot:s bound:b];
	}
}

/* the six cars: their bodies (two with a pantograph), or the windows' panes (glass) */
- (void)cars:(id<MTLRenderCommandEncoder>)e cascade:(int)c outline:(float)outline glass:(BOOL)glass slot:(unsigned)s
    bound:(BOOL *)b
{
	for (int i = 0; i < SCENE_CARS; i++) {
		[self draw:e range:glass ? _glass : (i % 3 == 0 ? _carPanto : _car) instances:1 first:0
		    colour:(simd_float4){ 1, 1, 1, 1 } params:(simd_float4){ 0, 1.6f, 0, outline } car:i kind:0 cascade:c slot:s
		    bound:b];
	}
}

/* a pass over all of `target` with one full-screen triangle of `pipe`, from up to two textures */
- (void)blit:(id<MTLCommandBuffer>)b into:(id<MTLTexture>)target pipe:(id<MTLRenderPipelineState>)pipe
    from:(id<MTLTexture>)a and:(id<MTLTexture>)a2 params:(simd_float4)params label:(NSString *)label
{
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> e;

	p.colorAttachments[0].texture = target;
	p.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	p.colorAttachments[0].storeAction = MTLStoreActionStore;
	e = [b renderCommandEncoderWithDescriptor:p];
	e.label = label;
	[e setRenderPipelineState:pipe];
	[e setFragmentTexture:a atIndex:0];
	if (a2 != nil) {
		[e setFragmentTexture:a2 atIndex:1];
	}
	[e setFragmentSamplerState:_sClamp atIndex:1];
	[e setFragmentBytes:&params length:sizeof(params) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
}

- (void)encodeShadow:(id<MTLCommandBuffer>)b slot:(unsigned)slot
{
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> e;
	BOOL bound = NO;

	c.label = @"scene.particles";
	[c setComputePipelineState:_kParticles];
	[c setBuffer:_particles[slot] offset:0 atIndex:0];
	[c setBuffer:_globals[slot] offset:0 atIndex:1];
	[c setBuffer:_trackTable offset:0 atIndex:2];
	[c dispatchThreadgroups:MTLSizeMake(SCENE_PARTICLES / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];

	p.depthAttachment.texture = _shadow;
	p.depthAttachment.loadAction = MTLLoadActionClear;
	p.depthAttachment.clearDepth = 0.0;
	p.depthAttachment.storeAction = MTLStoreActionStore;
	e = [b renderCommandEncoderWithDescriptor:p];
	e.label = @"scene.shadow";
	[e setDepthStencilState:_dsShadow];
	[e setFrontFacingWinding:MTLWindingCounterClockwise];
	/* (reversed Z: the bias takes the casters away from the light, towards 0) */
	[e setDepthBias:-1.0f slopeScale:-2.5f clamp:-0.01f];
	[e setVertexBuffer:_globals[slot] offset:0 atIndex:0];
	[e setVertexBuffer:_instances offset:0 atIndex:2];
	[e setVertexBuffer:_vertices offset:0 atIndex:6];
	[e setFragmentTexture:_tLeaf atIndex:0];
	[e setFragmentSamplerState:_sAniso atIndex:0];
	for (int k = 0; k < 2; k++) {
		[e setViewport:(MTLViewport){ k * 2048.0, 0, 2048, 2048, 0, 1 }];
		[e setScissorRect:(MTLScissorRect){ (NSUInteger)k * 2048, 0, 2048, 2048 }];
		[e setCullMode:MTLCullModeBack];
		[e setRenderPipelineState:_pShadow];
		[self buildings:e cascade:k slot:slot bound:&bound];
		[self poles:e cascade:k slot:slot bound:&bound];
		[self ground:e cascade:k slot:slot bound:&bound];
		[e setRenderPipelineState:_pShadowTrain];
		[self cars:e cascade:k outline:0 glass:NO slot:slot bound:&bound];
		[e setCullMode:MTLCullModeNone];
		[e setRenderPipelineState:_pShadowCut];
		[self trees:e cascade:k slot:slot bound:&bound];
	}
	[e endEncoding];
}

/* what the opaque and transparent passes both bind */
- (void)bindWorld:(id<MTLRenderCommandEncoder>)e slot:(unsigned)slot
{
	[e setFrontFacingWinding:MTLWindingCounterClockwise];
	[e setCullMode:MTLCullModeBack];
	[e setVertexBuffer:_globals[slot] offset:0 atIndex:0];
	[e setFragmentBuffer:_globals[slot] offset:0 atIndex:0];
	[e setVertexBuffer:_instances offset:0 atIndex:2];
	[e setVertexBuffer:_vertices offset:0 atIndex:6];
	[e setFragmentTexture:_tNoise atIndex:2];
	[e setFragmentTexture:_tSky atIndex:3];
	[e setFragmentTexture:_shadow atIndex:4];
	[e setFragmentSamplerState:_sAniso atIndex:0];
	[e setFragmentSamplerState:_sClamp atIndex:1];
	[e setFragmentSamplerState:_sRepeat atIndex:2];
}

- (void)encodeOpaque:(id<MTLCommandBuffer>)b slot:(unsigned)slot
{
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> e;
	BOOL bound = NO;

	p.colorAttachments[0].texture = _msaaColour;
	p.colorAttachments[0].loadAction = MTLLoadActionClear;
	p.colorAttachments[0].clearColor = VIEW_DEBUG(_view) ? MTLClearColorMake(0.02, 0.03, 0.08, 1) :
	    MTLClearColorMake(0, 0, 0, 1);
	p.colorAttachments[0].storeAction = MTLStoreActionStore;
	p.depthAttachment.texture = _msaaDepth;
	p.depthAttachment.loadAction = MTLLoadActionClear;
	p.depthAttachment.clearDepth = 0.0;
	p.depthAttachment.storeAction = MTLStoreActionStore;
	p.stencilAttachment.texture = _msaaDepth;
	p.stencilAttachment.loadAction = MTLLoadActionClear;
	p.stencilAttachment.clearStencil = 0;
	p.stencilAttachment.storeAction = MTLStoreActionStore;
	if (_resolveOpaque) {
		/* (?resolve=opaque) resolved here: the samples not stored, no transparent pass */
		p.colorAttachments[0].resolveTexture = _hdr;
		p.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
		p.depthAttachment.storeAction = MTLStoreActionDontCare;
		p.stencilAttachment.storeAction = MTLStoreActionDontCare;
	}
	e = [b renderCommandEncoderWithDescriptor:p];
	e.label = @"scene.opaque";
	[self bindWorld:e slot:slot];
	[self probes:e];
	if (VIEW_DEBUG(_view)) {
		/* the debug views: the world through one debug fragment function, no outline, no sky */
		const simd_int4 mode = { _view == VIEW_DEPTH ? 1 : _view == VIEW_NORMAL ? 2 : 3, 0, 0, 0 };

		[e setFragmentBytes:&mode length:sizeof(mode) atIndex:4];
		[e setDepthStencilState:_view == VIEW_NODEPTH ? _dsAlways : _dsOpaque];
		[e setCullMode:MTLCullModeBack];
		[e setRenderPipelineState:_pDebugTrain];
		[self cars:e cascade:0 outline:0 glass:NO slot:slot bound:&bound];
		[e setRenderPipelineState:_pDebugWorld];
		[self buildings:e cascade:0 slot:slot bound:&bound];
		[self poles:e cascade:0 slot:slot bound:&bound];
		[self track:e slot:slot bound:&bound];
		[self ground:e cascade:0 slot:slot bound:&bound];
		[e setCullMode:MTLCullModeNone];
		[self trees:e cascade:0 slot:slot bound:&bound];
		[e endEncoding];
		return;
	}
	[e setCullMode:MTLCullModeBack];
	/* the train first (near, as an engine sorts), writing 1 into the stencil; then its outline, front faces culled */
	[e setRenderPipelineState:_pToon];
	[e setDepthStencilState:_dsTrain];
	[e setStencilReferenceValue:1];
	[e setFragmentTexture:_tLivery atIndex:0];
	[e setFragmentTexture:_tRamp atIndex:1];
	[self cars:e cascade:0 outline:0 glass:NO slot:slot bound:&bound];
	[e setRenderPipelineState:_pOutline];
	[e setDepthStencilState:_dsOpaque];
	[e setCullMode:MTLCullModeFront];
	[self cars:e cascade:0 outline:0.06f glass:NO slot:slot bound:&bound];
	[e setCullMode:MTLCullModeBack];
	[e setRenderPipelineState:_pBuilding];
	[e setFragmentTexture:_tFacade atIndex:0];
	[e setFragmentTexture:_tNormal atIndex:1];
	[self buildings:e cascade:0 slot:slot bound:&bound];
	[e setRenderPipelineState:_pTerrain];
	[e setFragmentTexture:_tGrass atIndex:0];
	[e setFragmentTexture:_tRock atIndex:1];
	[self poles:e cascade:0 slot:slot bound:&bound];
	[self track:e slot:slot bound:&bound];
	[self ground:e cascade:0 slot:slot bound:&bound];
	[e setRenderPipelineState:_pFoliage];
	[e setCullMode:MTLCullModeNone];
	[e setFragmentTexture:_tLeaf atIndex:0];
	[self trees:e cascade:0 slot:slot bound:&bound];
	/* the sky last, where nothing is (reversed Z: at depth 0, GreaterEqual) */
	[e setRenderPipelineState:_pSky];
	[e setDepthStencilState:_dsSky];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
}

/* (build 38) one known-answer patch: rectangle k of kProbeY, one colour, at depth z (vs_probe: the vertex number alone) */
- (void)probe:(id<MTLRenderCommandEncoder>)e at:(int)k colour:(const float *)c depth:(float)z
{
	SceneProbe p = { { PROBE_X0, kProbeY[k][0], PROBE_X1, kProbeY[k][1] }, { c[0], c[1], c[2], 1 }, { z, 0, 0, 0 },
	    { 0, 0, 0, 0 } };

	[e setVertexBytes:&p length:sizeof(p) atIndex:1];
	[e setFragmentBytes:&p.colour length:sizeof(p.colour) atIndex:5];
	[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}

/*
 * (build 38) The known answers, first in the opaque pass (before any draw binds the frame's ring at buffer 1), with the
 * colour from a fragment-stage constant (build 39: buffer 5; build 38's half4 [[flat]] varying came out wrong), with the
 * train's state -- Greater with writes, the stencil set to 1 (the halos' test) -- and no culling: A at 0.5 then a
 * patch behind it at 0.25, which must not show; B at 0.5 then one in front at 0.75, which must; C through the vertex
 * descriptor; D through the instance buffer. The sky, last at depth 0, must cover none of them.
 */
- (void)probes:(id<MTLRenderCommandEncoder>)e
{
	static const float other[3] = { 0.125f, 0.5f, 0.25f };
	SceneProbe p = { { 0, 0, 0, 0 }, { kProbeWant[2][0], kProbeWant[2][1], kProbeWant[2][2], 1 }, { 0.5f, 0, 0, 0 },
	    { 0, 0, 0, 0 } };

	[e setDepthStencilState:_dsTrain];
	[e setStencilReferenceValue:1];
	[e setCullMode:MTLCullModeNone];
	[e setRenderPipelineState:_pProbe];
	[self probe:e at:0 colour:kProbeWant[0] depth:0.5f];
	[self probe:e at:0 colour:other depth:0.25f];
	[self probe:e at:1 colour:kProbeWant[0] depth:0.5f];
	[self probe:e at:1 colour:kProbeWant[1] depth:0.75f];
	[e setRenderPipelineState:_pProbeVD];
	[e setVertexBytes:&p length:sizeof(p) atIndex:1];
	[e setFragmentBytes:&p.colour length:sizeof(p.colour) atIndex:5];
	[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_probeQuad.count indexType:MTLIndexTypeUInt32
	    indexBuffer:_indices indexBufferOffset:_probeQuad.first * sizeof(uint32_t) instanceCount:1];
	p.colour = (simd_float4){ kProbeWant[3][0], kProbeWant[3][1], kProbeWant[3][2], 1 };
	p.info.x = PROBE_INSTANCE;
	[e setRenderPipelineState:_pProbeInst];
	[e setVertexBytes:&p length:sizeof(p) atIndex:1];
	[e setFragmentBytes:&p.colour length:sizeof(p.colour) atIndex:5];
	[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_unitQuad.count indexType:MTLIndexTypeUInt32
	    indexBuffer:_indices indexBufferOffset:_unitQuad.first * sizeof(uint32_t) instanceCount:1];
}

- (void)encodeTransparent:(id<MTLCommandBuffer>)b slot:(unsigned)slot
{
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> e;
	BOOL bound = NO;
	const NSUInteger sx = (NSUInteger)ceil((1 - 0.82) / 2 * _rw);    /* (the probes' column left out) */

	if (_resolveOpaque) {
		return;
	}
	p.colorAttachments[0].texture = _msaaColour;
	p.colorAttachments[0].resolveTexture = _hdr;
	p.colorAttachments[0].loadAction = MTLLoadActionLoad;
	p.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	p.depthAttachment.texture = _msaaDepth;
	p.depthAttachment.loadAction = MTLLoadActionLoad;
	p.depthAttachment.storeAction = MTLStoreActionDontCare;
	p.stencilAttachment.texture = _msaaDepth;
	p.stencilAttachment.loadAction = MTLLoadActionLoad;
	p.stencilAttachment.storeAction = MTLStoreActionDontCare;
	e = [b renderCommandEncoderWithDescriptor:p];
	e.label = @"scene.transparent";
	if (VIEW_DEBUG(_view)) {
		/* (the debug views: the samples loaded and resolved, nothing drawn over them) */
		[e endEncoding];
		return;
	}
	[self bindWorld:e slot:slot];
	[e setScissorRect:(MTLScissorRect){ sx, 0, _rw - sx, _rh }];
	[e setRenderPipelineState:_pGlass];
	[e setDepthStencilState:_dsTransparent];
	[self cars:e cascade:0 outline:0 glass:YES slot:slot bound:&bound];
	/* the lamps' glow, not over the train */
	[e setRenderPipelineState:_pHalo];
	[e setDepthStencilState:_dsHalo];
	[e setStencilReferenceValue:1];
	[e setCullMode:MTLCullModeNone];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:SCENE_LIGHTS];
	/* dust, then sparks: instanced quads, from the kernel's buffer */
	[e setDepthStencilState:_dsTransparent];
	[e setVertexBuffer:_particles[slot] offset:0 atIndex:3];
	[e setRenderPipelineState:_pSmoke];
	[self drawParticles:e first:0 count:SCENE_DUST slot:slot bound:&bound];
	[e setRenderPipelineState:_pSpark];
	[self drawParticles:e first:SCENE_DUST count:SCENE_PARTICLES - SCENE_DUST slot:slot bound:&bound];
	[e endEncoding];
}

- (void)drawParticles:(id<MTLRenderCommandEncoder>)e first:(unsigned)first count:(unsigned)count slot:(unsigned)slot
    bound:(BOOL *)bound
{
	ScenePerDraw d;
	NSUInteger off;

	if (_drawUsed >= SCENE_DRAWS_MAX) {
		return;
	}
	memset(&d, 0, sizeof(d));
	d.drawInfo = (simd_int4){ (int)first, 0, 0, 0 };
	off = (NSUInteger)_drawUsed++ * SCENE_DRAW_SLOT;
	memcpy((uint8_t *)_draws[slot].contents + off, &d, sizeof(d));
	if (!*bound) {
		[e setVertexBuffer:_draws[slot] offset:off atIndex:1];
		*bound = YES;
	} else {
		[e setVertexBufferOffset:off atIndex:1];
	}
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:count];
}

- (void)encodeBloom:(id<MTLCommandBuffer>)b
{
	if (_view != VIEW_FINAL && _view != VIEW_POST) {
		return;         /* (a view shows a buffer as it is: no post) */
	}
	[self blit:b into:_down[0] pipe:_pPrefilter from:_hdr and:nil params:(simd_float4){ 1.0f, 0.5f, 60000, 0 }
	    label:@"scene.bloom.prefilter"];
	for (int i = 1; i < SCENE_BLOOM; i++) {
		[self blit:b into:_temp[i] pipe:_pBlur from:_down[i - 1] and:nil params:(simd_float4){ 1.0f / _temp[i].width, 0, 0, 0 }
		    label:@"scene.bloom.down.h"];
		[self blit:b into:_down[i] pipe:_pBlur from:_temp[i] and:nil params:(simd_float4){ 0, 1.0f / _down[i].height, 0, 0 }
		    label:@"scene.bloom.down.v"];
	}
	for (int i = SCENE_BLOOM - 2; i >= 0; i--) {
		[self blit:b into:_up[i] pipe:_pUpsample from:_down[i] and:i == SCENE_BLOOM - 2 ? _down[i + 1] : _up[i + 1]
		    params:(simd_float4){ 0.7f, 0, 0, 0 } label:@"scene.bloom.up"];
	}
}

- (void)encodePost:(id<MTLCommandBuffer>)b
{
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> e;
	/* (exposure, bloom, vignette, the LUT's size); the switches: the LUT, the tonemap (build 39: ?bloom=off and the rest) */
	const simd_float4 params = { 1.0f, _bloomOff ? 0 : 0.6f, _vignetteOff ? 0 : 0.35f, SCENE_LUT }, tint = { 1.0f, 0.95f, 0.9f, 1 };
	const simd_float4 switches = { _lutOff ? 0 : 1, _tonemapOff ? 0 : 1, 0, 0 };

	if (_view != VIEW_FINAL && _view != VIEW_POST) {
		return;
	}
	p.colorAttachments[0].texture = _ldr;
	p.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	p.colorAttachments[0].storeAction = MTLStoreActionStore;
	e = [b renderCommandEncoderWithDescriptor:p];
	e.label = @"scene.post";
	[e setRenderPipelineState:_pUber];
	[e setFragmentTexture:_hdr atIndex:0];
	[e setFragmentTexture:_up[0] atIndex:1];
	[e setFragmentTexture:_tLut atIndex:2];
	[e setFragmentSamplerState:_sClamp atIndex:1];
	[e setFragmentBytes:&params length:sizeof(params) atIndex:0];
	[e setFragmentBytes:&tint length:sizeof(tint) atIndex:1];
	[e setFragmentBytes:&switches length:sizeof(switches) atIndex:2];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
}

- (void)encodeGroup:(int)group into:(id<MTLCommandBuffer>)b slot:(unsigned)slot
{
	switch (group) {
	case 0:
		[self encodeShadow:b slot:slot];
		break;
	case 1:
		[self encodeOpaque:b slot:slot];
		break;
	case 2:
		[self encodeTransparent:b slot:slot];
		break;
	case 3:
		[self encodeBloom:b];
		break;
	default:
		[self encodePost:b];
		break;
	}
}

/* FXAA and the upscale into target (the drawable, or the capture's texture), the UI over it */
- (void)encodeFinal:(id<MTLCommandBuffer>)b into:(id<MTLTexture>)target slot:(unsigned)slot label:(NSString *)label
{
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> e;
	const simd_float4 params = { 1.0f / _rw, 1.0f / _rh, 8, 1.0f / 8 }, screen = { _sw, _sh, 1.0f / _sw, 1.0f / _sh };

	p.colorAttachments[0].texture = target;
	p.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	p.colorAttachments[0].storeAction = MTLStoreActionStore;
	e = [b renderCommandEncoderWithDescriptor:p];
	e.label = label;
	if (_view == VIEW_FINAL && !_fxaaOff) {
		[e setRenderPipelineState:_pFinal];
		[e setFragmentTexture:_ldr atIndex:0];
		[e setFragmentSamplerState:_sClamp atIndex:1];
		[e setFragmentBytes:&params length:sizeof(params) atIndex:0];
	} else {
		/* (a view: the resolved scene, the shadow atlas, or the post pass's output before FXAA, as it is) */
		const simd_int4 mode = { _view == VIEW_SHADOW ? 1 : _view == VIEW_HDR ? 2 : 0, 0, 0, 0 };

		[e setRenderPipelineState:_pView];
		[e setFragmentTexture:_view == VIEW_POST || _view == VIEW_FINAL ? _ldr : _hdr atIndex:0];
		[e setFragmentTexture:_shadow atIndex:1];
		[e setFragmentSamplerState:_sPoint atIndex:0];
		[e setFragmentSamplerState:_sClamp atIndex:1];
		[e setFragmentBytes:&mode length:sizeof(mode) atIndex:0];
	}
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e setRenderPipelineState:_pUI];
	[e setVertexBuffer:_ui[slot] offset:0 atIndex:0];
	[e setVertexBytes:&screen length:sizeof(screen) atIndex:1];
	[e setFragmentTexture:_tFont atIndex:0];
	[e setFragmentSamplerState:_sPoint atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:_uiCount[slot]];
	[e endEncoding];
}

#pragma mark (build 39) known answers outside the scene

/* a positive value exact in an unsigned small float of mbits of mantissa (5 of exponent), its bits; 0 for 0 */
static uint32_t
small_float_bits(float v, unsigned mbits)
{
	int e;
	float m;

	if (!(v > 0)) {
		return 0;
	}
	m = frexpf(v, &e);
	return (uint32_t)((e - 1 + 15) << mbits) | (uint32_t)lrintf((2 * m - 1) * (float)(1u << mbits));
}

static float
aces_fitted(float x)
{
	float y = (x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f);

	return fminf(fmaxf(y, 0), 1);
}

static uint8_t
srgb_byte(float v)
{
	v = fminf(fmaxf(v, 0), 1);
	v = v <= 0.0031308f ? 12.92f * v : 1.055f * powf(v, 1 / 2.4f) - 0.055f;
	return u8(v * 255);
}

static NSString *
f3(const float *c)
{
	return [NSString stringWithFormat:@"%.4g %.4g %.4g", c[0], c[1], c[2]];
}

/* the LUT's texel (r, g, b) as this application put it in */
- (void)lutTexel:(const unsigned *)t into:(float *)c
{
	const __fp16 *h = (const __fp16 *)_lutData.bytes + (((size_t)t[2] * SCENE_LUT + t[1]) * SCENE_LUT + t[0]) * 4;

	for (int k = 0; k < 4; k++) {
		c[k] = (float)h[k];
	}
}

/* the LUT's trilinear filter at c (each 0..1; its texel space is c x 31), as the uber pass samples it */
- (void)lutAt:(const float *)c into:(float *)out
{
	unsigned i0[3], i1[3];
	float f[3];

	for (int k = 0; k < 3; k++) {
		float t = fminf(fmaxf(c[k], 0), 1) * (SCENE_LUT - 1);

		i0[k] = MIN((unsigned)floorf(t), (unsigned)SCENE_LUT - 1);
		i1[k] = MIN(i0[k] + 1, (unsigned)SCENE_LUT - 1);
		f[k] = t - (float)i0[k];
		out[k] = 0;
	}
	for (int corner = 0; corner < 8; corner++) {
		unsigned t[3] = { corner & 1 ? i1[0] : i0[0], corner & 2 ? i1[1] : i0[1], corner & 4 ? i1[2] : i0[2] };
		float w = (corner & 1 ? f[0] : 1 - f[0]) * (corner & 2 ? f[1] : 1 - f[1]) * (corner & 4 ? f[2] : 1 - f[2]);
		float texel[4];

		[self lutTexel:t into:texel];
		for (int k = 0; k < 3; k++) {
			out[k] += w * texel[k];
		}
	}
}

/* (build 40) what piece p of the uber pass should write for known colour i (pixel i of 8), linear RGBA: bloom 0 and
   no vignette in the whole passes, the vignette alone at 0.35, the bloom texture kUberBloom */
- (void)piece:(int)p colour:(int)i into:(float *)w
{
	const float *in = kUberIn[i];
	const char *fs = kUberPieces[p].fs;
	float c[3];

	w[3] = 1;
	for (int k = 0; k < 3; k++) {
		c[k] = in[k];
	}
	if (strcmp(fs, "fs_uber") == 0 || strcmp(fs, "fs_kv_nolut") == 0 || strcmp(fs, "fs_kv_aces") == 0) {
		for (int k = 0; k < 3; k++) {
			c[k] = aces_fitted(in[k]);
		}
		if (strcmp(fs, "fs_uber") == 0) {
			float l[3];

			[self lutAt:c into:l];
			memcpy(c, l, sizeof(c));
		}
		if (strcmp(fs, "fs_kv_aces") != 0) {
			w[3] = sqrtf(fmaxf(c[0], 0)) * 0.299f + sqrtf(fmaxf(c[1], 0)) * 0.587f + sqrtf(fmaxf(c[2], 0)) * 0.114f;
		}
	} else if (strcmp(fs, "fs_kv_const") == 0 || strcmp(fs, "fs_trivial") == 0) {
		memcpy(c, kKnownColour, sizeof(c));
	} else if (strcmp(fs, "fs_kv_vig") == 0) {
		float v = (i + 0.5f) / UBER_PROBES - 0.5f, f = fminf(fmaxf(1 - 0.35f * v * v * 2, 0), 1);

		c[0] = c[1] = c[2] = f;
	} else if (strcmp(fs, "fs_kv_bloom") == 0) {
		memcpy(c, kUberBloom, sizeof(c));
	} else if (strcmp(fs, "fs_kv_lut") == 0) {
		[self lutAt:in into:c];
	} else if (strcmp(fs, "fs_prefilter") == 0) {
		/* four taps a texel apart (the edge's texel at the ends), then the threshold 1 with a knee of 0.5 */
		const float *l = kUberIn[i > 0 ? i - 1 : 0], *r = kUberIn[i < UBER_PROBES - 1 ? i + 1 : i];
		float br, soft, contrib;

		for (int k = 0; k < 3; k++) {
			c[k] = (l[k] + r[k]) * 0.5f;
		}
		br = fmaxf(c[0], fmaxf(c[1], c[2]));
		soft = fminf(fmaxf(br - 1 + 0.5f, 0), 1);
		soft = soft * soft / (4 * 0.5f + 1e-4f);
		contrib = fmaxf(soft, br - 1) / fmaxf(br, 1e-4f);
		for (int k = 0; k < 3; k++) {
			c[k] *= contrib;
		}
	} else if (strcmp(fs, "fs_kv_size") == 0) {
		c[0] = UBER_PROBES / 16.0f;
		c[1] = 1 / 16.0f;
		c[2] = 0;
	}
	memcpy(w, c, sizeof(c));
}
- (void)known:(BOOL)right line:(NSString *)line
{
	[_knownLines addObject:line];
	_knownWrong += !right;
}

/*
 * Once before the frames, in a command buffer of their own, each against arithmetic done here: the LUT's texels read,
 * sampled nearest and linear at their centres (a kernel), sampled linear in a fragment shader; one colour by five
 * paths into an RGBA16Float and an RG11B10Float pixel (exact in both); the uber pass itself on eight known colours
 * with the LUT and without it (within 3 of 255 in sRGB). Lines into _knownLines; _knownWrong how many are wrong.
 */
- (void)knownAnswers
{
	id<MTLCommandBuffer> b = [_queue commandBuffer];
	id<MTLBuffer> coords = [_dev newBufferWithLength:LUT_PROBES * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> lutOut = [_dev newBufferWithLength:LUT_PROBES * 3 * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> lutFrag = [_dev newBufferWithLength:LUT_PROBES * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> paths[2], rowOut[UBER_ROWS][UBER_FORMATS];
	id<MTLTexture> lutTarget = [self target:MTLPixelFormatRGBA32Float width:LUT_PROBES height:1 samples:1
	    usage:MTLTextureUsageRenderTarget];
	id<MTLTexture> pathTarget[2], rowTarget[UBER_ROWS][UBER_FORMATS], uberIn, bloomIn;
	const MTLPixelFormat pathFormat[2] = { MTLPixelFormatRGBA16Float, MTLPixelFormatRG11B10Float };
	const unsigned pathBytes[2] = { 8, 4 };
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	__block MTLCommandBufferStatus status = MTLCommandBufferStatusNotEnqueued;
	uint32_t *cw = coords.contents;

	_knownLines = [NSMutableArray array];
	_knownWrong = 0;
	b.label = @"scene.known";
	for (int i = 0; i < LUT_PROBES; i++) {
		cw[i * 4] = kLutProbe[i][0];
		cw[i * 4 + 1] = kLutProbe[i][1];
		cw[i * 4 + 2] = kLutProbe[i][2];
		cw[i * 4 + 3] = 0;
	}
	/* the LUT: a kernel, then a fragment shader */
	{
		id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

		c.label = @"scene.known.lut";
		[c setComputePipelineState:_kLutProbe];
		[c setTexture:_tLut atIndex:0];
		[c setTexture:_tLut atIndex:1];
		[c setBuffer:coords offset:0 atIndex:0];
		[c setBuffer:lutOut offset:0 atIndex:1];
		[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(LUT_PROBES, 1, 1)];
		[c endEncoding];
	}
	{
		MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLRenderCommandEncoder> e;

		p.colorAttachments[0].texture = lutTarget;
		p.colorAttachments[0].loadAction = MTLLoadActionClear;
		p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
		p.colorAttachments[0].storeAction = MTLStoreActionStore;
		e = [b renderCommandEncoderWithDescriptor:p];
		e.label = @"scene.known.lut.fragment";
		[e setRenderPipelineState:_pLutFrag];
		[e setFragmentTexture:_tLut atIndex:0];
		[e setFragmentBuffer:coords offset:0 atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
	}
	/* one colour by five paths, a pixel each, into the two formats */
	for (int f = 0; f < 2; f++) {
		MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLRenderCommandEncoder> e;

		pathTarget[f] = [self target:pathFormat[f] width:8 height:1 samples:1 usage:MTLTextureUsageRenderTarget];
		paths[f] = [_dev newBufferWithLength:8 * pathBytes[f] options:MTLResourceStorageModeShared];
		p.colorAttachments[0].texture = pathTarget[f];
		p.colorAttachments[0].loadAction = MTLLoadActionClear;
		p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
		p.colorAttachments[0].storeAction = MTLStoreActionStore;
		e = [b renderCommandEncoderWithDescriptor:p];
		e.label = @"scene.known.paths";
		for (int k = 0; k < KNOWN_PATHS; k++) {
			SceneProbe q = { { -1 + 2.0f * k / 8, -1, -1 + 2.0f * (k + 1) / 8, 1 },
			    { kKnownColour[0], kKnownColour[1], kKnownColour[2], kKnownColour[3] }, { 0.5f, 0, 0, 0 }, { 0, 0, 0, 0 } };

			[e setRenderPipelineState:_pKnown[k][f]];
			[e setVertexBytes:&q length:sizeof(q) atIndex:1];
			[e setFragmentBytes:&q.colour length:sizeof(q.colour) atIndex:5];
			[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
		}
		[e endEncoding];
	}
	/* (build 40) the uber pass and its pieces on known input: 8 colours exact in RG11B10Float, a bloom texel of its own
	   (the whole passes add none of it), into three formats -- the target not loaded (as the scene's pass), and the
	   whole pass and a one-line constant once more with the target cleared first */
	{
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float
		    width:UBER_PROBES height:1 mipmapped:NO];
		uint32_t words[UBER_PROBES], bloomWord;

		d.usage = MTLTextureUsageShaderRead;
		uberIn = [_dev newTextureWithDescriptor:d];
		d.width = 1;
		bloomIn = [_dev newTextureWithDescriptor:d];
		for (int i = 0; i < UBER_PROBES; i++) {
			words[i] = small_float_bits(kUberIn[i][0], 6) | small_float_bits(kUberIn[i][1], 6) << 11 |
			    small_float_bits(kUberIn[i][2], 5) << 22;
		}
		bloomWord = small_float_bits(kUberBloom[0], 6) | small_float_bits(kUberBloom[1], 6) << 11 |
		    small_float_bits(kUberBloom[2], 5) << 22;
		[uberIn replaceRegion:MTLRegionMake2D(0, 0, UBER_PROBES, 1) mipmapLevel:0 withBytes:words
		    bytesPerRow:sizeof(words)];
		[bloomIn replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&bloomWord bytesPerRow:4];
	}
	for (int row = 0; row < UBER_ROWS; row++) {
		const int piece = uber_row_piece(row);
		const BOOL vignette = strcmp(kUberPieces[piece].fs, "fs_kv_vig") == 0;
		const BOOL blur = strcmp(kUberPieces[piece].fs, "fs_blur") == 0, pre = strcmp(kUberPieces[piece].fs, "fs_prefilter") == 0;
		const simd_float4 params = pre ? (simd_float4){ 1, 0.5f, 60000, 0 } : blur ? (simd_float4){ 0, 0, 0, 0 } :
		    (simd_float4){ 1, 0, vignette ? 0.35f : 0, SCENE_LUT };
		const simd_float4 tint = { 1, 1, 1, 1 }, switches = { 1, 1, 0, 0 };

		for (int f = 0; f < UBER_FORMATS; f++) {
			MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLRenderCommandEncoder> e;

			rowTarget[row][f] = [self target:kUberFormat[f] width:UBER_PROBES height:1 samples:1
			    usage:MTLTextureUsageRenderTarget];
			rowOut[row][f] = [_dev newBufferWithLength:UBER_PROBES * 8 options:MTLResourceStorageModeShared];
			p.colorAttachments[0].texture = rowTarget[row][f];
			p.colorAttachments[0].loadAction = uber_row_cleared(row) ? MTLLoadActionClear : MTLLoadActionDontCare;
			p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
			p.colorAttachments[0].storeAction = MTLStoreActionStore;
			e = [b renderCommandEncoderWithDescriptor:p];
			e.label = [NSString stringWithFormat:@"scene.known.%s", kUberPieces[piece].fs];
			[e setRenderPipelineState:_pPiece[piece][f]];
			[e setFragmentTexture:uberIn atIndex:0];
			[e setFragmentTexture:bloomIn atIndex:1];
			[e setFragmentTexture:_tLut atIndex:2];
			[e setFragmentSamplerState:_sClamp atIndex:1];
			[e setFragmentBytes:&params length:sizeof(params) atIndex:0];
			[e setFragmentBytes:&tint length:sizeof(tint) atIndex:1];
			[e setFragmentBytes:&switches length:sizeof(switches) atIndex:2];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
		}
	}	{
		id<MTLBlitCommandEncoder> blit = [b blitCommandEncoder];

		blit.label = @"scene.known.readback";
		[blit copyFromTexture:lutTarget sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		    sourceSize:MTLSizeMake(LUT_PROBES, 1, 1) toBuffer:lutFrag destinationOffset:0
		    destinationBytesPerRow:LUT_PROBES * 16 destinationBytesPerImage:LUT_PROBES * 16];
		for (int f = 0; f < 2; f++) {
			[blit copyFromTexture:pathTarget[f] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
			    sourceSize:MTLSizeMake(8, 1, 1) toBuffer:paths[f] destinationOffset:0
			    destinationBytesPerRow:8 * pathBytes[f] destinationBytesPerImage:8 * pathBytes[f]];
		}
		for (int row = 0; row < UBER_ROWS; row++) {
			for (int f = 0; f < UBER_FORMATS; f++) {
				const NSUInteger bpp = f == 2 ? 8 : 4;

				[blit copyFromTexture:rowTarget[row][f] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
				    sourceSize:MTLSizeMake(UBER_PROBES, 1, 1) toBuffer:rowOut[row][f] destinationOffset:0
				    destinationBytesPerRow:UBER_PROBES * bpp destinationBytesPerImage:UBER_PROBES * bpp];
			}
		}
		[blit endEncoding];
	}
	[b addCompletedHandler:^(id<MTLCommandBuffer> cb) {
		status = cb.status;
		dispatch_semaphore_signal(done);
	}];
	[b commit];
	if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SCENE_STUCK_S * NSEC_PER_SEC))) != 0 ||
	    status != MTLCommandBufferStatusCompleted) {
		[self known:NO line:[NSString stringWithFormat:@"known answers: their command buffer %@",
		    status == MTLCommandBufferStatusNotEnqueued ? @"not back in 10 s" : [NSString stringWithFormat:@"ended with "
		    "status %ld", (long)status]]];
		return;
	}

	/* the LUT */
	{
		const float *k = lutOut.contents, *fr = lutFrag.contents;
		NSMutableString *line = [NSMutableString stringWithFormat:@"known: the LUT (%d^3 RGBA16Float, 3D) at %d texels:",
		    SCENE_LUT, LUT_PROBES];
		const char *how[4] = { "read", "sampled nearest", "sampled linear at the centre",
		    ("sampled linear in a fragment shader") };
		BOOL all = YES;

		for (int m = 0; m < 4; m++) {
			int bad = 0, first = -1;
			float got[4] = { 0 }, want[4] = { 0 };

			for (int i = 0; i < LUT_PROBES; i++) {
				const float *g = m < 3 ? k + (i * 3 + m) * 4 : fr + i * 4;
				float w[4];

				[self lutTexel:kLutProbe[i] into:w];
				for (int c = 0; c < 4; c++) {
					BOOL off = m < 2 ? g[c] != w[c] : fabsf(g[c] - w[c]) > 2e-3f;

					if (off) {
						if (bad++ == 0) {
							first = i;
							memcpy(got, g, sizeof(got));
							memcpy(want, w, sizeof(want));
						}
						break;
					}
				}
			}
			if (bad == 0) {
				[line appendFormat:@" %s right;", how[m]];
			} else {
				all = NO;
				[line appendFormat:@" %s WRONG at %d of %d (the first, texel %u %u %u: %@, want %@);", how[m], bad,
				    LUT_PROBES, kLutProbe[first][0], kLutProbe[first][1], kLutProbe[first][2], f3(got), f3(want)];
			}
		}
		[self known:all line:line];
	}
	/* the colour paths */
	for (int f = 0; f < 2; f++) {
		NSMutableString *line = [NSMutableString stringWithFormat:@"known: %@ by five paths into %s:", f3(kKnownColour),
		    f == 0 ? "RGBA16Float" : "RG11B10Float"];
		BOOL all = YES;

		for (int k = 0; k < KNOWN_PATHS; k++) {
			float got[4] = { 0, 0, 0, 1 };

			if (f == 0) {
				const __fp16 *h = (const __fp16 *)paths[0].contents + k * 4;

				for (int c = 0; c < 4; c++) {
					got[c] = (float)h[c];
				}
			} else {
				rg11b10(((const uint32_t *)paths[1].contents)[k], got);
			}
			BOOL right = got[0] == kKnownColour[0] && got[1] == kKnownColour[1] && got[2] == kKnownColour[2] &&
			    (f == 1 || got[3] == kKnownColour[3]);

			all &= right;
			[line appendFormat:@" %s %@;", kKnownPaths[k].what, right ? @"right" : [NSString stringWithFormat:@"WRONG "
			    "(%@%@)", f3(got), f == 0 ? [NSString stringWithFormat:@" %.4g", got[3]] : @""]];
		}
		[self known:all line:line];
	}
	/* the uber pass and its pieces: a line a format, each row right or the first pixel it got wrong */
	for (int f = 0; f < UBER_FORMATS; f++) {
		NSMutableString *line = [NSMutableString stringWithFormat:@"known: the uber pass's pieces into %s on %d colours:",
		    kUberFormatName[f], UBER_PROBES];
		BOOL all = YES;

		for (int row = 0; row < UBER_ROWS; row++) {
			const int piece = uber_row_piece(row);
			int bad = -1;
			float got[4] = { 0 }, want[4] = { 0 };

			for (int i = 0; i < UBER_PROBES && bad < 0; i++) {
				float w[4], g[4];
				BOOL off = NO;

				[self piece:piece colour:i into:w];
				if (f == 2) {
					const __fp16 *h = (const __fp16 *)rowOut[row][f].contents + i * 4;

					for (int c = 0; c < 4; c++) {
						g[c] = (float)h[c];
						off |= fabsf(g[c] - w[c]) > 0.004f + 0.004f * fabsf(w[c]);
					}
				} else {
					const uint8_t *px = (const uint8_t *)rowOut[row][f].contents + i * 4;

					for (int c = 0; c < 4; c++) {
						uint8_t want8 = f == 0 && c < 3 ? srgb_byte(w[c]) : u8(fminf(fmaxf(w[c], 0), 1) * 255);

						g[c] = px[c];
						w[c] = want8;
						off |= abs((int)px[c] - (int)want8) > 3;
					}
				}
				if (off) {
					bad = i;
					memcpy(got, g, sizeof(got));
					memcpy(want, w, sizeof(want));
				}
			}
			all &= bad < 0;
			[line appendFormat:@" %s%s %@;", kUberPieces[piece].what, uber_row_cleared(row) ? ", the target cleared first" :
			    "", bad < 0 ? @"right" : [NSString stringWithFormat:@"WRONG (colour %@ -> %@ %.4g, want %@ %.4g)",
			    f3(kUberIn[bad]), f3(got), got[3], f3(want), want[3]]];
		}
		[self known:all line:line];
	}
}
@end

#pragma mark a run: its frames, what they took, the checked pictures

@interface SceneRun : NSObject {
@public
	SceneRenderer *_r;
	CAMetalLayer *_layer;
	double _seconds;
	int _cbs;                               /* command buffers a frame: 6 (one a part), 2, 1 */
	BOOL _stuck;
	SceneFrame *_rec;
	unsigned _recCount, _recRoom, _seq;
	dispatch_semaphore_t _slots;
	dispatch_queue_t _hashQueue;
	double _began, _measuredEnd;
	/* (under @synchronized (self)) */
	unsigned _completed, _errors, _slow;
	double _worst;
	NSString *_firstError;
	uint64_t _hashFinal[SCENE_CHECKS][2], _hashScene[SCENE_CHECKS][2];     /* [check][0 in the run, 1 drawn again] */
	BOOL _have[SCENE_CHECKS][2];
	NSData *_thumb[SCENE_CHECKS];
	unsigned _thumbW, _thumbH;
	/* (build 38) the known answers of each readback, and the resolved scene's thumbnail and numbers */
	NSString *_probeText[SCENE_CHECKS][2];
	BOOL _probeRight[SCENE_CHECKS][2];
	NSData *_hdrThumb[SCENE_CHECKS];
	NSString *_hdrStats[SCENE_CHECKS];
	unsigned _hdrThumbH;
	/* (build 39) the post pass's output (before FXAA) and the bloom it added */
	NSData *_postThumb[SCENE_CHECKS];
	NSString *_postStats[SCENE_CHECKS];
}
@end

@implementation SceneRun

- (instancetype)initWithRenderer:(SceneRenderer *)r layer:(CAMetalLayer *)layer seconds:(double)seconds cbs:(int)cbs
{
	if ((self = [super init]) != nil) {
		_r = r;
		_layer = layer;
		_seconds = seconds;
		_cbs = cbs;
		_recRoom = (unsigned)((SCENE_WARMUP + seconds) * SCENE_FPS_ROOM) + 16 + SCENE_CHECKS;
		_rec = calloc(_recRoom, sizeof(*_rec));
		/* (made at 0 and given its slots after: a semaphore made with a count traps in libdispatch when it goes away
		 * below it -- build 35's metal.stress) */
		_slots = dispatch_semaphore_create(0);
		for (int i = 0; i < SCENE_IN_FLIGHT; i++) {
			dispatch_semaphore_signal(_slots);
		}
		_hashQueue = dispatch_queue_create("scene.hash", DISPATCH_QUEUE_SERIAL);
		_thumbW = 64;
		_thumbH = (unsigned)lround(64.0 * r->_sh / r->_sw);
		_hdrThumbH = (unsigned)lround(64.0 * r->_rh / r->_rw);
	}
	return self;
}

- (void)dealloc
{
	free(_rec);
}

/* b committed, its completion written into rec (group g's GPU time, the longest, an error); the frame's last gives its
   slot back */
- (void)commit:(id<MTLCommandBuffer>)b group:(int)g record:(SceneFrame *)rec last:(BOOL)last
{
	dispatch_semaphore_t slots = _slots;
	CFTimeInterval at = CACurrentMediaTime();

	[b addCompletedHandler:^(id<MTLCommandBuffer> done) {
		double took = CACurrentMediaTime() - at, start = done.GPUStartTime, end = done.GPUEndTime;

		rec->gpu[g] = start > 0 && end >= start ? end - start : -1;
		rec->gs[g] = start > 0 && end >= start ? start : 0;
		rec->ge[g] = start > 0 && end >= start ? end : 0;
		@synchronized (self) {
			self->_completed++;
			rec->longest = fmax(rec->longest, took);
			self->_worst = fmax(self->_worst, took);
			self->_slow += took > SCENE_SLOW_S;
			if (done.status != MTLCommandBufferStatusCompleted) {
				self->_errors++;
				if (rec->status == 0) {
					rec->status = (int)done.status;
				}
				if (self->_firstError == nil) {
					self->_firstError = [NSString stringWithFormat:@"%@ (frame %u): status %ld%@", done.label, rec->frame,
					    (long)done.status, done.error != nil ? [NSString stringWithFormat:@": %@",
					    done.error.localizedDescription] : @""];
				}
			}
		}
		if (last) {
			dispatch_semaphore_signal(slots);
		}
	}];
	[b commit];
}

/* the readback of a checked frame, once its command buffer is done: hashed, and (the first, or the drawn-again one) a
   thumbnail of the final picture, a box average of each 64th */
- (void)checked:(int)check again:(BOOL)again final:(id<MTLBuffer>)fin scene:(id<MTLBuffer>)scene
    post:(id<MTLBuffer>)post bloom:(id<MTLBuffer>)bloom status:(MTLCommandBufferStatus)status
{
	dispatch_async(_hashQueue, ^{
		uint64_t hf = fnv1a64(fin.contents, fin.length), hs = fnv1a64(scene.contents, scene.length);
		NSData *thumb = nil;

		if (again || self->_thumb[check] == nil) {
			const unsigned sw = self->_r->_sw, sh = self->_r->_sh, tw = self->_thumbW, th = self->_thumbH;
			NSMutableData *t = [NSMutableData dataWithLength:tw * th * 4];
			const uint8_t *src = fin.contents;
			uint8_t *o = t.mutableBytes;

			for (unsigned y = 0; y < th; y++) {
				for (unsigned x = 0; x < tw; x++) {
					unsigned x0 = x * sw / tw, x1 = MAX(x0 + 1, (x + 1) * sw / tw), y0 = y * sh / th;
					unsigned y1 = MAX(y0 + 1, (y + 1) * sh / th), sum[3] = { 0, 0, 0 }, n = 0;

					for (unsigned yy = y0; yy < y1; yy++) {
						for (unsigned xx = x0; xx < x1; xx++, n++) {
							const uint8_t *p = src + ((size_t)yy * sw + xx) * 4;        /* BGRA */

							sum[0] += p[2];
							sum[1] += p[1];
							sum[2] += p[0];
						}
					}
					for (int c = 0; c < 3; c++) {
						o[(y * tw + x) * 4 + c] = (uint8_t)((sum[c] + n / 2) / n);
					}
					o[(y * tw + x) * 4 + 3] = 255;
				}
			}
			thumb = t;
		}

		/* (build 38) the resolved scene: the known answers, exactly; a thumbnail (x / (1 + x), sRGB); its numbers */
		const unsigned rw = self->_r->_rw, rh = self->_r->_rh;
		const uint32_t *words = scene.contents;
		NSMutableString *probes = [NSMutableString string];
		BOOL right = YES;

		for (int k = 0; k < PROBES; k++) {
			unsigned cx = (unsigned)(((PROBE_X0 + PROBE_X1) * 0.5f + 1) * 0.5f * rw);
			unsigned cy = (unsigned)((1 - (kProbeY[k][0] + kProbeY[k][1]) * 0.5f) * 0.5f * rh), bad = 0;
			float got[3] = { 0, 0, 0 };

			for (unsigned y = cy - 2; y <= cy + 2; y++) {
				for (unsigned x = cx - 2; x <= cx + 2; x++) {
					float c[3];

					rg11b10(words[(size_t)y * rw + x], c);
					if (c[0] != kProbeWant[k][0] || c[1] != kProbeWant[k][1] || c[2] != kProbeWant[k][2]) {
						if (bad++ == 0) {
							memcpy(got, c, sizeof(got));
						}
					}
				}
			}
			if (bad != 0) {
				right = NO;
				[probes appendFormat:@"%s%s WRONG: %u of 25 pixels at (%u, %u), the first %.4g %.4g %.4g, want %.4g "
				    "%.4g %.4g", probes.length != 0 ? "; " : "", kProbeWhat[k], bad, cx, cy, got[0], got[1], got[2],
				    kProbeWant[k][0], kProbeWant[k][1], kProbeWant[k][2]];
			}
		}
		if (right) {
			[probes appendString:@"the four known answers (A depth rejects, B depth passes, C vertex descriptor, D "
			    "instance buffer) right"];
		}

		const unsigned tw = self->_thumbW, th = self->_hdrThumbH;
		NSMutableData *hdrThumb = [NSMutableData dataWithLength:tw * th * 4];
		uint8_t *o = hdrThumb.mutableBytes;
		double mean[3] = { 0, 0, 0 }, lo[3] = { INFINITY, INFINITY, INFINITY }, hi[3] = { 0, 0, 0 };
		unsigned long nonfinite = 0, differ = 0;
		const uint32_t centre = words[(size_t)(rh / 2) * rw + rw / 2];

		for (size_t i = 0; i < (size_t)rw * rh; i++) {
			float c[3];

			rg11b10(words[i], c);
			differ += words[i] != centre;
			for (int ch = 0; ch < 3; ch++) {
				if (!isfinite(c[ch])) {
					nonfinite++;
					continue;
				}
				mean[ch] += c[ch];
				lo[ch] = fmin(lo[ch], c[ch]);
				hi[ch] = fmax(hi[ch], c[ch]);
			}
		}
		for (unsigned y = 0; y < th; y++) {
			for (unsigned x = 0; x < tw; x++) {
				unsigned x0 = x * rw / tw, x1 = MAX(x0 + 1, (x + 1) * rw / tw), y0 = y * rh / th;
				unsigned y1 = MAX(y0 + 1, (y + 1) * rh / th), n = 0;
				double sum[3] = { 0, 0, 0 };

				for (unsigned yy = y0; yy < y1; yy++) {
					for (unsigned xx = x0; xx < x1; xx++, n++) {
						float c[3];

						rg11b10(words[(size_t)yy * rw + xx], c);
						for (int ch = 0; ch < 3; ch++) {
							sum[ch] += isfinite(c[ch]) ? c[ch] : 0;
						}
					}
				}
				for (int ch = 0; ch < 3; ch++) {
					double v = sum[ch] / n;

					v = v / (1 + v);
					v = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055;
					o[(y * tw + x) * 4 + ch] = u8((float)(v * 255));
				}
				o[(y * tw + x) * 4 + 3] = 255;
			}
		}
		NSString *stats = [NSString stringWithFormat:@"the resolved scene: mean %.3f %.3f %.3f, min %.3g %.3g %.3g, max "
		    "%.3g %.3g %.3g, %lu not finite, %.1f%% of its pixels not the centre's", mean[0] / ((double)rw * rh),
		    mean[1] / ((double)rw * rh), mean[2] / ((double)rw * rh), lo[0], lo[1], lo[2], hi[0], hi[1], hi[2], nonfinite,
		    100.0 * differ / ((double)rw * rh)];

		/* (build 39) the post pass's output (RGBA8, sRGB bytes): a thumbnail and its range; the bloom it added */
		NSMutableData *postThumb = nil;
		NSString *postStats = nil;

		if (post != nil && bloom != nil) {
			const uint8_t *pp = post.contents;
			const uint32_t *bw = bloom.contents;
			const size_t bn = bloom.length / 4;
			uint8_t lo8[3] = { 255, 255, 255 }, hi8[3] = { 0, 0, 0 };
			double bmean[3] = { 0, 0, 0 }, bmax[3] = { 0, 0, 0 };

			postThumb = [NSMutableData dataWithLength:tw * th * 4];
			uint8_t *q = postThumb.mutableBytes;

			for (unsigned y = 0; y < th; y++) {
				for (unsigned x = 0; x < tw; x++) {
					unsigned x0 = x * rw / tw, x1 = MAX(x0 + 1, (x + 1) * rw / tw), y0 = y * rh / th;
					unsigned y1 = MAX(y0 + 1, (y + 1) * rh / th), n = 0, sum[3] = { 0, 0, 0 };

					for (unsigned yy = y0; yy < y1; yy++) {
						for (unsigned xx = x0; xx < x1; xx++, n++) {
							for (int ch = 0; ch < 3; ch++) {
								sum[ch] += pp[((size_t)yy * rw + xx) * 4 + ch];
							}
						}
					}
					for (int ch = 0; ch < 3; ch++) {
						q[(y * tw + x) * 4 + ch] = (uint8_t)((sum[ch] + n / 2) / n);
					}
					q[(y * tw + x) * 4 + 3] = 255;
				}
			}
			for (size_t i = 0; i < (size_t)rw * rh; i++) {
				for (int ch = 0; ch < 3; ch++) {
					lo8[ch] = MIN(lo8[ch], pp[i * 4 + ch]);
					hi8[ch] = MAX(hi8[ch], pp[i * 4 + ch]);
				}
			}
			for (size_t i = 0; i < bn; i++) {
				float c[3];

				rg11b10(bw[i], c);
				for (int ch = 0; ch < 3; ch++) {
					bmean[ch] += isfinite(c[ch]) ? c[ch] / (double)bn : 0;
					bmax[ch] = fmax(bmax[ch], isfinite(c[ch]) ? c[ch] : INFINITY);
				}
			}
			postStats = [NSString stringWithFormat:@"the post pass's output (sRGB bytes) from %u %u %u to %u %u %u; the bloom "
			    "it added (x 0.6): mean %.3f %.3f %.3f, max %.3g %.3g %.3g", lo8[0], lo8[1], lo8[2], hi8[0], hi8[1], hi8[2],
			    bmean[0], bmean[1], bmean[2], bmax[0], bmax[1], bmax[2]];
		}

		@synchronized (self) {
			if (thumb != nil && postThumb != nil) {
				self->_postThumb[check] = postThumb;
				self->_postStats[check] = postStats;
			}
			self->_hashFinal[check][again] = hf;
			self->_hashScene[check][again] = hs;
			self->_have[check][again] = status == MTLCommandBufferStatusCompleted;
			self->_probeText[check][again] = probes;
			self->_probeRight[check][again] = right;
			if (thumb != nil) {
				self->_thumb[check] = thumb;
				self->_hdrThumb[check] = hdrThumb;
				self->_hdrStats[check] = stats;
			}
		}
	});
}

/* frame `index`: its slot, its five groups (a command buffer each, or one for all), a drawable, the final (and, for a
   checked frame, the final again into a texture and both read back); NO when it could not be (hung, no room) */
- (BOOL)frame:(unsigned)index phase:(int)phase check:(int)check again:(BOOL)again
{
	SceneFrame *rec;
	CFTimeInterval t0, t1, t2;
	unsigned slot;

	if (_recCount >= _recRoom) {
		return NO;
	}
	rec = &_rec[_recCount];
	memset(rec, 0, sizeof(*rec));
	for (int g = 0; g < SCENE_GROUPS; g++) {
		rec->gpu[g] = -1;
	}
	rec->frame = index;
	rec->phase = (unsigned char)phase;
	rec->capture = check >= 0;
	rec->drawable = 1;
	g_frame = (sig_atomic_t)index;
	t0 = CACurrentMediaTime();
	if (dispatch_semaphore_wait(_slots, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SCENE_STUCK_S * NSEC_PER_SEC))) != 0) {
		_stuck = YES;
		return NO;
	}
	_recCount++;
	t1 = CACurrentMediaTime();
	rec->start = t1;
	rec->slot_wait = t1 - t0;
	slot = _seq++ % SCENE_IN_FLIGHT;
	@autoreleasepool {
		SceneRenderer *r = _r;
		id<MTLCommandBuffer> b = nil;
		id<CAMetalDrawable> drawable;
		id<MTLBuffer> fin = nil, scene = nil, post = nil, bloom = nil;

		[r prepare:slot frame:index];
		for (int g = 0; g < 5; g++) {
			if (b == nil) {
				b = [r->_queue commandBuffer];
				b.label = _cbs == 6 ? [NSString stringWithFormat:@"scene.%s %u", kGroupNames[g], index] :
				    [NSString stringWithFormat:@"scene.%s %u", _cbs == 2 ? "scene" : "frame", index];
			}
			[r encodeGroup:g into:b slot:slot];
			if (_cbs == 6) {
				[self commit:b group:g record:rec last:NO];
				b = nil;
			}
		}
		if (_cbs == 2) {
			[self commit:b group:0 record:rec last:NO];
			b = nil;
		}
		/* the drawable as late as a game takes it (cbs=1: into the same command buffer) */
		t2 = CACurrentMediaTime();
		drawable = [_layer nextDrawable];
		rec->drawable_wait = CACurrentMediaTime() - t2;
		if (b == nil) {
			b = [r->_queue commandBuffer];
			b.label = [NSString stringWithFormat:@"scene.final %u", index];
		}
		if (drawable != nil) {
			[r encodeFinal:b into:drawable.texture slot:slot label:@"scene.final"];
		} else {
			rec->drawable = 0;
		}
		if (check >= 0) {
			id<MTLBlitCommandEncoder> blit;

			[r encodeFinal:b into:r->_capture slot:slot label:@"scene.final.capture"];
			fin = [r->_dev newBufferWithLength:(NSUInteger)r->_sw * r->_sh * 4 options:MTLResourceStorageModeShared];
			scene = [r->_dev newBufferWithLength:(NSUInteger)r->_rw * r->_rh * 4 options:MTLResourceStorageModeShared];
			if (fin != nil && scene != nil) {
				blit = [b blitCommandEncoder];
				blit.label = @"scene.readback";
				[blit copyFromTexture:r->_capture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
				    sourceSize:MTLSizeMake(r->_sw, r->_sh, 1) toBuffer:fin destinationOffset:0
				    destinationBytesPerRow:r->_sw * 4 destinationBytesPerImage:(NSUInteger)r->_sw * r->_sh * 4];
				[blit copyFromTexture:r->_hdr sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
				    sourceSize:MTLSizeMake(r->_rw, r->_rh, 1) toBuffer:scene destinationOffset:0
				    destinationBytesPerRow:r->_rw * 4 destinationBytesPerImage:(NSUInteger)r->_rw * r->_rh * 4];
				/* (build 39) the post pass's output and the bloom it took in, where they were made */
				if (r->_view == VIEW_FINAL || r->_view == VIEW_POST) {
					const NSUInteger bw = r->_up[0].width, bh = r->_up[0].height;

					post = [r->_dev newBufferWithLength:(NSUInteger)r->_rw * r->_rh * 4 options:MTLResourceStorageModeShared];
					bloom = [r->_dev newBufferWithLength:bw * bh * 4 options:MTLResourceStorageModeShared];
					[blit copyFromTexture:r->_ldr sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
					    sourceSize:MTLSizeMake(r->_rw, r->_rh, 1) toBuffer:post destinationOffset:0
					    destinationBytesPerRow:r->_rw * 4 destinationBytesPerImage:(NSUInteger)r->_rw * r->_rh * 4];
					[blit copyFromTexture:r->_up[0] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
					    sourceSize:MTLSizeMake(bw, bh, 1) toBuffer:bloom destinationOffset:0 destinationBytesPerRow:bw * 4
					    destinationBytesPerImage:bw * bh * 4];
				}
				[blit endEncoding];
				[b addCompletedHandler:^(id<MTLCommandBuffer> done) {
					[self checked:check again:again final:fin scene:scene post:post bloom:bloom status:done.status];
				}];
			}
		}
		if (drawable != nil) {
			[drawable addPresentedHandler:^(id<MTLDrawable> shown) {
				/* (self named, to be kept alive: rec is its memory) */
				self->_rec[rec - self->_rec].presented = shown.presentedTime;
			}];
			[b presentDrawable:drawable];
		}
		[self commit:b group:_cbs == 1 ? 0 : SCENE_GROUPS - 1 record:rec last:YES];
		rec->present = CACurrentMediaTime();
		rec->encode = rec->present - t1 - rec->drawable_wait;
	}
	return YES;
}

/* every frame in flight back (10 s at most); its slots given back if asked (not at the very end: the semaphore must end
   where it began) */
- (BOOL)drain:(BOOL)giveBack
{
	unsigned taken = 0;

	for (int i = 0; i < SCENE_IN_FLIGHT; i++) {
		if (dispatch_semaphore_wait(_slots, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SCENE_STUCK_S * NSEC_PER_SEC))) != 0) {
			_stuck = YES;
			break;
		}
		taken++;
	}
	if (giveBack || _stuck) {
		for (unsigned i = 0; i < taken; i++) {
			dispatch_semaphore_signal(_slots);
		}
	}
	return !_stuck;
}

- (void)run
{
	unsigned frame = 0;

	_began = CACurrentMediaTime();
	while (!_stuck) {
		double elapsed = CACurrentMediaTime() - _began;
		int check = -1;

		if (elapsed >= SCENE_WARMUP + _seconds) {
			break;
		}
		for (int c = 0; c < SCENE_CHECKS; c++) {
			check = kSceneChecks[c] == frame ? c : check;
		}
		if (![self frame:frame phase:elapsed < SCENE_WARMUP ? 0 : 1 check:check again:NO]) {
			break;
		}
		frame++;
	}
	_measuredEnd = CACurrentMediaTime();
	if (!_stuck && [self drain:YES]) {
		for (int c = 0; c < SCENE_CHECKS && !_stuck; c++) {
			[self frame:kSceneChecks[c] phase:2 check:c again:YES];
		}
		if (!_stuck) {
			[self drain:NO];
		}
	}
	/* (the last frames' presented handlers, and the readbacks' handlers, which may come after the one that gave the
	 * slot back) */
	usleep(150000);
	dispatch_sync(_hashQueue, ^{});
}

static double
ms(double s)
{
	return s * 1000;
}

/* the percentile p of the measured frames' field (seconds; < 0: not there), in ms; -1 when no frame has it */
- (double)percentile:(double)p of:(double (^)(const SceneFrame *))field count:(int *)count
{
	double *v = malloc(sizeof(double) * (_recCount + 1)), m;
	int n = 0;

	for (unsigned i = 0; i < _recCount; i++) {
		double x;

		if (_rec[i].phase == 1 && (x = field(&_rec[i])) >= 0) {
			v[n++] = x;
		}
	}
	m = n > 0 ? percentile(v, n, p) : -1;
	free(v);
	if (count != NULL) {
		*count = n;
	}
	return m >= 0 ? ms(m) : -1;
}

- (double)median:(double (^)(const SceneFrame *))field count:(int *)count
{
	return [self percentile:0.5 of:field count:count];
}

/* whether group g has a command buffer of its own (its GPU time) with cbs command buffers a frame, and its name */
static BOOL
group_timed(int cbs, int g)
{
	return cbs == 6 || g == 0 || (cbs == 2 && g == SCENE_GROUPS - 1);
}

static const char *
group_name(int cbs, int g)
{
	return g == 0 && cbs != 6 ? (cbs == 2 ? "scene" : "frame") : kGroupNames[g];
}

/* a frame's GPU span: its first command buffer's GPUStartTime to its last one's GPUEndTime (s); < 0: none */
static double
gpu_span(const SceneFrame *f)
{
	double s = 0, e = 0;

	for (int g = 0; g < SCENE_GROUPS; g++) {
		if (f->gs[g] > 0) {
			s = s == 0 ? f->gs[g] : fmin(s, f->gs[g]);
			e = fmax(e, f->ge[g]);
		}
	}
	return s > 0 && e >= s ? e - s : -1;
}

/* RGBA8 (sRGB) into Documents/name; the image */
static UIImage *
png_save(NSData *rgba, unsigned w, unsigned h, NSString *name)
{
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)rgba);
	CGImageRef image = CGImageCreate(w, h, 8, 32, w * 4, cs, kCGBitmapByteOrderDefault | kCGImageAlphaNoneSkipLast,
	    provider, NULL, false, kCGRenderingIntentDefault);
	UIImage *ui = [UIImage imageWithCGImage:image];

	[UIImagePNGRepresentation(ui) writeToFile:docs_path(name) atomically:YES];
	CGImageRelease(image);
	CGDataProviderRelease(provider);
	CGColorSpaceRelease(cs);
	return ui;
}

/* the numbers, the CSV, the pictures, the verdict: said, written, and returned for the tab (*images: the thumbnails,
   the final pictures' then the resolved scene's) */
- (NSString *)reportWith:(NSString *)setup images:(NSMutableArray<UIImage *> *)images
{
	NSMutableString *text = [NSMutableString string];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSMutableArray<UIImage *> *scenes = [NSMutableArray array];
	SceneRenderer *r = _r;
	double *ft = malloc(sizeof(double) * (_recCount + 1)), first = -1, last = -1, fps = 0;
	int nf = 0, measured = 0;

	/* the frame times: one present to the next, the measured frames only */
	for (unsigned i = 0; i < _recCount; i++) {
		if (_rec[i].phase != 1) {
			continue;
		}
		measured++;
		if (first < 0) {
			first = _rec[i].present;
		} else {
			ft[nf++] = _rec[i].present - last;
		}
		last = _rec[i].present;
	}
	if (nf > 0) {
		fps = nf / (last - first);
	}
	double p50 = ms(percentile(ft, nf, 0.5)), p95 = ms(percentile(ft, nf, 0.95)), p99 = ms(percentile(ft, nf, 0.99));
	double fmax = ms(percentile(ft, nf, 1.0));

	free(ft);
	double gpu[SCENE_GROUPS], gpu95[SCENE_GROUPS];
	int ngpu = 0;

	for (int g = 0; g < SCENE_GROUPS; g++) {
		double (^field)(const SceneFrame *) = ^double (const SceneFrame *f) { return f->gpu[g]; };

		gpu[g] = [self median:field count:g == 0 ? &ngpu : NULL];
		gpu95[g] = [self percentile:0.95 of:field count:NULL];
	}
	double span = [self median:^double (const SceneFrame *f) { return gpu_span(f); } count:NULL];
	double span95 = [self percentile:0.95 of:^double (const SceneFrame *f) { return gpu_span(f); } count:NULL];
	double encode = [self median:^double (const SceneFrame *f) { return f->encode; } count:NULL];
	double dwait = [self median:^double (const SceneFrame *f) { return f->drawable_wait; } count:NULL];
	double swait = [self median:^double (const SceneFrame *f) { return f->slot_wait; } count:NULL];
	unsigned noDrawable = 0;

	for (unsigned i = 0; i < _recCount; i++) {
		noDrawable += !_rec[i].drawable;
	}

	/* the CSV: a line a frame */
	{
		NSMutableString *csv = [NSMutableString stringWithString:@"frame,phase,t_s,frame_ms,slot_wait_ms,drawable_wait_ms,"
		    "encode_ms"];

		for (int g = 0; g < SCENE_GROUPS; g++) {
			if (group_timed(_cbs, g)) {
				[csv appendFormat:@",gpu_%s_ms", group_name(_cbs, g)];
			}
		}
		[csv appendString:@",gpu_span_ms,longest_ms,presented_ms,drawable,status,capture\n"];
		for (unsigned i = 0; i < _recCount; i++) {
			const SceneFrame *f = &_rec[i];

			[csv appendFormat:@"%u,%s,%.4f,", f->frame, f->phase == 0 ? "warmup" : f->phase == 1 ? "run" : "check",
			    f->start - _began];
			if (i > 0 && _rec[i - 1].phase == f->phase) {
				[csv appendFormat:@"%.3f", ms(f->present - _rec[i - 1].present)];
			}
			[csv appendFormat:@",%.3f,%.3f,%.3f", ms(f->slot_wait), ms(f->drawable_wait), ms(f->encode)];
			for (int g = 0; g < SCENE_GROUPS; g++) {
				if (!group_timed(_cbs, g)) {
					continue;
				}
				if (f->gpu[g] >= 0) {
					[csv appendFormat:@",%.3f", ms(f->gpu[g])];
				} else {
					[csv appendString:@","];
				}
			}
			[csv appendString:@","];
			if (gpu_span(f) >= 0) {
				[csv appendFormat:@"%.3f", ms(gpu_span(f))];
			}
			[csv appendFormat:@",%.3f,", ms(f->longest)];
			if (i > 0 && f->presented > 0 && _rec[i - 1].presented > 0) {
				[csv appendFormat:@"%.3f", ms(f->presented - _rec[i - 1].presented)];
			}
			[csv appendFormat:@",%d,%d,%d\n", f->drawable, f->status, f->capture];
		}
		[csv writeToFile:docs_path(@"scene.csv") atomically:YES encoding:NSUTF8StringEncoding error:nil];
	}

	/* the checked frames: hashes, the known answers, pictures, and the same bytes when one was drawn twice */
	for (int c = 0; c < SCENE_CHECKS; c++) {
		NSString *name = [NSString stringWithFormat:@"scene-%04u.png", kSceneChecks[c]];
		NSString *hdrName = [NSString stringWithFormat:@"scene-%04u-hdr.png", kSceneChecks[c]];

		if (!_have[c][1]) {
			[bad addObject:[NSString stringWithFormat:@"frame %u not read back", kSceneChecks[c]]];
			say(@"frame %u: not read back", kSceneChecks[c]);
			continue;
		}
		NSMutableString *line = [NSMutableString stringWithFormat:@"frame %u: final %016llx scene %016llx",
		    kSceneChecks[c], (unsigned long long)_hashFinal[c][1], (unsigned long long)_hashScene[c][1]];

		if (_have[c][0]) {
			BOOL same = _hashFinal[c][0] == _hashFinal[c][1] && _hashScene[c][0] == _hashScene[c][1];

			[line appendFormat:@"; in the run %@", same ? @"the same" : [NSString stringWithFormat:@"DIFFERENT (final "
			    "%016llx scene %016llx)", (unsigned long long)_hashFinal[c][0], (unsigned long long)_hashScene[c][0]]];
			if (!same) {
				[bad addObject:[NSString stringWithFormat:@"frame %u drawn twice gave two pictures", kSceneChecks[c]]];
			}
		} else {
			[line appendString:@"; not reached in the run"];
		}
		if (_thumb[c] != nil) {
			[images addObject:png_save(_thumb[c], _thumbW, _thumbH, name)];
			[line appendFormat:@"; Documents/%@", name];
		}
		if (_hdrThumb[c] != nil) {
			[scenes addObject:png_save(_hdrThumb[c], _thumbW, _hdrThumbH, hdrName)];
			[line appendFormat:@", %@", hdrName];
		}
		say(@"%@", line);
		[text appendFormat:@"%@\n", line];
		for (int again = 1; again >= 0; again--) {
			if (!_have[c][again]) {
				continue;
			}
			say(@"frame %u%s: %@", kSceneChecks[c], again ? "" : " (in the run)", _probeText[c][again]);
			if (!_probeRight[c][again]) {
				[bad addObject:[NSString stringWithFormat:@"frame %u%s: %@", kSceneChecks[c], again ? "" : " (in the run)",
				    _probeText[c][again]]];
			}
		}
		if (_hdrStats[c] != nil) {
			say(@"frame %u: %@", kSceneChecks[c], _hdrStats[c]);
			[text appendFormat:@"%@\n", _hdrStats[c]];
		}
		if (_postThumb[c] != nil) {
			NSString *postName = [NSString stringWithFormat:@"scene-%04u-post.png", kSceneChecks[c]];

			png_save(_postThumb[c], _thumbW, _hdrThumbH, postName);
			say(@"frame %u: %@; Documents/%@", kSceneChecks[c], _postStats[c], postName);
			[text appendFormat:@"%@\n", _postStats[c]];
		}
	}
	[images addObjectsFromArray:scenes];
	if (_stuck) {
		[bad insertObject:[NSString stringWithFormat:@"a frame not back in %.0f s (the GPU hung?)", SCENE_STUCK_S] atIndex:0];
	}
	if (_errors != 0) {
		[bad addObject:[NSString stringWithFormat:@"%u command buffers failed (the first: %@)", _errors, _firstError]];
	}
	if (_slow != 0) {
		[bad addObject:[NSString stringWithFormat:@"%u command buffers over %.0f s from commit to completion (the longest "
		    "%.2f s)", _slow, SCENE_SLOW_S, _worst]];
	}
	if (_seconds > 0 && nf < 1) {
		[bad addObject:@"no frames measured"];
	}
	if (r->_knownWrong != 0) {
		[bad addObject:[NSString stringWithFormat:@"%u of the known answers outside the scene wrong (the known: lines)",
		    r->_knownWrong]];
	}
	for (NSString *known in r->_knownLines) {
		[text appendFormat:@"%@\n", known];
	}

	NSMutableString *gpuText = [NSMutableString string], *gpu95Text = [NSMutableString string];

	for (int g = 0; g < SCENE_GROUPS; g++) {
		if (!group_timed(_cbs, g)) {
			continue;
		}
		[gpuText appendFormat:@"%s%s %.2f", gpuText.length != 0 ? " " : "", group_name(_cbs, g), gpu[g]];
		[gpu95Text appendFormat:@"%s%s %.2f", gpu95Text.length != 0 ? " " : "", group_name(_cbs, g), gpu95[g]];
	}
	NSString *summary = [NSString stringWithFormat:@"%@ %.1f s, %d frames, %.1f fps; frame ms p50 %.1f p95 %.1f p99 %.1f "
	    "max %.1f; GPU ms (median) a frame's span %.1f, per command buffer %@; encode %.2f ms, drawable wait %.2f ms, slot "
	    "wait %.2f ms; %u errors, %u over %.0f s, %u without a drawable; %ux%u 4x of %ux%u, view %s%s, %d command "
	    "buffer%s a frame", bad.count == 0 ? @"PASS" : @"FAIL", _measuredEnd - _began - SCENE_WARMUP, measured, fps, p50,
	    p95, p99, fmax, span, gpuText, encode, dwait, swait, _errors, _slow, SCENE_SLOW_S, noDrawable, r->_rw, r->_rh,
	    r->_sw, r->_sh, kViewNames[r->_view], r->_resolveOpaque ? ", resolved in the opaque pass" : "", _cbs,
	    _cbs == 1 ? "" : "s"];

	say(@"%@", summary);
	say(@"GPU ms p95: a frame's span %.2f, per command buffer %@; encode p95 %.2f ms, drawable wait p95 %.2f ms", span95,
	    gpu95Text, [self percentile:0.95 of:^double (const SceneFrame *f) { return f->encode; } count:NULL],
	    [self percentile:0.95 of:^double (const SceneFrame *f) { return f->drawable_wait; } count:NULL]);
	if (ngpu == 0 && measured > 0) {
		say(@"(no GPU times: the command buffers gave GPUStartTime / GPUEndTime 0)");
	} else if ([r->_dev.name rangeOfString:@"Adreno"].location != NSNotFound && _cbs != 1) {
		say(@"(the GPU times per command buffer are not the passes' own on this driver: it takes a buffer's GPUStartTime "
		    "from when it flushed the work or saw the buffer before it done, and its GPUEndTime from when it saw it done "
		    "-- a completion interval, and where several buffers finish together one carries the frame. The frame's span "
		    "is right; per-pass GPU times: the driver's metal_gpu_trace=1; ?cbs=1 times the frame as one buffer)");
	}
	if (bad.count != 0) {
		say(@"FAIL: %@", [bad componentsJoinedByString:@"; "]);
	}
	say(@"done: Documents/scene.log, scene.csv (%u frames), scene-*.png (%ux%u, the resolved scene's %ux%u); %@",
	    _recCount, _thumbW, _thumbH, _thumbW, _hdrThumbH, setup);
	[text insertString:[NSString stringWithFormat:@"%@\n%@\n\n", summary, bad.count != 0 ? [NSString
	    stringWithFormat:@"FAIL: %@\n", [bad componentsJoinedByString:@"; "]] : @""] atIndex:0];
	[text appendFormat:@"\n%@\nDocuments/scene.log, scene.csv, scene-0120.png and -hdr.png, -0600, -1200", setup];
	return text;
}

@end

#pragma mark (build 41) a test pattern: systemcheck://scene/pattern

/*
 * A static, fully specified picture on the full-screen CAMetalLayer (BGRA8Unorm, not sRGB: the bytes written are the
 * bytes scanned out, no conversion; the status bar hidden), copied into every drawable for N s, so that a script on a
 * computer can make it itself and compare it with what the panel shows. Written for the drawable of 1125x2436 (W x H);
 * at another size the same formulas at that size. Pixel (x, y), x from the left and y from the top, both from 0, is
 * (R, G, B) with alpha 255 -- the first rule that applies:
 *   1. corner markers, 32x32: top left (255, 0, 0), top right (0, 255, 0), bottom left (0, 0, 255), bottom right
 *      (255, 255, 255) (x < 32 or x >= W - 32, with y < 32 or y >= H - 32);
 *   2. a 1-pixel border: x = 0, y = 0, x = W - 1 or y = H - 1: (255, 255, 255);
 *   3. by rows:
 *      y < 32:          (0, 0, 0)
 *      32 <= y < 432:   colour bars: i = floor(8x / W), c = 7 - i: (255 * bit 1 of c, 255 * bit 2 of c, 255 * bit 0 of
 *                       c) -- white, yellow, cyan, green, magenta, red, blue, black from the left
 *      432 <= y < 1032: a grid of 1-pixel lines: (255, 255, 255) where x % 16 = 0 or (y - 432) % 16 = 0, else (0, 0, 0)
 *      1032 <= y < 1132: single-pixel checks: (255, 255, 255) where (x + y) is even, else (0, 0, 0)
 *      1132 <= y < 1532: ramps, v = floor(256x / W), k = floor((y - 1132) / 100): k 0 (v, v, v), 1 (v, 0, 0),
 *                       2 (0, v, 0), 3 (0, 0, v)
 *      1532 <= y < 1932: coordinates: (x % 256, y % 256, floor(x / 256) + 16 * floor(y / 256))
 *      1932 <= y < 2132: the frame counter n (0 when static; with pattern=anim the n-th drawable presented, from 0):
 *                       k = floor((y - 1932) / 50), cell = floor(32x / W), bit = bit (31 - cell) of the word; the word
 *                       n for k 0 and 2, NOT n (32 bits) for k 1: (255, 255, 255) for a 1, (0, 0, 0) for a 0; k 3
 *                       (n % 256, n % 256, n % 256)
 *      y >= 2132:       (64, 128, 192)
 * In memory B, G, R, A a pixel, rows of 4W bytes: the log gives the FNV-1a 64 of frame 0's W x H x 4 bytes.
 */
#define PATTERN_SECONDS         10.0    /* ?seconds=N (0.5..600) */
#define PATTERN_BAND_Y          1932    /* the frame counter's rows */
#define PATTERN_BAND_H          200
#define PATTERN_IN_FLIGHT       3

static void
pattern_pixel(unsigned x, unsigned y, unsigned w, unsigned h, uint32_t n, uint8_t *bgra)
{
	unsigned r, g, b;

	if ((x < 32 || x >= w - 32) && (y < 32 || y >= h - 32)) {
		const BOOL right = x >= w - 32, bottom = y >= h - 32;

		r = right == bottom ? 255 : 0;
		g = right ? 255 : 0;
		b = bottom ? 255 : 0;
	} else if (x == 0 || y == 0 || x == w - 1 || y == h - 1) {
		r = g = b = 255;
	} else if (y < 32) {
		r = g = b = 0;
	} else if (y < 432) {
		const unsigned c = 7 - x * 8 / w;

		r = 255 * ((c >> 1) & 1);
		g = 255 * ((c >> 2) & 1);
		b = 255 * (c & 1);
	} else if (y < 1032) {
		r = g = b = x % 16 == 0 || (y - 432) % 16 == 0 ? 255 : 0;
	} else if (y < 1132) {
		r = g = b = (x + y) % 2 == 0 ? 255 : 0;
	} else if (y < 1532) {
		const unsigned v = x * 256 / w, k = (y - 1132) / 100;

		r = k == 0 || k == 1 ? v : 0;
		g = k == 0 || k == 2 ? v : 0;
		b = k == 0 || k == 3 ? v : 0;
	} else if (y < PATTERN_BAND_Y) {
		r = x % 256;
		g = y % 256;
		b = x / 256 + 16 * (y / 256);
	} else if (y < PATTERN_BAND_Y + PATTERN_BAND_H) {
		const unsigned k = (y - PATTERN_BAND_Y) / 50, cell = x * 32 / w;
		const uint32_t word = k == 1 ? ~n : n;

		r = g = b = k == 3 ? n % 256 : ((word >> (31 - cell)) & 1) * 255;
	} else {
		r = 64;
		g = 128;
		b = 192;
	}
	bgra[0] = (uint8_t)b;
	bgra[1] = (uint8_t)g;
	bgra[2] = (uint8_t)r;
	bgra[3] = 255;
}

/* rows y0..y1 - 1 of frame n into dst (row y0 first, 4w bytes a row) */
static void
pattern_fill(uint8_t *dst, unsigned w, unsigned h, uint32_t n, unsigned y0, unsigned y1)
{
	for (unsigned y = y0; y < y1; y++) {
		for (unsigned x = 0; x < w; x++) {
			pattern_pixel(x, y, w, h, n, dst + ((size_t)(y - y0) * w + x) * 4);
		}
	}
}

/* the pattern on layer (w x h) for seconds, a drawable a frame; what happened, for the tab */
static NSString *
pattern_show(id<MTLDevice> device, CAMetalLayer *layer, unsigned w, unsigned h, double seconds, BOOL anim)
{
	const size_t row = (size_t)w * 4, bandBytes = row * PATTERN_BAND_H;
	id<MTLCommandQueue> queue = [device newCommandQueue];
	id<MTLBuffer> base = [device newBufferWithLength:row * h options:MTLResourceStorageModeShared];
	id<MTLBuffer> bands[PATTERN_IN_FLIGHT];
	/* (build 43) made at 0 and given its slots after, as _slots above and metal.stress: made with a count it trapped in
	 * libdispatch ("deallocated while in use") once the end drained every slot -- build 41/42's pattern died of SIGTRAP
	 * on the K40 port and the panel never showed it */
	dispatch_semaphore_t slots = dispatch_semaphore_create(0);
	__block volatile int32_t failed = 0;

	for (unsigned i = 0; i < PATTERN_IN_FLIGHT; i++) {
		dispatch_semaphore_signal(slots);
	}
	unsigned frames = 0, missing = 0, drained = 0, small = 0;
	CFTimeInterval began, took;
	NSString *line;
	uint64_t hash;

	if (queue == nil || base == nil || w < 64 || h < 64) {
		say(@"FAIL: pattern: no queue or %zu-byte buffer (drawable %ux%u)", row * h, w, h);
		return [NSString stringWithFormat:@"FAIL: pattern: no queue or %zu-byte buffer (drawable %ux%u)", row * h, w, h];
	}
	pattern_fill(base.contents, w, h, 0, 0, h);
	hash = fnv1a64(base.contents, row * h);
	for (int i = 0; i < PATTERN_IN_FLIGHT; i++) {
		bands[i] = anim ? [device newBufferWithLength:bandBytes options:MTLResourceStorageModeShared] : nil;
	}
	say(@"pattern: %ux%u BGRA8Unorm%s, frame 0's bytes (B G R A, rows of %zu) FNV-1a 64 %016llx; %s for %.1f s",
	    w, h, w == 1125 && h == 2436 ? "" : " (NOT the 1125x2436 it is written for: its formulas at this size)", row,
	    (unsigned long long)hash, anim ? "anim (the counter band: the drawable's number, from 0)" : "static", seconds);
	began = CACurrentMediaTime();
	while (CACurrentMediaTime() - began < seconds) {
		@autoreleasepool {
			id<CAMetalDrawable> drawable;
			id<MTLCommandBuffer> b;
			id<MTLBlitCommandEncoder> e;
			NSUInteger cw, ch;

			dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
			if ((drawable = [layer nextDrawable]) == nil) {
				missing++;
				dispatch_semaphore_signal(slots);
				continue;
			}
			cw = MIN(w, drawable.texture.width);
			ch = MIN(h, drawable.texture.height);
			small += cw < w || ch < h;
			b = [queue commandBuffer];
			e = [b blitCommandEncoder];
			[e copyFromBuffer:base sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * h
			    sourceSize:MTLSizeMake(cw, ch, 1) toTexture:drawable.texture destinationSlice:0 destinationLevel:0
			    destinationOrigin:MTLOriginMake(0, 0, 0)];
			if (anim && ch >= PATTERN_BAND_Y + PATTERN_BAND_H) {
				/* (the band's buffer of PATTERN_IN_FLIGHT frames ago: its command buffer done, they finish in order) */
				id<MTLBuffer> band = bands[frames % PATTERN_IN_FLIGHT];

				pattern_fill(band.contents, w, h, frames, PATTERN_BAND_Y, PATTERN_BAND_Y + PATTERN_BAND_H);
				[e copyFromBuffer:band sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:bandBytes
				    sourceSize:MTLSizeMake(cw, PATTERN_BAND_H, 1) toTexture:drawable.texture destinationSlice:0
				    destinationLevel:0 destinationOrigin:MTLOriginMake(0, PATTERN_BAND_Y, 0)];
			}
			[e endEncoding];
			[b presentDrawable:drawable];
			[b addCompletedHandler:^(id<MTLCommandBuffer> done) {
				if (done.status != MTLCommandBufferStatusCompleted) {
					__sync_fetch_and_add(&failed, 1);
				}
				dispatch_semaphore_signal(slots);
			}];
			[b commit];
			if (frames == 0) {
				say(@"pattern: drawable 0 committed, %.0f ms after the start", (CACurrentMediaTime() - began) * 1000);
			}
			frames++;
		}
	}
	took = CACurrentMediaTime() - began;
	for (int i = 0; i < PATTERN_IN_FLIGHT; i++) {
		drained += dispatch_semaphore_wait(slots, dispatch_time(DISPATCH_TIME_NOW, 5 * (int64_t)NSEC_PER_SEC)) == 0;
	}
	line = [NSString stringWithFormat:@"pattern: %u drawables presented in %.1f s (%.1f a second)%@, %d command buffers "
	    "failed, %u nextDrawable nil, %u drawables smaller than %ux%u%@", frames, took, frames / fmax(took, 1e-3),
	    anim ? [NSString stringWithFormat:@" -- the counter ran 0 to %u", frames != 0 ? frames - 1 : 0] : @"",
	    (int)failed, missing, small, w, h, drained == PATTERN_IN_FLIGHT ? @"" : @"; the last buffers had not come back in 5 s"];
	say(@"%@%@", failed != 0 || frames == 0 || drained != PATTERN_IN_FLIGHT ? @"FAIL: " : @"", line);
	return [NSString stringWithFormat:@"%@%@\n\n%ux%u BGRA8Unorm, frame 0's bytes (B G R A, rows of %zu) FNV-1a 64 "
	    "%016llx; %@. Every pixel's formula: README (Scene: the test pattern) and scene.m.\n\n"
	    "systemcheck://scene/pattern?seconds=N&pattern=anim",
	    failed != 0 || frames == 0 || drained != PATTERN_IN_FLIGHT ? @"FAIL: " : @"", line, w, h, row,
	    (unsigned long long)hash, anim ? @"anim" : @"static"];
}

#pragma mark the tab

/* a full-screen view whose layer is a CAMetalLayer, as a game's */
@interface SceneView : UIView
@end

@implementation SceneView

+ (Class)layerClass
{
	return CAMetalLayer.class;
}

@end

/* what a run is asked for (the Run button: the defaults; the URL: its query) */
typedef struct {
	double seconds, scale;
	int cbs;                                /* command buffers a frame: 6, 2 or 1 */
	int view;                               /* VIEW_* */
	BOOL resolveOpaque;
	BOOL lutOff, tonemapOff, bloomOff, vignetteOff, fxaaOff;      /* (build 39) post stages left out */
} SceneOptions;

@interface SceneController : UIViewController
@property (strong) UITextView *results;
@property (strong) NSArray<UIImageView *> *thumbs;     /* the final pictures', then the resolved scene's */
@property (strong) SceneView *stage;
@property (assign) BOOL running;
@property (assign) BOOL pending;
@property (assign) SceneOptions pendingOptions;
@property (assign) int patternWaits;                    /* (build 41) times the pattern waited for the tab's window */
- (void)start:(SceneOptions)options;
- (void)pattern:(double)seconds anim:(BOOL)anim;
@end

static SceneController *g_scene;

static SceneOptions
scene_defaults(void)
{
	return (SceneOptions){ SCENE_SECONDS, SCENE_SCALE, 6, VIEW_FINAL, NO, NO, NO, NO, NO, NO };
}

@implementation SceneController

- (void)viewDidLoad
{
	NSMutableArray<UIImageView *> *thumbs = [NSMutableArray array];

	[super viewDidLoad];
	self.title = @"Scene";
	self.view.backgroundColor = UIColor.systemBackgroundColor;
	self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Run" style:UIBarButtonItemStylePlain
	    target:self action:@selector(runButton)];
	self.results = [UITextView new];
	self.results.editable = NO;
	self.results.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
	self.results.text = [NSString stringWithFormat:@"Run: a game-like Metal frame for %.0f s (after %.0f s of warm-up), "
	    "full screen: a train on a loop line through a city, all made here.\n\n"
	    "A frame: a compute kernel (particles), a 4096x2048 shadow atlas (two cascades), the opaque pass at %.0f%% of "
	    "the screen with 4x MSAA (RG11B10Float, Depth32Float_Stencil8), a transparent pass and the resolve, a bloom chain, "
	    "tonemap and a 3D LUT, FXAA with the upscale, a UI; each part its own command buffer.\n\n"
	    "Then frames 120, 600 and 1200 are read back and hashed: the same build on the same phone must give the same "
	    "bytes every run. Four known-answer patches at the left edge are checked exactly in each.\n\n"
	    "systemcheck://scene/run?seconds=N&scale=S&cbs=6|2|1&view=final|hdr|depth|normal|albedo|nodepth|shadow|post"
	    "&resolve=opaque&lut=off&tonemap=off&bloom=off&vignette=off&fxaa=off\nDocuments/scene.log, scene.csv, "
	    "scene-0120.png, scene-0120-hdr.png, scene-0120-post.png...\n\n"
	    "systemcheck://scene/pattern?seconds=N&pattern=anim: a fixed test pattern full screen (BGRA8Unorm, every pixel a "
	    "formula of x and y: README), for comparing with what the panel shows", SCENE_SECONDS,
	    SCENE_WARMUP, SCENE_SCALE * 100];
	[self.view addSubview:self.results];
	for (int i = 0; i < 2 * SCENE_CHECKS; i++) {
		UIImageView *v = [UIImageView new];

		v.layer.magnificationFilter = kCAFilterNearest;
		v.contentMode = UIViewContentModeScaleAspectFit;
		v.hidden = YES;
		[self.view addSubview:v];
		[thumbs addObject:v];
	}
	self.thumbs = thumbs;
}

- (void)viewDidLayoutSubviews
{
	CGRect b = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
	BOOL shown = !self.thumbs[0].hidden;
	CGFloat w = MIN(96, (b.size.width - 8) / (2 * SCENE_CHECKS) - 8), h = shown ? w * 2.2 : 0;

	[super viewDidLayoutSubviews];
	for (int i = 0; i < 2 * SCENE_CHECKS; i++) {
		self.thumbs[i].frame = CGRectMake(b.origin.x + 8 + i * (w + 8), b.origin.y + 8, w, h);
	}
	self.results.frame = CGRectMake(b.origin.x, b.origin.y + (shown ? h + 16 : 0), b.size.width,
	    b.size.height - (shown ? h + 16 : 0));
}

- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	if (self.pending) {
		self.pending = NO;
		[self start:self.pendingOptions];
	}
}

- (BOOL)prefersStatusBarHidden
{
	return self.running;
}

- (BOOL)prefersHomeIndicatorAutoHidden
{
	return self.running;
}

- (void)runButton
{
	[self start:scene_defaults()];
}

/* the bars of the screen hidden (a game's full screen) or back */
- (void)fullScreen:(BOOL)on
{
	self.running = on;
	self.navigationController.navigationBarHidden = on;
	self.tabBarController.tabBar.hidden = on;
	UIApplication.sharedApplication.idleTimerDisabled = on;
	[self setNeedsStatusBarAppearanceUpdate];
	[self.navigationController setNeedsStatusBarAppearanceUpdate];
	[self.tabBarController setNeedsStatusBarAppearanceUpdate];
	[self setNeedsUpdateOfHomeIndicatorAutoHidden];
}

- (void)start:(SceneOptions)o
{
	UIWindow *window = self.view.window;
	NSString *how = nil;
	id<MTLDevice> device;
	CGFloat native;

	if (self.running) {
		say(@"a run is going on: not now");
		return;
	}
	if (window == nil) {
		/* (the URL's tab not on the screen yet: when it is) */
		self.pending = YES;
		self.pendingOptions = o;
		return;
	}
	device = check_metal_device(&how);
	say(@"run: %.0f s after %.0f s of warm-up, scale %.2f, %d command buffer%s a frame, view %s%s%s%s%s%s%s; iOS %@; "
	    "device %@ (%@)", o.seconds, SCENE_WARMUP, o.scale, o.cbs, o.cbs == 1 ? "" : "s", kViewNames[o.view],
	    o.resolveOpaque ? ", resolved in the opaque pass" : "", o.lutOff ? ", lut off" : "", o.tonemapOff ? ", tonemap off" : "",
	    o.bloomOff ? ", bloom off" : "", o.vignetteOff ? ", vignette off" : "", o.fxaaOff ? ", fxaa off" : "",
	    UIDevice.currentDevice.systemVersion, device != nil ? device.name : @"none", how);
	if (device == nil) {
		say(@"FAIL: no Metal device: %@", how);
		self.results.text = [NSString stringWithFormat:@"FAIL: no Metal device: %@", how];
		return;
	}
	native = window.screen.nativeScale;
	self.stage = [[SceneView alloc] initWithFrame:window.bounds];
	self.stage.opaque = YES;
	self.stage.userInteractionEnabled = NO;
	CAMetalLayer *layer = (CAMetalLayer *)self.stage.layer;

	layer.device = device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
	layer.framebufferOnly = YES;
	layer.opaque = YES;
	layer.contentsScale = native;
	layer.drawableSize = CGSizeMake(round(window.bounds.size.width * native), round(window.bounds.size.height * native));
	[window addSubview:self.stage];
	[self fullScreen:YES];
	g_running = 1;

	CGSize drawable = layer.drawableSize;
	NSThread *thread = [[NSThread alloc] initWithBlock:^{
		SceneRenderer *r = [SceneRenderer new];
		CFTimeInterval began = CACurrentMediaTime();
		NSString *problem, *text, *setup;
		NSMutableArray<UIImage *> *images = [NSMutableArray array];

		r->_view = o.view;
		r->_resolveOpaque = o.resolveOpaque;
		r->_lutOff = o.lutOff;
		r->_tonemapOff = o.tonemapOff;
		r->_bloomOff = o.bloomOff;
		r->_vignetteOff = o.vignetteOff;
		r->_fxaaOff = o.fxaaOff;
		problem = [r setUp:device drawable:drawable scale:o.scale];
		setup = [NSString stringWithFormat:@"setup %.2f s (the library %.2f s, %u pipelines, %u textures, %u triangles a "
		    "frame's world); shadow %ux%u, render %ux%u 4x, drawable %ux%u", CACurrentMediaTime() - began,
		    r->_libraryTime, r->_pipelineCount, r->_textureCount, r->_triangles, SCENE_SHADOW_W, SCENE_SHADOW_H, r->_rw,
		    r->_rh, r->_sw, r->_sh];
		say(@"%@", setup);
		if (problem != nil) {
			say(@"FAIL: setup: %@", problem);
			text = [NSString stringWithFormat:@"FAIL: setup: %@\n\n%@", problem, setup];
		} else {
			SceneRun *run = [[SceneRun alloc] initWithRenderer:r layer:layer seconds:o.seconds cbs:o.cbs];

			/* (build 39) the known answers outside the scene first */
			[r knownAnswers];
			for (NSString *known in r->_knownLines) {
				say(@"%@", known);
			}

			[run run];
			text = [run reportWith:[NSString stringWithFormat:@"%@; draws a frame %u", setup, r->_drawsMost]
			    images:images];
		}
		g_running = 0;
		dispatch_async(dispatch_get_main_queue(), ^{
			[self.stage removeFromSuperview];
			self.stage = nil;
			[self fullScreen:NO];
			self.results.text = text;
			for (int i = 0; i < 2 * SCENE_CHECKS; i++) {
				self.thumbs[i].image = i < (int)images.count ? images[i] : nil;
				self.thumbs[i].hidden = images.count == 0;
			}
			[self.view setNeedsLayout];
		});
	}];

	thread.name = @"scene";
	thread.qualityOfService = NSQualityOfServiceUserInteractive;
	[thread start];
}

/* (build 41) systemcheck://scene/pattern: the test pattern full screen, a drawable a frame, for seconds */
- (void)pattern:(double)seconds anim:(BOOL)anim
{
	UIWindow *window = self.view.window;
	NSString *how = nil;
	id<MTLDevice> device;
	CGFloat native;

	if (self.running) {
		say(@"a run is going on: not now");
		return;
	}
	if (window == nil) {
		/* (the tab not on the screen yet: again in a moment, for 5 s) */
		if (self.patternWaits++ < 20) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
				[self pattern:seconds anim:anim];
			});
		} else {
			self.patternWaits = 0;
			say(@"FAIL: pattern: the Scene tab was not on the screen after 5 s");
		}
		return;
	}
	self.patternWaits = 0;
	device = check_metal_device(&how);
	if (device == nil) {
		say(@"FAIL: pattern: no Metal device: %@", how);
		self.results.text = [NSString stringWithFormat:@"FAIL: no Metal device: %@", how];
		return;
	}
	native = window.screen.nativeScale;
	self.stage = [[SceneView alloc] initWithFrame:window.bounds];
	self.stage.opaque = YES;
	self.stage.userInteractionEnabled = NO;
	CAMetalLayer *layer = (CAMetalLayer *)self.stage.layer;

	layer.device = device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;           /* (not sRGB: the bytes as written) */
	layer.colorspace = NULL;                                /* (no colour matching) */
	layer.framebufferOnly = NO;                             /* (the pattern is copied in by a blit) */
	layer.opaque = YES;
	layer.contentsScale = native;
	layer.drawableSize = CGSizeMake(round(window.bounds.size.width * native), round(window.bounds.size.height * native));
	[window addSubview:self.stage];
	[self fullScreen:YES];
	g_running = 1;

	const unsigned w = (unsigned)layer.drawableSize.width, h = (unsigned)layer.drawableSize.height;
	NSThread *thread = [[NSThread alloc] initWithBlock:^{
		NSString *text = pattern_show(device, layer, w, h, seconds, anim);

		g_running = 0;
		dispatch_async(dispatch_get_main_queue(), ^{
			[self.stage removeFromSuperview];
			self.stage = nil;
			[self fullScreen:NO];
			self.results.text = text;
		});
	}];

	thread.name = @"pattern";
	thread.qualityOfService = NSQualityOfServiceUserInteractive;
	[thread start];
}

@end

UIViewController *
scene_controller(void)
{
	if (g_scene == nil) {
		g_log = open(docs_path(@"scene.log").fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
		g_console = open("/dev/console", O_WRONLY | O_NOCTTY);
		check_watch_crashes(scene_crashed, scene_uncaught);
		g_scene = [SceneController new];
	}
	return g_scene;
}

void
scene_run(NSDictionary<NSString *, NSString *> *query)
{
	SceneOptions o = scene_defaults();
	NSString *view = query[@"view"];

	if (query[@"seconds"] != nil && query[@"seconds"].doubleValue >= 0) {
		o.seconds = fmin(query[@"seconds"].doubleValue, 600);
	}
	if (query[@"scale"] != nil && query[@"scale"].doubleValue > 0) {
		o.scale = fmin(fmax(query[@"scale"].doubleValue, 0.25), 1.0);
	}
	o.cbs = query[@"cbs"].intValue == 1 ? 1 : query[@"cbs"].intValue == 2 ? 2 : 6;
	for (int v = 0; v < VIEW_COUNT && view != nil; v++) {
		if ([view isEqualToString:@(kViewNames[v])]) {
			o.view = v;
		}
	}
	o.resolveOpaque = [query[@"resolve"] isEqualToString:@"opaque"];
	o.lutOff = [query[@"lut"] isEqualToString:@"off"];
	o.tonemapOff = [query[@"tonemap"] isEqualToString:@"off"];
	o.bloomOff = [query[@"bloom"] isEqualToString:@"off"];
	o.vignetteOff = [query[@"vignette"] isEqualToString:@"off"];
	o.fxaaOff = [query[@"fxaa"] isEqualToString:@"off"];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[(SceneController *)scene_controller() start:o];
	});
}

void
scene_pattern(NSDictionary<NSString *, NSString *> *query)
{
	double seconds = PATTERN_SECONDS;
	const BOOL anim = [query[@"pattern"] isEqualToString:@"anim"];

	if (query[@"seconds"] != nil && query[@"seconds"].doubleValue > 0) {
		seconds = fmin(fmax(query[@"seconds"].doubleValue, 0.5), 600);
	}
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[(SceneController *)scene_controller() pattern:seconds anim:anim];
	});
}
