// System Check's Pixels tab: what Metal draws -- and Core Image draws through Metal -- compared pixel by pixel with
// references this application computes itself; each case PASS, FAIL or SKIP with its PSNR, its largest error and its
// NaNs, or CRASHED when it took the application down. Written for the iOS 16.5 port to the Redmi K40, whose Metal is
// the port's own driver over an Adreno 650; on an iPhone it is an ordinary application.
//   pix.ci.*    Core Image's built-in filters (and three CIKL kernels) on pictures made here, rendered by a CIContext
//               on the Metal device, against -- the first of these that gives one -- a CIContext with
//               kCIContextUseSoftwareRenderer, the filter's arithmetic done here ("vs CPU": the filters whose formula
//               and working space are known, in linear light as Core Image works), or a CIContext on OpenGL ES ("vs
//               GL": the other GPU driver; agreement is evidence, not proof), all working in RGBAh. No reference is a
//               SKIP that says why. Colour filters must agree to 50 dB PSNR, blurs, resampling and edges to 6/255 at
//               most in 8 bits.
//   pix.fmt.*   every pixel format of Metal's list the device makes (one it refuses is a SKIP, except for the formats
//               every application uses): upload and read back (exact), clear, a drawn colour, blending, nearest and
//               linear sampling, generateMipmaps' level 1, blits -- against the arithmetic done here, to 1 LSB.
//   pix.mps.*   the MPS image kernels the port's driver stands in for, against vImage (Accelerate) or the arithmetic
//               done here.
//   pix.draw.*  triangles, 4x MSAA resolved, depth, stencil and the blend modes, against a rasteriser here; and
//               (build 32) constant buffers bound at offsets 0/16/48/80/256/52, read in both stages with a constant
//               index and with one the pixel decides, and rewritten between command buffers -- exact.
//   pix.nocopy.* (build 32) buffers over the application's own page-aligned memory (newBufferWithBytesNoCopy): GPU
//               reads and writes, a texture over such a buffer, didModifyRange, an argument buffer's member, the
//               deallocator's timing, memory not page-aligned refused -- exact. SKIP when the device gives no such
//               buffer ("NoCopy not served (nil)": the port's driver serves them with the boot-arg metal_nocopy=1).
// Run (or systemcheck://pixels/run) runs every case in order, on a thread of its own. Documents/pixelcheck.log has a
// line before each case starts and one when it ends, as the Metal tab's metalcheck.log: a case that takes the
// application down is marked at the next launch and skipped until Run again; one that has not ended after 90 s takes
// the application down itself, to be marked the same way. A failed case leaves <case>-actual.png, -reference.png and
// -diff.png in Documents (pix.ci.CIGaussianBlur-actual.png). Every result is also a line on /dev/console and in NSLog:
// "pixelcheck: CASE PASS|FAIL psnr=.. maxerr=.. nan=.. ...", and at the end "pixelcheck: done N pass, M fail, K
// crashed, S skipped (...)". maxerr is in LSBs of the format for pix.fmt, in 1/255 for the others (counts for the
// histograms).
#import <Accelerate/Accelerate.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <OpenGLES/EAGL.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>
#import "check.h"

#define LINE_BYTES      260     /* a console line, after "pixelcheck: ", at most */
#define HANG_SECONDS    90      /* a case that has not ended by then takes the application down (to be marked) */
#define PNG_CASES       40      /* failed cases that leave pictures, a run at most */

/* a case's status, in rising order of severity: a later verdict only counts if it is worse */
enum { ST_WAITING, ST_RUNNING, ST_PASS, ST_SKIP, ST_FAIL, ST_CRASHED, ST_COUNT };

static const char *const status_c[ST_COUNT] = {
	[ST_WAITING] = "-", [ST_RUNNING] = "running", [ST_PASS] = "PASS", [ST_SKIP] = "SKIP", [ST_FAIL] = "FAIL",
	[ST_CRASHED] = "CRASHED",
};

static UIColor *
status_color(int status)
{
	switch (status) {
	case ST_PASS:
		return UIColor.systemGreenColor;
	case ST_FAIL:
		return UIColor.systemRedColor;
	case ST_CRASHED:
		return UIColor.systemPurpleColor;
	case ST_RUNNING:
		return UIColor.systemBlueColor;
	default:
		return UIColor.secondaryLabelColor;
	}
}

static NSString *
sysctl_string(const char *name)
{
	char value[256] = "";
	size_t size = sizeof(value) - 1;

	return sysctlbyname(name, value, &size, NULL, 0) == 0 ? @(value) : @"?";
}

static double clamp01(double x) { return x < 0 ? 0 : x > 1 ? 1 : x; }

static double
linear_to_srgb(double x)
{
	return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055;
}

static double
srgb_to_linear(double x)
{
	return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4);
}

/* the same numbers every run: xorshift32, seeded from the case's name */
static uint32_t
seed_of(const char *s)
{
	uint32_t h = 2166136261u;

	while (*s != '\0') {
		h = (h ^ (uint8_t)*s++) * 16777619u;
	}
	return h != 0 ? h : 1;
}

static uint32_t
rnd(uint32_t *s)
{
	uint32_t x = *s;

	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	return *s = x;
}

static double rnd01(uint32_t *s) { return rnd(s) / 4294967296.0; }

#pragma mark the record: Documents/pixelcheck.log, /dev/console and NSLog

/*
 * The log is a line per event, KIND <tab> CASE <tab> TEXT, appended and flushed to the disk before anything else
 * happens -- the Metal tab's format: "run", "running" (a case starts), "note", "result", "crashed" (written by the
 * crash handler on its way out), "mark" (a case that took the application down: skipped until Run again), "again" (Run
 * again: the marks forgotten), "done". What the last launch left "running" is what took it down.
 */
static int g_log = -1, g_console = -1;

static NSString *
docs_path(NSString *name)
{
	NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?:
	    NSTemporaryDirectory();

	[NSFileManager.defaultManager createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil
	    error:nil];
	return [documents stringByAppendingPathComponent:name];
}

static void
record(const char *kind, const char *ident, NSString *text)
{
	NSString *clean = [[text ?: @"" stringByReplacingOccurrencesOfString:@"\t" withString:@" "]
	    stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
	NSData *bytes = [[NSString stringWithFormat:@"%s\t%s\t%@\n", kind, ident, clean]
	    dataUsingEncoding:NSUTF8StringEncoding];

	if (g_log >= 0) {
		(void)write(g_log, bytes.bytes, bytes.length);
		(void)fsync(g_log);
	}
}

/* a line for whoever reads the console, "pixelcheck: TEXT", cut into pieces of at most LINE_BYTES; and NSLog */
static void say(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

static void
say(NSString *format, ...)
{
	va_list arguments;
	NSString *text;
	NSData *bytes;
	const char *p;
	size_t left;
	BOOL first = YES;

	va_start(arguments, format);
	text = [[NSString alloc] initWithFormat:format arguments:arguments];
	va_end(arguments);
	NSLog(@"pixelcheck: %@", text);
	if (g_console < 0) {
		return;
	}
	bytes = [text dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:YES];
	p = bytes.bytes;
	left = bytes.length;
	do {
		const char *head = first ? "pixelcheck: " : "pixelcheck: ... ";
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

#pragma mark a case and its measure

/*
 * What a comparison found: the squared errors (each normalised to its channel's range, for the PSNR), how many values
 * were compared, the largest error in the case's own unit (LSBs of the format, or 1/255), the NaNs and infinities among
 * what was drawn, and how many values were over the case's tolerance.
 */
struct pix_m {
	double se;
	long n;
	double maxerr;
	long nan, bad;
};

static double
m_psnr(const struct pix_m *m)
{
	return m->n == 0 ? 0 : m->se <= 0 ? INFINITY : 10 * log10((double)m->n / m->se);
}

/* The one case being run: what it found (notes, each logged and said at once), its verdict (the worst wins), and its
   measure when it made one. Written by the run's thread, read by the screen's. */
@interface PixCase : NSObject
@property (readonly, nonatomic) const char *ident;
@property (readonly, nonatomic) int suite;
@property (nonatomic) NSInteger row;
@property (readonly) int status;
@property (readonly) NSString *detail;
@property (readonly) BOOL measured;
@property (readonly) double psnr, maxerr;
@property (readonly) long nan;
- (instancetype)initWithIdent:(const char *)ident suite:(int)suite;
- (void)note:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)pass:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)skip:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)fail:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)verdict:(int)status detail:(NSString *)detail;
- (void)measure:(const struct pix_m *)m;
- (NSArray<NSString *> *)noteList;
@end

@implementation PixCase {
	NSMutableArray<NSString *> *_notes;
	NSString *_detail;
}

- (instancetype)initWithIdent:(const char *)ident suite:(int)suite
{
	if ((self = [super init]) != nil) {
		_ident = ident;
		_suite = suite;
		_status = ST_WAITING;
		_detail = @"";
		_notes = [NSMutableArray array];
	}
	return self;
}

- (void)note:(NSString *)format, ...
{
	va_list arguments;
	NSString *text;

	va_start(arguments, format);
	text = [[NSString alloc] initWithFormat:format arguments:arguments];
	va_end(arguments);
	@synchronized (self) {
		[_notes addObject:text];
	}
	record("note", _ident, text);
	say(@"%s + %@", _ident, text);
}

- (NSArray<NSString *> *)noteList
{
	@synchronized (self) {
		return [_notes copy];
	}
}

- (void)verdict:(int)status detail:(NSString *)detail
{
	@synchronized (self) {
		if (status > _status || _status == ST_RUNNING) {
			_status = status;
			_detail = detail;
		}
	}
}

- (NSString *)detail
{
	@synchronized (self) {
		return _detail;
	}
}

#define VERDICT(status) \
	va_list arguments; \
	va_start(arguments, format); \
	[self verdict:(status) detail:[[NSString alloc] initWithFormat:format arguments:arguments]]; \
	va_end(arguments)

- (void)pass:(NSString *)format, ...
{
	VERDICT(ST_PASS);
}

- (void)skip:(NSString *)format, ...
{
	VERDICT(ST_SKIP);
}

- (void)fail:(NSString *)format, ...
{
	VERDICT(ST_FAIL);
}

- (void)measure:(const struct pix_m *)m
{
	_measured = YES;
	_psnr = m_psnr(m);
	_maxerr = m->maxerr;
	_nan = m->nan;
}

@end

/* "psnr=.. maxerr=.. nan=.. " of a case that measured something, or nothing */
static NSString *
measure_text(PixCase *t)
{
	if (!t.measured) {
		return @"";
	}
	return [NSString stringWithFormat:@"psnr=%@ maxerr=%.2f nan=%ld ", isinf(t.psnr) ? @"inf" :
	    [NSString stringWithFormat:@"%.1f", t.psnr], t.maxerr, t.nan];
}

#pragma mark the cases

enum { SUITE_SETUP, SUITE_CI, SUITE_FMT, SUITE_MPS, SUITE_DRAW, SUITE_NOCOPY, SUITE_COUNT };

static NSString *const suite_titles[SUITE_COUNT] = {
	[SUITE_SETUP] = @"The device, Core Image's contexts, the shaders",
	[SUITE_CI] = @"pix.ci: Core Image on Metal against its software renderer, arithmetic here, or OpenGL ES",
	[SUITE_FMT] = @"pix.fmt: pixel formats against arithmetic done here",
	[SUITE_MPS] = @"pix.mps: MPS image kernels against vImage",
	[SUITE_DRAW] = @"pix.draw: draws against a rasteriser here",
	[SUITE_NOCOPY] = @"pix.nocopy: buffers over the application's own memory (newBufferWithBytesNoCopy), exact",
};

/* the case list, made once (its names are what the log and the crash handler refer to; never moved after) */
struct pix_case {
	char ident[64];
	int suite;
	void (*run)(PixCase *t, int arg, int op);
	int arg, op;
};

static struct pix_case *g_cases;
static size_t g_case_count, g_case_room;

static void case_add(int suite, void (*run)(PixCase *, int, int), int arg, int op, const char *format, ...)
    __printflike(5, 6);

static void
case_add(int suite, void (*run)(PixCase *, int, int), int arg, int op, const char *format, ...)
{
	struct pix_case *c;
	va_list arguments;

	if (g_case_count == g_case_room) {
		g_case_room = g_case_room != 0 ? g_case_room * 2 : 512;
		g_cases = realloc(g_cases, g_case_room * sizeof(*g_cases));
	}
	c = &g_cases[g_case_count++];
	va_start(arguments, format);
	vsnprintf(c->ident, sizeof(c->ident), format, arguments);
	va_end(arguments);
	c->suite = suite;
	c->run = run;
	c->arg = arg;
	c->op = op;
}

/* what the cases share, made by the setup cases of each run (nil, and why, when one of them failed or was marked) */
static id<MTLDevice> g_dev;
static id<MTLCommandQueue> g_queue;
static id<MTLLibrary> g_lib;
static id<MTLComputePipelineState> g_pk_sample, g_pk_read_f, g_pk_read_u, g_pk_read_i;
static CIContext *g_ci_metal, *g_ci_soft;
/* (build 31) the second opinion where the software renderer draws nothing: a CIContext on OpenGL ES */
static CIContext *g_ci_gl;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static EAGLContext *g_eagl;
#pragma clang diagnostic pop
static NSString *g_dev_problem, *g_lib_problem, *g_ci_problem, *g_gl_problem;
static CGColorSpaceRef g_srgb;
static int g_png_cases;

static void
shared_reset(void)
{
	g_dev = nil;
	g_queue = nil;
	g_lib = nil;
	g_pk_sample = g_pk_read_f = g_pk_read_u = g_pk_read_i = nil;
	g_ci_metal = g_ci_soft = g_ci_gl = nil;
	g_eagl = nil;
	g_dev_problem = g_lib_problem = g_ci_problem = g_gl_problem = @"its setup case did not run (marked?)";
	g_png_cases = 0;
}

/* a command buffer to its end: NO, and why, when it did not complete */
static BOOL
finish(id<MTLCommandBuffer> buffer, NSString **problem)
{
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		*problem = [NSString stringWithFormat:@"the command buffer ended with status %ld%@", (long)buffer.status,
		    buffer.error != nil ? [NSString stringWithFormat:@": %@", buffer.error.localizedDescription] : @""];
		return NO;
	}
	return YES;
}

/* whether the device answers YES to a BOOL property or method that it may not have at all */
static BOOL
dev_says(SEL selector)
{
	return [(id)g_dev respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(g_dev, selector);
}

static id<MTLTexture>
new_texture(MTLPixelFormat format, NSUInteger w, NSUInteger h, MTLTextureUsage usage, BOOL mipmapped)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h
	    mipmapped:mipmapped];

	d.usage = usage;
	d.storageMode = MTLStorageModeShared;
	return [g_dev newTextureWithDescriptor:d];
}

#pragma mark pictures of a failure: Documents/<case>-actual.png, -reference.png, -diff.png

static void
png_write(const char *ident, const char *which, unsigned w, unsigned h, const float *rgba)
{
	unsigned scale = MAX(1u, 128u / MAX(w, h)), W = w * scale, H = h * scale;
	NSMutableData *pixels = [NSMutableData dataWithLength:(NSUInteger)W * H * 4];
	uint8_t *p = pixels.mutableBytes;
	CGDataProviderRef provider;
	CGImageRef image;

	for (unsigned y = 0; y < H; y++) {
		for (unsigned x = 0; x < W; x++) {
			const float *s = rgba + ((size_t)(y / scale) * w + x / scale) * 4;
			uint8_t *d = p + ((size_t)y * W + x) * 4;

			for (int c = 0; c < 3; c++) {
				d[c] = (uint8_t)lround(clamp01(isnan(s[c]) ? 1 : s[c]) * 255);
			}
			d[3] = 255;
		}
	}
	provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
	image = CGImageCreate(W, H, 8, 32, W * 4, g_srgb, kCGBitmapByteOrderDefault | kCGImageAlphaNoneSkipLast, provider,
	    NULL, false, kCGRenderingIntentDefault);
	[UIImagePNGRepresentation([UIImage imageWithCGImage:image]) writeToFile:docs_path([NSString
	    stringWithFormat:@"%s-%s.png", ident, which]) atomically:YES];
	CGImageRelease(image);
	CGDataProviderRelease(provider);
}

/* what was drawn, what should have been, and their difference x8 (RGBA floats, 0 to 1 for the eye) */
static void
png_failure(PixCase *t, unsigned w, unsigned h, const float *actual, const float *reference)
{
	float *diff;

	if (g_png_cases >= PNG_CASES) {
		return;
	}
	g_png_cases++;
	diff = malloc((size_t)w * h * 4 * sizeof(float));
	for (size_t i = 0; i < (size_t)w * h * 4; i++) {
		diff[i] = isnan(actual[i]) ? 1 : (float)fmin(1, fabs((double)actual[i] - reference[i]) * 8);
	}
	png_write(t.ident, "actual", w, h, actual);
	png_write(t.ident, "reference", w, h, reference);
	png_write(t.ident, "diff", w, h, diff);
	free(diff);
	[t note:@"pictures: Documents/%s-actual.png, -reference.png, -diff.png", t.ident];
}

static void
png_forget(void)
{
	NSString *documents = [docs_path(@"x") stringByDeletingLastPathComponent];

	for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:documents error:nil]) {
		if ([name hasPrefix:@"pix."] && [name hasSuffix:@".png"]) {
			[NSFileManager.defaultManager removeItemAtPath:[documents stringByAppendingPathComponent:name] error:nil];
		}
	}
}

#pragma mark the shaders: compiled from source here (the device's compiler, as the Metal tab's own sources are)

static NSString *const kPixSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct POut { float4 pos [[position]]; };\n"
"struct DOut { float4 pos [[position]]; float4 color; };\n"
/* one triangle over the whole viewport */
"vertex POut pv_full(uint vid [[vertex_id]]) {\n"
"    POut o;\n"
"    float2 p = float2((vid << 1) & 2, vid & 2);\n"
"    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"    return o;\n"
"}\n"
"fragment float4 pf_solid_f(constant float4 &c [[buffer(0)]]) { return c; }\n"
"fragment uint4 pf_solid_u(constant uint4 &c [[buffer(0)]]) { return c; }\n"
"fragment int4 pf_solid_i(constant int4 &c [[buffer(0)]]) { return c; }\n"
/* a triangle given in pixels (x, y, z, -) with a colour per vertex, in a viewport of size */
"vertex DOut pv_draw(uint vid [[vertex_id]], constant float4 *p [[buffer(0)]], constant float4 *c [[buffer(1)]],\n"
"    constant float2 &size [[buffer(2)]]) {\n"
"    DOut o;\n"
"    o.pos = float4(p[vid].x / size.x * 2.0 - 1.0, 1.0 - p[vid].y / size.y * 2.0, p[vid].z, 1.0);\n"
"    o.color = c[vid];\n"
"    return o;\n"
"}\n"
"fragment float4 pf_color(DOut in [[stage_in]]) { return in.color; }\n"
/* a texture sampled or read at given places, into a buffer */
"kernel void pk_sample(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float2 *uv [[buffer(0)]],\n"
"    device float4 *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"    out[i] = t.sample(s, uv[i], level(0.0));\n"
"}\n"
"kernel void pk_read_f(texture2d<float, access::read> t [[texture(0)]], constant uint2 *at [[buffer(0)]],\n"
"    device float4 *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"    out[i] = t.read(at[i]);\n"
"}\n"
"kernel void pk_read_u(texture2d<uint, access::read> t [[texture(0)]], constant uint2 *at [[buffer(0)]],\n"
"    device uint4 *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"    out[i] = t.read(at[i]);\n"
"}\n"
"kernel void pk_read_i(texture2d<int, access::read> t [[texture(0)]], constant uint2 *at [[buffer(0)]],\n"
"    device int4 *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"    out[i] = t.read(at[i]);\n"
"}\n"
/* (build 32, W10 P2b) constant buffers at offsets 0/16/48/80/256/52: a constant index (pushed into the constant file), an
   index the pixel decides (read through the buffer's descriptor), and the vertex stage */
"fragment float4 pf_ubo_const(constant float4 *u [[buffer(0)]]) { return u[1]; }\n"
"fragment float4 pf_ubo_dyn(POut in [[stage_in]], constant float4 *u [[buffer(0)]], constant uint &k [[buffer(1)]]) {\n"
"    return u[k + (uint(in.pos.x) & 1u)];\n"
"}\n"
"struct UOut { float4 pos [[position]]; float4 color [[flat]]; };\n"
"vertex UOut pv_ubo(uint vid [[vertex_id]], constant float4 *u [[buffer(0)]]) {\n"
"    UOut o;\n"
"    float2 p = float2((vid << 1) & 2, vid & 2);\n"
"    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"    o.color = u[1];\n"
"    return o;\n"
"}\n"
"fragment float4 pf_ubo_flat(UOut in [[stage_in]]) { return in.color; }\n"
/* (build 32, W10 P4.6) buffers over the application's own memory: read and written, a copy of words, a texture written,
   and a buffer reached only through an argument buffer */
"kernel void pk_nc_rw(device uint *a [[buffer(0)]], device uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"    uint v = a[i];\n"
"    o[i] = v ^ 0x5a5a5a5au;\n"
"    a[i] = v * 3u + i;\n"
"}\n"
"kernel void pk_nc_copy(device const uint *a [[buffer(0)]], device uint *o [[buffer(1)]],\n"
"    uint i [[thread_position_in_grid]]) {\n"
"    o[i] = a[i];\n"
"}\n"
"kernel void pk_nc_texwrite(texture2d<uint, access::write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"    t.write(uint4(p.x, p.y, p.x ^ p.y, 0xa5u), p);\n"
"}\n"
"struct NcArgs { device uint *data [[id(0)]]; };\n"
"kernel void pk_nc_arg(constant NcArgs &a [[buffer(0)]], device uint *o [[buffer(1)]], constant uint &n [[buffer(2)]],\n"
"    uint i [[thread_position_in_grid]]) {\n"
"    o[i] = a.data[i] + 7u;\n"
"    a.data[n + i] = i * 5u + 3u;\n"
"}\n";

static id<MTLRenderPipelineState>
render_pipeline(NSString *vertex, NSString *fragment, MTLPixelFormat color, void (^setup)(MTLRenderPipelineDescriptor *),
    NSString **problem)
{
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	NSError *error = nil;
	id<MTLRenderPipelineState> state;

	d.vertexFunction = [g_lib newFunctionWithName:vertex];
	d.fragmentFunction = [g_lib newFunctionWithName:fragment];
	d.colorAttachments[0].pixelFormat = color;
	if (setup != NULL) {
		setup(d);
	}
	state = [g_dev newRenderPipelineStateWithDescriptor:d error:&error];
	if (state == nil) {
		*problem = [NSString stringWithFormat:@"the render pipeline: %@", error.localizedDescription ?: @"nil, no error"];
	}
	return state;
}

#pragma mark setup cases

static void
case_device(PixCase *t, int arg, int op)
{
	NSString *how = nil;

	(void)arg, (void)op;
	if ((g_dev = check_metal_device(&how)) == nil) {
		g_dev_problem = how;
		[t skip:@"no Metal device: %@", how];
		return;
	}
	g_queue = [g_dev newCommandQueue];
	[t note:@"%@: %@", g_dev.name, how];
	[t note:@"32-bit float filtering %d, 4x MSAA %d, Apple families 1/2/3/4 %d%d%d%d", dev_says(@selector(
	    supports32BitFloatFiltering)), [g_dev respondsToSelector:@selector(supportsTextureSampleCount:)] &&
	    [g_dev supportsTextureSampleCount:4], (int)[g_dev supportsFamily:MTLGPUFamilyApple1],
	    (int)[g_dev supportsFamily:MTLGPUFamilyApple2], (int)[g_dev supportsFamily:MTLGPUFamilyApple3],
	    (int)[g_dev supportsFamily:MTLGPUFamilyApple4]];
	if (g_queue == nil) {
		g_dev_problem = @"no command queue";
		g_dev = nil;
		[t fail:@"the device gave no command queue"];
		return;
	}
	[t pass:@"\"%@\" (%@)", g_dev.name, how];
}

static void
case_library(PixCase *t, int arg, int op)
{
	NSError *error = nil;
	NSMutableArray<NSString *> *missing = [NSMutableArray array];
	CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();

	(void)arg, (void)op;
	if (g_dev == nil) {
		g_lib_problem = [NSString stringWithFormat:@"no device: %@", g_dev_problem];
		[t skip:@"%@", g_lib_problem];
		return;
	}
	if ((g_lib = [g_dev newLibraryWithSource:kPixSource options:nil error:&error]) == nil) {
		g_lib_problem = [NSString stringWithFormat:@"the shaders did not compile: %@",
		    error.localizedDescription ?: @"nil, no error"];
		[t fail:@"%@", g_lib_problem];
		return;
	}
	for (NSString *name in @[ @"pv_full", @"pf_solid_f", @"pf_solid_u", @"pf_solid_i", @"pv_draw", @"pf_color",
	    @"pk_sample", @"pk_read_f", @"pk_read_u", @"pk_read_i", @"pf_ubo_const", @"pf_ubo_dyn", @"pv_ubo", @"pf_ubo_flat",
	    @"pk_nc_rw", @"pk_nc_copy", @"pk_nc_texwrite", @"pk_nc_arg" ]) {
		if ([g_lib newFunctionWithName:name] == nil) {
			[missing addObject:name];
		}
	}
	if (missing.count != 0) {
		g_lib_problem = [NSString stringWithFormat:@"the library has no %@", [missing componentsJoinedByString:@", "]];
		g_lib = nil;
		[t fail:@"%@", g_lib_problem];
		return;
	}
	g_pk_sample = [g_dev newComputePipelineStateWithFunction:[g_lib newFunctionWithName:@"pk_sample"] error:&error];
	g_pk_read_f = [g_dev newComputePipelineStateWithFunction:[g_lib newFunctionWithName:@"pk_read_f"] error:&error];
	g_pk_read_u = [g_dev newComputePipelineStateWithFunction:[g_lib newFunctionWithName:@"pk_read_u"] error:&error];
	g_pk_read_i = [g_dev newComputePipelineStateWithFunction:[g_lib newFunctionWithName:@"pk_read_i"] error:&error];
	if (g_pk_sample == nil || g_pk_read_f == nil || g_pk_read_u == nil || g_pk_read_i == nil) {
		[t fail:@"compute pipelines refused (sample %d, read float %d, uint %d, int %d): %@", g_pk_sample != nil,
		    g_pk_read_f != nil, g_pk_read_u != nil, g_pk_read_i != nil, error.localizedDescription ?: @"no error"];
		return;
	}
	[t pass:@"%lu functions from source, 4 compute pipelines (%.2f s)", (unsigned long)g_lib.functionNames.count,
	    CFAbsoluteTimeGetCurrent() - began];
}

static BOOL
lib_ready(PixCase *t)
{
	if (g_lib == nil) {
		[t skip:@"%@", g_dev == nil ? [NSString stringWithFormat:@"no device: %@", g_dev_problem] : g_lib_problem];
		return NO;
	}
	return YES;
}

#pragma mark pix.ci: Core Image on the Metal device against Core Image's software renderer

enum { CI_W = 64, CI_H = 64 };
enum { C_COLOR, C_STEP, C_BLUR };       /* how a filter's result is judged */

static NSString *const ci_rule[] = {
	[C_COLOR] = @"colour: PSNR >= 50 dB",
	[C_STEP] = @"steps: PSNR >= 30 dB",
	[C_BLUR] = @"blur/resampling/edges: max <= 6/255",
};

/* (build 31) a reference computed here, a pixel at a time: a, b and m's pixel in the working space (linear light,
   premultiplied) to the filter's result in the same terms */
typedef void (^ci_px_t)(const double *a, const double *b, const double *m, double *out);

@interface CISpec : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic) int rule;
@property (nonatomic) BOOL kernel;      /* a CIKL kernel of ours: nil is a compile failure, not a missing filter */
@property (nonatomic, copy) CIImage *(^make)(CIImage *a, CIImage *b, CIImage *m);
/* (build 31) the reference computed here, if there is one: per pixel, or the whole 64 x 64 (render:toBitmap:'s rows,
   sRGB RGBAf premultiplied) */
@property (nonatomic, copy) ci_px_t px;
@property (nonatomic, copy) void (^image)(float *out);
@end

@implementation CISpec
@end

/* the pictures: a (opaque: gradients, checks, a little noise), b (premultiplied, its alpha 0.3 to 1), m (a grey mask),
   a 64 x 1 colour map and a 16^3 colour cube; a, b and m's bytes too (the references computed here) */
static CIImage *g_ci_a, *g_ci_b, *g_ci_m, *g_ci_map;
static NSData *g_ci_cube, *g_ci_abytes, *g_ci_bbytes, *g_ci_mbytes;

static uint8_t q8(double x) { return (uint8_t)lround(clamp01(x) * 255); }

static void
ci_inputs(void)
{
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		NSMutableData *a = [NSMutableData dataWithLength:CI_W * CI_H * 4];
		NSMutableData *b = [NSMutableData dataWithLength:CI_W * CI_H * 4];
		NSMutableData *m = [NSMutableData dataWithLength:CI_W * CI_H * 4];
		NSMutableData *map = [NSMutableData dataWithLength:64 * 4];
		NSMutableData *cube = [NSMutableData dataWithLength:16 * 16 * 16 * 4 * sizeof(float)];
		uint8_t *pa = a.mutableBytes, *pb = b.mutableBytes, *pm = m.mutableBytes, *pg = map.mutableBytes;
		float *pc = cube.mutableBytes;
		uint32_t seed = 12345;

		for (int y = 0; y < CI_H; y++) {
			for (int x = 0; x < CI_W; x++) {
				size_t i = ((size_t)y * CI_W + x) * 4;
				double r = x / 63.0, g = y / 63.0, blue = 0.5 + 0.45 * sin((x + 2.0 * y) / 9.0);
				double check = (((x >> 3) + (y >> 3)) & 1) ? 0.08 : -0.08, noise = (rnd01(&seed) - 0.5) * 0.06;
				double alpha = 0.3 + 0.7 * x / 63.0, s = sin(x / 7.0), v = 0.5 + 0.5 * sin(x / 5.0) * cos(y / 7.0);

				pa[i] = q8(0.1 + 0.8 * r + check + noise);
				pa[i + 1] = q8(0.1 + 0.8 * g - check + noise);
				pa[i + 2] = q8(blue + noise);
				pa[i + 3] = 255;
				pb[i] = q8(alpha * (0.9 - 0.8 * g));
				pb[i + 1] = q8(alpha * (0.3 + 0.5 * s * s));
				pb[i + 2] = q8(alpha * 0.6 * g);
				pb[i + 3] = q8(alpha);
				pm[i] = pm[i + 1] = pm[i + 2] = q8(v);
				pm[i + 3] = 255;
			}
		}
		for (int i = 0; i < 64; i++) {
			double t = i / 63.0;

			pg[i * 4] = q8(0.1 + 0.9 * t);
			pg[i * 4 + 1] = q8(0.8 * sin(t * M_PI));
			pg[i * 4 + 2] = q8(0.9 - 0.7 * t);
			pg[i * 4 + 3] = 255;
		}
		for (int bl = 0; bl < 16; bl++) {
			for (int g = 0; g < 16; g++) {
				for (int r = 0; r < 16; r++) {
					float *c = pc + (((size_t)bl * 16 + g) * 16 + r) * 4;

					c[0] = (float)pow(r / 15.0, 0.8);
					c[1] = (float)(0.9 * g / 15.0 + 0.1 * bl / 15.0);
					c[2] = (float)(0.85 * bl / 15.0 + 0.1);
					c[3] = 1;
				}
			}
		}
		g_ci_a = [CIImage imageWithBitmapData:a bytesPerRow:CI_W * 4 size:CGSizeMake(CI_W, CI_H) format:kCIFormatRGBA8
		    colorSpace:g_srgb];
		g_ci_b = [CIImage imageWithBitmapData:b bytesPerRow:CI_W * 4 size:CGSizeMake(CI_W, CI_H) format:kCIFormatRGBA8
		    colorSpace:g_srgb];
		g_ci_m = [CIImage imageWithBitmapData:m bytesPerRow:CI_W * 4 size:CGSizeMake(CI_W, CI_H) format:kCIFormatRGBA8
		    colorSpace:g_srgb];
		g_ci_map = [CIImage imageWithBitmapData:map bytesPerRow:64 * 4 size:CGSizeMake(64, 1) format:kCIFormatRGBA8
		    colorSpace:g_srgb];
		g_ci_cube = cube;
		g_ci_abytes = a;
		g_ci_bbytes = b;
		g_ci_mbytes = m;
	});
}

/* the keys F() was given that its filter does not have (inputKeys): left out, and said by the case */
static NSMutableArray<NSString *> *g_ci_unset;

/* a built-in filter on input (nil, or a filter with no inputImage: a generator) with params; nil when the system has no
   such filter. Only the keys the filter has are set (build 30 gave the generators inputImage: NSUnknownKeyException). */
static CIImage *
F(NSString *name, CIImage *input, NSDictionary *params)
{
	CIFilter *filter = [CIFilter filterWithName:name];
	NSArray<NSString *> *keys;

	if (filter == nil) {
		return nil;
	}
	[filter setDefaults];
	keys = filter.inputKeys;
	if (input != nil && [keys containsObject:kCIInputImageKey]) {
		[filter setValue:input forKey:kCIInputImageKey];
	}
	for (NSString *key in params) {
		if ([keys containsObject:key]) {
			[filter setValue:params[key] forKey:key];
		} else {
			[g_ci_unset addObject:[NSString stringWithFormat:@"%@.%@", name, key]];
		}
	}
	return filter.outputImage;
}

/* a pixel of picture bytes as Core Image's working space holds it: the sRGB curve undone on the colour unpremultiplied,
   premultiplied again (the default working space is linear sRGB: the same primaries, no matrix) */
static void
ci_linear(NSData *bytes, size_t i, double out[4])
{
	const uint8_t *p = (const uint8_t *)bytes.bytes + i * 4;
	double alpha = p[3] / 255.0;

	for (int c = 0; c < 3; c++) {
		out[c] = alpha > 0 ? srgb_to_linear(fmin(1, p[c] / 255.0 / alpha)) * alpha : 0;
	}
	out[3] = alpha;
}

/* a working-space value as render:toBitmap: gives it in sRGB RGBAf: the curve on the unpremultiplied colour (mirrored
   below 0, as the extended range's), premultiplied again */
static void
ci_encode(const double v[4], float out[4])
{
	double alpha = v[3];

	for (int c = 0; c < 3; c++) {
		double u = alpha > 0 ? v[c] / alpha : 0;

		out[c] = (float)((u < 0 ? -linear_to_srgb(-u) : linear_to_srgb(u)) * alpha);
	}
	out[3] = (float)alpha;
}

/* the reference computed here of s over the whole 64 x 64, or NO (none) */
static BOOL
ci_reference(CISpec *s, float *out)
{
	if (s.image != nil) {
		s.image(out);
		return YES;
	}
	if (s.px == nil) {
		return NO;
	}
	for (size_t i = 0; i < (size_t)CI_W * CI_H; i++) {
		double a[4], b[4], m[4], v[4];

		ci_linear(g_ci_abytes, i, a);
		ci_linear(g_ci_bbytes, i, b);
		ci_linear(g_ci_mbytes, i, m);
		s.px(a, b, m, v);
		ci_encode(v, out + i * 4);
	}
	return YES;
}

/* the zoom of the two scale cases: 2x about the picture's centre, so the 64 x 64 kept is its middle 32 x 32 grown --
   the same whichever way up the rows are counted */
static CGAffineTransform
ci_zoom2(void)
{
	return CGAffineTransformTranslate(CGAffineTransformScale(CGAffineTransformMakeTranslation(32, 32), 2, 2), -32, -32);
}

/*
 * The scale cases' references: output pixel x (its centre x + 0.5) samples picture a at 32 + (x + 0.5 - 32) / 2 =
 * x / 2 + 16.25, in both directions. Nearest: texel 16 + x / 2 (never on a texel's edge). Linear: between texel centres,
 * u = x / 2 + 15.75 -- weights 3/4 and 1/4, exact in any GPU's sub-texel steps -- in linear light, Core Image's working
 * space (interpolated in sRGB instead, the checks and noise of a move it by 3/255 at most: under the 6/255 allowed).
 */
static void
ci_ref_zoom(float *out, BOOL linear)
{
	for (int y = 0; y < CI_H; y++) {
		for (int x = 0; x < CI_W; x++) {
			double v[4] = { 0, 0, 0, 0 };

			if (!linear) {
				ci_linear(g_ci_abytes, (size_t)(16 + y / 2) * CI_W + (size_t)(16 + x / 2), v);
			} else {
				double ux = x / 2.0 + 15.75, uy = y / 2.0 + 15.75;
				int x0 = (int)floor(ux), y0 = (int)floor(uy);
				double fx = ux - x0, fy = uy - y0;

				for (int k = 0; k < 4; k++) {
					double p[4], w = (k & 1 ? fx : 1 - fx) * (k & 2 ? fy : 1 - fy);

					ci_linear(g_ci_abytes, (size_t)(y0 + (k >> 1)) * CI_W + (size_t)(x0 + (k & 1)), p);
					for (int c = 0; c < 4; c++) {
						v[c] += w * p[c];
					}
				}
			}
			ci_encode(v, out + ((size_t)y * CI_W + x) * 4);
		}
	}
}

static CIVector *V2(CGFloat x, CGFloat y) { return [CIVector vectorWithX:x Y:y]; }
static CIVector *V4(CGFloat x, CGFloat y, CGFloat z, CGFloat w) { return [CIVector vectorWithX:x Y:y Z:z W:w]; }
static CIColor *RGB(CGFloat r, CGFloat g, CGFloat b) { return [CIColor colorWithRed:r green:g blue:b]; }

typedef CIImage *(^ci_make_t)(CIImage *a, CIImage *b, CIImage *m);

static void
spec(NSMutableArray<CISpec *> *specs, NSString *key, int rule, BOOL kernel, ci_make_t make)
{
	CISpec *s = [CISpec new];

	s.key = key;
	s.rule = rule;
	s.kernel = kernel;
	s.make = make;
	[specs addObject:s];
}

/* a filter of one input and parameters, the input as given (colour) or clamped to its extent first (blurs) */
static void
plain(NSMutableArray<CISpec *> *specs, NSString *name, int rule, NSDictionary *params)
{
	spec(specs, name, rule, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
		(void)b, (void)m;
		return F(name, rule == C_BLUR ? [a imageByClampingToExtent] : a, params);
	});
}

/* a blend of b (the foreground) over a */
static void
blend(NSMutableArray<CISpec *> *specs, NSString *name)
{
	spec(specs, name, C_COLOR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
		(void)m;
		return F(name, b, @{ kCIInputBackgroundImageKey: a });
	});
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
/* the three CIKL kernels: a colour kernel, a warp, and a general kernel that samples its neighbours */
static NSString *const kKLColor = @
"kernel vec4 pix_tone(__sample s, float k) {\n"
"    float l = dot(s.rgb, vec3(0.2126, 0.7152, 0.0722));\n"
"    vec3 c = clamp(mix(vec3(l), s.rgb, k), 0.0, 1.0);\n"
"    return vec4(pow(c, vec3(0.8)), s.a);\n"
"}\n";
static NSString *const kKLWarp = @
"kernel vec2 pix_wave(float a) {\n"
"    vec2 d = destCoord();\n"
"    return vec2(d.x + a * sin(d.y / 6.0), d.y + a * cos(d.x / 7.0));\n"
"}\n";
static NSString *const kKLGeneral = @
"kernel vec4 pix_detail(sampler s) {\n"
"    vec2 d = destCoord();\n"
"    vec4 c = sample(s, samplerTransform(s, d));\n"
"    vec4 n = sample(s, samplerTransform(s, d + vec2(-1.0, 0.0))) + sample(s, samplerTransform(s, d + vec2(1.0, 0.0)))\n"
"        + sample(s, samplerTransform(s, d + vec2(0.0, -1.0))) + sample(s, samplerTransform(s, d + vec2(0.0, 1.0)));\n"
"    return vec4(clamp(c.rgb * 2.0 - n.rgb * 0.25, 0.0, 1.0), c.a);\n"
"}\n";

/*
 * (build 31) The references computed here, for the filters whose arithmetic is known: Apple's documented formula, or
 * one that the working space cannot change. All in the working space -- linear light, premultiplied (ci_linear) --
 * as Core Image applies a filter, with the parameters ci_specs gives. Picture a is opaque, so its premultiplied and
 * unpremultiplied colours are the same. Not here, and judged against OpenGL ES instead: the filters whose exact formula
 * or working space Core Image does not document (hue, saturation, sepia, monochrome, invert, posterize, threshold, the
 * blurs' kernels, the other blend modes); a guess there would be a FAIL of the test, not of the driver.
 */
static void
ci_ref(NSArray<CISpec *> *specs, NSString *key, ci_px_t px)
{
	for (CISpec *s in specs) {
		if ([s.key isEqualToString:key]) {
			s.px = px;
		}
	}
}

static void
ci_attach_references(NSArray<CISpec *> *s)
{
	ci_ref(s, @"identity", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		memcpy(o, a, 4 * sizeof(double));
	});
	/* s.r = dot(s, inputRVector) ... + inputBiasVector */
	ci_ref(s, @"CIColorMatrix", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		o[0] = 0.9 * a[0] + 0.1 * a[1] + 0.02;
		o[1] = 0.05 * a[0] + 0.8 * a[1] + 0.15 * a[2];
		o[2] = 0.2 * a[1] + 0.7 * a[2] + 0.05;
		o[3] = a[3];
	});
	ci_ref(s, @"CIColorClamp", ^(const double *a, const double *b, const double *m, double *o) {
		static const double lo[4] = { 0.1, 0.15, 0.2, 0 }, hi[4] = { 0.8, 0.9, 0.85, 1 };

		(void)b, (void)m;
		for (int c = 0; c < 4; c++) {
			o[c] = fmin(hi[c], fmax(lo[c], a[c]));
		}
	});
	/* s.rgb * pow(2.0, ev) */
	ci_ref(s, @"CIExposureAdjust", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		for (int c = 0; c < 3; c++) {
			o[c] = a[c] * pow(2.0, 0.5);
		}
		o[3] = a[3];
	});
	/* pow(s.rgb, vec3(power)) */
	ci_ref(s, @"CIGammaAdjust", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		for (int c = 0; c < 3; c++) {
			o[c] = pow(a[c], 0.75);
		}
		o[3] = a[3];
	});
	/* s.c = k.x + k.y * s.c + k.z * s.c^2 + k.w * s.c^3, each channel its coefficients */
	ci_ref(s, @"CIColorPolynomial", ^(const double *a, const double *b, const double *m, double *o) {
		static const double k[4][4] = { { 0, 1.1, -0.2, 0.1 }, { 0.02, 0.9, 0.1, 0 }, { 0, 1, 0, -0.05 }, { 0, 1, 0, 0 } };

		(void)b, (void)m;
		for (int c = 0; c < 4; c++) {
			o[c] = k[c][0] + k[c][1] * a[c] + k[c][2] * a[c] * a[c] + k[c][3] * a[c] * a[c] * a[c];
		}
	});
	/* grey of max(r, g, b) / min(r, g, b): a monotonic curve keeps which channel is largest, so the working space
	   does not matter */
	ci_ref(s, @"CIMaximumComponent", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		o[0] = o[1] = o[2] = fmax(a[0], fmax(a[1], a[2]));
		o[3] = a[3];
	});
	ci_ref(s, @"CIMinimumComponent", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		o[0] = o[1] = o[2] = fmin(a[0], fmin(a[1], a[2]));
		o[3] = a[3];
	});
	/* the sRGB curve, either way, on the working-space values: what their names say */
	ci_ref(s, @"CISRGBToneCurveToLinear", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		for (int c = 0; c < 3; c++) {
			o[c] = srgb_to_linear(a[c]);
		}
		o[3] = a[3];
	});
	ci_ref(s, @"CILinearToSRGBToneCurve", ^(const double *a, const double *b, const double *m, double *o) {
		(void)b, (void)m;
		for (int c = 0; c < 3; c++) {
			o[c] = linear_to_srgb(a[c]);
		}
		o[3] = a[3];
	});
	/* Porter-Duff and the separable blend modes on premultiplied colour (b the source, a the opaque backdrop):
	   over b + a (1 - ab); multiply b a + b (1 - aa) + a (1 - ab); screen b + a - b a */
	ci_ref(s, @"CISourceOverCompositing", ^(const double *a, const double *b, const double *m, double *o) {
		(void)m;
		for (int c = 0; c < 4; c++) {
			o[c] = b[c] + a[c] * (1 - b[3]);
		}
	});
	ci_ref(s, @"CIMultiplyBlendMode", ^(const double *a, const double *b, const double *m, double *o) {
		(void)m;
		for (int c = 0; c < 3; c++) {
			o[c] = b[c] * a[c] + b[c] * (1 - a[3]) + a[c] * (1 - b[3]);
		}
		o[3] = b[3] + a[3] - b[3] * a[3];
	});
	ci_ref(s, @"CIScreenBlendMode", ^(const double *a, const double *b, const double *m, double *o) {
		(void)m;
		for (int c = 0; c < 4; c++) {
			o[c] = b[c] + a[c] - b[c] * a[c];
		}
	});
	for (CISpec *z in s) {
		if ([z.key isEqualToString:@"scale.nearest2x"] || [z.key isEqualToString:@"scale.linear2x"]) {
			BOOL linear = [z.key isEqualToString:@"scale.linear2x"];

			z.image = ^(float *out) {
				ci_ref_zoom(out, linear);
			};
		}
	}
}

static NSArray<CISpec *> *
ci_specs(void)
{
	static NSArray<CISpec *> *specs;
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		NSMutableArray<CISpec *> *s = [NSMutableArray array];

		/* (build 31) picture a itself, no filter: what every other case stands on -- a bitmap in, rendered out */
		spec(s, @"identity", C_COLOR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			(void)b, (void)m;
			return a;
		});
		/* colour */
		plain(s, @"CIColorControls", C_COLOR, @{ @"inputSaturation": @1.4, @"inputBrightness": @0.05,
		    @"inputContrast": @1.2 });
		plain(s, @"CIColorMatrix", C_COLOR, @{ @"inputRVector": V4(0.9, 0.1, 0, 0), @"inputGVector": V4(0.05, 0.8, 0.15, 0),
		    @"inputBVector": V4(0, 0.2, 0.7, 0), @"inputAVector": V4(0, 0, 0, 1), @"inputBiasVector": V4(0.02, 0, 0.05, 0) });
		plain(s, @"CIColorClamp", C_COLOR, @{ @"inputMinComponents": V4(0.1, 0.15, 0.2, 0),
		    @"inputMaxComponents": V4(0.8, 0.9, 0.85, 1) });
		plain(s, @"CIColorInvert", C_COLOR, @{});
		plain(s, @"CIColorMonochrome", C_COLOR, @{ @"inputColor": RGB(0.6, 0.45, 0.3), @"inputIntensity": @0.8 });
		plain(s, @"CIExposureAdjust", C_COLOR, @{ @"inputEV": @0.5 });
		plain(s, @"CIGammaAdjust", C_COLOR, @{ @"inputPower": @0.75 });
		plain(s, @"CIHueAdjust", C_COLOR, @{ @"inputAngle": @1.0 });
		plain(s, @"CISepiaTone", C_COLOR, @{ @"inputIntensity": @0.8 });
		plain(s, @"CIVibrance", C_COLOR, @{ @"inputAmount": @0.6 });
		plain(s, @"CIWhitePointAdjust", C_COLOR, @{ @"inputColor": RGB(0.9, 0.95, 1.0) });
		plain(s, @"CITemperatureAndTint", C_COLOR, @{ @"inputNeutral": V2(6500, 0), @"inputTargetNeutral": V2(5000, 10) });
		plain(s, @"CIToneCurve", C_COLOR, @{ @"inputPoint0": V2(0, 0.05), @"inputPoint1": V2(0.25, 0.2),
		    @"inputPoint2": V2(0.5, 0.55), @"inputPoint3": V2(0.75, 0.8), @"inputPoint4": V2(1, 0.95) });
		plain(s, @"CIColorPolynomial", C_COLOR, @{ @"inputRedCoefficients": V4(0, 1.1, -0.2, 0.1),
		    @"inputGreenCoefficients": V4(0.02, 0.9, 0.1, 0), @"inputBlueCoefficients": V4(0, 1, 0, -0.05),
		    @"inputAlphaCoefficients": V4(0, 1, 0, 0) });
		plain(s, @"CIFalseColor", C_COLOR, @{ @"inputColor0": RGB(0.1, 0, 0.3), @"inputColor1": RGB(1, 0.9, 0.4) });
		plain(s, @"CIMaximumComponent", C_COLOR, @{});
		plain(s, @"CIMinimumComponent", C_COLOR, @{});
		plain(s, @"CIPhotoEffectChrome", C_COLOR, @{});
		plain(s, @"CIPhotoEffectNoir", C_COLOR, @{});
		spec(s, @"CIColorCube", C_COLOR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			(void)b, (void)m;
			return F(@"CIColorCube", a, @{ @"inputCubeDimension": @16, @"inputCubeData": g_ci_cube });
		});
		plain(s, @"CILinearToSRGBToneCurve", C_COLOR, @{});
		plain(s, @"CISRGBToneCurveToLinear", C_COLOR, @{});
		plain(s, @"CIVignette", C_COLOR, @{ @"inputIntensity": @0.8, @"inputRadius": @1.5 });
		spec(s, @"CIColorMap", C_COLOR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			(void)b, (void)m;
			return F(@"CIColorMap", a, @{ @"inputGradientImage": g_ci_map });
		});
		plain(s, @"CIHighlightShadowAdjust", C_COLOR, @{ @"inputHighlightAmount": @0.7, @"inputShadowAmount": @0.5,
		    @"inputRadius": @0 });
		blend(s, @"CISourceOverCompositing");
		blend(s, @"CIMultiplyBlendMode");
		blend(s, @"CIScreenBlendMode");
		blend(s, @"CIOverlayBlendMode");
		blend(s, @"CIDifferenceBlendMode");
		blend(s, @"CISoftLightBlendMode");
		blend(s, @"CIColorDodgeBlendMode");
		blend(s, @"CILuminosityBlendMode");
		spec(s, @"CIBlendWithMask", C_COLOR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			return F(@"CIBlendWithMask", b, @{ kCIInputBackgroundImageKey: a, @"inputMaskImage": m });
		});
		plain(s, @"CILinearGradient", C_COLOR, @{ @"inputPoint0": V2(5, 10), @"inputPoint1": V2(60, 50),
		    @"inputColor0": RGB(0.9, 0.2, 0.1), @"inputColor1": RGB(0.1, 0.4, 0.9) });
		plain(s, @"CIRadialGradient", C_COLOR, @{ @"inputCenter": V2(30, 34), @"inputRadius0": @5, @"inputRadius1": @30,
		    @"inputColor0": RGB(1, 0.9, 0.3), @"inputColor1": RGB(0.2, 0.1, 0.5) });
		plain(s, @"CIAreaHistogram", C_COLOR, @{ @"inputExtent": V4(0, 0, CI_W, CI_H), @"inputCount": @64,
		    @"inputScale": @16 });
		/* steps: a value at a threshold may go either way, so a few pixels a whole step apart are allowed */
		plain(s, @"CIColorPosterize", C_STEP, @{ @"inputLevels": @6 });
		plain(s, @"CIColorThreshold", C_STEP, @{ @"inputThreshold": @0.5 });
		/* blurs, resampling, edges: the input clamped to its extent, the result cropped back to it */
		plain(s, @"CICheckerboardGenerator", C_BLUR, @{ @"inputCenter": V2(0, 0), @"inputColor0": RGB(0.9, 0.85, 0.2),
		    @"inputColor1": RGB(0.1, 0.2, 0.6), @"inputWidth": @8, @"inputSharpness": @1 });
		plain(s, @"CIStripesGenerator", C_BLUR, @{ @"inputCenter": V2(0, 0), @"inputColor0": RGB(0.8, 0.3, 0.3),
		    @"inputColor1": RGB(0.2, 0.7, 0.5), @"inputWidth": @6, @"inputSharpness": @1 });
		plain(s, @"CIGaussianBlur", C_BLUR, @{ @"inputRadius": @3 });
		plain(s, @"CIBoxBlur", C_BLUR, @{ @"inputRadius": @5 });
		plain(s, @"CIDiscBlur", C_BLUR, @{ @"inputRadius": @4 });
		plain(s, @"CIMotionBlur", C_BLUR, @{ @"inputRadius": @6, @"inputAngle": @0.5 });
		plain(s, @"CIZoomBlur", C_BLUR, @{ @"inputCenter": V2(30, 34), @"inputAmount": @6 });
		plain(s, @"CIMorphologyMaximum", C_BLUR, @{ @"inputRadius": @2 });
		plain(s, @"CIUnsharpMask", C_BLUR, @{ @"inputRadius": @2.5, @"inputIntensity": @0.6 });
		plain(s, @"CISharpenLuminance", C_BLUR, @{ @"inputSharpness": @0.6 });
		plain(s, @"CIBloom", C_BLUR, @{ @"inputRadius": @4, @"inputIntensity": @0.6 });
		spec(s, @"CIMaskedVariableBlur", C_BLUR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			(void)b;
			return F(@"CIMaskedVariableBlur", [a imageByClampingToExtent], @{ @"inputMask": m, @"inputRadius": @4 });
		});
		plain(s, @"CILanczosScaleTransform", C_BLUR, @{ @"inputScale": @0.6, @"inputAspectRatio": @1 });
		plain(s, @"CIBicubicScaleTransform", C_BLUR, @{ @"inputScale": @0.75, @"inputAspectRatio": @1, @"inputB": @0,
		    @"inputC": @0.75 });
		{
			CGAffineTransform turn = CGAffineTransformMakeTranslation(32, 32);

			turn = CGAffineTransformRotate(turn, 15 * M_PI / 180);
			turn = CGAffineTransformScale(turn, 0.9, 0.9);
			turn = CGAffineTransformTranslate(turn, -32, -32);
			plain(s, @"CIAffineTransform", C_BLUR, @{ @"inputTransform": [NSValue valueWithCGAffineTransform:turn] });
		}
		plain(s, @"CIPerspectiveTransform", C_BLUR, @{ @"inputTopLeft": V2(4, 60), @"inputTopRight": V2(58, 62),
		    @"inputBottomRight": V2(62, 2), @"inputBottomLeft": V2(2, 6) });
		/* (build 31) an affine scale whose sampling is named, so that its result is known: 2x about the centre */
		spec(s, @"scale.nearest2x", C_BLUR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			(void)b, (void)m;
			return [[a imageBySamplingNearest] imageByApplyingTransform:ci_zoom2()];
		});
		spec(s, @"scale.linear2x", C_BLUR, NO, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			(void)b, (void)m;
			return [[[a imageByClampingToExtent] imageBySamplingLinear] imageByApplyingTransform:ci_zoom2()];
		});
		plain(s, @"CIPixellate", C_BLUR, @{ @"inputCenter": V2(0, 0), @"inputScale": @8 });
		plain(s, @"CIEdges", C_BLUR, @{ @"inputIntensity": @2 });
		plain(s, @"CITwirlDistortion", C_BLUR, @{ @"inputCenter": V2(32, 32), @"inputRadius": @24, @"inputAngle": @2 });
		{
			const CGFloat w3[9] = { 0.5, -1, 0, -1, 4.5, -1, 0, -1, 0 };

			plain(s, @"CIConvolution3X3", C_BLUR, @{ @"inputWeights": [CIVector vectorWithValues:w3 count:9],
			    @"inputBias": @0 });
		}
		plain(s, @"CIAreaAverage", C_BLUR, @{ @"inputExtent": V4(0, 0, CI_W, CI_H) });
		/* our own CIKL */
		spec(s, @"kl.color", C_COLOR, YES, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			CIColorKernel *k = [CIColorKernel kernelWithString:kKLColor];

			(void)b, (void)m;
			return k == nil ? nil : [k applyWithExtent:a.extent arguments:@[ a, @1.6 ]];
		});
		spec(s, @"kl.warp", C_BLUR, YES, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			CIWarpKernel *k = [CIWarpKernel kernelWithString:kKLWarp];

			(void)b, (void)m;
			return k == nil ? nil : [k applyWithExtent:a.extent roiCallback:^CGRect(int index, CGRect rect) {
				(void)index;
				return CGRectInset(rect, -4, -4);
			} inputImage:[a imageByClampingToExtent] arguments:@[ @3.0 ]];
		});
		spec(s, @"kl.general", C_BLUR, YES, ^CIImage *(CIImage *a, CIImage *b, CIImage *m) {
			CIKernel *k = [CIKernel kernelWithString:kKLGeneral];

			(void)b, (void)m;
			return k == nil ? nil : [k applyWithExtent:a.extent roiCallback:^CGRect(int index, CGRect rect) {
				(void)index;
				return CGRectInset(rect, -1, -1);
			} arguments:@[ [a imageByClampingToExtent] ]];
		});
		ci_attach_references(s);
		specs = s;
	});
	return specs;
}
#pragma clang diagnostic pop

static void
case_ci_context(PixCase *t, int arg, int op)
{
	NSDictionary *metal = @{ kCIContextWorkingFormat: @(kCIFormatRGBAh), kCIContextCacheIntermediates: @NO };
	NSDictionary *soft = @{ kCIContextWorkingFormat: @(kCIFormatRGBAh), kCIContextCacheIntermediates: @NO,
		                kCIContextUseSoftwareRenderer: @YES };
	CIImage *one = [[CIImage imageWithColor:[CIColor colorWithRed:0.2 green:0.6 blue:0.9 alpha:1]]
	    imageByCroppingToRect:CGRectMake(0, 0, 8, 8)];
	float got[8 * 8 * 4], want[8 * 8 * 4];
	double worst = 0;

	(void)arg, (void)op;
	if (g_dev == nil) {
		g_ci_problem = [NSString stringWithFormat:@"no device: %@", g_dev_problem];
		[t skip:@"%@", g_ci_problem];
		return;
	}
	g_ci_metal = [CIContext contextWithMTLDevice:g_dev options:metal];
	g_ci_soft = [CIContext contextWithOptions:soft];
	if (g_ci_metal == nil || g_ci_soft == nil) {
		g_ci_problem = [NSString stringWithFormat:@"no %s CIContext", g_ci_metal == nil ? "Metal" : "software"];
		g_ci_metal = g_ci_soft = nil;
		[t fail:@"%@", g_ci_problem];
		return;
	}
	[t note:@"working format asked RGBAh (%d): Metal's %d, software's %d", (int)kCIFormatRGBAh,
	    (int)g_ci_metal.workingFormat, (int)g_ci_soft.workingFormat];
	for (size_t i = 0; i < sizeof(got) / sizeof(got[0]); i++) {
		got[i] = want[i] = -12345;
	}
	ci_inputs();
	[g_ci_metal render:one toBitmap:got rowBytes:8 * 16 bounds:CGRectMake(0, 0, 8, 8) format:kCIFormatRGBAf
	    colorSpace:g_srgb];
	[g_ci_soft render:one toBitmap:want rowBytes:8 * 16 bounds:CGRectMake(0, 0, 8, 8) format:kCIFormatRGBAf
	    colorSpace:g_srgb];
	for (size_t i = 0; i < sizeof(got) / sizeof(got[0]); i++) {
		worst = fmax(worst, fabs((double)got[i] - want[i]));
	}
	if (got[0] == -12345 || want[0] == -12345 || worst > 2 / 255.0) {
		g_ci_problem = [NSString stringWithFormat:@"a flat colour came back (%.3f %.3f %.3f %.3f) from Metal, "
		    "(%.3f %.3f %.3f %.3f) from the software renderer", got[0], got[1], got[2], got[3], want[0], want[1], want[2],
		    want[3]];
		g_ci_metal = g_ci_soft = nil;
		[t fail:@"%@", g_ci_problem];
		return;
	}
	[t pass:@"a Metal CIContext and a software one; a flat colour the same from both (%.3f %.3f %.3f)", got[0], got[1],
	    got[2]];
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
/* image rendered over r into out (w values a row) by the OpenGL ES context: its EAGLContext current on this thread for
   the call, as Core Image's EAGL contexts want */
static void
ci_render_gl(CIContext *context, CIImage *image, float *out, unsigned w, CGRect r)
{
	EAGLContext *was = [EAGLContext currentContext];

	[EAGLContext setCurrentContext:g_eagl];
	[context render:image toBitmap:out rowBytes:(ptrdiff_t)w * 16 bounds:r format:kCIFormatRGBAf colorSpace:g_srgb];
	[EAGLContext setCurrentContext:was];
}

/*
 * (build 31) The second opinion: a CIContext on OpenGL ES (EAGL), the port's other GPU driver, for the pix.ci cases the
 * software renderer draws nothing for and nothing here computes. Made once a run, checked on a flat colour, and a
 * filter drawn through it here -- so that a GL that takes the application down does it in this case, which is then
 * marked, and the run goes on without GL. No context, or nothing drawn, is a SKIP (the cases say "no GL reference");
 * a wrong flat colour is a FAIL of GL itself, and it is not used.
 */
static void
case_ci_gl(PixCase *t, int arg, int op)
{
	NSDictionary *options = @{ kCIContextWorkingFormat: @(kCIFormatRGBAh), kCIContextCacheIntermediates: @NO };
	CIImage *one = [[CIImage imageWithColor:[CIColor colorWithRed:0.2 green:0.6 blue:0.9 alpha:1]]
	    imageByCroppingToRect:CGRectMake(0, 0, 8, 8)], *filtered;
	static const float want[4] = { 0.2f, 0.6f, 0.9f, 1 };
	float got[8 * 8 * 4], *picture;
	double worst = 0;
	long written = 0;
	int api = 3;
	CIContext *context;

	(void)arg, (void)op;
	g_ci_gl = nil;
	if ((g_eagl = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3]) == nil) {
		api = 2;
		g_eagl = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
	}
	if (g_eagl == nil) {
		g_gl_problem = @"no OpenGL ES context (EAGLContext, ES 3 or 2)";
		[t skip:@"%@: no GL reference", g_gl_problem];
		return;
	}
	if ((context = [CIContext contextWithEAGLContext:g_eagl options:options]) == nil) {
		g_gl_problem = @"no CIContext on the OpenGL ES context";
		[t skip:@"%@: no GL reference", g_gl_problem];
		return;
	}
	for (size_t i = 0; i < sizeof(got) / sizeof(got[0]); i++) {
		got[i] = -12345;
	}
	ci_render_gl(context, one, got, 8, CGRectMake(0, 0, 8, 8));
	for (size_t i = 0; i < sizeof(got) / sizeof(got[0]); i++) {
		worst = fmax(worst, got[i] == -12345 ? INFINITY : fabs((double)got[i] - want[i % 4]));
		written += got[i] != -12345;
	}
	if (written == 0) {
		g_gl_problem = @"the OpenGL ES CIContext drew nothing (a flat colour)";
		[t skip:@"%@: no GL reference", g_gl_problem];
		return;
	}
	if (worst > 2 / 255.0) {
		g_gl_problem = [NSString stringWithFormat:@"the OpenGL ES CIContext drew a flat colour (0.2 0.6 0.9 1) as (%.3f %.3f "
		    "%.3f %.3f)", got[0], got[1], got[2], got[3]];
		[t fail:@"%@ (%ld of 256 values written): not used as a reference", g_gl_problem, written];
		return;
	}
	ci_inputs();
	filtered = F(@"CIColorMatrix", g_ci_a, @{ @"inputRVector": V4(0.9, 0.1, 0, 0) });
	picture = malloc((size_t)CI_W * CI_H * 16);
	for (size_t i = 0; i < (size_t)CI_W * CI_H * 4; i++) {
		picture[i] = -12345;
	}
	written = 0;
	if (filtered != nil) {
		ci_render_gl(context, filtered, picture, CI_W, CGRectMake(0, 0, CI_W, CI_H));
	}
	for (size_t i = 0; i < (size_t)CI_W * CI_H * 4; i++) {
		written += picture[i] != -12345;
	}
	free(picture);
	[t note:@"a filter (CIColorMatrix of the 64 x 64 picture) through it: %ld of %d values written", written,
	    CI_W * CI_H * 4];
	g_ci_gl = context;
	g_gl_problem = nil;
	[t pass:@"a CIContext on OpenGL ES %d (EAGL); a flat colour right (%.3f %.3f %.3f)", api, got[0], got[1], got[2]];
}
#pragma clang diagnostic pop

/* how many of n values a renderer left as they were (-12345), and whether every one it wrote is zero */
static long
ci_unwritten(const float *v, size_t n, BOOL *all_zero)
{
	long left = 0;

	*all_zero = YES;
	for (size_t i = 0; i < n; i++) {
		left += v[i] == -12345;
		*all_zero = *all_zero && (v[i] == -12345 || v[i] == 0);
	}
	return left;
}

/* got against want, in 8 bits (clamped to 0..1): the measure, the values got left unwritten, want's NaNs */
static void
ci_compare(const float *got, const float *want, size_t n, struct pix_m *m, long *unwritten_got, long *nan_want)
{
	memset(m, 0, sizeof(*m));
	*unwritten_got = *nan_want = 0;
	for (size_t i = 0; i < n; i++) {
		double a = got[i], b = want[i], d;

		*unwritten_got += a == -12345;
		if (isnan(b) || isinf(b)) {
			(*nan_want)++;
			continue;
		}
		if (isnan(a) || isinf(a)) {
			m->nan++;
			continue;
		}
		d = fabs(round(clamp01(a) * 255) - round(clamp01(b) * 255));
		m->maxerr = fmax(m->maxerr, d);
		m->se += (clamp01(a) - clamp01(b)) * (clamp01(a) - clamp01(b));
		m->n++;
	}
}

static BOOL
ci_rule_met(int rule, const struct pix_m *m)
{
	switch (rule) {
	case C_COLOR:
		return m_psnr(m) >= 50;
	case C_STEP:
		return m_psnr(m) >= 30;
	default:
		return m->maxerr <= 6;
	}
}

static NSString *
m_text(const struct pix_m *m)
{
	double p = m_psnr(m);

	return [NSString stringWithFormat:@"psnr %@, max %.0f/255", isinf(p) ? @"inf" : [NSString stringWithFormat:@"%.1f",
	    p], m->maxerr];
}

static void
case_ci(PixCase *t, int index, int op)
{
	CISpec *s = ci_specs()[(NSUInteger)index];
	CIImage *out;
	CGRect full = CGRectMake(0, 0, CI_W, CI_H), r;
	unsigned w, h;
	size_t count;
	float *got, *want, *gl = NULL;
	long unwritten_got = 0, nan_want = 0, gl_unwritten = 0;
	struct pix_m m = { 0 };
	BOOL ok, whole, soft_zero, gl_zero = YES, gl_drew = NO;
	const char *against = NULL;
	NSString *why_not_cpu, *why_not_gl;

	(void)op;
	if (g_ci_metal == nil) {
		[t skip:@"%@", g_ci_problem];
		return;
	}
	ci_inputs();
	g_ci_unset = [NSMutableArray array];
	out = s.make(g_ci_a, g_ci_b, g_ci_m);
	if (g_ci_unset.count != 0) {
		[t note:@"keys the filter does not have, not set: %@", [g_ci_unset componentsJoinedByString:@", "]];
	}
	g_ci_unset = nil;
	if (out == nil) {
		if (s.kernel) {
			[t fail:@"the CIKL kernel did not compile"];
		} else {
			[t skip:@"no %@ in this system's Core Image", s.key];
		}
		return;
	}
	r = out.extent;
	r = CGRectIsInfinite(r) ? full : CGRectIntersection(CGRectIntegral(r), full);
	if (CGRectIsEmpty(r) || CGRectIsNull(r)) {
		[t fail:@"the result is empty (extent %@)", NSStringFromCGRect(out.extent)];
		return;
	}
	w = (unsigned)r.size.width;
	h = (unsigned)r.size.height;
	whole = CGRectEqualToRect(r, full);
	count = (size_t)w * h * 4;
	got = malloc(count * sizeof(float));
	want = malloc(count * sizeof(float));
	for (size_t i = 0; i < count; i++) {
		got[i] = want[i] = -12345;
	}
	[g_ci_metal render:out toBitmap:got rowBytes:(ptrdiff_t)w * 16 bounds:r format:kCIFormatRGBAf colorSpace:g_srgb];
	if (g_ci_soft != nil) {
		[g_ci_soft render:out toBitmap:want rowBytes:(ptrdiff_t)w * 16 bounds:r format:kCIFormatRGBAf colorSpace:g_srgb];
	}
	if (g_ci_gl != nil) {
		gl = malloc(count * sizeof(float));
		for (size_t i = 0; i < count; i++) {
			gl[i] = -12345;
		}
		ci_render_gl(g_ci_gl, out, gl, w, r);
		gl_unwritten = ci_unwritten(gl, count, &gl_zero);
		/* (a GL that wrote only zeros for a picture with alpha has not drawn it either) */
		gl_drew = gl_unwritten != (long)count && !gl_zero;
	}
	/* the reference: the software renderer's, the arithmetic here, or GL's -- the first there is */
	why_not_cpu = s.px == nil && s.image == nil ? @"no reference computed here for this filter" : !whole ?
	    [NSString stringWithFormat:@"the reference computed here is of the whole 64x64, the result %ux%u", w, h] : nil;
	why_not_gl = g_ci_gl == nil ? [NSString stringWithFormat:@"no GL: %@", g_gl_problem] : gl_drew ? nil :
	    gl_unwritten == (long)count ? @"GL drew nothing" : @"GL wrote only zeros";
	if (ci_unwritten(want, count, &soft_zero) != (long)count) {
		against = "software";
	} else if (why_not_cpu == nil && ci_reference(s, want)) {
		against = "CPU";
	} else if (why_not_gl == nil) {
		memcpy(want, gl, count * sizeof(float));
		against = "GL";
	}
	if (against == NULL) {
		long left = ci_unwritten(got, count, &soft_zero);

		[t note:@"the Metal context: %ld of %zu values written", (long)count - left, count];
		[t skip:@"no reference (%ux%u): the software renderer drew nothing; %@; %@", w, h, why_not_cpu, why_not_gl];
		free(got);
		free(want);
		free(gl);
		return;
	}
	ci_compare(got, want, count, &m, &unwritten_got, &nan_want);
	[t measure:&m];
	if (nan_want != 0) {
		[t note:@"%ld NaN or infinite values in the reference (%s)", nan_want, against];
	}
	/* the second opinion beside a first: Metal against GL too, when GL drew and was not the reference */
	if (gl_drew && strcmp(against, "GL") != 0) {
		struct pix_m g;
		long gu, gn;

		ci_compare(got, gl, count, &g, &gu, &gn);
		[t note:@"Metal against GL too: %@ (%@ by this case's rule)", m_text(&g), ci_rule_met(s.rule, &g) &&
		    g.nan == 0 && gu == 0 ? @"agrees" : @"differs"];
	}
	ok = ci_rule_met(s.rule, &m) && m.nan == 0 && unwritten_got == 0;
	if (ok) {
		[t pass:@"vs %s, %ux%u, %@", against, w, h, ci_rule[s.rule]];
	} else {
		[t fail:@"vs %s, %ux%u%@, %@", against, w, h, unwritten_got != 0 ? [NSString stringWithFormat:@", %ld values never "
		    "written by the Metal context", unwritten_got] : @"", ci_rule[s.rule]];
		png_failure(t, w, h, got, want);
	}
	free(got);
	free(want);
	free(gl);
}

#pragma mark pix.fmt: the pixel formats, against the arithmetic done here

enum { K_UNORM, K_SNORM, K_UINT, K_SINT, K_FLOAT, K_SRGB, K_UFLOAT, K_RGB9E5 };

/*
 * A format of Metal's list: its texel's size, its kind, and where each channel (R G B A) is in the texel's little-endian
 * bits (bits 0: the channel is not there). core: the formats every application uses -- a refusal of those in the
 * operations every application does is a FAIL; of the others, a SKIP (the device does not offer it).
 *
 * The packed 16-bit four (build 41) in Apple's layout, the colour channels named from the low end: B5G6R5Unorm is blue in
 * bits 0-4 and red in 11-15. The words an Apple M4 stored for clears of (0.5, 0.25, 0.75, a), as metal2vulkan recorded
 * them (0x8217, 0x822e, 0x84b1, 0xc117 for 40-43), decode to the clear colours with exactly these offsets, and MoltenVK maps
 * Vulkan's PACK16 formats to these four without a swizzle (the K40 port's driver, hk 65885e8b, serves the same table; up to
 * build 40 these rows had the high-end table the driver served before it). The packed 32-bit ones name the first channel
 * at the low end, as the standards those formats come from fix them.
 */
struct pix_format {
	MTLPixelFormat format;
	const char *name;
	unsigned bytes, kind;
	unsigned off[4], bits[4];
	BOOL core;
};

static const struct pix_format g_formats[] = {
	{ MTLPixelFormatA8Unorm, "a8unorm", 1, K_UNORM, { 0, 0, 0, 0 }, { 0, 0, 0, 8 }, NO },
	{ MTLPixelFormatR8Unorm, "r8unorm", 1, K_UNORM, { 0 }, { 8 }, YES },
	{ MTLPixelFormatR8Unorm_sRGB, "r8unorm_srgb", 1, K_SRGB, { 0 }, { 8 }, NO },
	{ MTLPixelFormatR8Snorm, "r8snorm", 1, K_SNORM, { 0 }, { 8 }, NO },
	{ MTLPixelFormatR8Uint, "r8uint", 1, K_UINT, { 0 }, { 8 }, NO },
	{ MTLPixelFormatR8Sint, "r8sint", 1, K_SINT, { 0 }, { 8 }, NO },
	{ MTLPixelFormatR16Unorm, "r16unorm", 2, K_UNORM, { 0 }, { 16 }, NO },
	{ MTLPixelFormatR16Snorm, "r16snorm", 2, K_SNORM, { 0 }, { 16 }, NO },
	{ MTLPixelFormatR16Uint, "r16uint", 2, K_UINT, { 0 }, { 16 }, NO },
	{ MTLPixelFormatR16Sint, "r16sint", 2, K_SINT, { 0 }, { 16 }, NO },
	{ MTLPixelFormatR16Float, "r16float", 2, K_FLOAT, { 0 }, { 16 }, NO },
	{ MTLPixelFormatRG8Unorm, "rg8unorm", 2, K_UNORM, { 0, 8 }, { 8, 8 }, NO },
	{ MTLPixelFormatRG8Unorm_sRGB, "rg8unorm_srgb", 2, K_SRGB, { 0, 8 }, { 8, 8 }, NO },
	{ MTLPixelFormatRG8Snorm, "rg8snorm", 2, K_SNORM, { 0, 8 }, { 8, 8 }, NO },
	{ MTLPixelFormatRG8Uint, "rg8uint", 2, K_UINT, { 0, 8 }, { 8, 8 }, NO },
	{ MTLPixelFormatRG8Sint, "rg8sint", 2, K_SINT, { 0, 8 }, { 8, 8 }, NO },
	{ MTLPixelFormatB5G6R5Unorm, "b5g6r5unorm", 2, K_UNORM, { 11, 5, 0, 0 }, { 5, 6, 5, 0 }, NO },
	{ MTLPixelFormatA1BGR5Unorm, "a1bgr5unorm", 2, K_UNORM, { 11, 6, 1, 0 }, { 5, 5, 5, 1 }, NO },
	{ MTLPixelFormatABGR4Unorm, "abgr4unorm", 2, K_UNORM, { 12, 8, 4, 0 }, { 4, 4, 4, 4 }, NO },
	{ MTLPixelFormatBGR5A1Unorm, "bgr5a1unorm", 2, K_UNORM, { 10, 5, 0, 15 }, { 5, 5, 5, 1 }, NO },
	{ MTLPixelFormatR32Uint, "r32uint", 4, K_UINT, { 0 }, { 32 }, NO },
	{ MTLPixelFormatR32Sint, "r32sint", 4, K_SINT, { 0 }, { 32 }, NO },
	{ MTLPixelFormatR32Float, "r32float", 4, K_FLOAT, { 0 }, { 32 }, YES },
	{ MTLPixelFormatRG16Unorm, "rg16unorm", 4, K_UNORM, { 0, 16 }, { 16, 16 }, NO },
	{ MTLPixelFormatRG16Snorm, "rg16snorm", 4, K_SNORM, { 0, 16 }, { 16, 16 }, NO },
	{ MTLPixelFormatRG16Uint, "rg16uint", 4, K_UINT, { 0, 16 }, { 16, 16 }, NO },
	{ MTLPixelFormatRG16Sint, "rg16sint", 4, K_SINT, { 0, 16 }, { 16, 16 }, NO },
	{ MTLPixelFormatRG16Float, "rg16float", 4, K_FLOAT, { 0, 16 }, { 16, 16 }, NO },
	{ MTLPixelFormatRGBA8Unorm, "rgba8unorm", 4, K_UNORM, { 0, 8, 16, 24 }, { 8, 8, 8, 8 }, YES },
	{ MTLPixelFormatRGBA8Unorm_sRGB, "rgba8unorm_srgb", 4, K_SRGB, { 0, 8, 16, 24 }, { 8, 8, 8, 8 }, NO },
	{ MTLPixelFormatRGBA8Snorm, "rgba8snorm", 4, K_SNORM, { 0, 8, 16, 24 }, { 8, 8, 8, 8 }, NO },
	{ MTLPixelFormatRGBA8Uint, "rgba8uint", 4, K_UINT, { 0, 8, 16, 24 }, { 8, 8, 8, 8 }, NO },
	{ MTLPixelFormatRGBA8Sint, "rgba8sint", 4, K_SINT, { 0, 8, 16, 24 }, { 8, 8, 8, 8 }, NO },
	{ MTLPixelFormatBGRA8Unorm, "bgra8unorm", 4, K_UNORM, { 16, 8, 0, 24 }, { 8, 8, 8, 8 }, YES },
	{ MTLPixelFormatBGRA8Unorm_sRGB, "bgra8unorm_srgb", 4, K_SRGB, { 16, 8, 0, 24 }, { 8, 8, 8, 8 }, YES },
	{ MTLPixelFormatRGB10A2Unorm, "rgb10a2unorm", 4, K_UNORM, { 0, 10, 20, 30 }, { 10, 10, 10, 2 }, NO },
	{ MTLPixelFormatRGB10A2Uint, "rgb10a2uint", 4, K_UINT, { 0, 10, 20, 30 }, { 10, 10, 10, 2 }, NO },
	{ MTLPixelFormatRG11B10Float, "rg11b10float", 4, K_UFLOAT, { 0, 11, 22, 0 }, { 11, 11, 10, 0 }, NO },
	{ MTLPixelFormatRGB9E5Float, "rgb9e5float", 4, K_RGB9E5, { 0, 9, 18, 0 }, { 9, 9, 9, 0 }, NO },
	{ MTLPixelFormatBGR10A2Unorm, "bgr10a2unorm", 4, K_UNORM, { 20, 10, 0, 30 }, { 10, 10, 10, 2 }, NO },
	{ MTLPixelFormatRG32Uint, "rg32uint", 8, K_UINT, { 0, 32 }, { 32, 32 }, NO },
	{ MTLPixelFormatRG32Sint, "rg32sint", 8, K_SINT, { 0, 32 }, { 32, 32 }, NO },
	{ MTLPixelFormatRG32Float, "rg32float", 8, K_FLOAT, { 0, 32 }, { 32, 32 }, NO },
	{ MTLPixelFormatRGBA16Unorm, "rgba16unorm", 8, K_UNORM, { 0, 16, 32, 48 }, { 16, 16, 16, 16 }, NO },
	{ MTLPixelFormatRGBA16Snorm, "rgba16snorm", 8, K_SNORM, { 0, 16, 32, 48 }, { 16, 16, 16, 16 }, NO },
	{ MTLPixelFormatRGBA16Uint, "rgba16uint", 8, K_UINT, { 0, 16, 32, 48 }, { 16, 16, 16, 16 }, NO },
	{ MTLPixelFormatRGBA16Sint, "rgba16sint", 8, K_SINT, { 0, 16, 32, 48 }, { 16, 16, 16, 16 }, NO },
	{ MTLPixelFormatRGBA16Float, "rgba16float", 8, K_FLOAT, { 0, 16, 32, 48 }, { 16, 16, 16, 16 }, YES },
	{ MTLPixelFormatRGBA32Uint, "rgba32uint", 16, K_UINT, { 0, 32, 64, 96 }, { 32, 32, 32, 32 }, NO },
	{ MTLPixelFormatRGBA32Sint, "rgba32sint", 16, K_SINT, { 0, 32, 64, 96 }, { 32, 32, 32, 32 }, NO },
	{ MTLPixelFormatRGBA32Float, "rgba32float", 16, K_FLOAT, { 0, 32, 64, 96 }, { 32, 32, 32, 32 }, YES },
};
#define FORMAT_COUNT ((int)(sizeof(g_formats) / sizeof(g_formats[0])))

enum { OP_UPLOAD, OP_CLEAR, OP_DRAW, OP_BLEND, OP_NEAREST, OP_LINEAR, OP_MIP, OP_BLIT, OP_COUNT };
static const char *const op_names[OP_COUNT] = { "upload", "clear", "draw", "blend", "nearest", "linear", "mip", "blit" };

/* the clear colour and the drawn colour of each kind (none of them half-way between two 8-bit codes; the floats
   exact in half precision, the shared-exponent ones exact in 9 bits) */
static const double k_clear[8][4] = {
	[K_UNORM] = { 0.2, 0.55, 0.8, 0.6 }, [K_SRGB] = { 0.2, 0.55, 0.8, 0.6 }, [K_SNORM] = { -0.4, 0.3, -0.8, 0.6 },
	[K_UINT] = { 3, 200, 7, 1 }, [K_SINT] = { -3, 100, -7, 1 }, [K_FLOAT] = { 1.5, -0.25, 3.0, 0.5 },
	[K_UFLOAT] = { 1.5, 0.25, 3.0, 1 }, [K_RGB9E5] = { 1.5, 0.25, 3.0, 1 },
};
static const double k_draw[8][4] = {
	[K_UNORM] = { 0.71, 0.25, 0.12, 0.6 }, [K_SRGB] = { 0.71, 0.25, 0.12, 0.6 }, [K_SNORM] = { -0.6, 0.45, 0.2, 0.6 },
	[K_UINT] = { 9, 77, 250, 2 }, [K_SINT] = { -9, 77, -100, 2 }, [K_FLOAT] = { 0.75, -1.5, 2.5, 0.625 },
	[K_UFLOAT] = { 0.75, 1.5, 2.5, 0.625 }, [K_RGB9E5] = { 0.75, 1.5, 2.5, 0.625 },
};

static BOOL fmt_integer(const struct pix_format *f) { return f->kind == K_UINT || f->kind == K_SINT; }

static BOOL
chan_present(const struct pix_format *f, int c)
{
	return f->kind == K_RGB9E5 ? c < 3 : f->bits[c] != 0;
}

static uint32_t
bits_get(const uint8_t *p, unsigned off, unsigned n)
{
	uint64_t v = 0;
	unsigned first = off / 8, last = (off + n - 1) / 8;

	for (unsigned i = last + 1; i-- > first;) {
		v = (v << 8) | p[i];
	}
	v >>= off % 8;
	return n >= 32 ? (uint32_t)v : (uint32_t)(v & ((1ULL << n) - 1));
}

static void
bits_set(uint8_t *p, unsigned off, unsigned n, uint32_t value)
{
	for (unsigned i = 0; i < n; i++) {
		unsigned b = off + i;

		if ((value >> i) & 1) {
			p[b / 8] |= (uint8_t)(1u << (b % 8));
		} else {
			p[b / 8] &= (uint8_t)~(1u << (b % 8));
		}
	}
}

static int64_t
sign_extend(uint32_t code, unsigned n)
{
	return n >= 32 ? (int64_t)(int32_t)code : (code & (1u << (n - 1))) ? (int64_t)code - (1LL << n) : (int64_t)code;
}

static double
half_value(uint32_t code)
{
	uint16_t bits = (uint16_t)code;
	__fp16 h;

	memcpy(&h, &bits, 2);
	return (double)(float)h;
}

static uint32_t
half_code(double x)
{
	__fp16 h = (__fp16)(float)x;
	uint16_t bits;

	memcpy(&bits, &h, 2);
	return bits;
}

static double
float_value(uint32_t code)
{
	float f;

	memcpy(&f, &code, 4);
	return f;
}

static uint32_t
float_code(double x)
{
	float f = (float)x;
	uint32_t code;

	memcpy(&code, &f, 4);
	return code;
}

/* the 11- and 10-bit unsigned floats of RG11B10Float: half's 5-bit exponent, 6 or 5 bits of mantissa */
static double
ufloat_value(uint32_t code, unsigned mbits)
{
	unsigned e = code >> mbits, m = code & ((1u << mbits) - 1);

	if (e == 0) {
		return ldexp(m, -14 - (int)mbits);
	}
	if (e == 31) {
		return m != 0 ? NAN : INFINITY;
	}
	return ldexp(1.0 + m / (double)(1u << mbits), (int)e - 15);
}

static uint32_t
ufloat_code(double x, unsigned mbits)
{
	uint32_t h, shift = 10 - mbits, r;

	if (!(x > 0)) {
		return 0;
	}
	h = half_code(x);
	if ((h & 0x7c00) == 0x7c00) {
		return 0x1fu << mbits;
	}
	r = (h + (1u << (shift - 1))) >> shift;
	return (r >> mbits) >= 0x1f ? (0x1eu << mbits) | ((1u << mbits) - 1) : r;
}

/* RGB9E5Float, as EXT_texture_shared_exponent gives it */
static uint32_t
rgb9e5_code(const double v[4])
{
	const double top = 511.0 / 512.0 * 65536.0;
	double c[3], most = 0, denom;
	int e;
	uint32_t m[3];

	for (int i = 0; i < 3; i++) {
		c[i] = v[i] > 0 ? fmin(v[i], top) : 0;
		most = fmax(most, c[i]);
	}
	e = (most > 0 ? MAX(-16, (int)floor(log2(most))) : -16) + 1 + 15;
	denom = ldexp(1.0, e - 15 - 9);
	if ((int)floor(most / denom + 0.5) == 512) {
		denom *= 2;
		e++;
	}
	for (int i = 0; i < 3; i++) {
		m[i] = (uint32_t)floor(c[i] / denom + 0.5);
	}
	return m[0] | m[1] << 9 | m[2] << 18 | (uint32_t)e << 27;
}

static double
chan_value(const struct pix_format *f, int c, uint32_t code)
{
	unsigned n = f->bits[c];

	switch (f->kind) {
	case K_UNORM:
		return code / (double)((1ULL << n) - 1);
	case K_SRGB:
		return c == 3 ? code / 255.0 : srgb_to_linear(code / 255.0);
	case K_SNORM:
		return fmax(-1.0, (double)sign_extend(code, n) / (double)((1LL << (n - 1)) - 1));
	case K_UINT:
		return code;
	case K_SINT:
		return (double)sign_extend(code, n);
	case K_FLOAT:
		return n == 16 ? half_value(code) : float_value(code);
	case K_UFLOAT:
		return ufloat_value(code, n == 11 ? 6 : 5);
	}
	return 0;
}

static uint32_t
chan_code(const struct pix_format *f, int c, double x)
{
	unsigned n = f->bits[c];
	uint64_t max = (1ULL << n) - 1;

	switch (f->kind) {
	case K_UNORM:
		return (uint32_t)llround(clamp01(x) * (double)max);
	case K_SRGB:
		return (uint32_t)llround((c == 3 ? clamp01(x) : linear_to_srgb(clamp01(x))) * 255);
	case K_SNORM:
		return (uint32_t)((uint64_t)llround(fmax(-1, fmin(1, x)) * (double)((1LL << (n - 1)) - 1)) & max);
	case K_UINT:
		return (uint32_t)fmax(0, fmin((double)max, round(x)));
	case K_SINT:
		return (uint32_t)((uint64_t)(int64_t)fmax(-(double)(1LL << (n - 1)), fmin((double)((1LL << (n - 1)) - 1),
		    round(x))) & max);
	case K_FLOAT:
		return n == 16 ? half_code(x) : float_code(x);
	case K_UFLOAT:
		return ufloat_code(x, n == 11 ? 6 : 5);
	}
	return 0;
}

/* a texel's RGBA as a shader reads it: an absent channel 0, an absent alpha 1 */
static void
texel_decode(const struct pix_format *f, const uint8_t *p, double out[4])
{
	out[0] = out[1] = out[2] = 0;
	out[3] = 1;
	if (f->kind == K_RGB9E5) {
		uint32_t w = bits_get(p, 0, 32);
		double scale = ldexp(1.0, (int)(w >> 27) - 15 - 9);

		out[0] = (w & 511) * scale;
		out[1] = ((w >> 9) & 511) * scale;
		out[2] = ((w >> 18) & 511) * scale;
		return;
	}
	for (int c = 0; c < 4; c++) {
		if (f->bits[c] != 0) {
			out[c] = chan_value(f, c, bits_get(p, f->off[c], f->bits[c]));
		}
	}
}

static void
texel_encode(const struct pix_format *f, const double v[4], uint8_t *p)
{
	memset(p, 0, f->bytes);
	if (f->kind == K_RGB9E5) {
		bits_set(p, 0, 32, rgb9e5_code(v));
		return;
	}
	for (int c = 0; c < 4; c++) {
		if (f->bits[c] != 0) {
			bits_set(p, f->off[c], f->bits[c], chan_code(f, c, v[c]));
		}
	}
}

/* a texel of made-up values over the kind's range */
static void
texel_random(const struct pix_format *f, uint32_t *seed, uint8_t *out)
{
	double v[4];

	for (int c = 0; c < 4; c++) {
		double u = rnd01(seed), n = f->bits[c];

		switch (f->kind) {
		case K_SNORM:
			v[c] = 2 * u - 1;
			break;
		case K_UINT:
			v[c] = floor(u * ldexp(1.0, (int)n));
			break;
		case K_SINT:
			v[c] = floor(u * ldexp(1.0, (int)n)) - ldexp(1.0, (int)n - 1);
			break;
		case K_FLOAT:
			v[c] = u * 8 - 4;
			break;
		case K_UFLOAT:
		case K_RGB9E5:
			v[c] = u * 4;
			break;
		default:
			v[c] = u;
			break;
		}
	}
	texel_encode(f, v, out);
}

/* one LSB of channel c around the reference value r (rv: the reference texel), in the channel's own units */
static double
chan_lsb(const struct pix_format *f, int c, double r, const double rv[4])
{
	unsigned n = f->bits[c];

	if (f->kind == K_RGB9E5) {
		return c == 3 ? 1 / 255.0 : fmax(fmax(fmax(rv[0], rv[1]), rv[2]), ldexp(1.0, -15)) * ldexp(1.0, -8);
	}
	if (n == 0) {
		return 1 / 255.0;      /* an absent channel: its default (0 or 1), to within an 8-bit step */
	}
	switch (f->kind) {
	case K_UNORM:
		return 1 / (double)((1ULL << n) - 1);
	case K_SNORM:
		return 1 / (double)((1ULL << (n - 1)) - 1);
	case K_UINT:
	case K_SINT:
		return 1;
	case K_FLOAT:
		/* (32-bit floats: an LSB is 2^-16 of the value -- what a GPU's arithmetic loses is allowed) */
		return n == 16 ? fmax(fabs(r), ldexp(1.0, -14)) * ldexp(1.0, -10) : fmax(fabs(r), ldexp(1.0, -10)) *
		    ldexp(1.0, -16);
	case K_UFLOAT:
		return fmax(fabs(r), ldexp(1.0, -14)) * ldexp(1.0, n == 11 ? -6 : -5);
	default:
		return 1 / 255.0;
	}
}

/* how far the actual a is from the reference r, in LSBs of channel c (sRGB colour: compared encoded, 1/255 a step) */
static double
value_err(const struct pix_format *f, int c, double a, double r, const double rv[4])
{
	if (f->kind == K_SRGB && c < 3 && f->bits[c] != 0) {
		return fabs(linear_to_srgb(clamp01(a)) - linear_to_srgb(clamp01(r))) * 255;
	}
	return fabs(a - r) / chan_lsb(f, c, r, rv);
}

/* the span of a channel's values, to normalise errors for the PSNR */
static double
chan_range(const struct pix_format *f, int c)
{
	if (!chan_present(f, c)) {
		return 1;
	}
	switch (f->kind) {
	case K_SNORM:
		return 2;
	case K_UINT:
	case K_SINT:
		return ldexp(1.0, (int)f->bits[c]) - 1;
	case K_FLOAT:
		return 8;
	case K_UFLOAT:
	case K_RGB9E5:
		return 4;
	default:
		return 1;
	}
}

/* filtering's allowance (linear sampling, generated mipmaps): 1 LSB, or what filtering at half precision loses (2^-10
   of the texels' values) where that is more -- which it is for the 16- and 32-bit channels. scale: the largest
   magnitude among the texels filtered into the value. (Build 31: build 30 took 2^-10 of the RESULT, which the texels
   can cancel to near zero while each product was rounded at their size: rgba16float.linear's sample 9, the mean of
   four texels between -4 and 4, came to -0.0275 and was 0.00032 off, 11.9 of the result's LSBs, under 2^-10 of the
   texels.) */
static double
filter_tol(const struct pix_format *f, int c, double r, double scale, const double rv[4])
{
	if (f->kind == K_SRGB && c < 3) {
		return 1;
	}
	return fmax(1, (fmax(fabs(r), scale) * ldexp(1.0, -10) + ldexp(1.0, -12)) / chan_lsb(f, c, r, rv));
}

static void
m_add(struct pix_m *m, const struct pix_format *f, int c, double a, double r, const double rv[4], double tol)
{
	double e, d;

	if (isnan(a) || isinf(a)) {
		m->nan++;
		m->bad++;
		return;
	}
	e = value_err(f, c, a, r, rv);
	d = f->kind == K_SRGB && c < 3 && f->bits[c] != 0 ? e / 255 : fabs(a - r) / chan_range(f, c);
	m->se += d * d;
	m->n++;
	m->maxerr = fmax(m->maxerr, e);
	m->bad += e > tol + 1e-6;
}

static NSString *
vec_text(const double v[4])
{
	return [NSString stringWithFormat:@"(%.4g %.4g %.4g %.4g)", v[0], v[1], v[2], v[3]];
}

/* a texel's values for the eye, 0 to 1 */
static void
fmt_display(const struct pix_format *f, const double v[4], float out[4])
{
	for (int c = 0; c < 4; c++) {
		double x = v[c];

		if (chan_present(f, c)) {
			switch (f->kind) {
			case K_SRGB:
				x = c == 3 ? x : linear_to_srgb(clamp01(x));
				break;
			case K_SNORM:
				x = (x + 1) / 2;
				break;
			case K_UINT:
				x = x / (ldexp(1.0, (int)f->bits[c]) - 1);
				break;
			case K_SINT:
				x = (x + ldexp(1.0, (int)f->bits[c] - 1)) / (ldexp(1.0, (int)f->bits[c]) - 1);
				break;
			case K_FLOAT:
				x = (x + 4) / 8;
				break;
			case K_UFLOAT:
			case K_RGB9E5:
				x = x / 4;
				break;
			default:
				break;
			}
		}
		out[c] = (float)clamp01(x);
	}
}

/* the values of n texels (actual and reference, 4 each) as pictures of w x h */
static void
fmt_pictures(PixCase *t, const struct pix_format *f, unsigned w, unsigned h, const double *actual,
    const double *reference)
{
	float *a = malloc((size_t)w * h * 4 * sizeof(float)), *r = malloc((size_t)w * h * 4 * sizeof(float));

	for (unsigned i = 0; i < w * h; i++) {
		fmt_display(f, actual + i * 4, a + i * 4);
		fmt_display(f, reference + i * 4, r + i * 4);
	}
	png_failure(t, w, h, a, r);
	free(a);
	free(r);
}

/* a texture or pipeline the device would not make: SKIP -- it does not offer that -- except for the formats every
   application draws with, in what every one of them does */
static void
refused(PixCase *t, const struct pix_format *f, int op, NSString *what)
{
	if (f->core && op != OP_BLEND && op != OP_LINEAR && op != OP_MIP) {
		[t fail:@"%@ refused, for a format every application uses", what];
	} else {
		[t skip:@"not offered: %@ refused", what];
	}
}

/* the verdict of a comparison of n texels: their measure, the first bad one, pictures when it failed */
static void
fmt_verdict(PixCase *t, const struct pix_format *f, unsigned w, unsigned h, const struct pix_m *m, NSString *first,
    const double *actual, const double *reference, NSString *what)
{
	[t measure:m];
	if (m->bad == 0 && m->nan == 0 && m->n > 0) {
		[t pass:@"%@ (%ld values)", what, m->n];
	} else {
		[t fail:@"%@: %ld of %ld values off%@", what, m->bad, m->n + m->nan, first != nil ?
		    [NSString stringWithFormat:@"; the first %@", first] : @""];
		fmt_pictures(t, f, w, h, actual, reference);
	}
}

/* stored texels read back (got) against reference values (want, 4 a texel): present channels only. scale (4 a texel,
   filtered values; NULL: none): the largest magnitude filtered into each value, filter_tol's */
static void
cmp_stored(const struct pix_format *f, unsigned n, const uint8_t *got, const double *want, double tol,
    const double *scale, struct pix_m *m, NSString **first, double *actual)
{
	for (unsigned i = 0; i < n; i++) {
		long bad = m->bad;
		double *a = actual + i * 4;

		texel_decode(f, got + (size_t)i * f->bytes, a);
		for (int c = 0; c < 4; c++) {
			if (chan_present(f, c)) {
				m_add(m, f, c, a[c], want[i * 4 + c], want + i * 4, scale != NULL ? filter_tol(f, c, want[i * 4 + c],
				    scale[i * 4 + c], want + i * 4) : tol);
			}
		}
		if (m->bad != bad && *first == nil) {
			*first = [NSString stringWithFormat:@"texel %u: %@, want %@", i, vec_text(a), vec_text(want + i * 4)];
		}
	}
}

/* values a shader returned (got, 4 a sample) against reference values: every channel, an absent one's default too */
static void
cmp_sampled(const struct pix_format *f, unsigned n, const double *got, const double *want, double tol,
    const double *scale, struct pix_m *m, NSString **first)
{
	for (unsigned i = 0; i < n; i++) {
		long bad = m->bad;

		for (int c = 0; c < 4; c++) {
			m_add(m, f, c, got[i * 4 + c], want[i * 4 + c], want + i * 4, scale != NULL ? filter_tol(f, c,
			    want[i * 4 + c], scale[i * 4 + c], want + i * 4) : tol);
		}
		if (m->bad != bad && *first == nil) {
			*first = [NSString stringWithFormat:@"sample %u: %@, want %@", i, vec_text(got + i * 4),
			    vec_text(want + i * 4)];
		}
	}
}

/* a W x H texture of made-up texels: its bytes and their values */
static void
fmt_fill(PixCase *t, const struct pix_format *f, unsigned n, uint8_t *bytes, double *values, uint32_t salt)
{
	uint32_t seed = seed_of(t.ident) ^ salt;

	seed = seed != 0 ? seed : 1;
	for (unsigned i = 0; i < n; i++) {
		texel_random(f, &seed, bytes + (size_t)i * f->bytes);
		if (values != NULL) {
			texel_decode(f, bytes + (size_t)i * f->bytes, values + i * 4);
		}
	}
}

/* upload and read back: the same bytes */
static void
fmt_upload(PixCase *t, const struct pix_format *f)
{
	enum { W = 8, H = 8 };
	uint8_t src[W * H * 16], back[W * H * 16];
	double want[W * H * 4], got[W * H * 4];
	struct pix_m m = { 0 };
	NSString *first = nil;
	id<MTLTexture> tex = new_texture(f->format, W, H, MTLTextureUsageShaderRead, NO);

	if (tex == nil) {
		refused(t, f, OP_UPLOAD, @"the texture");
		return;
	}
	fmt_fill(t, f, W * H, src, want, 0);
	memset(back, 0xa5, sizeof(back));
	[tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src bytesPerRow:W * f->bytes];
	[tex getBytes:back bytesPerRow:W * f->bytes fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	for (unsigned i = 0; i < W * H; i++) {
		long bad = m.bad;

		texel_decode(f, back + (size_t)i * f->bytes, got + i * 4);
		for (int c = 0; c < 4; c++) {
			if (chan_present(f, c)) {
				m_add(&m, f, c, got[i * 4 + c], want[i * 4 + c], want + i * 4, 0);
			}
		}
		/* (exact: the bytes themselves, whatever they mean) */
		if (memcmp(back + (size_t)i * f->bytes, src + (size_t)i * f->bytes, f->bytes) != 0 && m.bad == bad) {
			m.bad++;
		}
		if (m.bad != bad && first == nil) {
			first = [NSString stringWithFormat:@"texel %u: %@, want %@", i, vec_text(got + i * 4), vec_text(want + i * 4)];
		}
	}
	fmt_verdict(t, f, W, H, &m, first, got, want, @"the bytes back as written");
}

static void
fmt_color_bytes(const struct pix_format *f, const double v[4], uint32_t out[4])
{
	for (int c = 0; c < 4; c++) {
		if (f->kind == K_UINT) {
			out[c] = (uint32_t)v[c];
		} else if (f->kind == K_SINT) {
			int32_t s = (int32_t)v[c];

			memcpy(&out[c], &s, 4);
		} else {
			float x = (float)v[c];

			memcpy(&out[c], &x, 4);
		}
	}
}

/* clear, draw and blend: a render pass into an 8 x 8 texture, read back, against the colour the format can hold */
static void
fmt_render(PixCase *t, const struct pix_format *f, int op)
{
	enum { W = 8, H = 8 };
	const double *clear = k_clear[f->kind], *draw = k_draw[f->kind];
	uint8_t back[W * H * 16], texel[16];
	double want[W * H * 4], got[W * H * 4], value[4], stored[4];
	uint32_t color[4];
	struct pix_m m = { 0 };
	NSString *first = nil, *problem = nil;
	id<MTLTexture> tex = new_texture(f->format, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, NO);
	id<MTLRenderPipelineState> pipe = nil;
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> e;
	double tol = fmt_integer(f) ? 0.5 : op == OP_BLEND && f->kind == K_FLOAT ? 2 : 1;

	if (tex == nil) {
		refused(t, f, op, @"a render-target texture");
		return;
	}
	if (op != OP_CLEAR) {
		NSString *fragment = f->kind == K_UINT ? @"pf_solid_u" : f->kind == K_SINT ? @"pf_solid_i" : @"pf_solid_f";

		pipe = render_pipeline(@"pv_full", fragment, f->format, ^(MTLRenderPipelineDescriptor *d) {
			if (op == OP_BLEND) {
				d.colorAttachments[0].blendingEnabled = YES;
				d.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
				d.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
				d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
				d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
				d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
				d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
			}
		}, &problem);
		if (pipe == nil) {
			refused(t, f, op, problem);
			return;
		}
	}
	pass.colorAttachments[0].texture = tex;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(clear[0], clear[1], clear[2], clear[3]);
	buffer = [g_queue commandBuffer];
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	if (pipe != nil) {
		fmt_color_bytes(f, draw, color);
		[e setRenderPipelineState:pipe];
		[e setFragmentBytes:color length:sizeof(color) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	}
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	memset(back, 0xa5, sizeof(back));
	[tex getBytes:back bytesPerRow:W * f->bytes fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	/* what the texel should hold: the colour, or the blend of the drawn colour over the stored clear colour */
	if (op == OP_BLEND) {
		texel_encode(f, clear, texel);
		texel_decode(f, texel, stored);
		for (int c = 0; c < 3; c++) {
			value[c] = draw[c] * draw[3] + stored[c] * (1 - draw[3]);
		}
		value[3] = draw[3] + stored[3] * (1 - draw[3]);
	} else {
		memcpy(value, op == OP_CLEAR ? clear : draw, sizeof(value));
	}
	texel_encode(f, value, texel);
	texel_decode(f, texel, value);
	for (unsigned i = 0; i < W * H; i++) {
		memcpy(want + i * 4, value, sizeof(value));
	}
	cmp_stored(f, W * H, back, want, tol, NULL, &m, &first, got);
	fmt_verdict(t, f, W, H, &m, first, got, want, op == OP_CLEAR ? @"cleared" : op == OP_DRAW ? @"drawn" :
	    @"blended (source alpha, one minus source alpha)");
}

/* a compute pass of n threads over tex: sample (uv) or read (at) into n x 16 bytes */
static BOOL
fmt_fetch(id<MTLComputePipelineState> pipe, id<MTLTexture> tex, id<MTLSamplerState> sampler, const void *places,
    size_t place_bytes, unsigned n, void *out, NSString **problem)
{
	id<MTLBuffer> result;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;

	if (pipe == nil) {
		*problem = @"no compute pipeline (see pix.library)";
		return NO;
	}
	result = [g_dev newBufferWithLength:(NSUInteger)n * 16 options:MTLResourceStorageModeShared];
	buffer = [g_queue commandBuffer];
	e = [buffer computeCommandEncoder];
	memset(result.contents, 0xff, result.length);
	[e setComputePipelineState:pipe];
	[e setTexture:tex atIndex:0];
	if (sampler != nil) {
		[e setSamplerState:sampler atIndex:0];
	}
	[e setBytes:places length:place_bytes atIndex:0];
	[e setBuffer:result offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(n, 1, 1)];
	[e endEncoding];
	if (!finish(buffer, problem)) {
		return NO;
	}
	memcpy(out, result.contents, (size_t)n * 16);
	return YES;
}

static id<MTLSamplerState>
sampler_of(MTLSamplerMinMagFilter filter)
{
	MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];

	d.minFilter = filter;
	d.magFilter = filter;
	d.sAddressMode = MTLSamplerAddressModeClampToEdge;
	d.tAddressMode = MTLSamplerAddressModeClampToEdge;
	return [g_dev newSamplerStateWithDescriptor:d];
}

/* nearest: sample() at each texel's centre and read() at each texel (read() alone for the integer formats) */
static void
fmt_nearest(PixCase *t, const struct pix_format *f)
{
	enum { S = 4, N = S * S };
	uint8_t bytes[N * 16];
	double values[N * 4], want[2 * N * 4], got[2 * N * 4];
	float uv[N * 2], fout[N * 4];
	uint32_t at[N * 2], uout[N * 4];
	struct pix_m m = { 0 };
	NSString *first = nil, *problem = nil;
	id<MTLTexture> tex = new_texture(f->format, S, S, MTLTextureUsageShaderRead, NO);
	unsigned n = 0;

	if (tex == nil) {
		refused(t, f, OP_NEAREST, @"the texture");
		return;
	}
	fmt_fill(t, f, N, bytes, values, 0);
	[tex replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:bytes bytesPerRow:S * f->bytes];
	for (unsigned i = 0; i < N; i++) {
		uv[i * 2] = (float)((i % S + 0.5) / S);
		uv[i * 2 + 1] = (float)((i / S + 0.5) / S);
		at[i * 2] = i % S;
		at[i * 2 + 1] = i / S;
	}
	if (!fmt_integer(f)) {
		if (!fmt_fetch(g_pk_sample, tex, sampler_of(MTLSamplerMinMagFilterNearest), uv, sizeof(uv), N, fout,
		    &problem)) {
			[t fail:@"sample(): %@", problem];
			return;
		}
		for (unsigned i = 0; i < N * 4; i++) {
			got[n * 4 + i] = fout[i];
		}
		memcpy(want + n * 4, values, sizeof(values));
		n += N;
	}
	if (!fmt_fetch(fmt_integer(f) ? (f->kind == K_UINT ? g_pk_read_u : g_pk_read_i) : g_pk_read_f, tex, nil, at,
	    sizeof(at), N, f->kind == K_UINT || f->kind == K_SINT ? (void *)uout : (void *)fout, &problem)) {
		[t fail:@"read(): %@", problem];
		return;
	}
	for (unsigned i = 0; i < N * 4; i++) {
		got[n * 4 + i] = f->kind == K_UINT ? (double)uout[i] : f->kind == K_SINT ? (double)(int32_t)uout[i] : fout[i];
	}
	memcpy(want + n * 4, values, sizeof(values));
	n += N;
	cmp_sampled(f, n, got, want, fmt_integer(f) ? 0.5 : 1, NULL, &m, &first);
	fmt_verdict(t, f, S, S, &m, first, got + (n - N) * 4, want + (n - N) * 4, fmt_integer(f) ? @"read() at each texel" :
	    @"sample() at each texel's centre and read() at each texel");
}

/* linear: 16 places a quarter or a half between texel centres, against the bilinear mean of the texels' values */
static void
fmt_linear(PixCase *t, const struct pix_format *f)
{
	enum { S = 4, N = S * S };
	static const float place[N][4] = {      /* texel x, y and the fraction beyond its centre */
		{ 0, 0, 0.5, 0 }, { 1, 1, 0, 0.5 }, { 2, 0, 0.5, 0.5 }, { 1, 2, 0.25, 0.75 },
		{ 0, 1, 0.75, 0.25 }, { 2, 2, 0.5, 0.25 }, { 1, 0, 0.25, 0 }, { 0, 2, 0, 0.75 },
		{ 2, 1, 0.75, 0.75 }, { 1, 1, 0.5, 0.5 }, { 0, 0, 0.25, 0.25 }, { 2, 0, 0, 0.25 },
		{ 3, 3, 0.5, 0.5 }, { 3, 0, 0.25, 0.5 }, { 0, 3, 0.5, 0.25 }, { 2, 3, 0.75, 0 },
	};
	uint8_t bytes[N * 16];
	double values[N * 4], want[N * 4], got[N * 4], scale[N * 4];
	float uv[N * 2], out[N * 4];
	struct pix_m m = { 0 };
	NSString *first = nil, *problem = nil;
	id<MTLTexture> tex;

	if ((f->bits[0] == 32 || f->bits[3] == 32) && f->kind == K_FLOAT && !dev_says(@selector(supports32BitFloatFiltering))) {
		[t skip:@"the device does not say it filters 32-bit floats (supports32BitFloatFiltering)"];
		return;
	}
	if ((tex = new_texture(f->format, S, S, MTLTextureUsageShaderRead, NO)) == nil) {
		refused(t, f, OP_LINEAR, @"the texture");
		return;
	}
	fmt_fill(t, f, N, bytes, values, 0);
	[tex replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:bytes bytesPerRow:S * f->bytes];
	for (unsigned i = 0; i < N; i++) {
		double x = place[i][0] + 0.5 + place[i][2], y = place[i][1] + 0.5 + place[i][3];
		double tx = x - 0.5, ty = y - 0.5, fx, fy;
		int x0 = (int)floor(tx), y0 = (int)floor(ty);

		uv[i * 2] = (float)(x / S);
		uv[i * 2 + 1] = (float)(y / S);
		fx = tx - x0;
		fy = ty - y0;
		for (int c = 0; c < 4; c++) {
			int xa = MAX(0, MIN(S - 1, x0)), xb = MAX(0, MIN(S - 1, x0 + 1));
			int ya = MAX(0, MIN(S - 1, y0)), yb = MAX(0, MIN(S - 1, y0 + 1));

			want[i * 4 + c] = (1 - fy) * ((1 - fx) * values[(ya * S + xa) * 4 + c] + fx * values[(ya * S + xb) * 4 + c]) +
			    fy * ((1 - fx) * values[(yb * S + xa) * 4 + c] + fx * values[(yb * S + xb) * 4 + c]);
			/* (the texels with a weight in it: their size is what half-precision filtering rounds at) */
			scale[i * 4 + c] = 0;
			for (int k = 0; k < 4; k++) {
				int tx_ = k & 1 ? xb : xa, ty_ = k & 2 ? yb : ya;
				double w = (k & 1 ? fx : 1 - fx) * (k & 2 ? fy : 1 - fy);

				if (w > 0) {
					scale[i * 4 + c] = fmax(scale[i * 4 + c], fabs(values[(ty_ * S + tx_) * 4 + c]));
				}
			}
		}
	}
	if (!fmt_fetch(g_pk_sample, tex, sampler_of(MTLSamplerMinMagFilterLinear), uv, sizeof(uv), N, out, &problem)) {
		[t fail:@"sample(): %@", problem];
		return;
	}
	for (unsigned i = 0; i < N * 4; i++) {
		got[i] = out[i];
	}
	cmp_sampled(f, N, got, want, 1, scale, &m, &first);
	fmt_verdict(t, f, S, S, &m, first, got, want, @"linear sample() between texel centres");
}

/* generateMipmapsForTexture: level 1 of an 8 x 8 texture against the 2 x 2 means of level 0 (sRGB: in linear light) */
static void
fmt_mip(PixCase *t, const struct pix_format *f)
{
	enum { W = 8, H = 8, W1 = 4, H1 = 4 };
	uint8_t bytes[W * H * 16], back[W1 * H1 * 16];
	double values[W * H * 4], want[W1 * H1 * 4], got[W1 * H1 * 4], scale[W1 * H1 * 4];
	struct pix_m m = { 0 };
	NSString *first = nil, *problem = nil;
	id<MTLTexture> tex;
	id<MTLCommandBuffer> buffer;
	id<MTLBlitCommandEncoder> blit;

	if ((f->bits[0] == 32 || f->bits[3] == 32) && f->kind == K_FLOAT && !dev_says(@selector(supports32BitFloatFiltering))) {
		[t skip:@"the device does not say it filters 32-bit floats (supports32BitFloatFiltering)"];
		return;
	}
	if ((tex = new_texture(f->format, W, H, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, YES)) == nil) {
		refused(t, f, OP_MIP, @"a mipmapped texture");
		return;
	}
	fmt_fill(t, f, W * H, bytes, values, 0);
	[tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bytes bytesPerRow:W * f->bytes];
	buffer = [g_queue commandBuffer];
	blit = [buffer blitCommandEncoder];
	[blit generateMipmapsForTexture:tex];
	[blit endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	memset(back, 0xa5, sizeof(back));
	[tex getBytes:back bytesPerRow:W1 * f->bytes fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:1];
	for (unsigned y = 0; y < H1; y++) {
		for (unsigned x = 0; x < W1; x++) {
			for (int c = 0; c < 4; c++) {
				want[(y * W1 + x) * 4 + c] = (values[((2 * y) * W + 2 * x) * 4 + c] + values[((2 * y) * W + 2 * x + 1) * 4 + c] +
				    values[((2 * y + 1) * W + 2 * x) * 4 + c] + values[((2 * y + 1) * W + 2 * x + 1) * 4 + c]) / 4;
				scale[(y * W1 + x) * 4 + c] = fmax(fmax(fabs(values[((2 * y) * W + 2 * x) * 4 + c]),
				    fabs(values[((2 * y) * W + 2 * x + 1) * 4 + c])), fmax(fabs(values[((2 * y + 1) * W + 2 * x) * 4 + c]),
				    fabs(values[((2 * y + 1) * W + 2 * x + 1) * 4 + c])));
			}
		}
	}
	cmp_stored(f, W1 * H1, back, want, 1, scale, &m, &first, got);
	fmt_verdict(t, f, W1, H1, &m, first, got, want, @"level 1 the 2 x 2 means of level 0");
}

/* a blit of a 5 x 3 region into another texture, and of the whole texture into a buffer: the same bytes */
static void
fmt_blit(PixCase *t, const struct pix_format *f)
{
	enum { W = 8, H = 8 };
	uint8_t src[W * H * 16], dst[W * H * 16], expect[W * H * 16], back[W * H * 16];
	double want[W * H * 4], got[W * H * 4], buf_want[W * H * 4], buf_got[W * H * 4];
	struct pix_m m = { 0 };
	NSString *first = nil, *problem = nil;
	id<MTLTexture> a = new_texture(f->format, W, H, MTLTextureUsageShaderRead, NO);
	id<MTLTexture> b = new_texture(f->format, W, H, MTLTextureUsageShaderRead, NO);
	id<MTLBuffer> linear;
	id<MTLCommandBuffer> buffer;
	id<MTLBlitCommandEncoder> blit;
	unsigned bpr = W * f->bytes, buffer_off = 0;

	if (a == nil || b == nil) {
		refused(t, f, OP_BLIT, @"the texture");
		return;
	}
	fmt_fill(t, f, W * H, src, NULL, 0);
	fmt_fill(t, f, W * H, dst, NULL, 0x5a5a5a5a);
	[a replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src bytesPerRow:bpr];
	[b replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:dst bytesPerRow:bpr];
	memcpy(expect, dst, sizeof(dst));
	for (unsigned y = 0; y < 3; y++) {
		memcpy(expect + (size_t)(4 + y) * bpr + 2 * f->bytes, src + (size_t)(2 + y) * bpr + 1 * f->bytes, 5 * f->bytes);
	}
	linear = [g_dev newBufferWithLength:(NSUInteger)bpr * H options:MTLResourceStorageModeShared];
	memset(linear.contents, 0xa5, linear.length);
	buffer = [g_queue commandBuffer];
	blit = [buffer blitCommandEncoder];
	[blit copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(1, 2, 0) sourceSize:MTLSizeMake(5, 3, 1)
	    toTexture:b destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(2, 4, 0)];
	[blit copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
	    toBuffer:linear destinationOffset:buffer_off destinationBytesPerRow:bpr destinationBytesPerImage:(NSUInteger)bpr * H];
	[blit endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	memset(back, 0xa5, sizeof(back));
	[b getBytes:back bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	for (unsigned i = 0; i < W * H; i++) {
		long bad = m.bad;
		const uint8_t *in_buffer = (const uint8_t *)linear.contents + (size_t)i * f->bytes;

		texel_decode(f, back + (size_t)i * f->bytes, got + i * 4);
		texel_decode(f, expect + (size_t)i * f->bytes, want + i * 4);
		texel_decode(f, in_buffer, buf_got + i * 4);
		texel_decode(f, src + (size_t)i * f->bytes, buf_want + i * 4);
		for (int c = 0; c < 4; c++) {
			if (chan_present(f, c)) {
				m_add(&m, f, c, got[i * 4 + c], want[i * 4 + c], want + i * 4, 0);
				m_add(&m, f, c, buf_got[i * 4 + c], buf_want[i * 4 + c], buf_want + i * 4, 0);
			}
		}
		if (memcmp(back + (size_t)i * f->bytes, expect + (size_t)i * f->bytes, f->bytes) != 0 && m.bad == bad) {
			m.bad++;
		}
		if (memcmp(in_buffer, src + (size_t)i * f->bytes, f->bytes) != 0 && m.bad == bad) {
			m.bad++;
		}
		if (m.bad != bad && first == nil) {
			first = [NSString stringWithFormat:@"texel %u: texture %@ (want %@), buffer %@ (want %@)", i,
			    vec_text(got + i * 4), vec_text(want + i * 4), vec_text(buf_got + i * 4), vec_text(buf_want + i * 4)];
		}
	}
	fmt_verdict(t, f, W, H, &m, first, got, want, @"texture to texture (5 x 3 at 1,2 to 2,4) and texture to buffer");
}

static void
case_fmt(PixCase *t, int index, int op)
{
	const struct pix_format *f = &g_formats[index];

	if (!lib_ready(t)) {
		return;
	}
	switch (op) {
	case OP_UPLOAD:
		fmt_upload(t, f);
		break;
	case OP_CLEAR:
	case OP_DRAW:
	case OP_BLEND:
		fmt_render(t, f, op);
		break;
	case OP_NEAREST:
		fmt_nearest(t, f);
		break;
	case OP_LINEAR:
		fmt_linear(t, f);
		break;
	case OP_MIP:
		fmt_mip(t, f);
		break;
	case OP_BLIT:
		fmt_blit(t, f);
		break;
	}
}

/*
 * Two compressed formats, a block per 4 x 4 texels of an 8 x 8 texture, read() back at every texel against the colour
 * each block means. ETC2 RGB8: the differential mode with no difference, intensity table 0 and every pixel index 0,
 * which adds 2 to the base colour (5 bits widened to 8). ASTC 4x4 LDR: the void-extent block, one colour (UNORM16; each
 * c * 257, which is c / 255 at 8 or 16 bits).
 */
static void
case_compressed(PixCase *t, int which, int op)
{
	static const uint8_t etc[4][3] = { { 20, 8, 28 }, { 5, 25, 12 }, { 31, 0, 16 }, { 12, 18, 3 } };
	static const uint8_t astc[4][4] = { { 200, 40, 120, 255 }, { 10, 250, 60, 255 }, { 128, 128, 128, 64 },
		                            { 0, 90, 255, 200 } };
	const struct pix_format *rgba8 = NULL;
	MTLPixelFormat format = which == 0 ? MTLPixelFormatETC2_RGB8 : MTLPixelFormatASTC_4x4_LDR;
	unsigned block = which == 0 ? 8 : 16;
	uint8_t blocks[4 * 16];
	double want[64 * 4], got[64 * 4], colour[4][4];
	float out[64 * 4];
	uint32_t at[64 * 2];
	struct pix_m m = { 0 };
	NSString *first = nil, *problem = nil;
	id<MTLTexture> tex;

	(void)op;
	if (!lib_ready(t)) {
		return;
	}
	for (int i = 0; i < FORMAT_COUNT; i++) {
		if (g_formats[i].format == MTLPixelFormatRGBA8Unorm) {
			rgba8 = &g_formats[i];
		}
	}
	memset(blocks, 0, sizeof(blocks));
	for (int b = 0; b < 4; b++) {
		uint8_t *p = blocks + b * block;

		if (which == 0) {
			p[0] = (uint8_t)(etc[b][0] << 3);
			p[1] = (uint8_t)(etc[b][1] << 3);
			p[2] = (uint8_t)(etc[b][2] << 3);
			p[3] = 0x02;            /* tables 0 and 0, differential, no flip; the pixel indices (bytes 4-7) 0 */
			for (int c = 0; c < 3; c++) {
				colour[b][c] = MIN(255, ((etc[b][c] << 3) | (etc[b][c] >> 2)) + 2) / 255.0;
			}
			colour[b][3] = 1;
		} else {
			static const uint8_t head[8] = { 0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };

			memcpy(p, head, 8);
			for (int c = 0; c < 4; c++) {
				uint16_t v = (uint16_t)(astc[b][c] * 257);

				p[8 + c * 2] = (uint8_t)(v & 0xff);
				p[9 + c * 2] = (uint8_t)(v >> 8);
				colour[b][c] = astc[b][c] / 255.0;
			}
		}
	}
	if ((tex = new_texture(format, 8, 8, MTLTextureUsageShaderRead, NO)) == nil) {
		[t skip:@"not offered: the texture refused"];
		return;
	}
	[tex replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 withBytes:blocks bytesPerRow:2 * block];
	for (unsigned i = 0; i < 64; i++) {
		at[i * 2] = i % 8;
		at[i * 2 + 1] = i / 8;
		memcpy(want + i * 4, colour[(i / 8 / 4) * 2 + (i % 8) / 4], 4 * sizeof(double));
	}
	if (!fmt_fetch(g_pk_read_f, tex, nil, at, sizeof(at), 64, out, &problem)) {
		[t fail:@"read(): %@", problem];
		return;
	}
	for (unsigned i = 0; i < 64 * 4; i++) {
		got[i] = out[i];
	}
	cmp_sampled(rgba8, 64, got, want, 1, NULL, &m, &first);
	fmt_verdict(t, rgba8, 8, 8, &m, first, got, want, which == 0 ? @"four ETC2 blocks decoded" :
	    @"four ASTC void-extent blocks decoded");
}

#pragma mark pix.mps: MPS image kernels against vImage

enum { MS = 64 };

/* the pictures, BGRA8: one with detail (gradients, checks, noise), one smooth (for resampling) */
static void
mps_pictures(uint8_t *detail, uint8_t *smooth)
{
	uint32_t seed = 777;

	for (int y = 0; y < MS; y++) {
		for (int x = 0; x < MS; x++) {
			uint8_t *d = detail + ((size_t)y * MS + x) * 4, *s = smooth + ((size_t)y * MS + x) * 4;
			double check = (((x >> 3) + (y >> 3)) & 1) ? 0.1 : -0.1, noise = (rnd01(&seed) - 0.5) * 0.1;

			d[2] = q8(0.1 + 0.8 * x / 63.0 + check + noise);
			d[1] = q8(0.1 + 0.8 * y / 63.0 - check + noise);
			d[0] = q8(0.5 + 0.45 * sin((x + 2.0 * y) / 9.0) + noise);
			d[3] = 255;
			s[2] = q8(0.5 + 0.4 * sin(x / 9.0 + y / 13.0));
			s[1] = q8(0.5 + 0.4 * cos(x / 11.0 - y / 7.0));
			s[0] = q8(0.5 + 0.3 * sin((x + y) / 15.0));
			s[3] = 255;
		}
	}
}

static id<MTLTexture>
mps_texture(MTLPixelFormat format, unsigned w, unsigned h, const void *bytes, unsigned row)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h
	    mipmapped:NO];
	id<MTLTexture> tex;

	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	d.storageMode = MTLStorageModeShared;
	tex = [g_dev newTextureWithDescriptor:d];
	if (tex != nil && bytes != NULL) {
		[tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:bytes bytesPerRow:row];
	}
	return tex;
}

static BOOL
mps_ready(PixCase *t, NSString *cls)
{
	if (g_dev == nil) {
		[t skip:@"no device: %@", g_dev_problem];
		return NO;
	}
	if (NSClassFromString(cls) == nil) {
		[t skip:@"no %@ (no MetalPerformanceShaders)", cls];
		return NO;
	}
	return YES;
}

/* 8-bit pictures (n bytes) against 8-bit references: the measure, in 1/255 */
static void
mps_bytes(PixCase *t, unsigned w, unsigned h, const uint8_t *got, const uint8_t *want, double tol, NSString *what)
{
	struct pix_m m = { 0 };
	float *a, *r;

	for (size_t i = 0; i < (size_t)w * h * 4; i++) {
		double d = fabs((double)got[i] - want[i]);

		m.se += (d / 255) * (d / 255);
		m.n++;
		m.maxerr = fmax(m.maxerr, d);
		m.bad += d > tol;
	}
	[t measure:&m];
	if (m.bad == 0) {
		[t pass:@"%@, max <= %.0f/255", what, tol];
		return;
	}
	[t fail:@"%@: %ld of %ld values more than %.0f/255 off", what, m.bad, m.n, tol];
	a = malloc((size_t)w * h * 16);
	r = malloc((size_t)w * h * 16);
	for (size_t i = 0; i < (size_t)w * h; i++) {
		/* (BGRA to RGBA for the pictures) */
		for (int c = 0; c < 3; c++) {
			a[i * 4 + c] = got[i * 4 + 2 - c] / 255.0f;
			r[i * 4 + c] = want[i * 4 + 2 - c] / 255.0f;
		}
		a[i * 4 + 3] = r[i * 4 + 3] = 1;
	}
	png_failure(t, w, h, a, r);
	free(a);
	free(r);
}

/* a normalised 2D Gaussian of radius ceil(3 sigma) */
static unsigned
gaussian(float sigma, float *kernel)
{
	int radius = (int)ceilf(3 * sigma), size = 2 * radius + 1;
	double sum = 0;

	for (int j = 0; j < size; j++) {
		for (int i = 0; i < size; i++) {
			double x = i - radius, y = j - radius;

			sum += kernel[j * size + i] = (float)exp(-(x * x + y * y) / (2.0 * sigma * sigma));
		}
	}
	for (int k = 0; k < size * size; k++) {
		kernel[k] = (float)(kernel[k] / sum);
	}
	return (unsigned)size;
}

/* each of the 4 byte channels of a BGRA picture through vImageConvolve_PlanarF, back to bytes */
static void
convolve_bytes(const uint8_t *src, uint8_t *dst, unsigned w, unsigned h, const float *kernel, unsigned kw, unsigned kh,
    vImage_Flags flags)
{
	float *in = malloc((size_t)w * h * sizeof(float)), *out = malloc((size_t)w * h * sizeof(float));
	vImage_Buffer s = { in, h, w, w * sizeof(float) }, d = { out, h, w, w * sizeof(float) };

	for (int c = 0; c < 4; c++) {
		for (size_t i = 0; i < (size_t)w * h; i++) {
			in[i] = src[i * 4 + c] / 255.0f;
		}
		vImageConvolve_PlanarF(&s, &d, NULL, 0, 0, kernel, kh, kw, 0, flags);
		for (size_t i = 0; i < (size_t)w * h; i++) {
			dst[i * 4 + c] = q8(out[i]);
		}
	}
	free(in);
	free(out);
}

enum { MPS_GAUSS, MPS_GAUSS_F, MPS_CONV, MPS_BILINEAR_DOWN, MPS_BILINEAR_UP, MPS_LANCZOS_DOWN, MPS_LANCZOS_UP,
       MPS_HIST, MPS_HIST_R8, MPS_COUNT };
static const char *const mps_names[MPS_COUNT] = { "gaussian", "gaussian.r32f.zero", "convolution", "bilinear.down",
	"bilinear.up", "lanczos.down", "lanczos.up", "histogram", "histogram.r8" };

static void
case_mps(PixCase *t, int which, int op)
{
	static NSString *const classes[MPS_COUNT] = { @"MPSImageGaussianBlur", @"MPSImageGaussianBlur", @"MPSImageConvolution",
		@"MPSImageBilinearScale", @"MPSImageBilinearScale", @"MPSImageLanczosScale", @"MPSImageLanczosScale",
		@"MPSImageHistogram", @"MPSImageHistogram" };
	uint8_t *detail = malloc(MS * MS * 4), *smooth = malloc(MS * MS * 4);
	NSString *problem = nil;
	id<MTLCommandBuffer> buffer;

	(void)op;
	if (!mps_ready(t, classes[which])) {
		free(detail);
		free(smooth);
		return;
	}
	mps_pictures(detail, smooth);
	buffer = [g_queue commandBuffer];
	switch (which) {
	case MPS_GAUSS:
	case MPS_CONV: {
		/* (the convolution's kernel is the same turned half a turn, so convolution and correlation agree; it is
		 * neither mirror nor transpose of itself, so either of those would show) */
		static const float conv[15] = { 1, 2, 0, -1, 3, 0, 4, 6, 4, 0, 3, -1, 0, 2, 1 };
		float kernel[64 * 64];
		unsigned size = 0;
		uint8_t *got = malloc(MS * MS * 4), *want = malloc(MS * MS * 4);
		id<MTLTexture> src = mps_texture(MTLPixelFormatBGRA8Unorm, MS, MS, detail, MS * 4);
		id<MTLTexture> dst = mps_texture(MTLPixelFormatBGRA8Unorm, MS, MS, NULL, 0);

		if (which == MPS_GAUSS) {
			MPSImageGaussianBlur *k = [[MPSImageGaussianBlur alloc] initWithDevice:g_dev sigma:2];

			k.edgeMode = MPSImageEdgeModeClamp;
			[k encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dst];
			size = gaussian(2, kernel);
		} else {
			float w[15];
			MPSImageConvolution *k;

			for (int i = 0; i < 15; i++) {
				w[i] = conv[i] / 24;
			}
			k = [[MPSImageConvolution alloc] initWithDevice:g_dev kernelWidth:5 kernelHeight:3 weights:w];
			k.edgeMode = MPSImageEdgeModeClamp;
			[k encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dst];
			memcpy(kernel, w, sizeof(w));
		}
		if (!finish(buffer, &problem)) {
			[t fail:@"%@", problem];
		} else {
			memset(got, 0, MS * MS * 4);
			[dst getBytes:got bytesPerRow:MS * 4 fromRegion:MTLRegionMake2D(0, 0, MS, MS) mipmapLevel:0];
			if (which == MPS_GAUSS) {
				convolve_bytes(detail, want, MS, MS, kernel, size, size, kvImageEdgeExtend);
				mps_bytes(t, MS, MS, got, want, 3, @"MPSImageGaussianBlur sigma 2, edges clamped, BGRA8, against "
				    "vImageConvolve_PlanarF (radius 6)");
			} else {
				convolve_bytes(detail, want, MS, MS, kernel, 5, 3, kvImageEdgeExtend);
				mps_bytes(t, MS, MS, got, want, 1, @"MPSImageConvolution 5 x 3, edges clamped, BGRA8, against "
				    "vImageConvolve_PlanarF");
			}
		}
		free(got);
		free(want);
		break;
	}
	case MPS_GAUSS_F: {
		float *plane = malloc(MS * MS * sizeof(float)), *got = malloc(MS * MS * sizeof(float));
		float *want = malloc(MS * MS * sizeof(float)), kernel[16 * 16];
		unsigned size = gaussian(1.5f, kernel);
		struct pix_m m = { 0 };
		id<MTLTexture> src, dst;
		MPSImageGaussianBlur *k = [[MPSImageGaussianBlur alloc] initWithDevice:g_dev sigma:1.5f];

		for (int i = 0; i < MS * MS; i++) {
			plane[i] = detail[i * 4 + 1] / 255.0f;
		}
		src = mps_texture(MTLPixelFormatR32Float, MS, MS, plane, MS * 4);
		dst = mps_texture(MTLPixelFormatR32Float, MS, MS, NULL, 0);
		k.edgeMode = MPSImageEdgeModeZero;
		[k encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dst];
		if (!finish(buffer, &problem)) {
			[t fail:@"%@", problem];
		} else {
			vImage_Buffer s = { plane, MS, MS, MS * sizeof(float) }, d = { want, MS, MS, MS * sizeof(float) };

			[dst getBytes:got bytesPerRow:MS * 4 fromRegion:MTLRegionMake2D(0, 0, MS, MS) mipmapLevel:0];
			vImageConvolve_PlanarF(&s, &d, NULL, 0, 0, kernel, size, size, 0, kvImageBackgroundColorFill);
			for (int i = 0; i < MS * MS; i++) {
				double e;

				if (isnan(got[i]) || isinf(got[i])) {
					m.nan++;
					continue;
				}
				e = fabs((double)got[i] - want[i]) * 255;
				m.se += (e / 255) * (e / 255);
				m.n++;
				m.maxerr = fmax(m.maxerr, e);
				m.bad += e > 2;
			}
			[t measure:&m];
			if (m.bad == 0 && m.nan == 0) {
				[t pass:@"MPSImageGaussianBlur sigma 1.5, zero edges, R32Float, against vImageConvolve_PlanarF, max <= "
				    "2/255"];
			} else {
				float *a = malloc(MS * MS * 16), *r = malloc(MS * MS * 16);

				[t fail:@"MPSImageGaussianBlur sigma 1.5, zero edges, R32Float: %ld of %ld values more than 2/255 off",
				    m.bad, m.n + m.nan];
				for (int i = 0; i < MS * MS; i++) {
					a[i * 4] = a[i * 4 + 1] = a[i * 4 + 2] = got[i];
					r[i * 4] = r[i * 4 + 1] = r[i * 4 + 2] = want[i];
					a[i * 4 + 3] = r[i * 4 + 3] = 1;
				}
				png_failure(t, MS, MS, a, r);
				free(a);
				free(r);
			}
		}
		free(plane);
		free(got);
		free(want);
		break;
	}
	case MPS_BILINEAR_DOWN:
	case MPS_BILINEAR_UP:
	case MPS_LANCZOS_DOWN:
	case MPS_LANCZOS_UP: {
		BOOL up = which == MPS_BILINEAR_UP || which == MPS_LANCZOS_UP;
		BOOL bilinear = which == MPS_BILINEAR_DOWN || which == MPS_BILINEAR_UP;
		unsigned w = up ? 96 : 40, h = up ? (bilinear ? 72 : 96) : 40;
		uint8_t *got = malloc((size_t)w * h * 4), *want = malloc((size_t)w * h * 4);
		id<MTLTexture> src = mps_texture(MTLPixelFormatBGRA8Unorm, MS, MS, smooth, MS * 4);
		id<MTLTexture> dst = mps_texture(MTLPixelFormatBGRA8Unorm, w, h, NULL, 0);

		if (bilinear) {
			[[[MPSImageBilinearScale alloc] initWithDevice:g_dev] encodeToCommandBuffer:buffer sourceTexture:src
			    destinationTexture:dst];
		} else {
			[[[MPSImageLanczosScale alloc] initWithDevice:g_dev] encodeToCommandBuffer:buffer sourceTexture:src
			    destinationTexture:dst];
		}
		if (!finish(buffer, &problem)) {
			[t fail:@"%@", problem];
			free(got);
			free(want);
			break;
		}
		[dst getBytes:got bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
		if (bilinear) {
			/* (pixel centres through the scale, the source's edges clamped) */
			for (unsigned y = 0; y < h; y++) {
				for (unsigned x = 0; x < w; x++) {
					double sx = (x + 0.5) * MS / w - 0.5, sy = (y + 0.5) * MS / h - 0.5;
					int x0 = (int)floor(sx), y0 = (int)floor(sy);
					double fx = sx - x0, fy = sy - y0;
					int xa = MAX(0, MIN(MS - 1, x0)), xb = MAX(0, MIN(MS - 1, x0 + 1));
					int ya = MAX(0, MIN(MS - 1, y0)), yb = MAX(0, MIN(MS - 1, y0 + 1));

					for (int c = 0; c < 4; c++) {
						double v = (1 - fy) * ((1 - fx) * smooth[(ya * MS + xa) * 4 + c] + fx * smooth[(ya * MS + xb) * 4 + c]) +
						    fy * ((1 - fx) * smooth[(yb * MS + xa) * 4 + c] + fx * smooth[(yb * MS + xb) * 4 + c]);

						want[((size_t)y * w + x) * 4 + c] = (uint8_t)lround(v);
					}
				}
			}
			mps_bytes(t, w, h, got, want, 2, [NSString stringWithFormat:@"MPSImageBilinearScale %d x %d to %u x %u, "
			    "against bilinear arithmetic here", MS, MS, w, h]);
		} else {
			vImage_Buffer s = { smooth, MS, MS, MS * 4 }, d = { want, h, w, w * 4 };
			vImage_Error error = vImageScale_ARGB8888(&s, &d, NULL, kvImageNoFlags);

			if (error != kvImageNoError) {
				[t skip:@"vImageScale_ARGB8888 said %ld: no reference", (long)error];
			} else {
				mps_bytes(t, w, h, got, want, 6, [NSString stringWithFormat:@"MPSImageLanczosScale %d x %d to %u x %u, "
				    "against vImageScale_ARGB8888 (Lanczos)", MS, MS, w, h]);
			}
		}
		free(got);
		free(want);
		break;
	}
	case MPS_HIST:
	case MPS_HIST_R8: {
		MPSImageHistogramInfo info = { .numberOfHistogramEntries = 256, .histogramForAlpha = NO,
			                       .minPixelValue = { 0, 0, 0, 0 }, .maxPixelValue = { 1, 1, 1, 1 } };
		MPSImageHistogram *k = [[MPSImageHistogram alloc] initWithDevice:g_dev histogramInfo:&info];
		BOOL r8 = which == MPS_HIST_R8;
		uint8_t *red = malloc(MS * MS);
		MTLPixelFormat format = r8 ? MTLPixelFormatR8Unorm : MTLPixelFormatBGRA8Unorm;
		size_t size = [k histogramSizeForSourceFormat:format], channels = r8 ? 1 : 3;
		vImagePixelCount hist[4][256];
		struct pix_m m = { 0 };
		NSString *first = nil;
		id<MTLTexture> src;
		id<MTLBuffer> out;

		for (int i = 0; i < MS * MS; i++) {
			red[i] = detail[i * 4 + 2];
		}
		if (size != channels * 256 * 4) {
			[t fail:@"histogramSizeForSourceFormat: %zu, want %zu", size, channels * 256 * 4];
			free(red);
			break;
		}
		src = r8 ? mps_texture(format, MS, MS, red, MS) : mps_texture(format, MS, MS, detail, MS * 4);
		out = [g_dev newBufferWithLength:size options:MTLResourceStorageModeShared];
		memset(out.contents, 0xff, size);
		k.zeroHistogram = YES;
		[k encodeToCommandBuffer:buffer sourceTexture:src histogram:out histogramOffset:0];
		if (!finish(buffer, &problem)) {
			[t fail:@"%@", problem];
			free(red);
			break;
		}
		if (r8) {
			vImage_Buffer s = { red, MS, MS, MS };

			vImageHistogramCalculation_Planar8(&s, hist[0], kvImageNoFlags);
		} else {
			vImage_Buffer s = { detail, MS, MS, MS * 4 };
			vImagePixelCount *four[4] = { hist[0], hist[1], hist[2], hist[3] };

			vImageHistogramCalculation_ARGB8888(&s, four, kvImageNoFlags);
		}
		for (size_t c = 0; c < channels; c++) {
			/* (MPS counts red, green, blue as a shader reads them; vImage the bytes B, G, R, A) */
			const vImagePixelCount *ref = r8 ? hist[0] : hist[2 - c];
			const uint32_t *counts = (const uint32_t *)out.contents + c * 256;

			for (int i = 0; i < 256; i++) {
				double d = fabs((double)counts[i] - (double)ref[i]);

				m.se += (d / (MS * MS)) * (d / (MS * MS));
				m.n++;
				m.maxerr = fmax(m.maxerr, d);
				if (d != 0 && m.bad++ == 0) {
					first = [NSString stringWithFormat:@"channel %zu bin %d: %u, want %lu", c, i, counts[i],
					    (unsigned long)ref[i]];
				}
			}
		}
		[t measure:&m];
		if (m.bad == 0) {
			[t pass:@"MPSImageHistogram, 256 bins of %@, the same counts as vImageHistogramCalculation (maxerr in "
			    "counts)", r8 ? @"R8" : @"BGRA8's red, green, blue"];
		} else {
			[t fail:@"%ld of %ld bins differ from vImage's; the first %@", m.bad, m.n, first];
		}
		free(red);
		break;
	}
	}
	free(detail);
	free(smooth);
}

#pragma mark pix.draw: draws against a rasteriser here

enum { DW = 32, DH = 32 };

/* triangles in pixels (x, y, z), on a 1/16 grid -- what a GPU's subpixel snapping keeps exactly */
static const double k_t1[3][3] = { { 3.25, 2.5, 0.5 }, { 29.0625, 7.75, 0.5 }, { 9.5, 28.8125, 0.5 } };
static const double k_t1c[3][4] = { { 1, 0, 0, 1 }, { 0, 1, 0, 1 }, { 0, 0, 1, 1 } };
static const double k_t2[3][3] = { { 20.125, 13.5, 0.5 }, { 31.5, 30.25, 0.5 }, { 12.75, 27.375, 0.5 } };
static const double k_t2c[3][4] = { { 1, 1, 0, 1 }, { 0, 1, 1, 1 }, { 1, 0, 1, 1 } };
static const double k_da[3][3] = { { 2.5, 3.25, 0.2 }, { 30.75, 9.5, 0.8 }, { 6.0625, 30.5, 0.5 } };
static const double k_db[3][3] = { { 28.5, 2.75, 0.6 }, { 29.25, 30.125, 0.3 }, { 1.5, 18.0625, 0.4 } };
static const double k_white[3][4] = { { 1, 1, 1, 1 }, { 1, 1, 1, 1 }, { 1, 1, 1, 1 } };
static const double k_red[3][4] = { { 1, 0, 0, 1 }, { 1, 0, 0, 1 }, { 1, 0, 0, 1 } };
static const double k_green[3][4] = { { 0, 1, 0, 1 }, { 0, 1, 0, 1 }, { 0, 1, 0, 1 } };

/*
 * Is the point (px, py) inside the triangle: 1 inside, 0 outside, -1 within 1/256 of a pixel of an edge (where the
 * fill rule and the hardware's snapping decide: not compared). The edge functions in 1/256 units, exactly; the
 * barycentric weights into bary.
 */
static int
tri_cover(const double v[3][3], double px, double py, double bary[3])
{
	int64_t X[3], Y[3], PX = llround(px * 256), PY = llround(py * 256), area, e[3];
	int sign, state = 1;

	for (int i = 0; i < 3; i++) {
		X[i] = llround(v[i][0] * 256);
		Y[i] = llround(v[i][1] * 256);
	}
	area = (X[1] - X[0]) * (Y[2] - Y[0]) - (Y[1] - Y[0]) * (X[2] - X[0]);
	if (area == 0) {
		return 0;
	}
	sign = area > 0 ? 1 : -1;
	for (int i = 0; i < 3; i++) {
		int a = (i + 1) % 3, b = (i + 2) % 3;
		double length = hypot((double)(X[b] - X[a]), (double)(Y[b] - Y[a]));

		e[i] = ((X[b] - X[a]) * (PY - Y[a]) - (Y[b] - Y[a]) * (PX - X[a])) * sign;
		if (e[i] < 0 && (double)-e[i] >= length) {
			return 0;
		}
		if (fabs((double)e[i]) < length) {
			state = -1;
		}
	}
	for (int i = 0; i < 3; i++) {
		bary[i] = (double)e[i] / (double)(area * sign);
	}
	return state;
}

static void
encode_tri(id<MTLRenderCommandEncoder> e, const double v[3][3], const double colour[3][4], unsigned w, unsigned h)
{
	float p[12], c[12], size[2] = { (float)w, (float)h };

	for (int i = 0; i < 3; i++) {
		p[i * 4] = (float)v[i][0];
		p[i * 4 + 1] = (float)v[i][1];
		p[i * 4 + 2] = (float)v[i][2];
		p[i * 4 + 3] = 1;
		for (int k = 0; k < 4; k++) {
			c[i * 4 + k] = (float)colour[i][k];
		}
	}
	[e setVertexBytes:p length:sizeof(p) atIndex:0];
	[e setVertexBytes:c length:sizeof(c) atIndex:1];
	[e setVertexBytes:size length:sizeof(size) atIndex:2];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

static const struct pix_format *
rgba8_format(void)
{
	for (int i = 0; i < FORMAT_COUNT; i++) {
		if (g_formats[i].format == MTLPixelFormatRGBA8Unorm) {
			return &g_formats[i];
		}
	}
	return NULL;
}

/* an RGBA8 target of w x h read back (px) against want (4 doubles a pixel), skip[] pixels not compared */
static void
draw_verdict(PixCase *t, unsigned w, unsigned h, const uint8_t *px, const double *want, const BOOL *skip, double tol,
    NSString *what)
{
	const struct pix_format *f = rgba8_format();
	struct pix_m m = { 0 };
	NSString *first = nil;
	double *got = malloc((size_t)w * h * 4 * sizeof(double)), *shown = malloc((size_t)w * h * 4 * sizeof(double));
	long skipped = 0;

	for (unsigned i = 0; i < w * h; i++) {
		long bad = m.bad;

		for (int c = 0; c < 4; c++) {
			got[i * 4 + c] = px[i * 4 + c] / 255.0;
			shown[i * 4 + c] = skip[i] ? got[i * 4 + c] : want[i * 4 + c];
		}
		if (skip[i]) {
			skipped++;
			continue;
		}
		for (int c = 0; c < 4; c++) {
			m_add(&m, f, c, got[i * 4 + c], want[i * 4 + c], want + i * 4, tol);
		}
		if (m.bad != bad && first == nil) {
			first = [NSString stringWithFormat:@"pixel %u,%u: %@, want %@", i % w, i / w, vec_text(got + i * 4),
			    vec_text(want + i * 4)];
		}
	}
	[t measure:&m];
	if (m.bad == 0 && m.n > 0) {
		[t pass:@"%@ (%ld pixels on edges not compared)", what, skipped];
	} else {
		[t fail:@"%@: %ld of %ld values off%@", what, m.bad, m.n, first != nil ? [NSString stringWithFormat:@"; the first %@",
		    first] : @""];
		fmt_pictures(t, f, w, h, got, shown);
	}
	free(got);
	free(shown);
}

/* the RGBA8 render target, cleared to opaque black, and its pass */
static id<MTLTexture>
draw_target(unsigned w, unsigned h, MTLRenderPassDescriptor *pass, MTLClearColor clear)
{
	id<MTLTexture> target = new_texture(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageRenderTarget |
	    MTLTextureUsageShaderRead, NO);

	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = clear;
	return target;
}

/* two triangles with a colour per vertex, the second over the first: coverage at pixel centres, colours interpolated */
static void
draw_triangles(PixCase *t)
{
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> target = draw_target(DW, DH, pass, MTLClearColorMake(0, 0, 0, 1));
	NSString *problem = nil;
	id<MTLRenderPipelineState> pipe = render_pipeline(@"pv_draw", @"pf_color", MTLPixelFormatRGBA8Unorm, NULL, &problem);
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> e;
	uint8_t px[DW * DH * 4];
	double want[DW * DH * 4];
	BOOL skip[DW * DH];

	if (pipe == nil || target == nil) {
		[t fail:@"%@", pipe == nil ? problem : @"no RGBA8 target"];
		return;
	}
	buffer = [g_queue commandBuffer];
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:pipe];
	encode_tri(e, k_t1, k_t1c, DW, DH);
	encode_tri(e, k_t2, k_t2c, DW, DH);
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:DW * 4 fromRegion:MTLRegionMake2D(0, 0, DW, DH) mipmapLevel:0];
	for (unsigned y = 0; y < DH; y++) {
		for (unsigned x = 0; x < DW; x++) {
			unsigned i = y * DW + x;
			double b1[3], b2[3], *w = want + i * 4;
			int c1 = tri_cover(k_t1, x + 0.5, y + 0.5, b1), c2 = tri_cover(k_t2, x + 0.5, y + 0.5, b2);

			skip[i] = c2 < 0 || (c2 == 0 && c1 < 0);
			for (int c = 0; c < 4; c++) {
				w[c] = c2 > 0 ? b2[0] * k_t2c[0][c] + b2[1] * k_t2c[1][c] + b2[2] * k_t2c[2][c] :
				    c1 > 0 ? b1[0] * k_t1c[0][c] + b1[1] * k_t1c[1][c] + b1[2] * k_t1c[2][c] : (c == 3 ? 1 : 0);
				w[c] = round(clamp01(w[c]) * 255) / 255;
			}
		}
	}
	draw_verdict(t, DW, DH, px, want, skip, 2, @"two triangles, colours interpolated, max <= 2/255");
}

/* one white triangle at 4 samples a pixel, resolved: each pixel the share of its samples inside */
static void
draw_msaa(PixCase *t)
{
	MTLSamplePosition sp[4] = { { 0.375f, 0.125f }, { 0.875f, 0.375f }, { 0.125f, 0.625f }, { 0.625f, 0.875f } };
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	MTLTextureDescriptor *d;
	id<MTLTexture> msaa, resolve;
	NSString *problem = nil, *from = @"Metal's documented 4x positions";
	id<MTLRenderPipelineState> pipe;
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> e;
	uint8_t px[DW * DH * 4];
	double want[DW * DH * 4];
	BOOL skip[DW * DH];

	if ([g_dev respondsToSelector:@selector(supportsTextureSampleCount:)] && ![g_dev supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples"];
		return;
	}
	if ([g_dev respondsToSelector:@selector(getDefaultSamplePositions:count:)]) {
		MTLSamplePosition asked[4];
		BOOL sane = YES;

		memset(asked, 0, sizeof(asked));
		[g_dev getDefaultSamplePositions:asked count:4];
		for (int i = 0; i < 4; i++) {
			sane = sane && asked[i].x >= 0 && asked[i].x < 1 && asked[i].y >= 0 && asked[i].y < 1;
		}
		if (sane) {
			memcpy(sp, asked, sizeof(sp));
			from = @"the device's getDefaultSamplePositions";
		}
	}
	[t note:@"sample positions (%@): %.4g,%.4g %.4g,%.4g %.4g,%.4g %.4g,%.4g", from, sp[0].x, sp[0].y, sp[1].x, sp[1].y,
	    sp[2].x, sp[2].y, sp[3].x, sp[3].y];
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:DW height:DH mipmapped:NO];
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	msaa = [g_dev newTextureWithDescriptor:d];
	resolve = new_texture(MTLPixelFormatRGBA8Unorm, DW, DH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, NO);
	pipe = render_pipeline(@"pv_draw", @"pf_color", MTLPixelFormatRGBA8Unorm, ^(MTLRenderPipelineDescriptor *p) {
		p.rasterSampleCount = 4;
	}, &problem);
	if (msaa == nil || resolve == nil || pipe == nil) {
		[t fail:@"%@", pipe == nil ? problem : @"the 4x texture or its resolve texture refused"];
		return;
	}
	pass.colorAttachments[0].texture = msaa;
	pass.colorAttachments[0].resolveTexture = resolve;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	buffer = [g_queue commandBuffer];
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:pipe];
	encode_tri(e, k_t1, k_white, DW, DH);
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[resolve getBytes:px bytesPerRow:DW * 4 fromRegion:MTLRegionMake2D(0, 0, DW, DH) mipmapLevel:0];
	for (unsigned y = 0; y < DH; y++) {
		for (unsigned x = 0; x < DW; x++) {
			unsigned i = y * DW + x, inside = 0;
			double bary[3];

			skip[i] = NO;
			for (int s = 0; s < 4; s++) {
				int c = tri_cover(k_t1, x + sp[s].x, y + sp[s].y, bary);

				skip[i] = skip[i] || c < 0;
				inside += c > 0;
			}
			want[i * 4] = want[i * 4 + 1] = want[i * 4 + 2] = round(255 * inside / 4.0) / 255;
			want[i * 4 + 3] = 1;
		}
	}
	draw_verdict(t, DW, DH, px, want, skip, 1, @"a white triangle at 4x, resolved: the share of samples inside, to 1/255");
}

/* two triangles whose depths cross, LESS: the nearer at each pixel */
static void
draw_depth(PixCase *t)
{
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> target = draw_target(DW, DH, pass, MTLClearColorMake(0, 0, 0, 1)), depth;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
	    width:DW height:DH mipmapped:NO];
	MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
	NSString *problem = nil;
	id<MTLRenderPipelineState> pipe = render_pipeline(@"pv_draw", @"pf_color", MTLPixelFormatRGBA8Unorm,
	    ^(MTLRenderPipelineDescriptor *p) {
		p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	}, &problem);
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> e;
	uint8_t px[DW * DH * 4];
	double want[DW * DH * 4];
	BOOL skip[DW * DH];

	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	depth = [g_dev newTextureWithDescriptor:d];
	if (pipe == nil || depth == nil || target == nil) {
		[t fail:@"%@", pipe == nil ? problem : @"the Depth32Float or RGBA8 texture refused"];
		return;
	}
	ds.depthCompareFunction = MTLCompareFunctionLess;
	ds.depthWriteEnabled = YES;
	pass.depthAttachment.texture = depth;
	pass.depthAttachment.loadAction = MTLLoadActionClear;
	pass.depthAttachment.storeAction = MTLStoreActionDontCare;
	pass.depthAttachment.clearDepth = 1;
	buffer = [g_queue commandBuffer];
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:pipe];
	[e setDepthStencilState:[g_dev newDepthStencilStateWithDescriptor:ds]];
	encode_tri(e, k_da, k_red, DW, DH);
	encode_tri(e, k_db, k_green, DW, DH);
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:DW * 4 fromRegion:MTLRegionMake2D(0, 0, DW, DH) mipmapLevel:0];
	for (unsigned y = 0; y < DH; y++) {
		for (unsigned x = 0; x < DW; x++) {
			unsigned i = y * DW + x;
			double ba[3], bb[3], za, zb, *w = want + i * 4;
			int ca = tri_cover(k_da, x + 0.5, y + 0.5, ba), cb = tri_cover(k_db, x + 0.5, y + 0.5, bb);
			BOOL a_drawn, b_drawn;

			za = ca > 0 ? ba[0] * k_da[0][2] + ba[1] * k_da[1][2] + ba[2] * k_da[2][2] : 1;
			zb = cb > 0 ? bb[0] * k_db[0][2] + bb[1] * k_db[1][2] + bb[2] * k_db[2][2] : 1;
			skip[i] = ca < 0 || cb < 0 || (ca > 0 && cb > 0 && fabs(za - zb) < 1e-5);
			a_drawn = ca > 0 && za < 1;
			b_drawn = cb > 0 && zb < (a_drawn ? za : 1);
			w[0] = !b_drawn && a_drawn;
			w[1] = b_drawn;
			w[2] = 0;
			w[3] = 1;
		}
	}
	draw_verdict(t, DW, DH, px, want, skip, 1, @"red then green, depths crossing, LESS: the nearer one at each pixel");
}

/* two triangles counted into the stencil (colour writes off), then the overlap yellow (EQUAL 2), the rest cyan (EQUAL 1) */
static void
draw_stencil(PixCase *t)
{
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> target = draw_target(DW, DH, pass, MTLClearColorMake(0, 0, 0, 1)), stencil;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8 width:DW
	    height:DH mipmapped:NO];
	MTLDepthStencilDescriptor *count = [MTLDepthStencilDescriptor new], *equal = [MTLDepthStencilDescriptor new];
	NSString *problem = nil;
	id<MTLRenderPipelineState> mask = render_pipeline(@"pv_draw", @"pf_color", MTLPixelFormatRGBA8Unorm,
	    ^(MTLRenderPipelineDescriptor *p) {
		p.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
		p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
	}, &problem);
	id<MTLRenderPipelineState> fill = render_pipeline(@"pv_full", @"pf_solid_f", MTLPixelFormatRGBA8Unorm,
	    ^(MTLRenderPipelineDescriptor *p) {
		p.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
	}, &problem);
	static const float yellow[4] = { 1, 1, 0, 1 }, cyan[4] = { 0, 1, 1, 1 };
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> e;
	uint8_t px[DW * DH * 4];
	double want[DW * DH * 4];
	BOOL skip[DW * DH];

	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	stencil = [g_dev newTextureWithDescriptor:d];
	if (mask == nil || fill == nil || stencil == nil || target == nil) {
		[t fail:@"%@", mask == nil || fill == nil ? problem : @"the Stencil8 or RGBA8 texture refused"];
		return;
	}
	{
		MTLStencilDescriptor *inc = [MTLStencilDescriptor new], *eq = [MTLStencilDescriptor new];

		inc.stencilCompareFunction = MTLCompareFunctionAlways;
		inc.depthStencilPassOperation = MTLStencilOperationIncrementClamp;
		eq.stencilCompareFunction = MTLCompareFunctionEqual;
		count.frontFaceStencil = inc;
		count.backFaceStencil = inc;
		equal.frontFaceStencil = eq;
		equal.backFaceStencil = eq;
	}
	pass.stencilAttachment.texture = stencil;
	pass.stencilAttachment.loadAction = MTLLoadActionClear;
	pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
	pass.stencilAttachment.clearStencil = 0;
	buffer = [g_queue commandBuffer];
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:mask];
	[e setDepthStencilState:[g_dev newDepthStencilStateWithDescriptor:count]];
	encode_tri(e, k_t1, k_white, DW, DH);
	encode_tri(e, k_t2, k_white, DW, DH);
	[e setRenderPipelineState:fill];
	[e setDepthStencilState:[g_dev newDepthStencilStateWithDescriptor:equal]];
	[e setStencilReferenceValue:2];
	[e setFragmentBytes:yellow length:sizeof(yellow) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e setStencilReferenceValue:1];
	[e setFragmentBytes:cyan length:sizeof(cyan) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:DW * 4 fromRegion:MTLRegionMake2D(0, 0, DW, DH) mipmapLevel:0];
	for (unsigned y = 0; y < DH; y++) {
		for (unsigned x = 0; x < DW; x++) {
			unsigned i = y * DW + x;
			double bary[3], *w = want + i * 4;
			int c1 = tri_cover(k_t1, x + 0.5, y + 0.5, bary), c2 = tri_cover(k_t2, x + 0.5, y + 0.5, bary);
			int n = (c1 > 0) + (c2 > 0);

			skip[i] = c1 < 0 || c2 < 0;
			w[0] = n == 2;
			w[1] = n != 0;
			w[2] = n == 1;
			w[3] = 1;
		}
	}
	draw_verdict(t, DW, DH, px, want, skip, 1, @"stencil INCR_CLAMP of two triangles, then EQUAL 2 yellow, EQUAL 1 cyan");
}

/* the blend modes: a full-target draw of one colour over the cleared colour */
static const struct blend_mode {
	const char *name;
	MTLBlendOperation rgb_op, alpha_op;
	MTLBlendFactor rgb_src, rgb_dst, alpha_src, alpha_dst;
	MTLColorWriteMask mask;
} g_blends[] = {
	{ "alpha", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha,
	  MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha, MTLColorWriteMaskAll },
	{ "premultiplied", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorOne, MTLBlendFactorOneMinusSourceAlpha,
	  MTLBlendFactorOne, MTLBlendFactorOneMinusSourceAlpha, MTLColorWriteMaskAll },
	{ "additive", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorOne, MTLBlendFactorOne, MTLBlendFactorOne,
	  MTLBlendFactorOne, MTLColorWriteMaskAll },
	{ "multiply", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorDestinationColor, MTLBlendFactorZero,
	  MTLBlendFactorDestinationAlpha, MTLBlendFactorZero, MTLColorWriteMaskAll },
	{ "screen", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorOne, MTLBlendFactorOneMinusSourceColor,
	  MTLBlendFactorOne, MTLBlendFactorOneMinusSourceAlpha, MTLColorWriteMaskAll },
	{ "min", MTLBlendOperationMin, MTLBlendOperationMin, MTLBlendFactorOne, MTLBlendFactorOne, MTLBlendFactorOne,
	  MTLBlendFactorOne, MTLColorWriteMaskAll },
	{ "max", MTLBlendOperationMax, MTLBlendOperationMax, MTLBlendFactorOne, MTLBlendFactorOne, MTLBlendFactorOne,
	  MTLBlendFactorOne, MTLColorWriteMaskAll },
	{ "subtract", MTLBlendOperationSubtract, MTLBlendOperationSubtract, MTLBlendFactorOne, MTLBlendFactorOne,
	  MTLBlendFactorOne, MTLBlendFactorOne, MTLColorWriteMaskAll },
	{ "revsubtract", MTLBlendOperationReverseSubtract, MTLBlendOperationReverseSubtract, MTLBlendFactorSourceAlpha,
	  MTLBlendFactorOne, MTLBlendFactorSourceAlpha, MTLBlendFactorOne, MTLColorWriteMaskAll },
	{ "constant", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorBlendColor, MTLBlendFactorOneMinusBlendColor,
	  MTLBlendFactorBlendAlpha, MTLBlendFactorOneMinusBlendAlpha, MTLColorWriteMaskAll },
	{ "saturate", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorSourceAlphaSaturated, MTLBlendFactorOne,
	  MTLBlendFactorSourceAlphaSaturated, MTLBlendFactorZero, MTLColorWriteMaskAll },
	{ "separate", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha,
	  MTLBlendFactorZero, MTLBlendFactorOne, MTLColorWriteMaskAll },
	{ "writemask", MTLBlendOperationAdd, MTLBlendOperationAdd, MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha,
	  MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha, MTLColorWriteMaskRed | MTLColorWriteMaskBlue },
};
#define BLEND_COUNT ((int)(sizeof(g_blends) / sizeof(g_blends[0])))

static double
blend_factor(MTLBlendFactor f, int c, const double s[4], const double d[4], const double k[4])
{
	switch (f) {
	case MTLBlendFactorZero:
		return 0;
	case MTLBlendFactorOne:
		return 1;
	case MTLBlendFactorSourceColor:
		return s[c];
	case MTLBlendFactorOneMinusSourceColor:
		return 1 - s[c];
	case MTLBlendFactorSourceAlpha:
		return s[3];
	case MTLBlendFactorOneMinusSourceAlpha:
		return 1 - s[3];
	case MTLBlendFactorDestinationColor:
		return d[c];
	case MTLBlendFactorOneMinusDestinationColor:
		return 1 - d[c];
	case MTLBlendFactorDestinationAlpha:
		return d[3];
	case MTLBlendFactorOneMinusDestinationAlpha:
		return 1 - d[3];
	case MTLBlendFactorSourceAlphaSaturated:
		return c == 3 ? 1 : fmin(s[3], 1 - d[3]);
	case MTLBlendFactorBlendColor:
		return k[c];
	case MTLBlendFactorOneMinusBlendColor:
		return 1 - k[c];
	case MTLBlendFactorBlendAlpha:
		return k[3];
	case MTLBlendFactorOneMinusBlendAlpha:
		return 1 - k[3];
	default:
		return NAN;
	}
}

static double
blend_value(MTLBlendOperation op, MTLBlendFactor fs, MTLBlendFactor fd, int c, const double s[4], const double d[4],
    const double k[4])
{
	double S = s[c] * blend_factor(fs, c, s, d, k), D = d[c] * blend_factor(fd, c, s, d, k);

	switch (op) {
	case MTLBlendOperationAdd:
		return S + D;
	case MTLBlendOperationSubtract:
		return S - D;
	case MTLBlendOperationReverseSubtract:
		return D - S;
	case MTLBlendOperationMin:
		return fmin(s[c], d[c]);
	case MTLBlendOperationMax:
		return fmax(s[c], d[c]);
	default:
		return NAN;
	}
}

static void
draw_blend(PixCase *t, int which)
{
	enum { W = 8, H = 8 };
	const struct blend_mode *b = &g_blends[which];
	static const double dst[4] = { 0.25, 0.4, 0.75, 0.6 }, k[4] = { 0.3, 0.6, 0.9, 0.5 };
	static const float src[4] = { 0.8f, 0.4f, 0.2f, 0.6f };
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> target = draw_target(W, H, pass, MTLClearColorMake(dst[0], dst[1], dst[2], dst[3]));
	NSString *problem = nil;
	id<MTLRenderPipelineState> pipe = render_pipeline(@"pv_full", @"pf_solid_f", MTLPixelFormatRGBA8Unorm,
	    ^(MTLRenderPipelineDescriptor *p) {
		p.colorAttachments[0].blendingEnabled = YES;
		p.colorAttachments[0].rgbBlendOperation = b->rgb_op;
		p.colorAttachments[0].alphaBlendOperation = b->alpha_op;
		p.colorAttachments[0].sourceRGBBlendFactor = b->rgb_src;
		p.colorAttachments[0].destinationRGBBlendFactor = b->rgb_dst;
		p.colorAttachments[0].sourceAlphaBlendFactor = b->alpha_src;
		p.colorAttachments[0].destinationAlphaBlendFactor = b->alpha_dst;
		p.colorAttachments[0].writeMask = b->mask;
	}, &problem);
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> e;
	uint8_t px[W * H * 4];
	double want[W * H * 4], s[4], d[4], value[4];
	BOOL skip[W * H];

	if (pipe == nil || target == nil) {
		[t fail:@"%@", pipe == nil ? problem : @"no RGBA8 target"];
		return;
	}
	buffer = [g_queue commandBuffer];
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:pipe];
	[e setBlendColorRed:(float)k[0] green:(float)k[1] blue:(float)k[2] alpha:(float)k[3]];
	[e setFragmentBytes:src length:sizeof(src) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	/* (build 31) the source and the stored destination in full BEFORE the blend: build 30 filled them in the loop
	   below, so the red, green and blue reference read s[3] and d[3] before they were set -- an alpha factor of 0, and
	   "alpha", "premultiplied", "separate", "writemask" and "revsubtract" wanted (close to) the bare destination */
	for (int c = 0; c < 4; c++) {
		s[c] = src[c];
		d[c] = llround(dst[c] * 255) / 255.0;    /* (the cleared colour as stored) */
	}
	for (int c = 0; c < 4; c++) {
		static const MTLColorWriteMask bit[4] = { MTLColorWriteMaskRed, MTLColorWriteMaskGreen, MTLColorWriteMaskBlue,
			                                  MTLColorWriteMaskAlpha };

		value[c] = c < 3 ? blend_value(b->rgb_op, b->rgb_src, b->rgb_dst, c, s, d, k) :
		    blend_value(b->alpha_op, b->alpha_src, b->alpha_dst, c, s, d, k);
		value[c] = (b->mask & bit[c]) ? round(clamp01(value[c]) * 255) / 255 : d[c];
	}
	for (unsigned i = 0; i < W * H; i++) {
		memcpy(want + i * 4, value, sizeof(value));
		skip[i] = NO;
	}
	draw_verdict(t, W, H, px, want, skip, 1, [NSString stringWithFormat:@"blend \"%s\" of (0.8 0.4 0.2 0.6) over "
	    "(0.25 0.4 0.75 0.6), to 1/255", b->name]);
}

/*
 * pix.draw.ubo_offsets (build 32, W10 P2b): a constant buffer bound at offsets that are not multiples of 64 -- 0, 16,
 * 48, 80, 256 and 52 (a multiple of 4 only) -- one draw per offset into its own 2-pixel column, the first bound, the
 * rest moved with an offset-only rebind, then 48 again (a repeat). Four ways: a constant index in the fragment stage
 * (the driver pushes the range into the constant file), an index the pixel decides (read through the buffer's
 * descriptor), the vertex stage, and offset 48 drawn in two command buffers with the CPU rewriting those bytes between
 * them (the second must show the new bytes). The reference is the buffer's own float4 at offset + 16 * index; every
 * float in the buffer is k/255 (k in 8..247), so the RGBA8 target holds exactly k: compared exactly. Neighbouring
 * vec4s differ by 28/255, 64-byte blocks by 112/255, so a read of the wrong one is far off.
 */
enum { UBO_CONST, UBO_DYN, UBO_VERTEX, UBO_REWRITE };
static const NSUInteger g_ubo_offsets[] = { 0, 16, 48, 80, 256, 52 };
enum { UBO_N = sizeof(g_ubo_offsets) / sizeof(g_ubo_offsets[0]), UBO_COLS = UBO_N + 1, UW = UBO_COLS * 2, UH = 2 };

/* float j of the buffer as k/255, k in 8..247: neighbouring vec4s 28 apart, 64-byte blocks 112 apart (mod 240) */
static float
ubo_value(NSUInteger j, unsigned salt)
{
	return (float)(8 + (j * 7 + salt) % 240) / 255.0f;
}

static void
ubo_fill(id<MTLBuffer> b, NSUInteger from, NSUInteger count, unsigned salt)
{
	float *f = (float *)b.contents;

	for (NSUInteger j = from; j < from + count; j++) {
		f[j] = ubo_value(j, salt);
	}
}

/* the reference: the float4 at `byte` of the buffer, as an RGBA8 target stores it */
static void
ubo_want(id<MTLBuffer> b, NSUInteger byte, double *want)
{
	const float *f = (const float *)((const char *)b.contents + byte);

	for (int c = 0; c < 4; c++) {
		want[c] = round(clamp01(f[c]) * 255) / 255;
	}
}

static void
draw_ubo(PixCase *t, int which)
{
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> target = draw_target(UW, UH, pass, MTLClearColorMake(0, 0, 0, 0));
	id<MTLBuffer> u = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
	NSString *problem = nil;
	id<MTLRenderPipelineState> pipe = which == UBO_VERTEX ? render_pipeline(@"pv_ubo", @"pf_ubo_flat",
	    MTLPixelFormatRGBA8Unorm, NULL, &problem) : render_pipeline(@"pv_full", which == UBO_DYN ? @"pf_ubo_dyn" :
	    @"pf_ubo_const", MTLPixelFormatRGBA8Unorm, NULL, &problem);
	uint8_t px[UW * UH * 4];
	double want[UW * UH * 4];
	BOOL skip[UW * UH];
	const uint32_t k = 1;      /* (UBO_DYN: u[1] on even pixels, u[2] on odd ones) */

	if (pipe == nil || target == nil || u == nil) {
		[t fail:@"%@", pipe == nil ? problem : target == nil ? @"no RGBA8 target" : @"no 4 KB buffer"];
		return;
	}
	ubo_fill(u, 0, 1024, 0);
	for (unsigned i = 0; i < UW * UH; i++) {
		skip[i] = YES;
	}
	if (which == UBO_REWRITE) {
		/* A: offset 48 into column 0; the CPU rewrites u[1] there (bytes 64..79); B: offset 48 into column 1, loaded */
		for (int turn = 0; turn < 2; turn++) {
			id<MTLCommandBuffer> buffer = [g_queue commandBuffer];

			pass.colorAttachments[0].loadAction = turn == 0 ? MTLLoadActionClear : MTLLoadActionLoad;
			id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];

			[e setRenderPipelineState:pipe];
			[e setViewport:(MTLViewport){ turn * 2.0, 0, 2, UH, 0, 1 }];
			[e setFragmentBuffer:u offset:48 atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
			if (!finish(buffer, &problem)) {
				[t fail:@"%@", problem];
				return;
			}
			for (unsigned y = 0; y < UH; y++) {
				for (unsigned x = turn * 2; x < turn * 2 + 2; x++) {
					ubo_want(u, 48 + 16, want + (y * UW + x) * 4);
					skip[y * UW + x] = NO;
				}
			}
			ubo_fill(u, (48 + 16) / 4, 8, 101);      /* (after A's reference: B's is the new bytes) */
		}
	} else {
		id<MTLCommandBuffer> buffer = [g_queue commandBuffer];
		id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];

		[e setRenderPipelineState:pipe];
		if (which == UBO_DYN) {
			[e setFragmentBytes:&k length:sizeof(k) atIndex:1];
		}
		/* one column per offset (the first bound, the rest moved: offset-only rebinds), then 48 again (a repeat) */
		for (unsigned col = 0; col < UBO_COLS; col++) {
			NSUInteger off = col < UBO_N ? g_ubo_offsets[col] : 48;

			[e setViewport:(MTLViewport){ col * 2.0, 0, 2, UH, 0, 1 }];
			if (which == UBO_VERTEX) {
				col == 0 ? [e setVertexBuffer:u offset:off atIndex:0] : [e setVertexBufferOffset:off atIndex:0];
			} else {
				col == 0 ? [e setFragmentBuffer:u offset:off atIndex:0] : [e setFragmentBufferOffset:off atIndex:0];
			}
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			for (unsigned y = 0; y < UH; y++) {
				for (unsigned x = col * 2; x < col * 2 + 2; x++) {
					NSUInteger index = which == UBO_DYN ? k + (x & 1) : 1;

					ubo_want(u, off + 16 * index, want + (y * UW + x) * 4);
					skip[y * UW + x] = NO;
				}
			}
		}
		[e endEncoding];
		if (!finish(buffer, &problem)) {
			[t fail:@"%@", problem];
			return;
		}
	}
	[target getBytes:px bytesPerRow:UW * 4 fromRegion:MTLRegionMake2D(0, 0, UW, UH) mipmapLevel:0];
	draw_verdict(t, UW, UH, px, want, skip, 0, which == UBO_REWRITE ? @"u[1] at offset 48 in two command buffers, the "
	    "CPU rewriting its bytes between them, exactly" : [NSString stringWithFormat:@"%s at offsets 0/16/48/80/256/52 "
	    "and 48 again (2-pixel columns), exactly", which == UBO_CONST ? "u[1], fragment" : which == UBO_DYN ?
	    "u[1 + (x & 1)], fragment" : "u[1], vertex"]);
}

enum { DRAW_TRIANGLES, DRAW_MSAA, DRAW_DEPTH, DRAW_STENCIL, DRAW_BLEND, DRAW_UBO };

static void
case_draw(PixCase *t, int which, int op)
{
	if (!lib_ready(t)) {
		return;
	}
	switch (which) {
	case DRAW_TRIANGLES:
		draw_triangles(t);
		break;
	case DRAW_MSAA:
		draw_msaa(t);
		break;
	case DRAW_DEPTH:
		draw_depth(t);
		break;
	case DRAW_STENCIL:
		draw_stencil(t);
		break;
	case DRAW_BLEND:
		draw_blend(t, op);
		break;
	case DRAW_UBO:
		draw_ubo(t, op);
		break;
	}
}

#pragma mark pix.nocopy: buffers over the application's own memory (build 32, W10 P4.6)

/*
 * newBufferWithBytesNoCopy over page-aligned memory of the application's own (mmap), every answer exact: the GPU
 * reads the memory and writes it, the CPU sees the writes after completion, and the GPU sees what the CPU wrote between
 * two command buffers, read at an offset across a page boundary (.rw); a texture over such a buffer written and read
 * in one command buffer, through the texture and through the buffer (.texture); a managed one's didModifyRange
 * (.managed: macOS's storage mode, which iOS's SDK does not name -- a SKIP when refused); a buffer a kernel reaches only
 * through an argument buffer, made resident with useResource (.argbuffer); the deallocator called once, after the last
 * release, with the GPU's writes in the memory by then (.deallocator); memory 64 bytes past a page boundary refused
 * (.misaligned: nil is the PASS). The port's driver serves NoCopy only with the boot-arg metal_nocopy=1 (otherwise nil,
 * and a line in its log): every case is then a SKIP, "NoCopy not served (nil)".
 */
enum { NC_RW, NC_TEXTURE, NC_MANAGED, NC_ARGBUFFER, NC_DEALLOCATOR, NC_MISALIGNED };

/* MTLResourceStorageModeManaged: macOS's, marked unavailable in iOS's SDK */
#define NC_MANAGED_OPTION ((MTLResourceOptions)(1u << MTLResourceStorageModeShift))

static NSUInteger nc_page(void) { return (NSUInteger)getpagesize(); }

/* word i of the pattern `salt` fills memory with */
static uint32_t nc_word(NSUInteger i, uint32_t salt) { return (uint32_t)i * 0x01000193u + 0x9e3779b9u * (salt + 1); }

/* `bytes` (a multiple of the page) of fresh page-aligned memory holding the pattern `salt`; NULL when there is none */
static uint32_t *
nc_memory(NSUInteger bytes, uint32_t salt)
{
	uint32_t *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);

	if (p == MAP_FAILED) {
		return NULL;
	}
	for (NSUInteger i = 0; i < bytes / 4; i++) {
		p[i] = nc_word(i, salt);
	}
	return p;
}

/* a NoCopy buffer over p, its deallocator unmapping it -- or nil, p unmapped here */
static id<MTLBuffer>
nc_buffer(uint32_t *p, NSUInteger bytes, MTLResourceOptions options)
{
	id<MTLBuffer> b = [g_dev newBufferWithBytesNoCopy:p length:bytes options:options deallocator:^(void *at,
	    NSUInteger length) {
		munmap(at, length);
	}];

	if (b == nil) {
		munmap(p, bytes);
	}
	return b;
}

/* does the device give a NoCopy buffer over a page of its own (the question every case asks first) */
static BOOL
nc_served(void)
{
	NSUInteger page = nc_page();
	uint32_t *p = nc_memory(page, 9);
	BOOL served;

	if (p == NULL) {
		return NO;
	}
	@autoreleasepool {
		served = nc_buffer(p, page, MTLResourceStorageModeShared) != nil;
	}
	return served;
}

static id<MTLComputePipelineState>
nc_pipeline(NSString *name, NSString **problem)
{
	NSError *error = nil;
	id<MTLComputePipelineState> k = [g_dev newComputePipelineStateWithFunction:[g_lib newFunctionWithName:name]
	    error:&error];

	if (k == nil) {
		*problem = [NSString stringWithFormat:@"the compute pipeline %@ was refused: %@", name,
		    error.localizedDescription ?: @"nil, no error"];
	}
	return k;
}

/* n threads of k (groups of 64) over buffer 0 (a, from offset) and buffer 1 (o), in its own encoder of buffer */
static void
nc_dispatch(id<MTLCommandBuffer> buffer, id<MTLComputePipelineState> k, id<MTLBuffer> a, NSUInteger offset,
    id<MTLBuffer> o, NSUInteger n)
{
	id<MTLComputeCommandEncoder> e = [buffer computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:a offset:offset atIndex:0];
	[e setBuffer:o offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(n / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[e endEncoding];
}

/* n words against what they should be: nil when all are right, else how many are not and the first */
static NSString *
nc_compare(NSString *what, const uint32_t *got, const uint32_t *want, NSUInteger n)
{
	NSUInteger bad = 0, at = 0;

	for (NSUInteger i = 0; i < n; i++) {
		if (got[i] != want[i] && bad++ == 0) {
			at = i;
		}
	}
	return bad == 0 ? nil : [NSString stringWithFormat:@"%@: %lu of %lu words wrong, the first word %lu %#x, not %#x",
	    what, (unsigned long)bad, (unsigned long)n, (unsigned long)at, got[at], want[at]];
}

/* the verdict of a case: PASS with what, or FAIL with every finding */
static void
nc_verdict(PixCase *t, NSMutableArray<NSString *> *wrong, NSString *what)
{
	if (wrong.count != 0) {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
	} else {
		[t pass:@"%@", what];
	}
}

/* the GPU reads and writes the memory (the CPU sees the writes); the CPU writes, the GPU reads at an offset */
static void
nc_rw(PixCase *t)
{
	NSUInteger page = nc_page(), bytes = 4 * page, n = bytes / 4, off = page - 256, m = 1024;
	uint32_t *p = nc_memory(bytes, 0), *want = malloc(bytes);
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	NSString *problem = nil, *found;
	id<MTLComputePipelineState> rw = nc_pipeline(@"pk_nc_rw", &problem);
	id<MTLComputePipelineState> copy = rw == nil ? nil : nc_pipeline(@"pk_nc_copy", &problem);
	id<MTLBuffer> b = p == NULL ? nil : nc_buffer(p, bytes, MTLResourceStorageModeShared);
	id<MTLBuffer> o = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> buffer;

	if (b == nil || rw == nil || copy == nil) {
		[t fail:@"%@", p == NULL ? @"no memory (mmap)" : b == nil ? [NSString stringWithFormat:@"NoCopy gave nil for "
		    "%lu bytes (it gave a page)", (unsigned long)bytes] : problem];
		free(want);
		return;
	}
	[t note:@"%lu bytes from a page boundary (pages of %lu): contents %s the memory given, length %lu",
	    (unsigned long)bytes, (unsigned long)page, b.contents == p ? "is" : "is NOT", (unsigned long)b.length];
	if (b.contents != p) {
		[wrong addObject:@"contents is not the memory given"];
	}
	/* 1: the GPU reads every word (into o) and writes it back changed */
	memset(o.contents, 0xff, bytes);
	buffer = [g_queue commandBuffer];
	nc_dispatch(buffer, rw, b, 0, o, n);
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		free(want);
		return;
	}
	for (NSUInteger i = 0; i < n; i++) {
		want[i] = nc_word(i, 0) ^ 0x5a5a5a5au;
	}
	if ((found = nc_compare(@"what the GPU read", o.contents, want, n)) != nil) {
		[wrong addObject:found];
	}
	for (NSUInteger i = 0; i < n; i++) {
		want[i] = nc_word(i, 0) * 3u + (uint32_t)i;
	}
	if ((found = nc_compare(@"what the GPU wrote, as the CPU sees it", p, want, n)) != nil) {
		[wrong addObject:found];
	}
	/* 2: the CPU rewrites words across the first page boundary; the GPU copies 4 KB bound at page - 256 */
	for (NSUInteger i = off / 4 + 32; i < off / 4 + 300; i++) {
		p[i] = nc_word(i, 7);
	}
	memcpy(want, p + off / 4, m * 4);
	memset(o.contents, 0xff, bytes);
	buffer = [g_queue commandBuffer];
	nc_dispatch(buffer, copy, b, off, o, m);
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		free(want);
		return;
	}
	if ((found = nc_compare([NSString stringWithFormat:@"what the GPU read at offset %lu after the CPU's writes",
	    (unsigned long)off], o.contents, want, m)) != nil) {
		[wrong addObject:found];
	}
	free(want);
	nc_verdict(t, wrong, [NSString stringWithFormat:@"%lu bytes: read and written by the GPU, its writes seen by the CPU; "
	    "the CPU's writes across a page boundary read by the GPU from offset %lu in the next command buffer",
	    (unsigned long)bytes, (unsigned long)off]);
}

/* a texture over the buffer, written by one encoder and read by the next -- through the texture and the buffer */
static void
nc_texture(PixCase *t)
{
	enum { TW = 16, TH = 16, TN = TW * TH };
	NSUInteger page = nc_page(), align = 256, bpr, bytes, n;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	NSString *problem = nil, *found;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Uint
	    width:TW height:TH mipmapped:NO];
	uint32_t at[TN * 2];

	if ([g_dev respondsToSelector:@selector(minimumLinearTextureAlignmentForPixelFormat:)]) {
		align = MAX((NSUInteger)1, [g_dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Uint]);
	}
	bpr = (TW * 4 + align - 1) / align * align;
	bytes = (bpr * TH + page - 1) / page * page;
	n = bytes / 4;

	uint32_t *p = nc_memory(bytes, 1), *want = malloc(bytes), *texels = malloc(TN * 16);
	id<MTLComputePipelineState> write = nc_pipeline(@"pk_nc_texwrite", &problem);
	id<MTLComputePipelineState> copy = write == nil ? nil : nc_pipeline(@"pk_nc_copy", &problem);
	id<MTLBuffer> b = p == NULL ? nil : nc_buffer(p, bytes, MTLResourceStorageModeShared);
	id<MTLBuffer> read = [g_dev newBufferWithLength:TN * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> words = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	id<MTLTexture> tex;

	if (b == nil || write == nil || copy == nil || g_pk_read_u == nil) {
		[t fail:@"%@", p == NULL ? @"no memory (mmap)" : b == nil ? [NSString stringWithFormat:@"NoCopy gave nil for "
		    "%lu bytes (it gave a page)", (unsigned long)bytes] : problem ?: @"no pk_read_u (see pix.library)"];
		free(want);
		free(texels);
		return;
	}
	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	d.storageMode = MTLStorageModeShared;
	tex = [b newTextureWithDescriptor:d offset:0 bytesPerRow:bpr];
	[t note:@"a 16x16 RGBA8Uint texture over %lu bytes, bytesPerRow %lu (the device's linear alignment %lu): %@",
	    (unsigned long)bytes, (unsigned long)bpr, (unsigned long)align, tex != nil ? @"made" : @"nil"];
	if (tex == nil) {
		[t fail:@"the buffer gave no texture (RGBA8Uint 16x16, bytesPerRow %lu)", (unsigned long)bpr];
		free(want);
		free(texels);
		return;
	}
	for (unsigned i = 0; i < TN; i++) {
		at[i * 2] = i % TW;
		at[i * 2 + 1] = i / TW;
	}
	memset(read.contents, 0xff, read.length);
	memset(words.contents, 0xff, words.length);
	id<MTLCommandBuffer> buffer = [g_queue commandBuffer];
	id<MTLComputeCommandEncoder> e = [buffer computeCommandEncoder];

	/* one encoder writes every texel; the next reads them through the texture, then every word through the buffer */
	[e setComputePipelineState:write];
	[e setTexture:tex atIndex:0];
	[e dispatchThreadgroups:MTLSizeMake(TW / 8, TH / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[e endEncoding];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:g_pk_read_u];
	[e setTexture:tex atIndex:0];
	[e setBytes:at length:sizeof(at) atIndex:0];
	[e setBuffer:read offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(TN / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[e setComputePipelineState:copy];
	[e setBuffer:b offset:0 atIndex:0];
	[e setBuffer:words offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(n / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		free(want);
		free(texels);
		return;
	}
	/* texel (x, y) = (x, y, x ^ y, 0xa5); the bytes between rows (bytesPerRow past 64) keep the pattern */
	for (unsigned i = 0; i < TN; i++) {
		unsigned x = i % TW, y = i / TW;

		texels[i * 4] = x, texels[i * 4 + 1] = y, texels[i * 4 + 2] = x ^ y, texels[i * 4 + 3] = 0xa5;
	}
	for (NSUInteger i = 0; i < n; i++) {
		NSUInteger x = i * 4 % bpr / 4, y = i * 4 / bpr;

		want[i] = x < TW && y < TH ? (uint32_t)(x | y << 8 | (x ^ y) << 16 | 0xa5u << 24) : nc_word(i, 1);
	}
	if ((found = nc_compare(@"the texels read through the texture (4 words each)", read.contents, texels, TN * 4)) !=
	    nil) {
		[wrong addObject:found];
	}
	if ((found = nc_compare(@"the buffer's words read after the texture's writes", words.contents, want, n)) != nil) {
		[wrong addObject:found];
	}
	if ((found = nc_compare(@"the memory as the CPU sees it", p, want, n)) != nil) {
		[wrong addObject:found];
	}
	free(want);
	free(texels);
	nc_verdict(t, wrong, [NSString stringWithFormat:@"a texture over the buffer (bytesPerRow %lu) written, then read "
	    "through itself and through the buffer in the same command buffer; the CPU sees the texels and the bytes "
	    "between rows untouched", (unsigned long)bpr]);
}

/* a managed NoCopy buffer: the CPU's change made known with didModifyRange, then read by the GPU */
static void
nc_managed(PixCase *t)
{
	NSUInteger page = nc_page(), bytes = 4 * page, n = bytes / 4, from = page / 4 - 40, to = page / 4 + 600;
	SEL modified = NSSelectorFromString(@"didModifyRange:");
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	NSString *problem = nil, *found;
	id<MTLComputePipelineState> copy = nc_pipeline(@"pk_nc_copy", &problem);
	uint32_t *p = nc_memory(bytes, 3), *want;
	id<MTLBuffer> b = p == NULL ? nil : nc_buffer(p, bytes, NC_MANAGED_OPTION);
	id<MTLBuffer> o = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> buffer;

	if (p == NULL || copy == nil) {
		[t fail:@"%@", p == NULL ? @"no memory (mmap)" : problem];
		return;
	}
	if (b == nil) {
		[t skip:@"a NoCopy buffer in managed storage (macOS's) refused: nil"];
		return;
	}
	[t note:@"storage mode %lu, didModifyRange: %s", (unsigned long)b.storageMode, [b respondsToSelector:modified] ?
	    "answered" : "not answered"];
	if (![b respondsToSelector:modified]) {
		[t skip:@"the managed buffer has no didModifyRange:"];
		return;
	}
	want = malloc(bytes);
	for (int round_no = 0; round_no < 2; round_no++) {
		if (round_no == 1) {
			/* (the change across the first page boundary, and only that range said to be modified) */
			for (NSUInteger i = from; i < to; i++) {
				p[i] = nc_word(i, 8);
			}
			((void (*)(id, SEL, NSRange))objc_msgSend)(b, modified, NSMakeRange(from * 4, (to - from) * 4));
		}
		memcpy(want, p, bytes);
		memset(o.contents, 0xff, bytes);
		buffer = [g_queue commandBuffer];
		nc_dispatch(buffer, copy, b, 0, o, n);
		if (!finish(buffer, &problem)) {
			[t fail:@"%@", problem];
			free(want);
			return;
		}
		if ((found = nc_compare(round_no == 0 ? @"what the GPU read" : [NSString stringWithFormat:@"what the GPU read "
		    "after didModifyRange of bytes %lu..%lu", (unsigned long)from * 4, (unsigned long)to * 4], o.contents, want,
		    n)) != nil) {
			[wrong addObject:found];
		}
	}
	free(want);
	nc_verdict(t, wrong, [NSString stringWithFormat:@"%lu bytes in managed storage read by the GPU, then again after "
	    "the CPU changed bytes %lu..%lu and said so with didModifyRange", (unsigned long)bytes, (unsigned long)from * 4,
	    (unsigned long)to * 4]);
}

/* a buffer reached only through an argument buffer, made resident with useResource: read and written there */
static void
nc_argbuffer(PixCase *t)
{
	enum { N = 1024 };
	NSUInteger page = nc_page(), bytes = MAX(page, (NSUInteger)4 * N * 4), words = bytes / 4;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	NSString *problem = nil, *found;
	id<MTLFunction> f = [g_lib newFunctionWithName:@"pk_nc_arg"];
	id<MTLComputePipelineState> k = nc_pipeline(@"pk_nc_arg", &problem);
	id<MTLArgumentEncoder> args = [f newArgumentEncoderWithBufferIndex:0];
	uint32_t *p = nc_memory(bytes, 4), *want, n = N;
	id<MTLBuffer> b = p == NULL ? nil : nc_buffer(p, bytes, MTLResourceStorageModeShared);
	id<MTLBuffer> o = [g_dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared], ab;

	if (b == nil || k == nil || args == nil) {
		[t fail:@"%@", p == NULL ? @"no memory (mmap)" : b == nil ? [NSString stringWithFormat:@"NoCopy gave nil for "
		    "%lu bytes (it gave a page)", (unsigned long)bytes] : k == nil ? problem : @"pk_nc_arg's buffer 0 gave no "
		    "argument encoder"];
		return;
	}
	[t note:@"argument buffers tier %ld, the encoder's %lu bytes", [g_dev respondsToSelector:@selector(
	    argumentBuffersSupport)] ? (long)g_dev.argumentBuffersSupport + 1 : 0L, (unsigned long)args.encodedLength];
	ab = [g_dev newBufferWithLength:MAX(args.encodedLength, (NSUInteger)16) options:MTLResourceStorageModeShared];
	[args setArgumentBuffer:ab offset:0];
	[args setBuffer:b offset:0 atIndex:0];
	memset(o.contents, 0xff, o.length);
	id<MTLCommandBuffer> buffer = [g_queue commandBuffer];
	id<MTLComputeCommandEncoder> e = [buffer computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:ab offset:0 atIndex:0];
	[e setBuffer:o offset:0 atIndex:1];
	[e setBytes:&n length:sizeof(n) atIndex:2];
	[e useResource:b usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[e dispatchThreadgroups:MTLSizeMake(N / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	want = malloc(bytes);
	for (NSUInteger i = 0; i < N; i++) {
		want[i] = nc_word(i, 4) + 7u;
	}
	if ((found = nc_compare(@"what the kernel read through the argument buffer", o.contents, want, N)) != nil) {
		[wrong addObject:found];
	}
	/* words N..2N written by the kernel, the rest as they were */
	for (NSUInteger i = 0; i < words; i++) {
		want[i] = i >= N && i < 2 * N ? (uint32_t)(i - N) * 5u + 3u : nc_word(i, 4);
	}
	if ((found = nc_compare(@"the memory as the CPU sees it after the kernel's writes", p, want, words)) != nil) {
		[wrong addObject:found];
	}
	free(want);
	nc_verdict(t, wrong, @"a NoCopy buffer reached only through an argument buffer (useResource, read and write): "
	    "read, and written where the CPU sees it");
}

/* the deallocator's calls, and whether the GPU's writes were in the memory by the first (static: it may come late) */
static volatile int g_nc_calls, g_nc_right;

static void
nc_deallocator(PixCase *t)
{
	NSUInteger page = nc_page(), bytes = 4 * page, n = bytes / 4;
	NSString *problem = nil;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	id<MTLComputePipelineState> k = nc_pipeline(@"pk_nc_rw", &problem);
	id<MTLBuffer> o = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	uint32_t *p = nc_memory(bytes, 5);
	int early = 0, calls;
	long status_then = 0, status_done = 0;
	CFAbsoluteTime released = 0, called = 0;

	if (p == NULL || k == nil) {
		[t fail:@"%@", p == NULL ? @"no memory (mmap)" : problem];
		if (p != NULL) {
			munmap(p, bytes);
		}
		return;
	}
	__atomic_store_n(&g_nc_calls, 0, __ATOMIC_SEQ_CST);
	__atomic_store_n(&g_nc_right, 0, __ATOMIC_SEQ_CST);
	@autoreleasepool {
		/* (the deallocator looks at the memory before it unmaps it: pk_nc_rw's writes must be there) */
		id<MTLBuffer> b = [g_dev newBufferWithBytesNoCopy:p length:bytes options:MTLResourceStorageModeShared
		    deallocator:^(void *at, NSUInteger length) {
			const uint32_t *w = at;
			int right = 1;

			for (NSUInteger i = 0; i < length / 4 && right; i++) {
				right = w[i] == nc_word(i, 5) * 3u + (uint32_t)i;
			}
			if (__atomic_add_fetch(&g_nc_calls, 1, __ATOMIC_SEQ_CST) == 1) {
				__atomic_store_n(&g_nc_right, right, __ATOMIC_SEQ_CST);
			}
			munmap(at, length);
		}];
		id<MTLCommandBuffer> buffer;

		if (b == nil) {
			munmap(p, bytes);
			[t fail:@"NoCopy gave nil for %lu bytes (it gave a page)", (unsigned long)bytes];
			return;
		}
		buffer = [g_queue commandBuffer];
		nc_dispatch(buffer, k, b, 0, o, n);
		[buffer commit];
		b = nil;                                /* (the command buffer holds it now) */
		released = CFAbsoluteTimeGetCurrent();
		early = __atomic_load_n(&g_nc_calls, __ATOMIC_SEQ_CST);
		status_then = (long)buffer.status;
		[buffer waitUntilCompleted];
		status_done = (long)buffer.status;
		buffer = nil;
	}
	while ((calls = __atomic_load_n(&g_nc_calls, __ATOMIC_SEQ_CST)) == 0 && CFAbsoluteTimeGetCurrent() - released < 3) {
		usleep(10000);
	}
	called = CFAbsoluteTimeGetCurrent();
	[t note:@"the deallocator: %d call(s) when the last reference was let go (the command buffer's status %ld then), %d "
	    "%.0f ms later; the GPU's writes in the memory at its first call: %s", early, status_then, calls,
	    (called - released) * 1000, calls == 0 ? "-" : __atomic_load_n(&g_nc_right, __ATOMIC_SEQ_CST) ? "yes" : "NO"];
	if (status_done != MTLCommandBufferStatusCompleted) {
		[wrong addObject:[NSString stringWithFormat:@"the command buffer ended with status %ld", status_done]];
	}
	if (calls == 0) {
		[wrong addObject:@"the deallocator was not called within 3 s of the last release"];
	} else {
		if (calls > 1) {
			[wrong addObject:[NSString stringWithFormat:@"the deallocator was called %d times", calls]];
		}
		if (!__atomic_load_n(&g_nc_right, __ATOMIC_SEQ_CST)) {
			[wrong addObject:@"the deallocator ran before the GPU's writes were in the memory"];
		}
		if (early != 0 && status_then < MTLCommandBufferStatusCompleted) {
			[wrong addObject:[NSString stringWithFormat:@"the deallocator ran while the command buffer was still "
			    "running (status %ld)", status_then]];
		}
	}
	nc_verdict(t, wrong, [NSString stringWithFormat:@"the deallocator called once, %.0f ms after the last release, the "
	    "GPU's writes in the memory by then", (called - released) * 1000]);
}

/* memory 64 bytes past a page boundary: Metal's rule is page-aligned memory, so nil is the right answer */
static void
nc_misaligned(PixCase *t)
{
	NSUInteger page = nc_page();
	uint32_t *p = nc_memory(2 * page, 6);
	BOOL kept = NO;

	if (p == NULL) {
		[t fail:@"no memory (mmap)"];
		return;
	}
	@autoreleasepool {
		id<MTLBuffer> off = [g_dev newBufferWithBytesNoCopy:(char *)p + 64 length:page
		    options:MTLResourceStorageModeShared deallocator:nil];
		id<MTLBuffer> shorter = [g_dev newBufferWithBytesNoCopy:p length:page - 64 options:MTLResourceStorageModeShared
		    deallocator:nil];

		[t note:@"memory 64 bytes past a page boundary: %@; page-aligned, %lu bytes (64 short of a page, which Metal "
		    "asks for too): %@", off == nil ? @"nil" : @"a buffer", (unsigned long)page - 64, shorter == nil ? @"nil" :
		    @"a buffer"];
		/* (a buffer the device should not have made keeps its memory for good: it may still be looked at) */
		kept = off != nil || shorter != nil;
		if (off != nil) {
			[t fail:@"a buffer for memory 64 bytes past a page boundary (Metal asks for page-aligned memory: nil)"];
		} else {
			[t pass:@"memory 64 bytes past a page boundary refused (nil)"];
		}
	}
	if (!kept) {
		munmap(p, 2 * page);
	}
}

static void
case_nocopy(PixCase *t, int which, int op)
{
	(void)op;
	if (!lib_ready(t)) {
		return;
	}
	if (!nc_served()) {
		[t skip:@"NoCopy not served (nil)"];
		return;
	}
	switch (which) {
	case NC_RW:
		nc_rw(t);
		break;
	case NC_TEXTURE:
		nc_texture(t);
		break;
	case NC_MANAGED:
		nc_managed(t);
		break;
	case NC_ARGBUFFER:
		nc_argbuffer(t);
		break;
	case NC_DEALLOCATOR:
		nc_deallocator(t);
		break;
	case NC_MISALIGNED:
		nc_misaligned(t);
		break;
	}
}

#pragma mark the list

static void
cases_build(void)
{
	NSArray<CISpec *> *specs = ci_specs();

	case_add(SUITE_SETUP, case_device, 0, 0, "pix.device");
	case_add(SUITE_SETUP, case_library, 0, 0, "pix.library");
	case_add(SUITE_SETUP, case_ci_context, 0, 0, "pix.ci.context");
	case_add(SUITE_SETUP, case_ci_gl, 0, 0, "pix.ci.gl");
	for (NSUInteger i = 0; i < specs.count; i++) {
		case_add(SUITE_CI, case_ci, (int)i, 0, "pix.ci.%s", specs[i].key.UTF8String);
	}
	for (int i = 0; i < FORMAT_COUNT; i++) {
		for (int op = 0; op < OP_COUNT; op++) {
			if (fmt_integer(&g_formats[i]) && (op == OP_BLEND || op == OP_LINEAR || op == OP_MIP)) {
				continue;
			}
			case_add(SUITE_FMT, case_fmt, i, op, "pix.fmt.%s.%s", g_formats[i].name, op_names[op]);
		}
	}
	case_add(SUITE_FMT, case_compressed, 0, 0, "pix.fmt.etc2_rgb8.blocks");
	case_add(SUITE_FMT, case_compressed, 1, 0, "pix.fmt.astc_4x4_ldr.void");
	for (int i = 0; i < MPS_COUNT; i++) {
		case_add(SUITE_MPS, case_mps, i, 0, "pix.mps.%s", mps_names[i]);
	}
	case_add(SUITE_DRAW, case_draw, DRAW_TRIANGLES, 0, "pix.draw.triangles");
	case_add(SUITE_DRAW, case_draw, DRAW_MSAA, 0, "pix.draw.msaa4x");
	case_add(SUITE_DRAW, case_draw, DRAW_DEPTH, 0, "pix.draw.depth");
	case_add(SUITE_DRAW, case_draw, DRAW_STENCIL, 0, "pix.draw.stencil");
	for (int i = 0; i < BLEND_COUNT; i++) {
		case_add(SUITE_DRAW, case_draw, DRAW_BLEND, i, "pix.draw.blend.%s", g_blends[i].name);
	}
	case_add(SUITE_DRAW, case_draw, DRAW_UBO, UBO_CONST, "pix.draw.ubo_offsets");
	case_add(SUITE_DRAW, case_draw, DRAW_UBO, UBO_DYN, "pix.draw.ubo_offsets.dynamic");
	case_add(SUITE_DRAW, case_draw, DRAW_UBO, UBO_VERTEX, "pix.draw.ubo_offsets.vertex");
	case_add(SUITE_DRAW, case_draw, DRAW_UBO, UBO_REWRITE, "pix.draw.ubo_offsets.rewrite");
	case_add(SUITE_NOCOPY, case_nocopy, NC_RW, 0, "pix.nocopy.rw");
	case_add(SUITE_NOCOPY, case_nocopy, NC_TEXTURE, 0, "pix.nocopy.texture");
	case_add(SUITE_NOCOPY, case_nocopy, NC_MANAGED, 0, "pix.nocopy.managed");
	case_add(SUITE_NOCOPY, case_nocopy, NC_ARGBUFFER, 0, "pix.nocopy.argbuffer");
	case_add(SUITE_NOCOPY, case_nocopy, NC_DEALLOCATOR, 0, "pix.nocopy.deallocator");
	case_add(SUITE_NOCOPY, case_nocopy, NC_MISALIGNED, 0, "pix.nocopy.misaligned");
}

#pragma mark a crash or a hang: written down on the way out

static volatile sig_atomic_t g_running = -1;   /* the case running now, by index; -1: none */
static volatile double g_case_began;           /* when it started (CFAbsoluteTime) */

/* (called by the process's handler, main.m's, which then lets the signal take the application down) */
static void
crashed(int signal_number)
{
	static const char *const names[NSIG] = { [SIGSEGV] = "SIGSEGV", [SIGBUS] = "SIGBUS", [SIGILL] = "SIGILL",
	    [SIGABRT] = "SIGABRT", [SIGTRAP] = "SIGTRAP", [SIGFPE] = "SIGFPE" };
	const char *name = signal_number > 0 && signal_number < NSIG && names[signal_number] != NULL ? names[signal_number] :
	    "a signal";
	int running = g_running;

	if (running >= 0 && running < (int)g_case_count) {
		const char *ident = g_cases[running].ident;
		char line[256];
		int n;

		n = snprintf(line, sizeof(line), "crashed\t%s\t%s\n", ident, name);
		if (g_log >= 0 && n > 0) {
			(void)write(g_log, line, (size_t)n);
			if (check_crash_where[0] != '\0') {
				char where[1200];
				int k = snprintf(where, sizeof(where), "note\t%s\twhere: %s", ident, check_crash_where);

				if (k > 0) {
					(void)write(g_log, where, (size_t)(k < (int)sizeof(where) ? k : (int)sizeof(where) - 1));
				}
			}
			(void)fsync(g_log);
		}
		n = snprintf(line, sizeof(line), "pixelcheck: %s CRASHED %s (the next launch marks it and goes on)\n", ident,
		    name);
		if (g_console >= 0 && n > 0) {
			(void)write(g_console, line, (size_t)n);
		}
	}
}

static void
uncaught(NSException *exception)
{
	int running = g_running;

	if (running >= 0 && running < (int)g_case_count) {
		record("crashed", g_cases[running].ident, [NSString stringWithFormat:@"%@: %@ (%@)", exception.name,
		    exception.reason, check_backtrace(exception)]);
		say(@"%s CRASHED %@: %@ (the next launch marks it and goes on)", g_cases[running].ident, exception.name,
		    exception.reason);
	}
}

/* every 5 s: a case running for more than HANG_SECONDS is written down and the application ends itself -- the next
   launch marks the case as one that took it down, and a run goes on past it */
static void
watchdog_start(void)
{
	static dispatch_source_t timer;

	if (timer != nil) {
		return;
	}
	timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
	dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, NSEC_PER_SEC);
	dispatch_source_set_event_handler(timer, ^{
		int running = g_running;

		if (running >= 0 && running < (int)g_case_count && CFAbsoluteTimeGetCurrent() - g_case_began > HANG_SECONDS) {
			record("note", g_cases[running].ident, [NSString stringWithFormat:@"no end after %d s: the application "
			    "ends itself, the next launch marks this case", HANG_SECONDS]);
			say(@"%s HUNG (no end after %d s): the application ends itself", g_cases[running].ident, HANG_SECONDS);
			abort();
		}
	});
	dispatch_resume(timer);
}

#pragma mark the screen

@interface PixelsController : UITableViewController
@end

@implementation PixelsController {
	NSArray<PixCase *> *_cases;                     /* g_cases' order */
	NSArray<NSArray<PixCase *> *> *_sections;       /* the same, by suite */
	NSMutableSet<NSString *> *_marked;
	NSString *_summary;
	BOOL _ran, _runWhenShown, _busy;
	CGFloat _laidOut;
	dispatch_queue_t _work;
}

- (instancetype)init
{
	if ((self = [super initWithStyle:UITableViewStyleInsetGrouped]) != nil) {
		self.navigationItem.title = @"Pixel Check";
		self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Run"
		    style:UIBarButtonItemStylePlain target:self action:@selector(runButton)];
		_marked = [NSMutableSet set];
		_summary = [NSString stringWithFormat:@"Run: %zu cases, in order (a minute or two)", g_case_count];
		_work = dispatch_queue_create("pixelcheck", DISPATCH_QUEUE_SERIAL);
		[self makeCases];
	}
	return self;
}

- (void)makeCases
{
	NSMutableArray<PixCase *> *cases = [NSMutableArray array];
	NSMutableArray<NSMutableArray<PixCase *> *> *sections = [NSMutableArray array];

	for (int s = 0; s < SUITE_COUNT; s++) {
		[sections addObject:[NSMutableArray array]];
	}
	for (size_t i = 0; i < g_case_count; i++) {
		PixCase *t = [[PixCase alloc] initWithIdent:g_cases[i].ident suite:g_cases[i].suite];

		t.row = (NSInteger)sections[(NSUInteger)t.suite].count;
		[sections[(NSUInteger)t.suite] addObject:t];
		[cases addObject:t];
	}
	_cases = cases;
	_sections = sections;
}

- (void)viewDidLoad
{
	UILabel *what = [UILabel new];

	[super viewDidLoad];
	what.numberOfLines = 0;
	what.font = [UIFont systemFontOfSize:12];
	what.textColor = UIColor.secondaryLabelColor;
	what.text = @"What Metal draws, and Core Image draws through Metal, against references: Core Image's software "
	    "renderer, or a filter's arithmetic done here, or Core Image on OpenGL ES (\"vs GL\"); arithmetic per pixel "
	    "format, vImage, a rasteriser. Each case: PSNR, the largest error, NaNs. A failure leaves "
	    "<case>-actual/-reference/-diff.png in Documents.";
	self.tableView.tableHeaderView = what;
}

- (void)viewDidLayoutSubviews
{
	UIView *header = self.tableView.tableHeaderView;
	CGFloat width = self.tableView.bounds.size.width;
	CGSize fits;

	[super viewDidLayoutSubviews];
	if (width <= 0 || _laidOut == width) {
		return;
	}
	_laidOut = width;
	fits = [header sizeThatFits:CGSizeMake(width - 40, CGFLOAT_MAX)];
	header.frame = CGRectMake(20, 0, width - 40, fits.height + 12);
	self.tableView.tableHeaderView = header;
}

- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	if (_runWhenShown) {
		_runWhenShown = NO;
		[self runButton];
	}
}

- (void)runWhenShown
{
	if (self.viewIfLoaded.window != nil) {
		[self runButton];
	} else {
		_runWhenShown = YES;
	}
}

/* Run: the first in a launch keeps the marks of earlier launches; Run again forgets them */
- (void)runButton
{
	if (_busy) {
		say(@"a run is going on: not started again");
		return;
	}
	if (_ran) {
		record("again", "-", @"the marks forgotten");
		[_marked removeAllObjects];
	} else {
		_ran = YES;
		self.navigationItem.rightBarButtonItem.title = @"Run again";
	}
	[self run];
}

/* What the log says of earlier launches: the cases marked since the last Run again, and the one that took the last
 * launch down (it was "running" and has no result), which is marked now. */
- (NSString *)readMarks
{
	NSString *text = [NSString stringWithContentsOfFile:docs_path(@"pixelcheck.log") encoding:NSUTF8StringEncoding
	    error:nil] ?: @"";
	NSString *running = nil;

	for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
		NSArray<NSString *> *f = [line componentsSeparatedByString:@"\t"];

		if (f.count < 2) {
			continue;
		}
		if ([f[0] isEqualToString:@"again"]) {
			[_marked removeAllObjects];
		} else if ([f[0] isEqualToString:@"mark"]) {
			[_marked addObject:f[1]];
		} else if ([f[0] isEqualToString:@"running"]) {
			running = f[1];
		} else if ([f[0] isEqualToString:@"result"] || [f[0] isEqualToString:@"run"]) {
			running = nil;
		}
	}
	if (running != nil && ![_marked containsObject:running]) {
		[_marked addObject:running];
		record("mark", running.UTF8String, @"it took the last launch down");
		return running;
	}
	return nil;
}

- (void)run
{
	NSString *crashedLast = [self readMarks];
	NSSet<NSString *> *marked = [_marked copy];
	NSArray<PixCase *> *cases;

	_busy = YES;
	self.navigationItem.rightBarButtonItem.enabled = NO;
	[self makeCases];
	cases = _cases;
	_summary = @"running...";
	[self.tableView reloadData];
	dispatch_async(_work, ^{
		[self runCases:cases marked:marked crashedLast:crashedLast];
	});
}

/* (the run's thread) */
- (void)runCases:(NSArray<PixCase *> *)cases marked:(NSSet<NSString *> *)marked crashedLast:(NSString *)crashedLast
{
	CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
	int counts[ST_COUNT] = { 0 };
	NSString *summary;

	shared_reset();
	png_forget();
	record("run", "-", [NSString stringWithFormat:@"%@ %@", UIDevice.currentDevice.systemVersion,
	    sysctl_string("kern.osversion")]);
	say(@"run: %zu cases%@", g_case_count, crashedLast != nil ? [NSString stringWithFormat:@" (%@ took the last launch "
	    "down: marked, skipped until Run again)", crashedLast] : @"");
	for (size_t i = 0; i < g_case_count; i++) {
		PixCase *t = cases[i];

		if ([marked containsObject:@(t.ident)]) {
			[t verdict:ST_CRASHED detail:@"took the application down at an earlier launch (Run again to try it)"];
		} else {
			record("running", t.ident, @"");
			g_case_began = CFAbsoluteTimeGetCurrent();
			g_running = (sig_atomic_t)i;
			[t verdict:ST_RUNNING detail:@""];
			[self show:t];
			@autoreleasepool {
				/* (an exception the case's calls throw is its FAIL, with where it came from) */
				@try {
					g_cases[i].run(t, g_cases[i].arg, g_cases[i].op);
				} @catch (NSException *exception) {
					[t fail:@"exception %@: %@ (%@)", exception.name, exception.reason, check_backtrace(exception)];
				}
			}
			g_running = -1;
			if (t.status == ST_RUNNING) {
				[t fail:@"the case gave no verdict"];
			}
		}
		counts[t.status]++;
		record("result", t.ident, [NSString stringWithFormat:@"%s\t%@%@", status_c[t.status], measure_text(t), t.detail]);
		say(@"%s %s %@%@", t.ident, status_c[t.status], measure_text(t), t.detail);
		[self show:t];
	}
	summary = [NSString stringWithFormat:@"done %d pass, %d fail, %d crashed, %d skipped (%zu cases, %.1f s)",
	    counts[ST_PASS], counts[ST_FAIL], counts[ST_CRASHED], counts[ST_SKIP], g_case_count,
	    CFAbsoluteTimeGetCurrent() - began];
	record("done", "-", summary);
	say(@"%@", summary);
	dispatch_async(dispatch_get_main_queue(), ^{
		self->_summary = summary;
		self->_busy = NO;
		self.navigationItem.rightBarButtonItem.enabled = YES;
		[self.tableView reloadData];
	});
}

- (void)show:(PixCase *)t
{
	dispatch_async(dispatch_get_main_queue(), ^{
		NSIndexPath *at = [NSIndexPath indexPathForRow:t.row inSection:t.suite];

		if (self.viewIfLoaded != nil && t.suite < self.tableView.numberOfSections &&
		    t.row < [self.tableView numberOfRowsInSection:t.suite]) {
			[self.tableView reloadRowsAtIndexPaths:@[ at ] withRowAnimation:UITableViewRowAnimationNone];
		}
	});
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	return SUITE_COUNT;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	return (NSInteger)_sections[(NSUInteger)section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	return suite_titles[section];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	return section == SUITE_COUNT - 1 ? _summary : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"case"] ?:
	    [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"case"];
	PixCase *t = _sections[(NSUInteger)indexPath.section][(NSUInteger)indexPath.row];
	NSMutableArray<NSString *> *lines = [NSMutableArray array];
	int status = t.status;
	NSString *detail = t.detail, *measure = measure_text(t);

	if (measure.length != 0 || detail.length != 0) {
		[lines addObject:[measure stringByAppendingString:detail ?: @""]];
	}
	[lines addObjectsFromArray:[t noteList]];
	cell.textLabel.text = [NSString stringWithFormat:@"%s  %s", status_c[status], t.ident];
	cell.textLabel.textColor = status_color(status);
	cell.textLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightSemibold];
	cell.detailTextLabel.text = [lines componentsJoinedByString:@"\n"];
	cell.detailTextLabel.numberOfLines = 0;
	cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
	cell.selectionStyle = UITableViewCellSelectionStyleNone;
	return cell;
}

@end

#pragma mark the tab

static PixelsController *g_controller;

UIViewController *
pixels_controller(void)
{
	if (g_controller == nil) {
		g_log = open(docs_path(@"pixelcheck.log").fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
		g_console = open("/dev/console", O_WRONLY | O_NOCTTY);
		g_srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		check_watch_crashes(crashed, uncaught);
		cases_build();
		watchdog_start();
		g_controller = [PixelsController new];
	}
	return g_controller;
}

void
pixels_run(void)
{
	[(PixelsController *)pixels_controller() runWhenShown];
}
