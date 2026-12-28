// System Check's Metal tab (what was Metal Check): what an iOS application finds of Metal, tested one at a time, each
// with PASS, FAIL or SKIP -- or CRASHED when it took the application down. Written for the iOS 16.5 port to the Redmi
// K40, where Metal is being built over the port's own GPU driver (an Adreno 650, reached through the kernel's
// HakiosGPU service); on an iPhone it is an ordinary application. The system, the GPU's kernel service and what it
// says, what Metal's discovery finds (the services it looks for, the device it gives), the private parts of Metal the
// port's driver stands on; then, where Metal has no device of its own, the port's driver registered by this
// application, and with it a queue, clears, a triangle and compute, off screen and on (the two squares at the top).
// Run (or systemcheck://metal/run) runs everything in order but metal.stress, which only Stress (or
// systemcheck://metal/stress) runs, and metal.compute.skinning.frame, which only systemcheck://metal/skinning runs (it
// may hang the GPU until the phone restarts). Each test is written down in Documents/metalcheck.log
// before it starts and when it ends, so that one that takes the application down is found at the next launch, marked,
// and skipped from then on (until Run again). Every result is also a line on /dev/console ("metalcheck: ...") and in
// NSLog.
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <SceneKit/SceneKit.h>
#import <SpriteKit/SpriteKit.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <os/proc.h>
#include <signal.h>
#include <simd/simd.h>
#include <sys/sysctl.h>
#include <unistd.h>
#import "check.h"

/* IOKit's calls, declared here: the iPhoneOS SDK has IOKit's library but not its headers */
#define IO_OBJECT_NULL  ((io_object_t)0)
typedef mach_port_t io_object_t;
typedef io_object_t io_service_t;
typedef io_object_t io_connect_t;
typedef io_object_t io_iterator_t;
typedef io_object_t io_registry_entry_t;
extern CFMutableDictionaryRef IOServiceMatching(const char *name);
extern io_service_t IOServiceGetMatchingService(mach_port_t main_port, CFDictionaryRef matching);
extern kern_return_t IOServiceGetMatchingServices(mach_port_t main_port, CFDictionaryRef matching, io_iterator_t *existing);
extern io_object_t IOIteratorNext(io_iterator_t iterator);
extern kern_return_t IOObjectRelease(io_object_t object);
extern kern_return_t IOServiceOpen(io_service_t service, task_port_t owning_task, uint32_t type, io_connect_t *connect);
extern kern_return_t IOServiceClose(io_connect_t connect);
extern kern_return_t IOConnectCallStructMethod(mach_port_t connection, uint32_t selector, const void *input,
    size_t input_size, void *output, size_t *output_size);
extern CFTypeRef IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator,
    uint32_t options);
extern kern_return_t IORegistryEntryGetName(io_registry_entry_t entry, char name[128]);
/* dyld's: where the shared cache is (iOS 13 and later) */
extern const void *_dyld_get_shared_cache_range(size_t *length);

#define LINE_BYTES      260     /* a console line, after "metalcheck: ", at most */

/* a test's status, in rising order of severity: a later verdict only counts if it is worse */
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

#pragma mark the record: Documents/metalcheck.log, /dev/console and NSLog

/*
 * The log is a line per event, KIND <tab> TEST <tab> TEXT, appended and flushed to the disk before anything else
 * happens: "run" (a run starts), "running" (a test starts), "note", "result", "crashed" (a signal or an uncaught
 * exception, written by the handler on its way out), "mark" (a test that took the application down: skipped until
 * Run again), "again" (Run again: the marks are forgotten), "done". What the last launch left "running" is what took
 * it down.
 */
static int g_log = -1, g_console = -1;

static NSString *
log_path(void)
{
	NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?:
	    NSTemporaryDirectory();

	[NSFileManager.defaultManager createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil
	    error:nil];
	return [documents stringByAppendingPathComponent:@"metalcheck.log"];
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

/* a line for whoever reads the console, "metalcheck: TEXT", cut into pieces of at most LINE_BYTES; and NSLog */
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
	NSLog(@"metalcheck: %@", text);
	if (g_console < 0) {
		return;
	}
	bytes = [text dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:YES];
	p = bytes.bytes;
	left = bytes.length;
	do {
		const char *head = first ? "metalcheck: " : "metalcheck: ... ";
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

#pragma mark a test

/* The one test being run: what it found (notes, each logged and said at once) and its verdict (the worst wins). */
@interface MetalTest : NSObject
@property (readonly, nonatomic) const char *ident;
@property (readonly, nonatomic) int status;
@property (readonly, nonatomic) NSString *detail;
@property (readonly, nonatomic) NSMutableArray<NSString *> *notes;
- (instancetype)initWithIdent:(const char *)ident;
- (void)note:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)pass:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)skip:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)fail:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)verdict:(int)status detail:(NSString *)detail;
@end

@implementation MetalTest

- (instancetype)initWithIdent:(const char *)ident
{
	if ((self = [super init]) != nil) {
		_ident = ident;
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
	[_notes addObject:text];
	record("note", _ident, text);
	say(@"%s + %@", _ident, text);
}

- (void)verdict:(int)status detail:(NSString *)detail
{
	if (status > _status || _status == ST_RUNNING) {
		_status = status;
		_detail = detail;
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

@end

#pragma mark what is looked at

/* a string property of an IOKit service, or nil */
static NSString *
service_string(io_service_t service, NSString *key)
{
	CFTypeRef value = IORegistryEntryCreateCFProperty(service, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
	NSString *text = nil;

	if (value != NULL) {
		if (CFGetTypeID(value) == CFStringGetTypeID()) {
			text = [(__bridge NSString *)value copy];
		}
		CFRelease(value);
	}
	return text;
}

/* the port's GPU service, opened (type 0, as its Mesa opens it), or IO_OBJECT_NULL; the caller closes it */
static io_connect_t
gpu_open(kern_return_t *result, BOOL *found)
{
	io_service_t service = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("HakiosGPU"));
	io_connect_t gpu = IO_OBJECT_NULL;

	*found = service != IO_OBJECT_NULL;
	*result = KERN_FAILURE;
	if (service != IO_OBJECT_NULL) {
		*result = IOServiceOpen(service, mach_task_self(), 0, &gpu);
		IOObjectRelease(service);
	}
	return *result == KERN_SUCCESS ? gpu : IO_OBJECT_NULL;
}

/*
 * One of Linux's msm GET_PARAM requests, which the port's GPU service answers as a call of its user client: a request's
 * number is the call's selector (DRM_COMMAND_BASE 0x40 + MSM_GET_PARAM 0x00), struct msm_param in and out.
 */
static BOOL
gpu_param(io_connect_t gpu, uint32_t which, uint64_t *value)
{
	struct {
		uint32_t pipe, param;
		uint64_t value;
		uint32_t len, pad;
	} request = { 1, which, 0, 0, 0 };              /* (pipe 1: MSM_PIPE_3D0) */
	size_t size = sizeof(request);

	if (IOConnectCallStructMethod(gpu, 0x40, &request, sizeof(request), &request, &size) != KERN_SUCCESS) {
		return NO;
	}
	*value = request.value;
	return YES;
}

/* Does the main program itself load this library (its load commands, not what others brought in)? (Its header is
   _mh_execute_header: dyld's image 0 is not always the program -- on the K40 port it was not.) */
extern const struct mach_header_64 _mh_execute_header;

static BOOL
main_links(const char *library)
{
	const struct mach_header_64 *header = &_mh_execute_header;
	const struct load_command *command = (const struct load_command *)(header + 1);

	for (uint32_t i = 0; i < header->ncmds; i++) {
		if (command->cmd == LC_LOAD_DYLIB || command->cmd == LC_LOAD_WEAK_DYLIB || command->cmd == LC_REEXPORT_DYLIB) {
			const struct dylib_command *dylib = (const struct dylib_command *)command;
			const char *name = (const char *)command + dylib->dylib.name.offset;

			if (strstr(name, library) != NULL) {
				return YES;
			}
		}
		command = (const struct load_command *)((const char *)command + command->cmdsize);
	}
	return NO;
}

static BOOL
process_has(const char *library)
{
	for (uint32_t i = 0; i < _dyld_image_count(); i++) {
		const char *name = _dyld_get_image_name(i);

		if (name != NULL && strstr(name, library) != NULL) {
			return YES;
		}
	}
	return NO;
}

/* The shared cache's slide, and whether this is the cache the K40 port runs (iOS 16.5, 20F66): the addresses below
 * are of that one. MTLCreateSystemDefaultDevice is at 0x181a34b3c in it, the cache starts at 0x180000000. */
#define MTL_CREATE_DEVICE_20F66 0x181a34b3cUL
#define MTL_ADD_DEVICE_20F66    0x181a1875cUL
#define CACHE_BASE              0x180000000UL

static BOOL
cache_is_20f66(uintptr_t *slide)
{
	size_t length = 0;
	const void *start = _dyld_get_shared_cache_range(&length);

	*slide = (uintptr_t)&MTLCreateSystemDefaultDevice - MTL_CREATE_DEVICE_20F66;
	return start != NULL && [sysctl_string("kern.osversion") isEqualToString:@"20F66"] &&
	    (uintptr_t)start - CACHE_BASE == *slide;
}

#pragma mark the tests

static void
test_system(MetalTest *t)
{
	uintptr_t slide = 0;

	[t note:@"iOS %@ (%@), %@ (%@)", UIDevice.currentDevice.systemVersion, sysctl_string("kern.osversion"),
	    sysctl_string("hw.machine"), sysctl_string("hw.model")];
	[t note:@"kernel: %@", [[sysctl_string("kern.version") componentsSeparatedByString:@";"] firstObject]];
	[t note:@"the shared cache: %@", cache_is_20f66(&slide) ? [NSString stringWithFormat:@"20F66's, slide %#lx",
	    slide] : @"not 20F66's (the K40 port's addresses below do not apply)"];
	[t pass:@"iOS %@ (%@) on %@", UIDevice.currentDevice.systemVersion, sysctl_string("kern.osversion"),
	    sysctl_string("hw.machine")];
}

/* On the port, an application gets the GPU's OpenGL ES only when its main program loads OpenGLES. This one does, for
   its GPU tab: what is tested here is Metal next to GL, as in a game that has both. */
static void
test_no_opengles(MetalTest *t)
{
	BOOL linked = main_links("/OpenGLES.framework/"), loaded = process_has("/OpenGLES.framework/");

	[t note:@"OpenGLES.framework in the process: %@", loaded ? (linked ? @"yes (the main program links it)" :
	    @"yes (brought in by another framework)") : @"no"];
	[t note:@"the port's GL library in the process: %@", process_has("libhakios.gl") ? @"YES" : @"no"];
	if (linked) {
		[t skip:@"the main program links OpenGL ES (the GPU tab needs it): Metal is tested next to the port's GL"];
	} else {
		[t pass:@"the main program does not link OpenGL ES: Metal is its only way to draw"];
	}
}

static void
test_gpu_service(MetalTest *t)
{
	kern_return_t result;
	BOOL found;
	io_connect_t gpu = gpu_open(&result, &found);

	if (!found) {
		[t skip:@"no HakiosGPU service: not the K40 port (or its GPU was not started)"];
		return;
	}
	if (gpu == IO_OBJECT_NULL) {
		[t fail:@"HakiosGPU is there but would not open (%#x)", result];
		return;
	}
	IOServiceClose(gpu);
	[t pass:@"HakiosGPU opened (and closed again)"];
}

static void
test_gpu_params(MetalTest *t)
{
	static const struct {
		uint32_t param;
		const char *name;
	} params[] = {
		{ 0x03, "CHIP_ID" }, { 0x02, "GMEM_SIZE" }, { 0x04, "MAX_FREQ" }, { 0x10, "HIGHEST_BANK_BIT" },
		{ 0x09, "FAULTS" }, { 0x05, "TIMESTAMP" },
	};
	kern_return_t result;
	BOOL found;
	io_connect_t gpu = gpu_open(&result, &found);
	uint64_t chip = 0, value;
	unsigned answered = 0;

	if (gpu == IO_OBJECT_NULL) {
		[t skip:@"no HakiosGPU to ask"];
		return;
	}
	for (size_t i = 0; i < sizeof(params) / sizeof(params[0]); i++) {
		if (gpu_param(gpu, params[i].param, &value)) {
			answered++;
			chip = params[i].param == 0x03 ? value : chip;
			[t note:@"%s = %#llx (%llu)", params[i].name, (unsigned long long)value, (unsigned long long)value];
		} else {
			[t note:@"%s: no answer", params[i].name];
		}
	}
	IOServiceClose(gpu);
	if ((uint32_t)chip == 0) {
		[t fail:@"no chip ID (%u of %zu parameters answered)", answered, sizeof(params) / sizeof(params[0])];
		return;
	}
	/* (CHIP_ID: core, major, minor, patch a byte each from the top, the speed bin above them) */
	[t pass:@"Adreno %u%u%u (chip %#llx, speed bin %llu), %u of %zu parameters answered", (unsigned)(chip >> 24) & 0xff,
	    (unsigned)(chip >> 16) & 0xff, (unsigned)(chip >> 8) & 0xff, (unsigned long long)(chip & 0xffffffff),
	    (unsigned long long)(chip >> 32), answered, sizeof(params) / sizeof(params[0])];
}

/* a number of the K40 port's kernel (kern.hakios.*): NO when the kernel has none of that name */
static BOOL
hakios_number(const char *name, uint32_t *value)
{
	size_t size = sizeof(*value);

	*value = 0;
	return sysctlbyname(name, value, &size, NULL, 0) == 0 && size == sizeof(*value);
}

/* kern.hakios.gpu_hangs as the run found it at its start (UINT32_MAX: no such number) */
static uint32_t g_hangs_at_run = UINT32_MAX;

/* (build 62) the FAILs of this run before the test now running (gpu.hangs waits for the kernel's word after one) */
static int g_fails_before;

/*
 * (build 62) kern.hakios.gpu_hangs once the kernel has had its say: a look every 250 ms until the number is past
 * `before`, or `wait` seconds are over; NO when the kernel has no such number. A command buffer fails ("the GPU did not
 * finish the work within two seconds") 2 s after it was given to the GPU, but the kernel calls the GPU hung only once
 * its watch (a look every 250 ms) has seen it standing still 2 s (gpu_hang_s) -- and a submission that comes meanwhile
 * moves the ring's read pointer and starts that count again. Build 61's metal.stress with metal_fd_sync_prog=0
 * (2026-12-24) read the number at once: 0, and gpu.hangs PASSed; the kernel's "THE GPU HAS HUNG" came ~4 s later.
 */
static BOOL
hakios_hangs_settled(uint32_t before, double wait, uint32_t *after)
{
	const CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();

	for (;;) {
		if (!hakios_number("kern.hakios.gpu_hangs", after)) {
			return NO;
		}
		if (*after > before || CFAbsoluteTimeGetCurrent() - began >= wait) {
			return YES;
		}
		usleep(250000);
	}
}

/*
 * gpu.supply (1.8 (50), 2026-12-23): which speeds the K40 port's kernel runs the GPU at, and the supply level each
 * speed asks the power controller for (kern.hakios.gpu_supply: 1 the phone's own table, 0 the old one, 2 another
 * phone's) -- said, not judged. The old table runs each speed a level of supply below the one the phone's own table
 * (its device tree's gpu-opp-table_v2, boot-arg gpu_opp=1) gives it -- 670 MHz at NOM, not NOM_L1 -- but Yamanote
 * Rush's GPU hang came on both (12-23), so neither FAILs here; gpu.hangs (last of the run) counts the hangs.
 */
static void
test_gpu_supply(MetalTest *t)
{
	uint32_t supply, hangs, dropped;
	NSMutableArray<NSString *> *counts = [NSMutableArray array];

	if (!hakios_number("kern.hakios.gpu_supply", &supply)) {
		[t skip:@"the kernel says nothing of the GPU's speeds and supply levels (kern.hakios.gpu_supply: the K40 "
		    "port's kernel, 12-23 on)"];
		return;
	}
	if (hakios_number("kern.hakios.gpu_hangs", &hangs)) {
		[counts addObject:[NSString stringWithFormat:@"GPU hangs since the phone started: %u (kern.hakios.gpu_hangs; "
		    "gpu.hangs, last, judges them)", hangs]];
	}
	/* (build 59) and the submissions the kernel dropped, where it counts them */
	if (hakios_number("kern.hakios.gpu_dropped", &dropped)) {
		[counts addObject:[NSString stringWithFormat:@"GPU submissions the kernel never gave to the GPU: %u "
		    "(kern.hakios.gpu_dropped; gpu.dropped, last, judges them)", dropped]];
	}
	if (counts.count != 0) {
		[t note:@"%@", [counts componentsJoinedByString:@"; "]];
	}
	switch (supply) {
	case 1:
		[t pass:@"the GPU runs at the phone's own speeds and supply levels (its device tree's gpu-opp-table_v2: 305, "
		    "400, 441.6, 490, 525, 587 and 670 MHz at LOW_SVS to NOM_L1)"];
		break;
	case 0:
		[t pass:@"the GPU runs at the old table's speeds and supply levels (370, 470, 570 and 670 MHz at MIN_SVS to "
		    "NOM; boot-arg gpu_opp=1 takes the phone's own, which gives each speed a level more)"];
		break;
	case 2:
		[t skip:@"another phone's table (not the K40's: its supply levels are not judged here)"];
		break;
	default:
		[t fail:@"kern.hakios.gpu_supply = %u: no table this build knows", supply];
		break;
	}
}

/*
 * gpu.hangs (1.8 (50), 2026-12-23; the last of the run, with gpu.dropped after it since build 59): the GPU hangs since
 * the phone started, as the K40 port's kernel counts them (kern.hakios.gpu_hangs: each time its watch found the GPU
 * stuck, reset it and brought it back, the work of the app whose work hung it thrown away and its later work
 * refused). Any FAILs it, with how many came during this run: a hang is a graphics operation that failed, even an
 * app's earlier (a game's frozen picture, then its end) -- what the cases above did not catch is still said here.
 */
static void
test_gpu_hangs(MetalTest *t)
{
	uint32_t hangs, supply;
	unsigned during;

	if (!hakios_number("kern.hakios.gpu_hangs", &hangs)) {
		[t skip:@"the kernel does not count GPU hangs (kern.hakios.gpu_hangs: the K40 port's kernel, 12-23 on)"];
		return;
	}
	/* (build 62) after a FAIL in this run with no hang counted yet, the kernel's word first (up to 10 s) */
	if (g_fails_before != 0 && hangs == g_hangs_at_run) {
		const uint32_t before = hangs;

		if (hakios_hangs_settled(before, 10, &hangs) && hangs > before) {
			[t note:@"the kernel counted the hang after this run's %d FAIL%s had come (waited for its word)",
			    g_fails_before, g_fails_before == 1 ? "" : "s"];
		}
	}
	during = g_hangs_at_run != UINT32_MAX && hangs >= g_hangs_at_run ? hangs - g_hangs_at_run : 0;
	if (hangs == 0) {
		[t pass:@"the GPU has not hung since the phone started (kern.hakios.gpu_hangs 0)"];
		return;
	}
	[t fail:@"the GPU hung %u time%s since the phone started, %u of them during this run (kern.hakios.gpu_hangs): each "
	    "time the kernel reset it and threw away the work of the app that hung it (the phone's own supply table: %@)",
	    hangs, hangs == 1 ? "" : "s", during, !hakios_number("kern.hakios.gpu_supply", &supply) ? @"not said" :
	    supply == 1 ? @"yes" : supply == 0 ? @"no, the old one" : @"another phone's"];
}

/*
 * gpu.dropped (1.8 (59), 2026-12-23; last of the run, right after gpu.hangs): the GPU submissions the K40 port's kernel
 * never gave to the GPU since the phone started (kern.hakios.gpu_dropped: its clients' submissions it dropped instead
 * of handing them on -- their work was never drawn). Any FAILs it: a dropped submission is a picture, or a computation,
 * that did not happen, even an app's earlier -- what the cases above did not catch is still said here. SKIP where the
 * kernel has no such count.
 */
static void
test_gpu_dropped(MetalTest *t)
{
	uint32_t dropped;

	if (!hakios_number("kern.hakios.gpu_dropped", &dropped)) {
		[t skip:@"the kernel does not count dropped GPU submissions (kern.hakios.gpu_dropped: the K40 port's kernel, "
		    "2026-12-23 on)"];
		return;
	}
	if (dropped == 0) {
		[t pass:@"the kernel gave every GPU submission to the GPU since the phone started (kern.hakios.gpu_dropped 0)"];
		return;
	}
	[t fail:@"%u GPU submission%s the kernel never gave to the GPU since the phone started: %s work was not drawn "
	    "(kern.hakios.gpu_dropped)", dropped, dropped == 1 ? "" : "s", dropped == 1 ? "its" : "their"];
}

/*
 * Metal's discovery, as MTLCreateSystemDefaultDevice() goes through it: the services of class "IOAcceleratorES", of
 * each its "MetalPluginName" (a bundle in /System/Library/Extensions) and "MetalPluginClassName". No service, or none
 * with a plug-in's name, and Metal finds no device -- silently.
 */
static void
test_metal_services(MetalTest *t)
{
	io_iterator_t it = IO_OBJECT_NULL;
	io_service_t service;
	unsigned services = 0, plugins = 0;

	if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("IOAcceleratorES"), &it) != KERN_SUCCESS) {
		[t fail:@"IOKit would not list IOAcceleratorES services"];
		return;
	}
	while ((service = IOIteratorNext(it)) != IO_OBJECT_NULL) {
		char name[128] = "";
		NSString *plugin = service_string(service, @"MetalPluginName");
		NSString *cls = service_string(service, @"MetalPluginClassName");

		IORegistryEntryGetName(service, name);
		[t note:@"IOAcceleratorES \"%s\": MetalPluginName %@, MetalPluginClassName %@", name, plugin ?: @"(none)",
		    cls ?: @"(none)"];
		services++;
		plugins += plugin != nil;
		IOObjectRelease(service);
	}
	IOObjectRelease(it);
	if (services == 0) {
		[t fail:@"no IOAcceleratorES service: Metal's discovery has nothing to look at"];
	} else if (plugins == 0) {
		[t fail:@"%u IOAcceleratorES service(s), none naming a Metal plug-in: discovery finds no driver", services];
	} else {
		[t pass:@"%u IOAcceleratorES service(s), %u naming a Metal plug-in", services, plugins];
	}
}

/*
 * What a Metal driver over Metal's own private classes stands on (the one the K40 port is to borrow was written for
 * this iOS, 20F66): the base classes and the designated initialisers Apple's own drivers send to super, the ivars it
 * finds by name (the queue's command-buffer semaphore, which it hands back), the protocols it declares.
 */
static void
test_metal_private(MetalTest *t)
{
	static const struct {
		const char *cls, *sel;
	} parts[] = {
		{ "_MTLDevice", "initWithAcceleratorPort:" },
		{ "_MTLObjectWithLabel", "init" },
		{ "_MTLResource", NULL },
		{ "_MTLCommandQueue", "initWithDevice:descriptor:" },
		{ "_MTLCommandBuffer", "initWithQueue:retainedReferences:synchronousDebugMode:" },
		{ "_MTLCommandEncoder", "initWithCommandBuffer:" },
		{ "_MTLComputePipelineState", "initWithDevice:pipelineStateDescriptor:" },
		{ "_MTLRenderPipelineState", "initWithDevice:pipelineStateDescriptor:" },
		{ "_MTLDepthStencilState", "initWithDevice:depthStencilDescriptor:" },
		{ "_MTLSamplerState", "initWithDevice:samplerDescriptor:" },
		{ "_MTLFunction", "bitcodeData" },
		{ "CAMetalLayer", "nextDrawable" },
	};
	static const struct {
		const char *cls, *ivar;
	} ivars[] = {
		{ "_MTLCommandQueue", "_commandBufferSemaphore" },
		{ "_MTLCommandQueue", "_completionQueue" },
		{ "_MTLCommandBuffer", "_needsCommandBufferSemaphoreSignal" },
	};
	static const char *const protocols[] = { "MTLDevice", "MTLDeviceSPI" };
	NSMutableArray<NSString *> *missing = [NSMutableArray array];

	for (size_t i = 0; i < sizeof(parts) / sizeof(parts[0]); i++) {
		Class cls = objc_getClass(parts[i].cls);

		if (cls == Nil) {
			[missing addObject:@(parts[i].cls)];
		} else if (parts[i].sel != NULL && class_getInstanceMethod(cls, sel_registerName(parts[i].sel)) == NULL) {
			[missing addObject:[NSString stringWithFormat:@"-[%s %s]", parts[i].cls, parts[i].sel]];
		}
	}
	for (size_t i = 0; i < sizeof(ivars) / sizeof(ivars[0]); i++) {
		Class cls = objc_getClass(ivars[i].cls);
		Ivar ivar = cls != Nil ? class_getInstanceVariable(cls, ivars[i].ivar) : NULL;

		if (ivar == NULL) {
			[missing addObject:[NSString stringWithFormat:@"%s.%s", ivars[i].cls, ivars[i].ivar]];
		} else {
			[t note:@"%s.%s at +%#tx, %s", ivars[i].cls, ivars[i].ivar, ivar_getOffset(ivar),
			    ivar_getTypeEncoding(ivar) ?: "?"];
		}
	}
	for (size_t i = 0; i < sizeof(protocols) / sizeof(protocols[0]); i++) {
		if (objc_getProtocol(protocols[i]) == NULL) {
			[missing addObject:[NSString stringWithFormat:@"protocol %s", protocols[i]]];
		}
	}
	if (missing.count != 0) {
		[t fail:@"not in this Metal: %@", [missing componentsJoinedByString:@", "]];
	} else {
		[t pass:@"%zu classes and initialisers, %zu ivars, %zu protocols: all there", sizeof(parts) / sizeof(parts[0]),
		    sizeof(ivars) / sizeof(ivars[0]), sizeof(protocols) / sizeof(protocols[0])];
	}
}

/*
 * MTLAddDevice -- the function Metal registers a driver's device with. Its first instructions in 20F66 are compared
 * before it is called by its address (the same bytes at any slide: adrp's page distance does not change when the
 * whole cache moves); the K40 port's dyld finds it by name too, and then that is the one taken.
 */
static const unsigned char add_device_20f66[32] = {
	0xff, 0x03, 0x02, 0xd1, 0xf4, 0x4f, 0x06, 0xa9, 0xfd, 0x7b, 0x07, 0xa9, 0xfd, 0xc3, 0x01, 0x91,
	0xe8, 0xc3, 0x00, 0x91, 0xff, 0x23, 0x03, 0xa9, 0x88, 0x09, 0x00, 0x90, 0x00, 0xd9, 0x41, 0xfd,
};

/* the function, or NULL; how it was found in *how */
static void (*add_device_function(NSString **how))(id)
{
	void *named = dlsym(RTLD_DEFAULT, "MTLAddDevice");
	uintptr_t slide = 0;
	const unsigned char *at;

	if (named != NULL) {
		*how = @"by name";
		return (void (*)(id))named;
	}
	if (!cache_is_20f66(&slide)) {
		*how = @"not by name, and not 20F66's cache: its address is not known here";
		return NULL;
	}
	at = (const unsigned char *)(slide + MTL_ADD_DEVICE_20F66);
	if (memcmp(at, add_device_20f66, sizeof(add_device_20f66)) != 0) {
		*how = [NSString stringWithFormat:@"at %#lx the instructions are not MTLAddDevice's (%02x %02x %02x %02x ...)",
		    MTL_ADD_DEVICE_20F66, at[0], at[1], at[2], at[3]];
		return NULL;
	}
	*how = [NSString stringWithFormat:@"by its 20F66 address %#lx (%p here)", MTL_ADD_DEVICE_20F66, (const void *)at];
	return (void (*)(id))at;
}

static void
test_metal_adddevice(MetalTest *t)
{
	uintptr_t slide = 0;
	NSString *how = nil;
	void (*add)(id) = add_device_function(&how);

	if (cache_is_20f66(&slide)) {
		const unsigned char *at = (const unsigned char *)(slide + MTL_ADD_DEVICE_20F66);

		[t note:@"at its 20F66 address: %@", memcmp(at, add_device_20f66, sizeof(add_device_20f66)) == 0 ?
		    @"its first 8 instructions" : @"OTHER INSTRUCTIONS"];
	}
	if (add == NULL) {
		[t fail:@"MTLAddDevice not found: %@", how];
	} else {
		[t pass:@"MTLAddDevice found %@ (not called here)", how];
	}
}

static void
test_metal_device(MetalTest *t)
{
	id<MTLDevice> device = MTLCreateSystemDefaultDevice();

	if (device == nil) {
		[t fail:@"no Metal device (MTLCreateSystemDefaultDevice returned nil)"];
		return;
	}
	[t note:@"class %s, registry ID %llu, unified memory %d", class_getName(object_getClass(device)),
	    (unsigned long long)device.registryID, (int)device.hasUnifiedMemory];
	[t pass:@"\"%@\", Apple family 1/4/7 %d/%d/%d", device.name, (int)[device supportsFamily:MTLGPUFamilyApple1],
	    (int)[device supportsFamily:MTLGPUFamilyApple4], (int)[device supportsFamily:MTLGPUFamilyApple7]];
}

#pragma mark the device the application registers itself (0.2), and what it does

static id<MTLDevice> g_device;          /* Metal's device after metal.register: the system's, or this port's own */
static BOOL g_registered_here;          /* ... this application's own, registered at a run of this launch */
static UIView *g_stage;                 /* where an on-screen test puts its layer (above the list) */

#define METAL_DRIVER    "/redwood/lib/libhakios.metal.dylib"    /* the K40 port's driver (its METAL=1 images) */

/*
 * No device from Metal's own discovery: the port's driver registered by this application -- the library loaded, its
 * device class given Metal's IOAcceleratorES service (-initWithAcceleratorPort:, as discovery would), the object handed
 * to MTLAddDevice -- after which MTLCreateSystemDefaultDevice() answers it. Only when Metal had none: Metal aborts a
 * process that has two devices and asks for the default one.
 *
 * The registering itself, shared with the Pixels tab (check.h's check_metal_device): the device, or nil with *problem
 * and *absent (YES: no driver on this system -- a skip, not a failure). What it found on the way goes to note (may be
 * NULL).
 */
static id<MTLDevice>
metal_register_driver(void (^note)(NSString *), NSString **problem, BOOL *absent)
{
	io_service_t service;
	Class cls;
	id device;
	NSString *how = nil;
	void (*add)(id);

	*absent = NO;
	if (access(METAL_DRIVER, R_OK) != 0) {
		*absent = YES;
		*problem = [NSString stringWithFormat:@"no %s: not the K40 port, or an image of it built without METAL=1",
		    METAL_DRIVER];
		return nil;
	}
	if (dlopen(METAL_DRIVER, RTLD_NOW) == NULL) {
		*problem = [NSString stringWithFormat:@"%s would not load: %s", METAL_DRIVER, dlerror()];
		return nil;
	}
	if ((cls = objc_getClass("AliothMetalDevice")) == Nil) {
		*problem = @"the driver has no AliothMetalDevice class";
		return nil;
	}
	if (note != NULL) {
		note([NSString stringWithFormat:@"class AliothMetalDevice: a _MTLDevice %@",
		    [cls isSubclassOfClass:objc_getClass("_MTLDevice")] ? @"yes" : @"NO"]);
	}
	service = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOAcceleratorES"));
	if (service == IO_OBJECT_NULL) {
		*problem = @"no IOAcceleratorES service to hand the device class";
		return nil;
	}
	device = ((id (*)(id, SEL, io_service_t))objc_msgSend)([cls alloc], sel_registerName("initWithAcceleratorPort:"),
	    service);
	if (device == nil) {
		*problem = @"-initWithAcceleratorPort: gave nil";
		return nil;
	}
	if ((add = add_device_function(&how)) == NULL) {
		*problem = [NSString stringWithFormat:@"a device, and no MTLAddDevice to register it with: %@", how];
		return nil;
	}
	if (note != NULL) {
		note([NSString stringWithFormat:@"MTLAddDevice %@", how]);
	}
	@try {
		add(device);
	} @catch (NSException *exception) {
		*problem = [NSString stringWithFormat:@"MTLAddDevice threw %@: %@", exception.name, exception.reason];
		return nil;
	}
	g_registered_here = YES;
	g_device = MTLCreateSystemDefaultDevice();
	if (g_device == nil) {
		*problem = @"MTLAddDevice took the device and MTLCreateSystemDefaultDevice() is still nil";
	}
	return g_device;
}

id<MTLDevice>
check_metal_device(NSString **how)
{
	id<MTLDevice> system;
	NSString *problem = nil;
	BOOL absent = NO;

	if (g_device != nil) {
		*how = g_registered_here ? @"registered by this application (the Metal tab or an earlier run)" :
		    @"Metal's own";
		return g_device;
	}
	if ((system = MTLCreateSystemDefaultDevice()) != nil) {
		g_device = system;
		*how = @"from Metal's own discovery: nothing registered here";
		return g_device;
	}
	if (metal_register_driver(NULL, &problem, &absent) == nil) {
		*how = problem;
		return nil;
	}
	*how = @"the port's driver, registered by this application now";
	return g_device;
}

static void
test_metal_register(MetalTest *t)
{
	id<MTLDevice> system = MTLCreateSystemDefaultDevice();
	NSString *problem = nil;
	BOOL absent = NO;

	if (system != nil) {
		g_device = system;
		[t pass:@"\"%@\" (%s), %@", system.name, class_getName(object_getClass(system)), g_registered_here ?
		    @"registered by this application at an earlier run" : @"from Metal's own discovery: nothing registered here"];
		return;
	}
	if (metal_register_driver(^(NSString *text) { [t note:@"%@", text]; }, &problem, &absent) == nil) {
		if (absent) {
			[t skip:@"%@", problem];
		} else {
			[t fail:@"%@", problem];
		}
		return;
	}
	[t note:@"registry ID %llu, unified memory %d, max threadgroup %lu, buffer up to %llu MB",
	    (unsigned long long)g_device.registryID, (int)g_device.hasUnifiedMemory,
	    (unsigned long)g_device.maxThreadsPerThreadgroup.width, (unsigned long long)(g_device.maxBufferLength >> 20)];
	[t pass:@"\"%@\" (%s), registered by this application", g_device.name, class_getName(object_getClass(g_device))];
}

/*
 * 70 command buffers, one after the other, each committed and waited for: a queue lets 64 be outstanding (Metal's own
 * semaphore, -[_MTLCommandQueue initWithDevice:descriptor:]), so a driver that does not give a finished one back
 * blocks the 65th for ever. Asked on a thread of its own, and given 15 s.
 */
static void
test_metal_queue70(MetalTest *t)
{
	id<MTLCommandQueue> queue;
	dispatch_semaphore_t finished;
	__block int done = 0;
	__block NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((queue = [g_device newCommandQueue]) == nil) {
		[t fail:@"no command queue"];
		return;
	}
	finished = dispatch_semaphore_create(0);
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		for (int i = 0; i < 70; i++) {
			id<MTLCommandBuffer> buffer = [queue commandBuffer];

			if (buffer == nil) {
				problem = [NSString stringWithFormat:@"command buffer %d: nil", i + 1];
				break;
			}
			[buffer commit];
			[buffer waitUntilCompleted];
			if (buffer.status != MTLCommandBufferStatusCompleted) {
				problem = [NSString stringWithFormat:@"command buffer %d: status %ld", i + 1, (long)buffer.status];
				break;
			}
			done = i + 1;
		}
		dispatch_semaphore_signal(finished);
	});
	if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0) {
		[t fail:@"still waiting after %d of 70 command buffers: the queue's semaphore is not given back", done];
		return;
	}
	if (problem != nil) {
		[t fail:@"%@", problem];
		return;
	}
	[t pass:@"70 command buffers committed and completed, one after the other"];
}

/* A render pass that clears a 64x64 texture to blue and draws nothing, read back. */
static BOOL
clear_texture(id<MTLTexture> texture, MTLClearColor colour, NSString **problem)
{
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLCommandBuffer> buffer = [queue commandBuffer];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> encoder;

	pass.colorAttachments[0].texture = texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = colour;
	if (queue == nil || buffer == nil || (encoder = [buffer renderCommandEncoderWithDescriptor:pass]) == nil) {
		*problem = queue == nil ? @"no command queue" : buffer == nil ? @"no command buffer" : @"no render encoder";
		return NO;
	}
	[encoder endEncoding];
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		*problem = [NSString stringWithFormat:@"the command buffer ended with status %ld", (long)buffer.status];
		return NO;
	}
	return YES;
}

/* the middle pixel of a BGRA8 texture, as B G R A */
static void
middle_bgra(id<MTLTexture> texture, unsigned char bgra[4])
{
	memset(bgra, 0, 4);
	[texture getBytes:bgra bytesPerRow:4 fromRegion:MTLRegionMake2D(texture.width / 2, texture.height / 2, 1, 1)
	    mipmapLevel:0];
}

static void
test_metal_clear_offscreen(MetalTest *t)
{
	MTLTextureDescriptor *d;
	id<MTLTexture> texture;
	NSString *problem = nil;
	unsigned char p[4];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64
	    mipmapped:NO];
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no 64x64 BGRA8 texture"];
		return;
	}
	if (!clear_texture(texture, MTLClearColorMake(0, 0, 1, 1), &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	middle_bgra(texture, p);
	if (p[0] > 240 && p[1] < 16 && p[2] < 16 && p[3] > 240) {
		[t pass:@"cleared to blue and read back: B G R A %u %u %u %u", p[0], p[1], p[2], p[3]];
	} else {
		[t fail:@"cleared to blue, read back B G R A %u %u %u %u", p[0], p[1], p[2], p[3]];
	}
}

/* A CAMetalLayer on the screen, a frame of blue presented in it, the drawable read back; left up for a screenshot. */
static void
test_metal_clear_layer(MetalTest *t)
{
	CAMetalLayer *layer;
	id<CAMetalDrawable> drawable;
	id<MTLCommandQueue> queue;
	id<MTLCommandBuffer> buffer;
	MTLRenderPassDescriptor *pass;
	id<MTLRenderCommandEncoder> encoder;
	unsigned char p[4];

	if (g_device == nil || g_stage == nil) {
		[t skip:@"%@", g_device == nil ? @"no device" : @"nowhere on the screen to put a layer"];
		return;
	}
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.framebufferOnly = NO;                     /* (read back below) */
	layer.frame = g_stage.bounds;
	layer.contentsScale = UIScreen.mainScreen.scale;
	layer.drawableSize = CGSizeMake(g_stage.bounds.size.width * layer.contentsScale,
	    g_stage.bounds.size.height * layer.contentsScale);
	[g_stage.layer addSublayer:layer];
	if ((drawable = [layer nextDrawable]) == nil) {
		[t fail:@"the layer gave no drawable"];
		return;
	}
	[t note:@"drawable %lux%lu, %s", (unsigned long)drawable.texture.width, (unsigned long)drawable.texture.height,
	    class_getName(object_getClass(drawable.texture))];
	queue = [g_device newCommandQueue];
	buffer = [queue commandBuffer];
	pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = drawable.texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
	if ((encoder = [buffer renderCommandEncoderWithDescriptor:pass]) == nil) {
		[t fail:@"no render encoder for the drawable"];
		return;
	}
	[encoder endEncoding];
	[buffer presentDrawable:drawable];
	[buffer commit];
	[buffer waitUntilCompleted];
	middle_bgra(drawable.texture, p);
	if (p[0] > 240 && p[1] < 16 && p[2] < 16 && p[3] > 240) {
		[t pass:@"a blue frame presented (top right of the screen), read back B G R A %u %u %u %u", p[0], p[1], p[2],
		    p[3]];
	} else {
		[t fail:@"presented; the drawable read back B G R A %u %u %u %u, not blue", p[0], p[1], p[2], p[3]];
	}
}

/*
 * A triangle, with nothing of this application's own to compile it from (no Metal compiler here, and none to ship):
 * the fragment stage is Apple's clearFragment01 out of AppleMetalGLRenderer's library -- it fills with the float4 at
 * the start of its buffer 14 -- and there is no vertex stage, which is a driver's cue on the K40 port to supply its
 * full-screen quad; three vertices of that quad, (-1,-1) (1,-1) (-1,1), are the lower left half. On an iPhone a
 * pipeline without a vertex function is refused: then this says so.
 */
#define GL_RENDERER_LIBRARY     "/System/Library/Extensions/AppleMetalGLRenderer.bundle/default.metallib"
static const unsigned char clear_bgra[4] = { 255, 0, 0, 255 }, orange_bgra[4] = { 0, 128, 255, 255 };

static id<MTLRenderPipelineState>
triangle_pipeline(NSString **problem)
{
	static id<MTLRenderPipelineState> made;
	NSData *data;
	dispatch_data_t wrapped;
	id<MTLLibrary> library;
	id<MTLFunction> fragment;
	MTLRenderPipelineDescriptor *d;
	NSError *error = nil;

	if (made != nil) {
		return made;
	}
	if ((data = [NSData dataWithContentsOfFile:@GL_RENDERER_LIBRARY]) == nil) {
		*problem = @"no " GL_RENDERER_LIBRARY;
		return nil;
	}
	wrapped = dispatch_data_create(data.bytes, data.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
	if ((library = [g_device newLibraryWithData:wrapped error:&error]) == nil) {
		*problem = [NSString stringWithFormat:@"-newLibraryWithData: gave nil (%@)", error.localizedDescription];
		return nil;
	}
	if ((fragment = [library newFunctionWithName:@"clearFragment01"]) == nil) {
		*problem = @"no clearFragment01 in AppleMetalGLRenderer's library";
		return nil;
	}
	d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = nil;
	d.fragmentFunction = fragment;
	d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	@try {
		made = [g_device newRenderPipelineStateWithDescriptor:d error:&error];
	} @catch (NSException *exception) {
		*problem = [NSString stringWithFormat:@"the pipeline was refused: %@", exception.reason];
		return nil;
	}
	if (made == nil) {
		*problem = [NSString stringWithFormat:@"no pipeline (%@)", error.localizedDescription];
	}
	return made;
}

/* the triangle drawn over a blue clear into the texture, waited for */
static BOOL
draw_triangle(id<MTLTexture> texture, id<CAMetalDrawable> drawable, NSString **problem)
{
	id<MTLRenderPipelineState> pipeline = triangle_pipeline(problem);
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLCommandBuffer> buffer = [queue commandBuffer];
	id<MTLBuffer> colour = [g_device newBufferWithLength:256 options:0];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderCommandEncoder> encoder;
	float *f;

	if (pipeline == nil) {
		return NO;
	}
	if (colour == nil || (f = colour.contents) == NULL) {
		*problem = @"no buffer for the colour";
		return NO;
	}
	memset(f, 0, 256);
	f[0] = orange_bgra[2] / 255.0f;
	f[1] = orange_bgra[1] / 255.0f;
	f[2] = orange_bgra[0] / 255.0f;
	f[3] = 1.0f;
	pass.colorAttachments[0].texture = texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
	if (buffer == nil || (encoder = [buffer renderCommandEncoderWithDescriptor:pass]) == nil) {
		*problem = @"no render encoder";
		return NO;
	}
	[encoder setRenderPipelineState:pipeline];
	for (NSUInteger i = 0; i < 16; i++) {           /* (the shader's is 14; every index, as a79ff07's does) */
		[encoder setFragmentBuffer:colour offset:0 atIndex:i];
	}
	[encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[encoder endEncoding];
	if (drawable != nil) {
		[buffer presentDrawable:drawable];
	}
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		*problem = [NSString stringWithFormat:@"the command buffer ended with status %ld", (long)buffer.status];
		return NO;
	}
	return YES;
}

/* every pixel read back against the triangle's own edge, in integers: orange inside, blue outside (one off allowed) */
static NSString *
triangle_mismatches(id<MTLTexture> texture, unsigned *wrong)
{
	NSUInteger w = texture.width, h = texture.height;
	NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
	unsigned char *p = pixels.mutableBytes;
	unsigned inside = 0, outside = 0;

	[texture getBytes:p bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
	*wrong = 0;
	for (NSUInteger y = 0; y < h; y++) {
		for (NSUInteger x = 0; x < w; x++) {
			unsigned long long a = (unsigned long long)(2 * x + 1) * h, b = (unsigned long long)(2 * y + 1) * w;
			const unsigned char *want = a < b ? orange_bgra : clear_bgra, *got = p + (y * w + x) * 4;

			if (a == b) {
				continue;       /* (exactly on the edge: the fill rule's) */
			}
			a < b ? inside++ : outside++;
			for (int c = 0; c < 4; c++) {
				if (abs((int)got[c] - (int)want[c]) > 1) {
					(*wrong)++;
					break;
				}
			}
		}
	}
	return [NSString stringWithFormat:@"%u inside, %u outside, %u wrong; the middle B G R A %u %u %u %u", inside, outside,
	    *wrong, p[(h / 2 * w + w / 2) * 4], p[(h / 2 * w + w / 2) * 4 + 1], p[(h / 2 * w + w / 2) * 4 + 2],
	    p[(h / 2 * w + w / 2) * 4 + 3]];
}

static void
test_metal_triangle_offscreen(MetalTest *t)
{
	MTLTextureDescriptor *d;
	id<MTLTexture> texture;
	NSString *problem = nil, *counts;
	unsigned wrong;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64
	    mipmapped:NO];
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no 64x64 BGRA8 texture"];
		return;
	}
	if (!draw_triangle(texture, nil, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	counts = triangle_mismatches(texture, &wrong);
	if (wrong == 0) {
		[t pass:@"an orange triangle over blue, every pixel where it belongs: %@", counts];
	} else {
		[t fail:@"%@", counts];
	}
}

/* the same on the screen, below the blue square; read back from the drawable and left up */
static void
test_metal_triangle_layer(MetalTest *t)
{
	static UIView *stage;
	CAMetalLayer *layer;
	id<CAMetalDrawable> drawable;
	NSString *problem = nil, *counts;
	unsigned wrong;

	if (g_device == nil || g_stage == nil) {
		[t skip:@"%@", g_device == nil ? @"no device" : @"nowhere on the screen to put a layer"];
		return;
	}
	if (stage == nil) {
		stage = [[UIView alloc] initWithFrame:CGRectOffset(g_stage.frame, 0, g_stage.frame.size.height + 16)];
		stage.backgroundColor = UIColor.blackColor;
		stage.userInteractionEnabled = NO;
		[g_stage.superview addSubview:stage];
	}
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.framebufferOnly = NO;
	layer.frame = stage.bounds;
	layer.contentsScale = UIScreen.mainScreen.scale;
	layer.drawableSize = CGSizeMake(stage.bounds.size.width * layer.contentsScale,
	    stage.bounds.size.height * layer.contentsScale);
	[stage.layer addSublayer:layer];
	if ((drawable = [layer nextDrawable]) == nil) {
		[t fail:@"the layer gave no drawable"];
		return;
	}
	if (!draw_triangle(drawable.texture, drawable, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	counts = triangle_mismatches(drawable.texture, &wrong);
	if (wrong == 0) {
		[t pass:@"presented (below the blue square): %@", counts];
	} else {
		[t fail:@"presented; read back: %@", counts];
	}
}

/*
 * Compute, again with nothing compiled here: AV1SW.metallib's BlitKernel_Unorm (the system's AV1 decoder ships it) is
 * dst.write(src.read(gid), gid) over texture2d<half> -- dst at texture 0, src at 1 -- bounds-checked against dst while
 * its function constant kNonUniformDispatch is 0, which is what a driver without Metal's compiler takes it to be. A
 * 32x32 pattern copied through it on the GPU must come back the same.
 */
#define AV1SW_LIBRARY   "/System/Library/VideoDecoders/AV1SW.metallib"
static BOOL g_unorm8;                   /* metal.compute.unorm8: the RGBA8Unorm round instead (test_metal_compute8) */

/* (half helpers for the RGBA16Float round: values of k/32, exact in a half) */
static uint16_t
half_of(float f)
{
	__fp16 h = (__fp16)f;
	uint16_t bits;

	memcpy(&bits, &h, sizeof(bits));
	return bits;
}

/*
 * The same kernel over RGBA16Float textures: the half the kernel stores is the texel's own format there, nothing to
 * convert. (On the K40 port, 2026-11-08, the RGBA8Unorm round came back as each half's low byte: a format-less store
 * that the bound format does not convert. This round tells the kernel and the dispatch from that conversion.)
 */
static NSString *
compute_half_round(id<MTLComputePipelineState> pipeline, unsigned *wrong)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:32
	    height:32 mipmapped:NO];
	id<MTLTexture> src, dst;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> encoder;
	uint16_t in[32 * 32 * 4], out[32 * 32 * 4];

	*wrong = 0;
	d.usage = MTLTextureUsageShaderRead;
	src = [g_device newTextureWithDescriptor:d];
	d.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
	dst = [g_device newTextureWithDescriptor:d];
	if (src == nil || dst == nil) {
		return @"no RGBA16Float textures";
	}
	for (unsigned y = 0; y < 32; y++) {
		for (unsigned x = 0; x < 32; x++) {
			uint16_t *p = in + (y * 32 + x) * 4;

			p[0] = half_of(x / 32.0f);
			p[1] = half_of(y / 32.0f);
			p[2] = half_of((x + y) / 64.0f);
			p[3] = half_of(1.0f);
		}
	}
	[src replaceRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0 withBytes:in bytesPerRow:32 * 8];
	buffer = [[g_device newCommandQueue] commandBuffer];
	encoder = [buffer computeCommandEncoder];
	[encoder setComputePipelineState:pipeline];
	[encoder setTexture:dst atIndex:0];
	[encoder setTexture:src atIndex:1];
	[encoder dispatchThreadgroups:MTLSizeMake(4, 4, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[encoder endEncoding];
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		return [NSString stringWithFormat:@"RGBA16Float: status %ld", (long)buffer.status];
	}
	memset(out, 0, sizeof(out));
	[dst getBytes:out bytesPerRow:32 * 8 fromRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0];
	for (unsigned i = 0; i < 32 * 32 * 4; i++) {
		*wrong += in[i] != out[i];
	}
	return [NSString stringWithFormat:@"RGBA16Float: %u of %u halves wrong; (5,7) %04x %04x %04x %04x -> %04x %04x %04x %04x",
	    *wrong, 32 * 32 * 4, in[(7 * 32 + 5) * 4], in[(7 * 32 + 5) * 4 + 1], in[(7 * 32 + 5) * 4 + 2], in[(7 * 32 + 5) * 4 + 3],
	    out[(7 * 32 + 5) * 4], out[(7 * 32 + 5) * 4 + 1], out[(7 * 32 + 5) * 4 + 2], out[(7 * 32 + 5) * 4 + 3]];
}

static void
test_metal_compute(MetalTest *t)
{
	NSData *data;
	id<MTLLibrary> library;
	id<MTLFunction> kernel;
	id<MTLComputePipelineState> pipeline;
	MTLTextureDescriptor *d;
	id<MTLTexture> src, dst;
	id<MTLCommandQueue> queue;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> encoder;
	NSError *error = nil;
	unsigned char in[32 * 32 * 4], out[32 * 32 * 4];
	unsigned wrong = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((data = [NSData dataWithContentsOfFile:@AV1SW_LIBRARY]) == nil) {
		[t skip:@"no " AV1SW_LIBRARY];
		return;
	}
	library = [g_device newLibraryWithData:dispatch_data_create(data.bytes, data.length, NULL,
	    DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&error];
	if (library == nil || (kernel = [library newFunctionWithName:@"BlitKernel_Unorm"]) == nil) {
		[t fail:@"no BlitKernel_Unorm (%@)", error.localizedDescription ?: @"not in the library"];
		return;
	}
	if ((pipeline = [g_device newComputePipelineStateWithFunction:kernel error:&error]) == nil) {
		[t fail:@"no compute pipeline: %@", error.localizedDescription];
		return;
	}
	[t note:@"pipeline: %lu threads a group at most, %lu wide", (unsigned long)pipeline.maxTotalThreadsPerThreadgroup,
	    (unsigned long)pipeline.threadExecutionWidth];
	if (g_unorm8) {
		goto unorm8;
	}
	{
		unsigned half_wrong;
		NSString *half = compute_half_round(pipeline, &half_wrong);

		if (half_wrong != 0) {
			[t fail:@"%@", half];
		} else {
			[t pass:@"BlitKernel_Unorm (the system's AV1 decoder's) copied a 32x32 RGBA16Float pattern on the GPU: %@", half];
		}
		return;
	}
unorm8:
	for (unsigned y = 0; y < 32; y++) {
		for (unsigned x = 0; x < 32; x++) {
			unsigned char *p = in + (y * 32 + x) * 4;

			p[0] = (unsigned char)(x * 8);
			p[1] = (unsigned char)(y * 8);
			p[2] = (unsigned char)((x + y) * 4);
			p[3] = 255;
		}
	}
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
	d.usage = MTLTextureUsageShaderRead;
	src = [g_device newTextureWithDescriptor:d];
	d.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
	dst = [g_device newTextureWithDescriptor:d];
	if (src == nil || dst == nil) {
		[t fail:@"no 32x32 RGBA8 textures"];
		return;
	}
	[src replaceRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0 withBytes:in bytesPerRow:32 * 4];
	queue = [g_device newCommandQueue];
	buffer = [queue commandBuffer];
	if ((encoder = [buffer computeCommandEncoder]) == nil) {
		[t fail:@"no compute encoder"];
		return;
	}
	[encoder setComputePipelineState:pipeline];
	[encoder setTexture:dst atIndex:0];
	[encoder setTexture:src atIndex:1];
	[encoder dispatchThreadgroups:MTLSizeMake(4, 4, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[encoder endEncoding];
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		[t fail:@"the command buffer ended with status %ld%@", (long)buffer.status, buffer.error != nil ? [NSString
		    stringWithFormat:@": %@", buffer.error.localizedDescription] : @""];
		return;
	}
	memset(out, 0, sizeof(out));
	[dst getBytes:out bytesPerRow:32 * 4 fromRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0];
	for (unsigned i = 0; i < sizeof(in); i++) {
		wrong += abs((int)in[i] - (int)out[i]) > 1;
	}
	if (wrong == 0) {
		[t pass:@"BlitKernel_Unorm (the system's AV1 decoder's) copied a 32x32 pattern on the GPU: every texel back"];
	} else {
		static const unsigned at[][2] = { { 0, 0 }, { 1, 0 }, { 5, 7 }, { 31, 0 }, { 0, 31 }, { 31, 31 } };
		NSMutableString *texels = [NSMutableString string];

		for (size_t i = 0; i < sizeof(at) / sizeof(at[0]); i++) {
			const unsigned char *a = in + (at[i][1] * 32 + at[i][0]) * 4, *b = out + (at[i][1] * 32 + at[i][0]) * 4;

			[texels appendFormat:@"; (%u,%u) %u %u %u %u -> %u %u %u %u", at[i][0], at[i][1], a[0], a[1], a[2], a[3], b[0],
			    b[1], b[2], b[3]];
		}
		[t fail:@"%u of %zu bytes wrong (the half the kernel stores, not converted to the texture's unorm format?)%@", wrong,
		    sizeof(in), texels];
	}
}

/* the same kernel with RGBA8Unorm textures: the half it stores is converted to unorm by the texture's format */
static void
test_metal_compute8(MetalTest *t)
{
	g_unorm8 = YES;
	test_metal_compute(t);
	g_unorm8 = NO;
}

#pragma mark our own shaders: alioth-tests.metallib (github.com/xiongnemo/ios-alioth-devtools, metal/alioth-tests.metal)

/*
 * One thing each, with what it must give computed here: a real vertex function, vertex buffers, a texture through a
 * sampler, blending, a viewport, depth, multisampling; compute into buffers, into an RGBA8 texture, through
 * threadgroup memory, with function constants; the blit encoder; and SpriteKit and SceneKit on this device. Built
 * by Xcode's compiler in that repository's CI, for iOS 16, and carried in this application (build.sh fetches it).
 */
static id<MTLLibrary> g_ours;           /* after metal.lib */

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

/* no device, or no library of ours: SKIP said, NO returned */
static BOOL
ours_ready(MetalTest *t)
{
	if (g_device == nil) {
		[t skip:@"no device"];
		return NO;
	}
	if (g_ours == nil) {
		[t skip:@"no alioth-tests.metallib (metal.lib)"];
		return NO;
	}
	return YES;
}

static void
test_metal_lib(MetalTest *t)
{
	NSString *path = [NSBundle.mainBundle pathForResource:@"alioth-tests" ofType:@"metallib"];
	NSArray<NSString *> *wanted = @[ @"v_fullscreen", @"v_colored", @"f_color", @"f_solid", @"f_texture", @"k_iota",
	    @"k_add", @"k_gradient", @"k_reduce", @"k_constants" ];
	NSMutableArray<NSString *> *missing = [NSMutableArray array];
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if (path == nil) {
		[t fail:@"no alioth-tests.metallib in the application"];
		return;
	}
	if ((g_ours = [g_device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error]) == nil) {
		[t fail:@"newLibraryWithURL: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	[t note:@"its functions: %@", [g_ours.functionNames componentsJoinedByString:@" "]];
	for (NSString *name in wanted) {
		if (![g_ours.functionNames containsObject:name]) {
			[missing addObject:name];
		}
	}
	if (missing.count > 0) {
		[t fail:@"not in it: %@", [missing componentsJoinedByString:@" "]];
		g_ours = nil;
	} else {
		[t pass:@"alioth-tests.metallib: %lu functions", (unsigned long)g_ours.functionNames.count];
	}
}

#define SIDE 64         /* the render tests' target: SIDE x SIDE, BGRA8 */

/*
 * A SIDE x SIDE BGRA8 target cleared to `clear`, drawn into with a pipeline of our vertex and fragment functions
 * (`setup` may change its descriptor: blending, depth, samples), `draw` making the draws; read back into px
 * (B G R A, rows from the top). NO, and why, when it could not.
 */
static BOOL
render_ours(NSString *vertex, NSString *fragment, MTLClearColor clear, void (^setup)(MTLRenderPipelineDescriptor *),
    void (^pass_setup)(MTLRenderPassDescriptor *), void (^draw)(id<MTLRenderCommandEncoder>), unsigned char *px,
    NSString **problem)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:SIDE height:SIDE mipmapped:NO];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLRenderPipelineState> pipeline;
	id<MTLTexture> target;
	id<MTLCommandQueue> queue;
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> encoder;
	NSError *error = nil;

	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	if ((target = [g_device newTextureWithDescriptor:d]) == nil) {
		*problem = @"no target texture";
		return NO;
	}
	p.vertexFunction = [g_ours newFunctionWithName:vertex];
	p.fragmentFunction = [g_ours newFunctionWithName:fragment];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	if (setup != nil) {
		setup(p);
	}
	if ((pipeline = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		*problem = [NSString stringWithFormat:@"no pipeline (%@ + %@): %@", vertex, fragment,
		    error.localizedDescription ?: @"nil, no error"];
		return NO;
	}
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = clear;
	if (pass_setup != nil) {
		pass_setup(pass);
	}
	queue = [g_device newCommandQueue];
	buffer = [queue commandBuffer];
	if ((encoder = [buffer renderCommandEncoderWithDescriptor:pass]) == nil) {
		*problem = @"no render encoder";
		return NO;
	}
	[encoder setRenderPipelineState:pipeline];
	draw(encoder);
	[encoder endEncoding];
	if (!finish(buffer, problem)) {
		return NO;
	}
	[target getBytes:px bytesPerRow:SIDE * 4 fromRegion:MTLRegionMake2D(0, 0, SIDE, SIDE) mipmapLevel:0];
	return YES;
}

/* a pixel's expected B G R A against what came back, within tol; its text when wrong */
static BOOL
px_near(const unsigned char *got, unsigned b, unsigned g, unsigned r, unsigned a, unsigned tol)
{
	return abs((int)got[0] - (int)b) <= (int)tol && abs((int)got[1] - (int)g) <= (int)tol &&
	    abs((int)got[2] - (int)r) <= (int)tol && abs((int)got[3] - (int)a) <= (int)tol;
}

static NSString *
px_text(const unsigned char *px, unsigned x, unsigned y)
{
	const unsigned char *p = px + (y * SIDE + x) * 4;

	return [NSString stringWithFormat:@"(%u,%u) %u %u %u %u", x, y, p[0], p[1], p[2], p[3]];
}

/* v_fullscreen + f_solid: a real vertex function (from the vertex index alone), one colour from fragment buffer 0 */
static void
test_metal_vertex(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	if (!render_ours(@"v_fullscreen", @"f_solid", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    const float colour[4] = { 0.25f, 0.5f, 0.75f, 1.0f };

		    [e setFragmentBytes:colour length:sizeof(colour) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned i = 0; i < SIDE * SIDE; i++) {
		wrong += !px_near(px + i * 4, 191, 128, 64, 255, 2);
	}
	if (wrong == 0) {
		[t pass:@"every pixel B G R A 191 128 64 255: the vertex function made the triangle, the fragment its colour"];
	} else {
		[t fail:@"%u of %u pixels wrong; %@, %@", wrong, SIDE * SIDE, px_text(px, SIDE / 2, SIDE / 2), px_text(px, 0, 0)];
	}
}

/* v_colored + f_color: positions and colours from vertex buffer 0, the colour interpolated -- red, green, blue corners */
static void
test_metal_vbuffer(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong = 0, inside = 0, outside = 0;
	NSString *first = nil;

	if (!ours_ready(t)) {
		return;
	}
	if (!render_ours(@"v_colored", @"f_color", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    /* (struct Vertex { float4 position; float4 color; }: the lower left half, red, green, blue at its corners) */
		    const float v[3][8] = {
			    { -1, -1, 0, 1, 1, 0, 0, 1 }, { 1, -1, 0, 1, 0, 1, 0, 1 }, { -1, 1, 0, 1, 0, 0, 1, 1 },
		    };

		    [e setVertexBytes:v length:sizeof(v) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			/* the pixel's centre in clip space (y up; row 0 is the top), and its weights for the three corners */
			float cx = (x + 0.5f) / SIDE * 2 - 1, cy = 1 - (y + 0.5f) / SIDE * 2;
			float wg = (cx + 1) / 2, wb = (cy + 1) / 2, wr = -(cx + cy) / 2;
			const unsigned char *p = px + (y * SIDE + x) * 4;
			BOOL ok;

			if (fabsf(cx + cy) < 2.0f / SIDE) {
				continue;       /* (the diagonal edge: which pixels it takes is the rasteriser's rule) */
			}
			if (cx + cy < 0) {
				inside++;
				ok = px_near(p, (unsigned)lroundf(wb * 255), (unsigned)lroundf(wg * 255),
				    (unsigned)lroundf(wr * 255), 255, 4);
			} else {
				outside++;
				ok = px_near(p, 0, 0, 0, 255, 0);
			}
			if (!ok) {
				wrong++;
				if (first == nil) {
					first = px_text(px, x, y);
				}
			}
		}
	}
	if (wrong == 0) {
		[t pass:@"%u pixels inside interpolated right, %u outside left as cleared", inside, outside];
	} else {
		[t fail:@"%u of %u pixels wrong, the first %@; the middle of the triangle %@", wrong, inside + outside, first,
		    px_text(px, SIDE / 4, SIDE * 3 / 4)];
	}
}

/*
 * Compressed textures, sampled (v_fullscreen + f_texture, nearest, over the 64x64 target): 8x8 texels of 2x2 blocks,
 * each block one colour that the format encodes exactly, so each quarter of the target is that block's colour.
 *   ASTC 4x4 LDR: void-extent blocks (a constant colour, 16 bits a channel)
 *   ETC2 RGB8:    ETC1 individual-mode blocks, both halves base colour c (4 bits, c * 17), table 0, every texel's index
 *                 3 (-8): c * 17 - 8, clamped
 *   PVRTC 4bpp:   four identical blocks, colour A opaque red, modulation 0: red everywhere (the K40 port decodes PVRTC
 *                 by the processor; the Adreno samples ASTC and ETC2 itself)
 * (On the K40 port until 11-09 every compressed format was refused: no texture.)
 */
static NSString *
compressed_round(MTLPixelFormat format, const uint8_t *blocks, NSUInteger bytes_per_row, const unsigned quarter[4][3])
{
	static unsigned char px[SIDE * SIDE * 4];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:8 height:8 mipmapped:NO];
	MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
	__block id<MTLTexture> texture;
	__block id<MTLSamplerState> sampler;
	NSString *problem = nil, *first = nil;
	unsigned wrong = 0;

	d.usage = MTLTextureUsageShaderRead;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		return @"no texture";
	}
	[texture replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 withBytes:blocks bytesPerRow:bytes_per_row];
	s.minFilter = s.magFilter = MTLSamplerMinMagFilterNearest;
	s.sAddressMode = s.tAddressMode = MTLSamplerAddressModeClampToEdge;
	sampler = [g_device newSamplerStateWithDescriptor:s];
	if (!render_ours(@"v_fullscreen", @"f_texture", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    [e setFragmentTexture:texture atIndex:0];
		    [e setFragmentSamplerState:sampler atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		return problem;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			const unsigned *q = quarter[(y >= SIDE / 2) * 2 + (x >= SIDE / 2)];

			if (!px_near(px + (y * SIDE + x) * 4, q[2], q[1], q[0], 255, 1) && wrong++ == 0) {
				first = px_text(px, x, y);
			}
		}
	}
	return wrong == 0 ? nil : [NSString stringWithFormat:@"%u of %u pixels wrong, the first %@ (B G R A; quarters wanted "
	    "R G B %u %u %u / %u %u %u / %u %u %u / %u %u %u)", wrong, SIDE * SIDE, first, quarter[0][0], quarter[0][1],
	    quarter[0][2], quarter[1][0], quarter[1][1], quarter[1][2], quarter[2][0], quarter[2][1], quarter[2][2],
	    quarter[3][0], quarter[3][1], quarter[3][2]];
}

static void
test_metal_compressed(MetalTest *t)
{
	/* the four blocks' colours, in block order: top left, top right, bottom left, bottom right */
	static const unsigned astc_rgb[4][3] = { { 255, 0, 0 }, { 0, 255, 0 }, { 0, 0, 255 }, { 128, 128, 128 } };
	static const unsigned etc_c4[4][3] = { { 15, 0, 0 }, { 0, 15, 0 }, { 0, 0, 15 }, { 8, 8, 8 } };
	static const unsigned red[4][3] = { { 255, 0, 0 }, { 255, 0, 0 }, { 255, 0, 0 }, { 255, 0, 0 } };
	unsigned etc_rgb[4][3];
	uint8_t astc[4 * 16], etc[4 * 8], pvrtc[4 * 8];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *r;

	if (!ours_ready(t)) {
		return;
	}
	for (unsigned b = 0; b < 4; b++) {
		uint8_t *a = astc + b * 16, *e = etc + b * 8, *p = pvrtc + b * 8;
		/* ASTC void-extent, LDR: 0x...FDFC in the low 64 bits, then R G B A as 16-bit UNORM (0x8080: 128 either way a
		 * decoder rounds) */
		static const uint8_t marker[8] = { 0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
		uint16_t c16[4] = { 0, 0, 0, 0xffff };

		memcpy(a, marker, 8);
		for (unsigned c = 0; c < 3; c++) {
			c16[c] = astc_rgb[b][c] == 255 ? 0xffff : astc_rgb[b][c] == 128 ? 0x8080 : 0;
		}
		for (unsigned c = 0; c < 4; c++) {
			a[8 + c * 2] = (uint8_t)(c16[c] & 0xff);
			a[8 + c * 2 + 1] = (uint8_t)(c16[c] >> 8);
		}
		/* ETC1 individual mode (big-endian): R1R2 G1G2 B1B2, codewords 0, diff 0, flip 0, every index 3 */
		e[0] = (uint8_t)(etc_c4[b][0] << 4 | etc_c4[b][0]);
		e[1] = (uint8_t)(etc_c4[b][1] << 4 | etc_c4[b][1]);
		e[2] = (uint8_t)(etc_c4[b][2] << 4 | etc_c4[b][2]);
		e[3] = 0;
		e[4] = e[5] = e[6] = e[7] = 0xff;
		for (unsigned c = 0; c < 3; c++) {
			int v = (int)(etc_c4[b][c] * 17) - 8;

			etc_rgb[b][c] = (unsigned)(v < 0 ? 0 : v > 255 ? 255 : v);
		}
		/* PVRTC (little-endian words): modulation 0, colour word A = B = opaque red (0xfc00 each half) */
		p[0] = p[1] = p[2] = p[3] = 0;
		p[4] = 0x00;
		p[5] = 0xfc;
		p[6] = 0x00;
		p[7] = 0xfc;
	}
	if ((r = compressed_round(MTLPixelFormatASTC_4x4_LDR, astc, 2 * 16, astc_rgb)) != nil) {
		[bad addObject:[NSString stringWithFormat:@"ASTC 4x4: %@", r]];
	}
	if ((r = compressed_round(MTLPixelFormatETC2_RGB8, etc, 2 * 8, (const unsigned (*)[3])etc_rgb)) != nil) {
		[bad addObject:[NSString stringWithFormat:@"ETC2 RGB8: %@", r]];
	}
	if ((r = compressed_round(MTLPixelFormatPVRTC_RGBA_4BPP, pvrtc, 0, red)) != nil) {
		[bad addObject:[NSString stringWithFormat:@"PVRTC RGBA 4bpp: %@", r]];
	}
	if (bad.count == 0) {
		[t pass:@"ASTC 4x4, ETC2 RGB8 and PVRTC 4bpp textures sampled: every block's colour where it belongs"];
	} else {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
	}
}

/*
 * The packed 32-bit formats, one word in every texel of a 4x4 texture, sampled (v_fullscreen + f_texture) into the
 * BGRA8 target: which channel each field lands in. The layout taken (the K40 port, 11-09): the first-named channel in
 * the low bits, as Vulkan's formats MoltenVK maps onto these. A field in the wrong place shows as red and blue swapped.
 *   RGB10A2Unorm  R = 1023, A = 3             0xC00003FF  -> 255   0   0
 *   BGR10A2Unorm  the same word, B first      0xC00003FF  ->   0   0 255
 *   RG11B10Float  R = 1.0, G = 0.5, B = 0     0x001C03C0  -> 255 128   0
 *   RGB9E5Float   R = 1.0, G = 0.5 (exp 16)   0x80010100  -> 255 128   0
 */
static NSString *
packed32_round(MTLPixelFormat format, uint32_t word, unsigned r, unsigned g, unsigned b)
{
	static unsigned char px[SIDE * SIDE * 4];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:4 height:4 mipmapped:NO];
	MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
	__block id<MTLTexture> texture;
	__block id<MTLSamplerState> sampler;
	uint32_t words[16];
	NSString *problem = nil;
	unsigned wrong = 0;

	d.usage = MTLTextureUsageShaderRead;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		return @"no texture";
	}
	for (unsigned i = 0; i < 16; i++) {
		words[i] = word;
	}
	[texture replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:words bytesPerRow:16];
	s.minFilter = s.magFilter = MTLSamplerMinMagFilterNearest;
	sampler = [g_device newSamplerStateWithDescriptor:s];
	if (!render_ours(@"v_fullscreen", @"f_texture", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    [e setFragmentTexture:texture atIndex:0];
		    [e setFragmentSamplerState:sampler atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		return problem;
	}
	for (unsigned i = 0; i < SIDE * SIDE; i++) {
		wrong += !px_near(px + i * 4, b, g, r, 255, 1);
	}
	return wrong == 0 ? nil : [NSString stringWithFormat:@"%u of %u pixels wrong, %@ (B G R A; wanted R G B %u %u %u)",
	    wrong, SIDE * SIDE, px_text(px, SIDE / 2, SIDE / 2), r, g, b];
}

static void
test_metal_packed32(MetalTest *t)
{
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *r;

	if (!ours_ready(t)) {
		return;
	}
	if ((r = packed32_round(MTLPixelFormatRGB10A2Unorm, 0xC00003FFu, 255, 0, 0)) != nil) {
		[bad addObject:[NSString stringWithFormat:@"RGB10A2Unorm: %@", r]];
	}
	if ((r = packed32_round(MTLPixelFormatBGR10A2Unorm, 0xC00003FFu, 0, 0, 255)) != nil) {
		[bad addObject:[NSString stringWithFormat:@"BGR10A2Unorm: %@", r]];
	}
	if ((r = packed32_round(MTLPixelFormatRG11B10Float, 0x001C03C0u, 255, 128, 0)) != nil) {
		[bad addObject:[NSString stringWithFormat:@"RG11B10Float: %@", r]];
	}
	if ((r = packed32_round(MTLPixelFormatRGB9E5Float, 0x80010100u, 255, 128, 0)) != nil) {
		[bad addObject:[NSString stringWithFormat:@"RGB9E5Float: %@", r]];
	}
	if (bad.count == 0) {
		[t pass:@"RGB10A2Unorm, BGR10A2Unorm, RG11B10Float and RGB9E5Float: every field in its channel"];
	} else {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
	}
}

/* v_fullscreen + f_texture: a 4x4 RGBA8 texture, nearest, over the whole target -- 16x16 blocks of its texels */
static void
test_metal_texture(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	unsigned char texels[4 * 4 * 4];
	MTLTextureDescriptor *d;
	MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
	__block id<MTLTexture> texture;
	__block id<MTLSamplerState> sampler;
	NSString *problem = nil;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	for (unsigned j = 0; j < 4; j++) {
		for (unsigned i = 0; i < 4; i++) {
			unsigned char *p = texels + (j * 4 + i) * 4;

			p[0] = (unsigned char)(i * 64 + 32);    /* R */
			p[1] = (unsigned char)(j * 64 + 32);    /* G */
			p[2] = 128;                             /* B */
			p[3] = 255;
		}
	}
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
	d.usage = MTLTextureUsageShaderRead;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no 4x4 RGBA8 texture"];
		return;
	}
	[texture replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:texels bytesPerRow:16];
	s.minFilter = MTLSamplerMinMagFilterNearest;
	s.magFilter = MTLSamplerMinMagFilterNearest;
	s.sAddressMode = MTLSamplerAddressModeClampToEdge;
	s.tAddressMode = MTLSamplerAddressModeClampToEdge;
	if ((sampler = [g_device newSamplerStateWithDescriptor:s]) == nil) {
		[t fail:@"no sampler"];
		return;
	}
	if (!render_ours(@"v_fullscreen", @"f_texture", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    [e setFragmentTexture:texture atIndex:0];
		    [e setFragmentSamplerState:sampler atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			unsigned i = x / (SIDE / 4), j = y / (SIDE / 4);

			wrong += !px_near(px + (y * SIDE + x) * 4, 128, j * 64 + 32, i * 64 + 32, 255, 1);
		}
	}
	if (wrong == 0) {
		[t pass:@"16x16 blocks of the texture's 4x4 texels, every pixel right"];
	} else {
		[t fail:@"%u of %u pixels wrong; %@ (texel 0,0: B G R A 128 32 32 255), %@ (texel 3,3: 128 224 224 255)", wrong,
		    SIDE * SIDE, px_text(px, 8, 8), px_text(px, SIDE - 8, SIDE - 8)];
	}
}

/* f_solid at half alpha over blue, blended (source alpha, one minus source alpha) */
static void
test_metal_blend(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	if (!render_ours(@"v_fullscreen", @"f_solid", MTLClearColorMake(0, 0, 1, 1), ^(MTLRenderPipelineDescriptor *p) {
		    p.colorAttachments[0].blendingEnabled = YES;
		    p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
		    p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
		    p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
		    p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	    }, nil, ^(id<MTLRenderCommandEncoder> e) {
		    const float colour[4] = { 1, 0, 0, 0.5f };

		    [e setFragmentBytes:colour length:sizeof(colour) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned i = 0; i < SIDE * SIDE; i++) {
		wrong += !px_near(px + i * 4, 128, 0, 128, 255, 2);
	}
	if (wrong == 0) {
		[t pass:@"half red over blue: every pixel B G R A 128 0 128 255"];
	} else {
		[t fail:@"%u of %u pixels wrong; the middle %@ (wanted 128 0 128 255)", wrong, SIDE * SIDE,
		    px_text(px, SIDE / 2, SIDE / 2)];
	}
}

/* a viewport over the top left quarter only: green there, the clear colour elsewhere */
static void
test_metal_viewport(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	if (!render_ours(@"v_fullscreen", @"f_solid", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    const float colour[4] = { 0, 1, 0, 1 };
		    MTLViewport quarter = { 0, 0, SIDE / 2, SIDE / 2, 0, 1 };

		    [e setViewport:quarter];
		    [e setFragmentBytes:colour length:sizeof(colour) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			BOOL in = x < SIDE / 2 && y < SIDE / 2;

			wrong += !px_near(px + (y * SIDE + x) * 4, 0, in ? 255 : 0, 0, 255, 1);
		}
	}
	if (wrong == 0) {
		[t pass:@"green in the top left quarter only"];
	} else {
		[t fail:@"%u of %u pixels wrong; %@ (green wanted), %@ (black wanted)", wrong, SIDE * SIDE, px_text(px, 8, 8),
		    px_text(px, SIDE - 8, SIDE - 8)];
	}
}

/* scissor: the full-screen triangle through a scissor of the top left quarter -- green there only */
static void
test_metal_scissor(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	if (!render_ours(@"v_fullscreen", @"f_solid", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    const float colour[4] = { 0, 1, 0, 1 };
		    MTLScissorRect quarter = { 0, 0, SIDE / 2, SIDE / 2 };

		    [e setScissorRect:quarter];
		    [e setFragmentBytes:colour length:sizeof(colour) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			BOOL in = x < SIDE / 2 && y < SIDE / 2;

			wrong += !px_near(px + (y * SIDE + x) * 4, 0, in ? 255 : 0, 0, 255, 1);
		}
	}
	if (wrong == 0) {
		[t pass:@"green in the top left quarter only"];
	} else {
		[t fail:@"%u of %u pixels wrong; %@ (green wanted), %@ (black wanted)", wrong, SIDE * SIDE, px_text(px, 8, 8),
		    px_text(px, SIDE - 8, SIDE - 8)];
	}
}

/* (a pixel next to the middle row or column, where a clipped edge may fall either way) */
static BOOL
near_middle(unsigned v)
{
	return v == SIDE / 2 - 1 || v == SIDE / 2;
}

/*
 * clip distances: the whole-target triangle with [[clip_distance]] [1] -- its clip-space x, so green on the right half
 * only -- and with [2], x and y (up), so the top right quarter only (VectorKit's route lines use the first shape)
 */
static void
test_metal_clip(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong1 = 0, wrong2 = 0;
	void (^draw)(id<MTLRenderCommandEncoder>) = ^(id<MTLRenderCommandEncoder> e) {
		const float colour[4] = { 0, 1, 0, 1 };

		[e setFragmentBytes:colour length:sizeof(colour) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	};

	if (!ours_ready(t)) {
		return;
	}
	if ([g_ours newFunctionWithName:@"v_clip1"] == nil) {
		[t skip:@"this alioth-tests.metallib has no v_clip1 (devtools v3 has it)"];
		return;
	}
	if (!render_ours(@"v_clip1", @"f_solid", MTLClearColorMake(0, 0, 0, 1), nil, nil, draw, px, &problem)) {
		[t fail:@"one distance: %@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			if (!near_middle(x)) {
				wrong1 += !px_near(px + (y * SIDE + x) * 4, 0, x >= SIDE / 2 ? 255 : 0, 0, 255, 1);
			}
		}
	}
	NSString *left = px_text(px, 8, SIDE / 2), *right = px_text(px, SIDE - 8, SIDE / 2);
	if (!render_ours(@"v_clip2", @"f_solid", MTLClearColorMake(0, 0, 0, 1), nil, nil, draw, px, &problem)) {
		[t fail:@"two distances: %@ (one distance: %u pixels wrong)", problem, wrong1];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			if (!near_middle(x) && !near_middle(y)) {
				BOOL in = x >= SIDE / 2 && y < SIDE / 2;

				wrong2 += !px_near(px + (y * SIDE + x) * 4, 0, in ? 255 : 0, 0, 255, 1);
			}
		}
	}
	if (wrong1 == 0 && wrong2 == 0) {
		[t pass:@"[1]: green on the right half only; [2]: the top right quarter only"];
	} else {
		[t fail:@"[1]: %u pixels wrong (left %@, right %@); [2]: %u wrong (top right %@, bottom left %@)", wrong1, left,
		    right, wrong2, px_text(px, SIDE - 8, 8), px_text(px, 8, SIDE - 8)];
	}
}

/*
 * cull mode and winding: a red triangle on the left whose corners run counter-clockwise (Metal's y up) and a green
 * one on the right running clockwise, front faces counter-clockwise. Culling back faces keeps the red one only;
 * culling front faces the green one only. (Metal's winding is GL's sense: a mesh wound counter-clockwise, drawn with
 * counter-clockwise front faces and back faces culled, is what Apple's own samples draw.)
 */
static void
test_metal_cull(MetalTest *t)
{
	static unsigned char px[2][SIDE * SIDE * 4];
	NSString *problem = nil;
	const NSUInteger modes[2] = { MTLCullModeBack, MTLCullModeFront };

	if (!ours_ready(t)) {
		return;
	}
	for (unsigned m = 0; m < 2; m++) {
		const NSUInteger mode = modes[m];

		if (!render_ours(@"v_colored", @"f_color", MTLClearColorMake(0, 0, 1, 1), nil, nil,
		    ^(id<MTLRenderCommandEncoder> e) {
			    const float v[6][8] = {
				    /* left, counter-clockwise: bottom left, bottom right, top */
				    { -0.9f, -0.5f, 0, 1, 1, 0, 0, 1 }, { -0.1f, -0.5f, 0, 1, 1, 0, 0, 1 },
				    { -0.5f, 0.5f, 0, 1, 1, 0, 0, 1 },
				    /* right, clockwise: bottom left, top, bottom right */
				    { 0.1f, -0.5f, 0, 1, 0, 1, 0, 1 }, { 0.5f, 0.5f, 0, 1, 0, 1, 0, 1 },
				    { 0.9f, -0.5f, 0, 1, 0, 1, 0, 1 },
			    };

			    [e setFrontFacingWinding:MTLWindingCounterClockwise];
			    [e setCullMode:mode];
			    [e setVertexBytes:v length:sizeof(v) atIndex:0];
			    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		    }, px[m], &problem)) {
			[t fail:@"%@", problem];
			return;
		}
	}
	/* (BGRA; the triangles' middles at (16, 37) and (48, 37)) */
	BOOL back_ok = px_near(px[0] + (37 * SIDE + 16) * 4, 0, 0, 255, 255, 1) &&
	    px_near(px[0] + (37 * SIDE + 48) * 4, 255, 0, 0, 255, 1);
	BOOL front_ok = px_near(px[1] + (37 * SIDE + 16) * 4, 255, 0, 0, 255, 1) &&
	    px_near(px[1] + (37 * SIDE + 48) * 4, 0, 255, 0, 255, 1);

	if (back_ok && front_ok) {
		[t pass:@"back faces culled: the red (counter-clockwise) kept; front faces culled: the green kept"];
	} else {
		[t fail:@"cull back: left %@ right %@ (red, blue wanted); cull front: left %@ right %@ (blue, green wanted)",
		    px_text(px[0], 16, 37), px_text(px[0], 48, 37), px_text(px[1], 16, 37), px_text(px[1], 48, 37)];
	}
}

/* blend colour: white blended with factor BlendColor against zero, so the target is the encoder's blend colour */
static void
test_metal_blendcolor(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	if (!render_ours(@"v_fullscreen", @"f_solid", MTLClearColorMake(0, 0, 0, 1), ^(MTLRenderPipelineDescriptor *p) {
		    p.colorAttachments[0].blendingEnabled = YES;
		    p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorBlendColor;
		    p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorZero;
		    p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorBlendAlpha;
		    p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorZero;
	    }, nil, ^(id<MTLRenderCommandEncoder> e) {
		    const float white[4] = { 1, 1, 1, 1 };

		    [e setBlendColorRed:0.25f green:0.5f blue:0.75f alpha:1.0f];
		    [e setFragmentBytes:white length:sizeof(white) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned i = 0; i < SIDE * SIDE; i++) {
		wrong += !px_near(px + i * 4, 191, 128, 64, 255, 2);
	}
	if (wrong == 0) {
		[t pass:@"every pixel the blend colour, B G R A 191 128 64 255"];
	} else {
		[t fail:@"%u pixels wrong; %@ (B G R A 191 128 64 255 wanted)", wrong, px_text(px, SIDE / 2, SIDE / 2)];
	}
}

/* indirect: the full-screen triangle drawn from MTLDrawPrimitivesIndirectArguments in a buffer, green; then a red
   one whose arguments say no instances, which must draw nothing */
static void
test_metal_indirect(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	NSString *problem = nil;
	unsigned wrong = 0;
	const uint32_t args[8] = { 3, 1, 0, 0, /* (none:) */ 3, 0, 0, 0 };
	id<MTLBuffer> buffer;

	if (!ours_ready(t)) {
		return;
	}
	buffer = [g_device newBufferWithBytes:args length:sizeof(args) options:MTLResourceStorageModeShared];
	if (!render_ours(@"v_fullscreen", @"f_solid", MTLClearColorMake(0, 0, 0, 1), nil, nil,
	    ^(id<MTLRenderCommandEncoder> e) {
		    const float green[4] = { 0, 1, 0, 1 }, red[4] = { 1, 0, 0, 1 };

		    [e setFragmentBytes:green length:sizeof(green) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:buffer indirectBufferOffset:0];
		    [e setFragmentBytes:red length:sizeof(red) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:buffer indirectBufferOffset:16];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned i = 0; i < SIDE * SIDE; i++) {
		wrong += !px_near(px + i * 4, 0, 255, 0, 255, 1);
	}
	if (wrong == 0) {
		[t pass:@"green everywhere from the buffer's arguments; the no-instances draw drew nothing"];
	} else {
		[t fail:@"%u pixels wrong; %@ (green wanted)", wrong, px_text(px, SIDE / 2, SIDE / 2)];
	}
}

static BOOL dispatch_ours(id<MTLFunction> function, NSUInteger n, NSUInteger group,
    void (^bind)(id<MTLComputeCommandEncoder>), NSString **problem);    /* (with the compute tests, below) */

/* heap: a buffer from an MTLHeap, written by k_iota and read back */
static void
test_metal_heap(MetalTest *t)
{
	MTLHeapDescriptor *d = [MTLHeapDescriptor new];
	id<MTLHeap> heap;
	id<MTLBuffer> buffer;
	NSString *problem = nil;
	unsigned wrong = 0;
	const uint32_t *v;

	if (!ours_ready(t)) {
		return;
	}
	d.size = 1 << 20;
	d.storageMode = MTLStorageModeShared;
	if ((heap = [g_device newHeapWithDescriptor:d]) == nil) {
		[t fail:@"-newHeapWithDescriptor: gave nil"];
		return;
	}
	if ((buffer = [heap newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared]) == nil) {
		[t fail:@"the heap gave no buffer"];
		return;
	}
	memset(buffer.contents, 0xff, 256 * 4);
	if (!dispatch_ours([g_ours newFunctionWithName:@"k_iota"], 256, 64, ^(id<MTLComputeCommandEncoder> e) {
		    [e useHeap:heap];
		    [e setBuffer:buffer offset:0 atIndex:0];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	v = buffer.contents;
	for (unsigned i = 0; i < 256; i++) {
		wrong += v[i] != 3 * i + 1;
	}
	if (wrong == 0) {
		[t pass:@"a buffer of a %lu KB heap written on the GPU, every value right (heap used %lu bytes)",
		    (unsigned long)(heap.size >> 10), (unsigned long)heap.usedSize];
	} else {
		[t fail:@"%u of 256 wrong; d[1] %u (wanted 4)", wrong, v[1]];
	}
}

/*
 * Indirect dispatch: k_iota (d[i] = 3i + 1) in groups of 64 with the grid in a buffer (on the K40 port until 11-09 it was
 * dropped). A grid of 2 the processor wrote at offset 16 of one buffer, and a grid of 3 copied into another by a blit
 * earlier in the same command buffer -- read at -commit only after the GPU's copy -- must write exactly 128 and 192
 * values; the rest keeps its 0xffffffff.
 */
static void
test_metal_indirect_dispatch(MetalTest *t)
{
	id<MTLFunction> function;
	id<MTLComputePipelineState> pipeline;
	id<MTLBuffer> out1, out2, args1, args2, source;
	id<MTLCommandBuffer> buffer;
	id<MTLBlitCommandEncoder> blit;
	id<MTLComputeCommandEncoder> compute;
	NSString *problem = nil;
	NSError *error = nil;
	unsigned wrong1 = 0, wrong2 = 0;
	uint32_t *a;
	const uint32_t *v1, *v2;

	if (!ours_ready(t)) {
		return;
	}
	if ((function = [g_ours newFunctionWithName:@"k_iota"]) == nil ||
	    (pipeline = [g_device newComputePipelineStateWithFunction:function error:&error]) == nil) {
		[t fail:@"no k_iota pipeline: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	out1 = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
	out2 = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
	args1 = [g_device newBufferWithLength:64 options:MTLResourceStorageModeShared];
	args2 = [g_device newBufferWithLength:64 options:MTLResourceStorageModeShared];
	source = [g_device newBufferWithLength:64 options:MTLResourceStorageModeShared];
	memset(out1.contents, 0xff, 256 * 4);
	memset(out2.contents, 0xff, 256 * 4);
	memset(args2.contents, 0, 64);
	a = args1.contents;
	a[4] = 2;
	a[5] = 1;
	a[6] = 1;
	a = source.contents;
	a[0] = 3;
	a[1] = 1;
	a[2] = 1;

	buffer = [[g_device newCommandQueue] commandBuffer];
	blit = [buffer blitCommandEncoder];
	[blit copyFromBuffer:source sourceOffset:0 toBuffer:args2 destinationOffset:0 size:12];
	[blit endEncoding];
	compute = [buffer computeCommandEncoder];
	[compute setComputePipelineState:pipeline];
	[compute setBuffer:out1 offset:0 atIndex:0];
	[compute dispatchThreadgroupsWithIndirectBuffer:args1 indirectBufferOffset:16
				  threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[compute setBuffer:out2 offset:0 atIndex:0];
	[compute dispatchThreadgroupsWithIndirectBuffer:args2 indirectBufferOffset:0
				  threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[compute endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	v1 = out1.contents;
	v2 = out2.contents;
	for (unsigned i = 0; i < 256; i++) {
		wrong1 += v1[i] != (i < 128 ? 3 * i + 1 : 0xffffffffu);
		wrong2 += v2[i] != (i < 192 ? 3 * i + 1 : 0xffffffffu);
	}
	if (wrong1 == 0 && wrong2 == 0) {
		[t pass:@"a grid of 2 groups from the processor and one of 3 a blit had just written: 128 and 192 values, no more"];
	} else {
		[t fail:@"%u and %u of 256 wrong (d1[0] %#x, d1[128] %#x; d2[0] %#x, d2[191] %#x, d2[192] %#x)", wrong1, wrong2, v1[0],
		    v1[128], v2[0], v2[191], v2[192]];
	}
}

/*
 * occlusion: visibility results (setVisibilityResultMode:offset:). Counting at offset 0 over two triangles that cover
 * the target once between them (summed: SIDE x SIDE samples, one per pixel), a triangle wholly behind the first one
 * counted at offset 8 (0), a Boolean query at offset 16 over a visible one (1), offset 24 never enabled (left as it
 * was filled). An engine's occlusion culling reads exactly these.
 */
static void
test_metal_occlusion(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
	    width:SIDE height:SIDE mipmapped:NO];
	MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
	__block id<MTLDepthStencilState> state;
	id<MTLTexture> depth;
	id<MTLBuffer> results;
	NSString *problem = nil;

	if (!ours_ready(t)) {
		return;
	}
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	ds.depthCompareFunction = MTLCompareFunctionLess;
	ds.depthWriteEnabled = YES;
	depth = [g_device newTextureWithDescriptor:d];
	state = [g_device newDepthStencilStateWithDescriptor:ds];
	results = [g_device newBufferWithLength:32 options:MTLResourceStorageModeShared];
	if (depth == nil || state == nil || results == nil) {
		[t fail:@"%@", depth == nil ? @"no Depth32Float texture" : state == nil ? @"no depth/stencil state" : @"no buffer"];
		return;
	}
	memset(results.contents, 0xEE, 32);
	if (!render_ours(@"v_colored", @"f_color", MTLClearColorMake(0, 0, 0, 1), ^(MTLRenderPipelineDescriptor *p) {
		    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	    }, ^(MTLRenderPassDescriptor *pass) {
		    pass.depthAttachment.texture = depth;
		    pass.depthAttachment.loadAction = MTLLoadActionClear;
		    pass.depthAttachment.storeAction = MTLStoreActionDontCare;
		    pass.depthAttachment.clearDepth = 1.0;
		    pass.visibilityResultBuffer = results;
	    }, ^(id<MTLRenderCommandEncoder> e) {
		    /* lower left half at z 0.2; the same half again at z 0.8 (hidden); the upper right half at z 0.5, and at 0.3 */
		    const float lowerNear[3][8] = {
			    { -1, -1, 0.2f, 1, 1, 0, 0, 1 }, { 1, -1, 0.2f, 1, 1, 0, 0, 1 }, { -1, 1, 0.2f, 1, 1, 0, 0, 1 },
		    };
		    const float lowerFar[3][8] = {
			    { -1, -1, 0.8f, 1, 0, 0, 1, 1 }, { 1, -1, 0.8f, 1, 0, 0, 1, 1 }, { -1, 1, 0.8f, 1, 0, 0, 1, 1 },
		    };
		    const float upperMid[3][8] = {
			    { 1, -1, 0.5f, 1, 0, 1, 0, 1 }, { 1, 1, 0.5f, 1, 0, 1, 0, 1 }, { -1, 1, 0.5f, 1, 0, 1, 0, 1 },
		    };
		    const float upperNear[3][8] = {
			    { 1, -1, 0.3f, 1, 1, 1, 0, 1 }, { 1, 1, 0.3f, 1, 1, 1, 0, 1 }, { -1, 1, 0.3f, 1, 1, 1, 0, 1 },
		    };

		    [e setDepthStencilState:state];
		    [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
		    [e setVertexBytes:lowerNear length:sizeof(lowerNear) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
		    [e setVertexBytes:lowerFar length:sizeof(lowerFar) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    [e setVisibilityResultMode:MTLVisibilityResultModeBoolean offset:16];
		    [e setVertexBytes:upperMid length:sizeof(upperMid) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
		    [e setVertexBytes:upperNear length:sizeof(upperNear) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    [e setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint64_t *r = results.contents;
	BOOL ok = r[0] == SIDE * SIDE && r[1] == 0 && r[2] != 0 && r[3] == 0xEEEEEEEEEEEEEEEEull;

	if (ok) {
		[t pass:@"counted %llu samples (%u pixels, two halves summed), 0 hidden, Boolean %llu, the unused offset left alone",
		    r[0], SIDE * SIDE, r[2]];
	} else {
		[t fail:@"results %llu (want %u), %llu (want 0), %llu (want nonzero), %#llx (want 0xeeeeeeeeeeeeeeee, untouched)",
		    r[0], SIDE * SIDE, r[1], r[2], r[3]];
	}
}

/* depth: a near red triangle first, then a far blue one over the whole target -- red stays where both are */
static void
test_metal_depth(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
	    width:SIDE height:SIDE mipmapped:NO];
	MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
	__block id<MTLDepthStencilState> state;
	id<MTLTexture> depth;
	NSString *problem = nil;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	ds.depthCompareFunction = MTLCompareFunctionLess;
	ds.depthWriteEnabled = YES;
	if ((depth = [g_device newTextureWithDescriptor:d]) == nil || (state = [g_device newDepthStencilStateWithDescriptor:ds])
	    == nil) {
		[t fail:@"%@", depth == nil ? @"no Depth32Float texture" : @"no depth/stencil state"];
		return;
	}
	if (!render_ours(@"v_colored", @"f_color", MTLClearColorMake(0, 0, 0, 1), ^(MTLRenderPipelineDescriptor *p) {
		    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	    }, ^(MTLRenderPassDescriptor *pass) {
		    pass.depthAttachment.texture = depth;
		    pass.depthAttachment.loadAction = MTLLoadActionClear;
		    pass.depthAttachment.storeAction = MTLStoreActionDontCare;
		    pass.depthAttachment.clearDepth = 1.0;
	    }, ^(id<MTLRenderCommandEncoder> e) {
		    /* the lower left half at z 0.2, red; then a triangle over everything at z 0.8, blue */
		    const float nearer[3][8] = {
			    { -1, -1, 0.2f, 1, 1, 0, 0, 1 }, { 1, -1, 0.2f, 1, 1, 0, 0, 1 }, { -1, 1, 0.2f, 1, 1, 0, 0, 1 },
		    };
		    const float farther[3][8] = {
			    { -1, -1, 0.8f, 1, 0, 0, 1, 1 }, { 3, -1, 0.8f, 1, 0, 0, 1, 1 }, { -1, 3, 0.8f, 1, 0, 0, 1, 1 },
		    };

		    [e setDepthStencilState:state];
		    [e setVertexBytes:nearer length:sizeof(nearer) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    [e setVertexBytes:farther length:sizeof(farther) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			float cx = (x + 0.5f) / SIDE * 2 - 1, cy = 1 - (y + 0.5f) / SIDE * 2;

			if (fabsf(cx + cy) < 2.0f / SIDE) {
				continue;
			}
			wrong += !px_near(px + (y * SIDE + x) * 4, cx + cy < 0 ? 0 : 255, 0, cx + cy < 0 ? 255 : 0, 255, 1);
		}
	}
	if (wrong == 0) {
		[t pass:@"the nearer red half kept, the farther blue only where nothing nearer was"];
	} else {
		[t fail:@"%u pixels wrong; %@ (red wanted), %@ (blue wanted)", wrong, px_text(px, 8, SIDE - 8),
		    px_text(px, SIDE - 8, 8)];
	}
}

/* 4x multisampling resolved: the triangle's inside right, its edge between the two colours */
static void
test_metal_msaa(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:SIDE height:SIDE mipmapped:NO];
	id<MTLTexture> samples;
	NSString *problem = nil;
	unsigned wrong = 0, between = 0;

	if (!ours_ready(t)) {
		return;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t note:@"supportsTextureSampleCount:4 says NO; tried anyway"];
	}
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	if ((samples = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no 4x multisample texture"];
		return;
	}
	if (!render_ours(@"v_colored", @"f_color", MTLClearColorMake(0, 0, 0, 1), ^(MTLRenderPipelineDescriptor *p) {
		    p.rasterSampleCount = 4;
	    }, ^(MTLRenderPassDescriptor *pass) {
		    pass.colorAttachments[0].resolveTexture = pass.colorAttachments[0].texture;
		    pass.colorAttachments[0].texture = samples;
		    pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	    }, ^(id<MTLRenderCommandEncoder> e) {
		    const float v[3][8] = {
			    { -1, -1, 0, 1, 1, 1, 1, 1 }, { 1, -1, 0, 1, 1, 1, 1, 1 }, { -1, 1, 0, 1, 1, 1, 1, 1 },
		    };

		    [e setVertexBytes:v length:sizeof(v) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			float cx = (x + 0.5f) / SIDE * 2 - 1, cy = 1 - (y + 0.5f) / SIDE * 2;
			const unsigned char *p = px + (y * SIDE + x) * 4;

			if (fabsf(cx + cy) < 2.0f / SIDE) {
				between += p[0] > 16 && p[0] < 240;      /* (an edge pixel some samples cover: grey) */
				continue;
			}
			wrong += !px_near(p, cx + cy < 0 ? 255 : 0, cx + cy < 0 ? 255 : 0, cx + cy < 0 ? 255 : 0, 255, 1);
		}
	}
	if (wrong == 0 && between > 0) {
		[t pass:@"resolved: inside white, outside black, %u edge pixels grey", between];
	} else if (wrong == 0) {
		[t fail:@"inside and outside right but no edge pixel in between: not multisampled"];
	} else {
		[t fail:@"%u pixels wrong; %@, %@", wrong, px_text(px, 8, SIDE - 8), px_text(px, SIDE - 8, 8)];
	}
}

/*
 * msaa.memoryless: the 4x attachment MTLStorageModeMemoryless, as an engine on an Apple-family device makes it
 * (Flutter's Impeller): (a) a triangle resolved -- edges grey, inside white, outside black, as metal.msaa; (b) a pass
 * that only clears it and resolves -- the resolve texture the clear colour everywhere.
 */
static void
test_metal_msaa_memoryless(MetalTest *t)
{
	static unsigned char px[SIDE * SIDE * 4];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:SIDE height:SIDE mipmapped:NO];
	id<MTLTexture> samples;
	NSString *problem = nil;
	unsigned wrong = 0, between = 0;

	if (!ours_ready(t)) {
		return;
	}
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModeMemoryless;
	if ((samples = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no memoryless 4x multisample texture"];
		return;
	}
	if (!render_ours(@"v_colored", @"f_color", MTLClearColorMake(0, 0, 0, 1), ^(MTLRenderPipelineDescriptor *p) {
		    p.rasterSampleCount = 4;
	    }, ^(MTLRenderPassDescriptor *pass) {
		    pass.colorAttachments[0].resolveTexture = pass.colorAttachments[0].texture;
		    pass.colorAttachments[0].texture = samples;
		    pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	    }, ^(id<MTLRenderCommandEncoder> e) {
		    const float v[3][8] = {
			    { -1, -1, 0, 1, 1, 1, 1, 1 }, { 1, -1, 0, 1, 1, 1, 1, 1 }, { -1, 1, 0, 1, 1, 1, 1, 1 },
		    };

		    [e setVertexBytes:v length:sizeof(v) atIndex:0];
		    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    }, px, &problem)) {
		[t fail:@"drawn: %@", problem];
		return;
	}
	for (unsigned y = 0; y < SIDE; y++) {
		for (unsigned x = 0; x < SIDE; x++) {
			float cx = (x + 0.5f) / SIDE * 2 - 1, cy = 1 - (y + 0.5f) / SIDE * 2;
			const unsigned char *p = px + (y * SIDE + x) * 4;

			if (fabsf(cx + cy) < 2.0f / SIDE) {
				between += p[0] > 16 && p[0] < 240;
				continue;
			}
			wrong += !px_near(p, cx + cy < 0 ? 255 : 0, cx + cy < 0 ? 255 : 0, cx + cy < 0 ? 255 : 0, 255, 1);
		}
	}
	if (wrong != 0 || between == 0) {
		[t fail:@"drawn: %u pixels wrong, %u edge pixels grey; %@, %@", wrong, between, px_text(px, 8, SIDE - 8),
		    px_text(px, SIDE - 8, 8)];
		return;
	}
	/* (b) a pass of the same memoryless attachment that clears, draws nothing and resolves */
	if (!render_ours(@"v_colored", @"f_color", MTLClearColorMake(0.0, 0.5, 1.0, 1), ^(MTLRenderPipelineDescriptor *p) {
		    p.rasterSampleCount = 4;
	    }, ^(MTLRenderPassDescriptor *pass) {
		    pass.colorAttachments[0].resolveTexture = pass.colorAttachments[0].texture;
		    pass.colorAttachments[0].texture = samples;
		    pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	    }, ^(id<MTLRenderCommandEncoder> e) {
		    (void)e;
	    }, px, &problem)) {
		[t fail:@"cleared: %@", problem];
		return;
	}
	wrong = 0;
	for (unsigned i = 0; i < SIDE * SIDE; i++) {
		wrong += !px_near(px + i * 4, 255, 128, 0, 255, 2);
	}
	if (wrong == 0) {
		[t pass:@"resolved from a memoryless 4x attachment: %u edge pixels grey; a clear-only pass resolved its colour", between];
	} else {
		[t fail:@"cleared: %u pixels not the clear colour; %@", wrong, px_text(px, SIDE / 2, SIDE / 2)];
	}
}

/*
 * msaa.drawable: a 4x pass resolved INTO a CAMetalLayer's drawable (an IOSurface), as Flutter's Impeller draws its
 * screen -- a white lower-left triangle on black, presented, then the drawable read back at a point inside, one
 * outside and one on the diagonal (grey: multisampled). On the K40 port a resolve in the GPU's tiles into such a
 * surface left Flutter's screen black (11-16); this says whether the application's own view of it is right.
 */
static void
test_metal_msaa_drawable(MetalTest *t)
{
	CAMetalLayer *layer;
	id<CAMetalDrawable> drawable;
	id<MTLTexture> samples;
	id<MTLRenderPipelineState> pipeline;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	NSError *error = nil;
	unsigned char in[4], out[4], edge[4];

	if (!ours_ready(t)) {
		return;
	}
	if (g_stage == nil) {
		[t skip:@"nowhere on the screen to put a layer"];
		return;
	}
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.framebufferOnly = NO;
	layer.frame = g_stage.bounds;
	layer.contentsScale = UIScreen.mainScreen.scale;
	layer.drawableSize = CGSizeMake(g_stage.bounds.size.width * layer.contentsScale,
	    g_stage.bounds.size.height * layer.contentsScale);
	[g_stage.layer addSublayer:layer];
	if ((drawable = [layer nextDrawable]) == nil) {
		[t fail:@"the layer gave no drawable"];
		return;
	}
	NSUInteger W = drawable.texture.width, H = drawable.texture.height;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W
	    height:H mipmapped:NO];

	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	p.vertexFunction = [g_ours newFunctionWithName:@"v_colored"];
	p.fragmentFunction = [g_ours newFunctionWithName:@"f_color"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.rasterSampleCount = 4;
	if ((samples = [g_device newTextureWithDescriptor:d]) == nil ||
	    (pipeline = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"%@", samples == nil ? @"no 4x texture of the drawable's size" :
		    [NSString stringWithFormat:@"no pipeline: %@", error.localizedDescription]];
		[layer removeFromSuperlayer];
		return;
	}
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

	pass.colorAttachments[0].texture = samples;
	pass.colorAttachments[0].resolveTexture = drawable.texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];
	const float v[3][8] = { { -1, -1, 0, 1, 1, 1, 1, 1 }, { 1, -1, 0, 1, 1, 1, 1, 1 }, { -1, 1, 0, 1, 1, 1, 1, 1 } };

	[e setRenderPipelineState:pipeline];
	[e setVertexBytes:v length:sizeof(v) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[buffer presentDrawable:drawable];
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		[t fail:@"the command buffer ended with status %ld: %@", (long)buffer.status, buffer.error.localizedDescription];
		[layer removeFromSuperlayer];
		return;
	}
	/* inside: a quarter from the lower left; outside: a quarter from the upper right; the diagonal: the middle row's
	 * pixel where x + y crosses it (rows from the top) */
	[drawable.texture getBytes:in bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 4, H * 3 / 4, 1, 1) mipmapLevel:0];
	[drawable.texture getBytes:out bytesPerRow:4 fromRegion:MTLRegionMake2D(W * 3 / 4, H / 4, 1, 1) mipmapLevel:0];
	unsigned grey = 0;

	/* (the triangle's long edge runs from the top left (-1, 1) to the bottom right (1, -1): rows from the top, y = x H / W;
	 * a pixel on either side of it, so that one the edge crosses is met) */
	for (NSUInteger x = 1; x + 1 < W && grey == 0; x++) {
		NSUInteger y = x * H / W;

		for (NSUInteger dy = 0; dy < 3 && grey == 0 && y + dy >= 1 && y + dy - 1 < H; dy++) {
			[drawable.texture getBytes:edge bytesPerRow:4 fromRegion:MTLRegionMake2D(x, y + dy - 1, 1, 1)
				       mipmapLevel:0];
			grey += edge[0] > 16 && edge[0] < 240;
		}
	}
	BOOL ok = px_near(in, 255, 255, 255, 255, 1) && px_near(out, 0, 0, 0, 255, 1);

	if (ok) {
		[t pass:@"a 4x pass resolved into the drawable (%lux%lu): inside white, outside black%@", (unsigned long)W,
		    (unsigned long)H, grey ? @", the edge grey" : @" (no grey pixel found on the edge)"];
	} else {
		[t fail:@"read back inside B G R A %u %u %u %u (want white), outside %u %u %u %u (want black)", in[0], in[1],
		    in[2], in[3], out[0], out[1], out[2], out[3]];
	}
	[layer removeFromSuperlayer];
}

/*
 * msaa.screen: Flutter's on-screen pass in shape -- a drawable of the screen's own size, a memoryless 4x BGRA8 attachment
 * cleared and resolved into it, a memoryless 4x Depth32Float_Stencil8 cleared and not stored (Impeller's frame) -- a
 * white lower-left triangle on black, presented, read back, and LEFT UP in the square left of the orange triangle's.
 * On the K40 port the GPU's tile resolve into such a surface left Flutter's screen black while Flutter's own
 * read-backs were right (11-16): this square on a screenshot says whether the picture reaches the screen.
 */
static void
test_metal_msaa_screen(MetalTest *t)
{
	static UIView *stage;
	static CAMetalLayer *kept;
	CAMetalLayer *layer;
	id<CAMetalDrawable> drawable;
	id<MTLTexture> samples, depth;
	id<MTLRenderPipelineState> pipeline;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	NSError *error = nil;
	unsigned char in[4], out[4], edge[4];

	if (!ours_ready(t)) {
		return;
	}
	if (g_stage == nil) {
		[t skip:@"nowhere on the screen to put a layer"];
		return;
	}
	if (stage == nil) {
		CGRect f = g_stage.frame;

		stage = [[UIView alloc] initWithFrame:CGRectMake(f.origin.x - f.size.width - 16, f.origin.y + f.size.height + 16,
		    f.size.width, f.size.height)];
		stage.backgroundColor = UIColor.blackColor;
		stage.userInteractionEnabled = NO;
		[g_stage.superview addSubview:stage];
	}
	[kept removeFromSuperlayer];
	kept = nil;
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.framebufferOnly = NO;
	layer.frame = stage.bounds;
	layer.contentsScale = UIScreen.mainScreen.scale;
	layer.drawableSize = UIScreen.mainScreen.nativeBounds.size;
	[stage.layer addSublayer:layer];
	if ((drawable = [layer nextDrawable]) == nil) {
		[t fail:@"the layer gave no drawable"];
		[layer removeFromSuperlayer];
		return;
	}
	NSUInteger W = drawable.texture.width, H = drawable.texture.height;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W
	    height:H mipmapped:NO];

	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModeMemoryless;
	samples = [g_device newTextureWithDescriptor:d];
	d.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	depth = [g_device newTextureWithDescriptor:d];
	p.vertexFunction = [g_ours newFunctionWithName:@"v_colored"];
	p.fragmentFunction = [g_ours newFunctionWithName:@"f_color"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.rasterSampleCount = 4;
	if (samples == nil || depth == nil ||
	    (pipeline = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"%@", samples == nil || depth == nil ? @"no memoryless 4x textures of the drawable's size" :
		    [NSString stringWithFormat:@"no pipeline: %@", error.localizedDescription]];
		[layer removeFromSuperlayer];
		return;
	}
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

	pass.colorAttachments[0].texture = samples;
	pass.colorAttachments[0].resolveTexture = drawable.texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	pass.depthAttachment.texture = depth;
	pass.depthAttachment.loadAction = MTLLoadActionClear;
	pass.depthAttachment.storeAction = MTLStoreActionDontCare;
	pass.stencilAttachment.texture = depth;
	pass.stencilAttachment.loadAction = MTLLoadActionClear;
	pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
	id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];
	const float v[3][8] = { { -1, -1, 0, 1, 1, 1, 1, 1 }, { 1, -1, 0, 1, 1, 1, 1, 1 }, { -1, 1, 0, 1, 1, 1, 1, 1 } };

	[e setRenderPipelineState:pipeline];
	[e setVertexBytes:v length:sizeof(v) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[buffer presentDrawable:drawable];
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		[t fail:@"the command buffer ended with status %ld: %@", (long)buffer.status, buffer.error.localizedDescription];
		[layer removeFromSuperlayer];
		return;
	}
	kept = layer;
	[drawable.texture getBytes:in bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 4, H * 3 / 4, 1, 1) mipmapLevel:0];
	[drawable.texture getBytes:out bytesPerRow:4 fromRegion:MTLRegionMake2D(W * 3 / 4, H / 4, 1, 1) mipmapLevel:0];
	unsigned grey = 0;

	for (NSUInteger x = 1; x + 1 < W && grey == 0; x++) {
		NSUInteger y = x * H / W;

		for (NSUInteger dy = 0; dy < 3 && grey == 0 && y + dy >= 1 && y + dy - 1 < H; dy++) {
			[drawable.texture getBytes:edge bytesPerRow:4 fromRegion:MTLRegionMake2D(x, y + dy - 1, 1, 1)
				       mipmapLevel:0];
			grey += edge[0] > 16 && edge[0] < 240;
		}
	}
	BOOL ok = px_near(in, 255, 255, 255, 255, 1) && px_near(out, 0, 0, 0, 255, 1);

	if (ok) {
		[t pass:@"a %lux%lu drawable, 4x colour + 4x depth/stencil (memoryless) resolved into it: inside white, outside "
		    "black%@; left up beside the orange triangle", (unsigned long)W, (unsigned long)H,
		    grey ? @", the edge grey" : @" (no grey pixel found on the edge)"];
	} else {
		[t fail:@"%lux%lu: read back inside B G R A %u %u %u %u (want white), outside %u %u %u %u (want black)",
		    (unsigned long)W, (unsigned long)H, in[0], in[1], in[2], in[3], out[0], out[1], out[2], out[3]];
	}
}

/*
 * msaa.many / msaa.many.screen: Flutter's on-screen pass in WORK, not just shape -- a memoryless 4x BGRA8 + 4x
 * Depth32Float_Stencil8 pass of the screen's size, cleared, a stencil clip written over the left half with no colour,
 * then 400 small quads (a 20 x 20 grid, each its own -setVertexBytes: and draw, like Impeller's) drawn where the
 * stencil is 1, resolved into a one-sample texture -- an ordinary one (msaa.many) or a drawable (msaa.many.screen).
 * Read back: quads on the left in their own colours, those on the right not drawn. On the K40 port Flutter's 300-draw
 * pass resolved in the tiles came out all zero while a one-draw pass of the same shape was right (11-16).
 */
static NSString *
msaa_many_round(id<MTLTexture> target, id<CAMetalDrawable> drawable, unsigned *wrong)
{
	NSUInteger W = target.width, H = target.height;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W
	    height:H mipmapped:NO];
	id<MTLTexture> samples, depth;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> clip, cover;
	MTLDepthStencilDescriptor *sd = [MTLDepthStencilDescriptor new];
	MTLStencilDescriptor *st = [MTLStencilDescriptor new];
	id<MTLDepthStencilState> writes, tests;
	NSError *error = nil;

	*wrong = 0;
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModeMemoryless;
	samples = [g_device newTextureWithDescriptor:d];
	d.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	depth = [g_device newTextureWithDescriptor:d];
	if (samples == nil || depth == nil) {
		return @"no memoryless 4x textures of the target's size";
	}
	p.vertexFunction = [g_ours newFunctionWithName:@"v_colored"];
	p.fragmentFunction = [g_ours newFunctionWithName:@"f_color"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.rasterSampleCount = 4;
	if ((cover = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		return [NSString stringWithFormat:@"no pipeline: %@", error.localizedDescription];
	}
	p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
	if ((clip = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		return [NSString stringWithFormat:@"no clip pipeline: %@", error.localizedDescription];
	}
	st.stencilCompareFunction = MTLCompareFunctionAlways;
	st.depthStencilPassOperation = MTLStencilOperationReplace;
	sd.frontFaceStencil = st;
	sd.backFaceStencil = st;
	writes = [g_device newDepthStencilStateWithDescriptor:sd];
	st = [MTLStencilDescriptor new];
	st.stencilCompareFunction = MTLCompareFunctionEqual;
	sd.frontFaceStencil = st;
	sd.backFaceStencil = st;
	tests = [g_device newDepthStencilStateWithDescriptor:sd];

	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

	pass.colorAttachments[0].texture = samples;
	pass.colorAttachments[0].resolveTexture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	pass.depthAttachment.texture = depth;
	pass.depthAttachment.loadAction = MTLLoadActionClear;
	pass.depthAttachment.storeAction = MTLStoreActionDontCare;
	pass.stencilAttachment.texture = depth;
	pass.stencilAttachment.loadAction = MTLLoadActionClear;
	pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
	pass.stencilAttachment.clearStencil = 0;
	id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];
	const float half[6][8] = { { -1, -1, 0, 1, 0, 0, 0, 1 }, { 0, -1, 0, 1, 0, 0, 0, 1 }, { -1, 1, 0, 1, 0, 0, 0, 1 },
	    { 0, -1, 0, 1, 0, 0, 0, 1 }, { 0, 1, 0, 1, 0, 0, 0, 1 }, { -1, 1, 0, 1, 0, 0, 0, 1 } };

	[e setRenderPipelineState:clip];
	[e setDepthStencilState:writes];
	[e setStencilReferenceValue:1];
	[e setVertexBytes:half length:sizeof(half) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e setRenderPipelineState:cover];
	[e setDepthStencilState:tests];
	for (unsigned gy = 0; gy < 20; gy++) {
		for (unsigned gx = 0; gx < 20; gx++) {
			float x0 = -1 + gx * 0.1f + 0.01f, x1 = -1 + (gx + 1) * 0.1f - 0.01f;
			float y0 = -1 + gy * 0.1f + 0.01f, y1 = -1 + (gy + 1) * 0.1f - 0.01f;
			float r = gx / 19.0f, g = gy / 19.0f;
			const float q[6][8] = { { x0, y0, 0, 1, r, g, 0.5f, 1 }, { x1, y0, 0, 1, r, g, 0.5f, 1 },
			    { x0, y1, 0, 1, r, g, 0.5f, 1 }, { x1, y0, 0, 1, r, g, 0.5f, 1 }, { x1, y1, 0, 1, r, g, 0.5f, 1 },
			    { x0, y1, 0, 1, r, g, 0.5f, 1 } };

			[e setVertexBytes:q length:sizeof(q) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		}
	}
	[e endEncoding];
	if (drawable != nil) {
		[buffer presentDrawable:drawable];
	}
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		return [NSString stringWithFormat:@"the command buffer ended with status %ld: %@", (long)buffer.status,
		    buffer.error.localizedDescription];
	}
	/* a quad's centre: x from the left, rows from the top (Metal's y up) */
	static const unsigned at[][2] = { { 2, 3 }, { 7, 15 }, { 9, 0 }, { 0, 19 }, { 12, 5 }, { 17, 18 }, { 10, 10 } };
	NSMutableString *seen = [NSMutableString string];

	for (unsigned k = 0; k < sizeof(at) / sizeof(at[0]); k++) {
		unsigned gx = at[k][0], gy = at[k][1];
		NSUInteger px = (NSUInteger)(((-1 + (gx + 0.5) * 0.1) + 1) / 2 * W);
		NSUInteger py = (NSUInteger)((1 - (-1 + (gy + 0.5) * 0.1)) / 2 * H);
		unsigned char b[4];
		BOOL left = gx < 10;
		unsigned wr = left ? (unsigned)lrintf(gx / 19.0f * 255) : 0, wg = left ? (unsigned)lrintf(gy / 19.0f * 255) : 0;
		unsigned wb = left ? 128 : 0;

		[target getBytes:b bytesPerRow:4 fromRegion:MTLRegionMake2D(px, py, 1, 1) mipmapLevel:0];
		if (!px_near(b, wb, wg, wr, 255, 3)) {
			(*wrong)++;
			[seen appendFormat:@" (%u,%u) B G R A %u %u %u %u, want %u %u %u 255;", gx, gy, b[0], b[1], b[2], b[3], wb, wg, wr];
		}
	}
	return [NSString stringWithFormat:@"%lux%lu, 1 clip + 400 draws: %u of %zu points wrong%@", (unsigned long)W,
	    (unsigned long)H, *wrong, sizeof(at) / sizeof(at[0]), seen];
}

/*
 * msaa.depth / msaa.depth.screen: the same pass with Impeller's other habits -- a vertex descriptor (float2 from
 * buffer 0), a uniform block per draw at buffer 1 (-setVertexBytes:), 16-bit indexed draws from an MTLBuffer, a DEPTH
 * clip (the left half written to depth 0.5 with no colour) and 400 quads at depth 0.6, all tested LessEqual with
 * depth writes, every other one alpha-blended -- so the right half shows the quads, the left the clear colour. On
 * the K40 port Flutter's pass resolved in the tiles was lost with freedreno's hardware binning on (round b17) and
 * drawn with it off (b18); the stencil-clipped msaa.many was right either way, and freedreno's binning pass culls
 * by LRZ, which only depth tests use.
 */
static NSString *const kDepthClipSource = @
	"#include <metal_stdlib>\n"
	"using namespace metal;\n"
	"struct DIn { float2 pos [[attribute(0)]]; };\n"
	"struct DFrame { float4 scale_offset; float4 color; float depth; };\n"
	"struct DOut { float4 pos [[position]]; float4 color; };\n"
	"vertex DOut d_vertex(DIn in [[stage_in]], constant DFrame &f [[buffer(1)]]) {\n"
	"  DOut o; o.pos = float4(in.pos * f.scale_offset.xy + f.scale_offset.zw, f.depth, 1.0); o.color = f.color; return o;\n"
	"}\n"
	"fragment float4 d_fragment(DOut in [[stage_in]]) { return in.color; }\n";

struct depth_frame {
	float scale_offset[4];
	float color[4];
	float depth;
	float pad[3];
};

static NSString *
msaa_depth_round(id<MTLTexture> target, id<CAMetalDrawable> drawable, unsigned *wrong)
{
	NSUInteger W = target.width, H = target.height;
	NSError *error = nil;
	id<MTLLibrary> lib;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W
	    height:H mipmapped:NO];
	id<MTLTexture> samples, depth;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	id<MTLRenderPipelineState> clip, opaque, blended;
	MTLDepthStencilDescriptor *sd = [MTLDepthStencilDescriptor new];
	id<MTLDepthStencilState> always, lequal;

	*wrong = 0;
	if ((lib = [g_device newLibraryWithSource:kDepthClipSource options:nil error:&error]) == nil) {
		return [NSString stringWithFormat:@"no library: %@", error.localizedDescription];
	}
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModeMemoryless;
	samples = [g_device newTextureWithDescriptor:d];
	d.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	depth = [g_device newTextureWithDescriptor:d];
	if (samples == nil || depth == nil) {
		return @"no memoryless 4x textures of the target's size";
	}
	vd.attributes[0].format = MTLVertexFormatFloat2;
	vd.attributes[0].offset = 0;
	vd.attributes[0].bufferIndex = 0;
	vd.layouts[0].stride = 8;
	p.vertexFunction = [lib newFunctionWithName:@"d_vertex"];
	p.fragmentFunction = [lib newFunctionWithName:@"d_fragment"];
	p.vertexDescriptor = vd;
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.rasterSampleCount = 4;
	if ((opaque = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		return [NSString stringWithFormat:@"no pipeline: %@", error.localizedDescription];
	}
	p.colorAttachments[0].blendingEnabled = YES;
	p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
	p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	if ((blended = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		return [NSString stringWithFormat:@"no blending pipeline: %@", error.localizedDescription];
	}
	p.colorAttachments[0].blendingEnabled = NO;
	p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
	if ((clip = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		return [NSString stringWithFormat:@"no clip pipeline: %@", error.localizedDescription];
	}
	sd.depthCompareFunction = MTLCompareFunctionAlways;
	sd.depthWriteEnabled = YES;
	always = [g_device newDepthStencilStateWithDescriptor:sd];
	sd.depthCompareFunction = MTLCompareFunctionLessEqual;
	lequal = [g_device newDepthStencilStateWithDescriptor:sd];

	const float quad[4][2] = { { 0, 0 }, { 1, 0 }, { 0, 1 }, { 1, 1 } };
	const uint16_t indices[6] = { 0, 1, 2, 2, 1, 3 };
	id<MTLBuffer> vertices = [g_device newBufferWithBytes:quad length:sizeof(quad) options:MTLResourceStorageModeShared];
	id<MTLBuffer> index = [g_device newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

	pass.colorAttachments[0].texture = samples;
	pass.colorAttachments[0].resolveTexture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	pass.depthAttachment.texture = depth;
	pass.depthAttachment.loadAction = MTLLoadActionClear;
	pass.depthAttachment.storeAction = MTLStoreActionDontCare;
	pass.depthAttachment.clearDepth = 1.0;
	pass.stencilAttachment.texture = depth;
	pass.stencilAttachment.loadAction = MTLLoadActionClear;
	pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
	id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];
	struct depth_frame f;

	[e setVertexBuffer:vertices offset:0 atIndex:0];
	/* the clip: the left half, x -1..0, depth 0.5, no colour */
	memset(&f, 0, sizeof(f));
	f.scale_offset[0] = 1, f.scale_offset[1] = 2, f.scale_offset[2] = -1, f.scale_offset[3] = -1;
	f.depth = 0.5f;
	/* (LessEqual like the quads: one depth direction for the whole pass keeps freedreno's LRZ valid, as Impeller's
	 * clips do; an Always would turn LRZ off and test nothing) */
	[e setRenderPipelineState:clip];
	[e setDepthStencilState:lequal];
	[e setVertexBytes:&f length:sizeof(f) atIndex:1];
	[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16 indexBuffer:index
	       indexBufferOffset:0];
	(void)always;
	for (unsigned gy = 0; gy < 20; gy++) {
		for (unsigned gx = 0; gx < 20; gx++) {
			memset(&f, 0, sizeof(f));
			f.scale_offset[0] = 0.08f, f.scale_offset[1] = 0.08f;
			f.scale_offset[2] = -1 + gx * 0.1f + 0.01f, f.scale_offset[3] = -1 + gy * 0.1f + 0.01f;
			f.color[0] = gx / 19.0f, f.color[1] = gy / 19.0f, f.color[2] = 0.5f, f.color[3] = 1;
			f.depth = 0.6f;
			[e setRenderPipelineState:(gx + gy) & 1 ? blended : opaque];
			[e setVertexBytes:&f length:sizeof(f) atIndex:1];
			[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16
				     indexBuffer:index indexBufferOffset:0];
		}
	}
	[e endEncoding];
	if (drawable != nil) {
		[buffer presentDrawable:drawable];
	}
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		return [NSString stringWithFormat:@"the command buffer ended with status %ld: %@", (long)buffer.status,
		    buffer.error.localizedDescription];
	}
	static const unsigned at[][2] = { { 2, 3 }, { 7, 15 }, { 9, 0 }, { 0, 19 }, { 12, 5 }, { 17, 18 }, { 10, 10 }, { 15, 1 } };
	NSMutableString *seen = [NSMutableString string];

	for (unsigned k = 0; k < sizeof(at) / sizeof(at[0]); k++) {
		unsigned gx = at[k][0], gy = at[k][1];
		NSUInteger px = (NSUInteger)(((-1 + (gx + 0.5) * 0.1) + 1) / 2 * W);
		NSUInteger py = (NSUInteger)((1 - (-1 + (gy + 0.5) * 0.1)) / 2 * H);
		unsigned char b[4];
		BOOL shown = gx >= 10;
		unsigned wr = shown ? (unsigned)lrintf(gx / 19.0f * 255) : 0, wg = shown ? (unsigned)lrintf(gy / 19.0f * 255) : 0;
		unsigned wb = shown ? 128 : 0;

		[target getBytes:b bytesPerRow:4 fromRegion:MTLRegionMake2D(px, py, 1, 1) mipmapLevel:0];
		if (!px_near(b, wb, wg, wr, 255, 3)) {
			(*wrong)++;
			[seen appendFormat:@" (%u,%u) B G R A %u %u %u %u, want %u %u %u 255;", gx, gy, b[0], b[1], b[2], b[3], wb, wg, wr];
		}
	}
	return [NSString stringWithFormat:@"%lux%lu, a depth clip + 400 indexed draws (half blended): %u of %zu points "
	    "wrong%@", (unsigned long)W, (unsigned long)H, *wrong, sizeof(at) / sizeof(at[0]), seen];
}

/*
 * msaa.chain / msaa.chain.screen: Flutter's frame as a chain in ONE command buffer -- an offscreen 4x pass resolved into
 * a 256x256 texture (a layer: red left half, green right half), then a screen-size 4x pass (+ 4x Depth32Float_Stencil8)
 * drawing 400 quads that each SAMPLE that layer, resolved into a texture or a drawable. Flutter's offscreen layers
 * came out right on the K40 port while its on-screen pass, which samples them, was lost with hardware binning on
 * (rounds b17-b20); nothing in msaa.many / msaa.depth read a texture written earlier in the same command buffer.
 */
static NSString *const kChainSource = @
	"#include <metal_stdlib>\n"
	"using namespace metal;\n"
	"struct CVert { float4 pos; float2 uv; float2 pad; };\n"
	"struct COut { float4 pos [[position]]; float2 uv; };\n"
	"vertex COut c_vertex(uint vid [[vertex_id]], constant CVert *v [[buffer(0)]]) {\n"
	"  COut o; o.pos = v[vid].pos; o.uv = v[vid].uv; return o;\n"
	"}\n"
	"fragment float4 c_sample(COut in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
	"  return t.sample(s, in.uv);\n"
	"}\n"
	"fragment float4 c_halves(COut in [[stage_in]]) {\n"
	"  return in.uv.x < 0.5 ? float4(1, 0, 0, 1) : float4(0, 1, 0, 1);\n"
	"}\n";

struct chain_vert {
	float pos[4];
	float uv[2];
	float pad[2];
};

static NSString *
msaa_chain_round(id<MTLTexture> target, id<CAMetalDrawable> drawable, unsigned *wrong)
{
	NSUInteger W = target.width, H = target.height;
	NSError *error = nil;
	id<MTLLibrary> lib;
	MTLTextureDescriptor *d;
	id<MTLTexture> layer, layerSamples, samples, depth;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> halves, sampled;
	MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
	id<MTLSamplerState> nearest;

	*wrong = 0;
	if ((lib = [g_device newLibraryWithSource:kChainSource options:nil error:&error]) == nil) {
		return [NSString stringWithFormat:@"no library: %@", error.localizedDescription];
	}
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:256 height:256 mipmapped:NO];
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModePrivate;
	layer = [g_device newTextureWithDescriptor:d];
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModeMemoryless;
	layerSamples = [g_device newTextureWithDescriptor:d];
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModeMemoryless;
	samples = [g_device newTextureWithDescriptor:d];
	d.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	depth = [g_device newTextureWithDescriptor:d];
	if (layer == nil || layerSamples == nil || samples == nil || depth == nil) {
		return @"no textures for the chain";
	}
	p.vertexFunction = [lib newFunctionWithName:@"c_vertex"];
	p.fragmentFunction = [lib newFunctionWithName:@"c_halves"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.rasterSampleCount = 4;
	if ((halves = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		return [NSString stringWithFormat:@"no layer pipeline: %@", error.localizedDescription];
	}
	p.fragmentFunction = [lib newFunctionWithName:@"c_sample"];
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.colorAttachments[0].blendingEnabled = YES;
	p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	if ((sampled = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		return [NSString stringWithFormat:@"no sampling pipeline: %@", error.localizedDescription];
	}
	sd.minFilter = MTLSamplerMinMagFilterNearest;
	sd.magFilter = MTLSamplerMinMagFilterNearest;
	nearest = [g_device newSamplerStateWithDescriptor:sd];

	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
	/* the layer: a full quad, red where u < 0.5, green beyond */
	MTLRenderPassDescriptor *lp = [MTLRenderPassDescriptor renderPassDescriptor];

	lp.colorAttachments[0].texture = layerSamples;
	lp.colorAttachments[0].resolveTexture = layer;
	lp.colorAttachments[0].loadAction = MTLLoadActionClear;
	lp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	lp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
	id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:lp];
	const struct chain_vert full[6] = { { { -1, -1, 0, 1 }, { 0, 1 } }, { { 1, -1, 0, 1 }, { 1, 1 } },
	    { { -1, 1, 0, 1 }, { 0, 0 } }, { { 1, -1, 0, 1 }, { 1, 1 } }, { { 1, 1, 0, 1 }, { 1, 0 } },
	    { { -1, 1, 0, 1 }, { 0, 0 } } };

	[e setRenderPipelineState:halves];
	[e setVertexBytes:full length:sizeof(full) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e endEncoding];

	/* the screen: 400 quads, each sampling the layer -- a quad in the left half of the grid the layer's left (red),
	 * in the right half its right (green) */
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

	pass.colorAttachments[0].texture = samples;
	pass.colorAttachments[0].resolveTexture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
	pass.depthAttachment.texture = depth;
	pass.depthAttachment.loadAction = MTLLoadActionClear;
	pass.depthAttachment.storeAction = MTLStoreActionDontCare;
	pass.stencilAttachment.texture = depth;
	pass.stencilAttachment.loadAction = MTLLoadActionClear;
	pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:sampled];
	[e setFragmentTexture:layer atIndex:0];
	[e setFragmentSamplerState:nearest atIndex:0];
	for (unsigned gy = 0; gy < 20; gy++) {
		for (unsigned gx = 0; gx < 20; gx++) {
			float x0 = -1 + gx * 0.1f + 0.01f, x1 = -1 + (gx + 1) * 0.1f - 0.01f;
			float y0 = -1 + gy * 0.1f + 0.01f, y1 = -1 + (gy + 1) * 0.1f - 0.01f;
			float u = gx < 10 ? 0.25f : 0.75f;
			const struct chain_vert q[6] = { { { x0, y0, 0, 1 }, { u, 0.5f } }, { { x1, y0, 0, 1 }, { u, 0.5f } },
			    { { x0, y1, 0, 1 }, { u, 0.5f } }, { { x1, y0, 0, 1 }, { u, 0.5f } }, { { x1, y1, 0, 1 }, { u, 0.5f } },
			    { { x0, y1, 0, 1 }, { u, 0.5f } } };

			[e setVertexBytes:q length:sizeof(q) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		}
	}
	[e endEncoding];
	if (drawable != nil) {
		[buffer presentDrawable:drawable];
	}
	[buffer commit];
	[buffer waitUntilCompleted];
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		return [NSString stringWithFormat:@"the command buffer ended with status %ld: %@", (long)buffer.status,
		    buffer.error.localizedDescription];
	}
	static const unsigned at[][2] = { { 2, 3 }, { 7, 15 }, { 9, 0 }, { 0, 19 }, { 12, 5 }, { 17, 18 }, { 10, 10 }, { 15, 1 } };
	NSMutableString *seen = [NSMutableString string];

	for (unsigned k = 0; k < sizeof(at) / sizeof(at[0]); k++) {
		unsigned gx = at[k][0], gy = at[k][1];
		NSUInteger px = (NSUInteger)(((-1 + (gx + 0.5) * 0.1) + 1) / 2 * W);
		NSUInteger py = (NSUInteger)((1 - (-1 + (gy + 0.5) * 0.1)) / 2 * H);
		unsigned char b[4];
		unsigned wr = gx < 10 ? 255 : 0, wg = gx < 10 ? 0 : 255;

		[target getBytes:b bytesPerRow:4 fromRegion:MTLRegionMake2D(px, py, 1, 1) mipmapLevel:0];
		if (!px_near(b, 0, wg, wr, 255, 3)) {
			(*wrong)++;
			[seen appendFormat:@" (%u,%u) B G R A %u %u %u %u, want 0 %u %u 255;", gx, gy, b[0], b[1], b[2], b[3], wg, wr];
		}
	}
	return [NSString stringWithFormat:@"%lux%lu, a 4x layer then 400 draws sampling it, one command buffer: %u of %zu "
	    "points wrong%@", (unsigned long)W, (unsigned long)H, *wrong, sizeof(at) / sizeof(at[0]), seen];
}

static void
test_metal_msaa_chain(MetalTest *t)
{
	CGSize size = UIScreen.mainScreen.nativeBounds.size;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:(NSUInteger)size.width height:(NSUInteger)size.height mipmapped:NO];
	id<MTLTexture> target;
	unsigned wrong;
	NSString *said;

	if (!ours_ready(t)) {
		return;
	}
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	if ((target = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no %gx%g texture", size.width, size.height];
		return;
	}
	said = msaa_chain_round(target, nil, &wrong);
	if (wrong == 0 && [said hasPrefix:@"no "] == NO && [said hasPrefix:@"the command"] == NO) {
		[t pass:@"into a texture: %@", said];
	} else {
		[t fail:@"into a texture: %@", said];
	}
}

static void
test_metal_msaa_chain_screen(MetalTest *t)
{
	CAMetalLayer *layer;
	id<CAMetalDrawable> drawable;
	unsigned wrong;
	NSString *said;

	if (!ours_ready(t)) {
		return;
	}
	if (g_stage == nil) {
		[t skip:@"nowhere on the screen to put a layer"];
		return;
	}
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.framebufferOnly = NO;
	layer.frame = g_stage.bounds;
	layer.contentsScale = UIScreen.mainScreen.scale;
	layer.drawableSize = UIScreen.mainScreen.nativeBounds.size;
	[g_stage.layer addSublayer:layer];
	if ((drawable = [layer nextDrawable]) == nil) {
		[t fail:@"the layer gave no drawable"];
		[layer removeFromSuperlayer];
		return;
	}
	said = msaa_chain_round(drawable.texture, drawable, &wrong);
	if (wrong == 0 && [said hasPrefix:@"no "] == NO && [said hasPrefix:@"the command"] == NO) {
		[t pass:@"into a drawable: %@", said];
	} else {
		[t fail:@"into a drawable: %@", said];
	}
	[layer removeFromSuperlayer];
}

/*
 * msaa.vsout: the shapes of Impeller's vertex stages (SPIRV-Cross output) under freedreno's hardware binning -- the
 * position LAST in the output struct after varyings, [[position, invariant]], and vertex data through a vertex
 * descriptor at buffer index 30 -- each drawn as a quad into a 512x512 texture through a memoryless 4x attachment
 * resolved in the tiles (GMEM with binning on the K40 port). On 11-16/17 every draw of Flutter's was lost under
 * binning (rounds b16-b31: the drawable and its 192x192 layers empty; drawn with metal_fd_debug=nobin) while these
 * tests' own simpler vertex stages were fine.
 */
static NSString *const kVsOutSource = @
	"#include <metal_stdlib>\n"
	"using namespace metal;\n"
	"struct FirstOut { float4 pos [[position]]; float4 color [[user(locn0)]]; };\n"
	"struct LastOut { float2 uv [[user(locn0)]]; float4 color [[user(locn1)]]; float4 pos [[position]]; };\n"
	"struct LastInvOut { float2 uv [[user(locn0)]]; float4 color [[user(locn1)]]; float4 pos [[position, invariant]]; };\n"
	"struct VIn30 { float2 pos [[attribute(0)]]; };\n"
	"vertex FirstOut vs_first(uint vid [[vertex_id]], constant float4 *v [[buffer(0)]]) {\n"
	"  FirstOut o; o.pos = v[vid]; o.color = float4(1, 0.5, 0.25, 1); return o; }\n"
	"vertex LastOut vs_last(uint vid [[vertex_id]], constant float4 *v [[buffer(0)]]) {\n"
	"  LastOut o; o.uv = v[vid].xy; o.color = float4(1, 0.5, 0.25, 1); o.pos = v[vid]; return o; }\n"
	"vertex LastInvOut vs_last_inv(uint vid [[vertex_id]], constant float4 *v [[buffer(0)]]) {\n"
	"  LastInvOut o; o.uv = v[vid].xy; o.color = float4(1, 0.5, 0.25, 1); o.pos = v[vid]; return o; }\n"
	"vertex LastInvOut vs_last_inv30(VIn30 in [[stage_in]], constant float4 &scale [[buffer(1)]]) {\n"
	"  LastInvOut o; o.uv = in.pos; o.color = float4(1, 0.5, 0.25, 1); o.pos = float4(in.pos * scale.xy, 0, 1); return o; }\n"
	"fragment float4 fs_first(FirstOut in [[stage_in]]) { return in.color; }\n"
	"fragment float4 fs_last(LastOut in [[stage_in]]) { return in.color; }\n"
	"fragment float4 fs_last_inv(LastInvOut in [[stage_in]]) { return in.color; }\n";

static void
test_metal_msaa_vsout(MetalTest *t)
{
	static const struct { const char *name, *vs, *fs; BOOL stream30; } kinds[] = {
		{ "position first", "vs_first", "fs_first", NO },
		{ "position last", "vs_last", "fs_last", NO },
		{ "position last, invariant", "vs_last_inv", "fs_last_inv", NO },
		{ "position last, invariant, stage_in at buffer 30", "vs_last_inv30", "fs_last_inv", YES },
	};
	NSError *error = nil;
	id<MTLLibrary> lib;
	NSMutableString *said = [NSMutableString string];
	unsigned bad = 0;

	if (!ours_ready(t)) {
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kVsOutSource options:nil error:&error]) == nil) {
		[t fail:@"no library: %@", error.localizedDescription];
		return;
	}
	for (size_t k = 0; k < sizeof(kinds) / sizeof(kinds[0]); k++) {
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		    width:512 height:512 mipmapped:NO];
		id<MTLTexture> target, samples;
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		id<MTLRenderPipelineState> pipeline;

		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		target = [g_device newTextureWithDescriptor:d];
		d.textureType = MTLTextureType2DMultisample;
		d.sampleCount = 4;
		d.usage = MTLTextureUsageRenderTarget;
		d.storageMode = MTLStorageModeMemoryless;
		samples = [g_device newTextureWithDescriptor:d];
		p.vertexFunction = [lib newFunctionWithName:@(kinds[k].vs)];
		p.fragmentFunction = [lib newFunctionWithName:@(kinds[k].fs)];
		p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		p.rasterSampleCount = 4;
		if (kinds[k].stream30) {
			MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];

			vd.attributes[0].format = MTLVertexFormatFloat2;
			vd.attributes[0].bufferIndex = 30;
			vd.layouts[30].stride = 8;
			p.vertexDescriptor = vd;
		}
		if (target == nil || samples == nil || p.vertexFunction == nil ||
		    (pipeline = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
			[said appendFormat:@" %s: no pipeline (%@);", kinds[k].name, error.localizedDescription ?: @"?"];
			bad++;
			continue;
		}
		id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

		pass.colorAttachments[0].texture = samples;
		pass.colorAttachments[0].resolveTexture = target;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
		pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
		id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];

		[e setRenderPipelineState:pipeline];
		if (kinds[k].stream30) {
			const float quad[6][2] = { { -1, -1 }, { 1, -1 }, { -1, 1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } };
			const float scale[4] = { 0.5f, 0.5f, 0, 0 };

			[e setVertexBytes:quad length:sizeof(quad) atIndex:30];
			[e setVertexBytes:scale length:sizeof(scale) atIndex:1];
		} else {
			const float quad[6][4] = { { -0.5f, -0.5f, 0, 1 }, { 0.5f, -0.5f, 0, 1 }, { -0.5f, 0.5f, 0, 1 },
			    { 0.5f, -0.5f, 0, 1 }, { 0.5f, 0.5f, 0, 1 }, { -0.5f, 0.5f, 0, 1 } };

			[e setVertexBytes:quad length:sizeof(quad) atIndex:0];
		}
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		[e endEncoding];
		[buffer commit];
		[buffer waitUntilCompleted];
		unsigned char in[4] = { 0 }, out[4] = { 0 };

		[target getBytes:in bytesPerRow:4 fromRegion:MTLRegionMake2D(256, 256, 1, 1) mipmapLevel:0];
		[target getBytes:out bytesPerRow:4 fromRegion:MTLRegionMake2D(20, 20, 1, 1) mipmapLevel:0];
		BOOL ok = buffer.status == MTLCommandBufferStatusCompleted && px_near(in, 64, 128, 255, 255, 3) &&
		    px_near(out, 0, 0, 0, 0, 0);

		if (!ok) {
			bad++;
		}
		[said appendFormat:@" %s: %s (centre B G R A %u %u %u %u);", kinds[k].name, ok ? "drawn" : "LOST", in[0], in[1],
		    in[2], in[3]];
	}
	if (bad == 0) {
		[t pass:@"a quad through a 4x pass resolved in the tiles, each vertex-stage shape:%@", said];
	} else {
		[t fail:@"%u of %zu vertex-stage shapes not drawn:%@", bad, sizeof(kinds) / sizeof(kinds[0]), said];
	}
}

static void
test_metal_msaa_depth(MetalTest *t)
{
	CGSize size = UIScreen.mainScreen.nativeBounds.size;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:(NSUInteger)size.width height:(NSUInteger)size.height mipmapped:NO];
	id<MTLTexture> target;
	unsigned wrong;
	NSString *said;

	if (!ours_ready(t)) {
		return;
	}
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	if ((target = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no %gx%g texture", size.width, size.height];
		return;
	}
	said = msaa_depth_round(target, nil, &wrong);
	if (wrong == 0 && [said hasPrefix:@"no "] == NO && [said hasPrefix:@"the command"] == NO) {
		[t pass:@"into a texture: %@", said];
	} else {
		[t fail:@"into a texture: %@", said];
	}
}

static void
test_metal_msaa_depth_screen(MetalTest *t)
{
	CAMetalLayer *layer;
	id<CAMetalDrawable> drawable;
	unsigned wrong;
	NSString *said;

	if (!ours_ready(t)) {
		return;
	}
	if (g_stage == nil) {
		[t skip:@"nowhere on the screen to put a layer"];
		return;
	}
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.framebufferOnly = NO;
	layer.frame = g_stage.bounds;
	layer.contentsScale = UIScreen.mainScreen.scale;
	layer.drawableSize = UIScreen.mainScreen.nativeBounds.size;
	[g_stage.layer addSublayer:layer];
	if ((drawable = [layer nextDrawable]) == nil) {
		[t fail:@"the layer gave no drawable"];
		[layer removeFromSuperlayer];
		return;
	}
	said = msaa_depth_round(drawable.texture, drawable, &wrong);
	if (wrong == 0 && [said hasPrefix:@"no "] == NO && [said hasPrefix:@"the command"] == NO) {
		[t pass:@"into a drawable: %@", said];
	} else {
		[t fail:@"into a drawable: %@", said];
	}
	[layer removeFromSuperlayer];
}

static void
test_metal_msaa_many(MetalTest *t)
{
	CGSize size = UIScreen.mainScreen.nativeBounds.size;
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:(NSUInteger)size.width height:(NSUInteger)size.height mipmapped:NO];
	id<MTLTexture> target;
	unsigned wrong;
	NSString *said;

	if (!ours_ready(t)) {
		return;
	}
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	if ((target = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no %gx%g texture", size.width, size.height];
		return;
	}
	said = msaa_many_round(target, nil, &wrong);
	if (wrong == 0 && [said hasPrefix:@"no "] == NO && [said hasPrefix:@"the command"] == NO) {
		[t pass:@"into a texture: %@", said];
	} else {
		[t fail:@"into a texture: %@", said];
	}
}

static void
test_metal_msaa_many_screen(MetalTest *t)
{
	CAMetalLayer *layer;
	id<CAMetalDrawable> drawable;
	unsigned wrong;
	NSString *said;

	if (!ours_ready(t)) {
		return;
	}
	if (g_stage == nil) {
		[t skip:@"nowhere on the screen to put a layer"];
		return;
	}
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.framebufferOnly = NO;
	layer.frame = g_stage.bounds;
	layer.contentsScale = UIScreen.mainScreen.scale;
	layer.drawableSize = UIScreen.mainScreen.nativeBounds.size;
	[g_stage.layer addSublayer:layer];
	if ((drawable = [layer nextDrawable]) == nil) {
		[t fail:@"the layer gave no drawable"];
		[layer removeFromSuperlayer];
		return;
	}
	said = msaa_many_round(drawable.texture, drawable, &wrong);
	if (wrong == 0 && [said hasPrefix:@"no "] == NO && [said hasPrefix:@"the command"] == NO) {
		[t pass:@"into a drawable: %@", said];
	} else {
		[t fail:@"into a drawable: %@", said];
	}
	[layer removeFromSuperlayer];
}

/* one compute dispatch of our kernel `name` over n threads in groups of `group`; `bind` sets its arguments */
static BOOL
dispatch_ours(id<MTLFunction> function, NSUInteger n, NSUInteger group, void (^bind)(id<MTLComputeCommandEncoder>),
    NSString **problem)
{
	NSError *error = nil;
	id<MTLComputePipelineState> pipeline;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> encoder;

	if (function == nil) {
		*problem = @"no function";
		return NO;
	}
	if ((pipeline = [g_device newComputePipelineStateWithFunction:function error:&error]) == nil) {
		*problem = [NSString stringWithFormat:@"no compute pipeline: %@", error.localizedDescription ?: @"nil, no error"];
		return NO;
	}
	buffer = [[g_device newCommandQueue] commandBuffer];
	if ((encoder = [buffer computeCommandEncoder]) == nil) {
		*problem = @"no compute encoder";
		return NO;
	}
	[encoder setComputePipelineState:pipeline];
	bind(encoder);
	[encoder dispatchThreadgroups:MTLSizeMake(n / group, 1, 1) threadsPerThreadgroup:MTLSizeMake(group, 1, 1)];
	[encoder endEncoding];
	return finish(buffer, problem);
}

/*
 * events: k_iota into a buffer, then -encodeSignalEvent:value:1 in the same command buffer. The value is not set
 * before the commit, a listener hears 1, and when it does the kernel's numbers are already in the buffer (what a
 * renderer that waits for an event before reusing its buffers relies on).
 */
static void
test_metal_event(MetalTest *t)
{
	id<MTLSharedEvent> event;
	id<MTLBuffer> d;
	id<MTLComputePipelineState> pipeline;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> encoder;
	MTLSharedEventListener *listener;
	NSError *error = nil;
	CFAbsoluteTime began;
	__block uint64_t heard = 0;
	__block unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	if ((event = [g_device newSharedEvent]) == nil) {
		[t fail:@"-newSharedEvent gave nil"];
		return;
	}
	if ((pipeline = [g_device newComputePipelineStateWithFunction:[g_ours newFunctionWithName:@"k_iota"]
	    error:&error]) == nil) {
		[t fail:@"no compute pipeline: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	d = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
	memset(d.contents, 0xff, 256 * 4);
	listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:dispatch_queue_create("metal.event", NULL)];
	if (listener == nil) {
		/* (Metal's own initialiser registers with the GPU's kernel service, and a port without that answers nil) */
		[t fail:@"MTLSharedEventListener -initWithDispatchQueue: gave nil"];
		return;
	}
	[event notifyListener:listener atValue:1 block:^(id<MTLSharedEvent> e, uint64_t value) {
		const uint32_t *v = d.contents;
		unsigned bad = 0;

		(void)e;
		for (unsigned i = 0; i < 256; i++) {
			bad += v[i] != 3 * i + 1;
		}
		wrong = bad;
		__atomic_store_n(&heard, value, __ATOMIC_RELEASE);
	}];
	buffer = [[g_device newCommandQueue] commandBuffer];
	encoder = [buffer computeCommandEncoder];
	[encoder setComputePipelineState:pipeline];
	[encoder setBuffer:d offset:0 atIndex:0];
	[encoder dispatchThreadgroups:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[encoder endEncoding];
	[buffer encodeSignalEvent:event value:1];
	if (event.signaledValue != 0) {
		[t fail:@"the value was %llu before the commit", (unsigned long long)event.signaledValue];
		return;
	}
	[buffer commit];
	began = CFAbsoluteTimeGetCurrent();
	while (__atomic_load_n(&heard, __ATOMIC_ACQUIRE) == 0 && CFAbsoluteTimeGetCurrent() - began < 2.0) {
		[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
	}
	if (__atomic_load_n(&heard, __ATOMIC_ACQUIRE) != 1) {
		[t fail:@"the listener heard %llu in 2 s (1 wanted); signaledValue %llu", (unsigned long long)heard,
		    (unsigned long long)event.signaledValue];
	} else if (wrong != 0) {
		[t fail:@"the listener heard 1 with %u of 256 values not yet written: set before the GPU was done", wrong];
	} else {
		[t pass:@"set after the commit, heard as 1 in %.1f ms, the kernel's 256 values already there",
		    (CFAbsoluteTimeGetCurrent() - began) * 1000];
	}
}

/* k_iota: d[i] = 3i + 1 over 256 threads, nothing in */
static void
test_metal_iota(MetalTest *t)
{
	id<MTLBuffer> d;
	NSString *problem = nil;
	unsigned wrong = 0;
	const uint32_t *v;

	if (!ours_ready(t)) {
		return;
	}
	d = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
	memset(d.contents, 0xff, 256 * 4);
	if (!dispatch_ours([g_ours newFunctionWithName:@"k_iota"], 256, 64, ^(id<MTLComputeCommandEncoder> e) {
		    [e setBuffer:d offset:0 atIndex:0];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	v = d.contents;
	for (unsigned i = 0; i < 256; i++) {
		wrong += v[i] != 3 * i + 1;
	}
	if (wrong == 0) {
		[t pass:@"256 values, each 3i + 1"];
	} else {
		[t fail:@"%u of 256 wrong; d[0] %u d[1] %u d[255] %u (wanted 1 4 766)", wrong, v[0], v[1], v[255]];
	}
}

/* k_add: c = a + b, 1024 floats */
static void
test_metal_add(MetalTest *t)
{
	id<MTLBuffer> a, b, c;
	NSString *problem = nil;
	unsigned wrong = 0;
	float *fa, *fb;
	const float *fc;

	if (!ours_ready(t)) {
		return;
	}
	a = [g_device newBufferWithLength:1024 * 4 options:MTLResourceStorageModeShared];
	b = [g_device newBufferWithLength:1024 * 4 options:MTLResourceStorageModeShared];
	c = [g_device newBufferWithLength:1024 * 4 options:MTLResourceStorageModeShared];
	fa = a.contents;
	fb = b.contents;
	for (unsigned i = 0; i < 1024; i++) {
		fa[i] = i * 0.5f;
		fb[i] = 1000.0f - i;
	}
	if (!dispatch_ours([g_ours newFunctionWithName:@"k_add"], 1024, 64, ^(id<MTLComputeCommandEncoder> e) {
		    [e setBuffer:a offset:0 atIndex:0];
		    [e setBuffer:b offset:0 atIndex:1];
		    [e setBuffer:c offset:0 atIndex:2];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	fc = c.contents;
	for (unsigned i = 0; i < 1024; i++) {
		wrong += fc[i] != fa[i] + fb[i];
	}
	if (wrong == 0) {
		[t pass:@"1024 sums right"];
	} else {
		[t fail:@"%u of 1024 wrong; c[1] %g (wanted %g)", wrong, fc[1], fa[1] + fb[1]];
	}
}

/* k_gradient into a 16x16 RGBA8Unorm texture: the store must convert to the texture's format */
static void
test_metal_gradient(MetalTest *t)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16
	    height:16 mipmapped:NO];
	id<MTLTexture> texture;
	NSError *error = nil;
	id<MTLComputePipelineState> pipeline;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;
	NSString *problem = nil;
	unsigned char out[16 * 16 * 4];
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	d.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no 16x16 RGBA8 texture"];
		return;
	}
	if ((pipeline = [g_device newComputePipelineStateWithFunction:[g_ours newFunctionWithName:@"k_gradient"]
	    error:&error]) == nil) {
		[t fail:@"no compute pipeline: %@", error.localizedDescription];
		return;
	}
	buffer = [[g_device newCommandQueue] commandBuffer];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:pipeline];
	[e setTexture:texture atIndex:0];
	[e dispatchThreadgroups:MTLSizeMake(2, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[texture getBytes:out bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	for (unsigned y = 0; y < 16; y++) {
		for (unsigned x = 0; x < 16; x++) {
			const unsigned char *p = out + (y * 16 + x) * 4;

			/* (RGBA8: R G B A in memory) */
			wrong += abs((int)p[0] - (int)lroundf(x * 255.0f / 15)) > 1 || abs((int)p[1] - (int)lroundf(y * 255.0f / 15))
			    > 1 || abs((int)p[2] - 128) > 1 || p[3] != 255;
		}
	}
	if (wrong == 0) {
		[t pass:@"the gradient, every texel converted to RGBA8 right"];
	} else {
		[t fail:@"%u of 256 texels wrong; (15,15) R G B A %u %u %u %u (wanted 255 255 128 255), (5,0) %u %u %u %u "
		    "(wanted 85 0 128 255)", wrong, out[(15 * 16 + 15) * 4], out[(15 * 16 + 15) * 4 + 1],
		    out[(15 * 16 + 15) * 4 + 2], out[(15 * 16 + 15) * 4 + 3], out[5 * 4], out[5 * 4 + 1], out[5 * 4 + 2],
		    out[5 * 4 + 3]];
	}
}

/* one 2D dispatch of our kernel over w x h threads in 8x8 groups (v2's kernels, which take k_gradient apart) */
static BOOL
dispatch_ours2d(NSString *name, NSUInteger w, NSUInteger h, void (^bind)(id<MTLComputeCommandEncoder>), NSString **problem)
{
	NSError *error = nil;
	id<MTLFunction> function = [g_ours newFunctionWithName:name];
	id<MTLComputePipelineState> pipeline;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> encoder;

	if (function == nil) {
		*problem = [NSString stringWithFormat:@"no %@ in alioth-tests.metallib (v2 has it)", name];
		return NO;
	}
	if ((pipeline = [g_device newComputePipelineStateWithFunction:function error:&error]) == nil) {
		*problem = [NSString stringWithFormat:@"%@: no compute pipeline: %@", name,
		    error.localizedDescription ?: @"nil, no error"];
		return NO;
	}
	buffer = [[g_device newCommandQueue] commandBuffer];
	if ((encoder = [buffer computeCommandEncoder]) == nil) {
		*problem = @"no compute encoder";
		return NO;
	}
	[encoder setComputePipelineState:pipeline];
	bind(encoder);
	[encoder dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[encoder endEncoding];
	return finish(buffer, problem);
}

static id<MTLTexture>
texture_ours(MTLPixelFormat format, NSUInteger w, NSUInteger h)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h
	    mipmapped:NO];

	d.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
	return [g_device newTextureWithDescriptor:d];
}

/* texels of a 16x16 RGBA8 gradient (k_gradient's) that are off by more than 1; the first one in *first */
static unsigned
gradient8_wrong(const unsigned char *out, NSString **first)
{
	unsigned wrong = 0;

	for (unsigned y = 0; y < 16; y++) {
		for (unsigned x = 0; x < 16; x++) {
			const unsigned char *p = out + (y * 16 + x) * 4;
			long r = lroundf(x * 255.0f / 15), g = lroundf(y * 255.0f / 15);

			if (labs(p[0] - r) > 1 || labs(p[1] - g) > 1 || abs(p[2] - 128) > 1 || p[3] != 255) {
				if (wrong++ == 0) {
					*first = [NSString stringWithFormat:@"(%u,%u) R G B A %u %u %u %u, wanted %ld %ld 128 255", x, y,
					    p[0], p[1], p[2], p[3], r, g];
				}
			}
		}
	}
	return wrong;
}

/* k_sizes, k_sizes_rw, k_sizes_ro: what get_width / get_height answer on a 16x12 texture, for each way of holding it */
static void
test_metal_sizes(MetalTest *t)
{
	static NSString *const kernels[] = { @"k_sizes", @"k_sizes_rw", @"k_sizes_ro" };
	static const char *const how[] = { "write", "read_write", "read" };
	NSMutableString *got = [NSMutableString string];
	unsigned bad = 0;

	if (!ours_ready(t)) {
		return;
	}
	for (unsigned k = 0; k < 3; k++) {
		id<MTLTexture> texture = texture_ours(MTLPixelFormatRGBA8Unorm, 16, 12);
		id<MTLBuffer> d = [g_device newBufferWithLength:8 options:MTLResourceStorageModeShared];
		NSString *problem = nil;
		const uint32_t *v = d.contents;

		memset(d.contents, 0xee, 8);
		if (!dispatch_ours2d(kernels[k], 16, 12, ^(id<MTLComputeCommandEncoder> e) {
			    [e setTexture:texture atIndex:0];
			    [e setBuffer:d offset:0 atIndex:0];
		    }, &problem)) {
			[got appendFormat:@"%s%s: %@", got.length ? "; " : "", how[k], problem];
			bad++;
			continue;
		}
		bad += v[0] != 16 || v[1] != 12;
		[got appendFormat:@"%s%s %ux%u", got.length ? "; " : "", how[k], v[0], v[1]];
	}
	if (bad == 0) {
		[t pass:@"16x12 every way: %@", got];
	} else {
		[t fail:@"%@ (wanted 16x12; 0xeeeeeeee: not written)", got];
	}
}

/* k_gradient_n: the size from a buffer, no queries; into RGBA8Unorm (converted) and RGBA32Float (not) */
static void
test_metal_gradient_n(MetalTest *t)
{
	const uint32_t n[2] = { 16, 16 };
	id<MTLBuffer> size;
	id<MTLTexture> t8, t32;
	NSString *problem = nil, *first = nil;
	unsigned char out8[16 * 16 * 4];
	float out32[16 * 16 * 4];
	unsigned wrong8, wrong32 = 0;

	if (!ours_ready(t)) {
		return;
	}
	size = [g_device newBufferWithBytes:n length:sizeof(n) options:MTLResourceStorageModeShared];
	t8 = texture_ours(MTLPixelFormatRGBA8Unorm, 16, 16);
	t32 = texture_ours(MTLPixelFormatRGBA32Float, 16, 16);
	if (!dispatch_ours2d(@"k_gradient_n", 16, 16, ^(id<MTLComputeCommandEncoder> e) {
		    [e setTexture:t8 atIndex:0];
		    [e setBuffer:size offset:0 atIndex:0];
	    }, &problem) || !dispatch_ours2d(@"k_gradient_n", 16, 16, ^(id<MTLComputeCommandEncoder> e) {
		    [e setTexture:t32 atIndex:0];
		    [e setBuffer:size offset:0 atIndex:0];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[t8 getBytes:out8 bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	[t32 getBytes:out32 bytesPerRow:16 * 16 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	wrong8 = gradient8_wrong(out8, &first);
	for (unsigned i = 0; i < 16 * 16; i++) {
		const float *p = out32 + i * 4;

		wrong32 += fabsf(p[0] - (i % 16) / 15.0f) > 1e-5f || fabsf(p[1] - (i / 16) / 15.0f) > 1e-5f || p[2] != 0.5f ||
		    p[3] != 1.0f;
	}
	if (wrong8 == 0 && wrong32 == 0) {
		[t pass:@"RGBA8Unorm and RGBA32Float, every texel right"];
	} else {
		[t fail:@"RGBA8Unorm %u of 256 wrong%@%@; RGBA32Float %u of 256 wrong, (15,15) %g %g %g %g (wanted 1 1 0.5 1)", wrong8,
		    first != nil ? @", first " : @"", first ?: @"", wrong32, out32[255 * 4], out32[255 * 4 + 1], out32[255 * 4 + 2],
		    out32[255 * 4 + 3]];
	}
}

/* k_gradient16: halves stored into RGBA8Unorm, converted by the texture's format */
static void
test_metal_gradient16(MetalTest *t)
{
	const uint32_t n[2] = { 16, 16 };
	id<MTLBuffer> size;
	id<MTLTexture> texture;
	NSString *problem = nil, *first = nil;
	unsigned char out[16 * 16 * 4];
	unsigned wrong;

	if (!ours_ready(t)) {
		return;
	}
	size = [g_device newBufferWithBytes:n length:sizeof(n) options:MTLResourceStorageModeShared];
	texture = texture_ours(MTLPixelFormatRGBA8Unorm, 16, 16);
	if (!dispatch_ours2d(@"k_gradient16", 16, 16, ^(id<MTLComputeCommandEncoder> e) {
		    [e setTexture:texture atIndex:0];
		    [e setBuffer:size offset:0 atIndex:0];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[texture getBytes:out bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	if ((wrong = gradient8_wrong(out, &first)) == 0) {
		[t pass:@"every texel converted from half to RGBA8 right"];
	} else {
		[t fail:@"%u of 256 texels wrong, first %@", wrong, first];
	}
}

/* k_store_uint: integers into RGBA8Uint, (x, y, 7, 255) */
static void
test_metal_store_uint(MetalTest *t)
{
	id<MTLTexture> texture;
	NSString *problem = nil;
	unsigned char out[16 * 16 * 4];
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	texture = texture_ours(MTLPixelFormatRGBA8Uint, 16, 16);
	if (!dispatch_ours2d(@"k_store_uint", 16, 16, ^(id<MTLComputeCommandEncoder> e) {
		    [e setTexture:texture atIndex:0];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[texture getBytes:out bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	for (unsigned i = 0; i < 16 * 16; i++) {
		const unsigned char *p = out + i * 4;

		wrong += p[0] != i % 16 || p[1] != i / 16 || p[2] != 7 || p[3] != 255;
	}
	if (wrong == 0) {
		[t pass:@"every texel (x, y, 7, 255)"];
	} else {
		[t fail:@"%u of 256 texels wrong; (5,3) %u %u %u %u (wanted 5 3 7 255)", wrong, out[(3 * 16 + 5) * 4],
		    out[(3 * 16 + 5) * 4 + 1], out[(3 * 16 + 5) * 4 + 2], out[(3 * 16 + 5) * 4 + 3]];
	}
}

/* k_reduce: 256 values summed through threadgroup memory and barriers (groups of 64), added atomically */
static void
test_metal_reduce(MetalTest *t)
{
	id<MTLBuffer> in, sum;
	NSString *problem = nil;
	uint32_t *v;

	if (!ours_ready(t)) {
		return;
	}
	in = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
	sum = [g_device newBufferWithLength:4 options:MTLResourceStorageModeShared];
	v = in.contents;
	for (unsigned i = 0; i < 256; i++) {
		v[i] = i + 1;
	}
	*(uint32_t *)sum.contents = 0;
	if (!dispatch_ours([g_ours newFunctionWithName:@"k_reduce"], 256, 64, ^(id<MTLComputeCommandEncoder> e) {
		    [e setBuffer:in offset:0 atIndex:0];
		    [e setBuffer:sum offset:0 atIndex:1];
		    [e setThreadgroupMemoryLength:64 * 4 atIndex:0];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	if (*(uint32_t *)sum.contents == 32896) {
		[t pass:@"1 + 2 + ... + 256 = 32896, in four groups of 64"];
	} else {
		[t fail:@"the sum came back %u (wanted 32896)", *(uint32_t *)sum.contents];
	}
}

/* k_constants specialised: scale 2, offset on -- d[i] = 2 d[i] + 10 */
static void
test_metal_constants(MetalTest *t)
{
	MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
	float scale = 2.0f;
	BOOL offset = YES;
	NSError *error = nil;
	id<MTLFunction> function;
	id<MTLBuffer> d;
	NSString *problem = nil;
	float *v;
	unsigned wrong = 0;

	if (!ours_ready(t)) {
		return;
	}
	[values setConstantValue:&scale type:MTLDataTypeFloat atIndex:0];
	[values setConstantValue:&offset type:MTLDataTypeBool atIndex:1];
	if ((function = [g_ours newFunctionWithName:@"k_constants" constantValues:values error:&error]) == nil) {
		[t fail:@"newFunctionWithName:constantValues: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	d = [g_device newBufferWithLength:64 * 4 options:MTLResourceStorageModeShared];
	v = d.contents;
	for (unsigned i = 0; i < 64; i++) {
		v[i] = i;
	}
	if (!dispatch_ours(function, 64, 64, ^(id<MTLComputeCommandEncoder> e) {
		    [e setBuffer:d offset:0 atIndex:0];
	    }, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned i = 0; i < 64; i++) {
		wrong += v[i] != 2.0f * i + 10.0f;
	}
	if (wrong == 0) {
		[t pass:@"specialised: every d[i] = 2i + 10"];
	} else {
		[t fail:@"%u of 64 wrong; d[3] %g (wanted 16; 3 = constants taken as zero... %s)", wrong, v[3],
		    v[3] == 0 ? "scale 0" : v[3] == 6 ? "no offset" : "something else"];
	}
}

/* the blit encoder: fill a buffer, copy it into a texture, the texture back into another buffer */
static void
test_metal_blit(MetalTest *t)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16
	    height:16 mipmapped:NO];
	id<MTLBuffer> a, b;
	id<MTLTexture> texture;
	id<MTLCommandBuffer> buffer;
	id<MTLBlitCommandEncoder> blit;
	NSString *problem = nil;
	const unsigned char *out;
	unsigned wrong = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	a = [g_device newBufferWithLength:16 * 16 * 4 options:MTLResourceStorageModeShared];
	b = [g_device newBufferWithLength:16 * 16 * 4 options:MTLResourceStorageModeShared];
	texture = [g_device newTextureWithDescriptor:d];
	buffer = [[g_device newCommandQueue] commandBuffer];
	if ((blit = [buffer blitCommandEncoder]) == nil) {
		[t fail:@"blitCommandEncoder returned nil: no blit encoder"];
		return;
	}
	[blit fillBuffer:a range:NSMakeRange(0, 16 * 16 * 4) value:0x5a];
	[blit copyFromBuffer:a sourceOffset:0 sourceBytesPerRow:64 sourceBytesPerImage:64 * 16 sourceSize:MTLSizeMake(16, 16, 1)
	    toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
	[blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
	    sourceSize:MTLSizeMake(16, 16, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:64
	    destinationBytesPerImage:64 * 16];
	[blit endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	out = b.contents;
	for (unsigned i = 0; i < 16 * 16 * 4; i++) {
		wrong += out[i] != 0x5a;
	}
	if (wrong == 0) {
		[t pass:@"fill, buffer to texture, texture to buffer: every byte 0x5a"];
	} else {
		[t fail:@"%u of 1024 bytes wrong; the first %#x", wrong, out[0]];
	}
}

/*
 * copies in one command buffer, each of which has to see the one before: a pattern buffer to buffer at an offset, from
 * there into a texture, the middle 8x8 of that texture into a second one, and that read back into a buffer
 */
static void
test_metal_blit_copy(MetalTest *t)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16
	    height:16 mipmapped:NO];
	id<MTLBuffer> src, mid, out;
	id<MTLTexture> first, second;
	id<MTLCommandBuffer> buffer;
	id<MTLBlitCommandEncoder> blit;
	NSString *problem = nil;
	unsigned char *p;
	const unsigned char *o;
	unsigned wrong = 0, at = 0;
	unsigned char wanted_at = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	src = [g_device newBufferWithLength:16 * 16 * 4 options:MTLResourceStorageModeShared];
	mid = [g_device newBufferWithLength:16 * 16 * 4 + 256 options:MTLResourceStorageModeShared];
	out = [g_device newBufferWithLength:8 * 8 * 4 options:MTLResourceStorageModeShared];
	p = src.contents;
	for (unsigned i = 0; i < 16 * 16 * 4; i++) {
		p[i] = (unsigned char)(i * 7 + 3);
	}
	memset(mid.contents, 0, mid.length);
	memset(out.contents, 0xee, out.length);
	first = [g_device newTextureWithDescriptor:d];
	second = [g_device newTextureWithDescriptor:d];
	buffer = [[g_device newCommandQueue] commandBuffer];
	if ((blit = [buffer blitCommandEncoder]) == nil) {
		[t fail:@"blitCommandEncoder returned nil"];
		return;
	}
	[blit copyFromBuffer:src sourceOffset:0 toBuffer:mid destinationOffset:256 size:16 * 16 * 4];
	[blit copyFromBuffer:mid sourceOffset:256 sourceBytesPerRow:64 sourceBytesPerImage:64 * 16
	    sourceSize:MTLSizeMake(16, 16, 1) toTexture:first destinationSlice:0 destinationLevel:0
	    destinationOrigin:MTLOriginMake(0, 0, 0)];
	[blit copyFromTexture:first sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(4, 4, 0)
	    sourceSize:MTLSizeMake(8, 8, 1) toTexture:second destinationSlice:0 destinationLevel:0
	    destinationOrigin:MTLOriginMake(0, 0, 0)];
	[blit copyFromTexture:second sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
	    sourceSize:MTLSizeMake(8, 8, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:32
	    destinationBytesPerImage:32 * 8];
	[blit endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	o = out.contents;
	for (unsigned y = 0; y < 8; y++) {
		for (unsigned x = 0; x < 8; x++) {
			for (unsigned c = 0; c < 4; c++) {
				unsigned i = ((y + 4) * 16 + (x + 4)) * 4 + c;

				if (o[(y * 8 + x) * 4 + c] != (unsigned char)(i * 7 + 3) && wrong++ == 0) {
					at = (y * 8 + x) * 4 + c;
					wanted_at = (unsigned char)(i * 7 + 3);
				}
			}
		}
	}
	if (wrong == 0) {
		[t pass:@"buffer to buffer, to a texture, its middle to a second texture, back to a buffer: all 256 bytes"];
	} else {
		[t fail:@"%u of 256 bytes wrong; byte %u is %#x (%#x wanted)", wrong, at, o[at], wanted_at];
	}
}

/* every texel of one level and slice of an RGBA8 texture against r g b 255 (one step of rounding allowed); a sentence
 * into `bad` when any is off */
static void
expect_texels(NSMutableArray<NSString *> *bad, NSString *what, id<MTLTexture> texture, NSUInteger level, NSUInteger slice,
    unsigned r, unsigned g, unsigned b)
{
	NSUInteger w = MAX(texture.width >> level, 1u), h = MAX(texture.height >> level, 1u);
	unsigned char *px = calloc(w * h, 4);
	const unsigned want[4] = { r, g, b, 255 };
	unsigned wrong = 0;
	NSString *first = nil;

	[texture getBytes:px bytesPerRow:w * 4 bytesPerImage:w * h * 4 fromRegion:MTLRegionMake2D(0, 0, w, h)
	      mipmapLevel:level slice:slice];
	for (NSUInteger i = 0; i < w * h; i++) {
		const unsigned char *p = px + i * 4;
		BOOL off = NO;

		for (unsigned c = 0; c < 4; c++) {
			off |= abs((int)p[c] - (int)want[c]) > 1;
		}
		if (off && wrong++ == 0) {
			first = [NSString stringWithFormat:@"(%lu,%lu) %u %u %u %u", (unsigned long)(i % w), (unsigned long)(i / w), p[0],
			    p[1], p[2], p[3]];
		}
	}
	free(px);
	if (wrong != 0) {
		[bad addObject:[NSString stringWithFormat:@"%@: %u of %lu texels wrong, %@ (wanted %u %u %u 255)", what, wrong,
		    (unsigned long)(w * h), first, r, g, b]];
	}
}

/*
 * Parts of a texture: passes into one level and into one face, and views of a range of levels or slices (on the K40
 * port until 11-09 a view was of the whole texture or nil, and a pass drew into level 0, slice 0 whatever its
 * attachment said). A 32x32 RGBA8 mip chain, each level filled with its own colour: level 2 cleared green by a pass,
 * f_solid drawn into level 1, every level read back; a view of levels 1-2 reads them as its 0-1; the system's
 * BlitKernel_Unorm copies a view of level 2 into a view of level 3. A 16x16 cube: six passes, one per face, read back
 * per face, through a 2D view of face 3 and a 2D-array view of the six.
 */
static void
test_metal_view_range(MetalTest *t)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32
	    height:32 mipmapped:YES];
	MTLTextureDescriptor *cd = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:16
	    mipmapped:NO];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSMutableArray<NSString *> *notes = [NSMutableArray array];
	id<MTLTexture> chain, cube, levels12, face3, faces;
	id<MTLCommandQueue> queue;
	id<MTLCommandBuffer> buffer;
	MTLRenderPassDescriptor *pass;
	id<MTLRenderCommandEncoder> encoder;
	NSString *problem = nil;
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
	cd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	chain = [g_device newTextureWithDescriptor:d];
	cube = [g_device newTextureWithDescriptor:cd];
	if (chain == nil || cube == nil || chain.mipmapLevelCount != 6) {
		[t fail:@"no textures (a 32x32 RGBA8 chain: %@, %lu levels; a 16x16 cube: %@)", chain, (unsigned long)chain.mipmapLevelCount,
		    cube];
		return;
	}
	for (NSUInteger level = 0; level < 6; level++) {
		NSUInteger s = 32 >> level;
		unsigned char *px = malloc(s * s * 4);

		for (NSUInteger i = 0; i < s * s; i++) {
			px[i * 4] = (unsigned char)(level * 40 + 10);
			px[i * 4 + 1] = 7;
			px[i * 4 + 2] = 9;
			px[i * 4 + 3] = 255;
		}
		[chain replaceRegion:MTLRegionMake2D(0, 0, s, s) mipmapLevel:level withBytes:px bytesPerRow:s * 4];
		free(px);
	}

	queue = [g_device newCommandQueue];
	buffer = [queue commandBuffer];
	/* level 2 cleared green, a pass with no draw */
	pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = chain;
	pass.colorAttachments[0].level = 2;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 1, 0, 1);
	[[buffer renderCommandEncoderWithDescriptor:pass] endEncoding];
	/* f_solid magenta drawn over all of level 1 */
	if (g_ours != nil) {
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		id<MTLRenderPipelineState> pipeline;
		const float magenta[4] = { 1, 0, 1, 1 };

		p.vertexFunction = [g_ours newFunctionWithName:@"v_fullscreen"];
		p.fragmentFunction = [g_ours newFunctionWithName:@"f_solid"];
		p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		if ((pipeline = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
			[t fail:@"no pipeline (v_fullscreen + f_solid): %@", error.localizedDescription ?: @"nil, no error"];
			return;
		}
		pass = [MTLRenderPassDescriptor renderPassDescriptor];
		pass.colorAttachments[0].texture = chain;
		pass.colorAttachments[0].level = 1;
		pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		encoder = [buffer renderCommandEncoderWithDescriptor:pass];
		[encoder setRenderPipelineState:pipeline];
		[encoder setFragmentBytes:magenta length:sizeof(magenta) atIndex:0];
		[encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[encoder endEncoding];
	} else {
		[notes addObject:@"no draw into level 1 (no alioth-tests.metallib)"];
	}
	/* one pass a face of the cube, each its own colour */
	for (NSUInteger face = 0; face < 6; face++) {
		pass = [MTLRenderPassDescriptor renderPassDescriptor];
		pass.colorAttachments[0].texture = cube;
		pass.colorAttachments[0].slice = face;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		pass.colorAttachments[0].clearColor = MTLClearColorMake((face * 40 + 10) / 255.0, (250 - face * 40) / 255.0,
		    128 / 255.0, 1);
		[[buffer renderCommandEncoderWithDescriptor:pass] endEncoding];
	}
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}

	expect_texels(bad, @"level 0 (untouched)", chain, 0, 0, 10, 7, 9);
	if (g_ours != nil) {
		expect_texels(bad, @"level 1 (drawn magenta)", chain, 1, 0, 255, 0, 255);
	}
	expect_texels(bad, @"level 2 (cleared green)", chain, 2, 0, 0, 255, 0);
	expect_texels(bad, @"level 3 (untouched)", chain, 3, 0, 130, 7, 9);
	for (NSUInteger face = 0; face < 6; face++) {
		expect_texels(bad, [NSString stringWithFormat:@"cube face %lu", (unsigned long)face], cube, 0, face,
		    (unsigned)(face * 40 + 10), (unsigned)(250 - face * 40), 128);
	}

	/* views of a range */
	levels12 = [chain newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
					      levels:NSMakeRange(1, 2) slices:NSMakeRange(0, 1)];
	if (levels12 == nil) {
		[bad addObject:@"a view of levels 1-2: nil"];
	} else {
		if (levels12.width != 16 || levels12.mipmapLevelCount != 2 || levels12.parentRelativeLevel != 1 ||
		    levels12.parentTexture != chain) {
			[bad addObject:[NSString stringWithFormat:@"the view of levels 1-2 says %lux%lu, %lu levels, parent level %lu, "
			    "parent %@", (unsigned long)levels12.width, (unsigned long)levels12.height,
			    (unsigned long)levels12.mipmapLevelCount, (unsigned long)levels12.parentRelativeLevel,
			    levels12.parentTexture == chain ? @"right" : @"wrong"]];
		}
		if (g_ours != nil) {
			expect_texels(bad, @"the view's level 0 (level 1)", levels12, 0, 0, 255, 0, 255);
		}
		expect_texels(bad, @"the view's level 1 (level 2)", levels12, 1, 0, 0, 255, 0);
	}
	face3 = [cube newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
					 levels:NSMakeRange(0, 1) slices:NSMakeRange(3, 1)];
	if (face3 == nil) {
		[bad addObject:@"a 2D view of cube face 3: nil"];
	} else {
		expect_texels(bad, @"the 2D view of face 3", face3, 0, 0, 130, 130, 128);
		if (face3.parentRelativeSlice != 3) {
			[bad addObject:[NSString stringWithFormat:@"the view of face 3 says parent slice %lu",
			    (unsigned long)face3.parentRelativeSlice]];
		}
	}
	faces = [cube newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2DArray
					 levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 6)];
	if (faces == nil) {
		[bad addObject:@"a 2D-array view of the cube: nil"];
	} else {
		if (faces.arrayLength != 6) {
			[bad addObject:[NSString stringWithFormat:@"the 2D-array view says %lu slices", (unsigned long)faces.arrayLength]];
		}
		expect_texels(bad, @"slice 4 of the 2D-array view", faces, 0, 4, 170, 90, 128);
	}

	/* the system's kernel, through views: level 2 (read) into level 3 (written) */
	{
		NSData *data = [NSData dataWithContentsOfFile:@AV1SW_LIBRARY];
		id<MTLLibrary> library = data == nil ? nil : [g_device newLibraryWithData:dispatch_data_create(data.bytes,
		    data.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&error];
		id<MTLFunction> kernel = [library newFunctionWithName:@"BlitKernel_Unorm"];
		id<MTLComputePipelineState> pipeline = kernel == nil ? nil : [g_device newComputePipelineStateWithFunction:kernel
		    error:&error];
		id<MTLTexture> from = [chain newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
							   levels:NSMakeRange(2, 1) slices:NSMakeRange(0, 1)];
		id<MTLTexture> to = [chain newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
							 levels:NSMakeRange(3, 1) slices:NSMakeRange(0, 1)];

		if (pipeline == nil) {
			[notes addObject:@"no kernel copy (BlitKernel_Unorm not made)"];
		} else if (from == nil || to == nil) {
			[bad addObject:@"views of level 2 and level 3: nil"];
		} else {
			id<MTLComputeCommandEncoder> compute;

			buffer = [queue commandBuffer];
			compute = [buffer computeCommandEncoder];
			[compute setComputePipelineState:pipeline];
			[compute setTexture:to atIndex:0];
			[compute setTexture:from atIndex:1];
			[compute dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
			[compute endEncoding];
			if (!finish(buffer, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"the kernel copy: %@", problem]];
			} else {
				expect_texels(bad, @"level 3 after the kernel copied the view of level 2 into the view of level 3", chain,
				    3, 0, 0, 255, 0);
				expect_texels(bad, @"level 4 (untouched by the copy)", chain, 4, 0, 170, 7, 9);
			}
		}
	}

	if (notes.count > 0) {
		[t note:@"%@", [notes componentsJoinedByString:@"; "]];
	}
	if (bad.count == 0) {
		[t pass:@"a pass into mip level 2 (cleared) and level 1 (drawn), six into a cube's faces, views of levels 1-2, of face "
		    "3 and of the six as a 2D array, and a kernel from a view of level 2 into a view of level 3: every texel"];
	} else {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
	}
}

/* a texture's levels below the first set to zero bytes, every slice: a level nobody makes then reads 0 0 0 0 */
static void
zero_levels(id<MTLTexture> texture, NSUInteger bpp, NSUInteger slices)
{
	void *zeros = calloc(texture.width * texture.height, bpp);

	for (NSUInteger slice = 0; slice < slices; slice++) {
		for (NSUInteger level = 1; level < texture.mipmapLevelCount; level++) {
			NSUInteger w = MAX(texture.width >> level, 1u), h = MAX(texture.height >> level, 1u);

			[texture replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:level slice:slice withBytes:zeros
				   bytesPerRow:w * bpp bytesPerImage:w * h * bpp];
		}
	}
	free(zeros);
}

/*
 * -generateMipmapsForTexture: (on the K40 port until 11-09 the processor's, after waiting for everything, and only slice 0
 * of an 8-bit format). A 32x32 RGBA8 chain red on its left half and blue on its right: every smaller level the same two
 * halves, the 1x1 their average; a 16x16 RGBA16Float of 0.5: 0.5 at every level; an 8x8 cube, face 3 green and the rest
 * black: face 3 green down to 1x1 and face 0 black (with alpha 255: made, not left). Smaller levels zeroed first.
 */
static void
test_metal_mipmaps(MetalTest *t)
{
	MTLTextureDescriptor *d8 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32
	    height:32 mipmapped:YES];
	MTLTextureDescriptor *d16 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:16
	    height:16 mipmapped:YES];
	MTLTextureDescriptor *dc = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:8
	    mipmapped:YES];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	id<MTLTexture> halves, floats, cube;
	id<MTLCommandBuffer> buffer;
	id<MTLBlitCommandEncoder> blit;
	NSString *problem = nil;
	unsigned char px8[32 * 32 * 4];
	uint16_t px16[16 * 16 * 4];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	d8.usage = d16.usage = dc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	halves = [g_device newTextureWithDescriptor:d8];
	floats = [g_device newTextureWithDescriptor:d16];
	cube = [g_device newTextureWithDescriptor:dc];
	if (halves == nil || floats == nil || cube == nil) {
		[t fail:@"no textures (RGBA8 32x32: %@, RGBA16Float 16x16: %@, cube 8x8: %@)", halves, floats, cube];
		return;
	}
	for (unsigned i = 0; i < 32 * 32; i++) {
		BOOL left = i % 32 < 16;

		px8[i * 4] = left ? 255 : 0;
		px8[i * 4 + 1] = 0;
		px8[i * 4 + 2] = left ? 0 : 255;
		px8[i * 4 + 3] = 255;
	}
	[halves replaceRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0 withBytes:px8 bytesPerRow:32 * 4];
	zero_levels(halves, 4, 1);
	for (unsigned i = 0; i < 16 * 16 * 4; i++) {
		px16[i] = half_of(0.5f);
	}
	[floats replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:px16 bytesPerRow:16 * 8];
	zero_levels(floats, 8, 1);
	for (NSUInteger face = 0; face < 6; face++) {
		for (unsigned i = 0; i < 8 * 8; i++) {
			px8[i * 4] = 0;
			px8[i * 4 + 1] = face == 3 ? 255 : 0;
			px8[i * 4 + 2] = 0;
			px8[i * 4 + 3] = 255;
		}
		[cube replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:face withBytes:px8 bytesPerRow:8 * 4
		      bytesPerImage:8 * 8 * 4];
	}
	zero_levels(cube, 4, 6);

	buffer = [[g_device newCommandQueue] commandBuffer];
	if ((blit = [buffer blitCommandEncoder]) == nil) {
		[t fail:@"blitCommandEncoder returned nil"];
		return;
	}
	[blit generateMipmapsForTexture:halves];
	[blit generateMipmapsForTexture:floats];
	[blit generateMipmapsForTexture:cube];
	[blit endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}

	/* the RGBA8 chain: the halves at 16, 8, 4 and 2 wide, the average at 1x1 */
	for (NSUInteger level = 1; level < 5; level++) {
		NSUInteger w = 32 >> level;
		unsigned wrong = 0;
		NSString *first = nil;

		[halves getBytes:px8 bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, w) mipmapLevel:level];
		for (NSUInteger i = 0; i < w * w; i++) {
			BOOL left = i % w < w / 2;
			const unsigned char *p = px8 + i * 4;
			const unsigned want[4] = { left ? 255 : 0, 0, left ? 0 : 255, 255 };
			BOOL off = NO;

			for (unsigned c = 0; c < 4; c++) {
				off |= abs((int)p[c] - (int)want[c]) > 1;
			}
			if (off && wrong++ == 0) {
				first = [NSString stringWithFormat:@"(%lu,%lu) %u %u %u %u", (unsigned long)(i % w), (unsigned long)(i / w), p[0],
				    p[1], p[2], p[3]];
			}
		}
		if (wrong != 0) {
			[bad addObject:[NSString stringWithFormat:@"RGBA8 level %lu: %u of %lu texels wrong, %@", (unsigned long)level, wrong,
			    (unsigned long)(w * w), first]];
		}
	}
	[halves getBytes:px8 bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:5];
	if (abs((int)px8[0] - 128) > 2 || px8[1] > 1 || abs((int)px8[2] - 128) > 2 || px8[3] < 254) {
		[bad addObject:[NSString stringWithFormat:@"RGBA8 level 5 (1x1) %u %u %u %u, wanted the average 128 0 128 255", px8[0],
		    px8[1], px8[2], px8[3]]];
	}
	/* the RGBA16Float chain: 0.5 at every level */
	for (NSUInteger level = 1; level < 5; level++) {
		NSUInteger w = 16 >> level;
		unsigned wrong = 0;

		memset(px16, 0, sizeof(px16));
		[floats getBytes:px16 bytesPerRow:w * 8 fromRegion:MTLRegionMake2D(0, 0, w, w) mipmapLevel:level];
		for (NSUInteger i = 0; i < w * w * 4; i++) {
			wrong += px16[i] != half_of(0.5f);
		}
		if (wrong != 0) {
			[bad addObject:[NSString stringWithFormat:@"RGBA16Float level %lu: %u of %lu halves not 0.5 (the first %04x)",
			    (unsigned long)level, wrong, (unsigned long)(w * w * 4), px16[0]]];
		}
	}
	/* the cube: face 3 green and face 0 black, made at every level */
	for (NSUInteger level = 1; level < 4; level++) {
		expect_texels(bad, [NSString stringWithFormat:@"cube face 3, level %lu", (unsigned long)level], cube, level, 3, 0, 255,
		    0);
	}
	expect_texels(bad, @"cube face 0, level 3", cube, 3, 0, 0, 0, 0);

	if (bad.count == 0) {
		[t pass:@"an RGBA8 chain (the two halves at every level, their average at 1x1), an RGBA16Float one (0.5 throughout) "
		    "and every face of a cube (face 3 green, face 0 black, down to 1x1)"];
	} else {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
	}
}

/*
 * SpriteKit on this device: SKRenderer, given it, draws a magenta square in the middle of a black 64x64 target, read
 * back. (Not an SKView: that takes MTLCreateSystemDefaultDevice()'s device, which is nil until the system itself finds
 * this driver, and then draws with OpenGL ES -- the GPU tab's spritekit.* tests.)
 */
static void
test_metal_spritekit(MetalTest *t)
{
	SKRenderer *renderer;
	SKScene *scene;
	SKSpriteNode *sprite;
	MTLTextureDescriptor *d;
	MTLRenderPassDescriptor *pass;
	id<MTLTexture> target;
	id<MTLCommandBuffer> buffer;
	NSString *problem = nil;
	static unsigned char px[SIDE * SIDE * 4];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if (NSClassFromString(@"SKRenderer") == nil) {
		[t skip:@"no SpriteKit"];
		return;
	}
	if (check_gl_spritekit_used) {
		/* SpriteKit settles once a process; its textures are GL ones now, whatever device an SKRenderer gets */
		[t skip:@"the GPU tab's SKViews ran first in this process, on OpenGL ES; run the Metal tab first"];
		return;
	}
	if ((renderer = [SKRenderer rendererWithDevice:g_device]) == nil) {
		[t fail:@"+[SKRenderer rendererWithDevice:] gave nil"];
		return;
	}
	d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:SIDE height:SIDE
	    mipmapped:NO];
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	if ((target = [g_device newTextureWithDescriptor:d]) == nil) {
		[t fail:@"no BGRA8 target"];
		return;
	}
	scene = [SKScene sceneWithSize:CGSizeMake(SIDE, SIDE)];
	scene.backgroundColor = UIColor.blackColor;
	sprite = [SKSpriteNode spriteNodeWithColor:UIColor.magentaColor size:CGSizeMake(SIDE / 2, SIDE / 2)];
	sprite.position = CGPointMake(SIDE / 2, SIDE / 2);
	[scene addChild:sprite];
	renderer.scene = scene;
	[renderer updateAtTime:CACurrentMediaTime()];
	pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	/* black: an SKRenderer draws the nodes and leaves the background to the pass's own clear (d70b004's round: the
	   corner came back as the clear colour, not the scene's backgroundColor) */
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	buffer = [[g_device newCommandQueue] commandBuffer];
	[renderer renderWithViewport:CGRectMake(0, 0, SIDE, SIDE) commandBuffer:buffer renderPassDescriptor:pass];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:SIDE * 4 fromRegion:MTLRegionMake2D(0, 0, SIDE, SIDE) mipmapLevel:0];
	/* (BGRA: the middle magenta, a corner the scene's black) */
	if (px_near(px + (SIDE / 2 * SIDE + SIDE / 2) * 4, 255, 0, 255, 255, 40) && px_near(px + (4 * SIDE + 4) * 4, 0, 0, 0, 255,
	    40)) {
		[t pass:@"SKRenderer on this device drew the scene: the middle magenta, a corner black"];
	} else {
		[t fail:@"the middle %@, a corner %@ (B G R A: magenta and black wanted)", px_text(px, SIDE / 2, SIDE / 2),
		    px_text(px, 4, 4)];
	}
}

#pragma mark metal.engine: a game engine's frame, many times

/*
 * What a game engine's frame asks of a device, all at once and for two seconds, from source compiled here by iOS's own
 * compiler service: a compute pass moving 1024 particles and writing the indirect arguments of their draw; a depth-only
 * shadow pass; a 4x MSAA HDR pass (RGBA16Float) of instanced boxes on a ground, lit with a shadow comparison and a
 * mipmapped albedo, then the particles additively, from those GPU-written arguments, resolved; a bloom chain rendered
 * into the levels of one texture, each level read through a view of the one above or below it; a tonemapped sRGB
 * composite. Each frame's uniforms are a buffer of its own, released before the GPU has run it.
 */
static NSString *const kEngineSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct Uniforms { float4x4 viewProj; float4x4 lightViewProj; float4 lightDir; float4 params; };\n"
"struct Particle { float4 pos; float4 vel; };\n"
"static float2 corner_of(uint vid) {\n"
"    uint c = vid % 6;\n"
"    return float2((c == 1 || c == 2 || c == 4) ? 1.0f : -1.0f, (c == 2 || c == 4 || c == 5) ? 1.0f : -1.0f);\n"
"}\n"
"static float3 cube_vertex(uint vid, thread float3 &n, thread float2 &uv) {\n"
"    uint face = vid / 6;\n"
"    uint axis = face / 2;\n"
"    float s = (face % 2 == 0) ? 1.0f : -1.0f;\n"
"    n = float3(axis == 0 ? s : 0.0f, axis == 1 ? s : 0.0f, axis == 2 ? s : 0.0f);\n"
"    float3 t = axis == 1 ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);\n"
"    float3 b = cross(n, t);\n"
"    float2 c = corner_of(vid);\n"
"    uv = c * 0.5f + 0.5f;\n"
"    return n + t * c.x + b * c.y;\n"
"}\n"
"static float3 placed(float3 p, uint iid, uint ground) {\n"
"    if (ground != 0) return p * float3(12.0f, 0.1f, 12.0f) - float3(0.0f, 0.1f, 0.0f);\n"
"    return p * 0.6f + float3((float(iid % 4) - 1.5f) * 2.5f, 0.6f, (float(iid / 4) - 1.5f) * 2.5f);\n"
"}\n"
"kernel void k_particles(device Particle *p [[buffer(0)]], device uint *args [[buffer(1)]],\n"
"                        constant Uniforms &u [[buffer(2)]], uint id [[thread_position_in_grid]]) {\n"
"    Particle q = p[id];\n"
"    float dt = u.params.x;\n"
"    q.vel.y -= 9.8f * dt;\n"
"    q.pos.xyz += q.vel.xyz * dt;\n"
"    if (q.pos.y < 0.0f) { q.pos.y = -q.pos.y; q.vel.y = -q.vel.y * 0.8f; }\n"
"    p[id] = q;\n"
"    if (id == 0) { args[0] = 6; args[1] = 1024; args[2] = 0; args[3] = 0; }\n"
"}\n"
"vertex float4 v_shadow(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms &u [[buffer(1)]],\n"
"                       constant uint &ground [[buffer(2)]]) {\n"
"    float3 n; float2 uv;\n"
"    return u.lightViewProj * float4(placed(cube_vertex(vid, n, uv), iid, ground), 1.0f);\n"
"}\n"
"struct VOut { float4 pos [[position]]; float3 normal; float2 uv; float4 lightPos; };\n"
"vertex VOut v_main(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms &u [[buffer(1)]],\n"
"                   constant uint &ground [[buffer(2)]]) {\n"
"    VOut o; float3 n; float2 uv;\n"
"    float4 world = float4(placed(cube_vertex(vid, n, uv), iid, ground), 1.0f);\n"
"    o.pos = u.viewProj * world;\n"
"    o.normal = n;\n"
"    o.uv = uv * (ground != 0 ? 8.0f : 1.0f);\n"
"    o.lightPos = u.lightViewProj * world;\n"
"    return o;\n"
"}\n"
"fragment float4 f_main(VOut in [[stage_in]], texture2d<float> albedo [[texture(0)]], depth2d<float> shadow [[texture(1)]],\n"
"                       sampler s [[sampler(0)]], constant Uniforms &u [[buffer(0)]]) {\n"
"    constexpr sampler sc(coord::normalized, filter::linear, address::clamp_to_edge, compare_func::less_equal);\n"
"    float3 lp = in.lightPos.xyz / in.lightPos.w;\n"
"    float2 suv = float2(lp.x * 0.5f + 0.5f, 0.5f - lp.y * 0.5f);\n"
"    float lit = shadow.sample_compare(sc, suv, lp.z - 0.003f);\n"
"    float ndl = max(dot(normalize(in.normal), -u.lightDir.xyz), 0.0f);\n"
"    float3 c = albedo.sample(s, in.uv).rgb;\n"
"    return float4(c * (0.15f + 1.5f * ndl * lit), 1.0f);\n"
"}\n"
"struct POut { float4 pos [[position]]; float2 c; };\n"
"vertex POut v_particle(uint vid [[vertex_id]], uint iid [[instance_id]], const device Particle *p [[buffer(0)]],\n"
"                       constant Uniforms &u [[buffer(1)]]) {\n"
"    POut o;\n"
"    float2 c = corner_of(vid);\n"
"    float4 clip = u.viewProj * float4(p[iid].pos.xyz, 1.0f);\n"
"    clip.xy += c * 0.03f * clip.w;\n"
"    o.pos = clip;\n"
"    o.c = c;\n"
"    return o;\n"
"}\n"
"fragment float4 f_particle(POut in [[stage_in]]) {\n"
"    float d = max(1.0f - length(in.c), 0.0f);\n"
"    return float4(6.0f, 3.0f, 1.0f, 1.0f) * d;\n"
"}\n"
"struct QOut { float4 pos [[position]]; float2 uv; };\n"
"vertex QOut v_quad(uint vid [[vertex_id]]) {\n"
"    float2 p = float2(float((vid << 1) & 2), float(vid & 2));\n"
"    QOut o;\n"
"    o.pos = float4(p * 2.0f - 1.0f, 0.0f, 1.0f);\n"
"    o.uv = float2(p.x, 1.0f - p.y);\n"
"    return o;\n"
"}\n"
"fragment float4 f_down(QOut in [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]]) {\n"
"    float2 t = 1.0f / float2(src.get_width(), src.get_height());\n"
"    float4 c = src.sample(s, in.uv + t * float2(-0.5f, -0.5f)) + src.sample(s, in.uv + t * float2(0.5f, -0.5f)) +\n"
"               src.sample(s, in.uv + t * float2(-0.5f, 0.5f)) + src.sample(s, in.uv + t * float2(0.5f, 0.5f));\n"
"    return c * 0.25f;\n"
"}\n"
"fragment float4 f_composite(QOut in [[stage_in]], texture2d<float> hdr [[texture(0)]], texture2d<float> bloom [[texture(1)]],\n"
"                            sampler s [[sampler(0)]]) {\n"
"    float3 c = hdr.sample(s, in.uv).rgb + 0.6f * bloom.sample(s, in.uv).rgb;\n"
"    return float4(c / (1.0f + c), 1.0f);\n"
"}\n";

typedef struct {
	simd_float4x4 viewProj, lightViewProj;
	simd_float4 lightDir, params;
} EngineUniforms;

/* right-handed, looking down -z, depth 0..1 as Metal's */
static simd_float4x4
engine_perspective(float fovy, float aspect, float near, float far)
{
	float ys = 1.0f / tanf(fovy * 0.5f), xs = ys / aspect, zs = far / (near - far);

	return (simd_float4x4){ { { xs, 0, 0, 0 }, { 0, ys, 0, 0 }, { 0, 0, zs, -1 }, { 0, 0, near * zs, 0 } } };
}

static simd_float4x4
engine_ortho(float half, float near, float far)
{
	return (simd_float4x4){ { { 1 / half, 0, 0, 0 }, { 0, 1 / half, 0, 0 }, { 0, 0, -1 / (far - near), 0 },
	    { 0, 0, -near / (far - near), 1 } } };
}

static simd_float4x4
engine_look_at(simd_float3 eye, simd_float3 center, simd_float3 up)
{
	simd_float3 f = simd_normalize(center - eye), s = simd_normalize(simd_cross(f, up)), u = simd_cross(s, f);

	return (simd_float4x4){ { { s.x, u.x, -f.x, 0 }, { s.y, u.y, -f.y, 0 }, { s.z, u.z, -f.z, 0 },
	    { -simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1 } } };
}

/* the engine's frames for `seconds`: W x H offscreen with every check (layer nil), or into a CAMetalLayer's drawables,
 * presented, where what counts is that every frame completes and how many there were */
static void
engine_run(MetalTest *t, unsigned W, unsigned H, CAMetalLayer *layer, double seconds)
{
	enum { BLOOM = 4, PARTICLES = 1024 };
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLCommandQueue> queue;
	id<MTLComputePipelineState> particles;
	id<MTLRenderPipelineState> shadowPipe, mainPipe, particlePipe, downPipe, upPipe, compositePipe;
	id<MTLDepthStencilState> depthWrite, depthRead;
	id<MTLTexture> shadowMap, msaaColor, msaaDepth, hdr, bloom, albedo, composite, bloomLevel[BLOOM];
	id<MTLSamplerState> linear, trilinear;
	id<MTLBuffer> particleBuffer, args;
	NSMutableArray<id<MTLCommandBuffer>> *inFlight = [NSMutableArray array];
	__block unsigned failed = 0;
	__block NSString *firstError = nil;
	unsigned frames = 0;
	float firstY;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kEngineSource options:nil error:&error]) == nil) {
		[t fail:@"the engine's shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	queue = [g_device newCommandQueue];

	/* pipelines; each refusal named (no goto: ARC will not jump past the strong locals below) */
#define ENGINE_REFUSED(what) do { \
		[t fail:@"%@ refused: %@", what, error.localizedDescription ?: @"nil, no error"]; \
		return; \
	} while (0)
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];

	particles = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_particles"] error:&error];
	if (particles == nil) {
		ENGINE_REFUSED(@"k_particles");
	}
	p.vertexFunction = [lib newFunctionWithName:@"v_shadow"];
	p.fragmentFunction = nil;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	if ((shadowPipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		ENGINE_REFUSED(@"the depth-only shadow pipeline (no fragment function)");
	}
	p = [MTLRenderPipelineDescriptor new];
	p.vertexFunction = [lib newFunctionWithName:@"v_main"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_main"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	p.rasterSampleCount = 4;
	if ((mainPipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		ENGINE_REFUSED(@"the 4x MSAA main pipeline");
	}
	p.vertexFunction = [lib newFunctionWithName:@"v_particle"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_particle"];
	p.colorAttachments[0].blendingEnabled = YES;
	p.colorAttachments[0].sourceRGBBlendFactor = p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].destinationRGBBlendFactor = p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
	if ((particlePipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		ENGINE_REFUSED(@"the additive particle pipeline");
	}
	p = [MTLRenderPipelineDescriptor new];
	p.vertexFunction = [lib newFunctionWithName:@"v_quad"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_down"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
	if ((downPipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		ENGINE_REFUSED(@"the bloom downsample pipeline");
	}
	p.colorAttachments[0].blendingEnabled = YES;
	p.colorAttachments[0].sourceRGBBlendFactor = p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].destinationRGBBlendFactor = p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
	if ((upPipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		ENGINE_REFUSED(@"the bloom upsample pipeline");
	}
	p = [MTLRenderPipelineDescriptor new];
	p.vertexFunction = [lib newFunctionWithName:@"v_quad"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_composite"];
	p.colorAttachments[0].pixelFormat = layer != nil ? layer.pixelFormat : MTLPixelFormatRGBA8Unorm_sRGB;
	if ((compositePipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		ENGINE_REFUSED(@"the sRGB composite pipeline");
	}
#undef ENGINE_REFUSED
	{
		MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];

		d.depthCompareFunction = MTLCompareFunctionLess;
		d.depthWriteEnabled = YES;
		depthWrite = [g_device newDepthStencilStateWithDescriptor:d];
		d.depthWriteEnabled = NO;
		depthRead = [g_device newDepthStencilStateWithDescriptor:d];
	}

	/* textures */
	{
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:512
		    height:512 mipmapped:NO];

		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		d.storageMode = MTLStorageModePrivate;
		shadowMap = [g_device newTextureWithDescriptor:d];
		d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
		d.textureType = MTLTextureType2DMultisample;
		d.sampleCount = 4;
		d.usage = MTLTextureUsageRenderTarget;
		d.storageMode = MTLStorageModePrivate;
		msaaColor = [g_device newTextureWithDescriptor:d];
		d.pixelFormat = MTLPixelFormatDepth32Float;
		msaaDepth = [g_device newTextureWithDescriptor:d];
		d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		hdr = [g_device newTextureWithDescriptor:d];
		d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W / 2 height:H / 2
		    mipmapped:YES];
		d.mipmapLevelCount = BLOOM;
		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		bloom = [g_device newTextureWithDescriptor:d];
		d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:W height:H
		    mipmapped:NO];
		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		composite = [g_device newTextureWithDescriptor:d];
		d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:YES];
		d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
		albedo = [g_device newTextureWithDescriptor:d];
	}
	if (shadowMap == nil || msaaColor == nil || msaaDepth == nil || hdr == nil || bloom == nil || composite == nil ||
	    albedo == nil) {
		[t fail:@"textures: shadow %@, msaa colour %@, msaa depth %@, hdr %@, bloom %@, composite %@, albedo %@",
		    shadowMap ? @"ok" : @"nil", msaaColor ? @"ok" : @"nil", msaaDepth ? @"ok" : @"nil", hdr ? @"ok" : @"nil",
		    bloom ? @"ok" : @"nil", composite ? @"ok" : @"nil", albedo ? @"ok" : @"nil"];
		return;
	}
	for (unsigned k = 0; k < BLOOM; k++) {
		bloomLevel[k] = [bloom newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Float textureType:MTLTextureType2D
						      levels:NSMakeRange(k, 1) slices:NSMakeRange(0, 1)];
		if (bloomLevel[k] == nil) {
			[t fail:@"no view of bloom level %u", k];
			return;
		}
	}
	{
		unsigned char *px = malloc(64 * 64 * 4);

		for (unsigned i = 0; i < 64 * 64; i++) {
			BOOL on = ((i % 64) / 8 + (i / 64) / 8) % 2 == 0;

			px[i * 4] = on ? 230 : 90;
			px[i * 4 + 1] = on ? 200 : 110;
			px[i * 4 + 2] = on ? 170 : 140;
			px[i * 4 + 3] = 255;
		}
		[albedo replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:px bytesPerRow:64 * 4];
		free(px);
	}
	{
		MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];

		s.minFilter = s.magFilter = MTLSamplerMinMagFilterLinear;
		s.sAddressMode = s.tAddressMode = MTLSamplerAddressModeClampToEdge;
		linear = [g_device newSamplerStateWithDescriptor:s];
		s.mipFilter = MTLSamplerMipFilterLinear;
		s.sAddressMode = s.tAddressMode = MTLSamplerAddressModeRepeat;
		trilinear = [g_device newSamplerStateWithDescriptor:s];
	}
	particleBuffer = [g_device newBufferWithLength:PARTICLES * 32 options:MTLResourceStorageModeShared];
	args = [g_device newBufferWithLength:16 options:MTLResourceStorageModeShared];
	memset(args.contents, 0, 16);
	{
		float *q = particleBuffer.contents;

		srand(7);
		for (unsigned i = 0; i < PARTICLES; i++, q += 8) {
			q[0] = (float)(rand() % 1000) / 250.0f - 2.0f;
			q[1] = 2.0f + (float)(rand() % 1000) / 500.0f;
			q[2] = (float)(rand() % 1000) / 250.0f - 2.0f;
			q[4] = (float)(rand() % 1000) / 500.0f - 1.0f;
			q[5] = (float)(rand() % 1000) / 250.0f;
			q[6] = (float)(rand() % 1000) / 500.0f - 1.0f;
		}
		firstY = ((float *)particleBuffer.contents)[1];
	}
	{
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLBlitCommandEncoder> e = [b blitCommandEncoder];

		[e generateMipmapsForTexture:albedo];
		[e endEncoding];
		[b commit];
	}

	/* the frames */
	CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
	simd_float4x4 proj = engine_perspective(1.0f, (float)W / H, 0.1f, 60.0f);
	simd_float3 light = simd_normalize((simd_float3){ -0.4f, -1.0f, -0.3f });
	simd_float4x4 lightVP = simd_mul(engine_ortho(9.0f, 0.1f, 40.0f),
	    engine_look_at(-light * 15.0f, (simd_float3){ 0, 0, 0 }, (simd_float3){ 0, 0, 1 }));

	unsigned noDrawable = 0;

	while (frames < (layer != nil ? 100000u : 240u) && CFAbsoluteTimeGetCurrent() - started < seconds) {
		/* on screen: a drawable a frame, as a game takes one (nextDrawable waits for one to come back) */
		id<CAMetalDrawable> drawable = nil;

		if (layer != nil) {
			/* (Core Animation commits on this thread's run loop between frames) */
			[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate date]];
			if ((drawable = [layer nextDrawable]) == nil) {
				noDrawable++;
				continue;
			}
		}
		float a = 0.3f + 0.02f * frames;
		EngineUniforms u = {
			.viewProj = simd_mul(proj, engine_look_at((simd_float3){ 11 * cosf(a), 7, 11 * sinf(a) }, (simd_float3){ 0, 0.5f, 0 },
			    (simd_float3){ 0, 1, 0 })),
			.lightViewProj = lightVP,
			.lightDir = { light.x, light.y, light.z, 0 },
			.params = { 1.0f / 60.0f, 0, 0, 0 },
		};
		/* (its own buffer, let go of at the end of this iteration: the command buffer keeps it, as Metal's does) */
		id<MTLBuffer> ub = [g_device newBufferWithBytes:&u length:sizeof(u) options:MTLResourceStorageModeShared];
		id<MTLCommandBuffer> b = [queue commandBuffer];
		const uint32_t box = 0, ground = 1;

		{
			id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

			[e setComputePipelineState:particles];
			[e setBuffer:particleBuffer offset:0 atIndex:0];
			[e setBuffer:args offset:0 atIndex:1];
			[e setBuffer:ub offset:0 atIndex:2];
			[e dispatchThreadgroups:MTLSizeMake(PARTICLES / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[e endEncoding];
		}
		{
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLRenderCommandEncoder> e;

			pass.depthAttachment.texture = shadowMap;
			pass.depthAttachment.loadAction = MTLLoadActionClear;
			pass.depthAttachment.storeAction = MTLStoreActionStore;
			pass.depthAttachment.clearDepth = 1.0;
			e = [b renderCommandEncoderWithDescriptor:pass];
			[e setRenderPipelineState:shadowPipe];
			[e setDepthStencilState:depthWrite];
			[e setVertexBuffer:ub offset:0 atIndex:1];
			[e setVertexBytes:&box length:4 atIndex:2];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:16];
			[e endEncoding];
		}
		{
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLRenderCommandEncoder> e;

			pass.colorAttachments[0].texture = msaaColor;
			pass.colorAttachments[0].resolveTexture = hdr;
			pass.colorAttachments[0].loadAction = MTLLoadActionClear;
			pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
			pass.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.07, 0.12, 1);
			pass.depthAttachment.texture = msaaDepth;
			pass.depthAttachment.loadAction = MTLLoadActionClear;
			pass.depthAttachment.storeAction = MTLStoreActionDontCare;
			pass.depthAttachment.clearDepth = 1.0;
			e = [b renderCommandEncoderWithDescriptor:pass];
			[e setRenderPipelineState:mainPipe];
			[e setDepthStencilState:depthWrite];
			[e setVertexBuffer:ub offset:0 atIndex:1];
			[e setFragmentBuffer:ub offset:0 atIndex:0];
			[e setFragmentTexture:albedo atIndex:0];
			[e setFragmentTexture:shadowMap atIndex:1];
			[e setFragmentSamplerState:trilinear atIndex:0];
			[e setVertexBytes:&ground length:4 atIndex:2];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36];
			[e setVertexBytes:&box length:4 atIndex:2];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:16];
			[e setRenderPipelineState:particlePipe];
			[e setDepthStencilState:depthRead];
			[e setVertexBuffer:particleBuffer offset:0 atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:args indirectBufferOffset:0];
			[e endEncoding];
		}
		for (int k = 0; k < BLOOM; k++) {
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLRenderCommandEncoder> e;

			pass.colorAttachments[0].texture = bloom;
			pass.colorAttachments[0].level = (NSUInteger)k;
			pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
			pass.colorAttachments[0].storeAction = MTLStoreActionStore;
			e = [b renderCommandEncoderWithDescriptor:pass];
			[e setRenderPipelineState:downPipe];
			[e setFragmentTexture:k == 0 ? hdr : bloomLevel[k - 1] atIndex:0];
			[e setFragmentSamplerState:linear atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
		}
		for (int k = BLOOM - 1; k > 0; k--) {
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLRenderCommandEncoder> e;

			pass.colorAttachments[0].texture = bloom;
			pass.colorAttachments[0].level = (NSUInteger)(k - 1);
			pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
			pass.colorAttachments[0].storeAction = MTLStoreActionStore;
			e = [b renderCommandEncoderWithDescriptor:pass];
			[e setRenderPipelineState:upPipe];
			[e setFragmentTexture:bloomLevel[k] atIndex:0];
			[e setFragmentSamplerState:linear atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
		}
		{
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLRenderCommandEncoder> e;

			pass.colorAttachments[0].texture = drawable != nil ? drawable.texture : composite;
			pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
			pass.colorAttachments[0].storeAction = MTLStoreActionStore;
			e = [b renderCommandEncoderWithDescriptor:pass];
			[e setRenderPipelineState:compositePipe];
			[e setFragmentTexture:hdr atIndex:0];
			[e setFragmentTexture:bloomLevel[0] atIndex:1];
			[e setFragmentSamplerState:linear atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
		}
		if (drawable != nil) {
			[b presentDrawable:drawable];
		}
		[b addCompletedHandler:^(id<MTLCommandBuffer> done) {
			if (done.status != MTLCommandBufferStatusCompleted) {
				@synchronized (inFlight) {
					if (failed++ == 0) {
						firstError = [NSString stringWithFormat:@"status %ld: %@", (long)done.status,
						    done.error.localizedDescription ?: @"no error"];
					}
				}
			}
		}];
		[b commit];
		frames++;
		[inFlight addObject:b];
		if (inFlight.count > 2) {
			[inFlight[0] waitUntilCompleted];
			[inFlight removeObjectAtIndex:0];
		}
	}
	for (id<MTLCommandBuffer> b in inFlight) {
		[b waitUntilCompleted];
	}
	double took = CFAbsoluteTimeGetCurrent() - started;

	if (layer != nil) {
		/* on screen: every frame completed, and how many a second */
		if (failed != 0 || frames == 0) {
			[t fail:@"%u of %u frames failed (the first: %@); %u times no drawable", failed, frames,
			    firstError ?: @"none", noDrawable];
		} else {
			[t pass:@"%u engine frames at %ux%u on screen in %.1f s: %.1f a second (%u times no drawable), every one "
			    "completed", frames, W, H, took, frames / took, noDrawable];
		}
		return;
	}

	/* what came of it */
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	unsigned lit = 0, distinct = 0;
	unsigned char *px = malloc(W * H * 4);
	float bloomPeak = 0;
	uint16_t *level3 = calloc((W / 16) * (H / 16) * 4, sizeof(uint16_t));
	float y = ((float *)particleBuffer.contents)[1];

	if (failed != 0) {
		[bad addObject:[NSString stringWithFormat:@"%u of %u frames failed (the first: %@)", failed, frames, firstError]];
	}
	[composite getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	for (unsigned i = 0; i < W * H; i++) {
		unsigned l = (px[i * 4] * 2 + px[i * 4 + 1] * 5 + px[i * 4 + 2]) / 8;

		lit += l > 40;
		distinct += i > 0 && memcmp(px + i * 4, px + (i - 1) * 4, 3) != 0;
	}
	free(px);
	[bloomLevel[BLOOM - 1] getBytes:level3 bytesPerRow:(W / 16) * 8 fromRegion:MTLRegionMake2D(0, 0, W / 16, H / 16)
			  mipmapLevel:0];
	for (unsigned i = 0; i < (W / 16) * (H / 16) * 4; i++) {
		__fp16 h;

		memcpy(&h, &level3[i], 2);
		bloomPeak = MAX(bloomPeak, (float)h);
	}
	free(level3);
	if (fabsf(y - firstY) < 1e-4f) {
		[bad addObject:[NSString stringWithFormat:@"the particles did not move (y %.3f, as at the start)", y]];
	}
	if (lit < W * H / 10) {
		[bad addObject:[NSString stringWithFormat:@"the picture is dark: %u of %u pixels lit", lit, W * H]];
	}
	if (distinct < W * H / 20) {
		[bad addObject:[NSString stringWithFormat:@"the picture is flat: %u changes along its rows", distinct]];
	}
	if (!(bloomPeak > 0.0f)) {
		[bad addObject:@"the bloom chain's smallest level is empty"];
	}
	[t note:@"%u frames in %.2f s (%.0f a second): %u pixels lit, %u changes along the rows, bloom peak %.2f, particle 0 "
	    "at y %.2f (started %.2f)", frames, took, frames / took, lit, distinct, bloomPeak, y, firstY];
	if (bad.count == 0) {
		[t pass:@"%u engine frames (compute + indirect particles, depth-only shadow, 4x MSAA HDR with shadow compare, bloom "
		    "through mip levels, sRGB composite), %.0f a second, every one completed", frames, frames / took];
	} else {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
	}
}

static void
test_metal_engine(MetalTest *t)
{
	engine_run(t, 256, 256, nil, 2.0);
}

/*
 * The same frames as a game draws them: full screen, into a CAMetalLayer's drawables at the screen's own pixel size
 * (1125 x 2436 here), presented, for three seconds -- the number that says whether such a game would be playable, and
 * a hunt for whatever the size breaks (4x MSAA RGBA16Float and its depth at that size, a bloom chain half of it).
 */
static void engine_screen(MetalTest *t, NSUInteger drawables);

static void
test_metal_engine_screen(MetalTest *t)
{
	engine_screen(t, 3);
}

/*
 * The same with two drawables in the layer's rotation instead of Metal's three: on the K40 port a full-screen surface
 * is scanned out by the display engine only from one of four slots, two of which CoreAnimation's own surfaces hold, so
 * the third drawable's frames are copied by the processor (2026-11-09: 89 of 158 copied). What two drawables gain over
 * three is that copy.
 */
static void
test_metal_engine_screen2(MetalTest *t)
{
	engine_screen(t, 2);
}

static void
engine_screen(MetalTest *t, NSUInteger drawables)
{
	UIWindow *window = UIApplication.sharedApplication.keyWindow;
	CAMetalLayer *layer;
	CGFloat scale;

	if (g_device == nil || window == nil) {
		[t skip:@"%@", g_device == nil ? @"no device" : @"no window"];
		return;
	}
	scale = window.screen.nativeScale;
	layer = [CAMetalLayer layer];
	layer.device = g_device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
	layer.framebufferOnly = YES;
	layer.maximumDrawableCount = drawables;
	layer.frame = window.bounds;
	layer.contentsScale = scale;
	layer.drawableSize = CGSizeMake(window.bounds.size.width * scale, window.bounds.size.height * scale);
	[window.layer addSublayer:layer];
	[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
	engine_run(t, (unsigned)layer.drawableSize.width, (unsigned)layer.drawableSize.height, layer, 3.0);
	[layer removeFromSuperlayer];
	[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
}

#pragma mark metal.features: what an engine reaches for besides the frame above

/*
 * Five things engines use and nothing above checks, each with pixels known exactly (64x64 RGBA8 targets, nearest
 * sampling): a cube map sampled along four face directions (a skybox); one pass writing two colour attachments (a
 * G-buffer); a stencil written by one draw and tested by the next (a UI mask); a layer of a 2D texture array (decals,
 * terrain); and [[color(0)]] read back in the fragment shader -- framebuffer fetch, iOS's programmable blending.
 */
static NSString *const kFeaturesSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct QOut { float4 pos [[position]]; float2 uv; };\n"
"vertex QOut v_full(uint vid [[vertex_id]]) {\n"
"    float2 p = float2(float((vid << 1) & 2), float(vid & 2));\n"
"    QOut o; o.pos = float4(p * 2.0f - 1.0f, 0.0f, 1.0f); o.uv = float2(p.x, 1.0f - p.y); return o;\n"
"}\n"
"vertex QOut v_left(uint vid [[vertex_id]]) {\n"
"    uint c = vid % 6;\n"
"    float2 p = float2((c == 1 || c == 2 || c == 4) ? 1.0f : 0.0f, (c == 2 || c == 4 || c == 5) ? 1.0f : 0.0f);\n"
"    QOut o; o.pos = float4(p.x - 1.0f, p.y * 2.0f - 1.0f, 0.0f, 1.0f); o.uv = p; return o;\n"
"}\n"
"fragment float4 f_cube(QOut in [[stage_in]], texturecube<float> cube [[texture(0)]], sampler s [[sampler(0)]]) {\n"
"    bool right = in.uv.x >= 0.5f, bottom = in.uv.y >= 0.5f;\n"
"    float3 d = !bottom ? (!right ? float3(1, 0, 0) : float3(-1, 0, 0)) : (!right ? float3(0, 1, 0) : float3(0, 0, -1));\n"
"    return cube.sample(s, d);\n"
"}\n"
"struct Two { float4 a [[color(0)]]; float4 b [[color(1)]]; };\n"
"fragment Two f_two(QOut in [[stage_in]]) {\n"
"    Two o; o.a = float4(1.0f, 0.0f, 0.0f, 1.0f); o.b = float4(0.0f, 1.0f, 0.0f, 1.0f); return o;\n"
"}\n"
"vertex QOut v_right(uint vid [[vertex_id]]) {\n"
"    uint c = vid % 6;\n"
"    float2 p = float2((c == 1 || c == 2 || c == 4) ? 1.0f : 0.0f, (c == 2 || c == 4 || c == 5) ? 1.0f : 0.0f);\n"
"    QOut o; o.pos = float4(p.x, p.y * 2.0f - 1.0f, 0.0f, 1.0f); o.uv = p; return o;\n"
"}\n"
"fragment float4 f_red(QOut in [[stage_in]]) { return float4(1.0f, 0.0f, 0.0f, 1.0f); }\n"
"fragment float4 f_green(QOut in [[stage_in]]) { return float4(0.0f, 1.0f, 0.0f, 1.0f); }\n"
"fragment float4 f_blue(QOut in [[stage_in]]) { return float4(0.0f, 0.0f, 1.0f, 1.0f); }\n"
"fragment float4 f_layer(QOut in [[stage_in]], texture2d_array<float> arr [[texture(0)]], sampler s [[sampler(0)]]) {\n"
"    return arr.sample(s, in.uv, 2);\n"
"}\n"
"fragment float4 f_fetch(QOut in [[stage_in]], float4 dst [[color(0)]]) {\n"
"    return float4(1.0f - dst.rgb, 1.0f);\n"
"}\n";

/* how many of a 64x64 RGBA8 target's pixels in [x0,x1) x [y0,y1) are off r g b (one step allowed); the first such one */
static unsigned
features_off(const unsigned char *px, unsigned x0, unsigned x1, unsigned y0, unsigned y1, unsigned r, unsigned g, unsigned b,
    NSString **first)
{
	unsigned wrong = 0;

	for (unsigned y = y0; y < y1; y++) {
		for (unsigned x = x0; x < x1; x++) {
			const unsigned char *p = px + (y * 64 + x) * 4;

			if ((abs((int)p[0] - (int)r) > 1 || abs((int)p[1] - (int)g) > 1 || abs((int)p[2] - (int)b) > 1) &&
			    wrong++ == 0 && first != NULL) {
				*first = [NSString stringWithFormat:@"(%u,%u) %u %u %u", x, y, p[0], p[1], p[2]];
			}
		}
	}
	return wrong;
}

static void
test_metal_features(MetalTest *t)
{
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLCommandQueue> queue;
	NSMutableArray<NSString *> *bad = [NSMutableArray array], *good = [NSMutableArray array];
	MTLTextureDescriptor *rt = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64
	    height:64 mipmapped:NO];
	MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
	id<MTLSamplerState> nearest;
	unsigned char px[64 * 64 * 4];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kFeaturesSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	queue = [g_device newCommandQueue];
	rt.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	nearest = [g_device newSamplerStateWithDescriptor:sd];

	/* a pipeline of v_full (or another vertex function) and a fragment function, one or two RGBA8 targets, optionally
	 * with a depth/stencil format; nil and a sentence into bad when refused */
	id<MTLRenderPipelineState> (^pipe)(NSString *, NSString *, NSString *, unsigned, MTLPixelFormat) =
	    ^id<MTLRenderPipelineState>(NSString *what, NSString *vertex, NSString *fragment, unsigned colors, MTLPixelFormat zs) {
		    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		    NSError *e = nil;
		    id<MTLRenderPipelineState> s;

		    p.vertexFunction = [lib newFunctionWithName:vertex];
		    p.fragmentFunction = [lib newFunctionWithName:fragment];
		    for (unsigned i = 0; i < colors; i++) {
			    p.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA8Unorm;
		    }
		    p.depthAttachmentPixelFormat = zs;
		    p.stencilAttachmentPixelFormat = zs;
		    if ((s = [g_device newRenderPipelineStateWithDescriptor:p error:&e]) == nil) {
			    [bad addObject:[NSString stringWithFormat:@"%@: the pipeline was refused: %@", what,
				e.localizedDescription ?: @"nil, no error"]];
		    }
		    return s;
	    };
	/* a pass over `targets` (cleared to `clear`), `draw` making its draws; NO and a sentence when it did not complete */
	BOOL (^pass)(NSString *, NSArray<id<MTLTexture>> *, id<MTLTexture>, MTLClearColor, void (^)(id<MTLRenderCommandEncoder>)) =
	    ^BOOL(NSString *what, NSArray<id<MTLTexture>> *targets, id<MTLTexture> zs, MTLClearColor clear,
		void (^draw)(id<MTLRenderCommandEncoder>)) {
		    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		    id<MTLCommandBuffer> b = [queue commandBuffer];
		    id<MTLRenderCommandEncoder> e;
		    NSString *problem = nil;

		    for (NSUInteger i = 0; i < targets.count; i++) {
			    d.colorAttachments[i].texture = targets[i];
			    d.colorAttachments[i].loadAction = MTLLoadActionClear;
			    d.colorAttachments[i].storeAction = MTLStoreActionStore;
			    d.colorAttachments[i].clearColor = clear;
		    }
		    if (zs != nil) {
			    d.depthAttachment.texture = zs;
			    d.depthAttachment.loadAction = MTLLoadActionClear;
			    d.depthAttachment.clearDepth = 1.0;
			    d.depthAttachment.storeAction = MTLStoreActionDontCare;
			    d.stencilAttachment.texture = zs;
			    d.stencilAttachment.loadAction = MTLLoadActionClear;
			    d.stencilAttachment.clearStencil = 0;
			    d.stencilAttachment.storeAction = MTLStoreActionDontCare;
		    }
		    e = [b renderCommandEncoderWithDescriptor:d];
		    draw(e);
		    [e endEncoding];
		    if (!finish(b, &problem)) {
			    [bad addObject:[NSString stringWithFormat:@"%@: %@", what, problem]];
			    return NO;
		    }
		    return YES;
	    };

	/* 1. a cube map, its six faces six colours, sampled along +X, -X, +Y and -Z */
	{
		static const unsigned face[6][3] = { { 200, 30, 30 }, { 30, 200, 30 }, { 30, 30, 200 }, { 200, 200, 30 },
			{ 200, 30, 200 }, { 30, 200, 200 } };
		MTLTextureDescriptor *cd = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:8
		    mipmapped:NO];
		id<MTLTexture> cube = [g_device newTextureWithDescriptor:cd], target = [g_device newTextureWithDescriptor:rt];
		id<MTLRenderPipelineState> s = pipe(@"cube map", @"v_full", @"f_cube", 1, MTLPixelFormatInvalid);
		unsigned char fill[8 * 8 * 4];

		for (unsigned f = 0; f < 6; f++) {
			for (unsigned i = 0; i < 64; i++) {
				fill[i * 4] = (unsigned char)face[f][0];
				fill[i * 4 + 1] = (unsigned char)face[f][1];
				fill[i * 4 + 2] = (unsigned char)face[f][2];
				fill[i * 4 + 3] = 255;
			}
			[cube replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:f withBytes:fill bytesPerRow:32
			      bytesPerImage:256];
		}
		if (s != nil && pass(@"cube map", @[ target ], nil, MTLClearColorMake(0, 0, 0, 1), ^(id<MTLRenderCommandEncoder> e) {
			    [e setRenderPipelineState:s];
			    [e setFragmentTexture:cube atIndex:0];
			    [e setFragmentSamplerState:nearest atIndex:0];
			    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    })) {
			NSString *first = nil;
			unsigned wrong;

			[target getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
			wrong = features_off(px, 2, 30, 2, 30, face[0][0], face[0][1], face[0][2], &first) +
			    features_off(px, 34, 62, 2, 30, face[1][0], face[1][1], face[1][2], &first) +
			    features_off(px, 2, 30, 34, 62, face[2][0], face[2][1], face[2][2], &first) +
			    features_off(px, 34, 62, 34, 62, face[5][0], face[5][1], face[5][2], &first);
			if (wrong == 0) {
				[good addObject:@"cube map"];
			} else {
				[bad addObject:[NSString stringWithFormat:@"cube map: %u of 3136 pixels off the faces' colours, the first %@ "
				    "(+X 200 30 30 / -X 30 200 30 / +Y 30 30 200 / -Z 30 200 200 by quarter)", wrong, first]];
			}
		}
	}
	/* 2. two colour attachments from one pass */
	{
		id<MTLTexture> a = [g_device newTextureWithDescriptor:rt], b = [g_device newTextureWithDescriptor:rt];
		id<MTLRenderPipelineState> s = pipe(@"two attachments", @"v_full", @"f_two", 2, MTLPixelFormatInvalid);

		if (s != nil && pass(@"two attachments", @[ a, b ], nil, MTLClearColorMake(0, 0, 0, 1), ^(id<MTLRenderCommandEncoder> e) {
			    [e setRenderPipelineState:s];
			    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    })) {
			NSString *first = nil;
			unsigned wrong;

			[a getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
			wrong = features_off(px, 0, 64, 0, 64, 255, 0, 0, &first);
			[b getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
			wrong += features_off(px, 0, 64, 0, 64, 0, 255, 0, &first);
			if (wrong == 0) {
				[good addObject:@"two attachments"];
			} else {
				[bad addObject:[NSString stringWithFormat:@"two attachments: %u of 8192 pixels wrong, the first %@ (red in the "
				    "first, green in the second)", wrong, first]];
			}
		}
	}
	/* 3. a stencil written by one draw (the left half, colour green) and tested by the next (blue where it is 1) */
	{
		MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
		    width:64 height:64 mipmapped:NO];
		MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
		id<MTLTexture> target = [g_device newTextureWithDescriptor:rt], zs;
		id<MTLRenderPipelineState> green = pipe(@"stencil", @"v_left", @"f_green", 1, MTLPixelFormatDepth32Float_Stencil8),
		    blue = pipe(@"stencil", @"v_full", @"f_blue", 1, MTLPixelFormatDepth32Float_Stencil8);
		id<MTLDepthStencilState> write, test;

		zd.usage = MTLTextureUsageRenderTarget;
		zd.storageMode = MTLStorageModePrivate;
		zs = [g_device newTextureWithDescriptor:zd];
		dd.depthCompareFunction = MTLCompareFunctionAlways;
		dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
		dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
		dd.backFaceStencil = dd.frontFaceStencil;
		write = [g_device newDepthStencilStateWithDescriptor:dd];
		dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
		dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
		dd.backFaceStencil = dd.frontFaceStencil;
		test = [g_device newDepthStencilStateWithDescriptor:dd];
		if (zs == nil) {
			[bad addObject:@"stencil: no Depth32Float_Stencil8 texture"];
		} else if (green != nil && blue != nil &&
		    pass(@"stencil", @[ target ], zs, MTLClearColorMake(0, 0, 0, 1), ^(id<MTLRenderCommandEncoder> e) {
			    [e setStencilReferenceValue:1];
			    [e setRenderPipelineState:green];
			    [e setDepthStencilState:write];
			    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
			    [e setRenderPipelineState:blue];
			    [e setDepthStencilState:test];
			    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    })) {
			NSString *first = nil;
			unsigned wrong;

			[target getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
			wrong = features_off(px, 0, 31, 0, 64, 0, 0, 255, &first) + features_off(px, 33, 64, 0, 64, 0, 0, 0, &first);
			if (wrong == 0) {
				[good addObject:@"stencil"];
			} else {
				[bad addObject:[NSString stringWithFormat:@"stencil: %u of 3968 pixels wrong, the first %@ (blue on the left "
				    "where the stencil was written, black on the right)", wrong, first]];
			}
		}
	}
	/* 4. layer 2 of a three-layer 2D texture array */
	{
		MTLTextureDescriptor *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4
		    height:4 mipmapped:NO];
		id<MTLTexture> arr, target = [g_device newTextureWithDescriptor:rt];
		id<MTLRenderPipelineState> s = pipe(@"texture array", @"v_full", @"f_layer", 1, MTLPixelFormatInvalid);
		unsigned char fill[4 * 4 * 4];

		ad.textureType = MTLTextureType2DArray;
		ad.arrayLength = 3;
		arr = [g_device newTextureWithDescriptor:ad];
		for (unsigned l = 0; l < 3; l++) {
			for (unsigned i = 0; i < 16; i++) {
				fill[i * 4] = (unsigned char)(l == 2 ? 40 : 250);
				fill[i * 4 + 1] = (unsigned char)(l == 2 ? 160 : 250);
				fill[i * 4 + 2] = (unsigned char)(l == 2 ? 220 : 250);
				fill[i * 4 + 3] = 255;
			}
			[arr replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 slice:l withBytes:fill bytesPerRow:16 bytesPerImage:64];
		}
		if (s != nil && pass(@"texture array", @[ target ], nil, MTLClearColorMake(0, 0, 0, 1), ^(id<MTLRenderCommandEncoder> e) {
			    [e setRenderPipelineState:s];
			    [e setFragmentTexture:arr atIndex:0];
			    [e setFragmentSamplerState:nearest atIndex:0];
			    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		    })) {
			NSString *first = nil;
			unsigned wrong;

			[target getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
			if ((wrong = features_off(px, 0, 64, 0, 64, 40, 160, 220, &first)) == 0) {
				[good addObject:@"texture array"];
			} else {
				[bad addObject:[NSString stringWithFormat:@"texture array: %u of 4096 pixels off layer 2's 40 160 220, the "
				    "first %@", wrong, first]];
			}
		}
	}
	/* 5. framebuffer fetch: the cleared colour read back by the fragment shader and inverted */
	{
		id<MTLTexture> target = [g_device newTextureWithDescriptor:rt];
		id<MTLRenderPipelineState> s = pipe(@"framebuffer fetch", @"v_full", @"f_fetch", 1, MTLPixelFormatInvalid);

		if (s != nil && pass(@"framebuffer fetch", @[ target ], nil, MTLClearColorMake(0.25, 0.5, 0.75, 1),
			^(id<MTLRenderCommandEncoder> e) {
				[e setRenderPipelineState:s];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			})) {
			NSString *first = nil;
			unsigned wrong;

			[target getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
			if ((wrong = features_off(px, 0, 64, 0, 64, 191, 128, 64, &first)) == 0) {
				[good addObject:@"framebuffer fetch"];
			} else {
				[bad addObject:[NSString stringWithFormat:@"framebuffer fetch: %u of 4096 pixels off 191 128 64 (the clear "
				    "0.25 0.5 0.75 inverted), the first %@", wrong, first]];
			}
		}
	}

	if (bad.count == 0) {
		[t pass:@"%@: every pixel", [good componentsJoinedByString:@", "]];
	} else {
		if (good.count > 0) {
			[t note:@"right: %@", [good componentsJoinedByString:@", "]];
		}
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
	}
}

/*
 * A parallel render pass (MTLParallelRenderCommandEncoder, on the K40 port nil until 11-09): two sub-encoders of one
 * pass, the SECOND made encoding first, on another thread -- the right half green -- and then the first: a clear to blue
 * (the pass's load action) and the left half red. Metal runs sub-encoders in the order they were made, so the picture
 * is red | green; run in the order their commands arrived, the first's clear would have wiped the green to blue.
 */
static void
test_metal_parallel(MetalTest *t)
{
	NSError *error = nil;
	id<MTLLibrary> lib;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> red, green;
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64
	    height:64 mipmapped:NO];
	id<MTLTexture> target;
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLCommandBuffer> buffer;
	id<MTLParallelRenderCommandEncoder> par;
	id<MTLRenderCommandEncoder> first, second;
	NSString *problem = nil, *firstOff = nil;
	unsigned char px[64 * 64 * 4];
	unsigned wrong;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kFeaturesSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	p.vertexFunction = [lib newFunctionWithName:@"v_left"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_red"];
	red = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.vertexFunction = [lib newFunctionWithName:@"v_right"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_green"];
	green = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	if (red == nil || green == nil) {
		[t fail:@"pipelines refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	target = [g_device newTextureWithDescriptor:td];
	d.colorAttachments[0].texture = target;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
	buffer = [[g_device newCommandQueue] commandBuffer];
	if ((par = [buffer parallelRenderCommandEncoderWithDescriptor:d]) == nil) {
		[t fail:@"-parallelRenderCommandEncoderWithDescriptor: gave nil"];
		return;
	}
	first = [par renderCommandEncoder];
	second = [par renderCommandEncoder];
	if (first == nil || second == nil) {
		[t fail:@"-renderCommandEncoder of the parallel encoder gave nil"];
		return;
	}
	{
		dispatch_group_t g = dispatch_group_create();

		dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			[second setRenderPipelineState:green];
			[second drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
			[second endEncoding];
		});
		dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
	}
	[first setRenderPipelineState:red];
	[first drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[first endEncoding];
	[par endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
	wrong = features_off(px, 0, 31, 0, 64, 255, 0, 0, &firstOff) + features_off(px, 33, 64, 0, 64, 0, 255, 0, &firstOff);
	if (wrong == 0) {
		[t pass:@"two sub-encoders, the second encoded first on another thread: red | green, in the order they were made"];
	} else {
		[t fail:@"%u of 3968 pixels wrong, the first %@ (red on the left, green on the right; blue on the right means the "
		    "sub-encoders ran in the order they encoded)", wrong, firstOff];
	}
}

/* metal.mtkview's delegate: each frame cleared to a colour of its own and presented, counted */
@interface MetalViewCounter : NSObject <MTKViewDelegate>
@property (nonatomic) id<MTLCommandQueue> queue;
@property (nonatomic) unsigned frames, completed, failed;
@property (nonatomic, copy) NSString *problem;
@end

@implementation MetalViewCounter

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size
{
	(void)view;
	(void)size;
}

- (void)drawInMTKView:(MTKView *)view
{
	MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
	id<CAMetalDrawable> drawable = view.currentDrawable;
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> encoder;

	if (pass == nil || drawable == nil) {
		self.problem = pass == nil ? @"no currentRenderPassDescriptor" : @"no currentDrawable";
		return;
	}
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].clearColor = MTLClearColorMake((self.frames % 60) / 60.0, 0.3, 0.6, 1);
	buffer = [self.queue commandBuffer];
	encoder = [buffer renderCommandEncoderWithDescriptor:pass];
	[encoder endEncoding];
	[buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
		dispatch_async(dispatch_get_main_queue(), ^{
			if (done.status == MTLCommandBufferStatusCompleted) {
				self.completed++;
			} else {
				self.failed++;
			}
		});
	}];
	[buffer presentDrawable:drawable];
	[buffer commit];
	self.frames++;
}

@end

/*
 * MTKView drawing continuously on this device: a 120x120 view for two seconds at the top left, every frame cleared and
 * presented; how many came, how many completed. (The plan's "MTKView 连续画": what a Metal game's loop is.)
 */
static void
test_metal_mtkview(MetalTest *t)
{
	UIWindow *window = UIApplication.sharedApplication.keyWindow;
	MetalViewCounter *counter;
	MTKView *view;
	CFAbsoluteTime began;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if (NSClassFromString(@"MTKView") == nil || window == nil) {
		[t skip:@"%@", window == nil ? @"no window" : @"no MetalKit"];
		return;
	}
	counter = [MetalViewCounter new];
	counter.queue = [g_device newCommandQueue];
	view = [[MTKView alloc] initWithFrame:CGRectMake(0, 120, 120, 120) device:g_device];
	view.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
	view.preferredFramesPerSecond = 60;
	view.delegate = counter;
	[window addSubview:view];
	began = CFAbsoluteTimeGetCurrent();
	/* (the tests run on the main thread one after the other; the view's display link needs its run loop) */
	while (CFAbsoluteTimeGetCurrent() - began < 2.0 && counter.problem == nil) {
		[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
	}
	view.paused = YES;
	[view removeFromSuperview];
	/* the last frames' completion handlers */
	[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
	if (counter.problem != nil) {
		[t fail:@"after %u frames: %@", counter.frames, counter.problem];
	} else if (counter.frames >= 60 && counter.failed == 0 && counter.completed + 4 >= counter.frames) {
		[t pass:@"%u frames in 2 s (%.0f a second), %u completed, none failed", counter.frames, counter.frames / 2.0,
		    counter.completed];
	} else {
		[t fail:@"%u frames in 2 s, %u completed, %u failed (60 or more wanted, all completed)", counter.frames,
		    counter.completed, counter.failed];
	}
}

/* SceneKit asked for Metal: what it chose, and a snapshot of a magenta box on black */
static void
test_metal_scenekit(MetalTest *t)
{
	SCNView *view;
	SCNScene *scene;
	SCNNode *box, *camera;
	UIImage *snapshot;
	unsigned char pixel[4] = { 0 };
	CGContextRef context;
	CGColorSpaceRef rgb;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if (NSClassFromString(@"SCNView") == nil) {
		[t skip:@"no SceneKit"];
		return;
	}
	view = [[SCNView alloc] initWithFrame:CGRectMake(0, 0, 64, 64)
	    options:@{ SCNPreferredRenderingAPIKey: @(SCNRenderingAPIMetal), SCNPreferredDeviceKey: g_device }];
	[t note:@"renderingAPI %@, device %@", view.renderingAPI == SCNRenderingAPIMetal ? @"Metal" : @"OpenGL ES",
	    view.device.name ?: @"none"];
	if (view.renderingAPI != SCNRenderingAPIMetal) {
		if (check_gl_scenekit_used) {
			[t skip:@"SceneKit took OpenGL ES: the GPU tab's SCNViews ran first in this process, and SceneKit settles "
			    @"once; run the Metal tab first"];
		} else {
			[t fail:@"SceneKit took OpenGL ES though Metal was asked for"];
		}
		return;
	}
	scene = [SCNScene scene];
	box = [SCNNode nodeWithGeometry:[SCNBox boxWithWidth:1 height:1 length:1 chamferRadius:0]];
	box.geometry.firstMaterial.diffuse.contents = UIColor.magentaColor;
	box.geometry.firstMaterial.lightingModelName = SCNLightingModelConstant;
	[scene.rootNode addChildNode:box];
	camera = [SCNNode node];
	camera.camera = [SCNCamera camera];
	camera.position = SCNVector3Make(0, 0, 3);
	[scene.rootNode addChildNode:camera];
	view.scene = scene;
	view.pointOfView = camera;
	view.backgroundColor = UIColor.blackColor;
	if ((snapshot = [view snapshot]) == nil || snapshot.CGImage == NULL) {
		[t fail:@"snapshot: nothing"];
		return;
	}
	rgb = CGColorSpaceCreateDeviceRGB();
	context = CGBitmapContextCreate(pixel, 1, 1, 8, 4, rgb, kCGImageAlphaPremultipliedLast);
	CGContextDrawImage(context, CGRectMake(-(CGFloat)CGImageGetWidth(snapshot.CGImage) / 2,
	    -(CGFloat)CGImageGetHeight(snapshot.CGImage) / 2, CGImageGetWidth(snapshot.CGImage),
	    CGImageGetHeight(snapshot.CGImage)), snapshot.CGImage);
	CGContextRelease(context);
	CGColorSpaceRelease(rgb);
	if (pixel[0] > 200 && pixel[1] < 60 && pixel[2] > 200) {
		[t pass:@"SceneKit drew the box through this device: R G B %u %u %u in the middle", pixel[0], pixel[1], pixel[2]];
	} else {
		[t fail:@"the middle came back R G B A %u %u %u %u (magenta wanted)", pixel[0], pixel[1], pixel[2], pixel[3]];
	}
}

#pragma mark swizzled textures

static NSString *const kSwizzleSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 v_swz(uint vid [[vertex_id]]) {\n"
"    float2 p = float2((vid << 1) & 2, vid & 2);\n"
"    return float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"}\n"
"fragment float4 f_swz(float4 pos [[position]], texture2d<float> t [[texture(0)]]) {\n"
"    constexpr sampler s(filter::nearest);\n"
"    return t.sample(s, float2(pos.x / 4.0, 0.5));\n"
"}\n"
"fragment float4 f_swz_read(float4 pos [[position]], texture2d<float> t [[texture(0)]]) {\n"
"    return t.read(uint2(pos.x, 0));\n"
"}\n";

/* a 4 x 1 texture drawn through `pipe` into a 4 x 1 RGBA8 target, read back: NO and why when it did not run */
static BOOL
swizzle_draw(id<MTLRenderPipelineState> pipe, id<MTLTexture> source, unsigned char out[16], NSString **problem)
{
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4
	    height:1 mipmapped:NO];
	id<MTLTexture> target;
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
	id<MTLRenderCommandEncoder> e;

	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	target = [g_device newTextureWithDescriptor:td];
	d.colorAttachments[0].texture = target;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
	e = [buffer renderCommandEncoderWithDescriptor:d];
	[e setRenderPipelineState:pipe];
	[e setFragmentTexture:source atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	if (!finish(buffer, problem)) {
		return NO;
	}
	[target getBytes:out bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
	return YES;
}

/* what a swizzle channel reads from a texel of four bytes */
static unsigned char
swizzle_pick(const unsigned char texel[4], MTLTextureSwizzle s)
{
	return s == MTLTextureSwizzleZero ? 0 : s == MTLTextureSwizzleOne ? 255 : texel[s - MTLTextureSwizzleRed];
}

/*
 * MTLTextureSwizzleChannels, both ways Metal gives it: two views of an RGBA8 texture (-newTextureViewWithPixelFormat:
 * ...swizzle:, blue-green-red-alpha and zero-one-alpha-red) and an R8 texture made with MTLTextureDescriptor.swizzle
 * red-red-red-one (a grey picture out of one channel, what a framework does for a greyscale image) -- each drawn
 * through sample() and read(), which Metal both swizzles. Until 11-09 the driver ignored every swizzle.
 */
static void
test_metal_swizzle(MetalTest *t)
{
	static const unsigned char rgba[16] = { 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140, 150, 160 };
	static const unsigned char r8[4] = { 64, 128, 192, 255 };
	const MTLTextureSwizzleChannels swizzles[3] = {
		MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen, MTLTextureSwizzleRed,
		    MTLTextureSwizzleAlpha),
		MTLTextureSwizzleChannelsMake(MTLTextureSwizzleZero, MTLTextureSwizzleOne, MTLTextureSwizzleAlpha,
		    MTLTextureSwizzleRed),
		MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed, MTLTextureSwizzleRed,
		    MTLTextureSwizzleOne),
	};
	static const char *const names[3] = { "RGBA8 view b-g-r-a", "RGBA8 view 0-1-a-r", "R8 made r-r-r-1" };
	NSError *error = nil;
	id<MTLLibrary> lib;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> paths[2];
	MTLTextureDescriptor *td;
	id<MTLTexture> base, textures[3];
	NSString *problem = nil;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kSwizzleSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	p.vertexFunction = [lib newFunctionWithName:@"v_swz"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_swz"];
	paths[0] = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.fragmentFunction = [lib newFunctionWithName:@"f_swz_read"];
	paths[1] = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	if (paths[0] == nil || paths[1] == nil) {
		[t fail:@"pipelines refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:1 mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
	base = [g_device newTextureWithDescriptor:td];
	[base replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:rgba bytesPerRow:16];
	for (unsigned i = 0; i < 2; i++) {
		textures[i] = [base newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
		    levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1) swizzle:swizzles[i]];
	}
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:4 height:1 mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead;
	td.swizzle = swizzles[2];
	textures[2] = [g_device newTextureWithDescriptor:td];
	[textures[2] replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:r8 bytesPerRow:4];
	for (unsigned i = 0; i < 3; i++) {
		MTLTextureSwizzleChannels said;

		if (textures[i] == nil) {
			[t fail:@"%s: the device gave nil", names[i]];
			return;
		}
		said = textures[i].swizzle;
		if (said.red != swizzles[i].red || said.green != swizzles[i].green || said.blue != swizzles[i].blue ||
		    said.alpha != swizzles[i].alpha) {
			[wrong addObject:[NSString stringWithFormat:@"%s says swizzle %u %u %u %u", names[i], said.red, said.green,
			    said.blue, said.alpha]];
		}
		for (unsigned path = 0; path < 2; path++) {
			unsigned char got[16], want[16];
			unsigned off = 0;

			for (unsigned x = 0; x < 4; x++) {
				const unsigned char texel[4] = { i < 2 ? rgba[x * 4] : r8[x], i < 2 ? rgba[x * 4 + 1] : 0,
				    i < 2 ? rgba[x * 4 + 2] : 0, i < 2 ? rgba[x * 4 + 3] : 255 };

				want[x * 4] = swizzle_pick(texel, swizzles[i].red);
				want[x * 4 + 1] = swizzle_pick(texel, swizzles[i].green);
				want[x * 4 + 2] = swizzle_pick(texel, swizzles[i].blue);
				want[x * 4 + 3] = swizzle_pick(texel, swizzles[i].alpha);
			}
			if (!swizzle_draw(paths[path], textures[i], got, &problem)) {
				[t fail:@"%s through %s: %@", names[i], path == 0 ? "sample()" : "read()", problem];
				return;
			}
			for (unsigned k = 0; k < 16; k++) {
				off += abs((int)got[k] - (int)want[k]) > 1;
			}
			if (off != 0) {
				[wrong addObject:[NSString stringWithFormat:@"%s through %s: texel 0 %u %u %u %u, wanted %u %u %u %u",
				    names[i], path == 0 ? "sample()" : "read()", got[0], got[1], got[2], got[3], want[0], want[1],
				    want[2], want[3]]];
			}
		}
	}
	if (wrong.count == 0) {
		[t pass:@"three swizzles (two views, one descriptor's), each through sample() and read(): every texel right"];
	} else {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
	}
}

#pragma mark textures in the vertex stage

static NSString *const kVertexTextureSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VOut { float4 pos [[position]]; float4 color; };\n"
"vertex VOut v_vtex_sample(uint vid [[vertex_id]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
"    float2 p = float2((vid << 1) & 2, vid & 2);\n"
"    VOut o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"    o.color = t.sample(s, float2(0.5, 0.5), level(0));\n"
"    return o;\n"
"}\n"
"vertex VOut v_vtex_read(uint vid [[vertex_id]], texture2d<float> t [[texture(3)]]) {\n"
"    float2 p = float2((vid << 1) & 2, vid & 2);\n"
"    VOut o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"    o.color = t.read(uint2(0, 0));\n"
"    return o;\n"
"}\n"
"fragment float4 f_vtex(VOut in [[stage_in]]) { return in.color; }\n";

/*
 * A vertex function that reads a texture -- MapKit's labels with a halo do (GlyphWithNormalHalo), games' terrain and
 * foliage do -- through sample() with a vertex-stage sampler and through read() at texture index 3; the colour it
 * reads is what every pixel must be. Until 11-09 the driver dropped every vertex-stage texture and sampler, and such
 * a draw was refused.
 */
static void
test_metal_vertex_texture(MetalTest *t)
{
	static const unsigned char texel[4] = { 40, 160, 220, 255 };
	NSError *error = nil;
	id<MTLLibrary> lib;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLTextureDescriptor *td;
	id<MTLTexture> source, target;
	id<MTLRenderPipelineState> sampled, read;
	MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
	id<MTLSamplerState> sampler;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kVertexTextureSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	p.fragmentFunction = [lib newFunctionWithName:@"f_vtex"];
	p.vertexFunction = [lib newFunctionWithName:@"v_vtex_sample"];
	sampled = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.vertexFunction = [lib newFunctionWithName:@"v_vtex_read"];
	read = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	if (sampled == nil || read == nil) {
		[t fail:@"pipelines refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead;
	source = [g_device newTextureWithDescriptor:td];
	[source replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:texel bytesPerRow:4];
	sd.minFilter = MTLSamplerMinMagFilterNearest;
	sd.magFilter = MTLSamplerMinMagFilterNearest;
	sampler = [g_device newSamplerStateWithDescriptor:sd];
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	target = [g_device newTextureWithDescriptor:td];
	for (unsigned way = 0; way < 2; way++) {
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];
		id<MTLRenderCommandEncoder> e;
		unsigned char px[4 * 4 * 4];
		unsigned off = 0;

		d.colorAttachments[0].texture = target;
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].storeAction = MTLStoreActionStore;
		d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
		e = [buffer renderCommandEncoderWithDescriptor:d];
		[e setRenderPipelineState:way == 0 ? sampled : read];
		[e setVertexTexture:source atIndex:way == 0 ? 0 : 3];
		if (way == 0) {
			[e setVertexSamplerState:sampler atIndex:0];
		}
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		if (!finish(buffer, &problem)) {
			[t fail:@"%s: %@", way == 0 ? "sample()" : "read()", problem];
			return;
		}
		[target getBytes:px bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
		for (unsigned i = 0; i < 4 * 4 * 4; i++) {
			off += abs((int)px[i] - (int)texel[i % 4]) > 1;
		}
		if (off != 0) {
			[wrong addObject:[NSString stringWithFormat:@"%s: pixel 0 %u %u %u %u, wanted %u %u %u %u",
			    way == 0 ? "sample() with a vertex sampler" : "read() at texture 3", px[0], px[1], px[2], px[3],
			    texel[0], texel[1], texel[2], texel[3]]];
		}
	}
	if (wrong.count == 0) {
		[t pass:@"a vertex function's texture, through sample() with a vertex sampler and read(): every pixel its colour"];
	} else {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
	}
}

#pragma mark a render target the way Flutter's renderer makes one

static NSString *const kTargetSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; };\n"
"vertex V v_rect(uint i [[vertex_id]], constant float4 &r [[buffer(0)]]) {\n"
"    float2 c[6] = { float2(r.x, r.y), float2(r.z, r.y), float2(r.x, r.w), float2(r.z, r.y), float2(r.z, r.w),\n"
"                    float2(r.x, r.w) };\n"
"    V o; o.p = float4(c[i], 0.0, 1.0); return o;\n"
"}\n"
"fragment half4 f_paint(constant float4 &c [[buffer(0)]]) { return half4(c); }\n";

/*
 * Flutter's Impeller draws a frame into a 4x multisampled BGRA8 target that is never stored (memoryless) and is resolved
 * into the drawable, with a 4x multisampled depth+stencil (or stencil-only) attachment, also memoryless, for its clips:
 * a clip is a draw that writes the stencil and no colour, the content after it is tested against the stencil. Each
 * stencil format: the left half clipped in, a blue cover over everything, read back from the resolved texture.
 */
static void
test_metal_msaa_stencil(MetalTest *t)
{
	enum { TS = 64 };
	static const MTLPixelFormat formats[] = { MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatStencil8 };
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLCommandQueue> queue;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kTargetSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned k = 0; k < sizeof(formats) / sizeof(formats[0]); k++) {
		MTLPixelFormat zf = formats[k];
		BOOL depth = zf == MTLPixelFormatDepth32Float_Stencil8;
		const char *name = depth ? "Depth32Float_Stencil8" : "Stencil8";
		MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:TS
		    height:TS mipmapped:NO];
		MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:TS
		    height:TS mipmapped:NO];
		MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:zf width:TS height:TS mipmapped:NO];
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLRenderPipelineState> clip, cover;
		id<MTLDepthStencilState> write, test;
		id<MTLTexture> msaa, resolved, zs;
		id<MTLCommandBuffer> b;
		id<MTLRenderCommandEncoder> e;
		NSString *problem = nil;
		unsigned char px[TS * TS * 4];
		unsigned wrong = 0;
		int first = -1;

		cd.textureType = MTLTextureType2DMultisample;
		cd.sampleCount = 4;
		cd.storageMode = MTLStorageModeMemoryless;
		cd.usage = MTLTextureUsageRenderTarget;
		rd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		zd.textureType = MTLTextureType2DMultisample;
		zd.sampleCount = 4;
		zd.storageMode = MTLStorageModeMemoryless;
		zd.usage = MTLTextureUsageRenderTarget;
		msaa = [g_device newTextureWithDescriptor:cd];
		resolved = [g_device newTextureWithDescriptor:rd];
		zs = [g_device newTextureWithDescriptor:zd];
		if (msaa == nil || resolved == nil || zs == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: no %s texture", name, msaa == nil ? "4x BGRA8" : resolved == nil ?
			    "resolve" : "4x stencil"]];
			continue;
		}
		p.vertexFunction = [lib newFunctionWithName:@"v_rect"];
		p.fragmentFunction = [lib newFunctionWithName:@"f_paint"];
		p.rasterSampleCount = 4;
		p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		p.depthAttachmentPixelFormat = depth ? zf : MTLPixelFormatInvalid;
		p.stencilAttachmentPixelFormat = zf;
		p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
		clip = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
		p.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
		cover = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
		if (clip == nil || cover == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: the pipeline was refused: %@", name,
			    error.localizedDescription ?: @"nil, no error"]];
			continue;
		}
		dd.depthCompareFunction = MTLCompareFunctionAlways;
		dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
		dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
		dd.backFaceStencil = dd.frontFaceStencil;
		write = [g_device newDepthStencilStateWithDescriptor:dd];
		dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
		dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
		dd.backFaceStencil = dd.frontFaceStencil;
		test = [g_device newDepthStencilStateWithDescriptor:dd];

		d.colorAttachments[0].texture = msaa;
		d.colorAttachments[0].resolveTexture = resolved;
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		d.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
		if (depth) {
			d.depthAttachment.texture = zs;
			d.depthAttachment.loadAction = MTLLoadActionClear;
			d.depthAttachment.clearDepth = 1.0;
			d.depthAttachment.storeAction = MTLStoreActionDontCare;
		}
		d.stencilAttachment.texture = zs;
		d.stencilAttachment.loadAction = MTLLoadActionClear;
		d.stencilAttachment.clearStencil = 0;
		d.stencilAttachment.storeAction = MTLStoreActionDontCare;
		b = [queue commandBuffer];
		e = [b renderCommandEncoderWithDescriptor:d];
		{
			const float left[4] = { -1, -1, 0, 1 }, all[4] = { -1, -1, 1, 1 }, blue[4] = { 0, 0, 1, 1 };

			[e setStencilReferenceValue:1];
			[e setRenderPipelineState:clip];
			[e setDepthStencilState:write];
			[e setVertexBytes:left length:sizeof(left) atIndex:0];
			[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
			[e setRenderPipelineState:cover];
			[e setDepthStencilState:test];
			[e setVertexBytes:all length:sizeof(all) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		}
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", name, problem]];
			continue;
		}
		[resolved getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
		for (unsigned y = 0; y < TS; y++) {
			for (unsigned x = 0; x < TS; x++) {
				const unsigned char *q = px + (y * TS + x) * 4;
				BOOL in = x < TS / 2 - 1, out = x > TS / 2;     /* (the two columns at the edge are left alone) */

				if ((in && !px_near(q, 255, 0, 0, 255, 2)) || (out && !px_near(q, 0, 0, 0, 255, 2))) {
					wrong++;
					if (first < 0) {
						first = (int)(y * TS + x);
					}
				}
			}
		}
		if (wrong == 0) {
			[good addObject:@(name)];
		} else {
			const unsigned char *q = px + first * 4;

			[bad addObject:[NSString stringWithFormat:@"%s: %u pixels wrong, the first (%d,%d) BGRA %u %u %u %u (blue on the "
			    "left where the clip was, black on the right)", name, wrong, first % TS, first / TS, q[0], q[1], q[2], q[3]]];
		}
	}
	if (bad.count == 0) {
		[t pass:@"4x multisampled BGRA8 + 4x %@, memoryless, resolved: a clip written into the stencil with no colour, the "
		    "cover drawn only inside it", [good componentsJoinedByString:@" / "]];
	} else {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], good.count ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@", "]] : @""];
	}
}

/*
 * metal.stencil.levels (1.8 (45); hakios-alioth #11): the stencil Apple Maps uses to keep one level of its satellite tiles
 * off another -- not-equal and greater-or-equal against a reference, with read mask 0x7f and write mask 0xff, and an
 * equal on the high bit alone (read mask 0x80, write mask 0), the reference changing between draws -- drawn into a 4x
 * multisampled pass with Depth32Float_Stencil8, as Maps does. On the K40 port Maps' coarser level came through the
 * stencil in triangles. The same sequence in four ways: one memoryless pass (Maps'); two passes with the stencil (and
 * the colour) stored and loaded between them -- the round trip a pass split partway takes on a tiling GPU -- at 4x, at
 * 1x, and with Stencil8. Every edge is on a pixel boundary, so every sample of a pixel agrees: the resolved colour is
 * exact. Want: blue top left, red top right, green below.
 *
 * (1.8 (46)) And the one memoryless 4x pass cut partway in two ways the K40 port's driver cannot help: its GPU driver
 * (freedreno) ends the pass's batch at the cut and starts another, which loads the attachments back from memory --
 * where a memoryless depth/stencil the port keeps only in the tiles has one sample, or none, to come back from. The
 * cuts draw nothing and leave the stencil alone: an indexed indirect draw from index-buffer offset 4 whose arguments a
 * fragment function of the same pass wrote (the driver reads such arguments on the processor, after the GPU's writes
 * to them: the pass's own batch is flushed for it) -- the five words the processor put there already, so whichever
 * the draw sees is right; and a draw of 3,000,000 instances of an empty quad (freedreno ends a batch whose
 * visibility streams would pass 64 Mbit). For each cut also an edge check (stencil_levels_edge): a triangle whose
 * long edge is a diagonal written into the stencil, the cut, then green wherever the stencil is set, against the
 * same pass uncut. The pixels on the diagonal are half covered and half green; a cut that kept one sample of the
 * stencil makes them all or nothing.
 */
static NSString *const kCutSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; };\n"
"vertex V v_rect(uint i [[vertex_id]], constant float4 &r [[buffer(0)]]) {\n"
"    float2 c[6] = { float2(r.x, r.y), float2(r.z, r.y), float2(r.x, r.w), float2(r.z, r.y), float2(r.z, r.w),\n"
"                    float2(r.x, r.w) };\n"
"    V o; o.p = float4(c[i], 0.0, 1.0); return o;\n"
"}\n"
"fragment half4 f_args(device uint *a [[buffer(1)]]) {\n"
"    a[0] = 6u; a[1] = 1u; a[2] = 0u; a[3] = 0u; a[4] = 0u;\n"
"    return half4(0.0h);\n"
"}\n";

enum { CUT_NONE, CUT_ARGS, CUT_INSTANCES };

/* metal.stencil.levels' cut, between two draws of a pass: nothing drawn, the stencil kept (`keep`: Always, Keep).
 * `quiet` writes no colour; `writer` is kCutSource's f_args, also writing no colour. */
static void
stencil_levels_cut(id<MTLRenderCommandEncoder> e, unsigned cut, id<MTLRenderPipelineState> quiet,
    id<MTLRenderPipelineState> writer, id<MTLDepthStencilState> keep, id<MTLBuffer> args, id<MTLBuffer> indices)
{
	static const float all[4] = { -1, -1, 1, 1 }, none[4] = { 0, 0, 0, 0 };

	[e setDepthStencilState:keep];
	[e setFragmentBytes:none length:sizeof(none) atIndex:0];
	if (cut == CUT_ARGS) {
		/* the arguments written by every fragment of a quad over everything (the words they hold already) ... */
		[e setRenderPipelineState:writer];
		[e setVertexBytes:all length:sizeof(all) atIndex:0];
		[e setFragmentBuffer:args offset:0 atIndex:1];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		/* ... and an indexed draw that takes them from there, its six indices from offset 4 */
		[e setRenderPipelineState:quiet];
		[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt32 indexBuffer:indices
		    indexBufferOffset:4 indirectBuffer:args indirectBufferOffset:0];
	} else {
		/* 3,000,000 instances of a quad with no area */
		[e setRenderPipelineState:quiet];
		[e setVertexBytes:none length:sizeof(none) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:3000000];
	}
}

/* metal.stencil.levels' edge check, one memoryless 4x Depth32Float_Stencil8 pass into a 64x64 BGRA8 texture read into
 * px: 1 written into the stencil under the triangle bottom left, bottom right, top left (v_rect's first three
 * corners), cut or not, then green where the stencil is 1 (`equalOne`). NO and why when it did not run. */
static BOOL
stencil_levels_edge(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> clip, id<MTLRenderPipelineState> cover,
    id<MTLRenderPipelineState> writer, id<MTLDepthStencilState> seed, id<MTLDepthStencilState> keep,
    id<MTLDepthStencilState> equalOne, id<MTLBuffer> args, id<MTLBuffer> indices, unsigned cut, unsigned char *px,
    NSString **problem)
{
	enum { TS = 64 };
	static const float all[4] = { -1, -1, 1, 1 }, green[4] = { 0, 1, 0, 1 };
	MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:TS height:TS mipmapped:NO];
	MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:TS height:TS mipmapped:NO];
	MTLTextureDescriptor *zd = [MTLTextureDescriptor
	    texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:TS height:TS mipmapped:NO];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> colour, resolved, zs;
	id<MTLCommandBuffer> b;
	id<MTLRenderCommandEncoder> e;

	cd.textureType = MTLTextureType2DMultisample;
	cd.sampleCount = 4;
	cd.storageMode = MTLStorageModeMemoryless;
	cd.usage = MTLTextureUsageRenderTarget;
	rd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	zd.textureType = MTLTextureType2DMultisample;
	zd.sampleCount = 4;
	zd.storageMode = MTLStorageModeMemoryless;
	zd.usage = MTLTextureUsageRenderTarget;
	colour = [g_device newTextureWithDescriptor:cd];
	resolved = [g_device newTextureWithDescriptor:rd];
	zs = [g_device newTextureWithDescriptor:zd];
	if (colour == nil || resolved == nil || zs == nil) {
		*problem = @"a texture was not made";
		return NO;
	}
	d.colorAttachments[0].texture = colour;
	d.colorAttachments[0].resolveTexture = resolved;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	d.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	d.depthAttachment.texture = zs;
	d.depthAttachment.loadAction = MTLLoadActionClear;
	d.depthAttachment.clearDepth = 1.0;
	d.depthAttachment.storeAction = MTLStoreActionDontCare;
	d.stencilAttachment.texture = zs;
	d.stencilAttachment.loadAction = MTLLoadActionClear;
	d.stencilAttachment.clearStencil = 0;
	d.stencilAttachment.storeAction = MTLStoreActionDontCare;
	b = [queue commandBuffer];
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setRenderPipelineState:clip];
	[e setDepthStencilState:seed];
	[e setStencilReferenceValue:1];
	[e setVertexBytes:all length:sizeof(all) atIndex:0];
	[e setFragmentBytes:green length:sizeof(green) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	if (cut != CUT_NONE) {
		stencil_levels_cut(e, cut, clip, writer, keep, args, indices);
	}
	[e setRenderPipelineState:cover];
	[e setDepthStencilState:equalOne];
	[e setStencilReferenceValue:1];
	[e setVertexBytes:all length:sizeof(all) atIndex:0];
	[e setFragmentBytes:green length:sizeof(green) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e endEncoding];
	if (!finish(b, problem)) {
		return NO;
	}
	[resolved getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
	return YES;
}

static void
test_metal_stencil_levels(MetalTest *t)
{
	enum { TS = 64 };
	static const struct {
		const char *name;
		MTLPixelFormat zf;
		unsigned samples;
		BOOL split;
		unsigned cut;
	} ways[] = {
		{ "one memoryless 4x pass, Depth32Float_Stencil8", MTLPixelFormatDepth32Float_Stencil8, 4, NO, CUT_NONE },
		{ "two 4x passes, Depth32Float_Stencil8 stored and loaded", MTLPixelFormatDepth32Float_Stencil8, 4, YES,
		    CUT_NONE },
		{ "two 1x passes, Depth32Float_Stencil8 stored and loaded", MTLPixelFormatDepth32Float_Stencil8, 1, YES,
		    CUT_NONE },
		{ "two 4x passes, Stencil8 stored and loaded", MTLPixelFormatStencil8, 4, YES, CUT_NONE },
		{ "one memoryless 4x pass cut by an indexed indirect draw (index offset 4) whose arguments the pass wrote",
		    MTLPixelFormatDepth32Float_Stencil8, 4, NO, CUT_ARGS },
		{ "one memoryless 4x pass cut by a draw of 3,000,000 instances", MTLPixelFormatDepth32Float_Stencil8, 4, NO,
		    CUT_INSTANCES },
	};
	/* the cut's indexed draw: six indices after one it does not read; indexCount, instanceCount, indexStart,
	 * baseVertex, baseInstance -- which the fragment function writes again */
	static const uint32_t indices[7] = { 99, 0, 1, 2, 3, 4, 5 }, drawn[5] = { 6, 1, 0, 0, 0 };
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	NSError *error = nil, *cutError = nil;
	id<MTLLibrary> lib, cutLib;
	id<MTLCommandQueue> queue;
	id<MTLDepthStencilState> seed, notEqual, greaterEqual, highBit, keep, equalOne;
	id<MTLBuffer> indexBuffer;
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new], *kd = [MTLDepthStencilDescriptor new];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kTargetSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	queue = [g_device newCommandQueue];
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
	dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
	dd.frontFaceStencil.readMask = 0xff;
	dd.frontFaceStencil.writeMask = 0xff;
	dd.backFaceStencil = dd.frontFaceStencil;
	seed = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionNotEqual;
	dd.frontFaceStencil.readMask = 0x7f;
	dd.backFaceStencil = dd.frontFaceStencil;
	notEqual = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionGreaterEqual;
	dd.backFaceStencil = dd.frontFaceStencil;
	greaterEqual = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
	dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
	dd.frontFaceStencil.readMask = 0x80;
	dd.frontFaceStencil.writeMask = 0;
	dd.backFaceStencil = dd.frontFaceStencil;
	highBit = [g_device newDepthStencilStateWithDescriptor:dd];
	/* (1.8 (46)) the cuts': the stencil neither tested nor written; the edge check's equal on 1 */
	kd.depthCompareFunction = MTLCompareFunctionAlways;
	kd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
	kd.frontFaceStencil.writeMask = 0;
	kd.backFaceStencil = kd.frontFaceStencil;
	keep = [g_device newDepthStencilStateWithDescriptor:kd];
	kd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
	kd.frontFaceStencil.readMask = 0xff;
	kd.backFaceStencil = kd.frontFaceStencil;
	equalOne = [g_device newDepthStencilStateWithDescriptor:kd];
	cutLib = [g_device newLibraryWithSource:kCutSource options:nil error:&cutError];
	indexBuffer = [g_device newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];
	for (unsigned w = 0; w < sizeof(ways) / sizeof(ways[0]); w++) {
		MTLPixelFormat zf = ways[w].zf;
		BOOL depth = zf == MTLPixelFormatDepth32Float_Stencil8, msaa = ways[w].samples > 1, split = ways[w].split;
		MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		    width:TS height:TS mipmapped:NO];
		MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		    width:TS height:TS mipmapped:NO];
		MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:zf width:TS height:TS
		    mipmapped:NO];
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		id<MTLRenderPipelineState> clip, cover, writer = nil;
		id<MTLTexture> colour = nil, resolved, zs;
		id<MTLCommandBuffer> b;
		id<MTLBuffer> args = nil;
		NSString *problem = nil;
		unsigned char px[TS * TS * 4];
		unsigned wrong = 0;
		int first = -1;

		if (ways[w].cut != CUT_NONE && cutLib == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: the cut's shaders did not compile: %@", ways[w].name,
			    cutError.localizedDescription ?: @"nil, no error"]];
			continue;
		}
		rd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		resolved = [g_device newTextureWithDescriptor:rd];
		if (msaa) {
			cd.textureType = MTLTextureType2DMultisample;
			cd.sampleCount = ways[w].samples;
			cd.storageMode = split ? MTLStorageModePrivate : MTLStorageModeMemoryless;
			cd.usage = MTLTextureUsageRenderTarget;
			colour = [g_device newTextureWithDescriptor:cd];
			zd.textureType = MTLTextureType2DMultisample;
			zd.sampleCount = ways[w].samples;
		}
		zd.storageMode = split ? MTLStorageModePrivate : MTLStorageModeMemoryless;
		zd.usage = MTLTextureUsageRenderTarget;
		zs = [g_device newTextureWithDescriptor:zd];
		if (resolved == nil || zs == nil || (msaa && colour == nil)) {
			[bad addObject:[NSString stringWithFormat:@"%s: a texture was not made", ways[w].name]];
			continue;
		}
		p.vertexFunction = [lib newFunctionWithName:@"v_rect"];
		p.fragmentFunction = [lib newFunctionWithName:@"f_paint"];
		p.rasterSampleCount = ways[w].samples;
		p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		p.depthAttachmentPixelFormat = depth ? zf : MTLPixelFormatInvalid;
		p.stencilAttachmentPixelFormat = zf;
		p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
		clip = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
		p.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
		cover = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
		if (ways[w].cut != CUT_NONE) {
			/* (1.8 (46)) the cut's: f_args, no colour; its buffer holds the arguments already */
			p.vertexFunction = [cutLib newFunctionWithName:@"v_rect"];
			p.fragmentFunction = [cutLib newFunctionWithName:@"f_args"];
			p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
			writer = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
			args = [g_device newBufferWithBytes:drawn length:sizeof(drawn) options:MTLResourceStorageModeShared];
		}
		if (clip == nil || cover == nil || seed == nil || notEqual == nil || greaterEqual == nil || highBit == nil ||
		    (ways[w].cut != CUT_NONE && (writer == nil || args == nil || indexBuffer == nil || keep == nil ||
		    equalOne == nil))) {
			[bad addObject:[NSString stringWithFormat:@"%s: a pipeline or a depth/stencil state was refused: %@",
			    ways[w].name, error.localizedDescription ?: @"nil, no error"]];
			continue;
		}
		b = [queue commandBuffer];
		for (unsigned pass = 0; pass < (split ? 2u : 1u); pass++) {
			MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
			BOOL last = !split || pass == 1;
			id<MTLRenderCommandEncoder> e;
			const float topLeft[4] = { -1, 0, 0, 1 }, top[4] = { -1, 0, 1, 1 }, all[4] = { -1, -1, 1, 1 },
			    bottomLeft[4] = { -1, -1, 0, 0 }, red[4] = { 1, 0, 0, 1 }, green[4] = { 0, 1, 0, 1 },
			    blue[4] = { 0, 0, 1, 1 }, magenta[4] = { 1, 0, 1, 1 };

			d.colorAttachments[0].texture = msaa ? colour : resolved;
			d.colorAttachments[0].loadAction = pass == 0 ? MTLLoadActionClear : MTLLoadActionLoad;
			d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
			if (msaa) {
				d.colorAttachments[0].resolveTexture = resolved;
				d.colorAttachments[0].storeAction = last ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
			} else {
				d.colorAttachments[0].storeAction = MTLStoreActionStore;
			}
			if (depth) {
				d.depthAttachment.texture = zs;
				d.depthAttachment.loadAction = pass == 0 ? MTLLoadActionClear : MTLLoadActionLoad;
				d.depthAttachment.clearDepth = 1.0;
				d.depthAttachment.storeAction = last ? MTLStoreActionDontCare : MTLStoreActionStore;
			}
			d.stencilAttachment.texture = zs;
			d.stencilAttachment.loadAction = pass == 0 ? MTLLoadActionClear : MTLLoadActionLoad;
			d.stencilAttachment.clearStencil = 0;
			d.stencilAttachment.storeAction = last ? MTLStoreActionDontCare : MTLStoreActionStore;
			e = [b renderCommandEncoderWithDescriptor:d];
			if (pass == 0) {
				/* 1: 0x83 into the top left, no colour; 2: red over the top half where (s & 0x7f) != 3 */
				[e setRenderPipelineState:clip];
				[e setDepthStencilState:seed];
				[e setStencilReferenceValue:0x83];
				[e setVertexBytes:topLeft length:sizeof(topLeft) atIndex:0];
				[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
				[e setRenderPipelineState:cover];
				[e setDepthStencilState:notEqual];
				[e setStencilReferenceValue:3];
				[e setVertexBytes:top length:sizeof(top) atIndex:0];
				[e setFragmentBytes:red length:sizeof(red) atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
			}
			if (ways[w].cut != CUT_NONE) {
				stencil_levels_cut(e, ways[w].cut, clip, writer, keep, args, indexBuffer);   /* (1.8 (46)) */
			}
			if (last) {
				/* 3: green everywhere 2 >= (s & 0x7f); 4: blue where the high bit is set; 5: the not-equal state
				 * again, reference 2, magenta over the bottom left -- where 2 is stored now: nothing */
				[e setRenderPipelineState:cover];
				[e setDepthStencilState:greaterEqual];
				[e setStencilReferenceValue:2];
				[e setVertexBytes:all length:sizeof(all) atIndex:0];
				[e setFragmentBytes:green length:sizeof(green) atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
				[e setDepthStencilState:highBit];
				[e setStencilReferenceValue:128];
				[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
				[e setDepthStencilState:notEqual];
				[e setStencilReferenceValue:2];
				[e setVertexBytes:bottomLeft length:sizeof(bottomLeft) atIndex:0];
				[e setFragmentBytes:magenta length:sizeof(magenta) atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
			}
			[e endEncoding];
		}
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", ways[w].name, problem]];
			continue;
		}
		[resolved getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
		for (unsigned y = 0; y < TS; y++) {
			for (unsigned x = 0; x < TS; x++) {
				const unsigned char *q = px + (y * TS + x) * 4;
				BOOL ok;

				if (x == TS / 2 - 1 || x == TS / 2 || y == TS / 2 - 1 || y == TS / 2) {
					continue;   /* (the rows and columns at the quadrants' edges are left alone) */
				}
				/* (BGRA bytes) row 0 is the top: blue top left, red top right, green below */
				ok = y < TS / 2 ? (x < TS / 2 ? px_near(q, 255, 0, 0, 255, 2) : px_near(q, 0, 0, 255, 255, 2)) :
				    px_near(q, 0, 255, 0, 255, 2);
				if (!ok) {
					wrong++;
					if (first < 0) {
						first = (int)(y * TS + x);
					}
				}
			}
		}
		if (wrong != 0) {
			const unsigned char *q = px + first * 4;

			[bad addObject:[NSString stringWithFormat:@"%s: %u pixels wrong, the first (%d,%d) BGRA %u %u %u %u",
			    ways[w].name, wrong, first % TS, first / TS, q[0], q[1], q[2], q[3]]];
			continue;
		}
		if (ways[w].cut != CUT_NONE) {
			/* (1.8 (46)) the edge check: the same pass uncut and cut, pixel for pixel */
			unsigned char plain[TS * TS * 4], cut[TS * TS * 4];
			unsigned partial = 0, differ = 0;
			int at = -1;

			if (!stencil_levels_edge(queue, clip, cover, writer, seed, keep, equalOne, args, indexBuffer, CUT_NONE,
			    plain, &problem) || !stencil_levels_edge(queue, clip, cover, writer, seed, keep, equalOne, args,
			    indexBuffer, ways[w].cut, cut, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"%s, the edge check: %@", ways[w].name, problem]];
				continue;
			}
			for (unsigned i = 0; i < TS * TS; i++) {
				partial += plain[i * 4 + 1] > 32 && plain[i * 4 + 1] < 224;
				if (!px_near(cut + i * 4, plain[i * 4], plain[i * 4 + 1], plain[i * 4 + 2], plain[i * 4 + 3], 8)) {
					differ++;
					if (at < 0) {
						at = (int)i;
					}
				}
			}
			if (differ != 0) {
				[bad addObject:[NSString stringWithFormat:@"%s: the diagonal edge cut differs from it uncut in %u "
				    "pixels, the first (%d,%d) green %u where uncut %u (%u pixels partly covered uncut)",
				    ways[w].name, differ, at % TS, at / TS, cut[at * 4 + 1], plain[at * 4 + 1], partial]];
				continue;
			}
			if (partial == 0) {
				[bad addObject:[NSString stringWithFormat:@"%s: the diagonal edge has no partly covered pixels even "
				    "uncut (4 samples should make the diagonal's pixels half green), so the check says nothing",
				    ways[w].name]];
				continue;
			}
		}
		[good addObject:@(ways[w].name)];
	}
	if (bad.count == 0) {
		[t pass:@"Maps' tile-level stencil (not-equal / greater-or-equal on 0x7f, equal on 0x80, the reference changed "
		    "between draws) right in every way: %@", [good componentsJoinedByString:@"; "]];
	} else {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], good.count ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@"; "]] : @""];
	}
}

/*
 * metal.stencil.ref (1.8 (46); hakios-alioth #11): the stencil reference as Metal takes it. One 1x pass, a 64x64
 * BGRA8 target and a Depth32Float_Stencil8 cleared to stencil 5, every edge on a pixel boundary.
 *   - Top: a reference above 255 is CLAMPED to 255 (Apple's GPUs, measured by metal2vulkan), not masked to its low
 *     byte. Top left: written (Replace) with reference 259, then blue where Equal 255 -- clamped, it holds 255; masked,
 *     3. Top right: written with 255, then red where Equal 259 (read mask 0xff) -- clamped, 259 is 255; masked, 3.
 *   - Bottom: -setStencilFrontReferenceValue:backReferenceValue: with ONE descriptor for both faces (Equal, Keep):
 *     four columns, quads drawn counter-clockwise (front-facing: the winding is set so) and clockwise (back-facing):
 *     front with references (5, 7): drawn; back with (5, 7): not; front with (7, 5): not; back with (7, 5): drawn.
 *     Green, black, black, green.
 */
static void
test_metal_stencil_ref(MetalTest *t)
{
	enum { TS = 64 };
	/* (each rect is (x0, y0, x1, y1); v_rect's quads go counter-clockwise, and clockwise with x0 and x1 exchanged) */
	static const float topLeft[4] = { -1, 0, 0, 1 }, topRight[4] = { 0, 0, 1, 1 }, red[4] = { 1, 0, 0, 1 },
	    blue[4] = { 0, 0, 1, 1 }, green[4] = { 0, 1, 0, 1 };
	static const float columns[4][4] = {
		{ -1, -1, -0.5f, 0 },       /* front, (5, 7) */
		{ 0, -1, -0.5f, 0 },        /* back, (5, 7) */
		{ 0, -1, 0.5f, 0 },         /* front, (7, 5) */
		{ 1, -1, 0.5f, 0 },         /* back, (7, 5) */
	};
	static const BOOL wanted[4] = { YES, NO, NO, YES };
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:TS height:TS mipmapped:NO];
	MTLTextureDescriptor *zd = [MTLTextureDescriptor
	    texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:TS height:TS mipmapped:NO];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	NSError *error = nil;
	NSString *problem = nil;
	id<MTLLibrary> lib;
	id<MTLRenderPipelineState> clip, cover;
	id<MTLDepthStencilState> replace, equal;
	id<MTLTexture> colour, zs;
	id<MTLCommandBuffer> b;
	id<MTLRenderCommandEncoder> e;
	unsigned char px[TS * TS * 4];
	BOOL drawn[4], topLeftBlue, topRightRed;
	unsigned wrong = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kTargetSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	zd.storageMode = MTLStorageModePrivate;
	zd.usage = MTLTextureUsageRenderTarget;
	colour = [g_device newTextureWithDescriptor:cd];
	zs = [g_device newTextureWithDescriptor:zd];
	p.vertexFunction = [lib newFunctionWithName:@"v_rect"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_paint"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
	clip = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
	cover = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
	dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
	dd.frontFaceStencil.readMask = 0xff;
	dd.frontFaceStencil.writeMask = 0xff;
	dd.backFaceStencil = dd.frontFaceStencil;
	replace = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
	dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
	dd.frontFaceStencil.writeMask = 0;
	dd.backFaceStencil = dd.frontFaceStencil;
	equal = [g_device newDepthStencilStateWithDescriptor:dd];
	if (colour == nil || zs == nil || clip == nil || cover == nil || replace == nil || equal == nil) {
		[t fail:@"a texture, pipeline or depth/stencil state was not made: %@",
		    error.localizedDescription ?: @"nil, no error"];
		return;
	}
	d.colorAttachments[0].texture = colour;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	d.depthAttachment.texture = zs;
	d.depthAttachment.loadAction = MTLLoadActionClear;
	d.depthAttachment.clearDepth = 1.0;
	d.depthAttachment.storeAction = MTLStoreActionDontCare;
	d.stencilAttachment.texture = zs;
	d.stencilAttachment.loadAction = MTLLoadActionClear;
	d.stencilAttachment.clearStencil = 5;
	d.stencilAttachment.storeAction = MTLStoreActionDontCare;
	b = [[g_device newCommandQueue] commandBuffer];
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setFrontFacingWinding:MTLWindingCounterClockwise];
	[e setCullMode:MTLCullModeNone];
	/* top left 259 (held as 255), top right 255, no colour */
	[e setRenderPipelineState:clip];
	[e setDepthStencilState:replace];
	[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
	[e setStencilReferenceValue:259];
	[e setVertexBytes:topLeft length:sizeof(topLeft) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e setStencilReferenceValue:255];
	[e setVertexBytes:topRight length:sizeof(topRight) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	/* blue top left where 255 is; red top right where 259 is (255) */
	[e setRenderPipelineState:cover];
	[e setDepthStencilState:equal];
	[e setStencilReferenceValue:255];
	[e setVertexBytes:topLeft length:sizeof(topLeft) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e setStencilReferenceValue:259];
	[e setFragmentBytes:red length:sizeof(red) atIndex:0];
	[e setVertexBytes:topRight length:sizeof(topRight) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	/* the bottom's columns, green where each face's reference is the 5 cleared there */
	[e setFragmentBytes:green length:sizeof(green) atIndex:0];
	for (unsigned c = 0; c < 4; c++) {
		if (c == 0) {
			[e setStencilFrontReferenceValue:5 backReferenceValue:7];
		} else if (c == 2) {
			[e setStencilFrontReferenceValue:7 backReferenceValue:5];
		}
		[e setVertexBytes:columns[c] length:sizeof(columns[c]) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	}
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[colour getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
	/* (BGRA bytes) each region by its middle pixel, and every pixel off its region's edges against it */
	topLeftBlue = px_near(px + ((TS / 4) * TS + TS / 4) * 4, 255, 0, 0, 255, 2);
	topRightRed = px_near(px + ((TS / 4) * TS + 3 * TS / 4) * 4, 0, 0, 255, 255, 2);
	for (unsigned c = 0; c < 4; c++) {
		drawn[c] = px_near(px + ((3 * TS / 4) * TS + c * (TS / 4) + TS / 8) * 4, 0, 255, 0, 255, 2);
	}
	for (unsigned y = 0; y < TS; y++) {
		for (unsigned x = 0; x < TS; x++) {
			const unsigned char *q = px + (y * TS + x) * 4;
			BOOL top = y < TS / 2, ok;

			if (y == TS / 2 - 1 || y == TS / 2 || (x % (TS / 4) == 0 && x != 0) || x % (TS / 4) == TS / 4 - 1) {
				continue;   /* (the rows and columns at the regions' edges are left alone) */
			}
			if (top && x < TS / 2) {
				ok = topLeftBlue ? px_near(q, 255, 0, 0, 255, 2) : px_near(q, 0, 0, 0, 255, 2);
			} else if (top) {
				ok = topRightRed ? px_near(q, 0, 0, 255, 255, 2) : px_near(q, 0, 0, 0, 255, 2);
			} else {
				ok = drawn[x / (TS / 4)] ? px_near(q, 0, 255, 0, 255, 2) : px_near(q, 0, 0, 0, 255, 2);
			}
			wrong += !ok;
		}
	}
	if (!topLeftBlue) {
		[bad addObject:@"top left, written with reference 259, is not 255 (masked to the low byte it is 3)"];
	}
	if (!topRightRed) {
		[bad addObject:@"top right: Equal with reference 259 does not pass on 255 (masked to the low byte it is 3)"];
	}
	if (drawn[0] != wanted[0] || drawn[1] != wanted[1] || drawn[2] != wanted[2] || drawn[3] != wanted[3]) {
		BOOL frontOnly = drawn[0] && drawn[1] && !drawn[2] && !drawn[3];
		BOOL swapped = !drawn[0] && drawn[1] && drawn[2] && !drawn[3];

		[bad addObject:[NSString stringWithFormat:@"the bottom's columns drawn %s %s %s %s where yes no no yes was "
		    "wanted (front (5, 7), back (5, 7), front (7, 5), back (7, 5))%@", drawn[0] ? "yes" : "no",
		    drawn[1] ? "yes" : "no", drawn[2] ? "yes" : "no", drawn[3] ? "yes" : "no",
		    frontOnly ? @": back faces were tested against the FRONT reference" :
		    swapped ? @": the faces came out the other way round (the winding taken in the other sense)" : @""]];
	}
	if (wrong != 0 && bad.count == 0) {
		[bad addObject:[NSString stringWithFormat:@"%u pixels differ from their region's middle", wrong]];
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"a stencil reference of 259 written and tested as 255 (clamped), and one descriptor for both faces "
	    "tested against the front reference by front faces and the back one by back faces"];
}

/*
 * metal.depth.split (1.12 (74); hakios-alioth #19): a render pass whose depth and stencil attachments are TWO textures,
 * a Depth32Float and a Stencil8, as Subway Surfers, Temple Run and Hungry Shark make them -- on kit 1.14 their pipeline
 * was refused and the pass drawn with neither attachment: black or cyan screens. A 64x64 BGRA8 target in four columns.
 * Pass 1 (depth cleared to 1, stencil to 0): column 0 gets depth 0.5 and stencil 3, column 1 stencil 3 only, column 2
 * depth 0.5 only (no colour written); then green over everything at depth 0.75 where depth Less and stencil Equal 3:
 * only column 1 passes both. Both aspects stored; pass 2 loads them and draws blue at depth 0.6 where stencil Equal 0:
 * only column 3 passes both. Wanted: black, green, black, blue. Column 0 green = no depth test; column 3 green = no
 * stencil test; pass 2's blue anywhere else = an aspect not kept from one pass to the next.
 */
static NSString *const kSplitSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; };\n"
"vertex V v_rectz(uint i [[vertex_id]], constant float4 &r [[buffer(0)]], constant float &z [[buffer(1)]]) {\n"
"    float2 c[6] = { float2(r.x, r.y), float2(r.z, r.y), float2(r.x, r.w), float2(r.z, r.y), float2(r.z, r.w),\n"
"                    float2(r.x, r.w) };\n"
"    V o; o.p = float4(c[i], z, 1.0); return o;\n"
"}\n"
"fragment half4 f_paint(constant float4 &c [[buffer(0)]]) { return half4(c); }\n";

static void
test_metal_depth_split(MetalTest *t)
{
	enum { TS = 64 };
	static const float all[4] = { -1, -1, 1, 1 }, green[4] = { 0, 1, 0, 1 }, blue[4] = { 0, 0, 1, 1 },
	    none[4] = { 0, 0, 0, 1 };
	static const char *const names[3] = { "black", "green", "blue" };
	static const unsigned wanted[4] = { 0, 1, 0, 2 };   /* (indices into names) */
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:TS height:TS mipmapped:NO];
	MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
	    width:TS height:TS mipmapped:NO];
	MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8
	    width:TS height:TS mipmapped:NO];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	NSError *error = nil;
	NSString *problem = nil;
	id<MTLLibrary> lib;
	id<MTLRenderPipelineState> clip, cover;
	id<MTLDepthStencilState> mark, markStencil, markDepth, test;
	id<MTLTexture> colour, depth, stencil;
	id<MTLCommandQueue> q;
	id<MTLCommandBuffer> b;
	id<MTLRenderCommandEncoder> e;
	unsigned char px[TS * TS * 4];
	unsigned got[4], wrong = 0;
	float z;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kSplitSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	zd.storageMode = MTLStorageModePrivate;
	zd.usage = MTLTextureUsageRenderTarget;
	sd.storageMode = MTLStorageModePrivate;
	sd.usage = MTLTextureUsageRenderTarget;
	colour = [g_device newTextureWithDescriptor:cd];
	depth = [g_device newTextureWithDescriptor:zd];
	stencil = [g_device newTextureWithDescriptor:sd];
	if (colour == nil || depth == nil || stencil == nil) {
		[t fail:@"a texture was not made (colour %s, Depth32Float %s, Stencil8 %s)", colour ? "made" : "nil",
		    depth ? "made" : "nil", stencil ? "made" : "nil"];
		return;
	}
	p.vertexFunction = [lib newFunctionWithName:@"v_rectz"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_paint"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	p.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
	p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
	clip = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
	cover = clip != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
	if (clip == nil || cover == nil) {
		/* (what the games of #19 met: everything they drew with this pipeline was not drawn) */
		[t fail:@"a pipeline with a Depth32Float depth attachment and a Stencil8 stencil attachment was refused: %@",
		    error.localizedDescription ?: @"nil, no error"];
		return;
	}
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.depthWriteEnabled = YES;
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
	dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
	dd.frontFaceStencil.readMask = 0xff;
	dd.frontFaceStencil.writeMask = 0xff;
	dd.backFaceStencil = dd.frontFaceStencil;
	mark = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.depthWriteEnabled = NO;
	markStencil = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.depthWriteEnabled = YES;
	dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
	dd.frontFaceStencil.writeMask = 0;
	dd.backFaceStencil = dd.frontFaceStencil;
	markDepth = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.depthCompareFunction = MTLCompareFunctionLess;
	dd.depthWriteEnabled = NO;
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
	dd.backFaceStencil = dd.frontFaceStencil;
	test = [g_device newDepthStencilStateWithDescriptor:dd];
	if (mark == nil || markStencil == nil || markDepth == nil || test == nil) {
		[t fail:@"a depth/stencil state was not made"];
		return;
	}
	q = [g_device newCommandQueue];
	/* pass 1: the marks, then green where depth Less 0.75 and stencil Equal 3 */
	d.colorAttachments[0].texture = colour;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	d.depthAttachment.texture = depth;
	d.depthAttachment.loadAction = MTLLoadActionClear;
	d.depthAttachment.clearDepth = 1.0;
	d.depthAttachment.storeAction = MTLStoreActionStore;
	d.stencilAttachment.texture = stencil;
	d.stencilAttachment.loadAction = MTLLoadActionClear;
	d.stencilAttachment.clearStencil = 0;
	d.stencilAttachment.storeAction = MTLStoreActionStore;
	b = [q commandBuffer];
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setCullMode:MTLCullModeNone];
	[e setRenderPipelineState:clip];
	[e setFragmentBytes:none length:sizeof(none) atIndex:0];
	[e setStencilReferenceValue:3];
	for (unsigned c = 0; c < 3; c++) {
		const float r[4] = { -1 + c * 0.5f, -1, -0.5f + c * 0.5f, 1 };

		z = 0.5f;
		[e setDepthStencilState:c == 0 ? mark : c == 1 ? markStencil : markDepth];
		[e setVertexBytes:r length:sizeof(r) atIndex:0];
		[e setVertexBytes:&z length:sizeof(z) atIndex:1];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	}
	z = 0.75f;
	[e setRenderPipelineState:cover];
	[e setDepthStencilState:test];
	[e setFragmentBytes:green length:sizeof(green) atIndex:0];
	[e setVertexBytes:all length:sizeof(all) atIndex:0];
	[e setVertexBytes:&z length:sizeof(z) atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e endEncoding];
	/* pass 2: both aspects loaded, blue where depth Less 0.6 and stencil Equal 0 */
	d.colorAttachments[0].loadAction = MTLLoadActionLoad;
	d.depthAttachment.loadAction = MTLLoadActionLoad;
	d.depthAttachment.storeAction = MTLStoreActionDontCare;
	d.stencilAttachment.loadAction = MTLLoadActionLoad;
	d.stencilAttachment.storeAction = MTLStoreActionDontCare;
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setCullMode:MTLCullModeNone];
	[e setRenderPipelineState:cover];
	[e setDepthStencilState:test];
	[e setStencilReferenceValue:0];
	z = 0.6f;
	[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
	[e setVertexBytes:all length:sizeof(all) atIndex:0];
	[e setVertexBytes:&z length:sizeof(z) atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[colour getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
	/* (BGRA bytes) each column by its middle pixel: black, green, blue or something else (3) */
	for (unsigned c = 0; c < 4; c++) {
		const unsigned char *m = px + ((TS / 2) * TS + c * (TS / 4) + TS / 8) * 4;

		got[c] = px_near(m, 0, 0, 0, 255, 2) ? 0 : px_near(m, 0, 255, 0, 255, 2) ? 1 :
		    px_near(m, 255, 0, 0, 255, 2) ? 2 : 3;
	}
	for (unsigned y = 0; y < TS; y++) {
		for (unsigned x = 0; x < TS; x++) {
			const unsigned char *m = px + ((TS / 2) * TS + (x / (TS / 4)) * (TS / 4) + TS / 8) * 4;
			const unsigned char *at = px + (y * TS + x) * 4;

			if (x % (TS / 4) == 0 || x % (TS / 4) == TS / 4 - 1) {
				continue;   /* (the columns' edge pixels are left alone) */
			}
			wrong += !px_near(at, m[0], m[1], m[2], m[3], 2);
		}
	}
	if (got[0] != wanted[0] || got[1] != wanted[1] || got[2] != wanted[2] || got[3] != wanted[3]) {
		NSMutableArray<NSString *> *cols = [NSMutableArray array];

		for (unsigned c = 0; c < 4; c++) {
			const unsigned char *m = px + ((TS / 2) * TS + c * (TS / 4) + TS / 8) * 4;

			[cols addObject:got[c] < 3 ? @(names[got[c]]) :
			    [NSString stringWithFormat:@"(b %u g %u r %u a %u)", m[0], m[1], m[2], m[3]]];
		}
		[bad addObject:[NSString stringWithFormat:@"the columns came out %@ where black, green, black, blue was wanted%@%@%@",
		    [cols componentsJoinedByString:@", "],
		    got[0] == 1 ? @"; column 0 green: the depth test did not cut (no depth attachment?)" : @"",
		    got[3] == 1 ? @"; column 3 green: the stencil test did not cut (no stencil attachment?)" : @"",
		    (got[0] == 2 || got[1] == 2 || got[2] == 2 || got[3] != 2) ?
		    @"; pass 2's blue misplaced: the depth or the stencil was not kept from pass 1 to pass 2" : @""]];
	}
	if (wrong != 0 && bad.count == 0) {
		[bad addObject:[NSString stringWithFormat:@"%u pixels differ from their column's middle", wrong]];
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"a Depth32Float depth attachment and a Stencil8 stencil attachment, two textures: the depth test and the "
	    "stencil test both cut, and both aspects kept from one pass to the next (black, green, black, blue)"];
}

/*
 * metal.fresh.contents (1.8 (46); hakios-alioth #11): what a new resource holds before anything writes it. Apple's
 * are zeros (measured: metal2vulkan's fresh_contents). On the K40 port memory comes back from earlier owners --
 * freedreno's buffer cache, the kernel's kept buffers -- with their contents, and Yamanote Rush showed wrong strips at
 * a scene's start that went away by themselves. Six rounds of: a 64x64 RGBA8 render target cleared to a colour and
 * let go, then a new one of its shape read with -getBytes: before any write; and a 16 KB buffer filled with 0xA5 and
 * let go, then a new one of its length read. Then a fresh render target sampled (read()) by a draw before anything was
 * drawn into it, after one of its shape was drawn and let go. Want zeros everywhere.
 */
static NSString *const kFreshSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; };\n"
"vertex V v_full(uint i [[vertex_id]]) {\n"
"    float2 c[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
"    V o; o.p = float4(c[i], 0.0, 1.0); return o;\n"
"}\n"
"fragment float4 f_read(V in [[stage_in]], texture2d<float> s [[texture(0)]]) {\n"
"    return s.read(uint2(in.p.xy));\n"
"}\n";

/* the first non-zero byte of n, its index in *at; 0 when all are zero, else how many are not */
static unsigned
nonzero_bytes(const unsigned char *bytes, size_t n, size_t *at)
{
	unsigned count = 0;

	for (size_t i = 0; i < n; i++) {
		if (bytes[i] != 0 && count++ == 0) {
			*at = i;
		}
	}
	return count;
}

static void
test_metal_fresh_contents(MetalTest *t)
{
	enum { TS = 64, ROUNDS = 6, BYTES = TS * TS * 4 };
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	    width:TS height:TS mipmapped:NO];
	unsigned char px[BYTES];
	unsigned textures = 0, buffers = 0;
	NSString *firstTexture = nil, *firstBuffer = nil;
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	for (unsigned r = 0; r < ROUNDS; r++) {
		NSString *problem = nil;
		size_t at = 0;
		unsigned n;

		/* drawn and filled, then let go with their command buffer (the pool) */
		@autoreleasepool {
			id<MTLTexture> used = [g_device newTextureWithDescriptor:td];
			id<MTLBuffer> filled = [g_device newBufferWithLength:BYTES options:MTLResourceStorageModeShared];

			if (used == nil || filled == nil || !clear_texture(used, MTLClearColorMake(0.65, 0.2, 0.9, 1.0),
			    &problem)) {
				[bad addObject:[NSString stringWithFormat:@"round %u: %@", r + 1, problem ?: @"a texture or a "
				    "buffer was not made"]];
				break;
			}
			memset(filled.contents, 0xa5, BYTES);
		}
		@autoreleasepool {
			id<MTLTexture> fresh = [g_device newTextureWithDescriptor:td];
			id<MTLBuffer> next = [g_device newBufferWithLength:BYTES options:MTLResourceStorageModeShared];

			if (fresh == nil || next == nil) {
				[bad addObject:[NSString stringWithFormat:@"round %u: a new texture or buffer was not made", r + 1]];
				break;
			}
			memset(px, 0x5a, sizeof(px));   /* (so that a read that writes nothing is not zeros either) */
			[fresh getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
			if ((n = nonzero_bytes(px, BYTES, &at)) != 0) {
				textures++;
				if (firstTexture == nil) {
					firstTexture = [NSString stringWithFormat:@"round %u: %u of %u bytes not zero, the first "
					    "at (%zu,%zu) RGBA %u %u %u %u", r + 1, n, (unsigned)BYTES, (at / 4) % TS, (at / 4) / TS,
					    px[at & ~(size_t)3], px[(at & ~(size_t)3) + 1], px[(at & ~(size_t)3) + 2],
					    px[(at & ~(size_t)3) + 3]];
				}
			}
			if ((n = nonzero_bytes(next.contents, BYTES, &at)) != 0) {
				buffers++;
				if (firstBuffer == nil) {
					firstBuffer = [NSString stringWithFormat:@"round %u: %u of %u bytes not zero, the first at "
					    "%zu: 0x%02x", r + 1, n, (unsigned)BYTES, at, ((const unsigned char *)next.contents)[at]];
				}
			}
		}
	}
	if (textures != 0) {
		[bad addObject:[NSString stringWithFormat:@"a new texture read with -getBytes: was not zeros in %u of %u "
		    "rounds (%@)", textures, ROUNDS, firstTexture]];
	}
	if (buffers != 0) {
		[bad addObject:[NSString stringWithFormat:@"a new buffer was not zeros in %u of %u rounds (%@)", buffers,
		    ROUNDS, firstBuffer]];
	}

	/* a fresh render target sampled before it is drawn, after one of its shape was drawn and let go */
	@autoreleasepool {
		NSString *problem = nil;

		@autoreleasepool {
			id<MTLTexture> used = [g_device newTextureWithDescriptor:td];

			if (used == nil || !clear_texture(used, MTLClearColorMake(0.65, 0.2, 0.9, 1.0), &problem)) {
				[bad addObject:[NSString stringWithFormat:@"sampled: %@", problem ?: @"no texture"]];
			}
		}
		id<MTLTexture> fresh = [g_device newTextureWithDescriptor:td];
		id<MTLTexture> target = [g_device newTextureWithDescriptor:td];
		id<MTLLibrary> lib = [g_device newLibraryWithSource:kFreshSource options:nil error:&error];
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLRenderPipelineState> reader = nil;
		size_t at = 0;
		unsigned n;

		if (lib != nil) {
			p.vertexFunction = [lib newFunctionWithName:@"v_full"];
			p.fragmentFunction = [lib newFunctionWithName:@"f_read"];
			p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
			reader = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
		}
		if (fresh == nil || target == nil || reader == nil) {
			[bad addObject:[NSString stringWithFormat:@"sampled: a texture or the pipeline was not made: %@",
			    error.localizedDescription ?: @"nil, no error"]];
		} else {
			id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
			id<MTLRenderCommandEncoder> e;

			d.colorAttachments[0].texture = target;
			d.colorAttachments[0].loadAction = MTLLoadActionClear;
			d.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.5, 0.5, 0.5);
			d.colorAttachments[0].storeAction = MTLStoreActionStore;
			e = [b renderCommandEncoderWithDescriptor:d];
			[e setRenderPipelineState:reader];
			[e setFragmentTexture:fresh atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
			if (!finish(b, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"sampled: %@", problem]];
			} else {
				[target getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
				if ((n = nonzero_bytes(px, BYTES, &at)) != 0) {
					[bad addObject:[NSString stringWithFormat:@"a fresh render target sampled before it was drawn "
					    "read as %u non-zero bytes of %u, the first at (%zu,%zu) RGBA %u %u %u %u", n,
					    (unsigned)BYTES, (at / 4) % TS, (at / 4) / TS, px[at & ~(size_t)3],
					    px[(at & ~(size_t)3) + 1], px[(at & ~(size_t)3) + 2], px[(at & ~(size_t)3) + 3]]];
				}
			}
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"zeros: %u new 64x64 RGBA8 textures read with -getBytes: and %u new 16 KB buffers, each after one of its "
	    "shape was written and let go, and a fresh render target sampled before it was drawn", ROUNDS, ROUNDS];
}

static NSString *const kEdgesSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 v_pos(uint i [[vertex_id]], constant float2 *p [[buffer(0)]]) { return float4(p[i], 0.0, 1.0); }\n"
"fragment half4 f_paint(constant float4 &c [[buffer(0)]]) { return half4(c); }\n";

/*
 * metal.stencil.edges (1.8 (56); hakios-alioth #11): metal.stencil.levels' stencil where a pixel is covered only in
 * part. On the K40 port Maps' satellite view shows translucent wedges along its triangles' edges, and metal.stencil.levels
 * -- every edge on a pixel boundary, every sample of a pixel alike -- passes there. Here a mesh of 128 triangles (8 x 8
 * cells of 6 pixels, each split by a diagonal; the vertices moved by fractions of a pixel, each shared by its
 * neighbours) covers the square from pixel 8 to 56 exactly, with no gap and no overlap, and its inner edges are slanted
 * across pixels: every sample inside is covered by one triangle, whatever the sample positions, so a stencil kept per
 * sample is set at every one of them. Maps' Depth32Float_Stencil8 and its two writing states (depth always, read mask
 * 0x7f, write mask 0xff, keep / keep / replace):
 *   greater-or-equal: the mesh green at reference 4, then a red cover at reference 3, which passes only where
 *   (s & 0x7f) <= 3 -- want green inside and no red at all, red outside;
 *   not-equal (Maps' "each sample once"): each cell covered twice, by both of its splits, green at alpha 0.5 blended
 *   over black at reference 3 -- at each sample the second triangle fails on the 3 the first stored -- then the red
 *   cover at 3; want G 128 inside (a sample blended twice is 191), red outside.
 * Each in a memoryless 4x pass resolved (Maps'), and at 1x (Private) as a control. A red tint or a brighter green along
 * the inner edges at 4x alone is the stencil (or the coverage) going wrong between the samples of one pixel; at 1x as
 * well, the mesh's rasterisation. The pixel either side of the square's outline is left alone.
 */
static void
test_metal_stencil_edges(MetalTest *t)
{
	enum { TS = 64, LO = 8, HI = 56, N = 8, ONCE = N * N * 6, TWICE = N * N * 12 };
	static const struct { const char *name; unsigned samples; BOOL twice; } ways[] = {
		{ "4x memoryless, greater-or-equal, the mesh once", 4, NO },
		{ "4x memoryless, not-equal, the mesh twice blended", 4, YES },
		{ "1x, greater-or-equal, the mesh once", 1, NO },
		{ "1x, not-equal, the mesh twice blended", 1, YES },
	};
	static const float all[6][2] = { { -1, -1 }, { 1, -1 }, { -1, 1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } };
	float grid[N + 1][N + 1][2], once[ONCE + 6][2], twice[TWICE + 6][2];  /* (each mesh, then the cover) */
	unsigned seed = 11, k = 0, m = 0;
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLCommandQueue> queue;
	id<MTLBuffer> onceBuffer, twiceBuffer;
	id<MTLDepthStencilState> greaterEqual, notEqual;
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kEdgesSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	queue = [g_device newCommandQueue];
	/* the grid's vertices, in pixels (row 0 the top) to clip space; each moved -1.12 .. +1.38 pixel along x and y, the
	 * ones on the square's outline only along it (more than 1.5 could make a cell of 6 concave, its split overlap) */
	for (unsigned j = 0; j <= N; j++) {
		for (unsigned i = 0; i <= N; i++) {
			float x = LO + (float)(HI - LO) * i / N, y = LO + (float)(HI - LO) * j / N;

			seed = seed * 1103515245u + 12345u;
			if (i > 0 && i < N) {
				x += (float)((seed >> 16) % 1000u) * 0.0025f - 1.12f;
			}
			seed = seed * 1103515245u + 12345u;
			if (j > 0 && j < N) {
				y += (float)((seed >> 16) % 1000u) * 0.0025f - 1.12f;
			}
			grid[j][i][0] = x * 2 / TS - 1;
			grid[j][i][1] = 1 - y * 2 / TS;
		}
	}
	/* once: each cell split along one diagonal, the two diagonals in turn; twice: each cell split both ways */
	for (unsigned j = 0; j < N; j++) {
		for (unsigned i = 0; i < N; i++) {
			const float *a = grid[j][i], *b = grid[j][i + 1], *c = grid[j + 1][i + 1], *d = grid[j + 1][i];
			const float *split[2][6] = { { a, b, c, a, c, d }, { a, b, d, b, c, d } };

			for (unsigned v = 0; v < 6; v++, k++) {
				once[k][0] = split[(i + j) & 1][v][0];
				once[k][1] = split[(i + j) & 1][v][1];
			}
			for (unsigned v = 0; v < 12; v++, m++) {
				twice[m][0] = split[v / 6][v % 6][0];
				twice[m][1] = split[v / 6][v % 6][1];
			}
		}
	}
	memcpy(once + ONCE, all, sizeof(all));
	memcpy(twice + TWICE, all, sizeof(all));
	onceBuffer = [g_device newBufferWithBytes:once length:sizeof(once) options:MTLResourceStorageModeShared];
	twiceBuffer = [g_device newBufferWithBytes:twice length:sizeof(twice) options:MTLResourceStorageModeShared];
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionGreaterEqual;
	dd.frontFaceStencil.stencilFailureOperation = MTLStencilOperationKeep;
	dd.frontFaceStencil.depthFailureOperation = MTLStencilOperationKeep;
	dd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
	dd.frontFaceStencil.readMask = 0x7f;
	dd.frontFaceStencil.writeMask = 0xff;
	dd.backFaceStencil = dd.frontFaceStencil;
	greaterEqual = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionNotEqual;
	dd.backFaceStencil = dd.frontFaceStencil;
	notEqual = [g_device newDepthStencilStateWithDescriptor:dd];
	for (unsigned w = 0; w < sizeof(ways) / sizeof(ways[0]); w++) {
		BOOL msaa = ways[w].samples > 1, overlap = ways[w].twice;
		MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		    width:TS height:TS mipmapped:NO];
		MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		    width:TS height:TS mipmapped:NO];
		MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
		    MTLPixelFormatDepth32Float_Stencil8 width:TS height:TS mipmapped:NO];
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLRenderPipelineState> pipe;
		id<MTLTexture> colour = nil, resolved, zs;
		id<MTLCommandBuffer> b;
		id<MTLRenderCommandEncoder> e;
		NSString *problem = nil;
		unsigned char px[TS * TS * 4];
		unsigned insideWrong = 0, outsideWrong = 0, want = overlap ? 128u : 255u;
		int first = -1, worst = -1, worstOff = -1;
		const float green[4] = { 0, 1, 0, overlap ? 0.5f : 1 }, red[4] = { 1, 0, 0, 1 };

		rd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		resolved = [g_device newTextureWithDescriptor:rd];
		if (msaa) {
			cd.textureType = MTLTextureType2DMultisample;
			cd.sampleCount = ways[w].samples;
			cd.storageMode = MTLStorageModeMemoryless;
			cd.usage = MTLTextureUsageRenderTarget;
			colour = [g_device newTextureWithDescriptor:cd];
			zd.textureType = MTLTextureType2DMultisample;
			zd.sampleCount = ways[w].samples;
			zd.storageMode = MTLStorageModeMemoryless;
		} else {
			zd.storageMode = MTLStorageModePrivate;
		}
		zd.usage = MTLTextureUsageRenderTarget;
		zs = [g_device newTextureWithDescriptor:zd];
		if (resolved == nil || zs == nil || (msaa && colour == nil) || onceBuffer == nil || twiceBuffer == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: a texture or a buffer was not made", ways[w].name]];
			continue;
		}
		p.vertexFunction = [lib newFunctionWithName:@"v_pos"];
		p.fragmentFunction = [lib newFunctionWithName:@"f_paint"];
		p.rasterSampleCount = ways[w].samples;
		p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
		p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
		if (overlap) {
			p.colorAttachments[0].blendingEnabled = YES;
			p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
			p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
			p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
			p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
		}
		pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
		if (pipe == nil || greaterEqual == nil || notEqual == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: the pipeline or a depth/stencil state was refused: %@",
			    ways[w].name, error.localizedDescription ?: @"nil, no error"]];
			continue;
		}
		d.colorAttachments[0].texture = msaa ? colour : resolved;
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		if (msaa) {
			d.colorAttachments[0].resolveTexture = resolved;
			d.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
		} else {
			d.colorAttachments[0].storeAction = MTLStoreActionStore;
		}
		d.depthAttachment.texture = zs;
		d.depthAttachment.loadAction = MTLLoadActionClear;
		d.depthAttachment.clearDepth = 1.0;
		d.depthAttachment.storeAction = MTLStoreActionDontCare;
		d.stencilAttachment.texture = zs;
		d.stencilAttachment.loadAction = MTLLoadActionClear;
		d.stencilAttachment.clearStencil = 0;
		d.stencilAttachment.storeAction = MTLStoreActionDontCare;
		b = [queue commandBuffer];
		e = [b renderCommandEncoderWithDescriptor:d];
		/* 1: the mesh, green (alpha 0.5 when twice), reference 4 (greater-or-equal) or 3 (not-equal); 2: the cover, red,
		 * reference 3 -- greater-or-equal passes where (s & 0x7f) <= 3, not-equal where it is not 3: outside alone */
		[e setRenderPipelineState:pipe];
		[e setDepthStencilState:overlap ? notEqual : greaterEqual];
		[e setVertexBuffer:overlap ? twiceBuffer : onceBuffer offset:0 atIndex:0];
		[e setStencilReferenceValue:overlap ? 3 : 4];
		[e setFragmentBytes:green length:sizeof(green) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:overlap ? TWICE : ONCE];
		[e setStencilReferenceValue:3];
		[e setFragmentBytes:red length:sizeof(red) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:overlap ? TWICE : ONCE vertexCount:6];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", ways[w].name, problem]];
			continue;
		}
		[resolved getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
		for (unsigned y = 0; y < TS; y++) {
			for (unsigned x = 0; x < TS; x++) {
				const unsigned char *q = px + (y * TS + x) * 4;
				/* (pixels LO..HI-1 are the square's; the one either side of its outline is left alone) */
				BOOL inside = x > LO && x < HI - 1 && y > LO && y < HI - 1,
				    outside = x < LO - 1 || x > HI || y < LO - 1 || y > HI;
				unsigned g = inside ? want : 0, r = inside ? 0 : 255;
				int off;

				if (!inside && !outside) {
					continue;
				}
				/* (BGRA bytes) green inside -- G 255, or 128 blended once -- red outside */
				if (px_near(q, 0, g, r, 255, 2)) {
					continue;
				}
				if (inside) {
					insideWrong++;
				} else {
					outsideWrong++;
				}
				if (first < 0) {
					first = (int)(y * TS + x);
				}
				off = abs((int)q[0]) + abs((int)q[1] - (int)g) + abs((int)q[2] - (int)r) + abs((int)q[3] - 255);
				if (off > worstOff) {
					worstOff = off;
					worst = (int)(y * TS + x);
				}
			}
		}
		if (insideWrong + outsideWrong == 0) {
			[good addObject:@(ways[w].name)];
		} else {
			const unsigned char *q = px + first * 4, *o = px + worst * 4;

			[bad addObject:[NSString stringWithFormat:@"%s: %u pixels wrong inside the square, %u outside it (want BGRA 0 %u "
			    "0 255 inside, 0 0 255 255 outside), the first (%d,%d) BGRA %u %u %u %u, the worst (%d,%d) BGRA %u %u %u %u",
			    ways[w].name, insideWrong, outsideWrong, want, first % TS, first / TS, q[0], q[1], q[2], q[3], worst % TS,
			    worst / TS, o[0], o[1], o[2], o[3]]];
		}
	}
	if (bad.count == 0) {
		[t pass:@"Maps' stencil where its triangles cover pixels in part (a mesh with no gap or overlap, its inner edges "
		    "slanted across pixels): green and no red inside, red outside, in every way: %@",
		    [good componentsJoinedByString:@"; "]];
	} else {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], good.count ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@"; "]] : @""];
	}
}

static NSString *const kRestartSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 v_pos(uint i [[vertex_id]], constant float2 *p [[buffer(0)]]) { return float4(p[i], 0.0, 1.0); }\n"
"fragment half4 f_paint(constant float4 &c [[buffer(0)]]) { return half4(c); }\n";

/*
 * Primitive restart, which Metal always has for an indexed draw: the index type's largest value (0xFFFF, 0xFFFFFFFF)
 * ends the strip and starts another. Two quads as one triangle strip with a restart between them: the left and right
 * quarters drawn, the middle not -- a bridging triangle would cover it, and a driver that takes the restart for a
 * vertex reads far past the buffer. Flutter's Impeller joins the strips of its paths this way.
 */
static void
test_metal_restart(MetalTest *t)
{
	enum { TS = 64 };
	static const float pos[8][2] = { { -1, -1 }, { -1, 1 }, { -0.5f, -1 }, { -0.5f, 1 }, { 0.5f, -1 }, { 0.5f, 1 }, { 1, -1 },
		{ 1, 1 } };
	static const uint16_t i16[9] = { 0, 1, 2, 3, 0xffff, 4, 5, 6, 7 };
	static const uint32_t i32[9] = { 0, 1, 2, 3, 0xffffffffu, 4, 5, 6, 7 };
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLRenderPipelineState> pipe;
	id<MTLCommandQueue> queue;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kRestartSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	p.vertexFunction = [lib newFunctionWithName:@"v_pos"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_paint"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned k = 0; k < 2; k++) {
		BOOL wide = k == 1;
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:TS
		    height:TS mipmapped:NO];
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLTexture> target;
		id<MTLBuffer> vb = [g_device newBufferWithBytes:pos length:sizeof(pos) options:MTLResourceStorageModeShared];
		id<MTLBuffer> ib = wide ? [g_device newBufferWithBytes:i32 length:sizeof(i32) options:MTLResourceStorageModeShared] :
		    [g_device newBufferWithBytes:i16 length:sizeof(i16) options:MTLResourceStorageModeShared];
		id<MTLCommandBuffer> b;
		id<MTLRenderCommandEncoder> e;
		const float green[4] = { 0, 1, 0, 1 };
		NSString *problem = nil;
		unsigned char px[TS * TS * 4];
		unsigned wrong = 0;
		int first = -1;

		td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		target = [g_device newTextureWithDescriptor:td];
		d.colorAttachments[0].texture = target;
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		d.colorAttachments[0].storeAction = MTLStoreActionStore;
		b = [queue commandBuffer];
		e = [b renderCommandEncoderWithDescriptor:d];
		[e setRenderPipelineState:pipe];
		[e setVertexBuffer:vb offset:0 atIndex:0];
		[e setFragmentBytes:green length:sizeof(green) atIndex:0];
		[e drawIndexedPrimitives:MTLPrimitiveTypeTriangleStrip indexCount:9
			       indexType:wide ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s indices: %@", wide ? "32-bit" : "16-bit", problem]];
			continue;
		}
		[target getBytes:px bytesPerRow:TS * 4 fromRegion:MTLRegionMake2D(0, 0, TS, TS) mipmapLevel:0];
		for (unsigned y = 1; y < TS - 1; y++) {
			for (unsigned x = 1; x < TS - 1; x++) {
				const unsigned char *q = px + (y * TS + x) * 4;
				BOOL on = x < TS / 4 - 1 || x > TS * 3 / 4, off = x > TS / 4 + 1 && x < TS * 3 / 4 - 1;

				if ((on && !px_near(q, 0, 255, 0, 255, 2)) || (off && !px_near(q, 0, 0, 0, 255, 2))) {
					wrong++;
					if (first < 0) {
						first = (int)(y * TS + x);
					}
				}
			}
		}
		if (wrong != 0) {
			const unsigned char *q = px + first * 4;

			[bad addObject:[NSString stringWithFormat:@"%s indices: %u pixels wrong, the first (%d,%d) BGRA %u %u %u %u (green "
			    "quarters left and right, black between)", wide ? "32-bit" : "16-bit", wrong, first % TS, first / TS, q[0], q[1],
			    q[2], q[3]]];
		}
	}
	if (bad.count == 0) {
		[t pass:@"a triangle strip restarted at 0xFFFF and at 0xFFFFFFFF: two quads, nothing between them"];
	} else {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
	}
}

/*
 * A queue's command buffers are scheduled in the order they were ENQUEUED, whatever order they are committed in --
 * which Flutter's Impeller relies on: a frame's buffer enqueued on its raster thread and committed later from a worker,
 * and a "present waiter" buffer, made after it, committed in between. Here A is enqueued first and fills a buffer, B is
 * committed and waited for (-waitUntilScheduled), and A is committed 300 ms later from another thread: B must not be
 * scheduled before A, so its wait lasts until A has been committed. (The wait runs under a timeout of its own, so a
 * driver that never schedules B fails the test instead of stopping the tab.)
 */
static void
test_metal_enqueue(MetalTest *t)
{
	NSMutableArray<NSString *> *order = [NSMutableArray array];
	dispatch_semaphore_t scheduled = dispatch_semaphore_create(0);
	__block BOOL aCommitted = NO;
	__block CFAbsoluteTime bScheduledAt = 0;
	id<MTLCommandQueue> queue;
	id<MTLCommandBuffer> a, b;
	id<MTLBuffer> filled;
	id<MTLBlitCommandEncoder> fill;
	CFAbsoluteTime began;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	filled = [g_device newBufferWithLength:256 options:MTLResourceStorageModeShared];
	memset(filled.contents, 0, 256);
	a = [queue commandBuffer];
	[a enqueue];
	b = [queue commandBuffer];
	[a addScheduledHandler:^(id<MTLCommandBuffer> x) {
		(void)x;
		@synchronized (order) {
			[order addObject:@"A"];
		}
	}];
	[b addScheduledHandler:^(id<MTLCommandBuffer> x) {
		(void)x;
		@synchronized (order) {
			[order addObject:aCommitted ? @"B" : @"B (before A was committed)"];
		}
	}];
	fill = [a blitCommandEncoder];
	[fill fillBuffer:filled range:NSMakeRange(0, 256) value:0x5a];
	[fill endEncoding];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
		aCommitted = YES;
		[a commit];
	});
	began = CFAbsoluteTimeGetCurrent();
	[b commit];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
		[b waitUntilScheduled];
		bScheduledAt = CFAbsoluteTimeGetCurrent();
		dispatch_semaphore_signal(scheduled);
	});
	if (dispatch_semaphore_wait(scheduled, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
		[t fail:@"B, committed before the A enqueued ahead of it, was never scheduled (5 s), A committed: %s",
		    aCommitted ? "yes" : "not yet"];
		return;
	}
	[a waitUntilCompleted];
	[b waitUntilCompleted];
	@synchronized (order) {
		if (order.count != 2 || ![order[0] isEqualToString:@"A"] || ![order[1] isEqualToString:@"B"]) {
			[wrong addObject:[NSString stringWithFormat:@"scheduled in the order %@, want A then B",
			    [order componentsJoinedByString:@", "]]];
		}
	}
	if (bScheduledAt - began < 0.25) {
		[wrong addObject:[NSString stringWithFormat:@"B's -waitUntilScheduled returned after %.0f ms, before A was "
		    "committed (300 ms)", (bScheduledAt - began) * 1000]];
	}
	if (((const unsigned char *)filled.contents)[255] != 0x5a) {
		[wrong addObject:[NSString stringWithFormat:@"A's fill did not land (byte 255 is %#x)",
		    ((const unsigned char *)filled.contents)[255]]];
	}
	if (wrong.count == 0) {
		[t pass:@"B, committed first, scheduled after the A enqueued before it: its wait lasted %.0f ms, A's fill landed",
		    (bScheduledAt - began) * 1000];
	} else {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
	}
}

#pragma mark video frames as textures

static NSString *const kPlanesKernel = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_planes(texture2d<float, access::read> y [[texture(0)]], texture2d<float, access::read> c [[texture(1)]],\n"
"                     device float *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"    uint i = p.y * 64 + p.x;\n"
"    out[i * 3] = y.read(p).r;\n"
"    float2 cc = c.read(p / 2).rg;\n"
"    out[i * 3 + 1] = cc.x;\n"
"    out[i * 3 + 2] = cc.y;\n"
"}\n";

/*
 * A video frame the way a game's cutscene or a video player hands one to Metal: a 4:2:0 CVPixelBuffer over an IOSurface
 * (luma, then chroma interleaved at half size), each plane a texture through CVMetalTextureCache -- R8 and RG8 over the
 * surface's own memory, which our device makes (-newTextureWithDescriptor:iosurface:plane:) -- read by a kernel.
 */
static void
test_metal_cvtexture(MetalTest *t)
{
	enum { CVT_W = 64, CVT_H = 32 };
	NSDictionary *attrs = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES };
	CVPixelBufferRef frame = NULL;
	CVMetalTextureCacheRef cache = NULL;
	CVMetalTextureRef yt = NULL, ct = NULL;
	id<MTLTexture> y, c;
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLComputePipelineState> pipe;
	id<MTLBuffer> out;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;
	NSString *problem = nil;
	unsigned off = 0;
	float first[3] = { 0 };

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if (CVPixelBufferCreate(NULL, CVT_W, CVT_H, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, (__bridge CFDictionaryRef)attrs,
	    &frame) != kCVReturnSuccess || frame == NULL) {
		[t fail:@"no 4:2:0 CVPixelBuffer over an IOSurface"];
		return;
	}
	CVPixelBufferLockBaseAddress(frame, 0);
	{
		uint8_t *yp = CVPixelBufferGetBaseAddressOfPlane(frame, 0), *cp = CVPixelBufferGetBaseAddressOfPlane(frame, 1);
		size_t yr = CVPixelBufferGetBytesPerRowOfPlane(frame, 0), cr = CVPixelBufferGetBytesPerRowOfPlane(frame, 1);

		for (unsigned row = 0; row < CVT_H; row++) {
			for (unsigned col = 0; col < CVT_W; col++) {
				yp[row * yr + col] = (uint8_t)(col * 3 + row);
			}
		}
		for (unsigned row = 0; row < CVT_H / 2; row++) {
			for (unsigned col = 0; col < CVT_W / 2; col++) {
				cp[row * cr + col * 2] = (uint8_t)(100 + col);
				cp[row * cr + col * 2 + 1] = (uint8_t)(40 + row * 5);
			}
		}
	}
	CVPixelBufferUnlockBaseAddress(frame, 0);
	if (CVMetalTextureCacheCreate(NULL, NULL, g_device, NULL, &cache) != kCVReturnSuccess || cache == NULL) {
		CVPixelBufferRelease(frame);
		[t fail:@"CVMetalTextureCacheCreate refused the device"];
		return;
	}
	CVReturn ry = CVMetalTextureCacheCreateTextureFromImage(NULL, cache, frame, NULL, MTLPixelFormatR8Unorm, CVT_W,
	    CVT_H, 0, &yt);
	CVReturn rc = CVMetalTextureCacheCreateTextureFromImage(NULL, cache, frame, NULL, MTLPixelFormatRG8Unorm, CVT_W / 2,
	    CVT_H / 2, 1, &ct);
	y = yt != NULL ? CVMetalTextureGetTexture(yt) : nil;
	c = ct != NULL ? CVMetalTextureGetTexture(ct) : nil;
	if (y == nil || c == nil) {
		[t fail:@"CVMetalTextureCache gave no texture for the %s plane (CVReturn %d for luma, %d for chroma; the frame "
		    "%s an IOSurface, %zu planes)", y == nil ? "luma" : "chroma", ry, rc,
		    CVPixelBufferGetIOSurface(frame) != NULL ? "is over" : "is NOT over", CVPixelBufferGetPlaneCount(frame)];
		goto done;
	}
	lib = [g_device newLibraryWithSource:kPlanesKernel options:nil error:&error];
	pipe = lib != nil ? [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_planes"] error:&error] :
	    nil;
	if (pipe == nil) {
		[t fail:@"the kernel did not build: %@", error.localizedDescription ?: @"nil, no error"];
		goto done;
	}
	out = [g_device newBufferWithLength:CVT_W * CVT_H * 3 * sizeof(float) options:MTLResourceStorageModeShared];
	buffer = [[g_device newCommandQueue] commandBuffer];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:pipe];
	[e setTexture:y atIndex:0];
	[e setTexture:c atIndex:1];
	[e setBuffer:out offset:0 atIndex:0];
	[e dispatchThreads:MTLSizeMake(CVT_W, CVT_H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		goto done;
	}
	for (unsigned row = 0; row < CVT_H; row++) {
		for (unsigned col = 0; col < CVT_W; col++) {
			const float *v = (const float *)out.contents + (row * CVT_W + col) * 3;
			float wy = (float)((col * 3 + row) & 255) / 255.0f, wcb = (float)(100 + col / 2) / 255.0f,
			    wcr = (float)(40 + (row / 2) * 5) / 255.0f;

			off += fabsf(v[0] - wy) > 0.003f || fabsf(v[1] - wcb) > 0.003f || fabsf(v[2] - wcr) > 0.003f;
		}
	}
	memcpy(first, out.contents, sizeof(first));
	if (off == 0) {
		[t pass:@"a 4:2:0 frame's two planes through CVMetalTextureCache (R8 %lux%lu, RG8 %lux%lu): every sample right",
		    (unsigned long)y.width, (unsigned long)y.height, (unsigned long)c.width, (unsigned long)c.height];
	} else {
		[t fail:@"%u of %u pixels wrong (the first: Y %.3f Cb %.3f Cr %.3f, want 0.000 0.392 0.157)", off, CVT_W * CVT_H,
		    first[0], first[1], first[2]];
	}
done:
	if (yt != NULL) {
		CFRelease(yt);
	}
	if (ct != NULL) {
		CFRelease(ct);
	}
	CFRelease(cache);
	CVPixelBufferRelease(frame);
}

#pragma mark Metal Performance Shaders

/*
 * MPS on the device -- Core Image's filters, Vision and Core ML go through it -- which says whether it takes a device
 * by its GPU families (MPSSupportsMTLDevice: Apple2 or later). A Gaussian blur of one bright point in a float texture
 * (the middle, the symmetry, the sum kept) and a 16 x 16 matrix product against the processor's. MPS's own kernels,
 * compiled for this device by our compiler.
 */
static void
test_metal_mps(MetalTest *t)
{
	enum { MPS_SIDE = 33, MPS_N = 16 };
	float *plane, sum = 0, mid, left, right, up, down;
	MTLTextureDescriptor *td;
	id<MTLTexture> src, dst;
	id<MTLCommandBuffer> buffer;
	id<MTLBuffer> a, b, c;
	NSString *problem = nil;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	unsigned off = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	/* (linked weakly: its classes there means its functions are too) */
	if (NSClassFromString(@"MPSImageGaussianBlur") == nil) {
		[t skip:@"no MetalPerformanceShaders"];
		return;
	}
	if (!MPSSupportsMTLDevice(g_device)) {
		/* (the K40's driver tells MPS no family: MPSImage's kernels are not in the system as AIR, and with Apple2
		 * told a blur aborted in MPSDevice::GetLibrary -- so this is the answer that keeps applications alive) */
		[t skip:@"MPSSupportsMTLDevice says NO for this device: applications that ask take their own road"];
		return;
	}
	plane = calloc(MPS_SIDE * MPS_SIDE, sizeof(float));
	plane[(MPS_SIDE / 2) * MPS_SIDE + MPS_SIDE / 2] = 1.0f;
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:MPS_SIDE height:MPS_SIDE
	    mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	src = [g_device newTextureWithDescriptor:td];
	dst = [g_device newTextureWithDescriptor:td];
	[src replaceRegion:MTLRegionMake2D(0, 0, MPS_SIDE, MPS_SIDE) mipmapLevel:0 withBytes:plane bytesPerRow:MPS_SIDE * 4];
	a = [g_device newBufferWithLength:MPS_N * MPS_N * 4 options:MTLResourceStorageModeShared];
	b = [g_device newBufferWithLength:MPS_N * MPS_N * 4 options:MTLResourceStorageModeShared];
	c = [g_device newBufferWithLength:MPS_N * MPS_N * 4 options:MTLResourceStorageModeShared];
	for (unsigned i = 0; i < MPS_N * MPS_N; i++) {
		((float *)a.contents)[i] = (float)(i % 7) - 3.0f;
		((float *)b.contents)[i] = (float)(i % 5) - 2.0f;
	}
	buffer = [[g_device newCommandQueue] commandBuffer];
	{
		MPSImageGaussianBlur *blur = [[MPSImageGaussianBlur alloc] initWithDevice:g_device sigma:2.0f];
		MPSMatrixDescriptor *md = [MPSMatrixDescriptor matrixDescriptorWithRows:MPS_N columns:MPS_N rowBytes:MPS_N * 4
		    dataType:MPSDataTypeFloat32];
		MPSMatrixMultiplication *mul = [[MPSMatrixMultiplication alloc] initWithDevice:g_device transposeLeft:NO
		    transposeRight:NO resultRows:MPS_N resultColumns:MPS_N interiorColumns:MPS_N alpha:1.0 beta:0.0];

		if (blur == nil || mul == nil) {
			free(plane);
			[t fail:@"MPS gave %s nil", blur == nil ? "the Gaussian blur" : "the matrix multiplication"];
			return;
		}
		[blur encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dst];
		[mul encodeToCommandBuffer:buffer leftMatrix:[[MPSMatrix alloc] initWithBuffer:a descriptor:md]
		    rightMatrix:[[MPSMatrix alloc] initWithBuffer:b descriptor:md]
		    resultMatrix:[[MPSMatrix alloc] initWithBuffer:c descriptor:md]];
	}
	if (!finish(buffer, &problem)) {
		free(plane);
		[t fail:@"%@", problem];
		return;
	}
	[dst getBytes:plane bytesPerRow:MPS_SIDE * 4 fromRegion:MTLRegionMake2D(0, 0, MPS_SIDE, MPS_SIDE) mipmapLevel:0];
	for (unsigned i = 0; i < MPS_SIDE * MPS_SIDE; i++) {
		sum += plane[i];
	}
	mid = plane[(MPS_SIDE / 2) * MPS_SIDE + MPS_SIDE / 2];
	left = plane[(MPS_SIDE / 2) * MPS_SIDE + MPS_SIDE / 2 - 2];
	right = plane[(MPS_SIDE / 2) * MPS_SIDE + MPS_SIDE / 2 + 2];
	up = plane[(MPS_SIDE / 2 - 2) * MPS_SIDE + MPS_SIDE / 2];
	down = plane[(MPS_SIDE / 2 + 2) * MPS_SIDE + MPS_SIDE / 2];
	/* (sigma 2: the middle 1 / (2 pi 4) = 0.0398, two away 0.0398 e^(-1/2) = 0.0241) */
	if (fabsf(mid - 0.0398f) > 0.008f || fabsf(left - right) > 0.002f || fabsf(up - down) > 0.002f ||
	    fabsf(left - up) > 0.002f || fabsf(left - 0.0241f) > 0.006f || fabsf(sum - 1.0f) > 0.05f) {
		[wrong addObject:[NSString stringWithFormat:@"blur: middle %.4f (want 0.0398), two away %.4f %.4f %.4f %.4f "
		    "(want 0.0241), sum %.3f (want 1)", mid, left, right, up, down, sum]];
	}
	free(plane);
	for (unsigned r = 0; r < MPS_N; r++) {
		for (unsigned col = 0; col < MPS_N; col++) {
			float want = 0;

			for (unsigned k = 0; k < MPS_N; k++) {
				want += ((float *)a.contents)[r * MPS_N + k] * ((float *)b.contents)[k * MPS_N + col];
			}
			off += fabsf(((float *)c.contents)[r * MPS_N + col] - want) > 1e-3f;
		}
	}
	if (off != 0) {
		[wrong addObject:[NSString stringWithFormat:@"matrix product: %u of %u values wrong (C[0][0] %.2f)", off, MPS_N * MPS_N,
		    ((float *)c.contents)[0]]];
	}
	if (wrong.count == 0) {
		[t pass:@"MPS takes the device; a Gaussian blur (sigma 2: middle %.4f, sum %.3f) and a 16 x 16 matrix product "
		    "right", mid, sum];
	} else {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
	}
}

/*
 * The image kernels an application makes itself, whatever MPSSupportsMTLDevice says -- as Telegram's media editor,
 * round videos and call screen do (MPSImageHistogram, GaussianBlur, Convolution, BilinearScale, LanczosScale). On the
 * K40 they are the port's own (libhakios.metal's alioth_mps.m, 2026-11-15: MPS has no kernels there and Nagram died
 * making a histogram); each is checked against the same arithmetic on the processor.
 */
static id<MTLTexture>
mps_texture(MTLPixelFormat format, NSUInteger w, NSUInteger h, const void *bytes, NSUInteger row_bytes)
{
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
	id<MTLTexture> tex;

	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	tex = [g_device newTextureWithDescriptor:td];
	if (bytes != NULL) {
		[tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:bytes bytesPerRow:row_bytes];
	}
	return tex;
}

static BOOL
mps_ready(MetalTest *t, NSString *cls)
{
	if (g_device == nil) {
		[t skip:@"no device"];
		return NO;
	}
	if (NSClassFromString(cls) == nil) {
		[t skip:@"no MetalPerformanceShaders"];
		return NO;
	}
	return YES;
}

/* a 64 x 64 R8 ramp (every value 16 times) and a BGRA8 one, 256 bins; then a quarter of it added on (zeroHistogram NO) */
static void
test_mps_histogram(MetalTest *t)
{
	enum { S = 64 };
	uint8_t r8[S * S], bgra[S * S * 4];
	NSString *problem = nil;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];

	if (!mps_ready(t, @"MPSImageHistogram")) {
		return;
	}
	for (unsigned i = 0; i < S * S; i++) {
		r8[i] = (uint8_t)(i & 255);
		bgra[4 * i] = (uint8_t)(i & 255), bgra[4 * i + 1] = (uint8_t)(255 - (i & 255)), bgra[4 * i + 2] = (uint8_t)((i * 7) & 255);
		bgra[4 * i + 3] = 255;
	}
	MPSImageHistogramInfo info = { .numberOfHistogramEntries = 256, .histogramForAlpha = NO,
		                       .minPixelValue = { 0, 0, 0, 0 }, .maxPixelValue = { 1, 1, 1, 1 } };
	MPSImageHistogram *h = [[MPSImageHistogram alloc] initWithDevice:g_device histogramInfo:&info];
	size_t one = [h histogramSizeForSourceFormat:MTLPixelFormatR8Unorm], three = [h histogramSizeForSourceFormat:MTLPixelFormatBGRA8Unorm];

	if (one != 256 * 4 || three != 3 * 256 * 4) {
		[t fail:@"histogramSizeForSourceFormat: R8 %zu (want 1024), BGRA8 %zu (want 3072)", one, three];
		return;
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:one + three options:MTLResourceStorageModeShared];
	id<MTLTexture> a = mps_texture(MTLPixelFormatR8Unorm, S, S, r8, S), b = mps_texture(MTLPixelFormatBGRA8Unorm, S, S, bgra, S * 4);
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];

	memset(out.contents, 0xff, out.length);
	h.zeroHistogram = YES;
	[h encodeToCommandBuffer:buffer sourceTexture:a histogram:out histogramOffset:0];
	[h encodeToCommandBuffer:buffer sourceTexture:b histogram:out histogramOffset:one];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *got = out.contents;
	uint32_t want[4][256];

	memset(want, 0, sizeof(want));
	for (unsigned i = 0; i < S * S; i++) {
		want[0][r8[i]]++;
		want[1][bgra[4 * i + 2]]++;     /* (red, green, blue: the texture's channels as read, not as stored) */
		want[2][bgra[4 * i + 1]]++;
		want[3][bgra[4 * i]]++;
	}
	unsigned off = 0;

	for (unsigned i = 0; i < 256; i++) {
		off += got[i] != want[0][i];
		for (unsigned c = 0; c < 3; c++) {
			off += got[256 + c * 256 + i] != want[1 + c][i];
		}
	}
	if (off != 0) {
		[wrong addObject:[NSString stringWithFormat:@"%u of 1024 bins wrong (R8 bin 0 %u, want %u; BGRA red bin 0 %u, want %u)",
		    off, got[0], want[0][0], got[256], want[1][0]]];
	}
	/* a quarter (the top left 32 x 32) added onto the R8 histogram */
	buffer = [[g_device newCommandQueue] commandBuffer];
	h.zeroHistogram = NO;
	h.clipRectSource = MTLRegionMake2D(0, 0, S / 2, S / 2);
	[h encodeToCommandBuffer:buffer sourceTexture:a histogram:out histogramOffset:0];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (unsigned y = 0; y < S / 2; y++) {
		for (unsigned x = 0; x < S / 2; x++) {
			want[0][r8[y * S + x]]++;
		}
	}
	off = 0;
	for (unsigned i = 0; i < 256; i++) {
		off += got[i] != want[0][i];
	}
	if (off != 0) {
		[wrong addObject:[NSString stringWithFormat:@"clipRectSource + zeroHistogram NO: %u of 256 bins wrong", off]];
	}
	if (wrong.count == 0) {
		[t pass:@"R8 and BGRA8 histograms (256 bins) right; a clipped quarter added on right (%@)", NSStringFromClass([h class])];
	} else {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
	}
}

/* a 33 x 33 float texture with one bright point blurred (sigma 2, clamped edges): the middle, the symmetry, the sum */
static void
test_mps_blur(MetalTest *t)
{
	enum { S = 33 };
	float plane[S * S];
	NSString *problem = nil;

	if (!mps_ready(t, @"MPSImageGaussianBlur")) {
		return;
	}
	memset(plane, 0, sizeof(plane));
	plane[(S / 2) * S + S / 2] = 1;
	id<MTLTexture> src = mps_texture(MTLPixelFormatR32Float, S, S, plane, S * 4), dst = mps_texture(MTLPixelFormatR32Float, S, S, NULL, 0);
	MPSImageGaussianBlur *blur = [[MPSImageGaussianBlur alloc] initWithDevice:g_device sigma:2.0f];
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];

	blur.edgeMode = MPSImageEdgeModeClamp;
	[blur encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dst];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[dst getBytes:plane bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
	float sum = 0, mid = plane[(S / 2) * S + S / 2], l = plane[(S / 2) * S + S / 2 - 2], r = plane[(S / 2) * S + S / 2 + 2];
	float u = plane[(S / 2 - 2) * S + S / 2], d = plane[(S / 2 + 2) * S + S / 2];

	for (unsigned i = 0; i < S * S; i++) {
		sum += plane[i];
	}
	if (fabsf(mid - 0.0398f) > 0.008f || fabsf(l - r) > 0.002f || fabsf(u - d) > 0.002f || fabsf(l - u) > 0.002f ||
	    fabsf(l - 0.0241f) > 0.006f || fabsf(sum - 1) > 0.05f || blur.sigma != 2.0f) {
		[t fail:@"middle %.4f (want 0.0398), two away %.4f %.4f %.4f %.4f (want 0.0241), sum %.3f (want 1), sigma %.2f", mid, l, r,
		    u, d, sum, blur.sigma];
	} else {
		[t pass:@"sigma 2: middle %.4f, two away %.4f, sum %.3f (%@)", mid, l, sum, NSStringFromClass([blur class])];
	}
}

/* Telegram's call-screen sharpen (3 x 3: centre 1 + 4s, the four neighbours -s) on a float pattern, clamped edges */
static void
test_mps_convolution(MetalTest *t)
{
	enum { W = 16, H = 12 };
	float in[W * H], out[W * H], s = 0.3f, w[9] = { 0, -s, 0, -s, 1 + 4 * s, -s, 0, -s, 0 };
	NSString *problem = nil;

	if (!mps_ready(t, @"MPSImageConvolution")) {
		return;
	}
	for (unsigned i = 0; i < W * H; i++) {
		in[i] = (float)((i * 37) % 11) / 10.0f;
	}
	id<MTLTexture> src = mps_texture(MTLPixelFormatR32Float, W, H, in, W * 4), dst = mps_texture(MTLPixelFormatR32Float, W, H, NULL, 0);
	MPSImageConvolution *conv = [[MPSImageConvolution alloc] initWithDevice:g_device kernelWidth:3 kernelHeight:3 weights:w];
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];

	conv.edgeMode = MPSImageEdgeModeClamp;
	[conv encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dst];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[dst getBytes:out bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	unsigned off = 0;
	float first_got = 0, first_want = 0;

	for (int y = 0; y < H; y++) {
		for (int x = 0; x < W; x++) {
			float want = 0;

			for (int j = 0; j < 3; j++) {
				for (int i = 0; i < 3; i++) {
					int sx = x + i - 1 < 0 ? 0 : x + i - 1 >= W ? W - 1 : x + i - 1;
					int sy = y + j - 1 < 0 ? 0 : y + j - 1 >= H ? H - 1 : y + j - 1;

					want += w[j * 3 + i] * in[sy * W + sx];
				}
			}
			if (fabsf(out[y * W + x] - want) > 1e-4f && off++ == 0) {
				first_got = out[y * W + x], first_want = want;
			}
		}
	}
	if (off != 0) {
		[t fail:@"%u of %u pixels wrong (the first %.4f, want %.4f)", off, W * H, first_got, first_want];
	} else {
		[t pass:@"a 3 x 3 sharpen of %u x %u right, edges clamped (%@)", W, H, NSStringFromClass([conv class])];
	}
}

/* bilinear halving of a float ramp (each pixel the mean of its 2 x 2), then Lanczos: a flat field stays flat shrunk and
 * grown, a ramp stays a ramp grown (monotonic, its middle where it was) */
static void
test_mps_scale(MetalTest *t)
{
	enum { W = 32, H = 16 };
	float in[W * H], half[(W / 2) * (H / 2)], flat[W * H], big[(W * 2) * (H * 2)], small[(W / 3) * (H / 3)];
	NSString *problem = nil;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];

	if (!mps_ready(t, @"MPSImageBilinearScale") || !mps_ready(t, @"MPSImageLanczosScale")) {
		return;
	}
	for (unsigned y = 0; y < H; y++) {
		for (unsigned x = 0; x < W; x++) {
			in[y * W + x] = (float)x / W + (float)y / (4 * H);
			flat[y * W + x] = 0.625f;
		}
	}
	id<MTLTexture> src = mps_texture(MTLPixelFormatR32Float, W, H, in, W * 4);
	id<MTLTexture> fsrc = mps_texture(MTLPixelFormatR32Float, W, H, flat, W * 4);
	id<MTLTexture> dhalf = mps_texture(MTLPixelFormatR32Float, W / 2, H / 2, NULL, 0);
	id<MTLTexture> dbig = mps_texture(MTLPixelFormatR32Float, W * 2, H * 2, NULL, 0);
	id<MTLTexture> dsmall = mps_texture(MTLPixelFormatR32Float, W / 3, H / 3, NULL, 0);
	id<MTLTexture> dramp = mps_texture(MTLPixelFormatR32Float, W * 2, H * 2, NULL, 0);
	MPSImageBilinearScale *bl = [[MPSImageBilinearScale alloc] initWithDevice:g_device];
	MPSImageLanczosScale *lz = [[MPSImageLanczosScale alloc] initWithDevice:g_device];
	id<MTLCommandBuffer> buffer = [[g_device newCommandQueue] commandBuffer];

	[bl encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dhalf];
	lz.edgeMode = MPSImageEdgeModeClamp;
	[lz encodeToCommandBuffer:buffer sourceTexture:fsrc destinationTexture:dbig];
	[lz encodeToCommandBuffer:buffer sourceTexture:fsrc destinationTexture:dsmall];
	[lz encodeToCommandBuffer:buffer sourceTexture:src destinationTexture:dramp];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[dhalf getBytes:half bytesPerRow:(W / 2) * 4 fromRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0];
	unsigned off = 0;

	for (unsigned y = 0; y < H / 2; y++) {
		for (unsigned x = 0; x < W / 2; x++) {
			float want = (in[2 * y * W + 2 * x] + in[2 * y * W + 2 * x + 1] + in[(2 * y + 1) * W + 2 * x] +
			    in[(2 * y + 1) * W + 2 * x + 1]) / 4;

			off += fabsf(half[y * (W / 2) + x] - want) > 2e-3f;
		}
	}
	if (off != 0) {
		[wrong addObject:[NSString stringWithFormat:@"bilinear halving: %u of %u wrong (the first %.4f, want %.4f)", off,
		    (W / 2) * (H / 2), half[0], (in[0] + in[1] + in[W] + in[W + 1]) / 4]];
	}
	[dbig getBytes:big bytesPerRow:(W * 2) * 4 fromRegion:MTLRegionMake2D(0, 0, W * 2, H * 2) mipmapLevel:0];
	[dsmall getBytes:small bytesPerRow:(W / 3) * 4 fromRegion:MTLRegionMake2D(0, 0, W / 3, H / 3) mipmapLevel:0];
	off = 0;
	for (unsigned i = 0; i < (W * 2) * (H * 2); i++) {
		off += fabsf(big[i] - 0.625f) > 2e-3f;
	}
	for (unsigned i = 0; i < (W / 3) * (H / 3); i++) {
		off += fabsf(small[i] - 0.625f) > 2e-3f;
	}
	if (off != 0) {
		[wrong addObject:[NSString stringWithFormat:@"Lanczos of a flat field: %u values not 0.625 (grown %.4f, shrunk %.4f)", off,
		    big[0], small[0]]];
	}
	[dramp getBytes:big bytesPerRow:(W * 2) * 4 fromRegion:MTLRegionMake2D(0, 0, W * 2, H * 2) mipmapLevel:0];
	off = 0;
	for (unsigned x = 3; x + 3 < W * 2; x++) {
		off += big[H * (W * 2) + x] < big[H * (W * 2) + x - 1] - 2e-3f;   /* (a row in the middle: rising) */
	}
	float middle = big[H * (W * 2) + W], want_middle = (in[(H / 2) * W + W / 2 - 1] + in[(H / 2) * W + W / 2]) / 2;

	if (off != 0 || fabsf(middle - want_middle) > 0.02f) {
		[wrong addObject:[NSString stringWithFormat:@"Lanczos of a ramp grown: %u steps down, the middle %.4f (want about %.4f)",
		    off, middle, want_middle]];
	}
	if (wrong.count == 0) {
		[t pass:@"bilinear halving right; Lanczos keeps a flat field grown and shrunk, a ramp grown rises (%@, %@)",
		    NSStringFromClass([bl class]), NSStringFromClass([lz class])];
	} else {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
	}
}

/*
 * mps.probe (a diagnosis, local builds): mps.blur and Lanczos growing read all zeros (11-16) while the single-pass
 * kernels and metal.compute (32 x 32 RGBA16Float) pass. A kernel's writes into textures of several sizes and formats,
 * read back; a write then a second kernel's read of it (one encoder, two encoders); and the blur at several sizes --
 * which of them loses what was written.
 */
static NSString *const kProbeSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void probe_write(texture2d<float, access::write> t [[texture(0)]], constant uint2 &size [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= size.x || gid.y >= size.y) return;\n"
"    t.write(float4(float(gid.x + 1) / 128.0, float(gid.y + 1) / 128.0, 0.25, 1.0), gid);\n"
"}\n"
"kernel void probe_copy(texture2d<float, access::read> s [[texture(0)]], texture2d<float, access::write> d [[texture(1)]],\n"
"    constant uint2 &size [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= size.x || gid.y >= size.y) return;\n"
"    d.write(float4(s.read(gid).x, 0.0, 0.0, 1.0), gid);\n"
"}\n";

/* the red channel of a W x H texture of FORMAT (R32Float, RGBA16Float, RGBA32Float) into OUT */
static void
probe_red(id<MTLTexture> t, MTLPixelFormat format, unsigned w, unsigned h, float *out)
{
	if (format == MTLPixelFormatR32Float) {
		[t getBytes:out bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
	} else if (format == MTLPixelFormatRGBA16Float) {
		__fp16 *px = calloc((size_t)w * h * 4, sizeof(__fp16));

		[t getBytes:px bytesPerRow:w * 8 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
		for (unsigned i = 0; i < w * h; i++) {
			out[i] = (float)px[i * 4];
		}
		free(px);
	} else {
		float *px = calloc((size_t)w * h * 4, sizeof(float));

		[t getBytes:px bytesPerRow:w * 16 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
		for (unsigned i = 0; i < w * h; i++) {
			out[i] = px[i * 4];
		}
		free(px);
	}
}

/* "ok" or how many of W x H red values are not (x + 1) / 128, with the first wrong one */
static NSString *
probe_verdict(const float *red, unsigned w, unsigned h)
{
	unsigned bad = 0, first = 0;

	for (unsigned y = 0; y < h; y++) {
		for (unsigned x = 0; x < w; x++) {
			if (fabsf(red[y * w + x] - (float)(x + 1) / 128) > 1e-3f && bad++ == 0) {
				first = y * w + x;
			}
		}
	}
	return bad == 0 ? @"ok" : [NSString stringWithFormat:@"%u bad (at %u,%u %.3f)", bad, first % w, first / w, red[first]];
}

static void
test_mps_probe(MetalTest *t)
{
	static const struct { unsigned w, h; } sizes[] = { { 10, 16 }, { 16, 16 }, { 17, 17 }, { 33, 33 }, { 64, 16 } };
	static const struct { MTLPixelFormat f; const char *name; } formats[] = {
		{ MTLPixelFormatR32Float, "R32F" }, { MTLPixelFormatRGBA16Float, "RGBA16F" }, { MTLPixelFormatRGBA32Float, "RGBA32F" } };
	NSError *error = nil;
	NSString *problem = nil;
	NSMutableArray<NSString *> *lines = [NSMutableArray array];
	BOOL all = YES;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kProbeSource options:nil error:&error];
	id<MTLComputePipelineState> pw = lib ? [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"probe_write"]
	                                                                               error:&error] : nil;
	id<MTLComputePipelineState> pc = lib ? [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"probe_copy"]
	                                                                               error:&error] : nil;
	if (pw == nil || pc == nil) {
		[t fail:@"the probe's kernels: %@", error.localizedDescription ?: @"?"];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];

	for (unsigned fi = 0; fi < sizeof(formats) / sizeof(formats[0]); fi++) {
		NSMutableArray<NSString *> *cells = [NSMutableArray array];

		for (unsigned si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
			unsigned w = sizes[si].w, h = sizes[si].h, size[2] = { w, h };
			MTLSize groups = MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1), per = MTLSizeMake(8, 8, 1);
			float *red = calloc((size_t)w * h, sizeof(float));
			NSString *v[3];

			/* 1. one kernel writes, the processor reads */
			id<MTLTexture> a = mps_texture(formats[fi].f, w, h, NULL, 0);
			id<MTLCommandBuffer> b = [queue commandBuffer];
			id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

			[e setComputePipelineState:pw];
			[e setTexture:a atIndex:0];
			[e setBytes:size length:sizeof(size) atIndex:0];
			[e dispatchThreadgroups:groups threadsPerThreadgroup:per];
			[e endEncoding];
			if (!finish(b, &problem)) {
				[t fail:@"%@", problem];
				free(red);
				return;
			}
			probe_red(a, formats[fi].f, w, h, red);
			v[0] = probe_verdict(red, w, h);
			/* 2, 3. one kernel writes, a second reads it into R32Float: in one encoder, then in two */
			for (int split = 0; split < 2; split++) {
				id<MTLTexture> m = mps_texture(formats[fi].f, w, h, NULL, 0), d = mps_texture(MTLPixelFormatR32Float, w, h, NULL, 0);

				b = [queue commandBuffer];
				e = [b computeCommandEncoder];
				[e setComputePipelineState:pw];
				[e setTexture:m atIndex:0];
				[e setBytes:size length:sizeof(size) atIndex:0];
				[e dispatchThreadgroups:groups threadsPerThreadgroup:per];
				if (split) {
					[e endEncoding];
					e = [b computeCommandEncoder];
				}
				[e setComputePipelineState:pc];
				[e setTexture:m atIndex:0];
				[e setTexture:d atIndex:1];
				[e setBytes:size length:sizeof(size) atIndex:0];
				[e dispatchThreadgroups:groups threadsPerThreadgroup:per];
				[e endEncoding];
				if (!finish(b, &problem)) {
					[t fail:@"%@", problem];
					free(red);
					return;
				}
				probe_red(d, MTLPixelFormatR32Float, w, h, red);
				v[1 + split] = probe_verdict(red, w, h);
			}
			free(red);
			all = all && [v[0] isEqualToString:@"ok"] && [v[1] isEqualToString:@"ok"] && [v[2] isEqualToString:@"ok"];
			[cells addObject:[NSString stringWithFormat:@"%ux%u w %@, w+r1 %@, w+r2 %@", w, h, v[0], v[1], v[2]]];
		}
		[lines addObject:[NSString stringWithFormat:@"%s: %@", formats[fi].name, [cells componentsJoinedByString:@"; "]]];
	}
	/* 4. MPSImageGaussianBlur of a point at several sizes: what is left of it (1 = all) */
	if (NSClassFromString(@"MPSImageGaussianBlur") != nil) {
		static const unsigned blur_sizes[] = { 9, 15, 16, 17, 24, 33 };
		NSMutableArray<NSString *> *cells = [NSMutableArray array];

		for (unsigned i = 0; i < sizeof(blur_sizes) / sizeof(blur_sizes[0]); i++) {
			unsigned s = blur_sizes[i];
			float *plane = calloc((size_t)s * s, sizeof(float)), sum = 0;

			plane[(s / 2) * s + s / 2] = 1;
			id<MTLTexture> src = mps_texture(MTLPixelFormatR32Float, s, s, plane, s * 4), dst = mps_texture(MTLPixelFormatR32Float, s, s, NULL, 0);
			MPSImageGaussianBlur *blur = [[MPSImageGaussianBlur alloc] initWithDevice:g_device sigma:1.0f];
			id<MTLCommandBuffer> b = [queue commandBuffer];

			blur.edgeMode = MPSImageEdgeModeClamp;
			[blur encodeToCommandBuffer:b sourceTexture:src destinationTexture:dst];
			if (finish(b, &problem)) {
				[dst getBytes:plane bytesPerRow:s * 4 fromRegion:MTLRegionMake2D(0, 0, s, s) mipmapLevel:0];
				for (unsigned k = 0; k < s * s; k++) {
					sum += plane[k];
				}
				[cells addObject:[NSString stringWithFormat:@"%u: %.3f", s, sum]];
				all = all && fabsf(sum - 1) < 0.05f;
			} else {
				[cells addObject:[NSString stringWithFormat:@"%u: %@", s, problem]];
				all = NO;
			}
			free(plane);
		}
		[lines addObject:[NSString stringWithFormat:@"blur sigma 1, the sum left: %@", [cells componentsJoinedByString:@", "]]];
	}
	if (all) {
		[t pass:@"%@", [lines componentsJoinedByString:@" | "]];
	} else {
		[t fail:@"%@", [lines componentsJoinedByString:@" | "]];
	}
}

#pragma mark what of Metal's API the device's objects answer

/* a protocol's instance methods, required and optional, with those of the protocols it adopts (not NSObject's) */
static void
api_methods(Protocol *p, NSMutableSet<NSString *> *into, NSMutableSet<NSString *> *seen)
{
	NSString *name = @(protocol_getName(p));
	Protocol * __unsafe_unretained *adopted;
	unsigned n = 0;

	if ([seen containsObject:name] || [name isEqualToString:@"NSObject"]) {
		return;
	}
	[seen addObject:name];
	for (int required = 0; required < 2; required++) {
		struct objc_method_description *m = protocol_copyMethodDescriptionList(p, required == 1, YES, &n);

		for (unsigned i = 0; i < n; i++) {
			[into addObject:NSStringFromSelector(m[i].name)];
		}
		free(m);
	}
	adopted = protocol_copyProtocolList(p, &n);
	for (unsigned i = 0; i < n; i++) {
		api_methods(adopted[i], into, seen);
	}
	free(adopted);
}

/* the class, from the object's own up, whose own method list has the selector */
static Class
api_owner(Class c, SEL s)
{
	for (; c != Nil; c = class_getSuperclass(c)) {
		unsigned n = 0;
		Method *m = class_copyMethodList(c, &n);
		BOOL has = NO;

		for (unsigned i = 0; i < n && !has; i++) {
			has = method_getName(m[i]) == s;
		}
		free(m);
		if (has) {
			return c;
		}
	}
	return Nil;
}

/* names, in notes of at most 900 characters each */
static void
api_list(MetalTest *t, const char *protocol, NSString *what, NSArray<NSString *> *names)
{
	NSMutableString *line = [NSMutableString string];
	unsigned part = 1;

	for (NSString *name in names) {
		if (line.length > 0 && line.length + name.length + 1 > 900) {
			[t note:@"%s %@ (%u): %@", protocol, what, part++, line];
			[line setString:@""];
		}
		[line appendFormat:@"%@%@", line.length > 0 ? @" " : @"", name];
	}
	if (line.length > 0) {
		[t note:@"%s %@%@: %@", protocol, what, part > 1 ? [NSString stringWithFormat:@" (%u)", part] : @"", line];
	}
}

/*
 * One object against its protocol: each method it does not respond to (an application that sends one stops with
 * "unrecognized selector"), and each it answers from Metal's own classes rather than the driver's (the driver's
 * classes are named Alioth...): Metal's base classes answer some with nothing at all (nil, 0) -- the list to read
 * when a real application misbehaves. counts: protocols, methods, missing, Metal's.
 */
static void
api_census(MetalTest *t, id object, Protocol *p, unsigned counts[4])
{
	const char *protocol = p != nil ? protocol_getName(p) : "?";
	NSMutableSet<NSString *> *methods = [NSMutableSet set], *seen = [NSMutableSet set];
	NSMutableArray<NSString *> *missing = [NSMutableArray array], *base = [NSMutableArray array];
	unsigned own = 0;

	if (p == nil || object == nil) {
		[t note:@"%s: %s", protocol, p == nil ? "no such protocol in this Metal" : "the device gave no object to ask"];
		return;
	}
	api_methods(p, methods, seen);
	for (NSString *name in [[methods allObjects] sortedArrayUsingSelector:@selector(compare:)]) {
		SEL s = NSSelectorFromString(name);
		Class owner;

		if (![object respondsToSelector:s]) {
			[missing addObject:name];
		} else if ((owner = api_owner(object_getClass(object), s)) != Nil && strncmp(class_getName(owner), "Alioth", 6) == 0) {
			own++;
		} else {
			[base addObject:name];
		}
	}
	[t note:@"%s, %s: %lu methods: %u the driver's, %lu Metal's own classes', %lu missing", protocol,
	    class_getName(object_getClass(object)), (unsigned long)methods.count, own, (unsigned long)base.count,
	    (unsigned long)missing.count];
	api_list(t, protocol, @"missing", missing);
	api_list(t, protocol, @"from Metal's own classes", base);
	counts[0]++;
	counts[1] += (unsigned)methods.count;
	counts[2] += (unsigned)missing.count;
	counts[3] += (unsigned)base.count;
}

static NSString *const kApiKernel = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_api(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }\n";

/*
 * A command buffer with no handler and nobody waiting, its -status polled as an engine's frame pacing does: it must
 * come to Completed (the driver saw such a buffer finished only with metal_stats=1 until 11-09), its work right, and
 * its kernel and GPU times in order (Metal's base class answered 0 for them).
 */
static void
test_metal_status(MetalTest *t)
{
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLFunction> kernel;
	id<MTLComputePipelineState> pipe;
	id<MTLBuffer> out;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;
	CFAbsoluteTime began;
	CFTimeInterval ks, ke, gs, ge;
	const uint32_t *o;
	unsigned wrong = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	lib = [g_device newLibraryWithSource:kApiKernel options:nil error:&error];
	kernel = [lib newFunctionWithName:@"k_api"];
	pipe = kernel != nil ? [g_device newComputePipelineStateWithFunction:kernel error:&error] : nil;
	if (pipe == nil) {
		[t fail:@"the kernel did not build: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	out = [g_device newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
	buffer = [[g_device newCommandQueue] commandBuffer];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:pipe];
	[e setBuffer:out offset:0 atIndex:0];
	[e dispatchThreadgroups:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[e endEncoding];
	[buffer commit];
	began = CFAbsoluteTimeGetCurrent();
	while (buffer.status != MTLCommandBufferStatusCompleted && buffer.status != MTLCommandBufferStatusError &&
	    CFAbsoluteTimeGetCurrent() - began < 3.0) {
		usleep(500);
	}
	if (buffer.status != MTLCommandBufferStatusCompleted) {
		[t fail:@"status %ld after %.1f s of polling (no handler, no wait): never Completed", (long)buffer.status,
		    CFAbsoluteTimeGetCurrent() - began];
		return;
	}
	o = out.contents;
	for (uint32_t i = 0; i < 4096; i++) {
		wrong += o[i] != i;
	}
	ks = buffer.kernelStartTime;
	ke = buffer.kernelEndTime;
	gs = buffer.GPUStartTime;
	ge = buffer.GPUEndTime;
	if (wrong != 0) {
		[t fail:@"Completed, but %u of 4096 values wrong", wrong];
	} else if (ks <= 0 || ke < ks || gs < ke || ge < gs) {
		[t fail:@"Completed, but the times are not in order: kernel %.6f..%.6f, GPU %.6f..%.6f", ks, ke, gs, ge];
	} else {
		[t pass:@"Completed by polling after %.2f ms, 4096 values right; kernel %.3f ms, GPU %.3f ms from %.3f ms after "
		    "the commit", (CFAbsoluteTimeGetCurrent() - began) * 1000.0, (ke - ks) * 1000.0, (ge - gs) * 1000.0,
		    (gs - ks) * 1000.0];
	}
}

/* Every kind of object an engine makes in its first frame, asked what of its protocol it answers (no pixels: notes) */
static void
test_metal_api(MetalTest *t)
{
	unsigned counts[4] = { 0 };
	NSError *error = nil;
	id<MTLCommandQueue> queue;
	id<MTLCommandBuffer> buffer;
	id<MTLLibrary> lib, klib;
	id<MTLFunction> kernel;
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16
	    height:16 mipmapped:NO];
	id<MTLTexture> target;
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	/* (what an engine reads first: the families answered -- ASTC is Apple2's, for one -- and the profile behind them) */
	{
		static const struct { MTLGPUFamily family; const char *name; } families[] = {
			{ MTLGPUFamilyApple1, "Apple1" }, { MTLGPUFamilyApple2, "Apple2" }, { MTLGPUFamilyApple3, "Apple3" },
			{ MTLGPUFamilyApple4, "Apple4" }, { MTLGPUFamilyApple5, "Apple5" }, { MTLGPUFamilyApple6, "Apple6" },
			{ MTLGPUFamilyApple7, "Apple7" }, { MTLGPUFamilyApple8, "Apple8" }, { MTLGPUFamilyCommon1, "Common1" },
			{ MTLGPUFamilyCommon2, "Common2" }, { MTLGPUFamilyCommon3, "Common3" }, { MTLGPUFamilyMac2, "Mac2" },
			{ MTLGPUFamilyMetal3, "Metal3" },
		};
		NSMutableArray<NSString *> *yes = [NSMutableArray array];
		SEL profile = NSSelectorFromString(@"featureProfile");

		for (unsigned i = 0; i < sizeof(families) / sizeof(families[0]) &&
		    [g_device respondsToSelector:@selector(supportsFamily:)]; i++) {
			if ([g_device supportsFamily:families[i].family]) {
				[yes addObject:@(families[i].name)];
			}
		}
		/* (each asked only when answered: a missing one would stop the test, which the census below reports) */
		[t note:@"families answered: %@ (feature profile %@); argument buffers tier %@, read-write textures tier %@, "
		    "raster order groups %@", yes.count ? [yes componentsJoinedByString:@" "] : @"none",
		    [g_device respondsToSelector:profile] ? [NSString stringWithFormat:@"%lu",
		    ((NSUInteger (*)(id, SEL))objc_msgSend)(g_device, profile)] : @"not said",
		    [g_device respondsToSelector:@selector(argumentBuffersSupport)] ? [NSString stringWithFormat:@"%lu",
		    (unsigned long)g_device.argumentBuffersSupport] : @"not said",
		    [g_device respondsToSelector:@selector(readWriteTextureSupport)] ? [NSString stringWithFormat:@"%lu",
		    (unsigned long)g_device.readWriteTextureSupport] : @"not said",
		    [g_device respondsToSelector:@selector(areRasterOrderGroupsSupported)] ?
		    (g_device.rasterOrderGroupsSupported ? @"yes" : @"no") : @"not said"];
	}
	/* (the older question, by feature set: Flutter's engine draws only where iOS_GPUFamily2_v3 is answered, and stops the
	 * application otherwise; older Unity players ask these too) */
	{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
		static const struct { MTLFeatureSet set; const char *name; } sets[] = {
			{ MTLFeatureSet_iOS_GPUFamily1_v1, "1_v1" }, { MTLFeatureSet_iOS_GPUFamily1_v2, "1_v2" },
			{ MTLFeatureSet_iOS_GPUFamily1_v3, "1_v3" }, { MTLFeatureSet_iOS_GPUFamily1_v4, "1_v4" },
			{ MTLFeatureSet_iOS_GPUFamily1_v5, "1_v5" }, { MTLFeatureSet_iOS_GPUFamily2_v1, "2_v1" },
			{ MTLFeatureSet_iOS_GPUFamily2_v2, "2_v2" }, { MTLFeatureSet_iOS_GPUFamily2_v3, "2_v3" },
			{ MTLFeatureSet_iOS_GPUFamily2_v4, "2_v4" }, { MTLFeatureSet_iOS_GPUFamily2_v5, "2_v5" },
			{ MTLFeatureSet_iOS_GPUFamily3_v1, "3_v1" }, { MTLFeatureSet_iOS_GPUFamily3_v4, "3_v4" },
			{ MTLFeatureSet_iOS_GPUFamily4_v1, "4_v1" }, { MTLFeatureSet_iOS_GPUFamily5_v1, "5_v1" },
		};
		NSMutableArray<NSString *> *yes = [NSMutableArray array];

		for (unsigned i = 0; i < sizeof(sets) / sizeof(sets[0]); i++) {
			if ([g_device supportsFeatureSet:sets[i].set]) {
				[yes addObject:@(sets[i].name)];
			}
		}
#pragma clang diagnostic pop
		/* (and the screen's gamut, which with Apple2 decides an engine's drawable format: Flutter's is BGRA10_XR, an
		 * extended-range format, wherever the screen is not sRGB) */
		UIDisplayGamut gamut = UIScreen.mainScreen.traitCollection.displayGamut;

		[t note:@"feature sets answered: %@; the screen's gamut: %s", yes.count ? [@"iOS_GPUFamily"
		    stringByAppendingString:[yes componentsJoinedByString:@" "]] : @"none", gamut == UIDisplayGamutSRGB ? "sRGB" :
		    gamut == UIDisplayGamutP3 ? "P3" : "unspecified"];
	}
	api_census(t, g_device, @protocol(MTLDevice), counts);
	queue = [g_device newCommandQueue];
	api_census(t, queue, @protocol(MTLCommandQueue), counts);
	buffer = [queue commandBuffer];
	api_census(t, buffer, @protocol(MTLCommandBuffer), counts);
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	target = [g_device newTextureWithDescriptor:td];
	api_census(t, target, @protocol(MTLTexture), counts);
	api_census(t, [g_device newBufferWithLength:256 options:MTLResourceStorageModeShared], @protocol(MTLBuffer), counts);
	api_census(t, [g_device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]], @protocol(MTLSamplerState), counts);
	api_census(t, [g_device newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]], @protocol(MTLDepthStencilState), counts);
	hd.size = 1 << 20;
	api_census(t, [g_device newHeapWithDescriptor:hd], @protocol(MTLHeap), counts);
	api_census(t, [g_device newFence], @protocol(MTLFence), counts);
	api_census(t, [g_device newEvent], @protocol(MTLEvent), counts);
	api_census(t, [g_device newSharedEvent], @protocol(MTLSharedEvent), counts);
	lib = [g_device newLibraryWithSource:kFeaturesSource options:nil error:&error];
	api_census(t, lib, @protocol(MTLLibrary), counts);
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	p.vertexFunction = [lib newFunctionWithName:@"v_left"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_red"];
	api_census(t, p.vertexFunction, @protocol(MTLFunction), counts);
	api_census(t, p.vertexFunction != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil,
	    @protocol(MTLRenderPipelineState), counts);
	klib = [g_device newLibraryWithSource:kApiKernel options:nil error:&error];
	kernel = [klib newFunctionWithName:@"k_api"];
	api_census(t, kernel != nil ? [g_device newComputePipelineStateWithFunction:kernel error:&error] : nil,
	    @protocol(MTLComputePipelineState), counts);
	d.colorAttachments[0].texture = target;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	{
		id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:d];

		api_census(t, e, @protocol(MTLRenderCommandEncoder), counts);
		[e endEncoding];
	}
	{
		id<MTLComputeCommandEncoder> e = [buffer computeCommandEncoder];

		api_census(t, e, @protocol(MTLComputeCommandEncoder), counts);
		[e endEncoding];
	}
	{
		id<MTLBlitCommandEncoder> e = [buffer blitCommandEncoder];

		api_census(t, e, @protocol(MTLBlitCommandEncoder), counts);
		[e endEncoding];
	}
	{
		id<MTLParallelRenderCommandEncoder> e = [buffer parallelRenderCommandEncoderWithDescriptor:d];
		id<MTLRenderCommandEncoder> sub = [e renderCommandEncoder];

		api_census(t, e, @protocol(MTLParallelRenderCommandEncoder), counts);
		[sub endEncoding];
		[e endEncoding];
	}
	/*
	 * What the constructors Metal's own classes answer give (nil is what an engine would trip over), one note each as
	 * it comes, so that a crash in one of them leaves the ones before it written down; then the driver's own ICB.
	 */
	{
		NSError *e2 = nil;
		MTLArgumentDescriptor *a = [MTLArgumentDescriptor argumentDescriptor];
		MTLIndirectCommandBufferDescriptor *icb = [MTLIndirectCommandBufferDescriptor new];
		id x;

		x = [buffer computeCommandEncoderWithDescriptor:[MTLComputePassDescriptor computePassDescriptor]];
		[t note:@"probe -computeCommandEncoderWithDescriptor: %s", x != nil ? object_getClassName(x) : "nil"];
		[x endEncoding];
		x = [queue commandBufferWithDescriptor:[MTLCommandBufferDescriptor new]];
		[t note:@"probe -commandBufferWithDescriptor: %s", x != nil ? object_getClassName(x) : "nil"];
		x = [g_device newCommandQueueWithMaxCommandBufferCount:16];
		[t note:@"probe -newCommandQueueWithMaxCommandBufferCount: %s", x != nil ? object_getClassName(x) : "nil"];
		[t note:@"probe -supportsTextureSampleCount: 2 %d, 4 %d, 8 %d; -minimumLinearTextureAlignmentForPixelFormat: "
		    "RGBA8 %lu", [g_device supportsTextureSampleCount:2], [g_device supportsTextureSampleCount:4],
		    [g_device supportsTextureSampleCount:8],
		    (unsigned long)[g_device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm]];
		a.dataType = MTLDataTypePointer;
		a.index = 0;
		a.access = MTLArgumentAccessReadOnly;
		x = [g_device newArgumentEncoderWithArguments:@[a]];
		[t note:@"probe -newArgumentEncoderWithArguments: %s", x != nil ? object_getClassName(x) : "nil"];
		api_census(t, x, @protocol(MTLArgumentEncoder), counts);
		icb.commandTypes = MTLIndirectCommandTypeDraw;
		icb.maxVertexBufferBindCount = 1;
		icb.maxFragmentBufferBindCount = 1;
		x = [g_device newIndirectCommandBufferWithDescriptor:icb maxCommandCount:4 options:0];
		[t note:@"probe -newIndirectCommandBufferWithDescriptor: %s", x != nil ? object_getClassName(x) : "nil"];
		api_census(t, x, @protocol(MTLIndirectCommandBuffer), counts);
		x = [g_device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:&e2];
		[t note:@"probe -newBinaryArchiveWithDescriptor:error: %s%@", x != nil ? object_getClassName(x) : "nil",
		    e2 != nil ? [NSString stringWithFormat:@" (%@)", e2.localizedDescription] : @""];
	}
	if (!finish(buffer, &problem)) {
		[t fail:@"the command buffer of the encoders asked did not complete: %@", problem];
		return;
	}
	[t note:@"probe GPUStartTime %.6f GPUEndTime %.6f (seconds, Metal's own class's)", buffer.GPUStartTime,
	    buffer.GPUEndTime];
	[t pass:@"%u of Metal's protocols asked: %u methods, %u missing (an application that sends one stops there), "
	    "%u answered by Metal's own classes (the notes name them)", counts[0], counts[1], counts[2], counts[3]];
}

#pragma mark the driver's fixes of 11-16

/*
 * The port's driver, 11-16 (hakios-alioth): each colour attachment's own clear, a binding's own lod range (which used to
 * drop every later dispatch of its encoder), MTLDepthClipModeClamp, a refused draw left out instead of failing its
 * command buffer, a DontCare depth store, and -setBytes: from an upload area. Shaders compiled here, from source.
 */
static NSString *const kDriverSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 v_none(uint i [[vertex_id]]) { return float4(-2.0, -2.0, 0.0, 1.0); }\n"
"struct F3 { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; float4 c2 [[color(2)]]; };\n"
"fragment F3 f_three() { F3 o; o.c0 = float4(1.0); o.c1 = float4(1.0); o.c2 = float4(1.0); return o; }\n"
"vertex float4 v_full_z(uint i [[vertex_id]], constant float &z [[buffer(0)]]) {\n"
"    float2 c[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
"    return float4(c[i], z, 1.0);\n"
"}\n"
"fragment half4 f_white() { return half4(1.0); }\n"
"fragment half4 f_colour(constant float4 &c [[buffer(0)]]) { return half4(c); }\n"
"fragment half4 f_device(device const float4 *b [[buffer(0)]]) { return half4(b[0]); }\n"
"struct VP { float4 p [[position]]; float size [[point_size]]; };\n"
"vertex VP v_point(constant float2 &at [[buffer(0)]]) { VP o; o.p = float4(at, 0.0, 1.0); o.size = 1.0; return o; }\n"
"kernel void k_level(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float4 *out [[buffer(0)]],\n"
"    uint i [[thread_position_in_grid]]) {\n"
"    if (i == 0) out[0] = t.sample(s, float2(0.5), level(3.0));\n"
"}\n";

static id<MTLLibrary>
driver_library(MetalTest *t)
{
	static id<MTLLibrary> lib;
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return nil;
	}
	if (lib == nil && (lib = [g_device newLibraryWithSource:kDriverSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
	}
	return lib;
}

static id<MTLTexture>
driver_target(MTLPixelFormat format, unsigned w, unsigned h)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h
	    mipmapped:NO];

	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	d.storageMode = format == MTLPixelFormatDepth32Float ? MTLStorageModePrivate : MTLStorageModeShared;
	return [g_device newTextureWithDescriptor:d];
}

/* every pixel of a 16x16 BGRA8 texture against one B G R A; the first wrong one's text, or nil */
static NSString *
driver_all(id<MTLTexture> tex, unsigned b, unsigned g, unsigned r, unsigned a)
{
	unsigned char px[16 * 16 * 4];

	[tex getBytes:px bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	for (unsigned i = 0; i < 16 * 16; i++) {
		if (!px_near(px + i * 4, b, g, r, a, 1)) {
			return [NSString stringWithFormat:@"pixel (%u,%u) %u %u %u %u, not %u %u %u %u", i % 16, i / 16, px[i * 4],
			    px[i * 4 + 1], px[i * 4 + 2], px[i * 4 + 3], b, g, r, a];
		}
	}
	return nil;
}

/*
 * metal.mrt.clear: three colour attachments, each with its own clear colour -- in a pass that only clears, and in a
 * pass whose one draw rasterizes nothing (its clears go with the draw) where attachment 1 LOADS what it held. The
 * driver read attachment 0's colour alone and cleared every attachment with it.
 */
static void
test_metal_mrt_clear(MetalTest *t)
{
	id<MTLLibrary> lib = driver_library(t);
	static const double colours[3][4] = { { 1, 0, 0, 1 }, { 0, 1, 0, 1 }, { 0, 0, 1, 1 } };   /* R G B A */
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	NSError *error = nil;

	if (lib == nil) {
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];

	p.vertexFunction = [lib newFunctionWithName:@"v_none"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_three"];
	for (unsigned i = 0; i < 3; i++) {
		p.colorAttachments[i].pixelFormat = MTLPixelFormatBGRA8Unorm;
	}
	id<MTLRenderPipelineState> pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error];

	if (pipe == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	for (unsigned form = 0; form < 2; form++) {
		id<MTLTexture> tex[3];
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		const char *name = form == 0 ? "clear-only pass" : "pass with a draw, attachment 1 loading";

		for (unsigned i = 0; i < 3; i++) {
			tex[i] = driver_target(MTLPixelFormatBGRA8Unorm, 16, 16);
			d.colorAttachments[i].texture = tex[i];
			d.colorAttachments[i].loadAction = MTLLoadActionClear;
			d.colorAttachments[i].clearColor = MTLClearColorMake(colours[i][0], colours[i][1], colours[i][2],
			    colours[i][3]);
			d.colorAttachments[i].storeAction = MTLStoreActionStore;
		}
		if (form == 1) {
			unsigned char grey[16 * 16 * 4];

			memset(grey, 0x80, sizeof(grey));
			[tex[1] replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:grey bytesPerRow:16 * 4];
			d.colorAttachments[1].loadAction = MTLLoadActionLoad;
		}
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:d];

		if (form == 1) {
			[e setRenderPipelineState:pipe];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", name, problem]];
			continue;
		}
		for (unsigned i = 0; i < 3; i++) {
			NSString *wrong = form == 1 && i == 1 ? driver_all(tex[i], 0x80, 0x80, 0x80, 0x80) :
			    driver_all(tex[i], (unsigned)(colours[i][2] * 255), (unsigned)(colours[i][1] * 255),
			    (unsigned)(colours[i][0] * 255), 255);

			if (wrong != nil) {
				[bad addObject:[NSString stringWithFormat:@"%s, attachment %u: %@", name, i, wrong]];
			}
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"each of three attachments got its own clear colour, in a clear-only pass and in a pass with a draw "
	    "(the loading attachment kept what it held)"];
}

/*
 * metal.lod.clamp: a sampler bound with a lod range of its own (-setSamplerState:lodMinClamp:lodMaxClamp:atIndex:) --
 * the driver said it and then dropped every later dispatch of the encoder. A 4-level texture, each level a colour;
 * the kernel samples level 3; with the binding's range 0..1 the answer is level 1's colour.
 */
static void
test_metal_lod_clamp(MetalTest *t)
{
	id<MTLLibrary> lib = driver_library(t);
	NSError *error = nil;
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	id<MTLComputePipelineState> k = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_level"]
	    error:&error];

	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8
	    height:8 mipmapped:YES];
	td.usage = MTLTextureUsageShaderRead;
	id<MTLTexture> tex = [g_device newTextureWithDescriptor:td];
	static const unsigned char level_rgba[4][4] = { { 255, 0, 0, 255 }, { 0, 255, 0, 255 }, { 0, 0, 255, 255 },
	    { 255, 255, 255, 255 } };

	for (unsigned l = 0; l < 4 && l < tex.mipmapLevelCount; l++) {
		unsigned side = 8 >> l;
		unsigned char px[8 * 8 * 4];

		for (unsigned i = 0; i < side * side; i++) {
			memcpy(px + i * 4, level_rgba[l], 4);
		}
		[tex replaceRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:l withBytes:px bytesPerRow:side * 4];
	}
	MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
	sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
	sd.mipFilter = MTLSamplerMipFilterNearest;
	id<MTLSamplerState> s = [g_device newSamplerStateWithDescriptor:sd];
	id<MTLBuffer> out = [g_device newBufferWithLength:4 * sizeof(float) * 2 options:MTLResourceStorageModeShared];
	float results[2][4];

	for (unsigned clamp = 0; clamp < 2; clamp++) {
		id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
		id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

		memset([out contents], 0, out.length);
		[e setComputePipelineState:k];
		[e setTexture:tex atIndex:0];
		if (clamp) {
			[e setSamplerState:s lodMinClamp:0.0f lodMaxClamp:1.0f atIndex:0];
		} else {
			[e setSamplerState:s atIndex:0];
		}
		[e setBuffer:out offset:0 atIndex:0];
		[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[t fail:@"%s: %@", clamp ? "with the binding's range" : "plain", problem];
			return;
		}
		memcpy(results[clamp], [out contents], sizeof(results[clamp]));
	}
	[t note:@"level 3 sampled: plain %.2f %.2f %.2f %.2f; with the binding's lod range 0..1 %.2f %.2f %.2f %.2f",
	    results[0][0], results[0][1], results[0][2], results[0][3], results[1][0], results[1][1], results[1][2],
	    results[1][3]];
	if (results[1][3] < 0.5f) {
		[t fail:@"the dispatch after -setSamplerState:lodMinClamp:lodMaxClamp: wrote nothing (dropped)"];
	} else if (!(results[1][0] < 0.1f && results[1][1] > 0.9f && results[1][2] < 0.1f)) {
		[t fail:@"the binding's lod range was not applied: level 3 gave %.2f %.2f %.2f, not level 1's green",
		    results[1][0], results[1][1], results[1][2]];
	} else if (!(results[0][0] > 0.9f && results[0][1] > 0.9f && results[0][2] > 0.9f)) {
		[t fail:@"plain sampling of level 3 gave %.2f %.2f %.2f, not its white", results[0][0], results[0][1],
		    results[0][2]];
	} else {
		[t pass:@"the dispatch ran, and the binding's lod range 0..1 turned level 3 into level 1 (plain: level 3)"];
	}
}

/*
 * metal.depth.clamp: a triangle at z 1.5 -- beyond the far plane -- drawn white over black with the depth test off:
 * clipped away with MTLDepthClipModeClip, kept (its depth clamped to 1) with MTLDepthClipModeClamp.
 */
static void
test_metal_depth_clamp(MetalTest *t)
{
	id<MTLLibrary> lib = driver_library(t);
	NSError *error = nil;
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	p.vertexFunction = [lib newFunctionWithName:@"v_full_z"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_white"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	id<MTLRenderPipelineState> pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.depthWriteEnabled = YES;
	id<MTLDepthStencilState> ds = [g_device newDepthStencilStateWithDescriptor:dd];
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	NSString *got[2];

	if (pipe == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	for (unsigned clamp = 0; clamp < 2; clamp++) {
		id<MTLTexture> colour = driver_target(MTLPixelFormatBGRA8Unorm, 16, 16);
		id<MTLTexture> depth = driver_target(MTLPixelFormatDepth32Float, 16, 16);
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		const float z = 1.5f;

		d.colorAttachments[0].texture = colour;
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		d.colorAttachments[0].storeAction = MTLStoreActionStore;
		d.depthAttachment.texture = depth;
		d.depthAttachment.loadAction = MTLLoadActionClear;
		d.depthAttachment.clearDepth = 1.0;
		d.depthAttachment.storeAction = MTLStoreActionDontCare;
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:d];

		[e setRenderPipelineState:pipe];
		[e setDepthStencilState:ds];
		[e setDepthClipMode:clamp ? MTLDepthClipModeClamp : MTLDepthClipModeClip];
		[e setVertexBytes:&z length:sizeof(z) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[t fail:@"%s: %@", clamp ? "clamp" : "clip", problem];
			return;
		}
		got[clamp] = driver_all(colour, clamp ? 255 : 0, clamp ? 255 : 0, clamp ? 255 : 0, 255);
	}
	if (got[0] != nil || got[1] != nil) {
		[t fail:@"%@%@%@", got[0] != nil ? [@"clip: " stringByAppendingString:got[0]] : @"",
		    got[0] != nil && got[1] != nil ? @"; " : @"", got[1] != nil ? [@"clamp: " stringByAppendingString:got[1]] : @""];
		return;
	}
	[t pass:@"a triangle beyond the far plane: clipped away with Clip, drawn with Clamp"];
}

/*
 * metal.refused.skip: a draw the driver refuses (a `device` buffer bound at offset 4: this GPU fetches those in
 * multiples of 64) and a good one after it, in one command buffer. Apple's driver runs the rest of a frame whatever is
 * wrong in one draw; this one failed the whole buffer -- now the refused draw is left out (boot-arg metal_strict=1:
 * the old way) and the pass's clear still made.
 */
static void
test_metal_refused_skip(MetalTest *t)
{
	id<MTLLibrary> lib = driver_library(t);
	NSError *error = nil;
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	p.vertexFunction = [lib newFunctionWithName:@"v_full_z"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_device"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	id<MTLRenderPipelineState> refused = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.fragmentFunction = [lib newFunctionWithName:@"f_colour"];
	id<MTLRenderPipelineState> good = [g_device newRenderPipelineStateWithDescriptor:p error:&error];

	if (refused == nil || good == nil) {
		[t fail:@"a pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLTexture> colour = driver_target(MTLPixelFormatBGRA8Unorm, 16, 16);
	id<MTLBuffer> data = [g_device newBufferWithLength:256 options:MTLResourceStorageModeShared];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	const float z = 0.5f, blue[4] = { 0, 0, 1, 1 };

	d.colorAttachments[0].texture = colour;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 1);
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:d];

	[e setVertexBytes:&z length:sizeof(z) atIndex:0];
	[e setRenderPipelineState:refused];
	[e setFragmentBuffer:data offset:4 atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	/* the good draw in a pass of its own that loads: it must see the first pass's clear */
	d.colorAttachments[0].loadAction = MTLLoadActionLoad;
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setVertexBytes:&z length:sizeof(z) atIndex:0];
	[e setRenderPipelineState:good];
	[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
	[e setScissorRect:(MTLScissorRect){ 0, 0, 8, 16 }];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"the buffer failed for the refused draw (metal_strict=1 does that; the driver's default leaves it "
		    "out): %@", problem];
		return;
	}
	unsigned char px[16 * 16 * 4];

	[colour getBytes:px bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
	for (unsigned y = 0; y < 16; y++) {
		for (unsigned x = 0; x < 16; x++) {
			const unsigned char *q = px + (y * 16 + x) * 4;
			BOOL left = x < 8;

			if (left ? !px_near(q, 255, 0, 0, 255, 1) : !px_near(q, 0, 0, 255, 255, 1)) {
				[t fail:@"pixel (%u,%u) %u %u %u %u: the left half should be the good draw's blue, the right the "
				    "first pass's red clear", x, y, q[0], q[1], q[2], q[3]];
				return;
			}
		}
	}
	[t pass:@"the refused draw was left out, its pass still cleared, the good draw after it drawn, the buffer "
	    "completed"];
}

/*
 * metal.dontcare: a pass whose Depth32Float attachment is stored DontCare (the driver now lets the GPU skip writing it
 * out): a near blue and a far red triangle, the far one drawn last with the depth test Less -- the picture must still
 * be blue (the depth test inside the pass is untouched), and a second pass into the colour that loads it keeps it.
 */
static void
test_metal_dontcare(MetalTest *t)
{
	id<MTLLibrary> lib = driver_library(t);
	NSError *error = nil;
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	p.vertexFunction = [lib newFunctionWithName:@"v_full_z"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_colour"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
	id<MTLRenderPipelineState> pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	dd.depthCompareFunction = MTLCompareFunctionLess;
	dd.depthWriteEnabled = YES;
	id<MTLDepthStencilState> ds = [g_device newDepthStencilStateWithDescriptor:dd];

	if (pipe == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLTexture> colour = driver_target(MTLPixelFormatBGRA8Unorm, 16, 16);
	id<MTLTexture> depth = driver_target(MTLPixelFormatDepth32Float, 16, 16);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	const float near = 0.25f, far = 0.75f, blue[4] = { 0, 0, 1, 1 }, red[4] = { 1, 0, 0, 1 };

	d.colorAttachments[0].texture = colour;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	d.depthAttachment.texture = depth;
	d.depthAttachment.loadAction = MTLLoadActionClear;
	d.depthAttachment.clearDepth = 1.0;
	d.depthAttachment.storeAction = MTLStoreActionDontCare;
	id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:d];

	[e setRenderPipelineState:pipe];
	[e setDepthStencilState:ds];
	[e setVertexBytes:&near length:sizeof(near) atIndex:0];
	[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e setVertexBytes:&far length:sizeof(far) atIndex:0];
	[e setFragmentBytes:red length:sizeof(red) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	/* a second pass over the same colour, loading it, with a depth cleared again: nothing drawn behind the clear */
	d.colorAttachments[0].loadAction = MTLLoadActionLoad;
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setRenderPipelineState:pipe];
	[e setDepthStencilState:ds];
	[e setVertexBytes:&far length:sizeof(far) atIndex:0];
	[e setFragmentBytes:blue length:sizeof(blue) atIndex:0];
	[e setScissorRect:(MTLScissorRect){ 0, 0, 1, 1 }];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	NSString *wrong = driver_all(colour, 255, 0, 0, 255);

	if (wrong != nil) {
		[t fail:@"the near blue triangle should cover all: %@", wrong];
		return;
	}
	[t pass:@"a DontCare depth store: the depth test inside the pass held, the colour kept across a second pass"];
}

/*
 * metal.setbytes.many: 2048 draws in one pass, each with -setVertexBytes: (its pixel) and -setFragmentBytes: (its
 * colour), one point each into a 64x32 target -- every pixel its own colour. The driver made a GPU buffer of its own
 * for every such call; now the bytes go into the command buffer's upload area. Right pixels, and the time noted.
 */
static void
test_metal_setbytes_many(MetalTest *t)
{
	enum { W = 64, H = 32 };
	id<MTLLibrary> lib = driver_library(t);
	NSError *error = nil;
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	p.vertexFunction = [lib newFunctionWithName:@"v_point"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_colour"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	id<MTLRenderPipelineState> pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error];

	if (pipe == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W
	    height:H mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	id<MTLTexture> colour = [g_device newTextureWithDescriptor:td];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];

	d.colorAttachments[0].texture = colour;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	CFTimeInterval began = CACurrentMediaTime();
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:d];

	[e setRenderPipelineState:pipe];
	for (unsigned i = 0; i < W * H; i++) {
		unsigned x = i % W, y = i / W;
		/* the pixel's centre in clip space (y up: row 0 is the top) */
		const float at[2] = { ((float)x + 0.5f) / W * 2.0f - 1.0f, 1.0f - ((float)y + 0.5f) / H * 2.0f };
		const float c[4] = { (float)x / 63.0f, (float)y / 31.0f, (float)(i & 7) / 7.0f, 1.0f };

		[e setVertexBytes:at length:sizeof(at) atIndex:0];
		[e setFragmentBytes:c length:sizeof(c) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:1];
	}
	[e endEncoding];
	CFTimeInterval encoded = CACurrentMediaTime();

	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	CFTimeInterval done = CACurrentMediaTime();
	unsigned char px[W * H * 4];
	unsigned wrong = 0;
	NSString *first = nil;

	[colour getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	for (unsigned i = 0; i < W * H; i++) {
		unsigned x = i % W, y = i / W;
		unsigned r = (unsigned)lroundf((float)x / 63.0f * 255.0f), g = (unsigned)lroundf((float)y / 31.0f * 255.0f);
		unsigned bl = (unsigned)lroundf((float)(i & 7) / 7.0f * 255.0f);

		if (!px_near(px + i * 4, bl, g, r, 255, 2)) {
			if (wrong++ == 0) {
				first = [NSString stringWithFormat:@"(%u,%u) %u %u %u %u, not %u %u %u 255", x, y, px[i * 4],
				    px[i * 4 + 1], px[i * 4 + 2], px[i * 4 + 3], bl, g, r];
			}
		}
	}
	[t note:@"2048 draws with -setVertexBytes: and -setFragmentBytes:: encoded in %.1f ms, run and done in %.1f ms",
	    (encoded - began) * 1000.0, (done - encoded) * 1000.0];
	if (wrong != 0) {
		[t fail:@"%u of %u pixels wrong, the first %@", wrong, W * H, first];
		return;
	}
	[t pass:@"2048 points, each with its own bytes, every pixel right (encode %.1f ms, run %.1f ms)",
	    (encoded - began) * 1000.0, (done - encoded) * 1000.0];
}

/*
 * metal.simd: the SIMD-group and quad functions the driver translated only partly until 11-16 (simd_sum, all/any,
 * shuffles): min, max, product, and, or, xor over the group, the prefix sums, quad_sum/max/min, simd_broadcast,
 * simd_shuffle_xor, quad_broadcast, simd_is_first. Checked against the lanes and groups the GPU itself reports
 * (thread_index_in_simdgroup, simdgroup_index_in_threadgroup, threads_per_simdgroup) -- the group here is 64 or
 * 128 lanes, not Apple's 32, and the test holds for any width.
 */
static NSString *const kSimdSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_simd(device uint *out [[buffer(0)]], device float *outf [[buffer(1)]],\n"
"    uint tid [[thread_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]],\n"
"    uint sg [[simdgroup_index_in_threadgroup]], uint width [[threads_per_simdgroup]]) {\n"
"    uint b = tid * 16;\n"
"    out[b + 0] = lane; out[b + 1] = sg; out[b + 2] = width;\n"
"    out[b + 3] = simd_min(tid);\n"
"    out[b + 4] = simd_max(tid);\n"
"    out[b + 5] = simd_product(lane == 0 ? 3u : 1u);\n"
"    out[b + 6] = simd_and(tid | 0xF000u);\n"
"    out[b + 7] = simd_or(1u << (lane % 16));\n"
"    out[b + 8] = simd_xor(lane == 1 ? 5u : 0u);\n"
"    out[b + 9] = simd_prefix_inclusive_sum(1u);\n"
"    out[b + 10] = simd_prefix_exclusive_sum(2u);\n"
"    out[b + 11] = quad_sum(tid);\n"
"    out[b + 12] = quad_max(tid);\n"
"    out[b + 13] = simd_broadcast(tid, (ushort)0);\n"
"    out[b + 14] = simd_shuffle_xor(tid, (ushort)1);\n"
"    out[b + 15] = quad_broadcast(tid, (ushort)2) | (simd_is_first() ? 0x80000000u : 0u);\n"
"    outf[tid * 2] = simd_max(float(tid) * 0.5f);\n"
"    outf[tid * 2 + 1] = quad_min(float(tid));\n"
"}\n";

static void
test_metal_simd(MetalTest *t)
{
	enum { N = 256 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kSimdSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the kernel did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLComputePipelineState> k = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_simd"]
	    error:&error];
	if (k == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:N * 16 * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> outf = [g_device newBufferWithLength:N * 2 * 4 options:MTLResourceStorageModeShared];
	memset(out.contents, 0xee, out.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:out offset:0 atIndex:0];
	[e setBuffer:outf offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *o = out.contents;
	const float *of = outf.contents;
	static const char *names[16] = { "lane", "group", "width", "simd_min", "simd_max", "simd_product", "simd_and",
	    "simd_or", "simd_xor", "prefix_inclusive_sum", "prefix_exclusive_sum", "quad_sum", "quad_max",
	    "simd_broadcast", "simd_shuffle_xor", "quad_broadcast|is_first" };
	unsigned wrong[18] = { 0 }, width = o[2];
	NSMutableString *first = [NSMutableString string];

	for (unsigned ti = 0; ti < N; ti++) {
		const uint32_t *r = o + ti * 16;
		uint32_t lane = r[0], group = r[1];
		uint32_t mn = UINT32_MAX, mx = 0, an = UINT32_MAX, orr = 0, qsum = 0, qmax = 0, lane0 = 0, partner = 0, q2 = 0;
		unsigned members = 0;
		float fmx = 0.0f, qfmn = 1e30f;

		for (unsigned u = 0; u < N; u++) {
			const uint32_t *v = o + u * 16;

			if (v[1] != group) {
				continue;
			}
			members++;
			mn = MIN(mn, u);
			mx = MAX(mx, u);
			an &= u | 0xF000u;
			orr |= 1u << (v[0] % 16);
			fmx = MAX(fmx, (float)u * 0.5f);
			if (v[0] == 0) {
				lane0 = u;
			}
			if (v[0] == (lane ^ 1u)) {
				partner = u;
			}
			if (v[0] / 4 == lane / 4) {
				qsum += u;
				qmax = MAX(qmax, u);
				qfmn = MIN(qfmn, (float)u);
				if (v[0] % 4 == 2) {
					q2 = u;
				}
			}
		}
		uint32_t expect[16] = { lane, group, width, mn, mx, 3, an, orr, 5, lane + 1, 2 * lane, qsum, qmax, lane0, partner,
		    q2 | (lane == 0 ? 0x80000000u : 0u) };

		if (members != width) {
			wrong[2]++;
		}
		for (unsigned f = 3; f < 16; f++) {
			if (r[f] != expect[f]) {
				if (wrong[f]++ == 0 && first.length < 400) {
					[first appendFormat:@"%s: thread %u (lane %u of group %u) %#x, not %#x; ", names[f], ti, lane, group,
					    r[f], expect[f]];
				}
			}
		}
		if (fabsf(of[ti * 2] - fmx) > 0.001f && wrong[16]++ == 0) {
			[first appendFormat:@"simd_max(float): thread %u %g, not %g; ", ti, of[ti * 2], fmx];
		}
		if (fabsf(of[ti * 2 + 1] - qfmn) > 0.001f && wrong[17]++ == 0) {
			[first appendFormat:@"quad_min(float): thread %u %g, not %g; ", ti, of[ti * 2 + 1], qfmn];
		}
	}
	unsigned total = 0;

	for (unsigned f = 0; f < 18; f++) {
		total += wrong[f];
	}
	[t note:@"SIMD-group width %u (threadExecutionWidth %lu)", width, (unsigned long)k.threadExecutionWidth];
	if (total != 0) {
		[t fail:@"%u wrong values: %@", total, first];
		return;
	}
	[t pass:@"14 SIMD-group and quad functions right over %u threads in groups of %u", N, width];
}

/*
 * -dispatchThreads: with a grid that does not divide into its threadgroups -- Metal's non-uniform threadgroups, on
 * every GPU this API runs on: the groups at the far edges are smaller, and threads_per_threadgroup says how big.
 * Apple's documentation shows exactly this for image kernels, and a driver without it runs nothing at all (the K40
 * port until 11-17: "do not divide into groups ... dropped"). Two kernels: a 100x37 grid in 16x16 groups, every
 * element counted (written once, none outside) with the group size its thread saw; and a 1000-thread grid in groups
 * of 64 whose threads pass a value through threadgroup memory across a barrier -- the 40-thread edge group too.
 */
static NSString *const kNonUniformSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_nu2d(device uint *out [[buffer(0)]], constant uint &w [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]], uint2 tpt [[threads_per_threadgroup]]) {\n"
"    uint i = gid.y * w + gid.x;\n"
"    out[i] = out[i] + 1u + (tpt.x << 8) + (tpt.y << 16);\n"
"}\n"
"kernel void k_nu1d(device uint *out [[buffer(0)]], uint gid [[thread_position_in_grid]],\n"
"    uint lid [[thread_position_in_threadgroup]], uint tpt [[threads_per_threadgroup]]) {\n"
"    threadgroup uint shared[64];\n"
"    shared[lid] = gid;\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    out[gid] = shared[(lid + 1u) % tpt] + 1u;\n"
"}\n";

static void
test_metal_nonuniform(MetalTest *t)
{
	enum { W = 100, H = 37, GUARD = 64, N1 = 1000 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kNonUniformSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the kernels did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLComputePipelineState> k2 = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_nu2d"]
	    error:&error];
	id<MTLComputePipelineState> k1 = k2 == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_nu1d"] error:&error];
	if (k2 == nil || k1 == nil) {
		[t fail:@"a pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> out2 = [g_device newBufferWithLength:(W * H + GUARD) * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> out1 = [g_device newBufferWithLength:(N1 + GUARD) * 4 options:MTLResourceStorageModeShared];
	uint32_t w = W;

	memset(out2.contents, 0, out2.length);
	memset(out1.contents, 0, out1.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k2];
	[e setBuffer:out2 offset:0 atIndex:0];
	[e setBytes:&w length:sizeof(w) atIndex:1];
	[e dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
	[e setComputePipelineState:k1];
	[e setBuffer:out1 offset:0 atIndex:0];
	[e dispatchThreads:MTLSizeMake(N1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *o2 = out2.contents, *o1 = out1.contents;
	unsigned unwritten = 0, twice = 0, sized = 0, outside = 0, bad1 = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned y = 0; y < H; y++) {
		for (unsigned x = 0; x < W; x++) {
			uint32_t v = o2[y * W + x];
			uint32_t want = 1u + ((x < 96 ? 16u : 4u) << 8) + ((y < 32 ? 16u : 5u) << 16);

			if ((v & 0xff) == 0) {
				unwritten++;
			} else if ((v & 0xff) != 1) {
				twice++;
			} else if (v != want && sized++ == 0) {
				[first appendFormat:@"(%u,%u) saw groups of %ux%u, not %ux%u; ", x, y, (v >> 8) & 0xff, v >> 16,
				    (want >> 8) & 0xff, want >> 16];
			}
		}
	}
	for (unsigned i = 0; i < GUARD; i++) {
		outside += o2[W * H + i] != 0;
		outside += o1[N1 + i] != 0;
	}
	for (unsigned g = 0; g < N1; g++) {
		unsigned base = g / 64 * 64, tpt = base + 64 <= N1 ? 64 : N1 - base, lid = g - base;
		uint32_t want = base + (lid + 1) % tpt + 1;

		if (o1[g] != want && bad1++ == 0) {
			[first appendFormat:@"1D thread %u read %u through the barrier, not %u; ", g, o1[g], want];
		}
	}
	[t note:@"100x37 in 16x16: %u unwritten, %u written twice, %u with a wrong group size; 1000 in 64s: %u wrong; %u "
	    "words written past the grids", unwritten, twice, sized, bad1, outside];
	if (unwritten || twice || sized || bad1 || outside) {
		[t fail:@"%@%u unwritten, %u twice, %u past the grids", first, unwritten, twice, outside];
		return;
	}
	[t pass:@"non-uniform threadgroups: 100x37 threads in 16x16 groups (edges 4 and 5 wide) each run once with its "
	    "group's size, and 1000 in groups of 64 (an edge of 40) through a threadgroup barrier"];
}

/*
 * The grid's shape as a kernel sees it under -dispatchThreads: with non-uniform threadgroups --
 * threadgroup_position_in_grid, threadgroups_per_grid and threads_per_grid of the WHOLE grid in every threadgroup,
 * the smaller edge ones too -- and the same kernel under -dispatchThreadgroups:. A driver that runs a non-uniform
 * grid as launches of pieces gets these wrong unless every piece is told the grid (the K40 port dropped such a
 * kernel until 11-17 evening). 100x37 threads in 16x16 groups: group (x/16, y/16) of 7x3, 100x37 threads, groups of
 * 16 or 4 by 16 or 5; then 3x2 groups of 8x4.
 */
static NSString *const kNonUniformGridSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_nu_grid(device uint4 *out [[buffer(0)]], constant uint &w [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]], uint2 tg [[threadgroup_position_in_grid]],\n"
"    uint2 tgs [[threadgroups_per_grid]], uint2 tpg [[threads_per_grid]],\n"
"    uint2 tpt [[threads_per_threadgroup]]) {\n"
"    uint i = gid.y * w + gid.x;\n"
"    out[2u * i] = uint4(tg, tgs);\n"
"    out[2u * i + 1u] = uint4(tpg, tpt);\n"
"}\n";

static void
test_metal_nonuniform_grid(MetalTest *t)
{
	enum { W = 100, H = 37, GW = 24, GH = 8, GUARD = 16 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kNonUniformGridSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_nu_grid"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:(W * H * 2 + GUARD) * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> outu = [g_device newBufferWithLength:(GW * GH * 2 + GUARD) * 16 options:MTLResourceStorageModeShared];
	uint32_t w = W, wu = GW;

	memset(out.contents, 0xff, out.length);
	memset(outu.contents, 0xff, outu.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:out offset:0 atIndex:0];
	[e setBytes:&w length:sizeof(w) atIndex:1];
	[e dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
	[e setBuffer:outu offset:0 atIndex:0];
	[e setBytes:&wu length:sizeof(wu) atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(3, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *o = out.contents, *ou = outu.contents;
	unsigned unwritten = 0, wrong = 0, wrongu = 0, outside = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned y = 0; y < H; y++) {
		for (unsigned x = 0; x < W; x++) {
			const uint32_t *v = o + (y * W + x) * 8;
			const uint32_t want[8] = { x / 16, y / 16, 7, 3, W, H, x < 96 ? 16 : 4, y < 32 ? 16 : 5 };

			if (v[0] == 0xffffffffu) {
				unwritten++;
			} else if (memcmp(v, want, sizeof(want)) != 0 && wrong++ == 0) {
				[first appendFormat:@"(%u,%u) saw group (%u,%u) of %ux%u, %ux%u threads, groups of %ux%u -- not "
				    "(%u,%u) of %ux%u, %ux%u, %ux%u; ", x, y, v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7],
				    want[0], want[1], want[2], want[3], want[4], want[5], want[6], want[7]];
			}
		}
	}
	for (unsigned y = 0; y < GH; y++) {
		for (unsigned x = 0; x < GW; x++) {
			const uint32_t *v = ou + (y * GW + x) * 8;
			const uint32_t want[8] = { x / 8, y / 4, 3, 2, GW, GH, 8, 4 };

			if (memcmp(v, want, sizeof(want)) != 0 && wrongu++ == 0) {
				[first appendFormat:@"threadgroups (%u,%u) saw group (%u,%u) of %ux%u, %ux%u threads, groups of "
				    "%ux%u; ", x, y, v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7]];
			}
		}
	}
	for (unsigned i = 0; i < GUARD * 4; i++) {
		outside += o[W * H * 8 + i] != 0xffffffffu;
		outside += ou[GW * GH * 8 + i] != 0xffffffffu;
	}
	[t note:@"100x37 in 16x16: %u unwritten, %u with a wrong grid shape; 3x2 groups of 8x4: %u wrong; %u words "
	    "written past the grids", unwritten, wrong, wrongu, outside];
	if (unwritten || wrong || wrongu || outside) {
		[t fail:@"%@%u unwritten, %u + %u wrong, %u past the grids", first, unwritten, wrong, wrongu, outside];
		return;
	}
	[t pass:@"the grid's shape in every threadgroup of a non-uniform 100x37 grid in 16x16 groups (7x3 groups, the "
	    "edge ones 4 and 5 wide) and of 3x2 groups of 8x4: threadgroup_position_in_grid, threadgroups_per_grid, "
	    "threads_per_grid, threads_per_threadgroup"];
}

/*
 * Functions the iOS 16.5 system image's own Metal libraries use and the K40 port's translator refused until 11-17
 * evening (its run over the image's 117 metallibs): atanh, asinh, acosh, sinpi, cospi, unpack_snorm4x8_to_float,
 * hadd, rhadd, quad_shuffle_down and thread_index_in_quadgroup, each compared with this processor's answer.
 */
static NSString *const kMoreFunctionsSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_more(device float *f [[buffer(0)]], device uint *u [[buffer(1)]],\n"
"    uint gid [[thread_position_in_grid]], uint q [[thread_index_in_quadgroup]]) {\n"
"    float x = (float(gid) - 32.0f) / 40.0f;\n"
"    device float *o = f + gid * 12u;\n"
"    o[0] = atanh(x);\n"
"    o[1] = asinh(x * 10.0f);\n"
"    o[2] = acosh(1.0f + fabs(x) * 10.0f);\n"
"    o[3] = sinpi(x * 5.0f);\n"
"    o[4] = cospi(x * 5.0f);\n"
"    float4 s = unpack_snorm4x8_to_float(gid * 0x2f63f107u);\n"
"    o[5] = s.x; o[6] = s.y; o[7] = s.z; o[8] = s.w;\n"
"    o[9] = quad_shuffle_down(float(gid), 1u);\n"
"    o[10] = float(q);\n"
"    o[11] = 0.0f;\n"
"    u[gid * 2u] = rhadd(gid * 1000u, 0xfffffff0u - gid);\n"
"    u[gid * 2u + 1u] = as_type<uint>(hadd(int(gid) - 40, -7));\n"
"}\n";

static void
test_metal_more_functions(MetalTest *t)
{
	enum { N = 64 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kMoreFunctionsSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_more"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> fb = [g_device newBufferWithLength:N * 12 * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> ub = [g_device newBufferWithLength:N * 2 * 4 options:MTLResourceStorageModeShared];
	memset(fb.contents, 0, fb.length);
	memset(ub.contents, 0, ub.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:fb offset:0 atIndex:0];
	[e setBuffer:ub offset:0 atIndex:1];
	[e dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	static const char *const names[12] = { "atanh", "asinh", "acosh", "sinpi", "cospi", "snorm.x", "snorm.y",
	                                       "snorm.z", "snorm.w", "quad_shuffle_down", "thread_index_in_quadgroup", "" };
	const float *f = fb.contents;
	const uint32_t *u = ub.contents;
	unsigned bad[14] = { 0 }, total = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned g = 0; g < N; g++) {
		float x = ((float)g - 32.0f) / 40.0f;
		uint32_t packed = g * 0x2f63f107u;
		float want[12] = {
			atanhf(x), asinhf(x * 10.0f), acoshf(1.0f + fabsf(x) * 10.0f), sinf((float)M_PI * x * 5.0f),
			cosf((float)M_PI * x * 5.0f), 0, 0, 0, 0, (float)((g & 3) < 3 ? g + 1 : g), (float)(g & 3), 0,
		};
		for (unsigned i = 0; i < 4; i++) {
			int8_t byte = (int8_t)(packed >> (8 * i));
			want[5 + i] = fmaxf((float)byte / 127.0f, -1.0f);
		}
		for (unsigned i = 0; i < 11; i++) {
			float tol = i < 5 ? 2e-3f * fmaxf(1.0f, fabsf(want[i])) : 1e-6f;
			if (!(fabsf(f[g * 12 + i] - want[i]) <= tol) && bad[i]++ == 0) {
				[first appendFormat:@"%s at thread %u: %g, not %g; ", names[i], g, f[g * 12 + i], want[i]];
			}
		}
		uint32_t a = g * 1000u, c = 0xfffffff0u - g;
		uint32_t rh = (uint32_t)(((uint64_t)a + c + 1) >> 1);
		int32_t h = (int32_t)(((int64_t)((int)g - 40) + (-7)) >> 1);
		if (u[g * 2] != rh && bad[11]++ == 0) {
			[first appendFormat:@"rhadd at thread %u: %u, not %u; ", g, u[g * 2], rh];
		}
		if (u[g * 2 + 1] != (uint32_t)h && bad[12]++ == 0) {
			[first appendFormat:@"hadd at thread %u: %d, not %d; ", g, (int32_t)u[g * 2 + 1], h];
		}
	}
	for (unsigned i = 0; i < 13; i++) {
		total += bad[i];
	}
	[t note:@"64 threads: atanh %u, asinh %u, acosh %u, sinpi %u, cospi %u, unpack_snorm4x8 %u, quad_shuffle_down %u, "
	    "thread_index_in_quadgroup %u, rhadd %u, hadd %u wrong", bad[0], bad[1], bad[2], bad[3], bad[4],
	    bad[5] + bad[6] + bad[7] + bad[8], bad[9], bad[10], bad[11], bad[12]];
	if (total) {
		[t fail:@"%@%u wrong values", first, total];
		return;
	}
	[t pass:@"atanh, asinh, acosh, sinpi, cospi (within 0.2%%), unpack_snorm4x8_to_float, quad_shuffle_down, "
	    "thread_index_in_quadgroup, rhadd and hadd right over 64 threads"];
}

/*
 * Pointers walked through memory in a loop -- `p += stride` each iteration, which the compiler leaves as a pointer
 * carried around the loop (an LLVM phi of pointers): a device buffer read, a device buffer written through a
 * pointer it advances, and threadgroup memory read the same way. The K40 port's translator refused that until 11-17
 * evening (81 of the iOS 16.5 image's entry points).
 */
static NSString *const kPointerLoopSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_walk(device const float *in [[buffer(0)]], device float *out [[buffer(1)]],\n"
"    constant uint &n [[buffer(2)]], uint gid [[thread_position_in_grid]],\n"
"    uint lid [[thread_position_in_threadgroup]]) {\n"
"    threadgroup float shared[64 * 4];\n"
"    device const float *p = in + gid * 16u;\n"
"    float s = 0.0f;\n"
"    for (uint i = 0; i < n; i++) { s += *p * float(i + 1u); p += 1; }\n"
"    device float *q = out + gid * 8u;\n"
"    for (uint i = 0; i < n / 2u; i++) { *q = s + float(i); q += 1; }\n"
"    threadgroup float *t = shared + lid * 4u;\n"
"    for (uint i = 0; i < 4u; i++) { *t = float(gid * 4u + i); t += 1; }\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    threadgroup const float *r = shared + ((lid + 1u) % 64u) * 4u;\n"
"    float w = 0.0f;\n"
"    for (uint i = 0; i < 4u; i++) { w += *r; r += 1; }\n"
"    out[64u * 8u + gid] = w;\n"
"}\n";

static void
test_metal_pointer_loop(MetalTest *t)
{
	enum { N = 64, LEN = 16 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kPointerLoopSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_walk"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> in = [g_device newBufferWithLength:N * LEN * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [g_device newBufferWithLength:(N * 8 + N) * 4 options:MTLResourceStorageModeShared];
	float *pin = in.contents;
	for (unsigned i = 0; i < N * LEN; i++) {
		pin[i] = (float)((i * 7) % 13) - 6.0f;
	}
	memset(out.contents, 0, out.length);
	uint32_t n = 14;
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:in offset:0 atIndex:0];
	[e setBuffer:out offset:0 atIndex:1];
	[e setBytes:&n length:sizeof(n) atIndex:2];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const float *o = out.contents;
	unsigned bad_read = 0, bad_write = 0, bad_shared = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned g = 0; g < N; g++) {
		float s = 0.0f;
		for (unsigned i = 0; i < n; i++) {
			s += pin[g * LEN + i] * (float)(i + 1);
		}
		for (unsigned i = 0; i < 8; i++) {
			float want = i < n / 2 ? s + (float)i : 0.0f;
			if (o[g * 8 + i] != want && (i == 0 ? bad_read++ : bad_write++) == 0) {
				[first appendFormat:@"thread %u word %u: %g, not %g; ", g, i, o[g * 8 + i], want];
			}
		}
		unsigned src = (g + 1) % N;
		float w = (float)(src * 4 * 4 + 6);
		if (o[N * 8 + g] != w && bad_shared++ == 0) {
			[first appendFormat:@"thread %u's threadgroup walk: %g, not %g; ", g, o[N * 8 + g], w];
		}
	}
	[t note:@"64 threads: %u wrong sums read through a device pointer, %u wrong words written through one, %u wrong "
	    "threadgroup walks", bad_read, bad_write, bad_shared];
	if (bad_read || bad_write || bad_shared) {
		[t fail:@"%@", first];
		return;
	}
	[t pass:@"pointers advanced in loops: 14 floats read through a device pointer, 7 written through another, 4 "
	    "through threadgroup memory, in each of 64 threads"];
}

/*
 * as_type<> between vectors of different lane widths -- the bitcasts a compiler emits for it: uint to uchar4,
 * uchar4 to uint, ushort4 to uint2 and back, ushort to uchar2. Lane 0 is the lowest bits on every GPU this API runs
 * on (little-endian). The K40 port's translator refused most of these shapes until 11-17 evening (33 of the iOS 16.5
 * image's entry points).
 */
static NSString *const kRepackSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_repack(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]],\n"
"    uint gid [[thread_position_in_grid]]) {\n"
"    uint a = in[gid * 2u], b = in[gid * 2u + 1u];\n"
"    uchar4 c = as_type<uchar4>(a);\n"
"    uint o = gid * 8u;\n"
"    out[o + 0u] = uint(c.x) | (uint(c.y) << 8) | (uint(c.z) << 16) | (uint(c.w) << 24);\n"
"    out[o + 1u] = uint(c.y) + uint(c.w) * 3u;\n"
"    out[o + 2u] = as_type<uint>(uchar4(c.w, c.z, c.y, c.x));\n"
"    ushort4 s = as_type<ushort4>(uint2(a, b));\n"
"    out[o + 3u] = uint(s.x) + uint(s.y) * 5u + uint(s.z) * 7u + uint(s.w) * 11u;\n"
"    uint2 r = as_type<uint2>(ushort4(s.w, s.z, s.y, s.x));\n"
"    out[o + 4u] = r.x;\n"
"    out[o + 5u] = r.y;\n"
"    uchar2 h = as_type<uchar2>(ushort(a >> 7));\n"
"    out[o + 6u] = uint(h.x) * 1000u + uint(h.y);\n"
"    out[o + 7u] = uint(as_type<ushort>(uchar2(h.y, h.x)));\n"
"}\n";

static void
test_metal_repack(MetalTest *t)
{
	enum { N = 64 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kRepackSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_repack"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> in = [g_device newBufferWithLength:N * 2 * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [g_device newBufferWithLength:N * 8 * 4 options:MTLResourceStorageModeShared];
	uint32_t *pin = in.contents;
	for (unsigned i = 0; i < N * 2; i++) {
		pin[i] = 0x9e3779b9u * (i + 1) ^ (i << 13);
	}
	memset(out.contents, 0, out.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:in offset:0 atIndex:0];
	[e setBuffer:out offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *o = out.contents;
	unsigned bad = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned g = 0; g < N; g++) {
		uint32_t a = pin[g * 2], bb = pin[g * 2 + 1];
		uint8_t c[4] = { (uint8_t)a, (uint8_t)(a >> 8), (uint8_t)(a >> 16), (uint8_t)(a >> 24) };
		uint16_t s[4] = { (uint16_t)a, (uint16_t)(a >> 16), (uint16_t)bb, (uint16_t)(bb >> 16) };
		uint16_t hv = (uint16_t)(a >> 7);
		uint8_t h[2] = { (uint8_t)hv, (uint8_t)(hv >> 8) };
		uint32_t want[8] = {
			a, (uint32_t)c[1] + (uint32_t)c[3] * 3u,
			(uint32_t)c[3] | (uint32_t)c[2] << 8 | (uint32_t)c[1] << 16 | (uint32_t)c[0] << 24,
			(uint32_t)s[0] + s[1] * 5u + s[2] * 7u + s[3] * 11u,
			(uint32_t)s[3] | (uint32_t)s[2] << 16, (uint32_t)s[1] | (uint32_t)s[0] << 16,
			(uint32_t)h[0] * 1000u + h[1], (uint32_t)h[1] | (uint32_t)h[0] << 8,
		};
		for (unsigned i = 0; i < 8; i++) {
			if (o[g * 8 + i] != want[i] && bad++ == 0) {
				[first appendFormat:@"thread %u word %u: 0x%08x, not 0x%08x; ", g, i, o[g * 8 + i], want[i]];
			}
		}
	}
	[t note:@"64 threads x 8 words: %u wrong", bad];
	if (bad) {
		[t fail:@"%@%u wrong words", first, bad];
		return;
	}
	[t pass:@"as_type between uint and uchar4, uint2 and ushort4, ushort and uchar2, both ways, lane 0 the low bits, "
	    "over 64 threads"];
}

/*
 * A kernel writing every face of a cube texture (texturecube<float, access::write>::write(color, uint2, face)) --
 * what an environment map's prefiltering does (SceneKit's and VFX's kernels in iOS 16.5) -- read back face by face
 * with -getBytes:...slice:. The K40 port's translator refused the write until 11-17 evening.
 */
static NSString *const kCubeWriteSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_cube(texturecube<float, access::write> cube [[texture(0)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    cube.write(float4(float(gid.x) / 255.0f, float(gid.y) / 255.0f, float(gid.z * 40u) / 255.0f, 1.0f),\n"
"               gid.xy, gid.z);\n"
"}\n";

static void
test_metal_cube_write(MetalTest *t)
{
	enum { S = 8 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kCubeWriteSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_cube"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	                                                                                 size:S mipmapped:NO];
	d.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModeShared;
	id<MTLTexture> cube = [g_device newTextureWithDescriptor:d];
	if (cube == nil) {
		[t fail:@"no %ux%u cube texture", S, S];
		return;
	}
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setTexture:cube atIndex:0];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 6) threadsPerThreadgroup:MTLSizeMake(S, S, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	unsigned bad = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned face = 0; face < 6; face++) {
		uint8_t px[S * S * 4];
		memset(px, 0, sizeof(px));
		[cube getBytes:px bytesPerRow:S * 4 bytesPerImage:S * S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S)
		   mipmapLevel:0 slice:face];
		for (unsigned y = 0; y < S; y++) {
			for (unsigned x = 0; x < S; x++) {
				const uint8_t *p = px + (y * S + x) * 4;
				if ((p[0] != x || p[1] != y || p[2] != face * 40 || p[3] != 255) && bad++ == 0) {
					[first appendFormat:@"face %u (%u,%u): %u,%u,%u,%u, not %u,%u,%u,255; ", face, x, y, p[0], p[1],
					    p[2], p[3], x, y, face * 40];
				}
			}
		}
	}
	[t note:@"6 faces of 8x8: %u texels wrong", bad];
	if (bad) {
		[t fail:@"%@%u wrong texels", first, bad];
		return;
	}
	[t pass:@"a kernel wrote all six faces of an 8x8 cube texture (texturecube::write with a face), read back face "
	    "by face"];
}

/*
 * Two threadgroup buffers sized at dispatch (-setThreadgroupMemoryLength:atIndex: 0 and 1) beside a static threadgroup
 * array of the kernel's own: every thread writes its slot in all three, a barrier, then each reads its neighbour's --
 * so any two of them laid over each other show. MPSMatrix, RealityKit, VFX's sort and iWork's particles declare more
 * than one; the K40 port took one buffer, at offset 0, and nothing else beside it, until 11-18.
 */
static NSString *const kTgMultiSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_tg_multi(threadgroup uint *a [[threadgroup(0)]], threadgroup uint *b [[threadgroup(1)]],\n"
"    device uint *out [[buffer(0)]], uint lid [[thread_position_in_threadgroup]],\n"
"    uint tg [[threadgroup_position_in_grid]]) {\n"
"    threadgroup uint s[64];\n"
"    a[lid] = lid + 1000u + tg;\n"
"    b[lid] = lid + 2000u + tg;\n"
"    b[64u + lid] = lid + 4000u + tg;\n"
"    s[lid] = lid + 3000u + tg;\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    uint n = (lid + 1u) % 64u, o = (tg * 64u + lid) * 4u;\n"
"    out[o + 0u] = a[n];\n"
"    out[o + 1u] = b[n];\n"
"    out[o + 2u] = s[n];\n"
"    out[o + 3u] = b[64u + n];\n"
"}\n";

static void
test_metal_threadgroup_multi(MetalTest *t)
{
	enum { N = 64, G = 2 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kTgMultiSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_tg_multi"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:G * N * 4 * 4 options:MTLResourceStorageModeShared];
	memset(out.contents, 0xff, out.length);
	id<MTLCommandBuffer> cb = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:out offset:0 atIndex:0];
	[e setThreadgroupMemoryLength:N * 4 atIndex:0];
	[e setThreadgroupMemoryLength:2 * N * 4 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(G, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
	[e endEncoding];
	if (!finish(cb, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *o = out.contents;
	unsigned bad = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned g = 0; g < G; g++) {
		for (unsigned l = 0; l < N; l++) {
			unsigned n = (l + 1) % N;
			const uint32_t *v = o + (g * N + l) * 4;
			uint32_t want[4] = { n + 1000 + g, n + 2000 + g, n + 3000 + g, n + 4000 + g };
			for (unsigned i = 0; i < 4; i++) {
				if (v[i] != want[i] && bad++ == 0) {
					[first appendFormat:@"group %u thread %u, %s: %u, not %u; ", g, l,
					    i == 0 ? "buffer 0" : i == 1 ? "buffer 1" : i == 2 ? "the static array" : "buffer 1's 2nd half",
					    v[i], want[i]];
				}
			}
		}
	}
	[t note:@"2 groups x 64 threads x 4 reads: %u wrong", bad];
	if (bad) {
		[t fail:@"%@%u wrong", first, bad];
		return;
	}
	[t pass:@"two threadgroup buffers sized at dispatch (256 and 512 bytes) and a static threadgroup array, side by "
	    "side, each thread's neighbour read back right in both groups"];
}

/*
 * Compare-exchange on device memory (atomic_compare_exchange_weak_explicit): 64 threads adding 1 to one counter by a
 * retry loop -- the shape every lock-free GPU structure has -- and per thread a compare that must fail (its `expected`
 * then holds the value it found) and one that must succeed. MLCompute's gradient and scatter kernels use it. The K40
 * port's translator refused it until 11-18: nothing could show a wrong one, and this is that check.
 */
static NSString *const kCasSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_cas(device atomic_uint *counter [[buffer(0)]], device atomic_uint *slots [[buffer(1)]],\n"
"    device uint *out [[buffer(2)]], uint gid [[thread_position_in_grid]]) {\n"
"    uint e = atomic_load_explicit(&counter[0], memory_order_relaxed);\n"
"    while (!atomic_compare_exchange_weak_explicit(&counter[0], &e, e + 1u, memory_order_relaxed,\n"
"                                                 memory_order_relaxed)) {\n"
"    }\n"
"    uint f = gid * 3u + 1u;\n"
"    bool failed = !atomic_compare_exchange_weak_explicit(&slots[gid], &f, 999u, memory_order_relaxed,\n"
"                                                         memory_order_relaxed);\n"
"    bool ok = false;\n"
"    for (int i = 0; i < 16 && !ok; i++) {\n"
"        uint s = gid * 3u;\n"
"        ok = atomic_compare_exchange_weak_explicit(&slots[64u + gid], &s, gid + 1000u, memory_order_relaxed,\n"
"                                                   memory_order_relaxed);\n"
"    }\n"
"    out[gid * 3u + 0u] = failed ? 1u : 0u;\n"
"    out[gid * 3u + 1u] = f;\n"
"    out[gid * 3u + 2u] = ok ? 1u : 0u;\n"
"}\n";

static void
test_metal_atomic_cmpxchg(MetalTest *t)
{
	enum { N = 64 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kCasSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_cas"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> counter = [g_device newBufferWithLength:16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> slots = [g_device newBufferWithLength:2 * N * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [g_device newBufferWithLength:N * 3 * 4 options:MTLResourceStorageModeShared];
	memset(counter.contents, 0, counter.length);
	uint32_t *ps = slots.contents;
	for (unsigned i = 0; i < N; i++) {
		ps[i] = i * 3;
		ps[N + i] = i * 3;
	}
	memset(out.contents, 0xff, out.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:counter offset:0 atIndex:0];
	[e setBuffer:slots offset:0 atIndex:1];
	[e setBuffer:out offset:0 atIndex:2];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *o = out.contents, *c = counter.contents;
	unsigned bad = 0;
	NSMutableString *first = [NSMutableString string];

	if (c[0] != N && bad++ == 0) {
		[first appendFormat:@"the counter is %u after %u retry-loop increments; ", c[0], N];
	}
	for (unsigned g = 0; g < N; g++) {
		if ((o[g * 3] != 1 || o[g * 3 + 1] != g * 3 || ps[g] != g * 3) && bad++ == 0) {
			[first appendFormat:@"thread %u's failing compare: failed %u, expected came back %u (not %u), slot %u; ", g,
			    o[g * 3], o[g * 3 + 1], g * 3, ps[g]];
		}
		if ((o[g * 3 + 2] != 1 || ps[N + g] != g + 1000) && bad++ == 0) {
			[first appendFormat:@"thread %u's succeeding compare: ok %u, slot %u (not %u); ", g, o[g * 3 + 2], ps[N + g],
			    g + 1000];
		}
	}
	[t note:@"64 threads: counter %u (want 64), %u wrong", c[0], bad];
	if (bad) {
		[t fail:@"%@%u wrong", first, bad];
		return;
	}
	[t pass:@"compare-exchange: 64 retry-loop increments of one counter, and per thread a failing compare (expected "
	    "read back) and a succeeding one"];
}

/*
 * A kernel READING a cube texture (texturecube<float, access::read>::read(uint2, face)) -- what SceneKit's
 * texturecube_copy_kernel and RealityKit's probe-mip kernels do -- from a cube the processor filled face by face
 * (-replaceRegion:...slice:), made for shader reads only. The K40 port's translator refused the read until 11-18: a
 * texel fetch from a cube sampler is nothing its GPU compiler has, so the cube is bound as a read-only image.
 */
static NSString *const kCubeReadSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void k_cube_read(texturecube<float, access::read> cube [[texture(0)]], device float4 *out [[buffer(0)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    out[(gid.z * 8u + gid.y) * 8u + gid.x] = cube.read(gid.xy, gid.z);\n"
"}\n";

static void
test_metal_cube_read(MetalTest *t)
{
	enum { S = 8 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kCubeReadSource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_cube_read"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	                                                                                 size:S mipmapped:NO];
	d.usage = MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModeShared;
	id<MTLTexture> cube = [g_device newTextureWithDescriptor:d];
	if (cube == nil) {
		[t fail:@"no %ux%u cube texture", S, S];
		return;
	}
	for (unsigned face = 0; face < 6; face++) {
		uint8_t px[S * S * 4];
		for (unsigned y = 0; y < S; y++) {
			for (unsigned x = 0; x < S; x++) {
				uint8_t *p = px + (y * S + x) * 4;
				p[0] = (uint8_t)(x * 30);
				p[1] = (uint8_t)(y * 30);
				p[2] = (uint8_t)(face * 40);
				p[3] = 255;
			}
		}
		[cube replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 slice:face withBytes:px bytesPerRow:S * 4
		      bytesPerImage:S * S * 4];
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:6 * S * S * 16 options:MTLResourceStorageModeShared];
	memset(out.contents, 0xff, out.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setTexture:cube atIndex:0];
	[e setBuffer:out offset:0 atIndex:0];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 6) threadsPerThreadgroup:MTLSizeMake(S, S, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const float *o = out.contents;
	unsigned bad = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned face = 0; face < 6; face++) {
		for (unsigned y = 0; y < S; y++) {
			for (unsigned x = 0; x < S; x++) {
				const float *v = o + ((face * S + y) * S + x) * 4;
				float want[4] = { x * 30 / 255.0f, y * 30 / 255.0f, face * 40 / 255.0f, 1.0f };
				bool ok = true;
				for (unsigned c = 0; c < 4; c++) {
					ok = ok && fabsf(v[c] - want[c]) < 0.5f / 255.0f;
				}
				if (!ok && bad++ == 0) {
					[first appendFormat:@"face %u (%u,%u): %.3f %.3f %.3f %.3f, not %.3f %.3f %.3f 1; ", face, x, y,
					    v[0], v[1], v[2], v[3], want[0], want[1], want[2]];
				}
			}
		}
	}
	[t note:@"6 faces of 8x8 read by a kernel: %u texels wrong", bad];
	if (bad) {
		[t fail:@"%@%u wrong texels", first, bad];
		return;
	}
	[t pass:@"a kernel read all six faces of an 8x8 cube texture made for shader reads only (texturecube::read with a "
	    "face), every texel right"];
}

/*
 * A point sprite: one point of [[point_size]] 32 at the centre of a 64x64 target, its fragment shader returning
 * [[point_coord]] as red and green -- what SpriteKit's particles and point-sprite shaders read. The coordinate runs
 * from 0 at the point's top left to 1 at its bottom right. And clz in a kernel (count_leading_zeros), which SceneKit's
 * depth kernels use. The K40 port's GPU compiler had neither until 11-17 night.
 */
static NSString *const kPointCoordSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct PtOut { float4 pos [[position]]; float size [[point_size]]; };\n"
"vertex PtOut v_pt(uint vid [[vertex_id]]) { PtOut o; o.pos = float4(0.0, 0.0, 0.0, 1.0); o.size = 32.0; return o; }\n"
"fragment float4 f_pt(float2 pc [[point_coord]]) { return float4(pc.x, pc.y, 0.0, 1.0); }\n"
"kernel void k_clz(device uint *out [[buffer(0)]], uint gid [[thread_position_in_grid]]) {\n"
"    uint v = gid == 0u ? 0u : (1u << (gid - 1u)) | (gid & 1u);\n"
"    out[gid] = clz(v);\n"
"    out[64u + gid] = uint(clz(ushort(v)));\n"
"}\n";

static void
test_metal_point_coord(MetalTest *t)
{
	enum { S = 64 };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kPointCoordSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
	pd.vertexFunction = [lib newFunctionWithName:@"v_pt"];
	pd.fragmentFunction = [lib newFunctionWithName:@"f_pt"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint;
	id<MTLRenderPipelineState> rp = [g_device newRenderPipelineStateWithDescriptor:pd error:&error];
	id<MTLComputePipelineState> kc = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_clz"]
	    error:&error];
	if (rp == nil || kc == nil) {
		[t fail:@"a pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	                                                                             width:S height:S mipmapped:NO];
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModeShared;
	id<MTLTexture> target = [g_device newTextureWithDescriptor:d];
	id<MTLBuffer> cb = [g_device newBufferWithLength:128 * 4 options:MTLResourceStorageModeShared];
	memset(cb.contents, 0xff, cb.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	MTLRenderPassDescriptor *rd = [MTLRenderPassDescriptor renderPassDescriptor];
	rd.colorAttachments[0].texture = target;
	rd.colorAttachments[0].loadAction = MTLLoadActionClear;
	rd.colorAttachments[0].storeAction = MTLStoreActionStore;
	rd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
	id<MTLRenderCommandEncoder> re = [b renderCommandEncoderWithDescriptor:rd];
	[re setRenderPipelineState:rp];
	[re drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:1];
	[re endEncoding];
	id<MTLComputeCommandEncoder> ce = [b computeCommandEncoder];
	[ce setComputePipelineState:kc];
	[ce setBuffer:cb offset:0 atIndex:0];
	[ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(33, 1, 1)];
	[ce endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	uint8_t px[S * S * 4];
	[target getBytes:px bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
	const uint8_t *tl = px + (17 * S + 17) * 4, *tr = px + (17 * S + 46) * 4, *bl = px + (46 * S + 17) * 4,
	              *br = px + (46 * S + 46) * 4, *out = px + (4 * S + 4) * 4;
	bool corners = tl[0] < 48 && tl[1] < 48 && tr[0] > 207 && tr[1] < 48 && bl[0] < 48 && bl[1] > 207 &&
	               br[0] > 207 && br[1] > 207 && out[2] == 255 && out[0] == 0;
	const uint32_t *o = cb.contents;
	unsigned bad_clz = 0;
	NSMutableString *first = [NSMutableString string];
	for (unsigned g = 0; g < 33; g++) {
		uint32_t v = g == 0 ? 0 : (1u << (g - 1)) | (g & 1);
		uint32_t w32 = v == 0 ? 32 : (uint32_t)__builtin_clz(v);
		uint16_t v16 = (uint16_t)v;
		uint32_t w16 = v16 == 0 ? 16 : (uint32_t)__builtin_clz(v16) - 16;
		if ((o[g] != w32 || o[64 + g] != w16) && bad_clz++ == 0) {
			[first appendFormat:@"clz at %u: %u / %u, not %u / %u; ", g, o[g], o[64 + g], w32, w16];
		}
	}
	[t note:@"the point's corners (R,G): top left %u,%u, top right %u,%u, bottom left %u,%u, bottom right %u,%u; "
	    "outside %u,%u,%u; clz %u wrong of 33", tl[0], tl[1], tr[0], tr[1], bl[0], bl[1], br[0], br[1], out[0], out[1],
	    out[2], bad_clz];
	if (!corners || bad_clz) {
		[t fail:@"%@%@", corners ? @"" : @"the point's coordinate does not run from its top left to its bottom right; ",
		    first];
		return;
	}
	[t pass:@"a 32-pixel point sprite's [[point_coord]] from 0 at its top left to 1 at its bottom right, and clz of "
	    "32- and 16-bit values"];
}

/*
 * Program-scope constant arrays read at run-time indices -- `constant float W[7] = {...}` and the like, what a
 * Gaussian blur's weights and offsets are (Telegram's camera and call-screen blurs), plus an array of structs mixing
 * float, ushort, uchar and half (member layout) and of float3 (16-byte elements). The K40 port's translator put such
 * arrays in scratch memory and never wrote their initializers there until 11-18: every run-time-indexed read was
 * uninitialised private memory. And ctz / popcount of 16- and 8-bit values, which it built at the wrong width.
 */
static NSString *const kConstArraySource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"constant float W[7] = { 0.0625f, 0.125f, 0.1875f, 0.25f, 0.3125f, 0.375f, 0.4375f };\n"
"constant uint T[13] = { 2u, 3u, 5u, 7u, 11u, 13u, 17u, 19u, 23u, 29u, 31u, 37u, 41u };\n"
"struct P { float f; ushort s; uchar c; half h; };\n"
"constant P PS[5] = { { 1.5f, 100, 7, 0.25h }, { 2.5f, 200, 8, 0.5h }, { 3.5f, 300, 9, 0.75h },\n"
"                     { 4.5f, 400, 10, 1.0h }, { 5.5f, 500, 11, 1.25h } };\n"
"constant float3 V3[3] = { float3(1.0f, 2.0f, 3.0f), float3(4.0f, 5.0f, 6.0f), float3(7.0f, 8.0f, 9.0f) };\n"
"kernel void k_const(device float *out [[buffer(0)]], device uint *iout [[buffer(1)]],\n"
"    uint gid [[thread_position_in_grid]]) {\n"
"    uint i = gid % 7u, j = gid % 13u, k = gid % 5u, m = gid % 3u;\n"
"    out[gid * 4u + 0u] = W[i];\n"
"    out[gid * 4u + 1u] = PS[k].f + float(PS[k].h);\n"
"    float3 v = V3[m];\n"
"    out[gid * 4u + 2u] = v.x * 100.0f + v.y * 10.0f + v.z;\n"
"    out[gid * 4u + 3u] = float(T[j]);\n"
"    iout[gid * 4u + 0u] = uint(PS[k].s) * 1000u + uint(PS[k].c);\n"
"    ushort x = ushort((gid * 2654435761u) >> 16);\n"
"    iout[gid * 4u + 1u] = uint(ctz(x));\n"
"    iout[gid * 4u + 2u] = uint(popcount(x));\n"
"    uchar y = uchar(gid * 37u);\n"
"    iout[gid * 4u + 3u] = uint(ctz(y)) * 100u + uint(popcount(y));\n"
"}\n";

static void
test_metal_const_array(MetalTest *t)
{
	enum { N = 64 };
	static const float w[7] = { 0.0625f, 0.125f, 0.1875f, 0.25f, 0.3125f, 0.375f, 0.4375f };
	static const uint32_t tt[13] = { 2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41 };
	static const float pf[5] = { 1.75f, 3.0f, 4.25f, 5.5f, 6.75f };     /* PS[k].f + PS[k].h */
	static const uint32_t ps[5] = { 100007, 200008, 300009, 400010, 500011 };
	static const float v3[3] = { 123.0f, 456.0f, 789.0f };
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kConstArraySource options:nil error:&error];
	id<MTLComputePipelineState> k = lib == nil ? nil :
	    [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_const"] error:&error];
	if (k == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:N * 4 * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> iout = [g_device newBufferWithLength:N * 4 * 4 options:MTLResourceStorageModeShared];
	memset(out.contents, 0xff, out.length);
	memset(iout.contents, 0xff, iout.length);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	[e setComputePipelineState:k];
	[e setBuffer:out offset:0 atIndex:0];
	[e setBuffer:iout offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const float *o = out.contents;
	const uint32_t *io = iout.contents;
	unsigned bad_arrays = 0, bad_bits = 0;
	NSMutableString *first = [NSMutableString string];

	for (unsigned g = 0; g < N; g++) {
		float fw[4] = { w[g % 7], pf[g % 5], v3[g % 3], (float)tt[g % 13] };
		for (unsigned i = 0; i < 4; i++) {
			if (o[g * 4 + i] != fw[i] && bad_arrays++ == 0) {
				[first appendFormat:@"thread %u float %u: %g, not %g; ", g, i, o[g * 4 + i], fw[i]];
			}
		}
		if (io[g * 4] != ps[g % 5] && bad_arrays++ == 0) {
			[first appendFormat:@"thread %u struct's ushort/uchar: %u, not %u; ", g, io[g * 4], ps[g % 5]];
		}
		uint16_t x = (uint16_t)((g * 2654435761u) >> 16);
		uint8_t y = (uint8_t)(g * 37u);
		uint32_t want[3] = {
			x == 0 ? 16u : (uint32_t)__builtin_ctz(x), (uint32_t)__builtin_popcount(x),
			(y == 0 ? 8u : (uint32_t)__builtin_ctz(y)) * 100u + (uint32_t)__builtin_popcount(y),
		};
		for (unsigned i = 0; i < 3; i++) {
			if (io[g * 4 + 1 + i] != want[i] && bad_bits++ == 0) {
				[first appendFormat:@"thread %u %s: %u, not %u; ", g,
				    i == 0 ? "ctz(ushort)" : i == 1 ? "popcount(ushort)" : "ctz/popcount(uchar)", io[g * 4 + 1 + i],
				    want[i]];
			}
		}
	}
	[t note:@"64 threads: %u wrong reads of constant arrays (float, uint, float3, a struct of float/ushort/uchar/half), "
	    "%u wrong 16-/8-bit ctz or popcount", bad_arrays, bad_bits];
	if (bad_arrays || bad_bits) {
		[t fail:@"%@", first];
		return;
	}
	[t pass:@"program-scope constant arrays of float, uint, float3 and a mixed struct read at run-time indices, and ctz "
	    "/ popcount of 16- and 8-bit values, over 64 threads"];
}

#pragma mark W10: more SIMD-group functions, SIMD-group matrices, sample positions (build 32)

/* the port's own device (its driver's class): SIMD-group widths of its own, 64 or 128 where Apple's GPUs have 32 */
static BOOL
port_device(void)
{
	return g_device != nil && strcmp(class_getName(object_getClass(g_device)), "AliothMetalDevice") == 0;
}

/* a half's value, from the bits a kernel stored */
static double
half_value(uint16_t bits)
{
	__fp16 h;

	memcpy(&h, &bits, sizeof(h));
	return (double)h;
}

/* the largest power of two up to 128 threads a group that the pipeline takes */
static NSUInteger
group_of(id<MTLComputePipelineState> k)
{
	NSUInteger g = 128;

	while (g > 1 && g > k.maxTotalThreadsPerThreadgroup) {
		g /= 2;
	}
	return g;
}

/* k over n threads, in groups of group_of(k), into out (buffer 0), prefilled with 0xFF bytes */
static BOOL
simd_dispatch(id<MTLComputePipelineState> k, id<MTLBuffer> out, NSUInteger n, NSString **problem)
{
	NSUInteger g = group_of(k);
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	memset(out.contents, 0xff, out.length);
	[e setComputePipelineState:k];
	[e setBuffer:out offset:0 atIndex:0];
	[e dispatchThreadgroups:MTLSizeMake(n / g, 1, 1) threadsPerThreadgroup:MTLSizeMake(g, 1, 1)];
	[e endEncoding];
	return finish(b, problem);
}

/*
 * metal.simd2 (W10 P3.4): the SIMD-group functions the port's translator gained in W10 -- shuffle_and_fill down and
 * up (in segments of 4 and 8 lanes, and over the whole group), rotate down and up, the quad votes with one thread in
 * five out of them, simd_all / simd_any -- and, in a pipeline of its own, simd_ballot and simd_active_threads_mask:
 * 64-bit votes, which hold that pipeline to one 64-lane wave on the port (its threadExecutionWidth must say 64 -- or 32 with metal_simd32=1;
 * Apple's GPUs say 32). Every thread writes its lane and the width it was given next to its answers, and the answers
 * are checked for that width. (The kernels are the port translator's own phone tests for these functions.)
 */
static NSString *const kSimd2Source = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void simd2(device uint *out [[buffer(0)]], uint t [[thread_position_in_grid]],\n"
"    ushort lane [[thread_index_in_simdgroup]], ushort w [[threads_per_simdgroup]]) {\n"
"    device uint *o = out + 16 * t;\n"
"    uint d = 2 * t + 1, f = 1000 + t;\n"
"    o[0] = lane; o[1] = w;\n"
"    o[2] = simd_shuffle_and_fill_down(d, f, 3, 4);\n"
"    o[3] = simd_shuffle_and_fill_up(d, f, 1, 4);\n"
"    o[4] = simd_shuffle_and_fill_down(d, f, 5);\n"
"    o[5] = simd_shuffle_and_fill_up(d, f, 2);\n"
"    o[6] = as_type<ushort>(simd_shuffle_and_fill_down(half(t), -half(t), 2, 8));\n"
"    o[7] = simd_shuffle_rotate_down(d, 3);\n"
"    o[8] = simd_shuffle_rotate_up(d, 5);\n"
"    if ((t * 7 + 3) % 5 != 0) {\n"
"        o[9]  = uint(quad_vote::vote_t(quad_active_threads_mask()));\n"
"        o[10] = uint(quad_vote::vote_t(quad_ballot(t % 3 == 0)));\n"
"        o[11] = quad_is_first();\n"
"        o[12] = quad_broadcast_first(t);\n"
"    }\n"
"    o[13] = simd_all(t < 1000000u);\n"
"    o[14] = simd_any(lane == 3);\n"
"}\n"
"kernel void simd2_ballot(device uint *out [[buffer(0)]], uint t [[thread_position_in_grid]],\n"
"    ushort lane [[thread_index_in_simdgroup]], ushort w [[threads_per_simdgroup]]) {\n"
"    device uint *o = out + 8 * t;\n"
"    o[0] = lane; o[1] = w;\n"
"    ulong v = simd_vote::vote_t(simd_ballot(t % 3 == 0));\n"
"    o[2] = uint(v); o[3] = uint(v >> 32);\n"
"    if (t % 5 != 2) {\n"
"        ulong a = simd_vote::vote_t(simd_active_threads_mask());\n"
"        o[4] = uint(a); o[5] = uint(a >> 32);\n"
"    }\n"
"    o[6] = simd_ballot(true).all();\n"
"    o[7] = simd_ballot(lane == 0).any();\n"
"}\n";

/* simd_shuffle_and_fill_down / _up over segments of m lanes: the lane the value comes from, and whether it is the
   filling data */
static unsigned
fill_lane(unsigned lane, unsigned delta, unsigned m, BOOL down, BOOL *filling)
{
	unsigned segment = lane & ~(m - 1), at = lane & (m - 1);

	if (down) {
		*filling = at + delta >= m;
		return segment + (at + delta) % m;
	}
	*filling = at < delta;
	return segment + (at + m - delta) % m;
}

/* metal.simd2's first pipeline: nil when every answer is right, else what was wrong (the first of each kind) */
static NSString *
simd2_plain(MetalTest *t, id<MTLLibrary> lib, unsigned *width)
{
	enum { N = 256, F = 16, K = 15 };
	static const char *const names[K] = { "lane", "width", "fill_down(3, modulo 4)", "fill_up(1, modulo 4)",
	    "fill_down(5)", "fill_up(2)", "fill_down(half, 2, modulo 8)", "rotate_down(3)", "rotate_up(5)",
	    "quad_active_threads_mask", "quad_ballot(t % 3 == 0)", "quad_is_first", "quad_broadcast_first",
	    "simd_all", "simd_any" };
	NSError *error = nil;
	NSString *problem = nil;
	id<MTLComputePipelineState> k = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"simd2"]
	    error:&error];

	if (k == nil) {
		return [NSString stringWithFormat:@"simd2: the pipeline was refused: %@", error.localizedDescription ?:
		    @"nil, no error"];
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:N * F * 4 options:MTLResourceStorageModeShared];

	if (!simd_dispatch(k, out, N, &problem)) {
		return [NSString stringWithFormat:@"simd2: %@", problem];
	}
	const uint32_t *o = out.contents;
	unsigned W = o[1], bad = 0, kinds = 0, wrong[K] = { 0 };
	NSMutableString *first = [NSMutableString string];

	*width = W;
	[t note:@"simd2: threads_per_simdgroup %u, threadExecutionWidth %lu, %lu threads a group", W,
	    (unsigned long)k.threadExecutionWidth, (unsigned long)group_of(k)];
	if (W < 32 || W > 128 || (W & (W - 1)) != 0) {
		return [NSString stringWithFormat:@"simd2: thread 0 read threads_per_simdgroup %#x, not a power of two in "
		    "32..128", W];
	}
	for (unsigned ti = 0; ti < N; ti++) {
		const uint32_t *r = o + ti * F;
		unsigned lane = ti % W, base = ti - lane, q = ti & ~3u, mask = 0, ballot = 0, s;
		BOOL active = (ti * 7 + 3) % 5 != 0, filling;
		uint32_t want[K];

		want[0] = lane;
		want[1] = W;
		s = base + fill_lane(lane, 3, 4, YES, &filling);
		want[2] = filling ? 1000 + s : 2 * s + 1;
		s = base + fill_lane(lane, 1, 4, NO, &filling);
		want[3] = filling ? 1000 + s : 2 * s + 1;
		s = base + fill_lane(lane, 5, W, YES, &filling);
		want[4] = filling ? 1000 + s : 2 * s + 1;
		s = base + fill_lane(lane, 2, W, NO, &filling);
		want[5] = filling ? 1000 + s : 2 * s + 1;
		s = base + fill_lane(lane, 2, 8, YES, &filling);
		want[6] = filling ? 0x8000u | half_of((float)s) : half_of((float)s);   /* (-half(0) is -0: 0x8000) */
		want[7] = 2 * (base + (lane + 3) % W) + 1;
		want[8] = 2 * (base + (lane + W - 5) % W) + 1;
		for (unsigned x = q; x < q + 4; x++) {
			if ((x * 7 + 3) % 5 != 0) {
				mask |= 1u << (x - q);
				ballot |= (x % 3 == 0 ? 1u : 0u) << (x - q);
			}
		}
		/* (a thread out of the vote leaves its four words as they were: 0xFFFFFFFF) */
		want[9] = active ? mask : UINT32_MAX;
		want[10] = active ? ballot : UINT32_MAX;
		want[11] = active ? (ti - q == (unsigned)__builtin_ctz(mask)) : UINT32_MAX;
		want[12] = active ? q + (unsigned)__builtin_ctz(mask) : UINT32_MAX;
		want[13] = 1;
		want[14] = 1;
		for (unsigned f = 0; f < K; f++) {
			if (r[f] == want[f]) {
				continue;
			}
			bad++;
			if (wrong[f]++ == 0) {
				kinds++;
				if (first.length < 400) {
					[first appendFormat:@"%s: thread %u (lane %u) %#x, not %#x; ", names[f], ti, r[0], r[f], want[f]];
				}
			}
		}
	}
	if (bad != 0) {
		return [NSString stringWithFormat:@"simd2: %u wrong values of %u kinds at width %u, the first of each: %@", bad,
		    kinds, W, first];
	}
	return nil;
}

/* metal.simd2's ballot pipeline: nil when right, else what was wrong */
static NSString *
simd2_ballots(MetalTest *t, id<MTLLibrary> lib, unsigned *width, NSUInteger *execution)
{
	enum { N = 256, F = 8, K = 6 };
	static const char *const names[K] = { "lane", "width", "simd_ballot(t % 3 == 0)",
	    "simd_active_threads_mask (t % 5 != 2)", "simd_ballot(true).all()", "simd_ballot(lane == 0).any()" };
	NSError *error = nil;
	NSString *problem = nil, *widths = nil;
	id<MTLComputePipelineState> k = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:
	    @"simd2_ballot"] error:&error];
	BOOL port = port_device();

	if (k == nil) {
		return [NSString stringWithFormat:@"simd2_ballot: the pipeline was refused: %@", error.localizedDescription ?:
		    @"nil, no error"];
	}
	id<MTLBuffer> out = [g_device newBufferWithLength:N * F * 4 options:MTLResourceStorageModeShared];

	if (!simd_dispatch(k, out, N, &problem)) {
		return [NSString stringWithFormat:@"simd2_ballot: %@", problem];
	}
	const uint32_t *o = out.contents;
	unsigned W = o[1], bad = 0, kinds = 0, wrong[K] = { 0 };
	NSMutableString *first = [NSMutableString string];

	*width = W;
	*execution = k.threadExecutionWidth;
	[t note:@"simd2_ballot: threads_per_simdgroup %u, threadExecutionWidth %lu (%s), %lu threads a group", W,
	    (unsigned long)k.threadExecutionWidth, port ? "the two must agree: 64 = one 64-lane wave, 32 = metal_simd32=1" : "the two must agree",
	    (unsigned long)group_of(k)];
	if (W < 32 || W > 64 || (W & (W - 1)) != 0) {
		return [NSString stringWithFormat:@"simd2_ballot: thread 0 read threads_per_simdgroup %#x, not 32 or 64 (a "
		    "ballot has 64 bits)", W];
	}
	/* (build 33, 12-10) on the port 64 (the ballot held to one 64-lane wave) or 32 (metal_simd32=1: Metal's exact
	 * 32-lane SIMD-group) -- the two widths agreeing */
	if (k.threadExecutionWidth != W || (port && W != 64 && W != 32)) {
		widths = [NSString stringWithFormat:@"simd2_ballot: threadExecutionWidth %lu, threads_per_simdgroup %u (%@)",
		    (unsigned long)k.threadExecutionWidth, W, port ? @"equal and 64 (one wave) or 32 (metal_simd32=1) wanted" : @"they differ"];
	}
	for (unsigned ti = 0; ti < N; ti++) {
		const uint32_t *r = o + ti * F;
		unsigned lane = ti % W, base = ti - lane;
		uint64_t v = 0, a = 0, got[K];
		uint64_t want[K];

		for (unsigned j = 0; j < W; j++) {
			v |= (uint64_t)((base + j) % 3 == 0) << j;
			a |= (uint64_t)((base + j) % 5 != 2) << j;
		}
		got[0] = r[0], got[1] = r[1], got[2] = r[2] | (uint64_t)r[3] << 32, got[3] = r[4] | (uint64_t)r[5] << 32;
		got[4] = r[6], got[5] = r[7];
		want[0] = lane, want[1] = W, want[2] = v, want[3] = ti % 5 != 2 ? a : UINT64_MAX, want[4] = 1, want[5] = 1;
		for (unsigned f = 0; f < K; f++) {
			if (got[f] == want[f]) {
				continue;
			}
			bad++;
			if (wrong[f]++ == 0) {
				kinds++;
				if (first.length < 400) {
					[first appendFormat:@"%s: thread %u (lane %u) %#llx, not %#llx; ", names[f], ti, r[0],
					    (unsigned long long)got[f], (unsigned long long)want[f]];
				}
			}
		}
	}
	if (bad != 0 || widths != nil) {
		return [NSString stringWithFormat:@"%@%@%@", widths ?: @"", widths != nil && bad != 0 ? @"; " : @"", bad == 0 ?
		    @"" : [NSString stringWithFormat:@"simd2_ballot: %u wrong values of %u kinds at width %u, the first of "
		    "each: %@", bad, kinds, W, first]];
	}
	return nil;
}

static void
test_metal_simd2(MetalTest *t)
{
	NSError *error = nil;
	NSString *plain, *ballots;
	unsigned w = 0, wb = 0;
	NSUInteger execution = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kSimd2Source options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the kernels did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	/* (both pipelines, whatever the first says: a refusal of one is no reason not to look at the other) */
	plain = simd2_plain(t, lib, &w);
	ballots = simd2_ballots(t, lib, &wb, &execution);
	if (plain != nil || ballots != nil) {
		[t fail:@"%@%@%@", plain ?: @"", plain != nil && ballots != nil ? @"; " : @"", ballots ?: @""];
		return;
	}
	[t pass:@"fill down/up (modulo 4, 8, the width), rotate, quad votes with 1 thread in 5 out, simd_all/any right over "
	    "256 threads at width %u; ballots and active masks right at width %u (threadExecutionWidth %lu)", w, wb,
	    (unsigned long)execution];
}

/*
 * metal.simdmatrix (W10 P3.4): SIMD-group matrices, 8x8, in one SIMD-group of 32 threads (the port holds matrix
 * pipelines to 32 lanes): A B + C with B loaded transposed, 2 A through a diagonal matrix, a block loaded at an origin
 * from a 12x12 matrix, A stored transposed, and H H + 0.5 in halves -- against the arithmetic done here. A B + C within
 * 9 ulp of the sum of the products' magnitudes, H H + 0.5 within 9 half ulp of the same, the rest exactly.
 */
static NSString *const kSimdMatrixSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void simdmatrix(device const float *A [[buffer(0)]], device const float *Bt [[buffer(1)]],\n"
"    device const float *C [[buffer(2)]], device float *D [[buffer(3)]],\n"
"    device const half *H [[buffer(4)]], device half *G [[buffer(5)]],\n"
"    device const float *Big [[buffer(6)]], device uint *info [[buffer(7)]],\n"
"    ushort lane [[thread_index_in_simdgroup]], ushort w [[threads_per_simdgroup]],\n"
"    ushort sg [[simdgroup_index_in_threadgroup]]) {\n"
"    info[lane] = w | (uint(sg) << 16);\n"
"    simdgroup_float8x8 a, b, c, d;\n"
"    simdgroup_load(a, A);\n"
"    simdgroup_load(b, Bt, 8, ulong2(0), true);\n"
"    simdgroup_load(c, C);\n"
"    simdgroup_multiply_accumulate(d, a, b, c);\n"
"    simdgroup_store(d, D);\n"
"    simdgroup_float8x8 e(2.0f), f;\n"
"    simdgroup_multiply(f, e, a);\n"
"    simdgroup_store(f, D + 64);\n"
"    simdgroup_float8x8 g;\n"
"    simdgroup_load(g, Big, 12, ulong2(3, 2), false);\n"
"    simdgroup_store(g, D + 128);\n"
"    simdgroup_store(a, D + 192, 8, ulong2(0), true);\n"
"    simdgroup_half8x8 h, hh;\n"
"    simdgroup_load(h, H);\n"
"    simdgroup_multiply_accumulate(hh, h, h, make_filled_simdgroup_matrix<half, 8>(0.5h));\n"
"    simdgroup_store(hh, G);\n"
"}\n";

/* the same numbers every run (xorshift32), in [0, 1) */
static double
matrix_rnd(uint32_t *s)
{
	*s ^= *s << 13;
	*s ^= *s >> 17;
	*s ^= *s << 5;
	return *s / 4294967296.0;
}

static void
test_metal_simdmatrix(MetalTest *t)
{
	static const char *const names[5] = { "A B + C", "2 A", "Big's block at (3, 2)", "A stored transposed",
	    "H H + 0.5 (half)" };
	float A[64], B[64], Bt[64], C[64], Big[144];
	uint16_t H[64];
	uint32_t seed = 0x2545f491u;
	unsigned wrong[5] = { 0 }, lanes = 0;
	double worst = 0, worst_h = 0;          /* the largest error as a share of its bound */
	NSMutableString *first = [NSMutableString string];
	NSError *error = nil;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kSimdMatrixSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the kernel did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLComputePipelineState> k = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:
	    @"simdmatrix"] error:&error];
	if (k == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	for (int i = 0; i < 64; i++) {
		A[i] = (float)(matrix_rnd(&seed) * 4 - 2);
		B[i] = (float)(matrix_rnd(&seed) * 4 - 2);
		C[i] = (float)(matrix_rnd(&seed) * 4 - 2);
		H[i] = half_of((float)((int)(matrix_rnd(&seed) * 2048) - 1024) / 1024.0f);      /* k/1024: exact in a half */
	}
	for (int i = 0; i < 8; i++) {
		for (int j = 0; j < 8; j++) {
			Bt[j * 8 + i] = B[i * 8 + j];
		}
	}
	for (int i = 0; i < 144; i++) {
		Big[i] = (float)i;
	}
	id<MTLBuffer> bA = [g_device newBufferWithBytes:A length:sizeof(A) options:MTLResourceStorageModeShared];
	id<MTLBuffer> bBt = [g_device newBufferWithBytes:Bt length:sizeof(Bt) options:MTLResourceStorageModeShared];
	id<MTLBuffer> bC = [g_device newBufferWithBytes:C length:sizeof(C) options:MTLResourceStorageModeShared];
	id<MTLBuffer> bH = [g_device newBufferWithBytes:H length:sizeof(H) options:MTLResourceStorageModeShared];
	id<MTLBuffer> bBig = [g_device newBufferWithBytes:Big length:sizeof(Big) options:MTLResourceStorageModeShared];
	id<MTLBuffer> bD = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> bG = [g_device newBufferWithLength:64 * 2 options:MTLResourceStorageModeShared];
	id<MTLBuffer> bInfo = [g_device newBufferWithLength:32 * 4 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];

	memset(bD.contents, 0xff, bD.length);
	memset(bG.contents, 0xff, bG.length);
	memset(bInfo.contents, 0xff, bInfo.length);
	[e setComputePipelineState:k];
	[e setBuffer:bA offset:0 atIndex:0];
	[e setBuffer:bBt offset:0 atIndex:1];
	[e setBuffer:bC offset:0 atIndex:2];
	[e setBuffer:bD offset:0 atIndex:3];
	[e setBuffer:bH offset:0 atIndex:4];
	[e setBuffer:bG offset:0 atIndex:5];
	[e setBuffer:bBig offset:0 atIndex:6];
	[e setBuffer:bInfo offset:0 atIndex:7];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const float *D = bD.contents;
	const uint16_t *G = bG.contents;
	const uint32_t *info = bInfo.contents;

	for (unsigned l = 0; l < 32; l++) {
		lanes += info[l] == 32;
	}
	[t note:@"threadExecutionWidth %lu; lane 0 read threads_per_simdgroup %u, simdgroup %u; %u of 32 lanes read 32 and "
	    "simdgroup 0", (unsigned long)k.threadExecutionWidth, info[0] & 0xffff, info[0] >> 16, lanes];
	for (int r = 0; r < 8; r++) {
		for (int c = 0; c < 8; c++) {
			double ref = C[r * 8 + c], size = fabs((double)C[r * 8 + c]), href = 0.5, hsize = 0.5, bound, hbound;
			double got[5], want[5];

			for (int x = 0; x < 8; x++) {
				ref += (double)A[r * 8 + x] * B[x * 8 + c];
				size += fabs((double)A[r * 8 + x] * B[x * 8 + c]);
				href += half_value(H[r * 8 + x]) * half_value(H[x * 8 + c]);
				hsize += fabs(half_value(H[r * 8 + x]) * half_value(H[x * 8 + c]));
			}
			bound = 9 * ldexp(1.0, -24) * size;
			hbound = 9 * ldexp(1.0, -11) * hsize;
			got[0] = D[r * 8 + c], want[0] = ref;
			got[1] = D[64 + r * 8 + c], want[1] = 2.0 * A[r * 8 + c];
			got[2] = D[128 + r * 8 + c], want[2] = Big[(2 + r) * 12 + 3 + c];
			got[3] = D[192 + r * 8 + c], want[3] = A[c * 8 + r];
			got[4] = half_value(G[r * 8 + c]), want[4] = href;
			worst = fmax(worst, fabs(got[0] - ref) / bound);
			worst_h = fmax(worst_h, fabs(got[4] - href) / hbound);
			for (int s = 0; s < 5; s++) {
				double allowed = s == 0 ? bound : s == 4 ? hbound : 0;

				/* (a NaN -- a value never stored -- is wrong too: the comparison is false) */
				if (fabs(got[s] - want[s]) <= allowed) {
					continue;
				}
				if (wrong[s]++ == 0 && first.length < 400) {
					[first appendFormat:@"%s [%d][%d]: %.9g, not %.9g (within %.3g); ", names[s], r, c, got[s],
					    want[s], allowed];
				}
			}
		}
	}
	[t note:@"the largest error of A B + C %.3g of its bound, of H H + 0.5 %.3g of its bound", worst, worst_h];
	if (k.threadExecutionWidth != 32 || lanes != 32) {
		[t fail:@"threadExecutionWidth %lu and %u of 32 lanes reading width 32 in simdgroup 0 (32 and 32 wanted: one "
		    "SIMD-group of 32)%@%@", (unsigned long)k.threadExecutionWidth, lanes, first.length != 0 ? @"; " : @"", first];
		return;
	}
	if (first.length != 0) {
		[t fail:@"%u + %u + %u + %u + %u wrong (%s, %s, %s, %s, %s): %@", wrong[0], wrong[1], wrong[2], wrong[3],
		    wrong[4], names[0], names[1], names[2], names[3], names[4], first];
		return;
	}
	[t pass:@"8x8 matrices in one SIMD-group of 32: A B + C (B loaded transposed), 2 A, a block loaded at an origin, A "
	    "stored transposed exactly or within their bounds, and H H + 0.5 in halves"];
}

/*
 * metal.samplepos (W10 P3.4): get_sample_position at 4x, in a fragment function run per sample ([[sample_id]]) that
 * writes what it reads into a buffer -- once over the left half of a 1x1 target (the samples with x < 0.5 only) and
 * once over all of it. Metal's sample positions are in [0, 1) of the pixel (MTLSamplePosition's convention; an offset
 * convention would give [-0.5, 0.5), negative for the covered ones). [[position]], which per-sample shading puts at
 * the sample, and the device's getDefaultSamplePositions are logged beside them.
 */
static NSString *const kSamplePosSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VOut { float4 pos [[position]]; };\n"
"vertex VOut samplepos_v(uint vid [[vertex_id]], constant float4 *quad [[buffer(0)]]) { return { quad[vid] }; }\n"
"fragment float4 samplepos_f(VOut in [[stage_in]], uint sid [[sample_id]], device float4 *out [[buffer(0)]],\n"
"    constant uint &pass [[buffer(1)]]) {\n"
"    float2 p = get_sample_position(sid);\n"
"    out[pass * 4 + sid] = float4(p, fract(in.pos.xy));\n"
"    return float4(p, 0, 1);\n"
"}\n";

static void
test_metal_samplepos(MetalTest *t)
{
	static const float left[16] = { -1, -1, 0, 1, 0, -1, 0, 1, -1, 1, 0, 1, 0, 1, 0, 1 };     /* x in [-1, 0]: strip */
	static const float whole[16] = { -1, -1, 0, 1, 1, -1, 0, 1, -1, 1, 0, 1, 1, 1, 0, 1 };
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:1 height:1 mipmapped:NO];
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	NSMutableString *seen = [NSMutableString string], *at = [NSMutableString string], *dev = [NSMutableString string];
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	NSError *error = nil;
	NSString *problem = nil;
	unsigned written0 = 0, left_of_half = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples"];
		return;
	}
	if ([g_device respondsToSelector:@selector(getDefaultSamplePositions:count:)]) {
		MTLSamplePosition sp[4];

		memset(sp, 0, sizeof(sp));
		[g_device getDefaultSamplePositions:sp count:4];
		for (int s = 0; s < 4; s++) {
			[dev appendFormat:@" %d:%.4g,%.4g", s, sp[s].x, sp[s].y];
		}
	} else {
		[dev appendString:@" (no getDefaultSamplePositions:count:)"];
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kSamplePosSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	pd.vertexFunction = [lib newFunctionWithName:@"samplepos_v"];
	pd.fragmentFunction = [lib newFunctionWithName:@"samplepos_f"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	pd.rasterSampleCount = 4;
	id<MTLRenderPipelineState> pipe = [g_device newRenderPipelineStateWithDescriptor:pd error:&error];
	if (pipe == nil) {
		[t fail:@"the pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	/* (BGRA8, the 4x format the tab's other tests use: the answers go to the buffer, the target is not read) */
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	id<MTLTexture> samples = [g_device newTextureWithDescriptor:d];
	id<MTLBuffer> out = [g_device newBufferWithLength:8 * 16 options:MTLResourceStorageModeShared];
	if (samples == nil || out == nil) {
		[t fail:@"no 1x1 4x target or no buffer"];
		return;
	}
	float *o = out.contents;

	for (int i = 0; i < 32; i++) {
		o[i] = -9;                      /* (a sample not shaded keeps -9) */
	}
	pass.colorAttachments[0].texture = samples;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionDontCare;
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:pass];

	[e setRenderPipelineState:pipe];
	[e setFragmentBuffer:out offset:0 atIndex:0];
	for (uint32_t p = 0; p < 2; p++) {
		[e setVertexBytes:p == 0 ? left : whole length:sizeof(left) atIndex:0];
		[e setFragmentBytes:&p length:sizeof(p) atIndex:1];
		[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
	}
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (int s = 0; s < 4; s++) {
		const float *p0 = o + s * 4, *p1 = o + (4 + s) * 4;
		BOOL in0 = p0[0] != -9, in1 = p1[0] != -9;

		[seen appendFormat:@" %d:%s%.4g,%.4g", s, in0 ? "*" : "", p1[0], p1[1]];
		[at appendFormat:@" %d:%.4g,%.4g", s, p1[2], p1[3]];
		written0 += in0;
		left_of_half += in1 && p1[0] < 0.5f;
		if (!in1) {
			[wrong addObject:[NSString stringWithFormat:@"sample %d not shaded over the whole pixel", s]];
			continue;
		}
		if (!(p1[0] >= 0 && p1[0] < 1 && p1[1] >= 0 && p1[1] < 1)) {
			[wrong addObject:[NSString stringWithFormat:@"sample %d at %.4g,%.4g: outside [0, 1)", s, p1[0], p1[1]]];
		}
		if (in0 != (p1[0] < 0.5f)) {
			[wrong addObject:[NSString stringWithFormat:@"sample %d (x %.4g) %s over the left half", s, p1[0],
			    in0 ? "shaded" : "not shaded"]];
		}
		if (in0 && (p0[0] != p1[0] || p0[1] != p1[1])) {
			[wrong addObject:[NSString stringWithFormat:@"sample %d at %.4g,%.4g in the left half, %.4g,%.4g over the "
			    "whole", s, p0[0], p0[1], p1[0], p1[1]]];
		}
	}
	[t note:@"get_sample_position (* = shaded over the left half):%@", seen];
	[t note:@"fract([[position]]) per sample:%@; getDefaultSamplePositions:%@", at, dev];
	if (written0 == 0) {
		[wrong addObject:@"no sample shaded over the left half of the pixel"];
	}
	if (wrong.count != 0) {
		[t fail:@"%@", [wrong componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"4x: the %u samples left of x 0.5 and only they shaded over the pixel's left half, every position in [0, 1) "
	    "and the same in both passes", left_of_half];
}

#pragma mark W12: what a Unity game showed (build 34): a frame's cost, three of its fixes, a stress

/*
 * Yamanote Rush (a Unity game, 12-18..12-21) ran at 7-8 frames a second on the K40 port while every case of this tab
 * passed: the tab checked results and never what they cost, and had no case for what the game does. Its 4x MSAA scene
 * pass (673 x 1458, RG11B10Float + Depth32Float_Stencil8, ~100 draws) took ~108 ms: the port's translator laid all of a
 * shader's local arrays out as one scratch block -- Unity's HLSLcc writes every D3D indexable temporary as a
 * `float4 tmp[12]`, written by component and read at run-time indices, and one of the game's shaders has 19 of them --
 * which ir3 keeps in private memory, for every pixel, once it is over 256 bytes. With each array an array of its own
 * (metal_split_locals, on by default since 12-21) the same pass took ~43 ms. The same nights fixed stencil-only texture
 * views and 8- and 16-bit integer vertex formats read into floats, and met a command buffer the GPU did not finish.
 *
 * metal.perf.*: such a pass with our own shaders, written the way HLSLcc writes them (none of the game's): 100 tiles, a
 * draw each, cover the game's target once; PERF_FRAMES frames after one untimed, each its own command buffer, timed by
 * its GPUStartTime / GPUEndTime; the median judged against the gates below, as a time and as a ratio to a control pass
 * (the same draws, a flat colour, no MSAA) so that the GPU's clock does not decide it. Every pass's pixels are checked
 * against the arithmetic done here too, and each result says its times.
 */
#define PERF_W                  673u    /* the game's scene pass on the K40: 673 x 1458 */
#define PERF_H                  1458u
#define PERF_GRID               10u     /* 10 x 10 tiles, a draw each */
#define PERF_DRAWS              (PERF_GRID * PERF_GRID)
#define PERF_FRAMES             7       /* timed frames, after one that is not */

/*
 * THE GATES -- ms of GPU time, a frame's median; adjust them here. Set on 12-22, before any of these cases ran on the
 * phone, from the phone's numbers of 12-21: the game's 4x scene pass took ~43 ms (~108 ms with its arrays in scratch),
 * and a 1125 x 2436 pass of ~100 simple draws without MSAA ~3.5 ms -- so the control here (673 x 1458) should be 1-4
 * ms, and the game's whole scene was ~30x such a control (~80x broken). One layer of our shaders should cost far less
 * than the game's whole scene, so each gate sits above the game's healthy figure and below its broken one: generous.
 *
 * (build 35, 12-22, the K40 port's first runs of build 34, the same kernel either way) healthy (metal_split_locals on):
 * control 0.61 ms (1.82 at 4x), arrays 29.35 ms (25.07..42.71), tables 35.99 ms, toon 9.53 ms (15.7x the control);
 * broken (metal_split_locals=0, the arrays in scratch): arrays 558.45 ms -- 19x the healthy pass, 15.5x the tables,
 * ~930x the control. Build 34's 40x-the-control gate failed the HEALTHY pass (48x: the control is that cheap), so the
 * control ratio is now 150x; the others are about 2x the healthy figures, and still far below the broken ones.
 */
#define PERF_CONTROL_MAX_MS     3.0     /* metal.perf.control: 0.61 ms measured (build 34 had 14) */
#define PERF_ARRAYS_MAX_MS      60.0    /* metal.perf.arrays: 29 ms healthy, 558 ms broken */
#define PERF_ARRAYS_VS_CONTROL  150.0   /* ... and as a multiple of the control: 48x healthy, ~930x broken (34 had 40) */
#define PERF_ARRAYS_VS_TABLES   3.0     /* ... and of the same chain read from a constant buffer: 0.8x healthy, 15.5x broken */
#define PERF_TOON_MAX_MS        25.0    /* metal.perf.toon: 9.5 ms measured (34 had 90) */
#define PERF_TOON_VS_CONTROL    40.0    /* ... and as a multiple of the control: 15.7x measured (34 had 70) */
#define STRESS_SECONDS          30.0    /* metal.stress: how long it goes on (systemcheck://metal/stress?seconds=N) */
#define STRESS_SECONDS_MAX      1800.0  /* ... at most, asked for */
#define STRESS_SLOW_S           2.0     /* ... a command buffer longer than this from commit to completion fails it */
#define STRESS_IN_FLIGHT        3u      /* ... command buffers committed and not yet completed, at most */
#define MESH_COLS               400u    /* (build 52) metal.stress's dense mesh: 400 x 500 cells over the whole target */
#define MESH_ROWS               500u
#define MESH_DRAWS              6u      /* ... drawn 6 times a frame, back to front: 2.4 M triangles (the game: ~2.7 M) */
#define MESH_BAND_ROWS          125u    /* (build 54) ... in bands of 125 rows (126 x 401 vertices < 65536), 16-bit indices */
#define MESH_BANDS              (MESH_ROWS / MESH_BAND_ROWS)
#define MESH_HORIZON            2u      /* (build 54) ... and twice more squeezed into an 80-pixel band at y 800-880 */

static BOOL g_stress;                   /* the Stress button's run (systemcheck://metal/stress): metal.stress runs */
static double g_stress_seconds = STRESS_SECONDS;        /* ... this long (build 50: the URL's seconds=, for a hang) */
static double g_perf_control = -1;      /* metal.perf.control's median GPU ms in this run; < 0: none */

/*
 * The passes' shaders. perf_v: tile r[0] (x0 y0 x1 y1 in clip space) at depth r[1].x, uv 0..1 over it and px the same
 * in pixels (r[1].yz: its size). perf_flat: the control's colour. perf_arrays: HLSLcc's indexable temporaries -- 12
 * float4[12] filled with constants by component and 4 float[12] filled from buffer 0 (2,496 bytes of local arrays), then
 * a chain of 129 reads, each at an index the reads before it decided (perf_chain; k/16 entries, so every value is exact
 * and the answer is k/16 too: one wrong read and the pixel is another colour). perf_tables: the same chain read from
 * constant buffers instead of local arrays -- what the arrays should cost. perf_toon: a heavy toon-like shader -- 32
 * texture samples (11 with gradients, 4 plain, a ramp, a 4x4 PCF of shadow-map compares through a constexpr compare
 * sampler as HLSLcc writes it) and 25 dfdx/dfdy pairs (the gradients, a normal from the position's, an edge width); its
 * textures are each one colour and the shadow map one depth, so that every sample's value is known whatever lod and
 * filter the GPU takes.
 */
static NSString *const kPerfSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct PerfV { float4 pos [[position]]; float2 uv; float2 px; };\n"
"vertex PerfV perf_v(uint vid [[vertex_id]], constant float4 *r [[buffer(0)]]) {\n"
"    float2 u = float2(float(vid & 1u), float((vid >> 1) & 1u));\n"
"    PerfV o;\n"
"    o.pos = float4(select(r[0].xy, r[0].zw, u > 0.5), r[1].x, 1.0);\n"
"    o.uv = u;\n"
"    o.px = u * r[1].yz;\n"
"    return o;\n"
"}\n"
"struct PerfPre { float4 a; float4 b; uint4 flags; };\n"
"vertex PerfV perf_vp(uint vid [[vertex_id]], constant float4 *r [[buffer(0)]], constant PerfPre &p [[buffer(1)]]) {\n"
"    float2 u = float2(float(vid & 1u), float((vid >> 1) & 1u));\n"
"    float inv = 1.0 / (p.b.y - p.b.x);\n"
"    float s = p.a.y * p.a.w * p.b.z;\n"
"    float on = (p.flags.y & 0x40000000u) == 0u ? 1.0 : 0.5;\n"
"    PerfV o;\n"
"    o.pos = float4(select(r[0].xy, r[0].zw, u > 0.5), r[1].x * on * (s * inv), 1.0);\n"
"    o.uv = u;\n"
"    o.px = u * r[1].yz;\n"
"    return o;\n"
"}\n"
"fragment half4 perf_flat(constant float4 &c [[buffer(1)]]) { return half4(c); }\n"
"#define PERF_E(A, i, s) A[i].x = float(((s) * 7 + (i) * 5 + 1) % 16) * 0.0625; "
"A[i].y = float(((s) * 3 + (i) * 11 + 4) % 16) * 0.0625; A[i].z = float(((s) * 13 + (i) * 3 + 9) % 16) * 0.0625; "
"A[i].w = float(((s) * 5 + (i) * 9 + 14) % 16) * 0.0625;\n"
"#define PERF_FILL(A, s) PERF_E(A, 0, s) PERF_E(A, 1, s) PERF_E(A, 2, s) PERF_E(A, 3, s) PERF_E(A, 4, s) "
"PERF_E(A, 5, s) PERF_E(A, 6, s) PERF_E(A, 7, s) PERF_E(A, 8, s) PERF_E(A, 9, s) PERF_E(A, 10, s) PERF_E(A, 11, s)\n"
"#define PERF_NEXT h += 5u + 6u * (acc & 1u); h = h >= 12u ? h - 12u : h; h = h >= 12u ? h - 12u : h;\n"
"#define PERF_STEP(A, s) v = A[h]; acc = (acc + uint(v[((s) + j) & 3u] * 16.0)) & 15u; PERF_NEXT\n"
"#define PERF_STEPR(R) acc = (acc + uint(R[h] * 16.0)) & 15u; PERF_NEXT\n"
"#define PERF_STEPT(s) v = tab[(s) * 12u + h]; acc = (acc + uint(v[((s) + j) & 3u] * 16.0)) & 15u; PERF_NEXT\n"
"#define PERF_STEPK(s) acc = (acc + uint(k[(s) * 12u + h] * 16.0)) & 15u; PERF_NEXT\n"
"fragment half4 perf_arrays(PerfV in [[stage_in]], constant float *k [[buffer(0)]],\n"
"    constant uint &draw [[buffer(1)]]) {\n"
"    float4 T0[12], T1[12], T2[12], T3[12], T4[12], T5[12], T6[12], T7[12], T8[12], T9[12], T10[12], T11[12];\n"
"    float R0[12], R1[12], R2[12], R3[12];\n"
"    PERF_FILL(T0, 0) PERF_FILL(T1, 1) PERF_FILL(T2, 2) PERF_FILL(T3, 3) PERF_FILL(T4, 4) PERF_FILL(T5, 5)\n"
"    PERF_FILL(T6, 6) PERF_FILL(T7, 7) PERF_FILL(T8, 8) PERF_FILL(T9, 9) PERF_FILL(T10, 10) PERF_FILL(T11, 11)\n"
"    for (uint i = 0; i < 12u; i++) {\n"
"        R0[i] = k[i]; R1[i] = k[12u + i]; R2[i] = k[24u + i]; R3[i] = k[36u + i];\n"
"    }\n"
"    uint2 p = uint2(in.pos.xy);\n"
"    uint h = (p.x * 5u + p.y * 3u + draw * 7u) % 12u, acc = (p.x + p.y * 7u + draw) & 15u;\n"
"    float4 v;\n"
"    for (uint j = 0; j < 8u; j++) {\n"
"        PERF_STEP(T0, 0) PERF_STEP(T1, 1) PERF_STEP(T2, 2) PERF_STEP(T3, 3) PERF_STEP(T4, 4) PERF_STEP(T5, 5)\n"
"        PERF_STEP(T6, 6) PERF_STEP(T7, 7) PERF_STEP(T8, 8) PERF_STEP(T9, 9) PERF_STEP(T10, 10) PERF_STEP(T11, 11)\n"
"        PERF_STEPR(R0) PERF_STEPR(R1) PERF_STEPR(R2) PERF_STEPR(R3)\n"
"    }\n"
"    return half4(half(float(acc) * 0.0625), half(float(h) * 0.0625), half(R2[h]), half(1.0));\n"
"}\n"
"fragment half4 perf_tables(PerfV in [[stage_in]], constant float *k [[buffer(0)]],\n"
"    constant uint &draw [[buffer(1)]], constant float4 *tab [[buffer(2)]]) {\n"
"    uint2 p = uint2(in.pos.xy);\n"
"    uint h = (p.x * 5u + p.y * 3u + draw * 7u) % 12u, acc = (p.x + p.y * 7u + draw) & 15u;\n"
"    float4 v;\n"
"    for (uint j = 0; j < 8u; j++) {\n"
"        PERF_STEPT(0) PERF_STEPT(1) PERF_STEPT(2) PERF_STEPT(3) PERF_STEPT(4) PERF_STEPT(5)\n"
"        PERF_STEPT(6) PERF_STEPT(7) PERF_STEPT(8) PERF_STEPT(9) PERF_STEPT(10) PERF_STEPT(11)\n"
"        PERF_STEPK(0) PERF_STEPK(1) PERF_STEPK(2) PERF_STEPK(3)\n"
"    }\n"
"    return half4(half(float(acc) * 0.0625), half(float(h) * 0.0625), half(k[24u + h]), half(1.0));\n"
"}\n"
"#define TOON_G(T, n, a, b) { float2 q = uv * float2(a, b) + float2(0.1 * n, 0.07 * n); "
"acc += T.sample(s, q, gradient2d(dfdx(q), dfdy(q))); }\n"
"#define TOON_E(a, b) { float e = px.x * a + px.y * b; edge += abs(dfdx(e)) + abs(dfdy(e)); }\n"
"fragment half4 perf_toon(PerfV in [[stage_in]], texture2d<float> t0 [[texture(0)]],\n"
"    texture2d<float> t1 [[texture(1)]], texture2d<float> t2 [[texture(2)]], texture2d<float> t3 [[texture(3)]],\n"
"    texture2d<float> ramp [[texture(4)]], depth2d<float> shadow [[texture(5)]], sampler s [[sampler(0)]],\n"
"    constant float4 &tint [[buffer(1)]]) {\n"
"    constexpr sampler cmp(coord::normalized, filter::linear, address::clamp_to_edge, compare_func::less);\n"
"    float2 uv = in.uv, px = in.px;\n"
"    float4 acc = float4(0.0);\n"
"    TOON_G(t0, 0, 1.0, 1.0) TOON_G(t1, 1, 2.0, 1.0) TOON_G(t2, 2, 1.0, 2.0) TOON_G(t3, 3, 3.0, 3.0)\n"
"    TOON_G(t0, 4, 0.5, 0.5) TOON_G(t1, 5, 4.0, 2.0) TOON_G(t2, 6, 2.0, 4.0) TOON_G(t3, 7, 1.5, 1.5)\n"
"    TOON_G(t0, 8, 6.0, 6.0) TOON_G(t1, 9, 0.25, 1.0) TOON_G(t2, 10, 1.0, 0.25)\n"
"    acc += t0.sample(s, uv * 1.7);\n"
"    acc += t1.sample(s, uv * 2.3);\n"
"    acc += t2.sample(s, uv * 0.9);\n"
"    acc += t3.sample(s, uv * 3.1);\n"
"    float3 base = acc.rgb * (1.0 / 15.0);\n"
"    float3 wp = float3(px, px.x * 0.5 + px.y * 0.25);\n"
"    float nz = abs(normalize(cross(dfdx(wp), dfdy(wp))).z);\n"
"    float edge = 0.0;\n"
"    TOON_E(1.0, 0.0) TOON_E(0.0, 1.0) TOON_E(0.5, 0.5) TOON_E(2.0, 1.0) TOON_E(1.0, 2.0) TOON_E(0.25, 0.75)\n"
"    TOON_E(3.0, 0.0) TOON_E(0.0, 3.0) TOON_E(1.0, 1.0) TOON_E(0.5, 2.0) TOON_E(2.0, 0.5) TOON_E(1.5, 1.5)\n"
"    TOON_E(0.75, 0.25)\n"
"    float aa = edge * (1.0 / 27.0);\n"
"    float lit = 0.0;\n"
"    for (int i = 0; i < 4; i++) {\n"
"        for (int j = 0; j < 4; j++) {\n"
"            lit += shadow.sample_compare(cmp, uv * 0.5 + float2(float(i), float(j)) * (1.0 / 512.0), tint.w);\n"
"        }\n"
"    }\n"
"    lit *= 0.0625;\n"
"    float rampv = ramp.sample(s, float2(nz * lit, 0.5)).r;\n"
"    float3 colour = base * (0.5 + 0.5 * lit) * nz * aa * rampv + tint.rgb;\n"
"    return half4(half3(colour), half(1.0));\n"
"}\n";

/*
 * (Build 52) metal.stress's dense mesh, a library of its own (a compile failure here leaves the other perf cases be):
 * a (MESH_COLS + 1) x (MESH_ROWS + 1) grid of vertices over the whole target, each with what a Unity mesh's vertex
 * has -- position float3, normal float3, tangent float4, two UV sets float2, a colour of four normalized bytes --
 * fetched by the vertex descriptor (the K40 port's hang maps of Yamanote Rush both have the vertex fetch stalled
 * handing such attributes to the shader processors; the tile draws' perf_v reads none). mesh_v puts it at depth m.z
 * (+-0.01 of a wave of phase m.w) and hands on 7 float4 varyings, as many as the game's scene shaders read; mesh_f
 * reads every one of them (interpolated) and 4 texture samples. Its triangles are ~2.5 pixels each.
 * (Build 54) y is scaled by m.x and moved by m.y: 1 and 0 for the whole target; the horizon layers squeeze the whole
 * mesh into 80 pixels (sub-pixel triangles, most covering no sample -- distant geometry, where the game hangs).
 */
typedef struct {
	float pos[3], nrm[3], tan[4], uv0[2], uv1[2];
	uint8_t col[4];
} MeshVertex;                           /* 60 bytes */

static NSString *const kMeshSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct MeshIn {\n"
"    float3 pos [[attribute(0)]];\n"
"    float3 nrm [[attribute(1)]];\n"
"    float4 tan [[attribute(2)]];\n"
"    float2 uv0 [[attribute(3)]];\n"
"    float2 uv1 [[attribute(4)]];\n"
"    float4 col [[attribute(5)]];\n"
"};\n"
"struct MeshV {\n"
"    float4 pos [[position]];\n"
"    float4 v0; float4 v1; float4 v2; float4 v3; float4 v4; float4 v5; float4 v6;\n"
"};\n"
"vertex MeshV mesh_v(MeshIn v [[stage_in]], constant float4 &m [[buffer(1)]]) {\n"
"    float2 uv = v.uv0;\n"
"    float w = sin(uv.x * 37.0 + m.w) * cos(uv.y * 23.0 - m.w);\n"
"    MeshV o;\n"
"    o.pos = float4(v.pos.x, v.pos.y * m.x + m.y, m.z + 0.01 * w + v.pos.z, 1.0);\n"
"    o.v0 = float4(uv, v.uv1);\n"
"    o.v1 = float4(v.nrm, w);\n"
"    o.v2 = v.tan;\n"
"    o.v3 = v.col;\n"
"    o.v4 = float4(fract(uv * 11.0), fract(v.uv1 * 13.0));\n"
"    o.v5 = float4(uv.x * uv.y, uv.x - uv.y, w * w, 0.75);\n"
"    o.v6 = float4(m.z, m.w * 0.01, uv.x + uv.y, 1.0 - uv.x);\n"
"    return o;\n"
"}\n"
"fragment half4 mesh_f(MeshV in [[stage_in]], texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],\n"
"    sampler s [[sampler(0)]]) {\n"
"    float4 a = in.v0 * in.v1 + in.v2 * in.v3 - in.v4 * in.v5 + in.v6;\n"
"    a += t0.sample(s, in.v0.xy + in.v4.zw * 0.01) * in.v2;\n"
"    a += t1.sample(s, in.v3.xy) * in.v5;\n"
"    a += t0.sample(s, in.v6.zw) * in.v1;\n"
"    a += t1.sample(s, in.v2.xy * 0.5 + 0.5);\n"
"    return half4(half3(saturate(a.rgb * 0.125)), half(1.0));\n"
"}\n";

/*
 * (Build 61) metal.stress's other program for the turn layers: another VERTEX program with fewer varyings -- mesh_v2
 * hands on 2 float4 (the game's short draws have vertex shaders of 2-14 instrlen units and few varyings), mesh_f2 reads
 * them. On the K40 port (2026-12-24) the game's GPU hang stopped with a wait for idle before every draw whose program
 * changes: the deadlock needs two draws of different programs in flight. Build 55's turns changed only the fragment
 * program (mesh_big and the layer's short shader share mesh_v and its 7 varyings); mesh_v2's change the vertex program
 * and the varying layout too, as the game's do.
 */
static NSString *const kMeshSwapSource = @
"struct MeshV2 {\n"
"    float4 pos [[position]];\n"
"    float4 c0; float4 c1;\n"
"};\n"
"vertex MeshV2 mesh_v2(MeshIn v [[stage_in]], constant float4 &m [[buffer(1)]]) {\n"
"    MeshV2 o;\n"
"    o.pos = float4(v.pos.x, v.pos.y * m.x + m.y, m.z + v.pos.z, 1.0);\n"
"    o.c0 = v.col;\n"
"    o.c1 = float4(v.uv0, v.uv1);\n"
"    return o;\n"
"}\n"
"fragment half4 mesh_f2(MeshV2 in [[stage_in]]) {\n"
"    return half4(half3(saturate(in.c0.rgb * 0.5 + in.c1.xyz * 0.25)), half(1.0));\n"
"}\n";

/*
 * (Build 53) The dense mesh's HEAVY fragment shaders, mesh_h<N>: N float4 values made from the 7 varyings, every one
 * needed again after their common maximum is known -- so all N stay in registers at once, with the varyings, until
 * then: a register footprint of roughly N + 9 vec4. Why: in the K40 port's capture of Yamanote Rush's hang, the scene
 * shader ran 128 threads wide with a 32-vec4 footprint -- 2 x 32 = the Adreno 650's whole register file (64) -- while
 * one vertex wave, waiting for room in the VPC, held part of it; the VPC waited for fragment waves to take their
 * varyings, and no fragment wave could start (12-23). All four components of every value reach the colour (r.w is
 * folded into it), so none is dropped. N = 18, 20, 22, 24 -> ~27..33: around the edge where a 128-wide
 * wave no longer leaves room for a vertex wave of the mesh's (8 vec4: position + 7 varyings). Generated text, so each
 * N is written once here.
 */
#define MESH_HEAVY_FIRST        18u
#define MESH_HEAVY_STEP         2u
#define MESH_HEAVY_KINDS        4u

static NSString *
mesh_heavy_source(void)
{
	NSMutableString *s = [NSMutableString string];

	for (unsigned k = 0; k < MESH_HEAVY_KINDS; k++) {
		const unsigned n = MESH_HEAVY_FIRST + MESH_HEAVY_STEP * k;

		[s appendFormat:@"fragment half4 mesh_h%u(MeshV in [[stage_in]]) {\n", n];
		for (unsigned i = 0; i < n; i++) {
			[s appendFormat:@"    float4 a%u = fract(in.v%u * %.3f + in.v%u.wzyx * %.3f);\n", i, i % 7, 1.0 + 0.37 * i,
			    (i + 3) % 7, 0.5 + 0.11 * i];
		}
		[s appendString:@"    float4 m = a0;\n"];
		for (unsigned i = 1; i < n; i++) {
			[s appendFormat:@"    m = max(m, a%u);\n", i];
		}
		[s appendString:@"    float4 r = float4(0.0);\n"];
		for (unsigned i = 0; i < n; i++) {
			[s appendFormat:@"    r += max(a%u - m * 0.5, float4(0.0)) * %.3f;\n", i, 0.25 + 0.03 * i];
		}
		/* (r.w folded in: every component of every value stays needed) */
		[s appendFormat:@"    return half4(half3(saturate((r.rgb + r.www) * %.4f)), half(1.0));\n}\n", 0.5 / n];
	}
	return s;
}

/*
 * (Build 55) mesh_big: a fragment shader as LONG as the game's scene shader. In the K40 port's capture of Yamanote Rush's
 * hang, YR/Toon is SP_FS_INSTRLEN 0x1cb (459 units of 16: ~7,300 instructions, a branch stack of 3) -- far more than the
 * Adreno 650's instruction cache holds (Mesa: 127 units) -- drawn among pipelines whose fragment shaders are 12-81 units;
 * at every hang one wave sits "executable" with no ALU working and nothing it waits on, as a wave whose next instruction
 * never arrives would. Mesa works around such a fetch for compute (the fetch bounds-checked against the other register
 * context's SP_FS_INSTRLEN); nothing does for draws. Every shader here was short until now. mesh_big: MESH_BIG_BLOCKS
 * if/else blocks over MESH_BIG_ACC float4 values, MESH_BIG_STEPS steps a side (the condition differs pixel to pixel, so
 * the branches are real and their targets far apart), a nested if in each, a texture sample every 4 blocks: ~9,000 (ir3
 * on the K40 port, 12-23: 9,080; YR/Toon 8,487 by the same count)
 * instructions in the binary. Drawn in turn with a short one, draw by draw (MESH_TURN_SPLIT draws a band: the two
 * register contexts hold a long and a short fragment shader, as the game's do). Generated text.
 */
#define MESH_BIG_BLOCKS         28u
#define MESH_BIG_STEPS          8u
#define MESH_BIG_ACC            16u
#define MESH_TURN_SPLIT         32u     /* a band of a layer with mesh_big: 32 draws of 9,375 indices, long and short in turn
                                           (16 of 18,750 until build 62) */

static NSString *
mesh_big_source(void)
{
	NSMutableString *s = [NSMutableString string];
	unsigned step = 0;

	[s appendString:@"fragment half4 mesh_big(MeshV in [[stage_in]], texture2d<float> t0 [[texture(0)]],\n"
	    "    texture2d<float> t1 [[texture(1)]], sampler s [[sampler(0)]]) {\n"];
	for (unsigned i = 0; i < MESH_BIG_ACC; i++) {
		[s appendFormat:@"    float4 a%u = in.v%u * %.3f + in.v%u.wzyx * %.3f;\n", i, i % 7, 1.0 + 0.13 * i, (i + 2) % 7,
		    0.3 + 0.07 * i];
	}
	for (unsigned b = 0; b < MESH_BIG_BLOCKS; b++) {
		const unsigned c = (b * 5) % MESH_BIG_ACC;

		[s appendFormat:@"    if (fract(a%u.%c * 3.7) > 0.5) {\n", c, "xyzw"[b % 4]];
		for (unsigned side = 0; side < 2; side++) {
			for (unsigned k = 0; k < MESH_BIG_STEPS; k++, step++) {
				const unsigned d = (c + 1 + k + side * 3) % MESH_BIG_ACC, e = (d + 7) % MESH_BIG_ACC;

				[s appendFormat:@"        a%u = fract(a%u * %.4f + a%u.yzwx * %.4f);\n", d, d, 1.1 + 0.0137 * step, e,
				    0.7 + 0.0091 * step];
				if (side == 0 && k == MESH_BIG_STEPS / 2) {
					/* (a nested branch: a stack of 2, its own far target) */
					const unsigned f = (d + 3) % MESH_BIG_ACC;

					[s appendFormat:@"        if (a%u.%c < 0.3) {\n", f, "wzyx"[b % 4]];
					[s appendFormat:@"            a%u = fract(a%u * %.4f + a%u.zwxy * %.4f);\n", f, f, 1.3 + 0.011 * step,
					    e, 0.6 + 0.007 * step];
					[s appendFormat:@"            a%u = fract(a%u * %.4f + a%u.wxyz * %.4f);\n", e, e, 1.7 + 0.013 * step,
					    f, 0.4 + 0.005 * step];
					[s appendString:@"        }\n"];
				}
			}
			if (side == 0) {
				[s appendString:@"    } else {\n"];
			}
		}
		[s appendString:@"    }\n"];
		if (b % 4 == 3) {
			[s appendFormat:@"    a%u += t%u.sample(s, a%u.xy) * 0.25;\n", (c + 2) % MESH_BIG_ACC, (b / 4) % 2,
			    (c + 3) % MESH_BIG_ACC];
		}
	}
	[s appendString:@"    float4 r = a0"];
	for (unsigned i = 1; i < MESH_BIG_ACC; i++) {
		[s appendFormat:@" + a%u", i];
	}
	[s appendFormat:@";\n    return half4(half3(saturate((r.rgb + r.www) * %.4f)), half(1.0));\n}\n", 0.5 / MESH_BIG_ACC];
	return s;
}

/* a pass's times, in ms: the GPU's median, smallest and largest over the timed frames, and the wall's median (from the
   commit to the wait's end) */
typedef struct {
	double median, low, high, wall;
	BOOL wall_only;                 /* the buffers gave no GPU times: the wall's instead */
} PerfTimes;

static int
perf_order(const void *a, const void *b)
{
	double x = *(const double *)a, y = *(const double *)b;

	return x < y ? -1 : x > y ? 1 : 0;
}

/* the median of n values (sorted in place) */
static double
perf_median(double *v, int n)
{
	qsort(v, (size_t)n, sizeof(*v), perf_order);
	return n % 2 != 0 ? v[n / 2] : (v[n / 2 - 1] + v[n / 2]) / 2;
}

static NSString *
perf_text(const PerfTimes *p)
{
	return [NSString stringWithFormat:@"%.2f ms (%.2f..%.2f, wall %.2f)%s", p->median, p->low, p->high, p->wall,
	    p->wall_only ? " [no GPU times: the wall's]" : ""];
}

/* tile d: its pixels [x0, x1) x [y0, y1), rows from the top -- on pixel edges, so that every sample of a pixel is in
   one tile and the resolve is that tile's value */
static void
perf_tile(unsigned d, unsigned *x0, unsigned *y0, unsigned *x1, unsigned *y1)
{
	unsigned gx = d % PERF_GRID, gy = d / PERF_GRID;

	*x0 = gx * PERF_W / PERF_GRID;
	*x1 = (gx + 1) * PERF_W / PERF_GRID;
	*y0 = gy * PERF_H / PERF_GRID;
	*y1 = (gy + 1) * PERF_H / PERF_GRID;
}

/* perf_v's buffer 0 for tile d: its rectangle in clip space (y up), its depth, its size in pixels */
static void
perf_rect(unsigned d, float r[8])
{
	unsigned x0, y0, x1, y1;

	perf_tile(d, &x0, &y0, &x1, &y1);
	r[0] = (float)((double)x0 / PERF_W * 2 - 1);
	r[1] = (float)(1 - (double)y1 / PERF_H * 2);
	r[2] = (float)((double)x1 / PERF_W * 2 - 1);
	r[3] = (float)(1 - (double)y0 / PERF_H * 2);
	r[4] = 0.1f + 0.008f * (float)d;
	r[5] = (float)(x1 - x0);
	r[6] = (float)(y1 - y0);
	r[7] = 0;
}

/* the shaders, compiled once -- or nil with SKIP (no device, no 4x) or FAIL said */
static id<MTLLibrary>
perf_library(MetalTest *t)
{
	static id<MTLLibrary> lib;
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return nil;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples"];
		return nil;
	}
	if (lib == nil && (lib = [g_device newLibraryWithSource:kPerfSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
	}
	return lib;
}

/* perf_v and a fragment function of kPerfSource over the game's formats, 4x or not (labelled with the function's name:
   the port's driver names the pipelines of a command buffer the GPU did not finish) */
static id<MTLRenderPipelineState>
perf_pipeline_with(id<MTLLibrary> lib, NSString *vertex, NSString *fragment, BOOL msaa, NSString **problem)
{
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> pipe;
	NSError *error = nil;

	p.label = fragment;
	p.vertexFunction = [lib newFunctionWithName:vertex];
	p.fragmentFunction = [lib newFunctionWithName:fragment];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.rasterSampleCount = msaa ? 4 : 1;
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		*problem = [NSString stringWithFormat:@"the %@ pipeline%s was refused: %@", fragment, msaa ? " (4x)" : "",
		    error.localizedDescription ?: @"nil, no error"];
	}
	return pipe;
}

static id<MTLRenderPipelineState>
perf_pipeline(id<MTLLibrary> lib, NSString *fragment, BOOL msaa, NSString **problem)
{
	return perf_pipeline_with(lib, @"perf_v", fragment, msaa, problem);
}

/* a game's scene state: the depth test Less with writes, the stencil written with each draw's reference */
static id<MTLDepthStencilState>
perf_depth_state(void)
{
	MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];

	d.depthCompareFunction = MTLCompareFunctionLess;
	d.depthWriteEnabled = YES;
	d.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
	d.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
	d.backFaceStencil = d.frontFaceStencil;
	return [g_device newDepthStencilStateWithDescriptor:d];
}

/*
 * A pass over the game's targets: RG11B10Float colour and Depth32Float_Stencil8, both 4x and the colour resolved into a
 * one-sample RG11B10Float (msaa), or both one-sample; cleared, depth and stencil not stored (as a game's are). *readable:
 * the texture read back afterwards. nil when a texture could not be made.
 */
static MTLRenderPassDescriptor *
perf_pass(BOOL msaa, id<MTLTexture> *readable)
{
	MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float
	    width:PERF_W height:PERF_H mipmapped:NO];
	MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
	    MTLPixelFormatDepth32Float_Stencil8 width:PERF_W height:PERF_H mipmapped:NO];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
	id<MTLTexture> colour, samples = nil, depth;

	cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	cd.storageMode = MTLStorageModeShared;
	colour = [g_device newTextureWithDescriptor:cd];
	if (msaa) {
		cd.textureType = MTLTextureType2DMultisample;
		cd.sampleCount = 4;
		cd.usage = MTLTextureUsageRenderTarget;
		cd.storageMode = MTLStorageModePrivate;
		samples = [g_device newTextureWithDescriptor:cd];
		zd.textureType = MTLTextureType2DMultisample;
		zd.sampleCount = 4;
	}
	zd.usage = MTLTextureUsageRenderTarget;
	zd.storageMode = MTLStorageModePrivate;
	depth = [g_device newTextureWithDescriptor:zd];
	if (colour == nil || depth == nil || (msaa && samples == nil)) {
		return nil;
	}
	pass.colorAttachments[0].texture = msaa ? samples : colour;
	pass.colorAttachments[0].resolveTexture = msaa ? colour : nil;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
	pass.colorAttachments[0].storeAction = msaa ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
	pass.depthAttachment.texture = depth;
	pass.depthAttachment.loadAction = MTLLoadActionClear;
	pass.depthAttachment.clearDepth = 1.0;
	pass.depthAttachment.storeAction = MTLStoreActionDontCare;
	pass.stencilAttachment.texture = depth;
	pass.stencilAttachment.loadAction = MTLLoadActionClear;
	pass.stencilAttachment.clearStencil = 0;
	pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
	*readable = colour;
	return pass;
}

/* a frame's draws: the tiles in order, each with its rectangle and its stencil reference; `draw` binds what tile d has
   of its own (and its pipeline, where pipe is nil) */
static void
perf_draws(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> pipe, id<MTLDepthStencilState> ds,
    void (^draw)(id<MTLRenderCommandEncoder>, unsigned))
{
	if (pipe != nil) {
		[e setRenderPipelineState:pipe];
	}
	[e setDepthStencilState:ds];
	for (unsigned d = 0; d < PERF_DRAWS; d++) {
		float r[8];

		perf_rect(d, r);
		[e setVertexBytes:r length:sizeof(r) atIndex:0];
		[e setStencilReferenceValue:d & 0xff];
		if (draw != nil) {
			draw(e, d);
		}
		[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
	}
}

/* PERF_FRAMES + 1 frames of a pass, each its own command buffer, committed and waited for, the first not timed (the
   pipeline's first use); `setup` binds what the draws share. NO, and why, when a frame failed. */
static BOOL
perf_time(id<MTLCommandQueue> queue, MTLRenderPassDescriptor *pass, id<MTLRenderPipelineState> pipe,
    id<MTLDepthStencilState> ds, void (^setup)(id<MTLRenderCommandEncoder>),
    void (^draw)(id<MTLRenderCommandEncoder>, unsigned), PerfTimes *times, NSString **problem)
{
	double gpu[PERF_FRAMES], wall[PERF_FRAMES];

	memset(times, 0, sizeof(*times));
	for (int f = -1; f < PERF_FRAMES; f++) {
		@autoreleasepool {
			id<MTLCommandBuffer> b = [queue commandBuffer];
			id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:pass];
			CFTimeInterval began, ended;

			if (e == nil) {
				*problem = @"no render encoder";
				return NO;
			}
			if (setup != nil) {
				setup(e);
			}
			perf_draws(e, pipe, ds, draw);
			[e endEncoding];
			began = CACurrentMediaTime();
			[b commit];
			[b waitUntilCompleted];
			ended = CACurrentMediaTime();
			if (b.status != MTLCommandBufferStatusCompleted) {
				*problem = [NSString stringWithFormat:@"frame %d: the command buffer ended with status %ld%@", f + 2,
				    (long)b.status, b.error != nil ? [NSString stringWithFormat:@": %@", b.error.localizedDescription] :
				    @""];
				return NO;
			}
			if (f >= 0) {
				wall[f] = (ended - began) * 1000;
				gpu[f] = (b.GPUEndTime - b.GPUStartTime) * 1000;
				if (!(gpu[f] > 0)) {
					times->wall_only = YES;
				}
			}
		}
	}
	if (times->wall_only) {
		memcpy(gpu, wall, sizeof(gpu));
	}
	times->low = times->high = gpu[0];
	for (int f = 1; f < PERF_FRAMES; f++) {
		times->low = fmin(times->low, gpu[f]);
		times->high = fmax(times->high, gpu[f]);
	}
	times->median = perf_median(gpu, PERF_FRAMES);
	times->wall = perf_median(wall, PERF_FRAMES);
	return YES;
}

/* one of RG11B10Float's unsigned small floats: 5 bits of exponent over `bits` of mantissa */
static float
small_float(unsigned v, unsigned bits)
{
	unsigned e = v >> bits, m = v & ((1u << bits) - 1);

	if (e == 31) {
		return m != 0 ? NAN : INFINITY;
	}
	return e == 0 ? ldexpf((float)m, -14 - (int)bits) : ldexpf((float)(m | 1u << bits), (int)e - 15 - (int)bits);
}

/*
 * The pass's RG11B10Float target read back, every pixel against want(x, y, tile, rgb): within rel of the value plus
 * abs. The number of pixels wrong; the first's text in *first.
 */
static unsigned
perf_check(id<MTLTexture> tex, void (^want)(unsigned x, unsigned y, unsigned d, double *rgb), double rel,
    double abs_tol, NSString **first)
{
	static unsigned short col[PERF_W], row[PERF_H];
	NSMutableData *data = [NSMutableData dataWithLength:PERF_W * PERF_H * 4];
	unsigned wrong = 0;

	[tex getBytes:data.mutableBytes bytesPerRow:PERF_W * 4 fromRegion:MTLRegionMake2D(0, 0, PERF_W, PERF_H)
	    mipmapLevel:0];
	for (unsigned g = 0; g < PERF_GRID; g++) {
		unsigned x0, y0, x1, y1;

		perf_tile(g, &x0, &y0, &x1, &y1);
		for (unsigned x = x0; x < x1; x++) {
			col[x] = (unsigned short)g;
		}
		perf_tile(g * PERF_GRID, &x0, &y0, &x1, &y1);
		for (unsigned y = y0; y < y1; y++) {
			row[y] = (unsigned short)g;
		}
	}
	const uint32_t *px = data.bytes;

	for (unsigned y = 0; y < PERF_H; y++) {
		for (unsigned x = 0; x < PERF_W; x++) {
			uint32_t p = px[y * PERF_W + x];
			float got[3] = { small_float(p & 0x7ff, 6), small_float(p >> 11 & 0x7ff, 6), small_float(p >> 22, 5) };
			unsigned d = row[y] * PERF_GRID + col[x];
			double w[3];

			want(x, y, d, w);
			if (fabs(got[0] - w[0]) <= w[0] * rel + abs_tol && fabs(got[1] - w[1]) <= w[1] * rel + abs_tol &&
			    fabs(got[2] - w[2]) <= w[2] * rel + abs_tol) {
				continue;
			}
			if (wrong++ == 0) {
				*first = [NSString stringWithFormat:@"(%u,%u), tile %u: R G B %.4g %.4g %.4g, not %.4g %.4g %.4g", x, y,
				    d, got[0], got[1], got[2], w[0], w[1], w[2]];
			}
		}
	}
	return wrong;
}

/* the control's colour for tile d: k/16 in each channel, exact in RG11B10Float */
static void
perf_flat_colour(unsigned d, float c[4])
{
	c[0] = (float)(d % PERF_GRID) / 16;
	c[1] = (float)(d / PERF_GRID) / 16;
	c[2] = (float)(d * 3 % 16) / 16;
	c[3] = 1;
}

/*
 * metal.perf.control: the 100 draws with perf_flat, no MSAA -- the time the heavy passes are measured against -- and
 * at 4x for comparison (a note, not a gate). Every pixel its tile's colour, exactly. FAIL over PERF_CONTROL_MAX_MS.
 */
static void
test_metal_perf_control(MetalTest *t)
{
	id<MTLLibrary> lib;
	NSString *problem = nil, *first = nil, *first4 = nil;
	PerfTimes one, four;
	id<MTLTexture> out1 = nil, out4 = nil;
	unsigned wrong1, wrong4;
	void (^flat)(id<MTLRenderCommandEncoder>, unsigned) = ^(id<MTLRenderCommandEncoder> e, unsigned d) {
		float c[4];

		perf_flat_colour(d, c);
		[e setFragmentBytes:c length:sizeof(c) atIndex:1];
	};
	void (^want)(unsigned, unsigned, unsigned, double *) = ^(unsigned x, unsigned y, unsigned d, double *rgb) {
		float c[4];

		perf_flat_colour(d, c);
		rgb[0] = c[0], rgb[1] = c[1], rgb[2] = c[2];
	};

	g_perf_control = -1;
	if ((lib = perf_library(t)) == nil) {
		return;
	}
	id<MTLRenderPipelineState> flat1 = perf_pipeline(lib, @"perf_flat", NO, &problem);
	id<MTLRenderPipelineState> flat4 = flat1 != nil ? perf_pipeline(lib, @"perf_flat", YES, &problem) : nil;
	MTLRenderPassDescriptor *pass1 = perf_pass(NO, &out1), *pass4 = perf_pass(YES, &out4);
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLDepthStencilState> ds = perf_depth_state();

	if (flat4 == nil) {
		[t fail:@"%@", problem];
		return;
	}
	if (pass1 == nil || pass4 == nil) {
		[t fail:@"no %ux%u RG11B10Float and Depth32Float_Stencil8 targets%s", PERF_W, PERF_H, pass1 != nil ? " at 4x" :
		    ""];
		return;
	}
	if (!perf_time(queue, pass1, flat1, ds, nil, flat, &one, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	g_perf_control = one.median;
	if (!perf_time(queue, pass4, flat4, ds, nil, flat, &four, &problem)) {
		[t fail:@"the control %@; at 4x: %@", perf_text(&one), problem];
		return;
	}
	[t note:@"the same draws at 4x MSAA, resolved: %@ = %.1fx the control (not a gate)", perf_text(&four),
	    four.median / one.median];
	wrong1 = perf_check(out1, want, 0, 1e-6, &first);
	wrong4 = perf_check(out4, want, 0, 1e-6, &first4);
	if (wrong1 != 0 || wrong4 != 0) {
		[t fail:@"%u (no MSAA) and %u (4x, resolved) of %u pixels not their tile's colour, the first %@; the control "
		    "took %@", wrong1, wrong4, PERF_W * PERF_H, wrong1 != 0 ? first : first4, perf_text(&one)];
		return;
	}
	if (one.median > PERF_CONTROL_MAX_MS) {
		[t fail:@"100 flat draws over %ux%u took %@ of GPU time a frame: over the gate's %.0f ms", PERF_W, PERF_H,
		    perf_text(&one), PERF_CONTROL_MAX_MS];
		return;
	}
	[t pass:@"100 flat draws over %ux%u (RG11B10Float + Depth32Float_Stencil8, no MSAA): GPU %@ a frame, the median of "
	    "%d (gate %.0f ms); every pixel right, and at 4x (%.2f ms)", PERF_W, PERF_H, perf_text(&one), PERF_FRAMES,
	    PERF_CONTROL_MAX_MS, four.median];
}

/* perf_arrays' constant tables: entry i of table s, component c -- k (the value is k/16), PERF_E's arithmetic */
static unsigned
perf_entry(unsigned s, unsigned i, unsigned c)
{
	static const unsigned m[4][3] = { { 7, 5, 1 }, { 3, 11, 4 }, { 13, 3, 9 }, { 5, 9, 14 } };

	return (s * m[c][0] + i * m[c][1] + m[c][2]) % 16;
}

/* the four arrays perf_arrays fills from buffer 0: k (the value k/16), a fixed sequence (xorshift32) */
static void
perf_runtime(unsigned n[48])
{
	uint32_t x = 0x2545f491u;

	for (unsigned i = 0; i < 48; i++) {
		x ^= x << 13;
		x ^= x >> 17;
		x ^= x << 5;
		n[i] = x % 16;
	}
}

/*
 * perf_arrays' (and perf_tables') answer for a pixel whose chain starts at index h with the sum acc: its R G B, each
 * k/16. Each step adds the entry read to the sum (modulo 16) and moves the index by 5 or 11 as the sum's low bit says:
 * a step can be undone, so two different states never become one -- one wrong read and the pixel's (sum, index), its
 * R and G, are wrong for good.
 */
static void
perf_chain(const unsigned n[48], unsigned h, unsigned acc, unsigned rgb[3])
{
	for (unsigned j = 0; j < 8; j++) {
		for (unsigned s = 0; s < 16; s++) {
			acc = (acc + (s < 12 ? perf_entry(s, h, (s + j) & 3) : n[(s - 12) * 12 + h])) & 15;
			h = (h + 5 + 6 * (acc & 1)) % 12;
		}
	}
	rgb[0] = acc;
	rgb[1] = h;
	rgb[2] = n[24 + h];
}

/*
 * metal.perf.arrays: the 100 draws at 4x with perf_arrays -- Unity's indexable temporaries, the shape that cost the game
 * 65 ms a frame -- and with perf_tables, the same chain from constant buffers. Every pixel exactly its answer, both
 * ways. FAIL over PERF_ARRAYS_MAX_MS, over PERF_ARRAYS_VS_CONTROL times the control, or over PERF_ARRAYS_VS_TABLES times
 * the constant buffers' pass: local arrays in private memory cost many times that.
 */
static void
test_metal_perf_arrays(MetalTest *t)
{
	id<MTLLibrary> lib = perf_library(t);
	NSString *problem = nil, *first = nil, *firstT = nil;
	PerfTimes arrays, tables;
	id<MTLTexture> out = nil;
	unsigned n[48], answers[12][16][3], (*answer)[16][3] = answers, wrongA, wrongT;
	float k[48], tab[144][4];

	if (lib == nil) {
		return;
	}
	perf_runtime(n);
	for (unsigned i = 0; i < 48; i++) {
		k[i] = (float)n[i] / 16;
	}
	for (unsigned s = 0; s < 12; s++) {
		for (unsigned i = 0; i < 12; i++) {
			for (unsigned c = 0; c < 4; c++) {
				tab[s * 12 + i][c] = (float)perf_entry(s, i, c) / 16;
			}
		}
	}
	for (unsigned h = 0; h < 12; h++) {
		for (unsigned acc = 0; acc < 16; acc++) {
			perf_chain(n, h, acc, answers[h][acc]);
		}
	}
	NSData *kd = [NSData dataWithBytes:k length:sizeof(k)];
	id<MTLBuffer> tb = [g_device newBufferWithBytes:tab length:sizeof(tab) options:MTLResourceStorageModeShared];
	id<MTLRenderPipelineState> pa = perf_pipeline(lib, @"perf_arrays", YES, &problem);
	id<MTLRenderPipelineState> pt = pa != nil ? perf_pipeline(lib, @"perf_tables", YES, &problem) : nil;
	MTLRenderPassDescriptor *pass = perf_pass(YES, &out);
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLDepthStencilState> ds = perf_depth_state();
	void (^setup)(id<MTLRenderCommandEncoder>) = ^(id<MTLRenderCommandEncoder> e) {
		[e setFragmentBytes:kd.bytes length:kd.length atIndex:0];
		[e setFragmentBuffer:tb offset:0 atIndex:2];
	};
	void (^draw)(id<MTLRenderCommandEncoder>, unsigned) = ^(id<MTLRenderCommandEncoder> e, unsigned d) {
		uint32_t index = d;

		[e setFragmentBytes:&index length:sizeof(index) atIndex:1];
	};
	void (^want)(unsigned, unsigned, unsigned, double *) = ^(unsigned x, unsigned y, unsigned d, double *rgb) {
		const unsigned *a = answer[(x * 5 + y * 3 + d * 7) % 12][(x + y * 7 + d) & 15];

		rgb[0] = a[0] / 16.0, rgb[1] = a[1] / 16.0, rgb[2] = a[2] / 16.0;
	};

	if (pt == nil) {
		[t fail:@"%@", problem];
		return;
	}
	if (pass == nil) {
		[t fail:@"no %ux%u 4x RG11B10Float and Depth32Float_Stencil8 targets", PERF_W, PERF_H];
		return;
	}
	if (!perf_time(queue, pass, pa, ds, setup, draw, &arrays, &problem)) {
		[t fail:@"perf_arrays: %@", problem];
		return;
	}
	wrongA = perf_check(out, want, 0, 1e-6, &first);
	if (!perf_time(queue, pass, pt, ds, setup, draw, &tables, &problem)) {
		[t fail:@"perf_arrays %@; perf_tables: %@", perf_text(&arrays), problem];
		return;
	}
	wrongT = perf_check(out, want, 0, 1e-6, &firstT);

	double vs_tables = arrays.median / tables.median, vs_control = g_perf_control > 0 ? arrays.median / g_perf_control :
	    -1;
	NSString *times = [NSString stringWithFormat:@"local arrays %@; the same chain from constant buffers %@ = %.1fx; %@",
	    perf_text(&arrays), perf_text(&tables), vs_tables, vs_control > 0 ? [NSString stringWithFormat:@"the control "
	    "%.2f ms = %.1fx", g_perf_control, vs_control] : @"no control time (metal.perf.control did not measure one)"];
	NSMutableArray<NSString *> *over = [NSMutableArray array];

	if (wrongA != 0 || wrongT != 0) {
		[t fail:@"%u (local arrays) and %u (constant buffers) of %u pixels wrong, the first %@; %@", wrongA, wrongT,
		    PERF_W * PERF_H, wrongA != 0 ? first : firstT, times];
		return;
	}
	if (arrays.median > PERF_ARRAYS_MAX_MS) {
		[over addObject:[NSString stringWithFormat:@"over %.0f ms", PERF_ARRAYS_MAX_MS]];
	}
	if (vs_tables > PERF_ARRAYS_VS_TABLES) {
		[over addObject:[NSString stringWithFormat:@"over %.0fx the constant buffers'", PERF_ARRAYS_VS_TABLES]];
	}
	if (vs_control > PERF_ARRAYS_VS_CONTROL) {
		[over addObject:[NSString stringWithFormat:@"over %.0fx the control", PERF_ARRAYS_VS_CONTROL]];
	}
	if (over.count != 0) {
		[t fail:@"the local arrays' pass is %@ (arrays in private memory? on the K40 port metal_split_locals=0 puts them "
		    "there): %@", [over componentsJoinedByString:@", "], times];
		return;
	}
	[t pass:@"16 local arrays a pixel (12 float4[12] of constants, 4 float[12] from a buffer: 2,496 bytes), 129 reads at "
	    "run-time indices, 100 draws at 4x over %ux%u: %@ (gates %.0f ms, %.0fx, %.0fx the control); every pixel right "
	    "both ways", PERF_W, PERF_H, times, PERF_ARRAYS_MAX_MS, PERF_ARRAYS_VS_TABLES, PERF_ARRAYS_VS_CONTROL];
}

/* perf_toon's textures t0..t3 and its ramp, each one colour (RGBA) */
static const unsigned char kToonRGBA[5][4] = {
	{ 224, 32, 32, 255 }, { 32, 224, 64, 255 }, { 48, 64, 240, 255 }, { 200, 200, 200, 255 }, { 192, 192, 192, 255 },
};

/*
 * perf_toon's textures: t0..t3 (64x64 RGBA8 with every mip level) and the ramp (16x4), each all one colour, and the
 * shadow map, a 512x512 Depth32Float cleared to 0.5 by a pass of its own -- textures 0-5. nil, and why, when one could
 * not be made.
 */
static NSArray<id<MTLTexture>> *
toon_inputs(id<MTLCommandQueue> queue, NSString **problem)
{
	NSMutableArray<id<MTLTexture>> *all = [NSMutableArray array];

	for (unsigned k = 0; k < 5; k++) {
		unsigned w = k < 4 ? 64 : 16, h = k < 4 ? 64 : 4;
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
		    width:w height:h mipmapped:k < 4];
		NSMutableData *px = [NSMutableData dataWithLength:w * h * 4];
		id<MTLTexture> tex;

		d.usage = MTLTextureUsageShaderRead;
		if ((tex = [g_device newTextureWithDescriptor:d]) == nil) {
			*problem = [NSString stringWithFormat:@"no %ux%u RGBA8 texture", w, h];
			return nil;
		}
		for (unsigned i = 0; i < w * h; i++) {
			memcpy((unsigned char *)px.mutableBytes + i * 4, kToonRGBA[k], 4);
		}
		for (NSUInteger l = 0; l < tex.mipmapLevelCount; l++) {
			NSUInteger lw = MAX(w >> l, 1u), lh = MAX(h >> l, 1u);

			[tex replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:l withBytes:px.bytes bytesPerRow:lw * 4];
		}
		[all addObject:tex];
	}
	MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
	    width:512 height:512 mipmapped:NO];
	MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor new];
	id<MTLTexture> shadow;

	sd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	sd.storageMode = MTLStorageModePrivate;
	if ((shadow = [g_device newTextureWithDescriptor:sd]) == nil) {
		*problem = @"no 512x512 Depth32Float shadow map";
		return nil;
	}
	clear.depthAttachment.texture = shadow;
	clear.depthAttachment.loadAction = MTLLoadActionClear;
	clear.depthAttachment.clearDepth = 0.5;
	clear.depthAttachment.storeAction = MTLStoreActionStore;
	id<MTLCommandBuffer> b = [queue commandBuffer];

	[[b renderCommandEncoderWithDescriptor:clear] endEncoding];
	if (!finish(b, problem)) {
		*problem = [@"the shadow map's clear: " stringByAppendingString:*problem];
		return nil;
	}
	[all addObject:shadow];
	return all;
}

/* perf_toon's sampler 0: linear, mipmapped, repeating */
static id<MTLSamplerState>
toon_sampler(void)
{
	MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];

	d.minFilter = d.magFilter = MTLSamplerMinMagFilterLinear;
	d.mipFilter = MTLSamplerMipFilterLinear;
	d.sAddressMode = d.tAddressMode = MTLSamplerAddressModeRepeat;
	return [g_device newSamplerStateWithDescriptor:d];
}

/* perf_toon's buffer 1 for tile d: a tint (rgb), and the depth compared with the shadow map's 0.5 -- 0.25 (lit) for
   even tiles, 0.75 (in shadow) for odd ones */
static void
toon_tint(unsigned d, float c[4])
{
	c[0] = (float)(d % PERF_GRID) / 64;
	c[1] = (float)(d / PERF_GRID) / 64;
	c[2] = 1.0f / 32;
	c[3] = d & 1 ? 0.75f : 0.25f;
}

/* perf_toon's colour for tile d: the mean of its 15 colour samples (t0, t1, t2 four times, t3 three), half in shadow,
   times the normal's z (1 / sqrt(1.3125): dfdx and dfdy of (px, px.x / 2 + px.y / 4)), the edge's width over its sum
   (1), the ramp's red; plus the tint */
static void
toon_expect(unsigned d, double *rgb)
{
	double nz = 1 / sqrt(1.3125), ramp = kToonRGBA[4][0] / 255.0, shade = d & 1 ? 0.5 : 1.0;
	float tint[4];

	toon_tint(d, tint);
	for (unsigned c = 0; c < 3; c++) {
		double base = (4.0 * kToonRGBA[0][c] + 4.0 * kToonRGBA[1][c] + 4.0 * kToonRGBA[2][c] + 3.0 * kToonRGBA[3][c]) /
		    (15 * 255.0);

		rgb[c] = base * shade * nz * ramp + tint[c];
	}
}

/*
 * metal.perf.toon: the 100 draws at 4x with perf_toon (32 samples and 25 derivative pairs a pixel). Every pixel within
 * 6 % + 0.01 of its colour (filtering, RG11B10Float's 5- and 6-bit mantissas). FAIL over PERF_TOON_MAX_MS or over
 * PERF_TOON_VS_CONTROL times the control.
 */
static void
test_metal_perf_toon(MetalTest *t)
{
	id<MTLLibrary> lib = perf_library(t);
	NSString *problem = nil, *first = nil;
	PerfTimes toon;
	id<MTLTexture> out = nil;
	unsigned wrong;

	if (lib == nil) {
		return;
	}
	id<MTLRenderPipelineState> pipe = perf_pipeline(lib, @"perf_toon", YES, &problem);
	MTLRenderPassDescriptor *pass = perf_pass(YES, &out);
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLDepthStencilState> ds = perf_depth_state();
	NSArray<id<MTLTexture>> *inputs = pipe != nil ? toon_inputs(queue, &problem) : nil;
	id<MTLSamplerState> sampler = toon_sampler();
	void (^setup)(id<MTLRenderCommandEncoder>) = ^(id<MTLRenderCommandEncoder> e) {
		for (NSUInteger i = 0; i < inputs.count; i++) {
			[e setFragmentTexture:inputs[i] atIndex:i];
		}
		[e setFragmentSamplerState:sampler atIndex:0];
	};
	void (^draw)(id<MTLRenderCommandEncoder>, unsigned) = ^(id<MTLRenderCommandEncoder> e, unsigned d) {
		float c[4];

		toon_tint(d, c);
		[e setFragmentBytes:c length:sizeof(c) atIndex:1];
	};
	void (^want)(unsigned, unsigned, unsigned, double *) = ^(unsigned x, unsigned y, unsigned d, double *rgb) {
		toon_expect(d, rgb);
	};

	if (pipe == nil || inputs == nil) {
		[t fail:@"%@", problem];
		return;
	}
	if (pass == nil) {
		[t fail:@"no %ux%u 4x RG11B10Float and Depth32Float_Stencil8 targets", PERF_W, PERF_H];
		return;
	}
	if (!perf_time(queue, pass, pipe, ds, setup, draw, &toon, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	wrong = perf_check(out, want, 0.06, 0.01, &first);

	double vs_control = g_perf_control > 0 ? toon.median / g_perf_control : -1;
	NSString *times = [NSString stringWithFormat:@"%@; %@", perf_text(&toon), vs_control > 0 ? [NSString
	    stringWithFormat:@"the control %.2f ms = %.1fx", g_perf_control, vs_control] : @"no control time "
	    "(metal.perf.control did not measure one)"];

	if (wrong != 0) {
		[t fail:@"%u of %u pixels wrong (lit tiles even, shadowed odd), the first %@; %@", wrong, PERF_W * PERF_H, first,
		    times];
		return;
	}
	if (toon.median > PERF_TOON_MAX_MS || vs_control > PERF_TOON_VS_CONTROL) {
		[t fail:@"the toon pass is over %@: %@", toon.median > PERF_TOON_MAX_MS ? [NSString stringWithFormat:@"%.0f ms",
		    PERF_TOON_MAX_MS] : [NSString stringWithFormat:@"%.0fx the control", PERF_TOON_VS_CONTROL], times];
		return;
	}
	[t pass:@"32 texture samples (a 4x4 PCF of shadow compares among them) and 25 dfdx/dfdy pairs a pixel, 100 draws at "
	    "4x over %ux%u: %@ (gates %.0f ms, %.0fx the control); every pixel right, lit and in shadow", PERF_W, PERF_H,
	    times, PERF_TOON_MAX_MS, PERF_TOON_VS_CONTROL];
}

/*
 * metal.stencil.view (the port's fix of 12-18): a stencil written by draws -- cleared to 0x11, Replace 0x5a over the
 * left half, IncrementClamp over the top half, Invert over the bottom-right 4x4 -- read in a kernel through a
 * stencil-only texture: an X32_Stencil8 view of a Depth32Float_Stencil8 texture (Unity's URP asks for one of every
 * depth target it makes; the driver gave nil), a Stencil8 texture itself, and a Stencil8 view of it. The
 * Depth32Float_Stencil8's depth is read too: the view must leave the texture what it is.
 */
static NSString *const kStencilViewSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 sv_v(uint i [[vertex_id]], constant float &z [[buffer(0)]]) {\n"
"    float2 c[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
"    return float4(c[i], z, 1.0);\n"
"}\n"
"fragment half4 sv_f() { return half4(0.25, 0.5, 0.75, 1.0); }\n"
"kernel void sv_stencil(texture2d<uint, access::read> s [[texture(0)]], device uint *out [[buffer(0)]],\n"
"    uint2 g [[thread_position_in_grid]]) {\n"
"    out[g.y * 16u + g.x] = s.read(g).r;\n"
"}\n"
"kernel void sv_depth(depth2d<float, access::read> d [[texture(0)]], device float *out [[buffer(0)]],\n"
"    uint2 g [[thread_position_in_grid]]) {\n"
"    out[g.y * 16u + g.x] = d.read(g);\n"
"}\n";

/* the stencil and the depth the three draws leave at (x, y) of the 16x16 */
static unsigned
sv_stencil_want(unsigned x, unsigned y)
{
	unsigned v = 0x11;

	if (x < 8) {
		v = 0x5a;
	}
	if (y < 8) {
		v = v < 255 ? v + 1 : 255;
	}
	if (x >= 12 && y >= 12) {
		v = ~v & 0xff;
	}
	return v;
}

static float
sv_depth_want(unsigned x, unsigned y)
{
	float z = 1;

	if (x < 8) {
		z = 0.25f;
	}
	if (y < 8) {
		z = 0.5f;
	}
	if (x >= 12 && y >= 12) {
		z = 0.75f;
	}
	return z;
}

static id<MTLDepthStencilState>
sv_state(BOOL depth, MTLStencilOperation op)
{
	MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];

	d.depthCompareFunction = MTLCompareFunctionAlways;
	d.depthWriteEnabled = depth;
	d.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
	d.frontFaceStencil.depthStencilPassOperation = op;
	d.backFaceStencil = d.frontFaceStencil;
	return [g_device newDepthStencilStateWithDescriptor:d];
}

/* kernel k over a 16x16 texture into a 256-word buffer (prefilled with 0xFF bytes), in buffer b */
static void
sv_read(id<MTLCommandBuffer> b, id<MTLComputePipelineState> k, id<MTLTexture> tex, id<MTLBuffer> out)
{
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

	memset(out.contents, 0xff, out.length);
	[c setComputePipelineState:k];
	[c setTexture:tex atIndex:0];
	[c setBuffer:out offset:0 atIndex:0];
	[c dispatchThreadgroups:MTLSizeMake(2, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
}

static void
test_metal_stencil_view(MetalTest *t)
{
	static const struct {
		MTLPixelFormat format, view;    /* the texture's; the view's (Invalid: the texture itself) */
		const char *name;
	} rounds[] = {
		{ MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatX32_Stencil8,
		    "Depth32Float_Stencil8 through an X32_Stencil8 view" },
		{ MTLPixelFormatStencil8, MTLPixelFormatInvalid, "Stencil8 itself" },
		{ MTLPixelFormatStencil8, MTLPixelFormatStencil8, "Stencil8 through a Stencil8 view" },
	};
	static const struct {
		MTLScissorRect at;
		MTLStencilOperation op;
		uint32_t reference;
		float z;
	} draws[3] = {
		{ { 0, 0, 8, 16 }, MTLStencilOperationReplace, 0x5a, 0.25f },
		{ { 0, 0, 16, 8 }, MTLStencilOperationIncrementClamp, 0, 0.5f },
		{ { 12, 12, 4, 4 }, MTLStencilOperationInvert, 0, 0.75f },
	};
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kStencilViewSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLComputePipelineState> ks = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:
	    @"sv_stencil"] error:&error];
	id<MTLComputePipelineState> kz = ks != nil ? [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:
	    @"sv_depth"] error:&error] : nil;
	if (kz == nil) {
		[t fail:@"a kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];

	for (unsigned r = 0; r < sizeof(rounds) / sizeof(rounds[0]); r++) {
		BOOL depth = rounds[r].format == MTLPixelFormatDepth32Float_Stencil8;
		MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:rounds[r].format width:16
		    height:16 mipmapped:NO];
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
		id<MTLTexture> zs, colour = driver_target(MTLPixelFormatBGRA8Unorm, 16, 16), view;
		id<MTLRenderPipelineState> pipe;
		NSString *problem = nil;

		zd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
		zd.storageMode = MTLStorageModePrivate;
		if ((zs = [g_device newTextureWithDescriptor:zd]) == nil || colour == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: no 16x16 textures", rounds[r].name]];
			continue;
		}
		p.vertexFunction = [lib newFunctionWithName:@"sv_v"];
		p.fragmentFunction = [lib newFunctionWithName:@"sv_f"];
		p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		p.depthAttachmentPixelFormat = depth ? rounds[r].format : MTLPixelFormatInvalid;
		p.stencilAttachmentPixelFormat = rounds[r].format;
		if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: the pipeline was refused: %@", rounds[r].name,
			    error.localizedDescription ?: @"nil, no error"]];
			continue;
		}
		pass.colorAttachments[0].texture = colour;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		if (depth) {
			pass.depthAttachment.texture = zs;
			pass.depthAttachment.loadAction = MTLLoadActionClear;
			pass.depthAttachment.clearDepth = 1.0;
			pass.depthAttachment.storeAction = MTLStoreActionStore;
		}
		pass.stencilAttachment.texture = zs;
		pass.stencilAttachment.loadAction = MTLLoadActionClear;
		pass.stencilAttachment.clearStencil = 0x11;
		pass.stencilAttachment.storeAction = MTLStoreActionStore;
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:pass];

		[e setRenderPipelineState:pipe];
		for (unsigned k = 0; k < 3; k++) {
			[e setDepthStencilState:sv_state(depth, draws[k].op)];
			[e setStencilReferenceValue:draws[k].reference];
			[e setScissorRect:draws[k].at];
			[e setVertexBytes:&draws[k].z length:sizeof(float) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		[e endEncoding];
		view = rounds[r].view == MTLPixelFormatInvalid ? zs : [zs newTextureViewWithPixelFormat:rounds[r].view];
		if (view == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: the view came back nil (before 12-18 the port's driver "
			    "said \"a view as MTLPixelFormat 261, which has no translation here\")", rounds[r].name]];
			continue;
		}
		id<MTLBuffer> so = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
		id<MTLBuffer> zo = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];

		sv_read(b, ks, view, so);
		if (depth) {
			sv_read(b, kz, zs, zo);
		}
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", rounds[r].name, problem]];
			continue;
		}
		const uint32_t *sv = so.contents;
		const float *zv = zo.contents;
		unsigned wrong = 0, wrong_z = 0;
		NSString *first = nil, *first_z = nil;

		for (unsigned i = 0; i < 256; i++) {
			unsigned x = i % 16, y = i / 16;

			if (sv[i] != sv_stencil_want(x, y) && wrong++ == 0) {
				first = [NSString stringWithFormat:@"(%u,%u) %#x, not %#x", x, y, sv[i], sv_stencil_want(x, y)];
			}
			if (depth && zv[i] != sv_depth_want(x, y) && wrong_z++ == 0) {
				first_z = [NSString stringWithFormat:@"(%u,%u) %.4g, not %.4g", x, y, zv[i], sv_depth_want(x, y)];
			}
		}
		if (wrong != 0 || wrong_z != 0) {
			[bad addObject:[NSString stringWithFormat:@"%s: %u of 256 stencil values wrong%@%@", rounds[r].name, wrong,
			    first != nil ? [@", the first " stringByAppendingString:first] : @"", wrong_z != 0 ? [NSString
			    stringWithFormat:@"; %u depth values wrong, the first %@", wrong_z, first_z] : @""]];
		} else {
			[good addObject:@(rounds[r].name)];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], good.count != 0 ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@", "]] : @""];
		return;
	}
	[t pass:@"a stencil written by three draws (0x11 cleared, 0x5a, 0x5b, 0x12, 0xee) read back exactly through %@, "
	    "and the Depth32Float_Stencil8's depth (0.25 0.5 0.75 1) beside its view", [good componentsJoinedByString:@", "]];
}

/*
 * metal.vertex.widen (the port's fix of 12-19): 8- and 16-bit integer vertex formats read into float members --
 * UChar2, Char2, UShort2, Short2 into a float2, their 4-wide forms into a float4 -- come in as the integers themselves
 * (0..255, -128..127, ...), not normalised, as Apple's GPUs read them (the port refused the pipelines: Apple Maps'
 * transit pipelines). Four vertices each, drawn as points into a 4x1 RGBA32Float target with the attribute as a flat
 * output; UChar4Normalized beside them, still k / 255.
 */
static NSString *const kVertexWidenSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VwIn2 { float2 v [[attribute(0)]]; };\n"
"struct VwIn4 { float4 v [[attribute(0)]]; };\n"
"struct VwOut { float4 pos [[position]]; float4 v [[flat]]; float size [[point_size]]; };\n"
"vertex VwOut vw_v2(VwIn2 in [[stage_in]], uint vid [[vertex_id]]) {\n"
"    VwOut o;\n"
"    o.pos = float4((float(vid) + 0.5) * 0.5 - 1.0, 0.0, 0.0, 1.0);\n"
"    o.v = float4(in.v, 0.0, 1.0);\n"
"    o.size = 1.0;\n"
"    return o;\n"
"}\n"
"vertex VwOut vw_v4(VwIn4 in [[stage_in]], uint vid [[vertex_id]]) {\n"
"    VwOut o;\n"
"    o.pos = float4((float(vid) + 0.5) * 0.5 - 1.0, 0.0, 0.0, 1.0);\n"
"    o.v = in.v;\n"
"    o.size = 1.0;\n"
"    return o;\n"
"}\n"
"fragment float4 vw_f(VwOut in [[stage_in]]) { return in.v; }\n";

static void
test_metal_vertex_widen(MetalTest *t)
{
	static const struct {
		MTLVertexFormat format;
		const char *name;
		unsigned width, bytes;
		BOOL is_signed, normalised;
	} formats[] = {
		{ MTLVertexFormatUChar2, "UChar2", 2, 1, NO, NO }, { MTLVertexFormatChar2, "Char2", 2, 1, YES, NO },
		{ MTLVertexFormatUShort2, "UShort2", 2, 2, NO, NO }, { MTLVertexFormatShort2, "Short2", 2, 2, YES, NO },
		{ MTLVertexFormatUChar4, "UChar4", 4, 1, NO, NO }, { MTLVertexFormatChar4, "Char4", 4, 1, YES, NO },
		{ MTLVertexFormatUShort4, "UShort4", 4, 2, NO, NO }, { MTLVertexFormatShort4, "Short4", 4, 2, YES, NO },
		{ MTLVertexFormatUChar4Normalized, "UChar4Normalized", 4, 1, NO, YES },
	};
	/* vertex v's component c: [v * 4 + c] -- the ends of each range among them */
	static const int u8[16] = { 255, 7, 0, 128, 1, 254, 77, 200, 16, 99, 3, 250, 128, 64, 32, 5 };
	static const int s8[16] = { -128, 127, -1, 0, 5, -6, 100, -100, 64, -64, 1, -2, 33, -77, 120, -120 };
	static const int u16[16] = { 65535, 300, 0, 32768, 1, 65534, 4660, 43981, 256, 255, 1000, 60000, 7, 32767, 12345,
	    54321 };
	static const int s16[16] = { -32768, 32767, -300, 1, 0, -1, 12345, -12345, 256, -256, 30000, -30000, 7, -7, 1000,
	    -1000 };
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kVertexWidenSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:4
	    height:1 mipmapped:NO];
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLTexture> target;

	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	td.storageMode = MTLStorageModeShared;
	if ((target = [g_device newTextureWithDescriptor:td]) == nil) {
		[t fail:@"no 4x1 RGBA32Float target"];
		return;
	}
	for (unsigned f = 0; f < sizeof(formats) / sizeof(formats[0]); f++) {
		const int *values = formats[f].bytes == 1 ? (formats[f].is_signed ? s8 : u8) : (formats[f].is_signed ? s16 :
		    u16);
		MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
		MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
		id<MTLRenderPipelineState> pipe;
		unsigned char bytes[4 * 16];
		float got[4][4];
		NSString *problem = nil, *wrong = nil;

		vd.attributes[0].format = formats[f].format;
		vd.attributes[0].offset = 0;
		vd.attributes[0].bufferIndex = 0;
		vd.layouts[0].stride = 16;
		p.vertexFunction = [lib newFunctionWithName:formats[f].width == 2 ? @"vw_v2" : @"vw_v4"];
		p.fragmentFunction = [lib newFunctionWithName:@"vw_f"];
		p.vertexDescriptor = vd;
		p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
		if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: the pipeline was refused: %@", formats[f].name,
			    error.localizedDescription ?: @"nil, no error"]];
			continue;
		}
		memset(bytes, 0, sizeof(bytes));
		for (unsigned v = 0; v < 4; v++) {
			for (unsigned c = 0; c < formats[f].width; c++) {
				int x = values[v * 4 + c];

				if (formats[f].bytes == 1) {
					bytes[v * 16 + c] = (unsigned char)(x & 0xff);
				} else {
					uint16_t h = (uint16_t)(x & 0xffff);

					memcpy(bytes + v * 16 + c * 2, &h, 2);
				}
			}
		}
		pass.colorAttachments[0].texture = target;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].clearColor = MTLClearColorMake(-999, -999, -999, -999);
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:pass];

		[e setRenderPipelineState:pipe];
		[e setVertexBytes:bytes length:sizeof(bytes) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:4];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", formats[f].name, problem]];
			continue;
		}
		[target getBytes:got bytesPerRow:sizeof(got) fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
		for (unsigned v = 0; v < 4 && wrong == nil; v++) {
			for (unsigned c = 0; c < formats[f].width; c++) {
				double want = formats[f].normalised ? values[v * 4 + c] / 255.0 : values[v * 4 + c];

				if (fabs(got[v][c] - want) > (formats[f].normalised ? 1e-5 : 0)) {
					wrong = [NSString stringWithFormat:@"vertex %u read (%g, %g%@), not (%d, %d%@)%@", v, got[v][0],
					    got[v][1], formats[f].width == 4 ? [NSString stringWithFormat:@", %g, %g", got[v][2],
					    got[v][3]] : @"", values[v * 4], values[v * 4 + 1], formats[f].width == 4 ? [NSString
					    stringWithFormat:@", %d, %d", values[v * 4 + 2], values[v * 4 + 3]] : @"",
					    formats[f].normalised ? @" / 255" : @""];
					break;
				}
			}
		}
		if (wrong != nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", formats[f].name, wrong]];
		} else {
			[good addObject:@(formats[f].name)];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], good.count != 0 ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@" "]] : @""];
		return;
	}
	[t pass:@"%@ into float2 / float4: the integers themselves, not normalised (UChar2 (255, 7), Char2 (-128, 127), "
	    "UShort2 (65535, 300), Short2 (-32768, 32767), ...); UChar4Normalized still k / 255",
	    [[good subarrayWithRange:NSMakeRange(0, good.count - 1)] componentsJoinedByString:@" "]];
}

/*
 * metal.local.arrays (the port's fix of 12-21, in compute): every thread fills seven local arrays at run-time
 * indices and reads them back at others, one digest each, against the same arithmetic done here. The port's
 * translator gives an array whose every access is a 32-bit word an array of its own -- float4[12] and uint[16], which ir3
 * keeps in registers, and float[80], over ir3's 256 bytes and so in its private memory after all -- and keeps the rest
 * in its scratch block: ushort[24] (16-bit accesses), ulong[8] (64-bit) and two uint[10] read through a pointer chosen
 * between them. Both roads in one kernel, with metal_split_locals on or off.
 */
static NSString *const kLocalArraysSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void local_arrays(device const uint *seeds [[buffer(0)]], device uint *out [[buffer(1)]],\n"
"    uint t [[thread_position_in_grid]]) {\n"
"    uint s = seeds[t];\n"
"    float4 a[12];\n"
"    uint b[16];\n"
"    float c[80];\n"
"    ushort h[24];\n"
"    ulong q[8];\n"
"    uint x[10], y[10];\n"
"    for (uint i = 0; i < 12u; i++) {\n"
"        uint k = (s + i * 5u) % 12u;\n"
"        a[k].x = float(s + i);\n"
"        a[k].y = float(i * 3u);\n"
"        a[k].z = float((s >> 3) + i);\n"
"        a[k].w = float((i ^ s) & 255u);\n"
"    }\n"
"    for (uint i = 0; i < 16u; i++) b[(s + i * 7u) & 15u] = s * 2654435761u + i;\n"
"    for (uint i = 0; i < 80u; i++) c[(s + i * 3u) % 80u] = float((s + i * 11u) & 0xffffu);\n"
"    for (uint i = 0; i < 24u; i++) h[(s + i * 5u) % 24u] = ushort(s * 31u + i * 977u);\n"
"    for (uint i = 0; i < 8u; i++) q[(s + i * 3u) & 7u] = ((ulong(s) << 32) | ulong(i)) * 0x9E3779B97F4A7C15ul;\n"
"    for (uint i = 0; i < 10u; i++) { x[i] = s + i; y[i] = s * 3u + i * 7u; }\n"
"    uint da = 0, db = 0, dc = 0, dh = 0, dp = 0;\n"
"    ulong dq = 0;\n"
"    for (uint j = 0; j < 12u; j++) {\n"
"        float4 v = a[(s + j * 7u) % 12u];\n"
"        da = da * 31u + uint(v.x) + uint(v.y) * 3u + uint(v.z) * 5u + uint(v.w) * 7u;\n"
"    }\n"
"    for (uint j = 0; j < 16u; j++) db = (db * 33u) ^ b[(s * 3u + j * 5u) & 15u];\n"
"    for (uint j = 0; j < 80u; j++) dc = dc * 7u + uint(c[(s + j * 13u) % 80u]);\n"
"    for (uint j = 0; j < 24u; j++) dh = dh * 131u + uint(h[(s + j * 7u) % 24u]);\n"
"    for (uint j = 0; j < 8u; j++) dq = (dq * 1099511628211ul) ^ q[(s + j * 5u) & 7u];\n"
"    thread uint *p = (s & 1u) != 0u ? x : y;\n"
"    for (uint j = 0; j < 10u; j++) dp = dp * 17u + p[(s + j * 3u) % 10u];\n"
"    device uint *o = out + t * 8u;\n"
"    o[0] = da; o[1] = db; o[2] = dc; o[3] = dh; o[4] = uint(dq); o[5] = uint(dq >> 32); o[6] = dp;\n"
"    o[7] = 0x600dc0deu;\n"
"}\n";

/* local_arrays' eight words for seed s (s < 2^20: every number it makes a float of is exact) */
static void
la_reference(uint32_t s, uint32_t o[8])
{
	float a[12][4], c[80];
	uint32_t b[16], x[10], y[10], da = 0, db = 0, dc = 0, dh = 0, dp = 0;
	uint16_t h[24];
	uint64_t q[8], dq = 0;
	const uint32_t *p;

	for (uint32_t i = 0; i < 12; i++) {
		uint32_t k = (s + i * 5) % 12;

		a[k][0] = (float)(s + i);
		a[k][1] = (float)(i * 3);
		a[k][2] = (float)((s >> 3) + i);
		a[k][3] = (float)((i ^ s) & 255);
	}
	for (uint32_t i = 0; i < 16; i++) {
		b[(s + i * 7) & 15] = s * 2654435761u + i;
	}
	for (uint32_t i = 0; i < 80; i++) {
		c[(s + i * 3) % 80] = (float)((s + i * 11) & 0xffff);
	}
	for (uint32_t i = 0; i < 24; i++) {
		h[(s + i * 5) % 24] = (uint16_t)(s * 31 + i * 977);
	}
	for (uint32_t i = 0; i < 8; i++) {
		q[(s + i * 3) & 7] = (((uint64_t)s << 32) | i) * 0x9E3779B97F4A7C15ull;
	}
	for (uint32_t i = 0; i < 10; i++) {
		x[i] = s + i;
		y[i] = s * 3 + i * 7;
	}
	for (uint32_t j = 0; j < 12; j++) {
		const float *v = a[(s + j * 7) % 12];

		da = da * 31 + (uint32_t)v[0] + (uint32_t)v[1] * 3 + (uint32_t)v[2] * 5 + (uint32_t)v[3] * 7;
	}
	for (uint32_t j = 0; j < 16; j++) {
		db = (db * 33) ^ b[(s * 3 + j * 5) & 15];
	}
	for (uint32_t j = 0; j < 80; j++) {
		dc = dc * 7 + (uint32_t)c[(s + j * 13) % 80];
	}
	for (uint32_t j = 0; j < 24; j++) {
		dh = dh * 131 + h[(s + j * 7) % 24];
	}
	for (uint32_t j = 0; j < 8; j++) {
		dq = (dq * 1099511628211ull) ^ q[(s + j * 5) & 7];
	}
	p = (s & 1) != 0 ? x : y;
	for (uint32_t j = 0; j < 10; j++) {
		dp = dp * 17 + p[(s + j * 3) % 10];
	}
	o[0] = da, o[1] = db, o[2] = dc, o[3] = dh, o[4] = (uint32_t)dq, o[5] = (uint32_t)(dq >> 32), o[6] = dp;
	o[7] = 0x600dc0deu;
}

/* n seeds below 2^20 (xorshift32), and local_arrays' answers for them: a buffer of the seeds, the answers' bytes */
static id<MTLBuffer>
la_seeds(unsigned n, NSData **answers)
{
	NSMutableData *seeds = [NSMutableData dataWithLength:n * 4], *want = [NSMutableData dataWithLength:n * 32];
	uint32_t x = 0x9e3779b9u, *s = seeds.mutableBytes, *w = want.mutableBytes;

	for (unsigned i = 0; i < n; i++) {
		x ^= x << 13;
		x ^= x >> 17;
		x ^= x << 5;
		s[i] = x & 0xfffff;
		la_reference(s[i], w + i * 8);
	}
	*answers = want;
	return [g_device newBufferWithBytes:seeds.bytes length:seeds.length options:MTLResourceStorageModeShared];
}

/* local_arrays' pipeline -- or nil, and why */
static id<MTLComputePipelineState>
la_pipeline(NSString **problem)
{
	NSError *error = nil;
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kLocalArraysSource options:nil error:&error];
	id<MTLComputePipelineState> k;

	if (lib == nil) {
		*problem = [NSString stringWithFormat:@"the kernel did not compile: %@", error.localizedDescription ?:
		    @"nil, no error"];
		return nil;
	}
	if ((k = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"local_arrays"] error:&error]) ==
	    nil) {
		*problem = [NSString stringWithFormat:@"the kernel was refused: %@", error.localizedDescription ?:
		    @"nil, no error"];
	}
	return k;
}

/* local_arrays over n threads into out, in buffer b */
static void
la_encode(id<MTLCommandBuffer> b, id<MTLComputePipelineState> k, id<MTLBuffer> seeds, id<MTLBuffer> out, unsigned n)
{
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];
	NSUInteger g = group_of(k);

	[c setComputePipelineState:k];
	[c setBuffer:seeds offset:0 atIndex:0];
	[c setBuffer:out offset:0 atIndex:1];
	[c dispatchThreadgroups:MTLSizeMake(n / g, 1, 1) threadsPerThreadgroup:MTLSizeMake(g, 1, 1)];
	[c endEncoding];
}

static void
test_metal_local_arrays(MetalTest *t)
{
	enum { N = 1024 };
	static const char *const names[8] = {
		"float4[12] (its own array, registers)", "uint[16] (its own, registers)",
		"float[80] (its own, 320 bytes: ir3's private memory)", "ushort[24] (16-bit: the translator's scratch)",
		"ulong[8]'s low word (64-bit: scratch)", "ulong[8]'s high word", "uint[10] through a chosen pointer (scratch)",
		"the end marker",
	};
	NSString *problem = nil;
	NSData *answers = nil;
	unsigned wrong[8] = { 0 }, bad = 0;
	NSMutableString *first = [NSMutableString string];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLComputePipelineState> k = la_pipeline(&problem);
	if (k == nil) {
		[t fail:@"%@", problem];
		return;
	}
	id<MTLBuffer> seeds = la_seeds(N, &answers);
	id<MTLBuffer> out = [g_device newBufferWithLength:N * 32 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];

	memset(out.contents, 0xff, out.length);
	la_encode(b, k, seeds, out, N);
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *got = out.contents, *want = answers.bytes, *seed = seeds.contents;

	for (unsigned i = 0; i < N * 8; i++) {
		if (got[i] == want[i]) {
			continue;
		}
		bad++;
		if (wrong[i % 8]++ == 0 && first.length < 400) {
			[first appendFormat:@"%s: thread %u (seed %#x) %#x, not %#x; ", names[i % 8], i / 8, seed[i / 8], got[i],
			    want[i]];
		}
	}
	[t note:@"local_arrays: %lu threads a group, threadExecutionWidth %lu", (unsigned long)group_of(k),
	    (unsigned long)k.threadExecutionWidth];
	if (bad != 0) {
		[t fail:@"%u of %u words wrong (%u %u %u %u %u %u %u %u by array), the first of each: %@", bad,
		    (unsigned)N * 8, wrong[0], wrong[1], wrong[2], wrong[3], wrong[4], wrong[5], wrong[6], wrong[7], first];
		return;
	}
	[t pass:@"%u threads, seven local arrays each written and read at run-time indices -- float4[12], uint[16], "
	    "float[80] (arrays of their own), ushort[24], ulong[8], uint[10] x 2 through a chosen pointer (scratch): every "
	    "digest right", (unsigned)N];
}

/*
 * metal.stress (opt-in: the Stress button, systemcheck://metal/stress): STRESS_SECONDS of a game's frames -- each a
 * command buffer with the 100 draws at 4x, perf_toon and perf_arrays in turn, and a local_arrays dispatch -- at most
 * STRESS_IN_FLIGHT committed and not completed. FAIL if any ends with an error (the port's driver says "THE GPU DID NOT
 * FINISH" and fails the buffer), takes over STRESS_SLOW_S from its commit to its completion, or computes a wrong word;
 * or if one never comes back. (Build 50) systemcheck://metal/stress?seconds=N goes on N s (at most STRESS_SECONDS_MAX):
 * a game's load for as long as Yamanote Rush took to hang the GPU (4-11 minutes at 670 MHz, 12-23); and the K40
 * port's count of GPU hangs (kern.hakios.gpu_hangs) read before and after -- one more FAILs it.
 * (Build 51) The draws' vertex shader is perf_vp: perf_v plus what the game's vertex shaders compute once a draw from
 * their uniforms -- a reciprocal of a difference, a chain of multiplies, a keyword bit tested -- which Mesa's compiler
 * for the Adreno 650 runs as an EARLY PREAMBLE (a thread of its own before the draw's waves). Build 50's perf_v had
 * nothing of the kind, and 600 s of it did not hang the GPU that the game hung within minutes.
 * (Build 52) Build 51's premise fell: the game hangs the GPU with early preambles off, and with no preambles at all
 * (the K40 port, 12-23). What the port's hang map read in the game's hang instead: the VPC's memory for vertex
 * results full, the vertex fetch waiting for room in it, the rasteriser waiting for barycentric-plane room, and no
 * fragment wave started -- in a scene pass of ~2.7 M triangles a frame (Unity's static batches of 185k-294k indices)
 * with 7 varyings, where the same frame runs that way at ~30 % of the clock and hangs once in thousands of frames. So
 * each frame now begins with that kind of geometry: a dense mesh (MESH_COLS x MESH_ROWS cells, ~2.5-pixel triangles,
 * a Unity mesh's six vertex attributes through a vertex descriptor, 7 float4 varyings all read) drawn MESH_DRAWS times
 * back to front over the whole target, 2.4 M triangles, then the 100 tile draws as before. (Both hang maps -- 670 and
 * 370 MHz -- have the vertex fetch stalled handing attributes to the shader processors; the tile draws read none.)
 * (Build 53) A third hang map (12-23, the port at 670 MHz with more supply: the supply is not it) read the VPC's memory
 * full WAITING FOR INTERPOLATION END, the HLSQ unable to start fragment waves, the shader processor holding one wave
 * that never ran; and the game's capture had its scene shader 128 threads wide with a 32-vec4 register footprint, the
 * whole register file. Layers 1..4 of the mesh now draw with heavy fragment shaders (mesh_h18..mesh_h24: ~27..33 vec4,
 * around that edge); layers 0 and 5 with mesh_f.
 * (Build 54) Build 53 ran 900 s without a hang on the port where the game hangs within minutes; and making the game's
 * shader leave room in the register file did not stop the game's hang -- the register theory fell too. What the
 * game's hung capture has and this did not: 16-bit index draws of up to ~300k indices, back faces culled, and the hang
 * always in the bin rows of the distant city and trees (y 720-880 of 1458): sub-pixel triangles, most covering no
 * sample. So each layer is now MESH_BANDS draws of 16-bit indices with back faces culled (every other run of 8 columns
 * wound the other way: half the triangles go), and MESH_HORIZON more layers squeeze the whole mesh into rows 800-880.
 * (Build 55) Every shader here was short; the game's scene shader is ~7,300 instructions with branches, far past the
 * instruction cache, drawn among short ones -- and at each of its hangs one wave sits executable with nothing to wait on
 * (mesh_big_source says more). Layers 2 and 4 and the second horizon layer now draw mesh_big and a short shader in turn,
 * 16 draws a band.
 * (Build 61) Build 55 ran 900 s without a hang too. On the port the game's hang then stopped with a wait for idle
 * before every draw whose program changes (metal_fd_sync_prog, 2026-12-24): two draws of different programs in flight.
 * Build 55's turns changed only the fragment program; layer 4 and the second horizon layer now turn between mesh_big
 * and mesh_swap (mesh_v2 + mesh_f2: another vertex program, 2 varyings instead of 7), as the game's short draws do.
 * With metal_fd_sync_prog=0 build 61 FAILed ~100 s in: 4 buffers "did not finish the work within two seconds", the
 * kernel's GPU hang the game's (stalled on the VPC). (Build 62) after a failed, slow or stuck buffer it waits for the
 * kernel's word before it reads kern.hakios.gpu_hangs: build 61 read it ~4 s before the kernel called the hang. Build
 * 62 then ran the whole 900 s with the fix off and no hang: once in ~1,000 s, where the game hung 3-5 times in 30
 * minutes. (Build 63) layers 2 and 4 and both horizon layers turn between mesh_big and mesh_swap in 32 draws a band:
 * 512 changes of the vertex program a frame instead of 128.
 */
@interface MetalStressTally : NSObject
@property (nonatomic) unsigned completed, failed, slow, wrong;
@property (nonatomic) double worst, worstGPU;   /* s: the longest from commit to completion; the longest GPU time */
@property (nonatomic, copy) NSString *firstFailure;
@property (nonatomic, strong) NSMutableData *gpu;  /* each completed buffer's GPU time, s (doubles) */
@end

@implementation MetalStressTally
@end

static void
test_metal_stress(MetalTest *t)
{
	enum { N = 1024 };
	NSString *problem = nil;
	NSData *answers = nil;
	id<MTLTexture> readable = nil;

	if (!g_stress) {
		[t skip:@"opt-in, about %.0f s: the Stress button (top left), or systemcheck://metal/stress[?seconds=N]",
		    STRESS_SECONDS];
		return;
	}
	const double length = g_stress_seconds;
	uint32_t hangs_before = 0, hangs_after = 0;
	const BOOL counted = hakios_number("kern.hakios.gpu_hangs", &hangs_before);
	id<MTLLibrary> lib = perf_library(t);
	if (lib == nil) {
		return;
	}
	/* (build 51) through perf_vp: its uniform part, once a draw, is what an Adreno 650 runs as an early preamble */
	id<MTLRenderPipelineState> arrays = perf_pipeline_with(lib, @"perf_vp", @"perf_arrays", YES, &problem);
	id<MTLRenderPipelineState> toon = arrays != nil ? perf_pipeline_with(lib, @"perf_vp", @"perf_toon", YES, &problem) :
	    nil;
	id<MTLComputePipelineState> kernel = toon != nil ? la_pipeline(&problem) : nil;
	/* (build 52) the dense mesh: its own library and pipeline (with a vertex descriptor), one vertex and one index
	   buffer for all its draws */
	id<MTLRenderPipelineState> mesh = nil;
	NSMutableArray<id<MTLRenderPipelineState>> *heavy = [NSMutableArray array];     /* (build 53) mesh_h<N> */
	id<MTLRenderPipelineState> big = nil;                                           /* (build 55) mesh_big */
	id<MTLRenderPipelineState> swap = nil;                                          /* (build 61) mesh_v2 + mesh_f2 */
	id<MTLBuffer> mesh_vb = nil, mesh_ib = nil;
	const NSUInteger mesh_vertices = (NSUInteger)(MESH_COLS + 1) * (MESH_ROWS + 1);
	/* (build 54) one band's 16-bit indices, the same for every band: the vertex buffer's offset picks the band (the
	   game's draws are 16-bit, 185k-294k indices each) */
	const NSUInteger mesh_indices = (NSUInteger)MESH_COLS * MESH_BAND_ROWS * 6;
	const NSUInteger mesh_band_bytes = (NSUInteger)MESH_BAND_ROWS * (MESH_COLS + 1) * sizeof(MeshVertex);

	if (kernel != nil) {
		NSError *error = nil;
		id<MTLLibrary> ml = [g_device newLibraryWithSource:[[[kMeshSource stringByAppendingString:mesh_heavy_source()]
		    stringByAppendingString:mesh_big_source()] stringByAppendingString:kMeshSwapSource] options:nil error:&error];

		if (ml == nil) {
			problem = [NSString stringWithFormat:@"the dense mesh's shaders did not compile: %@",
			    error.localizedDescription ?: @"nil, no error"];
		} else {
			MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
			MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
			const struct { MTLVertexFormat format; NSUInteger offset; } attr[6] = {
				{ MTLVertexFormatFloat3, offsetof(MeshVertex, pos) }, { MTLVertexFormatFloat3, offsetof(MeshVertex, nrm) },
				{ MTLVertexFormatFloat4, offsetof(MeshVertex, tan) }, { MTLVertexFormatFloat2, offsetof(MeshVertex, uv0) },
				{ MTLVertexFormatFloat2, offsetof(MeshVertex, uv1) },
				{ MTLVertexFormatUChar4Normalized, offsetof(MeshVertex, col) },
			};

			for (NSUInteger a = 0; a < 6; a++) {
				vd.attributes[a].format = attr[a].format;
				vd.attributes[a].offset = attr[a].offset;
				vd.attributes[a].bufferIndex = 0;
			}
			vd.layouts[0].stride = sizeof(MeshVertex);
			vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;
			p.label = @"mesh_f";
			p.vertexFunction = [ml newFunctionWithName:@"mesh_v"];
			p.fragmentFunction = [ml newFunctionWithName:@"mesh_f"];
			p.vertexDescriptor = vd;
			p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
			p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
			p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
			p.rasterSampleCount = 4;
			if ((mesh = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
				problem = [NSString stringWithFormat:@"the dense mesh's pipeline (4x) was refused: %@",
				    error.localizedDescription ?: @"nil, no error"];
			}
			/* (build 53) the same with each heavy fragment shader */
			for (unsigned k = 0; k < MESH_HEAVY_KINDS && mesh != nil; k++) {
				NSString *name = [NSString stringWithFormat:@"mesh_h%u", MESH_HEAVY_FIRST + MESH_HEAVY_STEP * k];
				id<MTLRenderPipelineState> h;

				p.label = name;
				p.fragmentFunction = [ml newFunctionWithName:name];
				if (p.fragmentFunction == nil ||
				    (h = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
					problem = [NSString stringWithFormat:@"the dense mesh's pipeline with %@ (4x) was refused: %@", name,
					    error.localizedDescription ?: @"no such function"];
					mesh = nil;
				} else {
					[heavy addObject:h];
				}
			}
			/* (build 55) and with mesh_big, the long one */
			if (mesh != nil) {
				p.label = @"mesh_big";
				p.fragmentFunction = [ml newFunctionWithName:@"mesh_big"];
				if (p.fragmentFunction == nil || (big = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
					problem = [NSString stringWithFormat:@"the dense mesh's pipeline with mesh_big (4x) was refused: %@",
					    error.localizedDescription ?: @"no such function"];
					mesh = nil;
				}
			}
			/* (build 61) and mesh_v2 + mesh_f2: another vertex program, 2 varyings */
			if (mesh != nil) {
				p.label = @"mesh_swap";
				p.vertexFunction = [ml newFunctionWithName:@"mesh_v2"];
				p.fragmentFunction = [ml newFunctionWithName:@"mesh_f2"];
				if (p.vertexFunction == nil || p.fragmentFunction == nil ||
				    (swap = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
					problem = [NSString stringWithFormat:@"the dense mesh's pipeline with mesh_v2 + mesh_f2 (4x) was "
					    "refused: %@", error.localizedDescription ?: @"no such function"];
					mesh = nil;
				}
			}
		}
		if (mesh != nil) {
			mesh_vb = [g_device newBufferWithLength:mesh_vertices * sizeof(MeshVertex) options:MTLResourceStorageModeShared];
			mesh_ib = [g_device newBufferWithLength:mesh_indices * sizeof(uint16_t) options:MTLResourceStorageModeShared];
			if (mesh_vb == nil || mesh_ib == nil) {
				problem = [NSString stringWithFormat:@"no vertex buffer of %lu bytes or index buffer of %lu bytes for the "
				    "dense mesh", (unsigned long)(mesh_vertices * sizeof(MeshVertex)),
				    (unsigned long)(mesh_indices * sizeof(uint16_t))];
				mesh = nil;
			} else {
				MeshVertex *vx = mesh_vb.contents;
				uint16_t *ix = mesh_ib.contents;

				for (uint32_t y = 0; y <= MESH_ROWS; y++) {
					for (uint32_t x = 0; x <= MESH_COLS; x++) {
						const float u = (float)x / MESH_COLS, v = (float)y / MESH_ROWS;
						const MeshVertex one = {
							{ u * 2 - 1, 1 - v * 2, 0 }, { 0.6f * u, 0.8f * v, 0.5f }, { 1, u, v, 1 }, { u, v },
							{ u * 2, v * 2 }, { (uint8_t)x, (uint8_t)y, (uint8_t)(x + y), 255 },
						};

						*vx++ = one;
					}
				}
				/* (build 54) one band; every other run of 8 columns wound the other way, so that with back faces
				   culled (as the game's scene draws are) half the triangles go, whichever way is the front */
				for (uint32_t y = 0; y < MESH_BAND_ROWS; y++) {
					for (uint32_t x = 0; x < MESH_COLS; x++) {
						const uint16_t i = (uint16_t)(y * (MESH_COLS + 1) + x);

						if ((x / 8) % 2 == 0) {
							*ix++ = i, *ix++ = i + 1, *ix++ = i + MESH_COLS + 1;
							*ix++ = i + 1, *ix++ = i + MESH_COLS + 2, *ix++ = i + MESH_COLS + 1;
						} else {
							*ix++ = i, *ix++ = i + MESH_COLS + 1, *ix++ = i + 1;
							*ix++ = i + 1, *ix++ = i + MESH_COLS + 1, *ix++ = i + MESH_COLS + 2;
						}
					}
				}
			}
		}
		if (mesh == nil) {
			kernel = nil;
		}
	}
	/* a (0, 1, 0, 1), b (0, 2, 2, 0), flags 0: 1 / (2 - 0) * (1 * 1 * 2) = 1 and the keyword bit clear -- the depth as
	   perf_v's, the picture the same */
	const struct { float a[4], b[4]; uint32_t flags[4]; } pre = { { 0, 1, 0, 1 }, { 0, 2, 2, 0 }, { 0, 0, 0, 0 } };
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	NSArray<id<MTLTexture>> *inputs = kernel != nil ? toon_inputs(queue, &problem) : nil;
	MTLRenderPassDescriptor *pass = perf_pass(YES, &readable);

	if (inputs == nil) {
		[t fail:@"%@", problem];
		return;
	}
	if (pass == nil) {
		[t fail:@"no %ux%u 4x RG11B10Float and Depth32Float_Stencil8 targets", PERF_W, PERF_H];
		return;
	}
	id<MTLDepthStencilState> ds = perf_depth_state();
	id<MTLSamplerState> sampler = toon_sampler();
	id<MTLBuffer> seeds = la_seeds(N, &answers);
	NSMutableArray<id<MTLBuffer>> *outs = [NSMutableArray array];
	unsigned n[48];
	float k[48], tab[144][4];

	perf_runtime(n);
	for (unsigned i = 0; i < 48; i++) {
		k[i] = (float)n[i] / 16;
	}
	for (unsigned i = 0; i < 144; i++) {
		for (unsigned c = 0; c < 4; c++) {
			tab[i][c] = (float)perf_entry(i / 12, i % 12, c) / 16;
		}
	}
	NSData *kd = [NSData dataWithBytes:k length:sizeof(k)];
	id<MTLBuffer> tb = [g_device newBufferWithBytes:tab length:sizeof(tab) options:MTLResourceStorageModeShared];

	for (unsigned i = 0; i < STRESS_IN_FLIGHT; i++) {
		[outs addObject:[g_device newBufferWithLength:N * 32 options:MTLResourceStorageModeShared]];
	}
	MetalStressTally *tally = [MetalStressTally new];
	/* (build 36) made at 0 and given its STRESS_IN_FLIGHT after: a semaphore made with a count traps in libdispatch
	 * ("deallocated while in use") when it goes away below that count -- build 35's metal.stress took all its slots back
	 * at the end and died of SIGTRAP as the function returned (12-22, the K40 port) */
	dispatch_semaphore_t slots = dispatch_semaphore_create(0), over = dispatch_semaphore_create(0);

	for (unsigned i = 0; i < STRESS_IN_FLIGHT; i++) {
		dispatch_semaphore_signal(slots);
	}
	__block unsigned committed = 0;
	__block NSString *stuck = nil;
	CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();

	tally.gpu = [NSMutableData data];
	/* (the frames from a thread of their own: this one waits for them with a bound, as metal.queue70 does) */
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		while (CFAbsoluteTimeGetCurrent() - began < length) {
			@autoreleasepool {
				BOOL failing;

				/* (build 50: a failed buffer ends the frames -- after a hang the kernel refuses the rest of a long run) */
				@synchronized (tally) {
					failing = tally.failed != 0;
				}
				if (failing) {
					break;
				}
				if (dispatch_semaphore_wait(slots, dispatch_time(DISPATCH_TIME_NOW, 10 * (int64_t)NSEC_PER_SEC)) != 0) {
					stuck = [NSString stringWithFormat:@"none of the %u command buffers in flight came back in 10 s "
					    "(%u committed)", STRESS_IN_FLIGHT, committed];
					break;
				}
				id<MTLBuffer> out = outs[committed % STRESS_IN_FLIGHT];
				id<MTLCommandBuffer> b = [queue commandBuffer];
				id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:pass];

				b.label = [NSString stringWithFormat:@"metal.stress %u", committed + 1];
				[e setVertexBytes:&pre length:sizeof(pre) atIndex:1];
				for (NSUInteger i = 0; i < inputs.count; i++) {
					[e setFragmentTexture:inputs[i] atIndex:i];
				}
				[e setFragmentSamplerState:sampler atIndex:0];
				[e setFragmentBytes:kd.bytes length:kd.length atIndex:0];
				[e setFragmentBuffer:tb offset:0 atIndex:2];
				/* (build 52) the dense mesh first, back to front (each layer nearer: every one passes the depth test);
				   (build 53) layers 1..4 with the heavy fragment shaders, 0 and 5 with mesh_f; (build 54) each layer
				   in MESH_BANDS draws of 16-bit indices, back faces culled, then MESH_HORIZON layers squeezed into
				   y 800-880 (in front of the rest: their few covered samples pass) */
				[e setDepthStencilState:ds];
				[e setCullMode:MTLCullModeBack];
				for (unsigned g = 0; g < MESH_DRAWS + MESH_HORIZON; g++) {
					const BOOL horizon = g >= MESH_DRAWS;
					/* y scale and offset (the horizon: 80 of the target's 1458 rows, centred on row 840), depth, phase */
					const float m[4] = { horizon ? 0.0549f : 1.0f, horizon ? -0.1523f : 0.0f,
					    horizon ? 0.02f - 0.01f * (float)(g - MESH_DRAWS) : 0.95f - 0.05f * (float)g,
					    (float)(g + committed % 16) };

					id<MTLRenderPipelineState> lp = !horizon && g >= 1 && g - 1 < heavy.count ? heavy[g - 1] :
					    horizon && g == MESH_DRAWS && heavy.count != 0 ? heavy[heavy.count - 1] : mesh;
					/* (build 55) layers 2 and 4 and the second horizon layer: each band in MESH_TURN_SPLIT draws,
					   mesh_big and the layer's own short shader in turn, draw by draw (96 long draws a frame among as
					   many short ones; the game: ~280 YR/Toon draws among ~30 short ones) */
					/* (build 61) layer 4 and the second horizon layer turn between mesh_big and mesh_swap (the vertex
					   program and the varyings change at each draw too, as in the game); layer 2 as build 55.
					   (build 63) layers 2 and 4 and both horizon layers turn between mesh_big and mesh_swap, in
					   MESH_TURN_SPLIT = 32 draws a band: 512 changes of the vertex program a frame, not 128 -- build 61/62
					   hung the GPU once in ~1,000 s with the port's fix off, the game 3-5 times in 30 minutes */
					const BOOL turns = big != nil && (g == 2 || g == 4 || g >= MESH_DRAWS);
					id<MTLRenderPipelineState> other = swap != nil ? swap : lp;
					const NSUInteger piece = mesh_indices / MESH_TURN_SPLIT;

					[e setRenderPipelineState:lp];
					[e setVertexBytes:m length:sizeof(m) atIndex:1];
					[e setStencilReferenceValue:200 + g];
					for (unsigned band = 0; band < MESH_BANDS; band++) {
						[e setVertexBuffer:mesh_vb offset:band * mesh_band_bytes atIndex:0];
						if (!turns) {
							[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:mesh_indices
							    indexType:MTLIndexTypeUInt16 indexBuffer:mesh_ib indexBufferOffset:0];
							continue;
						}
						for (unsigned i = 0; i < MESH_TURN_SPLIT; i++) {
							[e setRenderPipelineState:i % 2 == 0 ? big : other];
							[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:piece
							    indexType:MTLIndexTypeUInt16 indexBuffer:mesh_ib indexBufferOffset:i * piece * sizeof(uint16_t)];
						}
					}
				}
				[e setCullMode:MTLCullModeNone];
				/* (the tile draws' perf_vp reads buffer 1 again: its uniform part) */
				[e setVertexBytes:&pre length:sizeof(pre) atIndex:1];
				perf_draws(e, nil, ds, ^(id<MTLRenderCommandEncoder> e2, unsigned d) {
					[e2 setRenderPipelineState:d & 1 ? arrays : toon];
					if (d & 1) {
						uint32_t index = d;

						[e2 setFragmentBytes:&index length:sizeof(index) atIndex:1];
					} else {
						float c[4];

						toon_tint(d, c);
						[e2 setFragmentBytes:c length:sizeof(c) atIndex:1];
					}
				});
				[e endEncoding];
				memset(out.contents, 0, out.length);
				la_encode(b, kernel, seeds, out, N);
				CFTimeInterval at = CACurrentMediaTime();

				[b addCompletedHandler:^(id<MTLCommandBuffer> done) {
					double took = CACurrentMediaTime() - at, gpu = done.GPUEndTime - done.GPUStartTime;
					BOOL ok = done.status == MTLCommandBufferStatusCompleted;
					BOOL right = ok && memcmp(out.contents, answers.bytes, answers.length) == 0;

					@synchronized (tally) {
						tally.completed++;
						tally.worst = fmax(tally.worst, took);
						if (!ok) {
							tally.failed++;
							if (tally.firstFailure == nil) {
								tally.firstFailure = [NSString stringWithFormat:@"%@: status %ld%@", done.label,
								    (long)done.status, done.error != nil ? [NSString stringWithFormat:@": %@",
								    done.error.localizedDescription] : @""];
							}
						} else {
							tally.worstGPU = fmax(tally.worstGPU, gpu);
							[tally.gpu appendBytes:&gpu length:sizeof(gpu)];
							tally.wrong += !right;
						}
						tally.slow += took > STRESS_SLOW_S;
					}
					dispatch_semaphore_signal(slots);
				}];
				[b commit];
				committed++;
			}
		}
		dispatch_semaphore_signal(over);
	});
	if (dispatch_semaphore_wait(over, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((length + 30) * NSEC_PER_SEC))) != 0) {
		[t fail:@"the frames had not ended %.0f s after they began: %u committed, %u completed (a commit or an encoder "
		    "that never returns)", length + 30, committed, tally.completed];
		return;
	}
	/* the last ones in flight back */
	for (unsigned i = 0; i < STRESS_IN_FLIGHT && stuck == nil; i++) {
		if (dispatch_semaphore_wait(slots, dispatch_time(DISPATCH_TIME_NOW, 10 * (int64_t)NSEC_PER_SEC)) != 0) {
			stuck = [NSString stringWithFormat:@"the last command buffers did not come back in 10 s (%u committed)",
			    committed];
		}
	}
	double seconds = CFAbsoluteTimeGetCurrent() - began, median = 0;
	unsigned completed, failed, slow, wrong;
	NSString *failure;

	@synchronized (tally) {
		NSMutableData *g = [tally.gpu mutableCopy];

		completed = tally.completed, failed = tally.failed, slow = tally.slow, wrong = tally.wrong;
		failure = tally.firstFailure;
		if (g.length >= sizeof(double)) {
			median = perf_median(g.mutableBytes, (int)(g.length / sizeof(double)));
		}
	}
	NSString *numbers = [NSString stringWithFormat:@"%u command buffers committed, %u completed in %.1f s (%.1f a "
	    "second, %u in flight at most), each %u layers of a dense mesh (%u triangles, 7 varyings, each layer %u draws of "
	    "16-bit indices, back faces culled; %lu layers with the heavy fragment shaders mesh_h%u..%u; %s; the last %u "
	    "layers squeezed into rows 800-880) and 100 tile draws at 4x (perf_toon and perf_arrays in turn) and a %u-thread "
	    "local_arrays dispatch; the longest %.3f s from commit to completion (gate %.0f s), GPU %.1f ms median, %.1f ms "
	    "the longest", committed, completed, seconds, completed / seconds, STRESS_IN_FLIGHT, MESH_DRAWS + MESH_HORIZON,
	    MESH_COLS * MESH_ROWS * 2, MESH_BANDS, (unsigned long)heavy.count + (heavy.count != 0), MESH_HEAVY_FIRST,
	    MESH_HEAVY_FIRST + MESH_HEAVY_STEP * (MESH_HEAVY_KINDS - 1),
	    big == nil ? "no mesh_big" : swap != nil ? "4 layers in 32 draws a band, the long fragment shader mesh_big (~9,000 "
	    "instructions, branches) and mesh_swap (another vertex program, 2 varyings) in turn" : "4 layers in 32 draws a "
	    "band, the long fragment shader mesh_big (~9,000 instructions, branches) and a short one in turn", MESH_HORIZON, (unsigned)N, tally.worst,
	    STRESS_SLOW_S, median * 1000, tally.worstGPU * 1000];
	/* (build 50) the hangs the kernel counted meanwhile: one is this run's frames, or another app's at the same time;
	 * (build 62) after a failed, slow or stuck buffer, the kernel's word first (hakios_hangs_settled(): up to 10 s) */
	const BOOL troubled = stuck != nil || failed != 0 || slow != 0;
	const unsigned hung = counted && (troubled ? hakios_hangs_settled(hangs_before, 10, &hangs_after) :
	    hakios_number("kern.hakios.gpu_hangs", &hangs_after)) && hangs_after > hangs_before ? hangs_after - hangs_before : 0;

	if (length != STRESS_SECONDS) {
		[t note:@"%.0f s asked for (systemcheck://metal/stress?seconds=)", length];
	}
	if (hung != 0) {
		[t fail:@"the GPU hung %u time%s during the frames (kern.hakios.gpu_hangs %u -> %u; the kernel reset it and threw "
		    "the work away)%@: %@", hung, hung == 1 ? "" : "s", hangs_before, hangs_after, stuck != nil ? [@"; "
		    stringByAppendingString:stuck] : failure != nil ? [@"; the first failed " stringByAppendingString:failure] :
		    @"", numbers];
	} else if (stuck != nil) {
		[t fail:@"%@: %@", stuck, numbers];
	} else if (failed != 0 || slow != 0 || wrong != 0 || completed == 0) {
		[t fail:@"%u failed%@, %u slower than %.0f s, %u with wrong words: %@", failed, failure != nil ? [NSString
		    stringWithFormat:@" (the first %@)", failure] : @"", slow, STRESS_SLOW_S, wrong, numbers];
	} else {
		[t pass:@"none failed, none slow, every dispatch right: %@", numbers];
	}
}

#pragma mark the Scene's driver bugs of 12-22, each a case (build 41)

/*
 * Tonight's Scene tab (scene.m) found, with known answers of its own, what no case here had: a 2D texture sampled at
 * its raw varying through a sampler at another index read zeros (the tonemap pass, the bloom's centre taps -- a
 * texture and a sampler of the same index read right); a half4 [[flat]] varying written 32 bits a component and read
 * as 16-bit halves (metal_vs_out32); a float target's value clamped to 1 (the bloom's prefilter, 1.075 -> 1); and the
 * GPU times of command buffers that finish together landing on one of them. Each bug's class is a case here, with
 * exact answers computed here and every failure naming what it read and what it wanted; with them the 3D texture's
 * paths (sound on the phone, a suspect for a night), the four packed 16-bit formats in Apple's layout (hk 65885e8b:
 * the words an Apple M4 stored for clears, as metal2vulkan recorded them), and linear samples at the edges.
 */

/* a library of one case's source, compiled once (nil with FAIL said) */
static id<MTLLibrary>
gate_library(MetalTest *t, NSString *source, id<MTLLibrary> __strong *cache)
{
	NSError *error = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return nil;
	}
	if (*cache == nil && (*cache = [g_device newLibraryWithSource:source options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
	}
	return *cache;
}

/* gate_v (or vs) with fs into one colour attachment of format, one sample */
static id<MTLRenderPipelineState>
gate_pipe(id<MTLLibrary> lib, NSString *vs, NSString *fs, MTLPixelFormat format, NSString **problem)
{
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> pipe;
	NSError *error = nil;

	p.label = fs;
	p.vertexFunction = [lib newFunctionWithName:vs];
	p.fragmentFunction = [lib newFunctionWithName:fs];
	p.colorAttachments[0].pixelFormat = format;
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		*problem = [NSString stringWithFormat:@"no function %@", p.vertexFunction == nil ? vs : fs];
		return nil;
	}
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		*problem = [NSString stringWithFormat:@"the %@ pipeline (format %lu) was refused: %@", fs, (unsigned long)format,
		    error.localizedDescription ?: @"nil, no error"];
	}
	return pipe;
}

static id<MTLComputePipelineState>
gate_kernel(id<MTLLibrary> lib, NSString *name, NSString **problem)
{
	id<MTLFunction> f = [lib newFunctionWithName:name];
	id<MTLComputePipelineState> k;
	NSError *error = nil;

	if (f == nil) {
		*problem = [NSString stringWithFormat:@"no function %@", name];
		return nil;
	}
	if ((k = [g_device newComputePipelineStateWithFunction:f error:&error]) == nil) {
		*problem = [NSString stringWithFormat:@"the %@ kernel was refused: %@", name,
		    error.localizedDescription ?: @"nil, no error"];
	}
	return k;
}

static id<MTLTexture>
gate_texture(MTLPixelFormat format, unsigned w, unsigned h, MTLTextureUsage usage)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h
	    mipmapped:NO];

	d.usage = usage;
	d.storageMode = MTLStorageModeShared;
	return [g_device newTextureWithDescriptor:d];
}

static id<MTLSamplerState>
gate_sampler(MTLSamplerMinMagFilter filter, MTLSamplerAddressMode mode)
{
	MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];

	d.minFilter = d.magFilter = filter;
	d.sAddressMode = d.tAddressMode = d.rAddressMode = mode;
	return [g_device newSamplerStateWithDescriptor:d];
}

/* a render pass over target, cleared (first) or loaded; viewport and pipeline left to the caller */
static id<MTLRenderCommandEncoder>
gate_pass(id<MTLCommandBuffer> b, id<MTLTexture> target, BOOL clear)
{
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];

	p.colorAttachments[0].texture = target;
	p.colorAttachments[0].loadAction = clear ? MTLLoadActionClear : MTLLoadActionLoad;
	p.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.5, 0.5, 0.5);
	p.colorAttachments[0].storeAction = MTLStoreActionStore;
	return [b renderCommandEncoderWithDescriptor:p];
}

static void
gate_pixel(id<MTLRenderCommandEncoder> e, unsigned x, unsigned y)
{
	[e setViewport:(MTLViewport){ x, y, 1, 1, 0, 1 }];
}

static NSString *
gate_f4(const float *v)
{
	return [NSString stringWithFormat:@"%.4g %.4g %.4g %.4g", v[0], v[1], v[2], v[3]];
}

/*
 * metal.sampler.index: 2D textures of two texels (A, B), each case's texture sampled through a sampler at the index the
 * case says, the others bound otherwise as decoys, at u = 1.25 nearest -- a clamp reads B, a repeat A, a clamp-to-zero
 * nothing -- so the texel says which sampler was used. Each case twice: the coordinate the raw varying (what a texture
 * prefetch takes) and the varying plus a constant 0. The tonemap pass's bug: texture 0 through sampler 1, nothing at
 * 0, read zeros at the raw varying.
 */
static NSString *const kGateSamplerSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct GateQuad {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"/* a triangle over the viewport with the same uv at each vertex: wherever it is read, the uv the constant says */\n"
"vertex GateQuad gate_v(uint vid [[vertex_id]], constant float4& uv [[buffer(0)]])\n"
"{\n"
"    GateQuad o;\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0;\n"
"    o.pos = float4(p, 0.0, 1.0);\n"
"    o.uv = uv.xy;\n"
"    return o;\n"
"}\n"
"\n"
"/* ---- metal.sampler.index: texture T through sampler S, at the raw varying (_r) and at a computed one (_c) ---- */\n"
"#define GATE_SI(NAME, T, S) \\\n"
"fragment float4 gate_si_##NAME##_r(GateQuad in [[stage_in]], texture2d<float> tex [[texture(T)]], \\\n"
"    sampler smp [[sampler(S)]]) \\\n"
"{ \\\n"
"    return tex.sample(smp, in.uv); \\\n"
"} \\\n"
"fragment float4 gate_si_##NAME##_c(GateQuad in [[stage_in]], texture2d<float> tex [[texture(T)]], \\\n"
"    sampler smp [[sampler(S)]], constant float4& off [[buffer(0)]]) \\\n"
"{ \\\n"
"    return tex.sample(smp, in.uv + off.xy); \\\n"
"}\n"
"GATE_SI(t0s0, 0, 0)\n"
"GATE_SI(t0s1, 0, 1)\n"
"GATE_SI(t1s1, 1, 1)\n"
"GATE_SI(t1s0, 1, 0)\n"
"GATE_SI(t0s2, 0, 2)\n"
"GATE_SI(t0s3, 0, 3)\n"
"GATE_SI(t2s3, 2, 3)\n"
"GATE_SI(t0s15, 0, 15)\n"
"\n"
"/* two textures, each through the other's index; and a bound sampler beside a constexpr one */\n"
"fragment float4 gate_si_two_r(GateQuad in [[stage_in]], texture2d<float> a [[texture(0)]],\n"
"    texture2d<float> b [[texture(1)]], sampler sa [[sampler(1)]], sampler sb [[sampler(0)]])\n"
"{\n"
"    float4 x = a.sample(sa, in.uv);\n"
"    float4 y = b.sample(sb, in.uv);\n"
"    return float4(x.x, x.y, y.x, y.z);\n"
"}\n"
"\n"
"fragment float4 gate_si_two_c(GateQuad in [[stage_in]], texture2d<float> a [[texture(0)]],\n"
"    texture2d<float> b [[texture(1)]], sampler sa [[sampler(1)]], sampler sb [[sampler(0)]],\n"
"    constant float4& off [[buffer(0)]])\n"
"{\n"
"    float4 x = a.sample(sa, in.uv + off.xy);\n"
"    float4 y = b.sample(sb, in.uv + off.xy);\n"
"    return float4(x.x, x.y, y.x, y.z);\n"
"}\n"
"\n"
"fragment float4 gate_si_mixed_r(GateQuad in [[stage_in]], texture2d<float> a [[texture(0)]],\n"
"    texture2d<float> b [[texture(1)]], sampler sa [[sampler(1)]])\n"
"{\n"
"    constexpr sampler k(coord::normalized, filter::nearest, address::repeat);\n"
"    float4 x = a.sample(sa, in.uv);\n"
"    float4 y = b.sample(k, in.uv);\n"
"    return float4(x.x, x.y, y.x, y.z);\n"
"}\n"
"\n"
"fragment float4 gate_si_mixed_c(GateQuad in [[stage_in]], texture2d<float> a [[texture(0)]],\n"
"    texture2d<float> b [[texture(1)]], sampler sa [[sampler(1)]], constant float4& off [[buffer(0)]])\n"
"{\n"
"    constexpr sampler k(coord::normalized, filter::nearest, address::repeat);\n"
"    float4 x = a.sample(sa, in.uv + off.xy);\n"
"    float4 y = b.sample(k, in.uv + off.xy);\n"
"    return float4(x.x, x.y, y.x, y.z);\n"
"}\n";

enum { GS_NONE, GS_CLAMP, GS_REPEAT, GS_ZERO };

static void
test_metal_sampler_index(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kGateSamplerSource, &cache);
	static const uint8_t texels[3][2][4] = { { { 255, 0, 0, 255 }, { 0, 255, 0, 255 } },
		{ { 0, 0, 255, 255 }, { 255, 255, 0, 255 } }, { { 0, 255, 255, 255 }, { 255, 0, 255, 255 } } };
	static const struct {
		const char *fn, *what;
		int bind[16];
		int tex[3];
		uint8_t want[4];
	} cases[] = {
		{ "t0s0", "texture 0 by sampler 0", { GS_CLAMP }, { 0, -1, -1 }, { 0, 255, 0, 255 } },
		{ "t0s1", "texture 0 by sampler 1, nothing at 0", { GS_NONE, GS_CLAMP }, { 0, -1, -1 }, { 0, 255, 0, 255 } },
		{ "t1s1", "texture 1 by sampler 1", { GS_NONE, GS_REPEAT }, { -1, 1, -1 }, { 0, 0, 255, 255 } },
		{ "t1s0", "texture 1 by sampler 0 (a clamp at 1)", { GS_REPEAT, GS_CLAMP }, { -1, 1, -1 }, { 0, 0, 255, 255 } },
		{ "t0s2", "texture 0 by sampler 2, the only one bound", { GS_NONE, GS_NONE, GS_CLAMP }, { 0, -1, -1 },
		    { 0, 255, 0, 255 } },
		{ "t0s3", "texture 0 by sampler 3 (a repeat at 0, nothing at 1 and 2)", { GS_REPEAT, GS_NONE, GS_NONE, GS_CLAMP },
		    { 0, -1, -1 }, { 0, 255, 0, 255 } },
		{ "t2s3", "texture 2 by sampler 3 (0 and 2 bound otherwise)", { GS_REPEAT, GS_NONE, GS_ZERO, GS_CLAMP },
		    { -1, -1, 2 }, { 255, 0, 255, 255 } },
		{ "t0s15", "texture 0 by sampler 15, the last (a clamp at 0)", { GS_CLAMP, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
		    0, GS_REPEAT }, { 0, -1, -1 }, { 255, 0, 0, 255 } },
		{ "two", "texture 0 by sampler 1 and texture 1 by sampler 0 in one function", { GS_REPEAT, GS_CLAMP },
		    { 0, 1, -1 }, { 0, 255, 0, 255 } },
		{ "mixed", "texture 0 by bound sampler 1 and texture 1 by a constexpr repeat", { GS_NONE, GS_CLAMP },
		    { 0, 1, -1 }, { 0, 255, 0, 255 } },
	};
	const unsigned n = (unsigned)(sizeof(cases) / sizeof(cases[0]));
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	id<MTLTexture> tex[3], target;
	id<MTLSamplerState> samplers[4];
	const float uv[4] = { 1.25f, 0.5f, 0, 0 }, off[4] = { 0, 0, 0, 0 };
	uint8_t px[32 * 4];         /* (2 * n pixels) */

	if (lib == nil) {
		return;
	}
	for (int k = 0; k < 3; k++) {
		tex[k] = gate_texture(MTLPixelFormatRGBA8Unorm, 2, 1, MTLTextureUsageShaderRead);
		[tex[k] replaceRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0 withBytes:texels[k] bytesPerRow:8];
	}
	samplers[GS_NONE] = nil;
	samplers[GS_CLAMP] = gate_sampler(MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeClampToEdge);
	samplers[GS_REPEAT] = gate_sampler(MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeRepeat);
	samplers[GS_ZERO] = gate_sampler(MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeClampToZero);
	target = gate_texture(MTLPixelFormatRGBA8Unorm, 2 * n, 1, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	if (target == nil || samplers[GS_ZERO] == nil) {
		[t fail:@"no target or sampler states"];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLCommandBuffer> b = [queue commandBuffer];

	/* (each in a pass of its own: what one binds is not left bound for the next) */
	for (unsigned c = 0; c < 2 * n; c++) {
		const unsigned k = c / 2;
		const BOOL raw = c % 2 == 0;
		NSString *fs = [NSString stringWithFormat:@"gate_si_%s_%s", cases[k].fn, raw ? "r" : "c"];
		id<MTLRenderPipelineState> pipe = gate_pipe(lib, @"gate_v", fs, MTLPixelFormatRGBA8Unorm, &problem);
		id<MTLRenderCommandEncoder> e;

		if (pipe == nil) {
			[t fail:@"%@", problem];
			return;
		}
		e = gate_pass(b, target, c == 0);
		gate_pixel(e, c, 0);
		[e setRenderPipelineState:pipe];
		[e setVertexBytes:uv length:sizeof(uv) atIndex:0];
		[e setFragmentBytes:off length:sizeof(off) atIndex:0];
		for (int i = 0; i < 3; i++) {
			if (cases[k].tex[i] >= 0) {
				[e setFragmentTexture:tex[cases[k].tex[i]] atIndex:(NSUInteger)i];
			}
		}
		for (int i = 0; i < 16; i++) {
			if (cases[k].bind[i] != GS_NONE) {
				[e setFragmentSamplerState:samplers[cases[k].bind[i]] atIndex:(NSUInteger)i];
			}
		}
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
	}
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:sizeof(px) fromRegion:MTLRegionMake2D(0, 0, 2 * n, 1) mipmapLevel:0];
	for (unsigned c = 0; c < 2 * n; c++) {
		const unsigned k = c / 2;
		const uint8_t *g = px + c * 4, *w = cases[k].want;

		if (abs(g[0] - w[0]) > 1 || abs(g[1] - w[1]) > 1 || abs(g[2] - w[2]) > 1 || abs(g[3] - w[3]) > 1) {
			[bad addObject:[NSString stringWithFormat:@"%s, %s: %u %u %u %u, want %u %u %u %u", cases[k].what,
			    c % 2 == 0 ? "at the raw varying" : "at a computed coordinate", g[0], g[1], g[2], g[3], w[0], w[1], w[2],
			    w[3]]];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%lu of %u wrong (A/B texels read by a repeat/clamp, 0 0 0 0 by a clamp-to-zero or nothing): %@",
		    (unsigned long)bad.count, 2 * n, [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"%u samples right: textures 0-2 through samplers 0, 1, 2, 3 and 15 (alone, and with others bound as "
	    "decoys), two in one function, a bound sampler beside a constexpr one -- each at the raw varying and at a computed "
	    "coordinate", 2 * n];
}

/*
 * metal.varying.matrix: one value of each type vertex to fragment, flat and smooth (and centroid, and without
 * perspective, for the 4-wide ones), constant over the triangle, so that every interpolation must give it back: the
 * floating ones into RGBA32Float (half4 and float4 also into RGBA16Float and RG11B10Float), the 16- and 32-bit integers
 * (flat) into RGBA32Sint / RGBA32Uint. The Scene's bug: half4 [[flat]] read (0, 1.75, 0, 1.625) for (0.5, 0.25,
 * 0.125, 1) -- each 32-bit float the vertex stage stored read as two halves.
 */
static NSString *const kGateVaryingSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.varying.matrix: a value of each type by each interpolation, vertex to fragment ---- */\n"
"#define GATE_FLAT [[flat]]\n"
"#define GATE_SMOOTH\n"
"#define GATE_CENTROID [[centroid_perspective]]\n"
"#define GATE_NOPERSP [[center_no_perspective]]\n"
"#define GATE_VARY(NAME, T, ATTR, IN, OUT, RT) \\\n"
"struct GateV_##NAME { \\\n"
"    float4 pos [[position]]; \\\n"
"    T v ATTR; \\\n"
"}; \\\n"
"vertex GateV_##NAME gate_vv_##NAME(uint vid [[vertex_id]], constant float4& f [[buffer(0)]], \\\n"
"    constant int4& i [[buffer(1)]], constant uint4& u [[buffer(2)]]) \\\n"
"{ \\\n"
"    GateV_##NAME o; \\\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0; \\\n"
"    o.pos = float4(p, 0.0, 1.0); \\\n"
"    o.v = IN; \\\n"
"    return o; \\\n"
"} \\\n"
"fragment RT gate_vf_##NAME(GateV_##NAME in [[stage_in]]) \\\n"
"{ \\\n"
"    return OUT; \\\n"
"}\n"
"GATE_VARY(half_f, half, GATE_FLAT, half(f.x), float4(float(in.v), 0.0, 0.0, 0.0), float4)\n"
"GATE_VARY(half_s, half, GATE_SMOOTH, half(f.x), float4(float(in.v), 0.0, 0.0, 0.0), float4)\n"
"GATE_VARY(half2_f, half2, GATE_FLAT, half2(f.xy), float4(float2(in.v), 0.0, 0.0), float4)\n"
"GATE_VARY(half2_s, half2, GATE_SMOOTH, half2(f.xy), float4(float2(in.v), 0.0, 0.0), float4)\n"
"GATE_VARY(half3_f, half3, GATE_FLAT, half3(f.xyz), float4(float3(in.v), 0.0), float4)\n"
"GATE_VARY(half3_s, half3, GATE_SMOOTH, half3(f.xyz), float4(float3(in.v), 0.0), float4)\n"
"GATE_VARY(half4_f, half4, GATE_FLAT, half4(f), float4(in.v), float4)\n"
"GATE_VARY(half4_s, half4, GATE_SMOOTH, half4(f), float4(in.v), float4)\n"
"GATE_VARY(half4_c, half4, GATE_CENTROID, half4(f), float4(in.v), float4)\n"
"GATE_VARY(half4_n, half4, GATE_NOPERSP, half4(f), float4(in.v), float4)\n"
"GATE_VARY(float_f, float, GATE_FLAT, f.x, float4(in.v, 0.0, 0.0, 0.0), float4)\n"
"GATE_VARY(float_s, float, GATE_SMOOTH, f.x, float4(in.v, 0.0, 0.0, 0.0), float4)\n"
"GATE_VARY(float2_f, float2, GATE_FLAT, f.xy, float4(in.v, 0.0, 0.0), float4)\n"
"GATE_VARY(float2_s, float2, GATE_SMOOTH, f.xy, float4(in.v, 0.0, 0.0), float4)\n"
"GATE_VARY(float3_f, float3, GATE_FLAT, f.xyz, float4(in.v, 0.0), float4)\n"
"GATE_VARY(float3_s, float3, GATE_SMOOTH, f.xyz, float4(in.v, 0.0), float4)\n"
"GATE_VARY(float4_f, float4, GATE_FLAT, f, in.v, float4)\n"
"GATE_VARY(float4_s, float4, GATE_SMOOTH, f, in.v, float4)\n"
"GATE_VARY(float4_c, float4, GATE_CENTROID, f, in.v, float4)\n"
"GATE_VARY(float4_n, float4, GATE_NOPERSP, f, in.v, float4)\n"
"GATE_VARY(short_f, short, GATE_FLAT, short(i.x), int4(int(in.v), 0, 0, 0), int4)\n"
"GATE_VARY(short2_f, short2, GATE_FLAT, short2(i.xy), int4(int2(in.v), 0, 0), int4)\n"
"GATE_VARY(short4_f, short4, GATE_FLAT, short4(i), int4(in.v), int4)\n"
"GATE_VARY(int_f, int, GATE_FLAT, i.x, int4(in.v, 0, 0, 0), int4)\n"
"GATE_VARY(int4_f, int4, GATE_FLAT, i, in.v, int4)\n"
"GATE_VARY(ushort_f, ushort, GATE_FLAT, ushort(u.x), uint4(uint(in.v), 0u, 0u, 0u), uint4)\n"
"GATE_VARY(ushort2_f, ushort2, GATE_FLAT, ushort2(u.xy), uint4(uint2(in.v), 0u, 0u), uint4)\n"
"GATE_VARY(ushort4_f, ushort4, GATE_FLAT, ushort4(u), uint4(in.v), uint4)\n"
"GATE_VARY(uint_f, uint, GATE_FLAT, u.x, uint4(in.v, 0u, 0u, 0u), uint4)\n"
"GATE_VARY(uint4_f, uint4, GATE_FLAT, u, in.v, uint4)\n";

static void
test_metal_varying_matrix(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kGateVaryingSource, &cache);
	static const float fv[4] = { 0.5f, -0.25f, 0.125f, 2.0f };
	static const int32_t iv[4] = { -3, 7, 30000, -20000 };
	static const uint32_t uv[4] = { 3, 7, 40000, 65000 };
	static const struct {
		const char *name, *what;
		int kind;               /* 0 floating, 1 signed, 2 unsigned */
		int n;                  /* components */
		int interp;             /* 0 flat, 1 smooth, 2 centroid, 3 no perspective */
		int half;
	} cases[] = {
		{ "half_f", "half", 0, 1, 0, 1 }, { "half_s", "half", 0, 1, 1, 1 },
		{ "half2_f", "half2", 0, 2, 0, 1 }, { "half2_s", "half2", 0, 2, 1, 1 },
		{ "half3_f", "half3", 0, 3, 0, 1 }, { "half3_s", "half3", 0, 3, 1, 1 },
		{ "half4_f", "half4", 0, 4, 0, 1 }, { "half4_s", "half4", 0, 4, 1, 1 },
		{ "half4_c", "half4", 0, 4, 2, 1 }, { "half4_n", "half4", 0, 4, 3, 1 },
		{ "float_f", "float", 0, 1, 0, 0 }, { "float_s", "float", 0, 1, 1, 0 },
		{ "float2_f", "float2", 0, 2, 0, 0 }, { "float2_s", "float2", 0, 2, 1, 0 },
		{ "float3_f", "float3", 0, 3, 0, 0 }, { "float3_s", "float3", 0, 3, 1, 0 },
		{ "float4_f", "float4", 0, 4, 0, 0 }, { "float4_s", "float4", 0, 4, 1, 0 },
		{ "float4_c", "float4", 0, 4, 2, 0 }, { "float4_n", "float4", 0, 4, 3, 0 },
		{ "short_f", "short", 1, 1, 0, 0 }, { "short2_f", "short2", 1, 2, 0, 0 }, { "short4_f", "short4", 1, 4, 0, 0 },
		{ "int_f", "int", 1, 1, 0, 0 }, { "int4_f", "int4", 1, 4, 0, 0 },
		{ "ushort_f", "ushort", 2, 1, 0, 0 }, { "ushort2_f", "ushort2", 2, 2, 0, 0 },
		{ "ushort4_f", "ushort4", 2, 4, 0, 0 }, { "uint_f", "uint", 2, 1, 0, 0 }, { "uint4_f", "uint4", 2, 4, 0, 0 },
	};
	static const char *const interps[4] = { "[[flat]]", "smooth", "[[centroid_perspective]]", "[[center_no_perspective]]" };
	/* the targets: the floating ones (and the same four 4-wide ones into RGBA16Float and RG11B10Float), the integers */
	static const struct {
		MTLPixelFormat format;
		const char *name;
		int kind;
		BOOL fourOnly;          /* half4 and float4 flat and smooth only */
	} targets[] = {
		{ MTLPixelFormatRGBA32Float, "RGBA32Float", 0, NO }, { MTLPixelFormatRGBA16Float, "RGBA16Float", 0, YES },
		{ MTLPixelFormatRG11B10Float, "RG11B10Float", 0, YES }, { MTLPixelFormatRGBA32Sint, "RGBA32Sint", 1, NO },
		{ MTLPixelFormatRGBA32Uint, "RGBA32Uint", 2, NO },
	};
	const unsigned n = (unsigned)(sizeof(cases) / sizeof(cases[0]));
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	unsigned checked = 0;

	if (lib == nil) {
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];

	for (unsigned tg = 0; tg < sizeof(targets) / sizeof(targets[0]); tg++) {
		int which[64], m = 0;

		for (unsigned k = 0; k < n; k++) {
			BOOL four = cases[k].n == 4 && cases[k].interp < 2 && cases[k].kind == 0;

			if (cases[k].kind == targets[tg].kind && (!targets[tg].fourOnly || four)) {
				which[m++] = (int)k;
			}
		}
		id<MTLTexture> target = gate_texture(targets[tg].format, (unsigned)m, 1,
		    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLRenderCommandEncoder> e;

		if (target == nil) {
			[bad addObject:[NSString stringWithFormat:@"no %s target", targets[tg].name]];
			continue;
		}
		e = gate_pass(b, target, YES);
		[e setVertexBytes:fv length:sizeof(fv) atIndex:0];
		[e setVertexBytes:iv length:sizeof(iv) atIndex:1];
		[e setVertexBytes:uv length:sizeof(uv) atIndex:2];
		for (int j = 0; j < m; j++) {
			NSString *vs = [NSString stringWithFormat:@"gate_vv_%s", cases[which[j]].name];
			NSString *fs = [NSString stringWithFormat:@"gate_vf_%s", cases[which[j]].name];
			id<MTLRenderPipelineState> pipe = gate_pipe(lib, vs, fs, targets[tg].format, &problem);

			if (pipe == nil) {
				[bad addObject:problem];
				continue;
			}
			gate_pixel(e, (unsigned)j, 0);
			[e setRenderPipelineState:pipe];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", targets[tg].name, problem]];
			continue;
		}
		for (int j = 0; j < m; j++) {
			const int k = which[j];
			double got[4] = { 0, 0, 0, 0 }, want[4] = { 0, 0, 0, 0 };
			BOOL off = NO;

			if (targets[tg].format == MTLPixelFormatRGBA32Float) {
				float v[4];

				[target getBytes:v bytesPerRow:16 * (NSUInteger)m fromRegion:MTLRegionMake2D((NSUInteger)j, 0, 1, 1)
				    mipmapLevel:0];
				for (int c = 0; c < 4; c++) {
					got[c] = v[c];
				}
			} else if (targets[tg].format == MTLPixelFormatRGBA16Float) {
				__fp16 v[4];

				[target getBytes:v bytesPerRow:8 * (NSUInteger)m fromRegion:MTLRegionMake2D((NSUInteger)j, 0, 1, 1)
				    mipmapLevel:0];
				for (int c = 0; c < 4; c++) {
					got[c] = (float)v[c];
				}
			} else if (targets[tg].format == MTLPixelFormatRG11B10Float) {
				uint32_t w;

				[target getBytes:&w bytesPerRow:4 * (NSUInteger)m fromRegion:MTLRegionMake2D((NSUInteger)j, 0, 1, 1)
				    mipmapLevel:0];
				got[0] = small_float(w & 0x7ff, 6);
				got[1] = small_float((w >> 11) & 0x7ff, 6);
				got[2] = small_float(w >> 22, 5);
			} else if (targets[tg].kind == 1) {
				int32_t v[4];

				[target getBytes:v bytesPerRow:16 * (NSUInteger)m fromRegion:MTLRegionMake2D((NSUInteger)j, 0, 1, 1)
				    mipmapLevel:0];
				for (int c = 0; c < 4; c++) {
					got[c] = v[c];
				}
			} else {
				uint32_t v[4];

				[target getBytes:v bytesPerRow:16 * (NSUInteger)m fromRegion:MTLRegionMake2D((NSUInteger)j, 0, 1, 1)
				    mipmapLevel:0];
				for (int c = 0; c < 4; c++) {
					got[c] = v[c];
				}
			}
			for (int c = 0; c < cases[k].n; c++) {
				/* (build 42) each side as a double: `int ? int : unsigned` is unsigned in C, so build 41 wanted
				 * 4294967293 where the driver had rightly written -3 (short, int, int4 flat, on the K40 port) */
				want[c] = cases[k].kind == 0 ? (double)fv[c] : cases[k].kind == 1 ? (double)iv[c] : (double)uv[c];
			}
			if (targets[tg].format == MTLPixelFormatRG11B10Float) {
				want[1] = fmax(want[1], 0);     /* (no sign there) */
				want[3] = 0;
				got[3] = 0;
			}
			for (int c = 0; c < 4; c++) {
				double tol = cases[k].interp == 0 || cases[k].kind != 0 ? 0 : (cases[k].half ? 2e-3 : 1e-5) *
				    fmax(1, fabs(want[c]));

				off |= fabs(got[c] - want[c]) > tol;
			}
			checked++;
			if (off) {
				[bad addObject:[NSString stringWithFormat:@"%s %s into %s: %.6g %.6g %.6g %.6g, want %.6g %.6g %.6g %.6g",
				    cases[k].what, interps[cases[k].interp], targets[tg].name, got[0], got[1], got[2], got[3], want[0],
				    want[1], want[2], want[3]]];
			}
		}
	}
	if (bad.count != 0) {
		[t fail:@"%lu of %u wrong: %@", (unsigned long)bad.count, checked, [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"%u right: half..half4, float..float4 flat and smooth (the 4-wide also centroid and without perspective), "
	    "short/ushort/int/uint flat; RGBA32Float, RGBA16Float, RG11B10Float, RGBA32Sint, RGBA32Uint", checked];
}

/*
 * metal.target.float: a value from a constant -- (1.5, -0.5, 3, 2) -- into RGBA16Float, RG11B10Float (no sign: 0 for
 * -0.5) and RGBA32Float, where nothing may clamp it. The same function first into RGBA8Unorm (where it is clamped, as
 * it must be), then into the float formats: a driver that keeps one translation of a function whatever its target's
 * format clamps there too; a second function only ever used with float targets is the control. The Scene's bloom
 * prefilter read 1 for 1.075 in RGBA16Float.
 */
static NSString *const kGateTargetSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct GateQuad {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"/* a triangle over the viewport with the same uv at each vertex: wherever it is read, the uv the constant says */\n"
"vertex GateQuad gate_v(uint vid [[vertex_id]], constant float4& uv [[buffer(0)]])\n"
"{\n"
"    GateQuad o;\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0;\n"
"    o.pos = float4(p, 0.0, 1.0);\n"
"    o.uv = uv.xy;\n"
"    return o;\n"
"}\n"
"\n"
"/* ---- metal.target.float: a value from a constant into float targets, unclamped ---- */\n"
"fragment float4 gate_float_out(constant float4& c [[buffer(0)]])\n"
"{\n"
"    return c;\n"
"}\n"
"\n"
"fragment float4 gate_float_out_b(constant float4& c [[buffer(0)]])\n"
"{\n"
"    return c * 2.0 - c;\n"
"}\n";

static void
test_metal_target_float(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kGateTargetSource, &cache);
	static const float c[4] = { 1.5f, -0.5f, 3.0f, 2.0f };
	static const struct {
		const char *fs;
		MTLPixelFormat format;
		const char *name;
	} runs[] = {
		{ "gate_float_out", MTLPixelFormatRGBA8Unorm, "RGBA8Unorm (first, clamped as it must be)" },
		{ "gate_float_out", MTLPixelFormatRGBA16Float, "RGBA16Float" },
		{ "gate_float_out", MTLPixelFormatRG11B10Float, "RG11B10Float" },
		{ "gate_float_out", MTLPixelFormatRGBA32Float, "RGBA32Float" },
		{ "gate_float_out_b", MTLPixelFormatRGBA16Float, "RGBA16Float (a function only ever used with floats)" },
		{ "gate_float_out_b", MTLPixelFormatRG11B10Float, "RG11B10Float (the same)" },
		{ "gate_float_out_b", MTLPixelFormatRGBA32Float, "RGBA32Float (the same)" },
	};
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	const float uv[4] = { 0, 0, 0, 0 };

	if (lib == nil) {
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];

	for (unsigned r = 0; r < sizeof(runs) / sizeof(runs[0]); r++) {
		/* (one at a time, the pipeline made just before its draw: the order is the point) */
		id<MTLRenderPipelineState> pipe = gate_pipe(lib, @"gate_v", @(runs[r].fs), runs[r].format, &problem);
		id<MTLTexture> target = gate_texture(runs[r].format, 1, 1, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLRenderCommandEncoder> e;
		float got[4] = { 0, 0, 0, 0 }, want[4] = { c[0], c[1], c[2], c[3] };

		if (pipe == nil || target == nil) {
			[bad addObject:pipe == nil ? problem : [NSString stringWithFormat:@"no %s target", runs[r].name]];
			continue;
		}
		e = gate_pass(b, target, YES);
		[e setRenderPipelineState:pipe];
		[e setVertexBytes:uv length:sizeof(uv) atIndex:0];
		[e setFragmentBytes:c length:sizeof(c) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", runs[r].name, problem]];
			continue;
		}
		if (runs[r].format == MTLPixelFormatRGBA8Unorm) {
			uint8_t v[4];

			[target getBytes:v bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
			for (int k = 0; k < 4; k++) {
				got[k] = v[k] / 255.0f;
				want[k] = fminf(fmaxf(c[k], 0), 1);
			}
		} else if (runs[r].format == MTLPixelFormatRGBA16Float) {
			__fp16 v[4];

			[target getBytes:v bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
			for (int k = 0; k < 4; k++) {
				got[k] = (float)v[k];
			}
		} else if (runs[r].format == MTLPixelFormatRG11B10Float) {
			uint32_t w;

			[target getBytes:&w bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
			got[0] = small_float(w & 0x7ff, 6);
			got[1] = small_float((w >> 11) & 0x7ff, 6);
			got[2] = small_float(w >> 22, 5);
			want[1] = 0;
			want[3] = got[3] = 0;
		} else {
			[target getBytes:got bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
		}
		if (fabsf(got[0] - want[0]) > 2e-3f || fabsf(got[1] - want[1]) > 2e-3f || fabsf(got[2] - want[2]) > 2e-3f ||
		    fabsf(got[3] - want[3]) > 2e-3f) {
			[bad addObject:[NSString stringWithFormat:@"%s by %s: %@, want %@", runs[r].name, runs[r].fs, gate_f4(got),
			    gate_f4(want)]];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"(1.5, -0.5, 3, 2) unclamped into RGBA16Float, RG11B10Float (0 for the -0.5) and RGBA32Float, after the same "
	    "function into RGBA8Unorm and from a function used with floats alone"];
}

/*
 * metal.sample.edge: a 4x1 RGBA16Float texture (red 0, 0.25, 0.5, 1) sampled linear at texel centres, between them, at
 * the edges and past them, by clamp-to-edge, clamp-to-zero, repeat and mirrored repeat -- in a kernel (constexpr
 * samplers) and in a fragment shader (sampler states bound at the texture's own index, the coordinate from a buffer) --
 * against the filter's arithmetic done here; then as a full-screen pass reads its source, at the raw varying of a
 * triangle over a 4- and an 8-pixel viewport (1:1: each pixel its texel exactly; 2x: the bloom's upsample). The Scene's
 * bloom blur with a step of 0 -- its source again, exactly -- read 0.18 for 0.25.
 */
static NSString *const kGateEdgeSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct GateQuad {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"/* a triangle over the viewport with the same uv at each vertex: wherever it is read, the uv the constant says */\n"
"vertex GateQuad gate_v(uint vid [[vertex_id]], constant float4& uv [[buffer(0)]])\n"
"{\n"
"    GateQuad o;\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0;\n"
"    o.pos = float4(p, 0.0, 1.0);\n"
"    o.uv = uv.xy;\n"
"    return o;\n"
"}\n"
"\n"
"/* ---- metal.sample.edge: linear samples at, between and past the texels, by each address mode ---- */\n"
"kernel void gate_edge_k(\n"
"    texture2d<float, access::sample> t [[texture(0)]],\n"
"    constant float2* coords [[buffer(0)]],\n"
"    device float4* out [[buffer(1)]],\n"
"    uint id [[thread_position_in_grid]])\n"
"{\n"
"    constexpr sampler sc(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    constexpr sampler sz(coord::normalized, filter::linear, address::clamp_to_zero);\n"
"    constexpr sampler sr(coord::normalized, filter::linear, address::repeat);\n"
"    constexpr sampler sm(coord::normalized, filter::linear, address::mirrored_repeat);\n"
"    float2 c = coords[id];\n"
"    out[id * 4u] = t.sample(sc, c, level(0.0));\n"
"    out[id * 4u + 1u] = t.sample(sz, c, level(0.0));\n"
"    out[id * 4u + 2u] = t.sample(sr, c, level(0.0));\n"
"    out[id * 4u + 3u] = t.sample(sm, c, level(0.0));\n"
"}\n"
"\n"
"/* the same through a bound sampler state, pixel x reading coords[x] */\n"
"fragment float4 gate_edge_f(GateQuad in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]],\n"
"    constant float2* coords [[buffer(0)]])\n"
"{\n"
"    return t.sample(s, coords[uint(in.pos.x)]);\n"
"}\n"
"\n"
"/* a full-screen pass's way: a triangle over the viewport, uv 0..1 across it (y down), sampled at the raw varying */\n"
"struct GateFull {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"vertex GateFull gate_full_v(uint vid [[vertex_id]])\n"
"{\n"
"    GateFull o;\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u));\n"
"    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"    o.uv = float2(p.x, 1.0 - p.y);\n"
"    return o;\n"
"}\n"
"\n"
"fragment float4 gate_edge_full(GateFull in [[stage_in]], texture2d<float> t [[texture(0)]],\n"
"    sampler s [[sampler(0)]])\n"
"{\n"
"    return t.sample(s, in.uv);\n"
"}\n";

#define EDGE_N  10

/* the texture's texel i (red and green) as an address mode m (0 clamp, 1 zero, 2 repeat, 3 mirror) reaches it */
static void
edge_texel(int i, int m, const float tex[4][4], float *out)
{
	if (m == 0) {
		i = i < 0 ? 0 : i > 3 ? 3 : i;
	} else if (m == 1) {
		if (i < 0 || i > 3) {
			memset(out, 0, 4 * sizeof(float));
			return;
		}
	} else if (m == 2) {
		i = ((i % 4) + 4) % 4;
	} else {
		int k = ((i % 8) + 8) % 8;

		i = k < 4 ? k : 7 - k;
	}
	memcpy(out, tex[i], 4 * sizeof(float));
}

/* the linear filter at u (v at the row's centre) by address mode m */
static void
edge_linear(float u, int m, const float tex[4][4], float *out)
{
	float x = u * 4 - 0.5f, f = x - floorf(x), a[4], b[4];
	int i0 = (int)floorf(x);

	edge_texel(i0, m, tex, a);
	edge_texel(i0 + 1, m, tex, b);
	for (int c = 0; c < 4; c++) {
		out[c] = a[c] + (b[c] - a[c]) * f;
	}
}

static void
test_metal_sample_edge(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kGateEdgeSource, &cache);
	static const float tex[4][4] = { { 0, 1, 0, 1 }, { 0.25f, 0.5f, 0.25f, 1 }, { 0.5f, 0.25f, 0.5f, 1 }, { 1, 0, 0.75f, 1 } };
	static const float us[EDGE_N] = { 0.125f, 0.375f, 0.25f, 0.5f, 0.0f, 1.0f, 1.25f, -0.25f, 0.875f, 0.625f };
	static const char *const modes[4] = { "clamp-to-edge", "clamp-to-zero", "repeat", "mirrored repeat" };
	const MTLSamplerAddressMode addr[4] = { MTLSamplerAddressModeClampToEdge, MTLSamplerAddressModeClampToZero,
		MTLSamplerAddressModeRepeat, MTLSamplerAddressModeMirrorRepeat };
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	float coords[EDGE_N][2], want[4][EDGE_N][4];

	if (lib == nil) {
		return;
	}
	for (int i = 0; i < EDGE_N; i++) {
		coords[i][0] = us[i];
		coords[i][1] = 0.5f;
		for (int m = 0; m < 4; m++) {
			edge_linear(us[i], m, tex, want[m][i]);
		}
	}
	id<MTLTexture> source = gate_texture(MTLPixelFormatRGBA16Float, 4, 1, MTLTextureUsageShaderRead);
	__fp16 half_texels[16];

	for (int i = 0; i < 16; i++) {
		half_texels[i] = (__fp16)tex[i / 4][i % 4];
	}
	[source replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:half_texels bytesPerRow:32];
	id<MTLComputePipelineState> k = gate_kernel(lib, @"gate_edge_k", &problem);
	id<MTLRenderPipelineState> pipe = k != nil ? gate_pipe(lib, @"gate_v", @"gate_edge_f", MTLPixelFormatRGBA32Float,
	    &problem) : nil;
	id<MTLRenderPipelineState> full = pipe != nil ? gate_pipe(lib, @"gate_full_v", @"gate_edge_full",
	    MTLPixelFormatRGBA32Float, &problem) : nil;
	/* (rows 0-3 the bound samplers by mode; 4 the texture 1:1 at the raw varying of a full-viewport triangle, 5 at 2x) */
	id<MTLTexture> target = gate_texture(MTLPixelFormatRGBA32Float, EDGE_N, 6,
	    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);

	if (full == nil || target == nil) {
		[t fail:@"%@", problem ?: @"no target"];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLCommandBuffer> b = [queue commandBuffer];
	id<MTLBuffer> cb = [g_device newBufferWithBytes:coords length:sizeof(coords) options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [g_device newBufferWithLength:EDGE_N * 4 * 16 options:MTLResourceStorageModeShared];
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];
	const float uv[4] = { 0, 0, 0, 0 };

	[c setComputePipelineState:k];
	[c setTexture:source atIndex:0];
	[c setBuffer:cb offset:0 atIndex:0];
	[c setBuffer:out offset:0 atIndex:1];
	[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(EDGE_N, 1, 1)];
	[c endEncoding];
	id<MTLRenderCommandEncoder> e = gate_pass(b, target, YES);

	[e setRenderPipelineState:pipe];
	[e setVertexBytes:uv length:sizeof(uv) atIndex:0];
	[e setFragmentTexture:source atIndex:0];
	[e setFragmentBuffer:cb offset:0 atIndex:0];
	for (int m = 0; m < 4; m++) {
		[e setViewport:(MTLViewport){ 0, m, EDGE_N, 1, 0, 1 }];
		[e setFragmentSamplerState:gate_sampler(MTLSamplerMinMagFilterLinear, addr[m]) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	}
	[e setRenderPipelineState:full];
	[e setFragmentSamplerState:gate_sampler(MTLSamplerMinMagFilterLinear, MTLSamplerAddressModeClampToEdge) atIndex:0];
	for (int r = 0; r < 2; r++) {
		[e setViewport:(MTLViewport){ 0, 4 + r, 4 << r, 1, 0, 1 }];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	}
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const float *kv = out.contents;
	float fv[6][EDGE_N][4];

	[target getBytes:fv bytesPerRow:EDGE_N * 16 fromRegion:MTLRegionMake2D(0, 0, EDGE_N, 6) mipmapLevel:0];
	for (int r = 0; r < 2; r++) {
		for (int x = 0; x < 4 << r; x++) {
			float w[4], u = (x + 0.5f) / (float)(4 << r);
			const float *h = fv[4 + r][x];

			edge_linear(u, 0, tex, w);
			if (fabsf(h[0] - w[0]) > 2e-3f || fabsf(h[1] - w[1]) > 2e-3f || fabsf(h[2] - w[2]) > 2e-3f ||
			    fabsf(h[3] - w[3]) > 2e-3f) {
				[bad addObject:[NSString stringWithFormat:@"a full-viewport pass %s, pixel %d (u %.4g at the raw "
				    "varying): %@, want %@", r == 0 ? "at 1:1" : "at 2x", x, u, gate_f4(h), gate_f4(w)]];
			}
		}
	}
	for (int m = 0; m < 4; m++) {
		for (int i = 0; i < EDGE_N; i++) {
			const float *w = want[m][i], *g = kv + (i * 4 + m) * 4, *h = fv[m][i];
			BOOL kOff = NO, fOff = NO;

			for (int ch = 0; ch < 4; ch++) {
				kOff |= fabsf(g[ch] - w[ch]) > 2e-3f;
				fOff |= fabsf(h[ch] - w[ch]) > 2e-3f;
			}
			if (kOff) {
				[bad addObject:[NSString stringWithFormat:@"a kernel's %s at u %.4g: %@, want %@", modes[m], us[i],
				    gate_f4(g), gate_f4(w)]];
			}
			if (fOff) {
				[bad addObject:[NSString stringWithFormat:@"a fragment shader's bound %s at u %.4g: %@, want %@", modes[m],
				    us[i], gate_f4(h), gate_f4(w)]];
			}
		}
	}
	if (bad.count != 0) {
		[t fail:@"%lu of %d wrong: %@", (unsigned long)bad.count, 2 * 4 * EDGE_N + 12,
		    [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"%d linear samples right (texel centres, between, at and past both edges) by clamp-to-edge, clamp-to-zero, "
	    "repeat and mirrored repeat, in a kernel and in a fragment shader; and a full-viewport pass's 12 pixels at the "
	    "raw varying, 1:1 and 2x", 2 * 4 * EDGE_N + 12];
}

/*
 * metal.texture3d: a 4x4x4 RGBA8Unorm texture, texel (x, y, z) = (85x, 85y, 85z, 255 - 16x), uploaded by
 * -replaceRegion: with rows and images padded (bytesPerRow 32, bytesPerImage 160); every texel read, sampled nearest and
 * linear at its centre (a kernel); sampled linear in a fragment shader at centres and between them; and a 3D texture
 * next to a 2D one in one fragment function (the Scene's suspect for a night: its LUT pass).
 */
static NSString *const kGate3DSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct GateQuad {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"/* a triangle over the viewport with the same uv at each vertex: wherever it is read, the uv the constant says */\n"
"vertex GateQuad gate_v(uint vid [[vertex_id]], constant float4& uv [[buffer(0)]])\n"
"{\n"
"    GateQuad o;\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0;\n"
"    o.pos = float4(p, 0.0, 1.0);\n"
"    o.uv = uv.xy;\n"
"    return o;\n"
"}\n"
"\n"
"/* ---- metal.texture3d ---- */\n"
"kernel void gate_3d_k(\n"
"    texture3d<float, access::read> r [[texture(0)]],\n"
"    texture3d<float, access::sample> s [[texture(1)]],\n"
"    device float4* out [[buffer(0)]],\n"
"    uint3 id [[thread_position_in_grid]])\n"
"{\n"
"    constexpr sampler sn(coord::normalized, filter::nearest, address::clamp_to_edge);\n"
"    constexpr sampler sl(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    uint i = (id.z * 4u + id.y) * 4u + id.x;\n"
"    float3 c = (float3(id) + 0.5) / 4.0;\n"
"    out[i * 3u] = r.read(id);\n"
"    out[i * 3u + 1u] = s.sample(sn, c, level(0.0));\n"
"    out[i * 3u + 2u] = s.sample(sl, c, level(0.0));\n"
"}\n"
"\n"
"/* a fragment shader: pixel x samples coords[x].xyz, linear */\n"
"fragment float4 gate_3d_f(GateQuad in [[stage_in]], texture3d<float> v [[texture(0)]], sampler sp [[sampler(0)]],\n"
"    constant float4* coords [[buffer(0)]])\n"
"{\n"
"    return v.sample(sp, coords[uint(in.pos.x)].xyz);\n"
"}\n"
"\n"
"/* a 3D texture next to a 2D one in one function: the 2D's red and green, the 3D's red and green */\n"
"fragment float4 gate_3d_mix_f(GateQuad in [[stage_in]], texture2d<float> plane [[texture(0)]],\n"
"    texture3d<float> v [[texture(1)]], sampler sp [[sampler(0)]], constant float4* coords [[buffer(0)]])\n"
"{\n"
"    float4 c = coords[uint(in.pos.x)];\n"
"    float4 a = plane.sample(sp, c.xy);\n"
"    float4 b = v.sample(sp, c.xyz);\n"
"    return float4(a.x, a.y, b.x, b.y);\n"
"}\n";

static void
tex3d_texel(int x, int y, int z, float *out)
{
	x = x < 0 ? 0 : x > 3 ? 3 : x;
	y = y < 0 ? 0 : y > 3 ? 3 : y;
	z = z < 0 ? 0 : z > 3 ? 3 : z;
	out[0] = 85 * x / 255.0f;
	out[1] = 85 * y / 255.0f;
	out[2] = 85 * z / 255.0f;
	out[3] = (255 - 16 * x) / 255.0f;
}

/* the trilinear filter at c, clamp-to-edge */
static void
tex3d_linear(const float *c, float *out)
{
	float t[3], f[3];
	int i0[3];

	for (int k = 0; k < 3; k++) {
		t[k] = c[k] * 4 - 0.5f;
		i0[k] = (int)floorf(t[k]);
		f[k] = t[k] - floorf(t[k]);
	}
	memset(out, 0, 4 * sizeof(float));
	for (int corner = 0; corner < 8; corner++) {
		float v[4], w = (corner & 1 ? f[0] : 1 - f[0]) * (corner & 2 ? f[1] : 1 - f[1]) * (corner & 4 ? f[2] : 1 - f[2]);

		tex3d_texel(i0[0] + (corner & 1), i0[1] + ((corner >> 1) & 1), i0[2] + ((corner >> 2) & 1), v);
		for (int k = 0; k < 4; k++) {
			out[k] += w * v[k];
		}
	}
}

static void
test_metal_texture3d(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kGate3DSource, &cache);
	static const uint8_t plane[2][2][4] = { { { 255, 0, 0, 255 }, { 0, 255, 0, 255 } },
		{ { 0, 0, 255, 255 }, { 255, 255, 255, 255 } } };
	static const float coords[8][4] = {
		{ 0.125f, 0.125f, 0.125f, 0 }, { 0.875f, 0.375f, 0.625f, 0 }, { 0.25f, 0.125f, 0.125f, 0 },
		{ 0.5f, 0.5f, 0.5f, 0 }, { 0.375f, 0.625f, 0.875f, 0 }, { 0.75f, 0.25f, 0.25f, 0 },
		{ 0.625f, 0.875f, 0.375f, 0 }, { 0.875f, 0.875f, 0.875f, 0 } };
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	uint8_t padded[160 * 4];
	int wrong = 0;

	if (lib == nil) {
		return;
	}
	d.textureType = MTLTextureType3D;
	d.pixelFormat = MTLPixelFormatRGBA8Unorm;
	d.width = d.height = d.depth = 4;
	d.usage = MTLTextureUsageShaderRead;
	id<MTLTexture> v = [g_device newTextureWithDescriptor:d];

	if (v == nil) {
		[t fail:@"no 4x4x4 RGBA8Unorm 3D texture"];
		return;
	}
	memset(padded, 0xee, sizeof(padded));
	for (int z = 0; z < 4; z++) {
		for (int y = 0; y < 4; y++) {
			for (int x = 0; x < 4; x++) {
				uint8_t *o = padded + z * 160 + y * 32 + x * 4;

				o[0] = (uint8_t)(85 * x);
				o[1] = (uint8_t)(85 * y);
				o[2] = (uint8_t)(85 * z);
				o[3] = (uint8_t)(255 - 16 * x);
			}
		}
	}
	[v replaceRegion:MTLRegionMake3D(0, 0, 0, 4, 4, 4) mipmapLevel:0 slice:0 withBytes:padded bytesPerRow:32
	    bytesPerImage:160];
	id<MTLTexture> flat = gate_texture(MTLPixelFormatRGBA8Unorm, 2, 2, MTLTextureUsageShaderRead);

	[flat replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:plane bytesPerRow:8];
	id<MTLComputePipelineState> k = gate_kernel(lib, @"gate_3d_k", &problem);
	id<MTLRenderPipelineState> fp = k != nil ? gate_pipe(lib, @"gate_v", @"gate_3d_f", MTLPixelFormatRGBA32Float,
	    &problem) : nil;
	id<MTLRenderPipelineState> mp = fp != nil ? gate_pipe(lib, @"gate_v", @"gate_3d_mix_f", MTLPixelFormatRGBA32Float,
	    &problem) : nil;
	/* (row 0 the fragment shader's linear samples, 1 beside the 2D texture, 2 its nearest ones a little off the centres) */
	id<MTLTexture> target = gate_texture(MTLPixelFormatRGBA32Float, 8, 3,
	    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	float near[8][4];

	for (int i = 0; i < 8; i++) {
		for (int ch = 0; ch < 4; ch++) {
			near[i][ch] = coords[i][ch] + (ch < 3 ? 0.03f : 0);
		}
	}

	if (mp == nil || target == nil) {
		[t fail:@"%@", problem ?: @"no target"];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLCommandBuffer> b = [queue commandBuffer];
	id<MTLBuffer> out = [g_device newBufferWithLength:64 * 3 * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> cb = [g_device newBufferWithBytes:coords length:sizeof(coords) options:MTLResourceStorageModeShared];
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];
	id<MTLSamplerState> linear = gate_sampler(MTLSamplerMinMagFilterLinear, MTLSamplerAddressModeClampToEdge);
	const float uv[4] = { 0, 0, 0, 0 };

	[c setComputePipelineState:k];
	[c setTexture:v atIndex:0];
	[c setTexture:v atIndex:1];
	[c setBuffer:out offset:0 atIndex:0];
	[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
	[c endEncoding];
	id<MTLRenderCommandEncoder> e = gate_pass(b, target, YES);

	[e setVertexBytes:uv length:sizeof(uv) atIndex:0];
	[e setFragmentBuffer:cb offset:0 atIndex:0];
	[e setFragmentSamplerState:linear atIndex:0];
	[e setViewport:(MTLViewport){ 0, 0, 8, 1, 0, 1 }];
	[e setRenderPipelineState:fp];
	[e setFragmentTexture:v atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e setViewport:(MTLViewport){ 0, 1, 8, 1, 0, 1 }];
	[e setRenderPipelineState:mp];
	[e setFragmentTexture:flat atIndex:0];
	[e setFragmentTexture:v atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e setViewport:(MTLViewport){ 0, 2, 8, 1, 0, 1 }];
	[e setRenderPipelineState:fp];
	[e setFragmentTexture:v atIndex:0];
	[e setFragmentBytes:near length:sizeof(near) atIndex:0];
	[e setFragmentSamplerState:gate_sampler(MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeClampToEdge) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const float *kv = out.contents;
	static const char *const how[3] = { "read", "sampled nearest", "sampled linear at its centre" };

	for (int i = 0; i < 64; i++) {
		float w[4];

		tex3d_texel(i % 4, (i / 4) % 4, i / 16, w);
		for (int m = 0; m < 3; m++) {
			const float *g = kv + (i * 3 + m) * 4;

			if (fabsf(g[0] - w[0]) > 2e-3f || fabsf(g[1] - w[1]) > 2e-3f || fabsf(g[2] - w[2]) > 2e-3f ||
			    fabsf(g[3] - w[3]) > 2e-3f) {
				if (wrong++ < 4) {
					[bad addObject:[NSString stringWithFormat:@"texel %d %d %d %s: %@, want %@", i % 4, (i / 4) % 4,
					    i / 16, how[m], gate_f4(g), gate_f4(w)]];
				}
			}
		}
	}
	float fv[3][8][4];

	[target getBytes:fv bytesPerRow:8 * 16 fromRegion:MTLRegionMake2D(0, 0, 8, 3) mipmapLevel:0];
	for (int i = 0; i < 8; i++) {
		float w[4], m[4], a[4], n[4];

		tex3d_linear(coords[i], w);
		tex3d_texel((int)floorf(near[i][0] * 4), (int)floorf(near[i][1] * 4), (int)floorf(near[i][2] * 4), n);
		if (fabsf(fv[2][i][0] - n[0]) > 2e-3f || fabsf(fv[2][i][1] - n[1]) > 2e-3f || fabsf(fv[2][i][2] - n[2]) > 2e-3f ||
		    fabsf(fv[2][i][3] - n[3]) > 2e-3f) {
			wrong++;
			[bad addObject:[NSString stringWithFormat:@"a fragment shader's nearest sample at %.4g %.4g %.4g: %@, want %@",
			    near[i][0], near[i][1], near[i][2], gate_f4(fv[2][i]), gate_f4(n)]];
		}
		/* (the 2D one sampled linear at its own texels' centres or between them: its texels' mean where between) */
		for (int ch = 0; ch < 2; ch++) {
			float sx = coords[i][0] * 2 - 0.5f, sy = coords[i][1] * 2 - 0.5f, fx, fy, v00, v01, v10, v11;
			int x0 = (int)floorf(sx), y0 = (int)floorf(sy);

			fx = sx - floorf(sx);
			fy = sy - floorf(sy);
#define PLANE(X, Y) (plane[(Y) < 0 ? 0 : (Y) > 1 ? 1 : (Y)][(X) < 0 ? 0 : (X) > 1 ? 1 : (X)][ch] / 255.0f)
			v00 = PLANE(x0, y0);
			v01 = PLANE(x0 + 1, y0);
			v10 = PLANE(x0, y0 + 1);
			v11 = PLANE(x0 + 1, y0 + 1);
#undef PLANE
			a[ch] = (v00 * (1 - fx) + v01 * fx) * (1 - fy) + (v10 * (1 - fx) + v11 * fx) * fy;
		}
		m[0] = a[0];
		m[1] = a[1];
		m[2] = w[0];
		m[3] = w[1];
		if (fabsf(fv[0][i][0] - w[0]) > 2e-3f || fabsf(fv[0][i][1] - w[1]) > 2e-3f || fabsf(fv[0][i][2] - w[2]) > 2e-3f ||
		    fabsf(fv[0][i][3] - w[3]) > 2e-3f) {
			wrong++;
			[bad addObject:[NSString stringWithFormat:@"a fragment shader's linear sample at %.4g %.4g %.4g: %@, want %@",
			    coords[i][0], coords[i][1], coords[i][2], gate_f4(fv[0][i]), gate_f4(w)]];
		}
		if (fabsf(fv[1][i][0] - m[0]) > 2e-3f || fabsf(fv[1][i][1] - m[1]) > 2e-3f || fabsf(fv[1][i][2] - m[2]) > 2e-3f ||
		    fabsf(fv[1][i][3] - m[3]) > 2e-3f) {
			wrong++;
			[bad addObject:[NSString stringWithFormat:@"a 3D texture next to a 2D one, at %.4g %.4g %.4g: %@ (the 2D's red "
			    "and green, the 3D's), want %@", coords[i][0], coords[i][1], coords[i][2], gate_f4(fv[1][i]), gate_f4(m)]];
		}
	}
	if (wrong != 0) {
		[t fail:@"%d wrong: %@%s", wrong, [bad componentsJoinedByString:@"; "], wrong > (int)bad.count ? " ..." : ""];
		return;
	}
	[t pass:@"a 4x4x4 RGBA8Unorm uploaded with padded rows and images: all 64 texels read, sampled nearest and linear at "
	    "their centres in a kernel; 8 linear and 8 nearest samples in a fragment shader; and beside a 2D texture in one "
	    "function"];
}

/*
 * Seven checks of the shading language itself (1.12 (75)). Every shader library of iOS 27.2 was put through the K40 port's
 * translator on a PC; what it refused or got wrong is here, each as a shader of ours that says the right answer:
 *   metal.clip.one     one clip plane declared as `float d [[clip_distance]]` (not as an array): what lies behind it goes
 *   metal.lod.query    calculate_clamped_lod and calculate_unclamped_lod in a fragment function
 *   metal.pack.srgb    pack_float_to_srgb_unorm4x8 and unpack_unorm4x8_srgb_to_float: the sRGB curve on the colours only
 *   metal.ints.more    abs, reverse_bits, rotate, addsat, subsat, min3, max3, median3, atomic_fetch_sub
 *   metal.quad.index   a thread's place in its quadgroup, the quadgroup's in the threadgroup, and how many there are
 *   metal.copy.struct  a struct that holds a texture and numbers, copied into a local and handed on by reference
 *   metal.global.texture  a texture bound outside any function (Metal 4: iOS 26 and later)
 */
static NSString *const kLanguageSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct ClipOut { float4 p [[position]]; float d [[clip_distance]]; };\n"
"vertex ClipOut lang_clip_v(uint i [[vertex_id]], constant float &cut [[buffer(0)]]) {\n"
"    float2 q = float2(float((i << 1u) & 2u), float(i & 2u)) * 2.0 - 1.0;\n"
"    ClipOut o; o.p = float4(q, 0.0, 1.0); o.d = q.x - cut; return o;\n"
"}\n"
"fragment float4 lang_red_f() { return float4(1.0, 0.0, 0.0, 1.0); }\n"
"\n"
"struct PlainOut { float4 p [[position]]; };\n"
"vertex PlainOut lang_full_v(uint i [[vertex_id]]) {\n"
"    float2 q = float2(float((i << 1u) & 2u), float(i & 2u)) * 2.0 - 1.0;\n"
"    PlainOut o; o.p = float4(q, 0.0, 1.0); return o;\n"
"}\n"
"fragment float4 lang_lod_f(PlainOut in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]],\n"
"    constant float &step [[buffer(0)]]) {\n"
"    float2 uv = in.p.xy * step / 64.0;\n"
"    return float4(t.calculate_clamped_lod(s, uv), t.calculate_unclamped_lod(s, uv), 0.0, 1.0);\n"
"}\n"
"\n"
"kernel void lang_srgb_k(device uint *packed [[buffer(0)]], device float4 *open [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"    float v = float(i) / 255.0;\n"
"    packed[i] = pack_float_to_srgb_unorm4x8(float4(v, 1.0 - v, v * 0.5, v));\n"
"    open[i] = unpack_unorm4x8_srgb_to_float(i | (255u - i) << 8 | (i / 2u) << 16 | i << 24);\n"
"}\n"
"\n"
"kernel void lang_ints_k(device const int4 *in [[buffer(0)]], device int *out [[buffer(1)]], device atomic_int *left [[buffer(2)]],\n"
"    uint i [[thread_position_in_grid]]) {\n"
"    int4 v = in[i]; uint4 u = as_type<uint4>(v); device int *o = out + i * 12u;\n"
"    o[0] = abs(v.x); o[1] = as_type<int>(reverse_bits(u.x)); o[2] = as_type<int>(rotate(u.x, u.w & 31u));\n"
"    o[3] = as_type<int>(addsat(u.x, u.y)); o[4] = as_type<int>(subsat(u.x, u.y)); o[5] = min3(v.x, v.y, v.z);\n"
"    o[6] = max3(v.x, v.y, v.z); o[7] = as_type<int>(min3(u.x, u.y, u.z)); o[8] = as_type<int>(max3(u.x, u.y, u.z));\n"
"    o[9] = median3(v.x, v.y, v.z); o[10] = int(reverse_bits(ushort(u.x))); o[11] = int(abs(short(v.x)));\n"
"    atomic_fetch_sub_explicit(left, v.w, memory_order_relaxed);\n"
"}\n"
"\n"
"struct Weights { float4 a; float2 b; float c; float d; };\n"
"struct Bag { texture2d<float> tex; Weights w; };\n"
"__attribute__((noinline)) float4 lang_use(thread Bag &bag, uint2 at) {\n"
"    float4 c = bag.tex.read(at) * bag.w.a + float4(bag.w.b, bag.w.c, bag.w.d);\n"
"    bag.w.c += 1.0; return c;\n"
"}\n"
"kernel void lang_copy_k(texture2d<float> t [[texture(0)]], constant Weights *w [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
"    uint2 at [[thread_position_in_grid]]) {\n"
"    Bag bag; bag.tex = t; bag.w = w[at.y];\n"
"    float4 first = lang_use(bag, at);\n"
"    out[(at.y * 4u + at.x) * 2u] = first; out[(at.y * 4u + at.x) * 2u + 1u] = lang_use(bag, at);\n"
"}\n";

static NSString *const kLanguageQuadSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void lang_quad_k(device uint4 *out [[buffer(0)]], uint i [[thread_index_in_threadgroup]],\n"
"    uint quad [[quadgroup_index_in_threadgroup]], uint lane [[thread_index_in_quadgroup]],\n"
"    uint quads [[quadgroups_per_threadgroup]]) {\n"
"    out[i] = uint4(quad, lane, quads, quad_sum(1u));\n"
"}\n";

static NSString *const kLanguageGlobalSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"constant texture2d<float> g_ramp [[texture(5)]];\n"
"kernel void lang_global_k(device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
"    out[i] = g_ramp.read(uint2(i, 0u));\n"
"}\n";

static id<MTLLibrary> g_language;

static void
test_metal_clip_one(MetalTest *t)
{
	id<MTLLibrary> lib = gate_library(t, kLanguageSource, &g_language);
	static const float cuts[3] = { -2.0f, 0.0f, 0.5f };     /* nothing behind the plane, half of it, three quarters */
	static const int first[3] = { 0, 4, 6 };
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	id<MTLRenderPipelineState> pipe = gate_pipe(lib, @"lang_clip_v", @"lang_red_f", MTLPixelFormatRGBA32Float, &problem);

	if (pipe == nil) {
		[t fail:@"%@", problem];
		return;
	}
	for (int k = 0; k < 3; k++) {
		id<MTLTexture> target = gate_texture(MTLPixelFormatRGBA32Float, 8, 8,
		    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
		id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
		id<MTLRenderCommandEncoder> e = gate_pass(b, target, YES);
		float v[8][8][4];

		[e setRenderPipelineState:pipe];
		[e setVertexBytes:&cuts[k] length:sizeof(float) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[t fail:@"%@", problem];
			return;
		}
		[target getBytes:v bytesPerRow:8 * 16 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
		for (int y = 0; y < 8; y++) {
			for (int x = 0; x < 8; x++) {
				float want = x >= first[k] ? 1.0f : 0.5f;

				if (fabsf(v[y][x][0] - want) > 1e-3f && bad.count < 4) {
					[bad addObject:[NSString stringWithFormat:@"plane at %.2g, pixel %d %d: red %.3g, want %.3g", cuts[k], x, y,
					    v[y][x][0], want]];
				}
			}
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"one clip plane given as a float: a triangle over an 8x8 target cut at none, half and three quarters of it"];
}

static void
test_metal_lod_query(MetalTest *t)
{
	id<MTLLibrary> lib = gate_library(t, kLanguageSource, &g_language);
	static const float steps[5] = { 0.5f, 1.0f, 2.0f, 4.0f, 32.0f };        /* texels a pixel: level -1, 0, 1, 2, 5 */
	static const float want[5][2] = { { 0, -1 }, { 0, 0 }, { 1, 1 }, { 2, 2 }, { 3, 5 } };  /* (the sampler stops at 3) */
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64
	    height:64 mipmapped:YES];
	MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	d.usage = MTLTextureUsageShaderRead;
	sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
	sd.mipFilter = MTLSamplerMipFilterLinear;
	sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeRepeat;
	sd.lodMaxClamp = 3;
	id<MTLTexture> tex = [g_device newTextureWithDescriptor:d];
	id<MTLSamplerState> s = [g_device newSamplerStateWithDescriptor:sd];
	id<MTLRenderPipelineState> pipe = gate_pipe(lib, @"lang_full_v", @"lang_lod_f", MTLPixelFormatRGBA32Float, &problem);

	if (pipe == nil || tex == nil) {
		[t fail:@"%@", problem ?: @"no texture"];
		return;
	}
	for (int k = 0; k < 5; k++) {
		id<MTLTexture> target = gate_texture(MTLPixelFormatRGBA32Float, 8, 8,
		    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
		id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
		id<MTLRenderCommandEncoder> e = gate_pass(b, target, YES);
		float v[8][8][4];

		[e setRenderPipelineState:pipe];
		[e setFragmentTexture:tex atIndex:0];
		[e setFragmentSamplerState:s atIndex:0];
		[e setFragmentBytes:&steps[k] length:sizeof(float) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		if (!finish(b, &problem)) {
			[t fail:@"%@", problem];
			return;
		}
		[target getBytes:v bytesPerRow:8 * 16 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
		if (fabsf(v[3][3][0] - want[k][0]) > 0.06f || fabsf(v[3][3][1] - want[k][1]) > 0.06f) {
			[bad addObject:[NSString stringWithFormat:@"%.3g texels a pixel: clamped %.3g, unclamped %.3g, want %.3g and %.3g",
			    steps[k], v[3][3][0], v[3][3][1], want[k][0], want[k][1]]];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"the level a sample would take, clamped and not, at half a texel to 32 texels a pixel (the sampler stops at 3)"];
}

static float
lang_to_srgb(float v)
{
	return v <= 0.0031308f ? v * 12.92f : 1.055f * powf(v, 1 / 2.4f) - 0.055f;
}

static float
lang_from_srgb(float v)
{
	return v <= 0.04045f ? v / 12.92f : powf((v + 0.055f) / 1.055f, 2.4f);
}

static void
test_metal_pack_srgb(MetalTest *t)
{
	id<MTLLibrary> lib = gate_library(t, kLanguageSource, &g_language);
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	int wrong = 0;

	if (lib == nil) {
		return;
	}
	id<MTLComputePipelineState> k = gate_kernel(lib, @"lang_srgb_k", &problem);

	if (k == nil) {
		[t fail:@"%@", problem];
		return;
	}
	id<MTLBuffer> packed = [g_device newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> open = [g_device newBufferWithLength:256 * 16 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

	[c setComputePipelineState:k];
	[c setBuffer:packed offset:0 atIndex:0];
	[c setBuffer:open offset:0 atIndex:1];
	[c dispatchThreadgroups:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint8_t *pv = packed.contents;
	const float *ov = open.contents;

	for (int i = 0; i < 256; i++) {
		float v = i / 255.0f;
		float pw[4] = { lang_to_srgb(v) * 255, lang_to_srgb(1 - v) * 255, lang_to_srgb(v * 0.5f) * 255, (float)i };
		float ow[4] = { lang_from_srgb(v), lang_from_srgb((255 - i) / 255.0f), lang_from_srgb((i / 2) / 255.0f), v };

		for (int ch = 0; ch < 4; ch++) {
			if (fabsf(pv[i * 4 + ch] - pw[ch]) > 1.01f && wrong++ < 3) {
				[bad addObject:[NSString stringWithFormat:@"packed %d channel %d: %u, want %.1f", i, ch, pv[i * 4 + ch], pw[ch]]];
			}
			if (fabsf(ov[i * 4 + ch] - ow[ch]) > 2e-3f && wrong++ < 3) {
				[bad addObject:[NSString stringWithFormat:@"unpacked %d channel %d: %.4g, want %.4g", i, ch, ov[i * 4 + ch],
				    ow[ch]]];
			}
		}
	}
	if (wrong != 0) {
		[t fail:@"%d wrong: %@", wrong, [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"256 values packed to sRGB bytes and 256 unpacked: the curve on red, green and blue, alpha as it is"];
}

static uint32_t
lang_reverse(uint32_t v)
{
	uint32_t r = 0;

	for (int i = 0; i < 32; i++) {
		r |= (v >> i & 1) << (31 - i);
	}
	return r;
}

static void
test_metal_ints_more(MetalTest *t)
{
	id<MTLLibrary> lib = gate_library(t, kLanguageSource, &g_language);
	static const int32_t in[8][4] = { { 5, 9, -3, 1 }, { -7, 7, 0, 5 }, { 0x7fffffff, 1, -1, 31 }, { -2147483647, 2, 3, 16 },
	    { -1, 1, 100, 0 }, { 0, 0, 0, 7 }, { 0x12345678, 0x0fedcba9, -5, 12 }, { -40, -50, -60, 29 } };
	static const char *const names[12] = { "abs", "reverse_bits", "rotate", "addsat", "subsat", "min3", "max3", "min3 of uint",
	    "max3 of uint", "median3", "reverse_bits of ushort", "abs of short" };
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	int32_t sum = 0;

	if (lib == nil) {
		return;
	}
	id<MTLComputePipelineState> k = gate_kernel(lib, @"lang_ints_k", &problem);

	if (k == nil) {
		[t fail:@"%@", problem];
		return;
	}
	id<MTLBuffer> ib = [g_device newBufferWithBytes:in length:sizeof(in) options:MTLResourceStorageModeShared];
	id<MTLBuffer> ob = [g_device newBufferWithLength:8 * 12 * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> left = [g_device newBufferWithLength:4 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

	*(int32_t *)left.contents = 1000;
	[c setComputePipelineState:k];
	[c setBuffer:ib offset:0 atIndex:0];
	[c setBuffer:ob offset:0 atIndex:1];
	[c setBuffer:left offset:0 atIndex:2];
	[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
	[c endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (int i = 0; i < 8; i++) {
		int32_t x = in[i][0], y = in[i][1], z = in[i][2];
		uint32_t ux = (uint32_t)x, uy = (uint32_t)y, uz = (uint32_t)z, n = (uint32_t)in[i][3] & 31;
		int16_t sx = (int16_t)ux;
		int32_t want[12] = { x < 0 ? -x : x, (int32_t)lang_reverse(ux), (int32_t)(n == 0 ? ux : ux << n | ux >> (32 - n)),
		    (int32_t)(ux + uy < ux ? 0xffffffffu : ux + uy), (int32_t)(ux < uy ? 0 : ux - uy), MIN(MIN(x, y), z),
		    MAX(MAX(x, y), z), (int32_t)MIN(MIN(ux, uy), uz), (int32_t)MAX(MAX(ux, uy), uz),
		    MAX(MIN(x, y), MIN(MAX(x, y), z)), (int32_t)(lang_reverse(ux & 0xffff) >> 16), sx < 0 ? -sx : sx };
		const int32_t *got = (const int32_t *)ob.contents + i * 12;

		sum += in[i][3];
		for (int m = 0; m < 12; m++) {
			if (got[m] != want[m] && bad.count < 4) {
				[bad addObject:[NSString stringWithFormat:@"%s of %#x %#x %#x (%u): %#x, want %#x", names[m], ux, uy, uz, n, got[m],
				    want[m]]];
			}
		}
	}
	if (*(int32_t *)left.contents != 1000 - sum) {
		[bad addObject:[NSString stringWithFormat:@"atomic_fetch_sub left %d, want %d", *(int32_t *)left.contents, 1000 - sum]];
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"abs, reverse_bits, rotate, addsat, subsat, min3, max3 and median3 of eight sets of integers, and an atomic taken "
	    "down by eight threads"];
}

static void
test_metal_quad_index(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib;
	NSString *problem = nil;
	uint32_t seen = 0, places[16] = { 0 };

	if ((lib = gate_library(t, kLanguageQuadSource, &cache)) == nil) {
		return;
	}
	id<MTLComputePipelineState> k = gate_kernel(lib, @"lang_quad_k", &problem);

	if (k == nil) {
		/* (Apple's own GPUs number quadgroups from the A11 on) */
		if (![g_device supportsFamily:MTLGPUFamilyApple4]) {
			[t skip:@"no quadgroup numbers, and MTLGPUFamilyApple4, which they want, is not claimed: %@", problem];
			return;
		}
		[t fail:@"%@", problem];
		return;
	}
	id<MTLBuffer> ob = [g_device newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

	[c setComputePipelineState:k];
	[c setBuffer:ob offset:0 atIndex:0];
	[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	const uint32_t *v = ob.contents;

	for (int i = 0; i < 64; i++, v += 4) {
		if (v[0] >= 16 || v[1] >= 4 || v[2] != 16 || v[3] != 4) {
			[t fail:@"thread %d: quadgroup %u, place %u, %u quadgroups, %u threads in its own; 64 threads are 16 of 4", i, v[0], v[1],
			    v[2], v[3]];
			return;
		}
		places[v[0]] |= 1u << v[1];
		seen |= 1u << v[0];
	}
	for (int i = 0; i < 16; i++) {
		if (places[i] != 15) {
			[t fail:@"quadgroup %d has the places %#x, not all four: two threads were given one place", i, places[i]];
			return;
		}
	}
	[t pass:@"64 threads in 16 quadgroups (%#x) of four, each thread a place of its own", seen];
}

static void
test_metal_copy_struct(MetalTest *t)
{
	id<MTLLibrary> lib = gate_library(t, kLanguageSource, &g_language);
	static const float w[2][8] = { { 1, 0.5f, 0.25f, 1, 0.1f, 0.2f, 0.3f, 0 }, { 0, 2, 1, 0.5f, 1, 0, -1, 0.5f } };
	uint8_t px[2][4][4];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	id<MTLComputePipelineState> k = gate_kernel(lib, @"lang_copy_k", &problem);
	id<MTLTexture> tex = gate_texture(MTLPixelFormatRGBA8Unorm, 4, 2, MTLTextureUsageShaderRead);

	if (k == nil || tex == nil) {
		[t fail:@"%@", problem ?: @"no texture"];
		return;
	}
	for (int y = 0; y < 2; y++) {
		for (int x = 0; x < 4; x++) {
			px[y][x][0] = (uint8_t)(x * 60);
			px[y][x][1] = (uint8_t)(y * 200);
			px[y][x][2] = (uint8_t)(255 - x * 40);
			px[y][x][3] = 255;
		}
	}
	[tex replaceRegion:MTLRegionMake2D(0, 0, 4, 2) mipmapLevel:0 withBytes:px bytesPerRow:16];
	id<MTLBuffer> wb = [g_device newBufferWithBytes:w length:sizeof(w) options:MTLResourceStorageModeShared];
	id<MTLBuffer> ob = [g_device newBufferWithLength:8 * 2 * 16 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

	[c setComputePipelineState:k];
	[c setTexture:tex atIndex:0];
	[c setBuffer:wb offset:0 atIndex:0];
	[c setBuffer:ob offset:0 atIndex:1];
	[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
	[c endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (int i = 0; i < 16; i++) {
		int y = i / 8, x = i / 2 % 4;
		const float *g = (const float *)ob.contents + i * 4;
		float want[4];

		for (int ch = 0; ch < 4; ch++) {
			want[ch] = px[y][x][ch] / 255.0f * w[y][ch] + w[y][4 + ch] + (ch == 2 && i % 2 == 1 ? 1 : 0);
		}
		if ((fabsf(g[0] - want[0]) > 3e-3f || fabsf(g[1] - want[1]) > 3e-3f || fabsf(g[2] - want[2]) > 3e-3f ||
		    fabsf(g[3] - want[3]) > 3e-3f) && bad.count < 4) {
			[bad addObject:[NSString stringWithFormat:@"texel %d %d, call %d: %@, want %@", x, y, i % 2 + 1, gate_f4(g),
			    gate_f4(want)]];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"a texture and 32 bytes of numbers in one struct, copied from a buffer into a local, read and written through a "
	    "reference by a function called twice"];
}

static void
test_metal_global_texture(MetalTest *t)
{
	NSError *error = nil;
	NSString *problem = nil;
	uint8_t px[8][4];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	/* (Metal 4 has it, iOS 26's: what a source is compiled as unless it says otherwise goes by the SDK the app was built with) */
	MTLCompileOptions *options = [MTLCompileOptions new];

	if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) {
		options.languageVersion = (MTLLanguageVersion)(4 << 16);
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kLanguageGlobalSource options:options error:&error];

	if (lib == nil) {
		if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26) {
			[t skip:@"a binding outside a function is not in this system's Metal language"];
		} else {
			[t fail:@"the shader did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		}
		return;
	}
	id<MTLComputePipelineState> k = gate_kernel(lib, @"lang_global_k", &problem);
	id<MTLTexture> tex = gate_texture(MTLPixelFormatRGBA8Unorm, 8, 1, MTLTextureUsageShaderRead);
	id<MTLTexture> decoy = gate_texture(MTLPixelFormatRGBA8Unorm, 8, 1, MTLTextureUsageShaderRead);

	if (k == nil || tex == nil || decoy == nil) {
		[t fail:@"%@", problem ?: @"no texture"];
		return;
	}
	for (int i = 0; i < 8; i++) {
		px[i][0] = (uint8_t)(i * 30);
		px[i][1] = (uint8_t)(255 - i * 20);
		px[i][2] = (uint8_t)(i * 7);
		px[i][3] = 255;
	}
	[tex replaceRegion:MTLRegionMake2D(0, 0, 8, 1) mipmapLevel:0 withBytes:px bytesPerRow:32];
	id<MTLBuffer> ob = [g_device newBufferWithLength:8 * 16 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> b = [[g_device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

	[c setComputePipelineState:k];
	[c setTexture:decoy atIndex:0];
	[c setTexture:tex atIndex:5];
	[c setBuffer:ob offset:0 atIndex:0];
	[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
	[c endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	for (int i = 0; i < 8; i++) {
		const float *g = (const float *)ob.contents + i * 4;
		float want[4] = { px[i][0] / 255.0f, px[i][1] / 255.0f, px[i][2] / 255.0f, 1 };

		if (fabsf(g[0] - want[0]) > 3e-3f || fabsf(g[1] - want[1]) > 3e-3f || fabsf(g[2] - want[2]) > 3e-3f ||
		    fabsf(g[3] - want[3]) > 3e-3f) {
			[bad addObject:[NSString stringWithFormat:@"texel %d: %@, want %@", i, gate_f4(g), gate_f4(want)]];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"a texture declared outside the function with [[texture(5)]], read from where the encoder bound it"];
}

/*
 * metal.packed16: the four packed 16-bit formats (40-43) in Apple's layout, the channels named from the low end: the
 * word an Apple M4 stored for a clear of (0.5, 0.25, 0.75, alpha) -- as metal2vulkan recorded them -- read and sampled
 * must decode to the clear's codes; and a clear here must store a word whose fields hold the same codes (to one, for
 * the rounding of the halves). A format the device does not make is a SKIP of that format.
 */
static NSString *const kGatePacked16Source = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.packed16: a texel read and sampled ---- */\n"
"kernel void gate_p16_k(\n"
"    texture2d<float, access::read> r [[texture(0)]],\n"
"    texture2d<float, access::sample> s [[texture(1)]],\n"
"    device float4* out [[buffer(0)]],\n"
"    uint id [[thread_position_in_grid]])\n"
"{\n"
"    constexpr sampler sn(coord::normalized, filter::nearest, address::clamp_to_edge);\n"
"    if (id == 0u) {\n"
"        out[0] = r.read(uint2(0u, 0u));\n"
"        out[1] = s.sample(sn, float2(0.25, 0.25), level(0.0));\n"
"    }\n"
"}\n";

static void
test_metal_packed16(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kGatePacked16Source, &cache);
	static const struct {
		MTLPixelFormat format;
		const char *name;
		uint16_t word;          /* what the M4 stored */
		float alpha;            /* the clear's alpha (here: 0 or 1 where one bit holds it) */
		unsigned off[4], bits[4];
	} formats[] = {
		{ MTLPixelFormatB5G6R5Unorm, "B5G6R5Unorm", 0x8217, 1.0f, { 11, 5, 0, 0 }, { 5, 6, 5, 0 } },
		{ MTLPixelFormatA1BGR5Unorm, "A1BGR5Unorm", 0x822e, 0.0f, { 11, 6, 1, 0 }, { 5, 5, 5, 1 } },
		{ MTLPixelFormatABGR4Unorm, "ABGR4Unorm", 0x84b1, 0.1f, { 12, 8, 4, 0 }, { 4, 4, 4, 4 } },
		{ MTLPixelFormatBGR5A1Unorm, "BGR5A1Unorm", 0xc117, 1.0f, { 10, 5, 0, 15 }, { 5, 5, 5, 1 } },
	};
	NSMutableArray<NSString *> *bad = [NSMutableArray array], *skipped = [NSMutableArray array];
	NSString *problem = nil;
	unsigned done = 0;

	if (lib == nil) {
		return;
	}
	id<MTLComputePipelineState> k = gate_kernel(lib, @"gate_p16_k", &problem);

	if (k == nil) {
		[t fail:@"%@", problem];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];

	for (unsigned f = 0; f < sizeof(formats) / sizeof(formats[0]); f++) {
		const uint16_t words[4] = { formats[f].word, formats[f].word, formats[f].word, formats[f].word };
		id<MTLTexture> tex = gate_texture(formats[f].format, 2, 2, MTLTextureUsageShaderRead);
		id<MTLTexture> target = gate_texture(formats[f].format, 4, 4, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
		float want[4];

		if (tex == nil) {
			[skipped addObject:@(formats[f].name)];
			continue;
		}
		for (int c = 0; c < 4; c++) {
			unsigned max = (1u << formats[f].bits[c]) - 1;

			want[c] = formats[f].bits[c] == 0 ? (c == 3 ? 1.0f : 0.0f) :
			    (float)((formats[f].word >> formats[f].off[c]) & max) / (float)max;
		}
		[tex replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:words bytesPerRow:4];
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLBuffer> out = [g_device newBufferWithLength:32 options:MTLResourceStorageModeShared];
		id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

		[c setComputePipelineState:k];
		[c setTexture:tex atIndex:0];
		[c setTexture:tex atIndex:1];
		[c setBuffer:out offset:0 atIndex:0];
		[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c endEncoding];
		if (target != nil) {
			MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];

			p.colorAttachments[0].texture = target;
			p.colorAttachments[0].loadAction = MTLLoadActionClear;
			p.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.25, 0.75, formats[f].alpha);
			p.colorAttachments[0].storeAction = MTLStoreActionStore;
			[[b renderCommandEncoderWithDescriptor:p] endEncoding];
		}
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", formats[f].name, problem]];
			continue;
		}
		const float *g = out.contents;

		for (int m = 0; m < 2; m++) {
			if (fabsf(g[m * 4] - want[0]) > 2e-3f || fabsf(g[m * 4 + 1] - want[1]) > 2e-3f ||
			    fabsf(g[m * 4 + 2] - want[2]) > 2e-3f || fabsf(g[m * 4 + 3] - want[3]) > 2e-3f) {
				[bad addObject:[NSString stringWithFormat:@"%s, the M4's word 0x%04x %s: %@, want %@ (Apple's layout: "
				    "red at bit %u, blue at %u)", formats[f].name, formats[f].word, m == 0 ? "read" : "sampled",
				    gate_f4(g + m * 4), gate_f4(want), formats[f].off[0], formats[f].off[2]]];
			}
		}
		if (target != nil) {
			uint16_t w = 0;
			const float clear[4] = { 0.5f, 0.25f, 0.75f, formats[f].alpha };
			BOOL off = NO;

			[target getBytes:&w bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
			for (int ch = 0; ch < 4; ch++) {
				unsigned max = (1u << formats[f].bits[ch]) - 1;

				if (formats[f].bits[ch] != 0) {
					int code = (int)((w >> formats[f].off[ch]) & max), wanted = (int)lrintf(clear[ch] * max);

					off |= abs(code - wanted) > 1;
				}
			}
			if (off) {
				[bad addObject:[NSString stringWithFormat:@"%s, a clear of 0.5 0.25 0.75 %.1f stored 0x%04x (the M4 "
				    "stored 0x%04x)", formats[f].name, formats[f].alpha, w, formats[f].word]];
			}
		}
		done++;
	}
	if (bad.count != 0) {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], skipped.count != 0 ? [NSString stringWithFormat:@" (not "
		    "made: %@)", [skipped componentsJoinedByString:@" "]] : @""];
		return;
	}
	if (done == 0) {
		[t skip:@"the device makes none of the four (%@)", [skipped componentsJoinedByString:@" "]];
		return;
	}
	[t pass:@"%u of 4 in Apple's layout (the M4's words read and sampled to their clear colours, clears stored as its "
	    "words)%@", done, skipped.count != 0 ? [NSString stringWithFormat:@"; not made: %@",
	    [skipped componentsJoinedByString:@" "]] : @""];
}

/*
 * metal.gputime: six command buffers committed back to back, big and small in turn (a kernel of n rounds a thread, the
 * small a quarter of the big), then an empty one: the GPUStartTime and GPUEndTime of each that did work > 0, each
 * buffer after the one before it and not overlapping it, the big ones within 2x of each other, the small ones between
 * 5 % and 75 % of a big one, the empty one under 2 ms (or no times: it did nothing on the GPU). A driver that takes a
 * buffer's times from when it saw buffers done -- the K40 port's: where two finish together, one carries both -- fails
 * it; that is a finding about the times, reported as found, not a crash.
 */
static NSString *const kGateTimeSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.gputime: work of a known size (n rounds of a hash a thread) ---- */\n"
"kernel void gate_spin(\n"
"    device uint* out [[buffer(0)]],\n"
"    constant uint& n [[buffer(1)]],\n"
"    uint id [[thread_position_in_grid]])\n"
"{\n"
"    uint x = id * 2654435761u + 1u;\n"
"    for (uint k = 0u; k < n; k++) {\n"
"        x ^= x >> 16u;\n"
"        x *= 0x7feb352du;\n"
"        x ^= x >> 15u;\n"
"    }\n"
"    out[id] = x;\n"
"}\n";

static void
test_metal_gputime(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kGateTimeSource, &cache);
	enum { THREADS = 4096, RUNS = 7 };
	NSString *problem = nil;

	if (lib == nil) {
		return;
	}
	id<MTLComputePipelineState> k = gate_kernel(lib, @"gate_spin", &problem);

	if (k == nil) {
		[t fail:@"%@", problem];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLBuffer> out = [g_device newBufferWithLength:THREADS * 4 options:MTLResourceStorageModePrivate];
	uint32_t n = 2048;
	CFTimeInterval began;

	/* the big buffer's size: about 8 ms by the wall */
	for (int round = 0; round < 3; round++) {
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

		[c setComputePipelineState:k];
		[c setBuffer:out offset:0 atIndex:0];
		[c setBytes:&n length:sizeof(n) atIndex:1];
		[c dispatchThreadgroups:MTLSizeMake(THREADS / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c endEncoding];
		began = CACurrentMediaTime();
		if (!finish(b, &problem)) {
			[t fail:@"%@", problem];
			return;
		}
		double took = CACurrentMediaTime() - began;

		n = (uint32_t)fmin(fmax(n * 0.008 / fmax(took, 1e-4), 64), 1 << 22);
	}
	id<MTLCommandBuffer> runs[RUNS];
	dispatch_semaphore_t done = dispatch_semaphore_create(0);

	for (int r = 0; r < RUNS; r++) {
		uint32_t rounds = r % 2 == 0 ? n : n / 4;

		runs[r] = [queue commandBuffer];
		if (r < RUNS - 1) {
			id<MTLComputeCommandEncoder> c = [runs[r] computeCommandEncoder];

			[c setComputePipelineState:k];
			[c setBuffer:out offset:0 atIndex:0];
			[c setBytes:&rounds length:sizeof(rounds) atIndex:1];
			[c dispatchThreadgroups:MTLSizeMake(THREADS / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[c endEncoding];
		}
		[runs[r] addCompletedHandler:^(id<MTLCommandBuffer> cb) {
			dispatch_semaphore_signal(done);
		}];
	}
	for (int r = 0; r < RUNS; r++) {
		[runs[r] commit];
	}
	for (int r = 0; r < RUNS; r++) {
		if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * (int64_t)NSEC_PER_SEC)) != 0) {
			[t fail:@"the command buffers had not all come back after 10 s"];
			return;
		}
	}
	double s[RUNS], e[RUNS], d[RUNS], bigs[3], big;
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSMutableString *times = [NSMutableString string];

	for (int r = 0; r < RUNS; r++) {
		s[r] = runs[r].GPUStartTime;
		e[r] = runs[r].GPUEndTime;
		d[r] = e[r] - s[r];
		[times appendFormat:@"%s%s %.3f ms", r != 0 ? ", " : "", r == RUNS - 1 ? "empty" : r % 2 == 0 ? "big" : "small",
		    d[r] * 1000];
		if (runs[r].status != MTLCommandBufferStatusCompleted) {
			[bad addObject:[NSString stringWithFormat:@"buffer %d ended with status %ld", r + 1, (long)runs[r].status]];
		}
	}
	for (int r = 0; r < 3; r++) {
		bigs[r] = d[r * 2];
	}
	qsort(bigs, 3, sizeof(double), perf_order);
	big = bigs[1];
	for (int r = 0; r < RUNS; r++) {
		/* (the empty one: times of 0 are an answer -- it did nothing on the GPU -- but not times out of order) */
		if (r < RUNS - 1 && (!(s[r] > 0) || !(e[r] > 0))) {
			[bad addObject:[NSString stringWithFormat:@"buffer %d: GPUStartTime %.6f, GPUEndTime %.6f", r + 1, s[r], e[r]]];
		} else if (r < RUNS - 1 && !(d[r] > 0)) {
			[bad addObject:[NSString stringWithFormat:@"buffer %d did work and took %.3f ms", r + 1, d[r] * 1000]];
		}
		if (r > 0 && s[r] > 0 && e[r - 1] > 0 && s[r] < e[r - 1] - 1e-4) {
			[bad addObject:[NSString stringWithFormat:@"buffer %d starts %.3f ms before buffer %d ends", r + 1,
			    (e[r - 1] - s[r]) * 1000, r]];
		}
		if (r < RUNS - 1 && r % 2 == 0 && (d[r] < big * 0.5 || d[r] > big * 2)) {
			[bad addObject:[NSString stringWithFormat:@"big buffer %d took %.3f ms against a median of %.3f", r + 1,
			    d[r] * 1000, big * 1000]];
		}
		if (r < RUNS - 1 && r % 2 == 1 && (d[r] < big * 0.05 || d[r] > big * 0.75)) {
			[bad addObject:[NSString stringWithFormat:@"small buffer %d (a quarter of the work) took %.3f ms, a big one "
			    "%.3f", r + 1, d[r] * 1000, big * 1000]];
		}
	}
	if (s[RUNS - 1] > 0 && (d[RUNS - 1] < 0 || d[RUNS - 1] > 0.002)) {
		[bad addObject:[NSString stringWithFormat:@"the empty buffer took %.3f ms", d[RUNS - 1] * 1000]];
	}
	if (bad.count != 0) {
		[t fail:@"%@ (times: %@; %u rounds a thread in a big one)", [bad componentsJoinedByString:@"; "], times, n];
		return;
	}
	[t pass:@"ordered, none overlapping, each the size of its work: %@ (%u rounds a thread in a big one)", times, n];
}

#pragma mark build 47: Metal features against expected results

/*
 * The command buffers committed in order and waited for together, at most `seconds`, through their completed handlers
 * rather than -waitUntilCompleted, which never returns from a GPU that hangs: NO and why when one was not complete in
 * time (*hung then YES; the buffers are left to the driver and the case goes on) or ended with an error.
 */
static BOOL
finish_within(NSArray<id<MTLCommandBuffer>> *buffers, double seconds, BOOL *hung, NSString **problem)
{
	dispatch_group_t group = dispatch_group_create();

	for (id<MTLCommandBuffer> b in buffers) {
		dispatch_group_enter(group);
		[b addCompletedHandler:^(id<MTLCommandBuffer> done) {
			(void)done;
			dispatch_group_leave(group);
		}];
	}
	for (id<MTLCommandBuffer> b in buffers) {
		[b commit];
	}
	if (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) != 0) {
		NSMutableArray<NSString *> *statuses = [NSMutableArray array];

		for (id<MTLCommandBuffer> b in buffers) {
			[statuses addObject:[NSString stringWithFormat:@"%ld", (long)b.status]];
		}
		*hung = YES;
		*problem = [NSString stringWithFormat:@"not complete %.0f s after the commit (status %@): the GPU hung, or its "
		    "queue did", seconds, [statuses componentsJoinedByString:@", "]];
		return NO;
	}
	for (id<MTLCommandBuffer> b in buffers) {
		if (b.status != MTLCommandBufferStatusCompleted) {
			*problem = [NSString stringWithFormat:@"a command buffer ended with status %ld%@", (long)b.status,
			    b.error != nil ? [NSString stringWithFormat:@": %@", b.error.localizedDescription] : @""];
			return NO;
		}
	}
	return YES;
}

/*
 * metal.compute.skinning (1.8 (47)): Unity's GPU skinning kernel, which Yamanote Rush's GPU hung on (12-22: the core
 * stuck at one submission with words left in its IB1, no fault, the first time the game ran "Internal-Skinning.main",
 * function computeMain, in a command buffer of that dispatch and then 321 draws, one of them the skinned hand). The
 * kernel as the game's translation shows it: the vertex count in constant buffer 1 (`if (id < count)`), a vertex a
 * thread at thread_position_in_grid; reads buffer 2 (position and normal, raw floats, 24 bytes a vertex), buffer 3 (two
 * weights and two bone indices, 16 bytes) and buffer 4 (bone matrices, 64 bytes each, three rows read); writes position
 * and normal (24 bytes) into buffer 0; no loop. Dispatched as Unity does: -dispatchThreadgroups: of ceil(N/64) groups
 * of 64.
 *
 * The data: the 4x4-pixel cells of a 64x64 picture, row by row, a quad (six vertices) each, every quad given two bones
 * and weights (1 and 0, 3/4 and 1/4, 1/2 and 1/2). Each bone moves x and y and turns the normal (0, 0, 1) into a
 * colour, so a quad skinned right lands on its cell in the blend of its bones' colours. The ways, in this order (the
 * kernel alone first, so that a hang says whether the kernel or what follows it hung):
 *   - the kernel alone, its output read on the processor against the same sums done here: 1000 vertices (16 groups,
 *     the last of 40 threads), and the room for 64 vertices past them untouched;
 *   - then the picture drawn from the output (a vertex descriptor over it, stride 24): in a second command buffer; in
 *     the same one (the game's); with 1152 vertices (18 whole groups); the count by -setBytes:; the output a private
 *     buffer; and, where the device has non-uniform threadgroups, -dispatchThreads: (read back, then drawn).
 * Each cell of the picture against its quad's colour, the clear's grey past the last quad. Each command buffer is
 * waited for 10 s at most: a GPU that hangs FAILs the case, which says which way hung and runs none after it. Last in
 * the run for that reason (metal.stress, after it, runs only from Stress).
 */
static NSString *const kSkinSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.compute.skinning: two bones a vertex, as Unity's Internal-Skinning computeMain ---- */\n"
"/* (which word of buffer 1 the count is: metal.compute.skinning.frame compiles a kernel a step, each new code) */\n"
"#ifndef SKIN_COUNT_AT\n"
"#define SKIN_COUNT_AT 0\n"
"#endif\n"
"kernel void k_skin(device float *dst [[buffer(0)]], constant uint *count [[buffer(1)]],\n"
"    const device float *src [[buffer(2)]], const device uint4 *skin [[buffer(3)]],\n"
"    const device float4 *bones [[buffer(4)]], uint id [[thread_position_in_grid]])\n"
"{\n"
"    if (id >= count[SKIN_COUNT_AT]) {\n"
"        return;\n"
"    }\n"
"    float4 p = float4(src[id * 6u], src[id * 6u + 1u], src[id * 6u + 2u], 1.0);\n"
"    float3 n = float3(src[id * 6u + 3u], src[id * 6u + 4u], src[id * 6u + 5u]);\n"
"    uint4 s = skin[id];\n"
"    float w0 = as_type<float>(s.x), w1 = as_type<float>(s.y);\n"
"    uint b0 = uint(as_type<int>(s.z)) * 4u, b1 = uint(as_type<int>(s.w)) * 4u;\n"
"    float4 r0 = bones[b0] * w0 + bones[b1] * w1;\n"
"    float4 r1 = bones[b0 + 1u] * w0 + bones[b1 + 1u] * w1;\n"
"    float4 r2 = bones[b0 + 2u] * w0 + bones[b1 + 2u] * w1;\n"
"    dst[id * 6u] = dot(r0, p);\n"
"    dst[id * 6u + 1u] = dot(r1, p);\n"
"    dst[id * 6u + 2u] = dot(r2, p);\n"
"    dst[id * 6u + 3u] = dot(r0.xyz, n);\n"
"    dst[id * 6u + 4u] = dot(r1.xyz, n);\n"
"    dst[id * 6u + 5u] = dot(r2.xyz, n);\n"
"}\n"
"\n"
"struct SkinIn {\n"
"    float3 pos [[attribute(0)]];\n"
"    float3 norm [[attribute(1)]];\n"
"};\n"
"struct SkinOut {\n"
"    float4 pos [[position]];\n"
"    float4 colour;\n"
"};\n"
"vertex SkinOut v_skinned(SkinIn in [[stage_in]])\n"
"{\n"
"    SkinOut o;\n"
"    o.pos = float4(in.pos, 1.0);\n"
"    o.colour = float4(in.norm, 1.0);\n"
"    return o;\n"
"}\n"
"fragment float4 f_skinned(SkinOut in [[stage_in]])\n"
"{\n"
"    return in.colour;\n"
"}\n";

enum { SKIN_READ, SKIN_APART, SKIN_SAME };      /* read back alone; drawn in a second command buffer; in the same one */
enum { SKIN_SIDE = 64, SKIN_CELLS = 16, SKIN_ROOM = 64, SKIN_FILL = 0xcd, SKIN_GREY = 64 };

/* the bones: rows 0-2 of each 4x4 (row 3, 0 0 0 1, is never read) -- x and y kept and moved by (tx, ty), z set to 0.5,
   and the third column (a, b, e), which the normal (0, 0, 1) becomes: the colour drawn */
static const float kSkinBones[4][16] = {
	{ 1, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0.5f, 0, 0, 0, 1 },                  /* red, where it is */
	{ 1, 0, 0, 0.25f, 0, 1, 1, 0, 0, 0, 0, 0.5f, 0, 0, 0, 1 },              /* green, to the right */
	{ 1, 0, 0, 0, 0, 1, 0, -0.25f, 0, 0, 1, 0.5f, 0, 0, 0, 1 },             /* blue, down */
	{ 1, 0, 1, -0.125f, 0, 1, 1, 0.375f, 0, 0, 0, 0.5f, 0, 0, 0, 1 },       /* yellow, left and up */
};
static const float kSkinWeights[3][2] = { { 1, 0 }, { 0.75f, 0.25f }, { 0.5f, 0.5f } };
/* a quad's six vertices in its cell, in cells (x right, y down): two triangles */
static const unsigned char kSkinCorners[6][2] = { { 0, 0 }, { 1, 0 }, { 0, 1 }, { 1, 0 }, { 1, 1 }, { 0, 1 } };

/* quad q's two bones and weights, the colour (r, g, b) they give its normal and the move they give its position */
static void
skin_quad(unsigned q, unsigned bone[2], float w[2], float rgb[3], float move[2])
{
	bone[0] = q % 4;
	bone[1] = q / 4 % 4;
	w[0] = kSkinWeights[q % 3][0];
	w[1] = kSkinWeights[q % 3][1];
	for (unsigned c = 0; c < 3; c++) {
		rgb[c] = w[0] * kSkinBones[bone[0]][4 * c + 2] + w[1] * kSkinBones[bone[1]][4 * c + 2];
	}
	move[0] = w[0] * kSkinBones[bone[0]][3] + w[1] * kSkinBones[bone[1]][3];
	move[1] = w[0] * kSkinBones[bone[0]][7] + w[1] * kSkinBones[bone[1]][7];
}

/* vertex v skinned: on its quad's cell in clip space at z 0.5, its normal the colour of its quad's bones */
static void
skin_vertex(unsigned v, float out[6])
{
	unsigned q = v / 6, bone[2];
	float w[2], rgb[3], move[2];

	skin_quad(q, bone, w, rgb, move);
	out[0] = (float)((q % SKIN_CELLS + kSkinCorners[v % 6][0]) * 4) / 32.0f - 1.0f;
	out[1] = 1.0f - (float)((q / SKIN_CELLS + kSkinCorners[v % 6][1]) * 4) / 32.0f;
	out[2] = 0.5f;
	out[3] = rgb[0];
	out[4] = rgb[1];
	out[5] = rgb[2];
}

/* the kernel's inputs for n vertices: each at its place less its bones' move, normal (0, 0, 1); weights and bones */
static void
skin_fill(unsigned n, float *src, uint32_t *skin)
{
	for (unsigned v = 0; v < n; v++) {
		float *s = src + v * 6, at[6], wt[2], rgb[3], move[2];
		uint32_t *k = skin + v * 4;
		unsigned bone[2];

		skin_vertex(v, at);
		skin_quad(v / 6, bone, wt, rgb, move);
		s[0] = at[0] - move[0];
		s[1] = at[1] - move[1];
		s[2] = 0;
		s[3] = 0;
		s[4] = 0;
		s[5] = 1;
		memcpy(&k[0], &wt[0], 4);
		memcpy(&k[1], &wt[1], 4);
		k[2] = bone[0];
		k[3] = bone[1];
	}
}

/*
 * The skinned picture (BGRA8): each 4x4 cell's middle 2x2 pixels against its quad's colour, or the clear's grey past
 * the last quad. The cells wrong; *drawn, the quads' cells that are not grey; the first wrong one's text in *first.
 */
static unsigned
skin_check(const unsigned char *px, unsigned quads, unsigned *drawn, NSString **first)
{
	unsigned wrong = 0;

	*drawn = 0;
	for (unsigned q = 0; q < SKIN_CELLS * SKIN_CELLS; q++) {
		unsigned cx = q % SKIN_CELLS, cy = q / SKIN_CELLS, want[3] = { SKIN_GREY, SKIN_GREY, SKIN_GREY }, bone[2];
		const unsigned char *p = px + ((cy * 4 + 1) * SKIN_SIDE + cx * 4 + 1) * 4;
		float w[2], rgb[3], move[2];
		BOOL off = NO;

		if (q < quads) {
			skin_quad(q, bone, w, rgb, move);
			want[0] = (unsigned)lroundf(rgb[2] * 255);      /* (B G R) */
			want[1] = (unsigned)lroundf(rgb[1] * 255);
			want[2] = (unsigned)lroundf(rgb[0] * 255);
			*drawn += !px_near(p, SKIN_GREY, SKIN_GREY, SKIN_GREY, 255, 2);
		}
		for (unsigned y = 0; y < 2; y++) {
			for (unsigned x = 0; x < 2; x++) {
				off |= !px_near(p + (y * SKIN_SIDE + x) * 4, want[0], want[1], want[2], 255, 2);
			}
		}
		if (off && wrong++ == 0) {
			*first = [NSString stringWithFormat:@"cell (%u,%u)%@: B G R A %u %u %u %u, not %u %u %u 255", cx, cy,
			    q < quads ? [NSString stringWithFormat:@" (quad %u: vertices %u-%u, group %u)", q, q * 6, q * 6 + 5,
			    q * 6 / 64] : @" (past the last quad)", p[0], p[1], p[2], p[3], want[0], want[1], want[2]];
		}
	}
	return wrong;
}

static void
test_metal_compute_skinning(MetalTest *t)
{
	static const struct {
		const char *name;
		unsigned n, how;
		BOOL threads, bytes, privately;
	} ways[] = {
		{ "the kernel alone, read back (1000 vertices: 16 groups of 64, the last 40 threads)", 1000, SKIN_READ, NO,
		    NO, NO },
		{ "then the picture drawn from it in a second command buffer", 1000, SKIN_APART, NO, NO, NO },
		{ "the kernel and the draw in one command buffer (the game's)", 1000, SKIN_SAME, NO, NO, NO },
		{ "one command buffer, 1152 vertices (18 whole groups)", 1152, SKIN_SAME, NO, NO, NO },
		{ "one command buffer, the count by -setBytes:", 1000, SKIN_SAME, NO, YES, NO },
		{ "one command buffer, the output a private buffer", 1000, SKIN_SAME, NO, NO, YES },
		{ "-dispatchThreads: 1000 in groups of 64 (non-uniform), read back", 1000, SKIN_READ, YES, NO, NO },
		{ "-dispatchThreads: and the draw in one command buffer", 1000, SKIN_SAME, YES, NO, NO },
	};
	enum { WAYS = sizeof(ways) / sizeof(ways[0]) };
	static unsigned char px[SKIN_SIDE * SKIN_SIDE * 4];
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:SKIN_SIDE height:SKIN_SIDE mipmapped:NO];
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLComputePipelineState> kernel;
	id<MTLRenderPipelineState> draw;
	id<MTLCommandQueue> queue;
	id<MTLBuffer> bones;
	BOOL nonuniform;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kSkinSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	kernel = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_skin"] error:&error];
	vd.attributes[0].format = MTLVertexFormatFloat3;
	vd.attributes[0].offset = 0;
	vd.attributes[0].bufferIndex = 0;
	vd.attributes[1].format = MTLVertexFormatFloat3;
	vd.attributes[1].offset = 12;
	vd.attributes[1].bufferIndex = 0;
	vd.layouts[0].stride = 24;
	p.vertexFunction = [lib newFunctionWithName:@"v_skinned"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_skinned"];
	p.vertexDescriptor = vd;
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	draw = kernel == nil ? nil : [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	if (kernel == nil || draw == nil) {
		[t fail:@"a pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	if (kernel.maxTotalThreadsPerThreadgroup < 64) {
		[t fail:@"the kernel's pipeline takes groups of at most %lu threads, not Unity's 64",
		    (unsigned long)kernel.maxTotalThreadsPerThreadgroup];
		return;
	}
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	queue = [g_device newCommandQueue];
	bones = [g_device newBufferWithBytes:kSkinBones length:sizeof(kSkinBones) options:MTLResourceStorageModeShared];
	nonuniform = [g_device supportsFamily:MTLGPUFamilyApple4];
	for (unsigned w = 0; w < WAYS; w++) {
		@autoreleasepool {
			unsigned n = ways[w].n, quads = n / 6;
			uint32_t count = n;
			NSString *problem = nil, *first = nil;
			BOOL hung = NO;
			id<MTLBuffer> src, skin, counts, out;
			id<MTLTexture> target = nil;
			id<MTLCommandBuffer> b, b2 = nil;
			id<MTLComputeCommandEncoder> c;

			if (ways[w].threads && !nonuniform) {
				[t note:@"%s: not run (no non-uniform threadgroups: not MTLGPUFamilyApple4)", ways[w].name];
				continue;
			}
			src = [g_device newBufferWithLength:n * 24 options:MTLResourceStorageModeShared];
			skin = [g_device newBufferWithLength:n * 16 options:MTLResourceStorageModeShared];
			counts = [g_device newBufferWithBytes:&count length:sizeof(count) options:MTLResourceStorageModeShared];
			out = [g_device newBufferWithLength:(n + SKIN_ROOM) * 24 options:ways[w].privately ?
			    MTLResourceStorageModePrivate : MTLResourceStorageModeShared];
			if (bones == nil || src == nil || skin == nil || counts == nil || out == nil) {
				[bad addObject:[NSString stringWithFormat:@"%s: a buffer was not made", ways[w].name]];
				continue;
			}
			skin_fill(n, src.contents, skin.contents);
			if (ways[w].privately) {
				/* (zeros first, in a command buffer of their own: a private buffer may come back holding an earlier
				 * way's vertices, which would draw the right picture for a kernel that did not run) */
				id<MTLCommandBuffer> z = [queue commandBuffer];
				id<MTLBlitCommandEncoder> f = [z blitCommandEncoder];

				[f fillBuffer:out range:NSMakeRange(0, out.length) value:0];
				[f endEncoding];
				if (!finish_within(@[ z ], 10, &hung, &problem)) {
					[bad addObject:[NSString stringWithFormat:@"%s: the zeros first: %@", ways[w].name, problem]];
					if (hung) {
						break;
					}
					continue;
				}
			} else {
				/* (zeros where a draw reads them -- a quad of zeros draws nothing; the fill where the CPU reads) */
				memset(out.contents, ways[w].how == SKIN_READ ? SKIN_FILL : 0, n * 24);
				memset((unsigned char *)out.contents + n * 24, SKIN_FILL, SKIN_ROOM * 24);
			}
			b = [queue commandBuffer];
			b.label = @"metal.compute.skinning";
			c = [b computeCommandEncoder];
			c.label = @"Internal-Skinning.main";
			[c setComputePipelineState:kernel];
			[c setBuffer:out offset:0 atIndex:0];
			if (ways[w].bytes) {
				[c setBytes:&count length:sizeof(count) atIndex:1];
			} else {
				[c setBuffer:counts offset:0 atIndex:1];
			}
			[c setBuffer:src offset:0 atIndex:2];
			[c setBuffer:skin offset:0 atIndex:3];
			[c setBuffer:bones offset:0 atIndex:4];
			if (ways[w].threads) {
				[c dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			} else {
				[c dispatchThreadgroups:MTLSizeMake((n + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			}
			[c endEncoding];
			if (ways[w].how != SKIN_READ) {
				MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
				id<MTLRenderCommandEncoder> e;

				target = [g_device newTextureWithDescriptor:td];
				d.colorAttachments[0].texture = target;
				d.colorAttachments[0].loadAction = MTLLoadActionClear;
				d.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.25, 0.25, 1);
				d.colorAttachments[0].storeAction = MTLStoreActionStore;
				if (ways[w].how == SKIN_APART) {
					b2 = [queue commandBuffer];
				}
				e = [(b2 != nil ? b2 : b) renderCommandEncoderWithDescriptor:d];
				[e setRenderPipelineState:draw];
				[e setVertexBuffer:out offset:0 atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:quads * 6];
				[e endEncoding];
			}
			if (!finish_within(b2 != nil ? @[ b, b2 ] : @[ b ], 10, &hung, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"%s: %@%@", ways[w].name, problem, hung && w + 1 < WAYS ?
				    @" (the ways after it were not run)" : @""]];
				if (hung) {
					break;
				}
				continue;
			}
			if (!ways[w].privately) {
				const uint32_t *room = (const uint32_t *)out.contents + n * 6;
				unsigned touched = 0;

				for (unsigned i = 0; i < SKIN_ROOM * 6; i++) {
					touched += room[i] != 0xcdcdcdcdu;
				}
				if (touched != 0) {
					[bad addObject:[NSString stringWithFormat:@"%s: %u words written past the %u vertices (threads "
					    "past the count went on)", ways[w].name, touched, n]];
					continue;
				}
			}
			if (ways[w].how == SKIN_READ) {
				const float *o = out.contents;
				unsigned wrong = 0, unwritten = 0;

				for (unsigned v = 0; v < n; v++) {
					float want[6];
					BOOL off = NO, untouched = YES;

					skin_vertex(v, want);
					for (unsigned k = 0; k < 6; k++) {
						uint32_t bits;

						memcpy(&bits, &o[v * 6 + k], 4);
						untouched &= bits == 0xcdcdcdcdu;
						off |= !(fabsf(o[v * 6 + k] - want[k]) <= 1e-5f);
					}
					unwritten += untouched;
					if (off && wrong++ == 0) {
						first = [NSString stringWithFormat:@"vertex %u (thread %u of group %u): %g %g %g, %g %g %g -- "
						    "not %g %g %g, %g %g %g", v, v % 64, v / 64, o[v * 6], o[v * 6 + 1], o[v * 6 + 2],
						    o[v * 6 + 3], o[v * 6 + 4], o[v * 6 + 5], want[0], want[1], want[2], want[3], want[4],
						    want[5]];
					}
				}
				if (wrong != 0) {
					[bad addObject:[NSString stringWithFormat:@"%s: %u of %u vertices wrong (%u not written), the "
					    "first %@", ways[w].name, wrong, n, unwritten, first]];
					continue;
				}
			} else {
				unsigned drawn = 0, wrong;

				[target getBytes:px bytesPerRow:SKIN_SIDE * 4 fromRegion:MTLRegionMake2D(0, 0, SKIN_SIDE, SKIN_SIDE)
				    mipmapLevel:0];
				if ((wrong = skin_check(px, quads, &drawn, &first)) != 0) {
					[bad addObject:[NSString stringWithFormat:@"%s: %u of %u cells wrong%@, the first %@", ways[w].name,
					    wrong, SKIN_CELLS * SKIN_CELLS, drawn == 0 ? @" -- nothing drawn: the draw read zeros where "
					    "the kernel's output should be" : @"", first]];
					continue;
				}
			}
			[good addObject:@(ways[w].name)];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], good.count != 0 ? [NSString stringWithFormat:
		    @" (right: %@)", [good componentsJoinedByString:@"; "]] : @""];
		return;
	}
	[t pass:@"Unity's skinning kernel (two bones a vertex, the count from buffer 1) right in every way: %@",
	    [good componentsJoinedByString:@"; "]];
}

/*
 * metal.ui.text (1.8 (47)): Unity's UI/Default shader drawing text, as Yamanote Rush's menus do. A font's atlas is an
 * A8Unorm texture, which reads (0, 0, 0, a); the shader adds _TextureSampleAdd, (1, 1, 1, 0) for a font, and multiplies
 * by the vertex colour, so a glyph takes the vertex colour and its coverage is the alpha; blended SourceAlpha /
 * OneMinusSourceAlpha. Vertices as Unity's UI makes them: float3 position, Color32 colour (UChar4Normalized), float2
 * uv, 24 bytes; 16-bit indices. Four glyphs in a 64x64 atlas made with -replaceRegion: (a vertical bar, a horizontal
 * bar, a frame, and a square of half coverage round one of whole coverage: an anti-aliased edge); four quads of text
 * over a background cleared to (0.1, 0.3, 0.6), each in its own vertex colour (the last at half alpha) showing another
 * glyph, into BGRA8Unorm_sRGB and into RG11B10Float. The same glyphs also written with -replaceRegion: into A8 atlases
 * of 512x1024 and 1024x1024 (the sizes the game's font atlases have) over a pattern, and drawn from there. Every pixel
 * against the blend worked out here: the vertex colour on a glyph, the background off it, between them at half
 * coverage. Then every byte of the two big atlases read back, and texels of each atlas read in a kernel, by read() and
 * by sample() (nearest, at the texel's centre): (0, 0, 0, a) each way. Last, the whole chain the game's UI is drawn
 * through, its frosted panels over the scene, text on them (ui_chain, below).
 */
static NSString *const kUiTextSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.ui.text: Unity's UI/Default, a font's A8 atlas plus (1, 1, 1, 0), times the vertex colour ---- */\n"
"struct UiIn {\n"
"    float3 pos [[attribute(0)]];\n"
"    float4 colour [[attribute(1)]];\n"
"    float2 uv [[attribute(2)]];\n"
"};\n"
"struct UiOut {\n"
"    float4 pos [[position]];\n"
"    float4 colour;\n"
"    float2 uv;\n"
"};\n"
"vertex UiOut v_ui(UiIn in [[stage_in]])\n"
"{\n"
"    UiOut o;\n"
"    o.pos = float4(in.pos, 1.0);\n"
"    o.colour = in.colour;\n"
"    o.uv = in.uv;\n"
"    return o;\n"
"}\n"
"fragment float4 f_ui(UiOut in [[stage_in]], texture2d<float> font [[texture(0)]], sampler s [[sampler(0)]],\n"
"    constant float4 &add [[buffer(0)]])\n"
"{\n"
"    return (font.sample(s, in.uv) + add) * in.colour;\n"
"}\n"
"\n"
"/* texels of an A8 texture by read() and by sample() at their centres (nearest, level 0) */\n"
"kernel void k_a8(device float4 *o [[buffer(0)]], const device uint2 *at [[buffer(1)]],\n"
"    texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], uint i [[thread_position_in_grid]])\n"
"{\n"
"    float2 size = float2(t.get_width(), t.get_height());\n"
"    o[2u * i] = t.read(at[i]);\n"
"    o[2u * i + 1u] = t.sample(s, (float2(at[i]) + 0.5) / size, level(0.0));\n"
"}\n"
"\n"
"/* the frosted panels' chain: the scene (ramps), a smaller copy of it, a panel that samples the copy where it is */\n"
"struct UiFull {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"vertex UiFull v_full(uint v [[vertex_id]])\n"
"{\n"
"    float2 c = float2(float((v << 1) & 2u), float(v & 2u));\n"
"    UiFull o;\n"
"    o.pos = float4(c * 2.0 - 1.0, 0.0, 1.0);\n"
"    o.uv = float2(c.x, 1.0 - c.y);\n"
"    return o;\n"
"}\n"
"fragment float4 f_scene(UiFull in [[stage_in]], constant float4 &k [[buffer(0)]])\n"
"{\n"
"    return float4(k.z * in.pos.x / k.x, k.w * in.pos.y / k.y, 0.5, 1.0);\n"
"}\n"
"fragment float4 f_copy(UiFull in [[stage_in]], texture2d<float> scene [[texture(0)]], sampler s [[sampler(0)]])\n"
"{\n"
"    return scene.sample(s, in.uv);\n"
"}\n"
"fragment float4 f_frost(UiOut in [[stage_in]], texture2d<float> tex [[texture(0)]],\n"
"    texture2d<float> blur [[texture(1)]], sampler s [[sampler(0)]], constant float4 *k [[buffer(0)]])\n"
"{\n"
"    float4 base = (tex.sample(s, in.uv) + k[0]) * in.colour;\n"
"    float3 frost = blur.sample(s, in.pos.xy / k[1].xy).rgb;\n"
"    return float4(frost * k[2].x + base.rgb * k[2].y + k[3].rgb, base.a);\n"
"}\n";

enum { UI_SIDE = 64, UI_READS = 16 };

/* a vertex of Unity's UI */
typedef struct {
	float pos[3];
	unsigned char colour[4];
	float uv[2];
} UiVertex;

static const unsigned char kUiColours[4][4] = {
	{ 230, 150, 50, 255 }, { 40, 220, 90, 255 }, { 250, 250, 250, 255 }, { 200, 60, 220, 128 },
};
static const double kUiBackground[3] = { 0.1, 0.3, 0.6 };

/* glyph g's coverage at (x, y) of its 32x32 cell, 0-255 */
static unsigned
ui_glyph(unsigned g, unsigned x, unsigned y)
{
	switch (g) {
	case 0:         /* a vertical bar */
		return x >= 12 && x < 20 && y >= 4 && y < 28 ? 255 : 0;
	case 1:         /* a horizontal bar */
		return x >= 4 && x < 28 && y >= 12 && y < 20 ? 255 : 0;
	case 2:         /* a frame */
		return x >= 4 && x < 28 && y >= 4 && y < 28 && !(x >= 8 && x < 24 && y >= 8 && y < 24) ? 255 : 0;
	default:        /* half coverage round whole */
		return x >= 14 && x < 18 && y >= 14 && y < 18 ? 255 : x >= 8 && x < 24 && y >= 8 && y < 24 ? 128 : 0;
	}
}

/* an atlas's byte at (x, y): the four glyphs' 64x64 block at (ox, oy), a pattern round it (a font's other glyphs) */
static unsigned char
ui_atlas_byte(unsigned x, unsigned y, unsigned ox, unsigned oy)
{
	if (x >= ox && x < ox + UI_SIDE && y >= oy && y < oy + UI_SIDE) {
		unsigned gx = x - ox, gy = y - oy;

		return (unsigned char)ui_glyph(gx / 32 + gy / 32 * 2, gx % 32, gy % 32);
	}
	return (unsigned char)(x * 7 + y * 13);
}

static double
ui_srgb(double l)
{
	l = l < 0 ? 0 : l > 1 ? 1 : l;
	return l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055;
}

static double
ui_linear(double s)
{
	return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4);
}

/* text pixel (x, y) after the blend over the background bg as the target holds it, linear: rgb and alpha; *m, the
   glyph's coverage there */
static void
ui_want(unsigned x, unsigned y, const double bg[3], double out[4], double *m)
{
	unsigned j = x / 32 + y / 32 * 2;
	double a;

	*m = ui_glyph((j + 1) % 4, x % 32, y % 32) / 255.0;
	a = *m * kUiColours[j][3] / 255.0;
	for (unsigned c = 0; c < 3; c++) {
		out[c] = kUiColours[j][c] / 255.0 * a + bg[c] * (1 - a);
	}
	out[3] = a * a + (1 - a);
}

/* the A8 atlases: 64x64 and the game's font atlases' sizes, each with the glyphs' 64x64 block at (ox, oy) */
typedef struct {
	unsigned w, h, ox, oy;
} UiAtlas;

static const UiAtlas kUiAtlases[3] = { { 64, 64, 0, 0 }, { 512, 1024, 448, 960 }, { 1024, 1024, 928, 960 } };

/* the frosted panels' chain: the blurred scene copy's size and the banner's (the game's) */
enum { UI_COPY_W = 443, UI_COPY_H = 959, UI_BANNER_W = 1825, UI_BANNER_H = 200 };

static const unsigned char kUiPanel[4] = { 200, 220, 255, 217 };        /* the panel's vertex colour: alpha 0.85 */
static const double kUiTint[3] = { 0.05, 0.05, 0.1 };                    /* ... and the tint it adds */
static const double kUiClear[4] = { 0.05, 0.1, 0.2, 1 };                 /* the UI targets' clear */

/* the banner, linear, at texel coordinates (x, y) (a texel's centre at i + 0.5): ramps in red and green */
static void
ui_banner(double x, double y, double out[3])
{
	out[0] = 0.1 + 0.8 * x / UI_BANNER_W;
	out[1] = 0.2 + 0.6 * y / UI_BANNER_H;
	out[2] = 0.3;
}

/* an RG11B10Float word's red, green and blue */
static void
ui_rg11b10(uint32_t word, double out[3])
{
	out[0] = small_float(word & 0x7ff, 6);
	out[1] = small_float((word >> 11) & 0x7ff, 6);
	out[2] = small_float(word >> 22, 5);
}

/* w x h RG11B10Float words sampled at (u, v) as a linear sampler does, clamped to the edges */
static void
ui_bilinear(const uint32_t *px, unsigned w, unsigned h, double u, double v, double out[3])
{
	double sx = u * w - 0.5, sy = v * h - 0.5;
	int x0 = (int)floor(sx), y0 = (int)floor(sy);
	double fx = sx - x0, fy = sy - y0;

	out[0] = out[1] = out[2] = 0;
	for (int k = 0; k < 4; k++) {
		int x = x0 + (k & 1), y = y0 + (k >> 1);
		double weight = ((k & 1) ? fx : 1 - fx) * ((k >> 1) ? fy : 1 - fy), c[3];

		x = x < 0 ? 0 : x >= (int)w ? (int)w - 1 : x;
		y = y < 0 ? 0 : y >= (int)h ? (int)h - 1 : y;
		ui_rg11b10(px[y * w + x], c);
		for (unsigned i = 0; i < 3; i++) {
			out[i] += weight * c[i];
		}
	}
}

/* a UI quad over the pixels r = (x0, y0, x1, y1) of a w x h target, its uv (u0, v0, u1, v1), one colour */
static void
ui_quad(UiVertex *q, double w, double h, const double r[4], const double uv[4], const unsigned char colour[4])
{
	for (unsigned k = 0; k < 4; k++) {
		q[k].pos[0] = (float)(r[(k & 1) ? 2 : 0] / w * 2 - 1);
		q[k].pos[1] = (float)(1 - r[(k & 2) ? 3 : 1] / h * 2);
		q[k].pos[2] = 0;
		memcpy(q[k].colour, colour, 4);
		q[k].uv[0] = (float)uv[(k & 1) ? 2 : 0];
		q[k].uv[1] = (float)uv[(k & 2) ? 3 : 1];
	}
}

/* a value as a target of the format holds it, read back as linear (sRGB: encoded to a byte and decoded) */
static double
ui_held(double v, BOOL srgb)
{
	v = v < 0 ? 0 : v > 1 ? 1 : v;
	return srgb ? ui_linear(round(ui_srgb(v) * 255) / 255) : round(v * 255) / 255;
}

/*
 * The frosted panels' chain, as Yamanote Rush's UI draws over its scene (12-22 census: UI/Default into a 2048x1536
 * RGBA8Unorm, sampling the A8 fonts, a 1825x200 RGBA8Unorm_sRGB, and a 443x959 RG11B10Float -- the blurred scene
 * that its YR/UIFrost and YR/UISheen panels show through). The scene: 673x1458 RG11B10Float at 4x, red a ramp to 3.0
 * and green to 1.5, resolved; its copy, 443x959, by a linear sampler. Then into a 2048x1536 RGBA8Unorm (the game's UI
 * target) and into a 1080x2400 BGRA8Unorm_sRGB (the screen's): a panel at alpha 0.85 that samples the copy where it is
 * on the screen (a quarter of it, plus a quarter of its vertex colour and a tint), a 1825x200 banner through UI/Default
 * (scaled to the screen's width), and text on the panel from the 512x1024 atlas (the 2048x1536) or the 1024x1024
 * (the screen's). One command buffer. The scene read back against its ramps; the copy against the scene read back,
 * sampled here; every pixel of the two targets against the blend worked out here from the copy read back. Problems
 * into bad; YES when all of it was right.
 */
static BOOL
ui_chain(id<MTLLibrary> lib, id<MTLCommandQueue> queue, id<MTLSamplerState> linear, id<MTLTexture> __strong *fonts,
    NSMutableArray<NSString *> *bad)
{
	static const struct {
		MTLPixelFormat format;
		unsigned w, h, atlas;
		BOOL srgb;
		const char *name;
	} targets[2] = {
		{ MTLPixelFormatRGBA8Unorm, 2048, 1536, 1, NO, "the 2048x1536 RGBA8Unorm" },
		{ MTLPixelFormatBGRA8Unorm_sRGB, 1080, 2400, 2, YES, "the 1080x2400 BGRA8Unorm_sRGB" },
	};
	static const float none[4] = { 0, 0, 0, 0 }, font[4] = { 1, 1, 1, 0 };
	static const unsigned char opaque[4] = { 255, 255, 255, 255 };
	const float sceneK[4] = { PERF_W, PERF_H, 3.0f, 1.5f };
	const unsigned before = (unsigned)bad.count;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	MTLTextureDescriptor *td;
	NSError *error = nil;
	NSString *problem = nil;
	id<MTLRenderPipelineState> scene, copy, ui[2], frost[2];
	id<MTLTexture> samples, resolved, small, white, banner, out[2];
	id<MTLBuffer> backScene, backCopy, back[2], vb[2], ib;
	id<MTLCommandBuffer> b;
	id<MTLRenderCommandEncoder> e;
	id<MTLBlitCommandEncoder> blit;
	MTLRenderPassDescriptor *d;
	uint16_t ix[36];

	/* the pipelines: the scene's (4x), the copy's, and UI/Default and the panel's into each target, blended */
	p.vertexFunction = [lib newFunctionWithName:@"v_full"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_scene"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
	p.rasterSampleCount = 4;
	scene = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.fragmentFunction = [lib newFunctionWithName:@"f_copy"];
	p.rasterSampleCount = 1;
	copy = scene != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
	vd.attributes[0].format = MTLVertexFormatFloat3;
	vd.attributes[0].offset = offsetof(UiVertex, pos);
	vd.attributes[1].format = MTLVertexFormatUChar4Normalized;
	vd.attributes[1].offset = offsetof(UiVertex, colour);
	vd.attributes[2].format = MTLVertexFormatFloat2;
	vd.attributes[2].offset = offsetof(UiVertex, uv);
	vd.layouts[0].stride = sizeof(UiVertex);
	p.vertexFunction = [lib newFunctionWithName:@"v_ui"];
	p.vertexDescriptor = vd;
	p.colorAttachments[0].blendingEnabled = YES;
	p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
	p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorSourceAlpha;
	p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	for (unsigned tg = 0; tg < 2; tg++) {
		p.colorAttachments[0].pixelFormat = targets[tg].format;
		p.fragmentFunction = [lib newFunctionWithName:@"f_ui"];
		ui[tg] = copy != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
		p.fragmentFunction = [lib newFunctionWithName:@"f_frost"];
		frost[tg] = ui[tg] != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
	}
	if (frost[0] == nil || frost[1] == nil) {
		[bad addObject:[NSString stringWithFormat:@"the frosted panels: a pipeline was refused: %@",
		    error.localizedDescription ?: @"nil, no error"]];
		return NO;
	}

	/* the textures */
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float width:PERF_W height:PERF_H
	    mipmapped:NO];
	td.storageMode = MTLStorageModePrivate;
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	resolved = [g_device newTextureWithDescriptor:td];
	td.width = UI_COPY_W;
	td.height = UI_COPY_H;
	small = [g_device newTextureWithDescriptor:td];
	for (unsigned tg = 0; tg < 2; tg++) {
		td.pixelFormat = targets[tg].format;
		td.width = targets[tg].w;
		td.height = targets[tg].h;
		out[tg] = [g_device newTextureWithDescriptor:td];
		back[tg] = [g_device newBufferWithLength:targets[tg].w * targets[tg].h * 4
		    options:MTLResourceStorageModeShared];
	}
	td.pixelFormat = MTLPixelFormatRG11B10Float;
	td.width = PERF_W;
	td.height = PERF_H;
	td.textureType = MTLTextureType2DMultisample;
	td.sampleCount = 4;
	td.usage = MTLTextureUsageRenderTarget;
	samples = [g_device newTextureWithDescriptor:td];
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4
	    mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead;
	white = [g_device newTextureWithDescriptor:td];
	td.pixelFormat = MTLPixelFormatRGBA8Unorm_sRGB;
	td.width = UI_BANNER_W;
	td.height = UI_BANNER_H;
	banner = [g_device newTextureWithDescriptor:td];
	backScene = [g_device newBufferWithLength:PERF_W * PERF_H * 4 options:MTLResourceStorageModeShared];
	backCopy = [g_device newBufferWithLength:UI_COPY_W * UI_COPY_H * 4 options:MTLResourceStorageModeShared];
	if (resolved == nil || small == nil || samples == nil || white == nil || banner == nil || out[0] == nil ||
	    out[1] == nil || back[0] == nil || back[1] == nil || backScene == nil || backCopy == nil) {
		[bad addObject:@"the frosted panels: a texture or buffer was not made"];
		return NO;
	}
	{
		NSMutableData *bytes = [NSMutableData dataWithLength:UI_BANNER_W * UI_BANNER_H * 4];
		unsigned char *q = bytes.mutableBytes;

		memset(q, 255, 4 * 4 * 4);
		[white replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:q bytesPerRow:16];
		for (unsigned y = 0; y < UI_BANNER_H; y++) {
			for (unsigned x = 0; x < UI_BANNER_W; x++, q += 4) {
				double c[3];

				ui_banner(x + 0.5, y + 0.5, c);
				q[0] = (unsigned char)lround(ui_srgb(c[0]) * 255);
				q[1] = (unsigned char)lround(ui_srgb(c[1]) * 255);
				q[2] = (unsigned char)lround(ui_srgb(c[2]) * 255);
				q[3] = 255;
			}
		}
		[banner replaceRegion:MTLRegionMake2D(0, 0, UI_BANNER_W, UI_BANNER_H) mipmapLevel:0 withBytes:bytes.bytes
		    bytesPerRow:UI_BANNER_W * 4];
	}

	/* each target's quads: the panel, the banner, the text's four (glyph j showing glyph (j + 1) % 4) */
	for (unsigned q = 0; q < 6; q++) {
		static const unsigned char corner[6] = { 0, 1, 2, 1, 3, 2 };

		for (unsigned k = 0; k < 6; k++) {
			ix[q * 6 + k] = (uint16_t)(q * 4 + corner[k]);
		}
	}
	ib = [g_device newBufferWithBytes:ix length:sizeof(ix) options:MTLResourceStorageModeShared];
	for (unsigned tg = 0; tg < 2; tg++) {
		const unsigned w = targets[tg].w, h = targets[tg].h, bw = w >= UI_BANNER_W + 100 ? UI_BANNER_W : w - 80;
		const UiAtlas *a = &kUiAtlases[targets[tg].atlas];
		const double panel[4] = { w / 8, h / 4, w * 7 / 8, h * 3 / 4 }, whole[4] = { 0, 0, 1, 1 };
		const double strip[4] = { (w - bw) / 2, 100, (w - bw) / 2 + bw, 100 + UI_BANNER_H };
		UiVertex v[24];

		ui_quad(&v[0], w, h, panel, whole, kUiPanel);
		ui_quad(&v[4], w, h, strip, whole, opaque);
		for (unsigned j = 0; j < 4; j++) {
			unsigned g = (j + 1) % 4, x = w / 2 - 32 + j % 2 * 32, y = h / 2 - 32 + j / 2 * 32;
			const double r[4] = { x, y, x + 32, y + 32 };
			const double uv[4] = { (double)(a->ox + g % 2 * 32) / a->w, (double)(a->oy + g / 2 * 32) / a->h,
			    (double)(a->ox + g % 2 * 32 + 32) / a->w, (double)(a->oy + g / 2 * 32 + 32) / a->h };

			ui_quad(&v[8 + j * 4], w, h, r, uv, kUiColours[j]);
		}
		vb[tg] = [g_device newBufferWithBytes:v length:sizeof(v) options:MTLResourceStorageModeShared];
	}
	if (ib == nil || vb[0] == nil || vb[1] == nil) {
		[bad addObject:@"the frosted panels: a buffer was not made"];
		return NO;
	}

	/* the chain, one command buffer: the scene at 4x resolved; its copy; the two targets; all of it read back */
	b = [queue commandBuffer];
	b.label = @"metal.ui.text: frosted panels";
	d = [MTLRenderPassDescriptor renderPassDescriptor];
	d.colorAttachments[0].texture = samples;
	d.colorAttachments[0].resolveTexture = resolved;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
	d.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setRenderPipelineState:scene];
	[e setFragmentBytes:sceneK length:sizeof(sceneK) atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	d = [MTLRenderPassDescriptor renderPassDescriptor];
	d.colorAttachments[0].texture = small;
	d.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setRenderPipelineState:copy];
	[e setFragmentTexture:resolved atIndex:0];
	[e setFragmentSamplerState:linear atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	for (unsigned tg = 0; tg < 2; tg++) {
		const float k[16] = { 0, 0, 0, 0, (float)targets[tg].w, (float)targets[tg].h, 0, 0, 0.25f, 0.25f, 0, 0,
		    (float)kUiTint[0], (float)kUiTint[1], (float)kUiTint[2], 0 };

		d = [MTLRenderPassDescriptor renderPassDescriptor];
		d.colorAttachments[0].texture = out[tg];
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].clearColor = MTLClearColorMake(kUiClear[0], kUiClear[1], kUiClear[2], kUiClear[3]);
		d.colorAttachments[0].storeAction = MTLStoreActionStore;
		e = [b renderCommandEncoderWithDescriptor:d];
		[e setVertexBuffer:vb[tg] offset:0 atIndex:0];
		[e setFragmentSamplerState:linear atIndex:0];
		[e setRenderPipelineState:frost[tg]];
		[e setFragmentTexture:white atIndex:0];
		[e setFragmentTexture:small atIndex:1];
		[e setFragmentBytes:k length:sizeof(k) atIndex:0];
		[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16 indexBuffer:ib
		    indexBufferOffset:0];
		[e setRenderPipelineState:ui[tg]];
		[e setFragmentTexture:banner atIndex:0];
		[e setFragmentBytes:none length:sizeof(none) atIndex:0];
		[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16 indexBuffer:ib
		    indexBufferOffset:12];
		[e setFragmentTexture:fonts[targets[tg].atlas] atIndex:0];
		[e setFragmentBytes:font length:sizeof(font) atIndex:0];
		[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:24 indexType:MTLIndexTypeUInt16 indexBuffer:ib
		    indexBufferOffset:24];
		[e endEncoding];
	}
	blit = [b blitCommandEncoder];
	[blit copyFromTexture:resolved sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
	    sourceSize:MTLSizeMake(PERF_W, PERF_H, 1) toBuffer:backScene destinationOffset:0
	    destinationBytesPerRow:PERF_W * 4 destinationBytesPerImage:PERF_W * PERF_H * 4];
	[blit copyFromTexture:small sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
	    sourceSize:MTLSizeMake(UI_COPY_W, UI_COPY_H, 1) toBuffer:backCopy destinationOffset:0
	    destinationBytesPerRow:UI_COPY_W * 4 destinationBytesPerImage:UI_COPY_W * UI_COPY_H * 4];
	for (unsigned tg = 0; tg < 2; tg++) {
		[blit copyFromTexture:out[tg] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		    sourceSize:MTLSizeMake(targets[tg].w, targets[tg].h, 1) toBuffer:back[tg] destinationOffset:0
		    destinationBytesPerRow:targets[tg].w * 4 destinationBytesPerImage:targets[tg].w * targets[tg].h * 4];
	}
	[blit endEncoding];
	if (!finish(b, &problem)) {
		[bad addObject:[NSString stringWithFormat:@"the frosted panels: %@", problem]];
		return NO;
	}

	/* the scene against its ramps; the copy against the scene sampled here */
	{
		const uint32_t *px = backScene.contents, *cp = backCopy.contents;
		unsigned wrong = 0, copyWrong = 0;
		NSString *first = nil, *copyFirst = nil;

		for (unsigned y = 0; y < PERF_H; y++) {
			for (unsigned x = 0; x < PERF_W; x++) {
				double want[3] = { 3.0 * (x + 0.5) / PERF_W, 1.5 * (y + 0.5) / PERF_H, 0.5 }, got[3];

				ui_rg11b10(px[y * PERF_W + x], got);
				for (unsigned c = 0; c < 3; c++) {
					if (!(fabs(got[c] - want[c]) <= 0.04 * want[c] + 0.004)) {
						if (wrong++ == 0) {
							first = [NSString stringWithFormat:@"(%u,%u) %.4g %.4g %.4g, not %.4g %.4g %.4g", x, y,
							    got[0], got[1], got[2], want[0], want[1], want[2]];
						}
						break;
					}
				}
			}
		}
		if (wrong != 0) {
			[bad addObject:[NSString stringWithFormat:@"the frosted panels' scene (673x1458 RG11B10Float, 4x, "
			    "resolved): %u pixels wrong, the first %@", wrong, first]];
		}
		for (unsigned y = 0; y < UI_COPY_H; y++) {
			for (unsigned x = 0; x < UI_COPY_W; x++) {
				double want[3], got[3];

				ui_bilinear(px, PERF_W, PERF_H, (x + 0.5) / UI_COPY_W, (y + 0.5) / UI_COPY_H, want);
				ui_rg11b10(cp[y * UI_COPY_W + x], got);
				for (unsigned c = 0; c < 3; c++) {
					if (!(fabs(got[c] - want[c]) <= 0.025 * want[c] + 0.003)) {
						if (copyWrong++ == 0) {
							copyFirst = [NSString stringWithFormat:@"(%u,%u) %.4g %.4g %.4g, not %.4g %.4g %.4g", x, y,
							    got[0], got[1], got[2], want[0], want[1], want[2]];
						}
						break;
					}
				}
			}
		}
		if (copyWrong != 0) {
			[bad addObject:[NSString stringWithFormat:@"the frosted panels' copy (443x959 RG11B10Float, sampled from "
			    "the scene): %u pixels wrong, the first %@", copyWrong, copyFirst]];
		}
	}

	/* each target's every pixel: the background, the panel, the banner, the text on the panel */
	for (unsigned tg = 0; tg < 2; tg++) {
		static const char *const kinds[4] = { "background", "panel", "banner", "text" };
		const unsigned w = targets[tg].w, h = targets[tg].h, bw = w >= UI_BANNER_W + 100 ? UI_BANNER_W : w - 80;
		const unsigned bx = (w - bw) / 2, tx = w / 2 - 32, ty = h / 2 - 32;
		const BOOL srgb = targets[tg].srgb;
		const unsigned ch[3] = { srgb ? 2 : 0, 1, srgb ? 0 : 2 };       /* where red, green and blue are */
		const double a = kUiPanel[3] / 255.0;
		const unsigned char *px = back[tg].contents;
		unsigned wrong[4] = { 0, 0, 0, 0 };
		NSString *firsts[4] = { nil, nil, nil, nil };
		double held[4];

		for (unsigned c = 0; c < 4; c++) {
			held[c] = ui_held(kUiClear[c], srgb && c < 3);
		}
		for (unsigned y = 0; y < h; y++) {
			for (unsigned x = 0; x < w; x++) {
				const unsigned char *q = px + ((size_t)y * w + x) * 4;
				double want[4];
				unsigned kind, tol = 3;
				BOOL off = NO;

				if (x >= w / 8 && x < w * 7 / 8 && y >= h / 4 && y < h * 3 / 4) {
					double frost[3];

					kind = 1;
					ui_bilinear(backCopy.contents, UI_COPY_W, UI_COPY_H, (x + 0.5) / w, (y + 0.5) / h, frost);
					for (unsigned c = 0; c < 3; c++) {
						double lit = frost[c] * 0.25 + kUiPanel[c] / 255.0 * 0.25 + kUiTint[c];

						want[c] = lit * a + held[c] * (1 - a);
					}
					want[3] = a * a + held[3] * (1 - a);
					if (x >= tx && x < tx + 64 && y >= ty && y < ty + 64) {
						unsigned j = (x - tx) / 32 + (y - ty) / 32 * 2;
						double t = ui_glyph((j + 1) % 4, (x - tx) % 32, (y - ty) % 32) / 255.0 * kUiColours[j][3] / 255;

						kind = 3;
						tol = 4;
						for (unsigned c = 0; c < 4; c++) {
							double under = ui_held(want[c], srgb && c < 3);

							want[c] = c < 3 ? kUiColours[j][c] / 255.0 * t + under * (1 - t) : t * t + under * (1 - t);
						}
					}
				} else if (x >= bx && x < bx + bw && y >= 100 && y < 100 + UI_BANNER_H) {
					kind = 2;
					ui_banner((x + 0.5 - bx) / bw * UI_BANNER_W, y + 0.5 - 100, want);
					want[3] = 1;
				} else {
					kind = 0;
					memcpy(want, kUiClear, sizeof(want));
				}
				for (unsigned c = 0; c < 4; c++) {
					double v = want[c] < 0 ? 0 : want[c] > 1 ? 1 : want[c];
					long code = lround((srgb && c < 3 ? ui_srgb(v) : v) * 255);

					off |= labs((long)q[c < 3 ? ch[c] : 3] - code) > (long)tol;
				}
				if (off && wrong[kind]++ == 0) {
					firsts[kind] = [NSString stringWithFormat:@"(%u,%u) R G B A %u %u %u %u, not %.0f %.0f %.0f %.0f",
					    x, y, q[ch[0]], q[1], q[ch[2]], q[3], (srgb ? ui_srgb(want[0]) : want[0]) * 255,
					    (srgb ? ui_srgb(want[1]) : want[1]) * 255, (srgb ? ui_srgb(want[2]) : want[2]) * 255,
					    want[3] * 255];
				}
			}
		}
		if (wrong[0] + wrong[1] + wrong[2] + wrong[3] != 0) {
			NSMutableArray<NSString *> *parts = [NSMutableArray array];

			for (unsigned k = 0; k < 4; k++) {
				if (wrong[k] != 0) {
					[parts addObject:[NSString stringWithFormat:@"%u %s pixels (the first %@)", wrong[k], kinds[k],
					    firsts[k]]];
				}
			}
			[bad addObject:[NSString stringWithFormat:@"the frosted panels into %s: %@ wrong", targets[tg].name,
			    [parts componentsJoinedByString:@", "]]];
		}
	}
	return bad.count == before;
}

static void
test_metal_ui_text(MetalTest *t)
{
	const UiAtlas *atlases = kUiAtlases;
	static const struct {
		MTLPixelFormat format;
		const char *name;
	} targets[2] = {
		{ MTLPixelFormatBGRA8Unorm_sRGB, "BGRA8Unorm_sRGB" }, { MTLPixelFormatRG11B10Float, "RG11B10Float" },
	};
	static const float add[4] = { 1, 1, 1, 0 };
	static uint32_t px[UI_SIDE * UI_SIDE];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLRenderPipelineState> pipes[2];
	id<MTLComputePipelineState> reader;
	id<MTLSamplerState> linear, nearest;
	id<MTLTexture> fonts[3];
	id<MTLCommandQueue> queue;
	unsigned passes = 0;
	BOOL chain;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples (the frosted panels' scene is 4x)"];
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kUiTextSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	vd.attributes[0].format = MTLVertexFormatFloat3;
	vd.attributes[0].offset = offsetof(UiVertex, pos);
	vd.attributes[1].format = MTLVertexFormatUChar4Normalized;
	vd.attributes[1].offset = offsetof(UiVertex, colour);
	vd.attributes[2].format = MTLVertexFormatFloat2;
	vd.attributes[2].offset = offsetof(UiVertex, uv);
	vd.layouts[0].stride = sizeof(UiVertex);
	p.vertexFunction = [lib newFunctionWithName:@"v_ui"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_ui"];
	p.vertexDescriptor = vd;
	p.colorAttachments[0].blendingEnabled = YES;
	p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
	p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorSourceAlpha;
	p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	for (unsigned tg = 0; tg < 2; tg++) {
		p.colorAttachments[0].pixelFormat = targets[tg].format;
		pipes[tg] = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	}
	reader = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_a8"] error:&error];
	if (pipes[0] == nil || pipes[1] == nil || reader == nil) {
		[t fail:@"a pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	sd.minFilter = MTLSamplerMinMagFilterLinear;
	sd.magFilter = MTLSamplerMinMagFilterLinear;
	linear = [g_device newSamplerStateWithDescriptor:sd];
	sd.minFilter = MTLSamplerMinMagFilterNearest;
	sd.magFilter = MTLSamplerMinMagFilterNearest;
	nearest = [g_device newSamplerStateWithDescriptor:sd];
	queue = [g_device newCommandQueue];

	/* the atlases: the big ones a pattern first, then the glyphs' block over it, as a font's atlas takes a glyph */
	for (unsigned a = 0; a < 3; a++) {
		MTLTextureDescriptor *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatA8Unorm
		    width:atlases[a].w height:atlases[a].h mipmapped:NO];
		NSMutableData *all = [NSMutableData dataWithLength:atlases[a].w * atlases[a].h];
		unsigned char block[UI_SIDE * UI_SIDE], *bytes = all.mutableBytes;

		ad.usage = MTLTextureUsageShaderRead;
		if ((fonts[a] = [g_device newTextureWithDescriptor:ad]) == nil) {
			[t fail:@"no %ux%u A8Unorm texture", atlases[a].w, atlases[a].h];
			return;
		}
		for (unsigned y = 0; y < atlases[a].h; y++) {
			for (unsigned x = 0; x < atlases[a].w; x++) {
				bytes[y * atlases[a].w + x] = (unsigned char)(x * 7 + y * 13);
			}
		}
		for (unsigned y = 0; y < UI_SIDE; y++) {
			for (unsigned x = 0; x < UI_SIDE; x++) {
				block[y * UI_SIDE + x] = ui_atlas_byte(atlases[a].ox + x, atlases[a].oy + y, atlases[a].ox,
				    atlases[a].oy);
			}
		}
		if (atlases[a].w != UI_SIDE) {
			[fonts[a] replaceRegion:MTLRegionMake2D(0, 0, atlases[a].w, atlases[a].h) mipmapLevel:0 withBytes:bytes
			    bytesPerRow:atlases[a].w];
		}
		[fonts[a] replaceRegion:MTLRegionMake2D(atlases[a].ox, atlases[a].oy, UI_SIDE, UI_SIDE) mipmapLevel:0
		    withBytes:block bytesPerRow:UI_SIDE];
	}

	/* the text: each atlas into each target */
	for (unsigned a = 0; a < 3; a++) {
		for (unsigned tg = 0; tg < 2; tg++) {
			@autoreleasepool {
				MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:targets[tg].format
				    width:UI_SIDE height:UI_SIDE mipmapped:NO];
				MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
				UiVertex v[16];
				uint16_t ix[24];
				unsigned wrong[3] = { 0, 0, 0 };
				NSString *firsts[3] = { nil, nil, nil }, *problem = nil;
				double bg[3];
				id<MTLTexture> target;
				id<MTLBuffer> vb, ib;
				id<MTLCommandBuffer> b;
				id<MTLRenderCommandEncoder> e;

				for (unsigned j = 0; j < 4; j++) {
					unsigned g = (j + 1) % 4;
					float x0 = (float)(j % 2) - 1, y0 = 1 - (float)(j / 2), w = (float)atlases[a].w,
					    h = (float)atlases[a].h;
					float u0 = (float)(atlases[a].ox + g % 2 * 32) / w, v0 = (float)(atlases[a].oy + g / 2 * 32) / h;

					for (unsigned k = 0; k < 4; k++) {
						UiVertex *q = &v[j * 4 + k];

						q->pos[0] = x0 + (float)(k % 2);
						q->pos[1] = y0 - (float)(k / 2);
						q->pos[2] = 0;
						memcpy(q->colour, kUiColours[j], 4);
						q->uv[0] = u0 + (float)(k % 2) * 32 / w;
						q->uv[1] = v0 + (float)(k / 2) * 32 / h;
					}
					ix[j * 6] = (uint16_t)(j * 4);
					ix[j * 6 + 1] = (uint16_t)(j * 4 + 1);
					ix[j * 6 + 2] = (uint16_t)(j * 4 + 2);
					ix[j * 6 + 3] = (uint16_t)(j * 4 + 1);
					ix[j * 6 + 4] = (uint16_t)(j * 4 + 3);
					ix[j * 6 + 5] = (uint16_t)(j * 4 + 2);
				}
				cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
				target = [g_device newTextureWithDescriptor:cd];
				vb = [g_device newBufferWithBytes:v length:sizeof(v) options:MTLResourceStorageModeShared];
				ib = [g_device newBufferWithBytes:ix length:sizeof(ix) options:MTLResourceStorageModeShared];
				if (target == nil || vb == nil || ib == nil) {
					[bad addObject:[NSString stringWithFormat:@"%s: a target or buffer was not made",
					    targets[tg].name]];
					continue;
				}
				d.colorAttachments[0].texture = target;
				d.colorAttachments[0].loadAction = MTLLoadActionClear;
				d.colorAttachments[0].clearColor = MTLClearColorMake(kUiBackground[0], kUiBackground[1],
				    kUiBackground[2], 1);
				d.colorAttachments[0].storeAction = MTLStoreActionStore;
				b = [queue commandBuffer];
				e = [b renderCommandEncoderWithDescriptor:d];
				[e setRenderPipelineState:pipes[tg]];
				[e setVertexBuffer:vb offset:0 atIndex:0];
				[e setFragmentTexture:fonts[a] atIndex:0];
				[e setFragmentSamplerState:linear atIndex:0];
				[e setFragmentBytes:add length:sizeof(add) atIndex:0];
				[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:24 indexType:MTLIndexTypeUInt16
				    indexBuffer:ib indexBufferOffset:0];
				[e endEncoding];
				if (!finish(b, &problem)) {
					[bad addObject:[NSString stringWithFormat:@"%s from the %ux%u atlas: %@", targets[tg].name,
					    atlases[a].w, atlases[a].h, problem]];
					continue;
				}
				[target getBytes:px bytesPerRow:UI_SIDE * 4 fromRegion:MTLRegionMake2D(0, 0, UI_SIDE, UI_SIDE)
				    mipmapLevel:0];
				/* the background as the target holds it, which the blend reads back */
				for (unsigned c = 0; c < 3; c++) {
					bg[c] = tg == 0 ? ui_linear(round(ui_srgb(kUiBackground[c]) * 255) / 255) : kUiBackground[c];
				}
				for (unsigned y = 0; y < UI_SIDE; y++) {
					for (unsigned x = 0; x < UI_SIDE; x++) {
						const uint32_t word = px[y * UI_SIDE + x];
						double want[4], got[4], m;
						BOOL off = NO;
						unsigned kind;

						ui_want(x, y, bg, want, &m);
						kind = m == 0 ? 0 : m == 1 ? 1 : 2;
						if (tg == 0) {
							const unsigned char *q = (const unsigned char *)&px[y * UI_SIDE + x];

							got[0] = q[2] / 255.0;
							got[1] = q[1] / 255.0;
							got[2] = q[0] / 255.0;
							got[3] = q[3] / 255.0;
							off = !px_near(q, (unsigned)lround(ui_srgb(want[2]) * 255),
							    (unsigned)lround(ui_srgb(want[1]) * 255), (unsigned)lround(ui_srgb(want[0]) * 255),
							    (unsigned)lround(want[3] * 255), 3);
							for (unsigned c = 0; c < 3; c++) {
								want[c] = ui_srgb(want[c]);      /* (said as the bytes say it) */
							}
						} else {
							got[0] = small_float(word & 0x7ff, 6);
							got[1] = small_float((word >> 11) & 0x7ff, 6);
							got[2] = small_float(word >> 22, 5);
							got[3] = want[3] = 1;
							for (unsigned c = 0; c < 3; c++) {
								off |= !(fabs(got[c] - want[c]) <= 0.04 * want[c] + 0.004);
							}
						}
						if (off && wrong[kind]++ == 0) {
							firsts[kind] = [NSString stringWithFormat:@"(%u,%u) %.3f %.3f %.3f %.3f, not %.3f %.3f "
							    "%.3f %.3f", x, y, got[0], got[1], got[2], got[3], want[0], want[1], want[2], want[3]];
						}
					}
				}
				if (wrong[0] + wrong[1] + wrong[2] != 0) {
					NSMutableArray<NSString *> *parts = [NSMutableArray array];
					static const char *const kinds[3] = { "background", "glyph", "half-coverage" };

					for (unsigned k = 0; k < 3; k++) {
						if (wrong[k] != 0) {
							[parts addObject:[NSString stringWithFormat:@"%u %s pixels (the first %@)", wrong[k],
							    kinds[k], firsts[k]]];
						}
					}
					[bad addObject:[NSString stringWithFormat:@"%s from the %ux%u atlas (%s): %@ wrong",
					    targets[tg].name, atlases[a].w, atlases[a].h, tg == 0 ? "R G B A, sRGB-encoded" : "R G B",
					    [parts componentsJoinedByString:@", "]]];
					continue;
				}
				passes++;
			}
		}
	}

	/* the big atlases' every byte; then texels of each atlas by read() and sample() in a kernel */
	for (unsigned a = 0; a < 3; a++) {
		@autoreleasepool {
			const unsigned w = atlases[a].w, h = atlases[a].h, ox = atlases[a].ox, oy = atlases[a].oy;
			const uint32_t at[UI_READS][2] = {
				{ 0, 0 }, { w - 1, 0 }, { 0, h - 1 }, { w - 1, h - 1 }, { ox + 16, oy + 16 }, { ox + 2, oy + 2 },
				{ ox + 48, oy + 16 }, { ox + 16, oy + 48 }, { ox + 5, oy + 37 }, { ox + 48, oy + 48 },
				{ ox + 42, oy + 42 }, { w / 2, h / 2 }, { w / 3, h * 2 / 3 }, { 123 % w, 457 % h }, { w - 7, h / 5 },
				{ ox + 63, oy + 63 },
			};
			NSMutableData *back = [NSMutableData dataWithLength:w * h];
			const unsigned char *bytes = back.bytes;
			unsigned wrong = 0, readWrong = 0;
			NSString *first = nil, *problem = nil;
			id<MTLBuffer> coords = [g_device newBufferWithBytes:at length:sizeof(at)
			    options:MTLResourceStorageModeShared];
			id<MTLBuffer> outs = [g_device newBufferWithLength:UI_READS * 2 * 16 options:MTLResourceStorageModeShared];
			id<MTLCommandBuffer> b;
			id<MTLComputeCommandEncoder> c;

			if (a != 0) {
				[fonts[a] getBytes:back.mutableBytes bytesPerRow:w fromRegion:MTLRegionMake2D(0, 0, w, h)
				    mipmapLevel:0];
				for (unsigned y = 0; y < h; y++) {
					for (unsigned x = 0; x < w; x++) {
						unsigned char want = ui_atlas_byte(x, y, ox, oy);

						if (bytes[y * w + x] != want && wrong++ == 0) {
							first = [NSString stringWithFormat:@"(%u,%u) %u, not %u", x, y, bytes[y * w + x], want];
						}
					}
				}
				if (wrong != 0) {
					[bad addObject:[NSString stringWithFormat:@"the %ux%u atlas read back: %u of %u bytes wrong, the "
					    "first %@", w, h, wrong, w * h, first]];
				}
			}
			if (coords == nil || outs == nil) {
				[bad addObject:@"a buffer was not made"];
				continue;
			}
			memset(outs.contents, 0x5a, outs.length);
			b = [queue commandBuffer];
			c = [b computeCommandEncoder];
			[c setComputePipelineState:reader];
			[c setBuffer:outs offset:0 atIndex:0];
			[c setBuffer:coords offset:0 atIndex:1];
			[c setTexture:fonts[a] atIndex:0];
			[c setSamplerState:nearest atIndex:0];
			[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(UI_READS, 1, 1)];
			[c endEncoding];
			if (!finish(b, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"the %ux%u atlas's texels in a kernel: %@", w, h, problem]];
				continue;
			}
			first = nil;
			for (unsigned i = 0; i < UI_READS * 2; i++) {
				const float *o = (const float *)outs.contents + i * 4;
				float alpha = ui_atlas_byte(at[i / 2][0], at[i / 2][1], ox, oy) / 255.0f;

				if (!(fabsf(o[0]) <= 1e-6f && fabsf(o[1]) <= 1e-6f && fabsf(o[2]) <= 1e-6f &&
				    fabsf(o[3] - alpha) <= 1e-4f) && readWrong++ == 0) {
					first = [NSString stringWithFormat:@"(%u,%u) by %s: %g %g %g %g, not 0 0 0 %g", at[i / 2][0],
					    at[i / 2][1], i % 2 == 0 ? "read()" : "sample()", o[0], o[1], o[2], o[3], alpha];
				}
			}
			if (readWrong != 0) {
				[bad addObject:[NSString stringWithFormat:@"the %ux%u atlas's texels in a kernel: %u of %u reads "
				    "wrong, the first %@ (an A8 texel's red, green and blue are 0: with UI/Default's (1, 1, 1, 0) "
				    "added, text is the vertex colour times 1 + them)", w, h, readWrong, UI_READS * 2, first]];
			}
		}
	}
	chain = ui_chain(lib, queue, linear, fonts, bad);
	if (bad.count != 0) {
		[t fail:@"%@ (%u of 6 text pictures right; the frosted panels' chain %s)", [bad componentsJoinedByString:@"; "],
		    passes, chain ? "right" : "wrong"];
		return;
	}
	[t pass:@"text through UI/Default ((A8 + (1, 1, 1, 0)) x vertex colour, SourceAlpha / OneMinusSourceAlpha) right "
	    "from 64x64, 512x1024 and 1024x1024 atlases into BGRA8Unorm_sRGB and RG11B10Float; the big atlases' bytes and "
	    "%u texels of each by read() and sample() (0, 0, 0, a); the frosted panels' chain (4x RG11B10Float scene, "
	    "resolved, 443x959 copy, a panel sampling it at alpha 0.85, a 1825x200 sRGB banner, text) right into 2048x1536 "
	    "RGBA8Unorm and 1080x2400 BGRA8Unorm_sRGB", UI_READS];
}

/*
 * metal.apple.* (1.8 (47)): cases of metal2vulkan's Metal conformance suite (github.com/steelbrain/metal2vulkan, and
 * UniXNU's fork of it: crates/metal2vulkan-conformance), each with the answer Apple's GPU gave it as the expected one:
 * its recordings/<case>.json, recorded on an Apple M3 Max under macOS 27.0.1 (build 26A434). Each recording was read
 * here (the pixels, stencil bytes and words it holds) and is the same as the answer each case below works out. The
 * functions are this file's, doing what the suite's fixtures do (tob_triangle, tob_solid, cfb_depth_vertex,
 * cfb_depth_white, fpv_swz_read).
 */
static NSString *const kAppleSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.apple.*: what metal2vulkan's conformance fixtures do ---- */\n"
"vertex float4 m2v_points(uint v [[vertex_id]], constant float2 *p [[buffer(0)]])\n"
"{\n"
"    return float4(p[v], 0.0, 1.0);\n"
"}\n"
"fragment float4 m2v_solid(constant float4 &c [[buffer(0)]])\n"
"{\n"
"    return c;\n"
"}\n"
"vertex float4 m2v_positions(uint v [[vertex_id]], const device float4 *p [[buffer(0)]])\n"
"{\n"
"    return p[v];\n"
"}\n"
"fragment float4 m2v_white()\n"
"{\n"
"    return float4(1.0);\n"
"}\n"
"kernel void m2v_read(texture2d<float, access::read> t [[texture(0)]], device float4 *o [[buffer(0)]],\n"
"    const device uint2 *p [[buffer(1)]], uint i [[thread_position_in_grid]])\n"
"{\n"
"    o[i] = t.read(p[i]);\n"
"}\n";

/* the library of the metal.apple.* cases, compiled once (nil with FAIL said) */
static id<MTLLibrary>
apple_library(MetalTest *t)
{
	static id<MTLLibrary> cache;

	return gate_library(t, kAppleSource, &cache);
}

/*
 * metal.apple.stencil.refs: render-state-stencil-references. A 16x16 RGBA32Float target cleared to -7.5 and a Stencil8
 * cleared to 7; one state, Equal on both faces (Keep, whole masks); the encoder's winding and cull mode left as Metal
 * makes them (clockwise, none). Ten draws of a triangle over the whole target, each cut to a 4x4 cell by the scissor,
 * the triangle (-1,-1) (3,-1) (-1,3) or the same reversed, in colour (0.25, 0.5, 0.75, 1):
 *   row 0: -setStencilReferenceValue: 7, the triangle, the reversed one; then 3, both;
 *   row 1: -setStencilFrontReferenceValue:7 backReferenceValue:3, both; then 3 and 7, both;
 *   row 2: -setStencilReferenceValue: 7 again, after the two apart, both.
 * Apple's cells: drawn drawn - - / - drawn drawn - / drawn drawn - - / - - - -. So by row 1 the triangle -- counter-
 * clockwise with y up -- is a BACK face under Metal's default winding, the reversed one a front face.
 */
static void
test_metal_apple_stencil_refs(MetalTest *t)
{
	enum { S = 16 };
	static const float points[16] = { -1, -1, 3, -1, -1, 3, 0, 0, -1, -1, -1, 3, 3, -1, 0, 0 };
	static const float colour[4] = { 0.25f, 0.5f, 0.75f, 1.0f };
	/* each draw's cell, how its references are set (0: left as they are, 1: together, 2: apart), the front and back
	   references, and whether it draws the reversed triangle */
	static const struct {
		unsigned char c, r, how, front, back, reversed;
	} draws[10] = {
		{ 0, 0, 1, 7, 7, 0 }, { 1, 0, 0, 0, 0, 1 }, { 2, 0, 1, 3, 3, 0 }, { 3, 0, 0, 0, 0, 1 },
		{ 0, 1, 2, 7, 3, 0 }, { 1, 1, 0, 0, 0, 1 }, { 2, 1, 2, 3, 7, 0 }, { 3, 1, 0, 0, 0, 1 },
		{ 0, 2, 1, 7, 7, 0 }, { 1, 2, 0, 0, 0, 1 },
	};
	static const char apple[] = "DD.. .DD. DD.. ....";     /* render-state-stencil-references.json, row by row */
	static float px[S * S * 4];
	char got[sizeof(apple)];
	id<MTLLibrary> lib = apple_library(t);
	MTLTextureDescriptor *cd, *sd;
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
	NSError *error = nil;
	NSString *problem = nil;
	id<MTLRenderPipelineState> pipe;
	id<MTLDepthStencilState> equal;
	id<MTLTexture> target, stencil;
	id<MTLBuffer> pts;
	id<MTLCommandBuffer> b;
	id<MTLRenderCommandEncoder> e;

	if (lib == nil) {
		return;
	}
	cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:S height:S
	    mipmapped:NO];
	cd.usage = MTLTextureUsageRenderTarget;
	sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8 width:S height:S mipmapped:NO];
	sd.usage = MTLTextureUsageRenderTarget;
	sd.storageMode = MTLStorageModePrivate;
	p.vertexFunction = [lib newFunctionWithName:@"m2v_points"];
	p.fragmentFunction = [lib newFunctionWithName:@"m2v_solid"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
	p.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
	pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	dd.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
	dd.backFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
	equal = [g_device newDepthStencilStateWithDescriptor:dd];
	target = [g_device newTextureWithDescriptor:cd];
	stencil = [g_device newTextureWithDescriptor:sd];
	pts = [g_device newBufferWithBytes:points length:sizeof(points) options:MTLResourceStorageModeShared];
	if (pipe == nil || equal == nil || target == nil || stencil == nil || pts == nil) {
		[t fail:@"a pipeline, state, texture or buffer was not made: %@",
		    error.localizedDescription ?: @"nil, no error"];
		return;
	}
	d.colorAttachments[0].texture = target;
	d.colorAttachments[0].loadAction = MTLLoadActionClear;
	d.colorAttachments[0].clearColor = MTLClearColorMake(-7.5, -7.5, -7.5, -7.5);
	d.colorAttachments[0].storeAction = MTLStoreActionStore;
	d.stencilAttachment.texture = stencil;
	d.stencilAttachment.loadAction = MTLLoadActionClear;
	d.stencilAttachment.clearStencil = 7;
	d.stencilAttachment.storeAction = MTLStoreActionDontCare;
	b = [[g_device newCommandQueue] commandBuffer];
	e = [b renderCommandEncoderWithDescriptor:d];
	[e setRenderPipelineState:pipe];
	[e setDepthStencilState:equal];
	[e setFragmentBytes:colour length:sizeof(colour) atIndex:0];
	for (unsigned i = 0; i < 10; i++) {
		MTLScissorRect cell = { (NSUInteger)draws[i].c * 4, (NSUInteger)draws[i].r * 4, 4, 4 };

		if (draws[i].how == 1) {
			[e setStencilReferenceValue:draws[i].front];
		} else if (draws[i].how == 2) {
			[e setStencilFrontReferenceValue:draws[i].front backReferenceValue:draws[i].back];
		}
		[e setVertexBuffer:pts offset:draws[i].reversed ? 32 : 0 atIndex:0];
		[e setScissorRect:cell];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	}
	[e endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:px bytesPerRow:S * 16 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0];
	memcpy(got, apple, sizeof(apple));
	for (unsigned r = 0; r < 4; r++) {
		for (unsigned c = 0; c < 4; c++) {
			BOOL drawn = YES, clear = YES;

			for (unsigned y = 0; y < 4; y++) {
				for (unsigned x = 0; x < 4; x++) {
					const float *q = px + ((r * 4 + y) * S + c * 4 + x) * 4;

					drawn &= memcmp(q, colour, sizeof(colour)) == 0;
					clear &= q[0] == -7.5f && q[1] == -7.5f && q[2] == -7.5f && q[3] == -7.5f;
				}
			}
			got[r * 5 + c] = drawn ? 'D' : clear ? '.' : '?';
		}
	}
	if (strcmp(got, apple) != 0) {
		const char *row1 = got + 5;

		[t fail:@"the cells (D drawn, . not, ? neither the colour nor the clear throughout), row by row: %s where "
		    "Apple's GPU gives %s%s", got, apple, strncmp(row1, "D..D", 4) == 0 ? ": front and back the other way "
		    "round (the triangle counter-clockwise with y up taken as a front face)" : strncmp(row1, "DD..", 4) == 0 ?
		    ": back faces tested against the FRONT reference" : ""];
		return;
	}
	[t pass:@"the stencil references as Apple's GPU takes them (together, apart, together after apart; the triangle "
	    "counter-clockwise with y up a back face under the default winding): %s", got];
}

/*
 * metal.apple.stencil.masks: depthstencil-mask-crossings. A 32x32 Stencil8 cleared to 0 and nothing else (a vertex
 * function alone); twelve rows, each a 4x4 cell first primed to its start value (Always, Replace) and then drawn once
 * with read and write masks set apart at once, the comparison and reference picking the pass or the failure
 * operation: masks crossed with each other, with the slot they choose, and with the carries of the increments and
 * decrements (a mask applied to the operation's result, not its operand). Then the stencil copied out. Each cell
 * against Apple's byte, the rest 0. Again beside a BGRA8 colour target (write mask none) to tell a pass of stencil
 * alone apart.
 */
static const struct {
	unsigned char start, read, write, ref, apple;
	MTLCompareFunction compare;
	MTLStencilOperation pass, fail;
	const char *what;
} kMaskCrossings[12] = {
	{ 0x5a, 0x0f, 0xf0, 0x1a, 0x1a, MTLCompareFunctionEqual, MTLStencilOperationReplace, MTLStencilOperationZero,
	    "equal, replace / zero" },
	{ 0x5a, 0xf0, 0x0f, 0x51, 0x51, MTLCompareFunctionEqual, MTLStencilOperationReplace, MTLStencilOperationZero,
	    "equal, replace / zero" },
	{ 0x10, 0xff, 0x0f, 0x5a, 0x1f, MTLCompareFunctionAlways, MTLStencilOperationDecrementClamp,
	    MTLStencilOperationKeep, "always, decrement-clamp" },
	{ 0x0f, 0xff, 0xf0, 0x5a, 0x1f, MTLCompareFunctionAlways, MTLStencilOperationIncrementClamp,
	    MTLStencilOperationKeep, "always, increment-clamp" },
	{ 0xff, 0xff, 0xf0, 0x5a, 0x0f, MTLCompareFunctionAlways, MTLStencilOperationIncrementWrap,
	    MTLStencilOperationKeep, "always, increment-wrap" },
	{ 0x0f, 0xff, 0xf0, 0x5a, 0x1f, MTLCompareFunctionAlways, MTLStencilOperationIncrementWrap,
	    MTLStencilOperationKeep, "always, increment-wrap" },
	{ 0x02, 0xff, 0x55, 0x5a, 0x03, MTLCompareFunctionAlways, MTLStencilOperationDecrementWrap,
	    MTLStencilOperationKeep, "always, decrement-wrap" },
	{ 0x5a, 0xff, 0x0f, 0x5a, 0x55, MTLCompareFunctionAlways, MTLStencilOperationInvert, MTLStencilOperationKeep,
	    "always, invert" },
	{ 0x5a, 0x00, 0xff, 0x1a, 0x1a, MTLCompareFunctionEqual, MTLStencilOperationReplace, MTLStencilOperationZero,
	    "equal, replace / zero" },
	{ 0x5a, 0xff, 0x00, 0x1a, 0x5a, MTLCompareFunctionEqual, MTLStencilOperationReplace, MTLStencilOperationInvert,
	    "equal, replace / invert" },
	{ 0x5a, 0xf0, 0xff, 0x5b, 0x5b, MTLCompareFunctionEqual, MTLStencilOperationReplace, MTLStencilOperationInvert,
	    "equal, replace / invert" },
	{ 0x5a, 0x0f, 0xff, 0x5b, 0xa5, MTLCompareFunctionEqual, MTLStencilOperationReplace, MTLStencilOperationInvert,
	    "equal, replace / invert" },
};

static void
test_metal_apple_stencil_masks(MetalTest *t)
{
	enum { S = 32, ROWS = sizeof(kMaskCrossings) / sizeof(kMaskCrossings[0]) };
	static const float positions[12] = { -1, -1, 0.5f, 1, 3, -1, 0.5f, 1, -1, 3, 0.5f, 1 };
	id<MTLLibrary> lib = apple_library(t);
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	MTLStencilDescriptor *face = [MTLStencilDescriptor new];
	id<MTLDepthStencilState> states[1 + ROWS];
	id<MTLBuffer> pos;
	NSError *error = nil;

	if (lib == nil) {
		return;
	}
	face.stencilCompareFunction = MTLCompareFunctionAlways;
	face.depthStencilPassOperation = MTLStencilOperationReplace;
	face.readMask = 0xff;
	face.writeMask = 0xff;
	dd.frontFaceStencil = face;
	dd.backFaceStencil = face;
	states[0] = [g_device newDepthStencilStateWithDescriptor:dd];
	for (unsigned i = 0; i < ROWS; i++) {
		face.stencilCompareFunction = kMaskCrossings[i].compare;
		face.stencilFailureOperation = kMaskCrossings[i].fail;
		face.depthFailureOperation = MTLStencilOperationKeep;
		face.depthStencilPassOperation = kMaskCrossings[i].pass;
		face.readMask = kMaskCrossings[i].read;
		face.writeMask = kMaskCrossings[i].write;
		dd.frontFaceStencil = face;
		dd.backFaceStencil = face;
		states[1 + i] = [g_device newDepthStencilStateWithDescriptor:dd];
	}
	pos = [g_device newBufferWithBytes:positions length:sizeof(positions) options:MTLResourceStorageModeShared];
	for (unsigned way = 0; way < 2; way++) {
		@autoreleasepool {
			const char *name = way == 0 ? "the stencil alone (Apple's form)" : "beside a colour target";
			MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8
			    width:S height:S mipmapped:NO];
			MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
			    width:S height:S mipmapped:NO];
			MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
			MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
			NSMutableArray<NSString *> *rows = [NSMutableArray array];
			NSString *problem = nil;
			id<MTLRenderPipelineState> pipe;
			id<MTLTexture> stencil, colour = nil;
			id<MTLBuffer> back;
			id<MTLCommandBuffer> b;
			id<MTLRenderCommandEncoder> e;
			id<MTLBlitCommandEncoder> blit;
			const unsigned char *s;
			unsigned outside = 0;

			sd.usage = MTLTextureUsageRenderTarget;
			sd.storageMode = MTLStorageModePrivate;
			cd.usage = MTLTextureUsageRenderTarget;
			p.vertexFunction = [lib newFunctionWithName:@"m2v_positions"];
			p.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
			if (way == 1) {
				p.fragmentFunction = [lib newFunctionWithName:@"m2v_white"];
				p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
				p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
				colour = [g_device newTextureWithDescriptor:cd];
			}
			pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
			stencil = [g_device newTextureWithDescriptor:sd];
			back = [g_device newBufferWithLength:S * S options:MTLResourceStorageModeShared];
			if (pipe == nil || stencil == nil || back == nil || pos == nil || (way == 1 && colour == nil)) {
				[bad addObject:[NSString stringWithFormat:@"%s: a pipeline, texture or buffer was not made: %@", name,
				    error.localizedDescription ?: @"nil, no error"]];
				continue;
			}
			memset(back.contents, 0xee, S * S);
			if (colour != nil) {
				d.colorAttachments[0].texture = colour;
				d.colorAttachments[0].loadAction = MTLLoadActionClear;
				d.colorAttachments[0].storeAction = MTLStoreActionDontCare;
			}
			d.stencilAttachment.texture = stencil;
			d.stencilAttachment.loadAction = MTLLoadActionClear;
			d.stencilAttachment.clearStencil = 0;
			d.stencilAttachment.storeAction = MTLStoreActionStore;
			b = [[g_device newCommandQueue] commandBuffer];
			e = [b renderCommandEncoderWithDescriptor:d];
			[e setRenderPipelineState:pipe];
			[e setVertexBuffer:pos offset:0 atIndex:0];
			for (unsigned i = 0; i < ROWS; i++) {
				MTLScissorRect cell = { (NSUInteger)(i % 8) * 4, (NSUInteger)(i / 8) * 4, 4, 4 };

				[e setScissorRect:cell];
				[e setDepthStencilState:states[0]];
				[e setStencilReferenceValue:kMaskCrossings[i].start];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				[e setDepthStencilState:states[1 + i]];
				[e setStencilReferenceValue:kMaskCrossings[i].ref];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			}
			[e endEncoding];
			blit = [b blitCommandEncoder];
			[blit copyFromTexture:stencil sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
			    sourceSize:MTLSizeMake(S, S, 1) toBuffer:back destinationOffset:0 destinationBytesPerRow:S
			    destinationBytesPerImage:S * S];
			[blit endEncoding];
			if (!finish(b, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"%s: %@", name, problem]];
				continue;
			}
			s = back.contents;
			for (unsigned y = 0; y < S; y++) {
				for (unsigned x = 0; x < S; x++) {
					unsigned i = (y / 4) * 8 + x / 4;

					if (i < ROWS) {
						continue;
					}
					outside += s[y * S + x] != 0;
				}
			}
			for (unsigned i = 0; i < ROWS; i++) {
				const unsigned char *cell = s + (i / 8) * 4 * S + (i % 8) * 4;
				unsigned off = 0;

				for (unsigned y = 0; y < 4; y++) {
					for (unsigned x = 0; x < 4; x++) {
						off += cell[y * S + x] != kMaskCrossings[i].apple;
					}
				}
				if (off != 0) {
					[rows addObject:[NSString stringWithFormat:@"row %u (from 0x%02x, read 0x%02x, write 0x%02x, %s, "
					    "reference 0x%02x): 0x%02x where Apple's GPU leaves 0x%02x", i + 1, kMaskCrossings[i].start,
					    kMaskCrossings[i].read, kMaskCrossings[i].write, kMaskCrossings[i].what,
					    kMaskCrossings[i].ref, cell[0], kMaskCrossings[i].apple]];
				}
			}
			if (outside != 0) {
				[rows addObject:[NSString stringWithFormat:@"%u bytes outside the rows' cells not 0", outside]];
			}
			if (rows.count != 0) {
				[bad addObject:[NSString stringWithFormat:@"%s: %@", name, [rows componentsJoinedByString:@"; "]]];
			}
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@" -- "]];
		return;
	}
	[t pass:@"Apple's stencil bytes in all %u rows of read and write masks crossed (with each other, with the slot "
	    "they choose, with the increments' and decrements' carries), the stencil alone and beside a colour target",
	    (unsigned)ROWS];
}

/*
 * metal.apple.ds.copy: depth-stencil-copies-d32s8. Two 8x4 Depth32Float_Stencil8 textures (private; shader read,
 * render target, pixel-format view): each plane of each written from a buffer (MTLBlitOptionDepthFromDepthStencil, then
 * ...StencilFromDepthStencil), every texel its own value -- depth (i + 1) / 64 in the source and 0.5 + i / 128 in the
 * destination, stencil (37 i + 11) mod 256 and 0xc0 ^ i; one -copyFromTexture:...toTexture: of the source's 5x2 at
 * (1, 1) to the destination's (2, 2), which takes no options and so moves both planes; then both planes of both copied
 * out (into bytes of 0xee) in the same blit pass. Apple's GPU: the destination's region holds the source's depth and
 * stencil, every other texel of both what was written.
 */
static void
test_metal_apple_ds_copy(MetalTest *t)
{
	enum { W = 8, H = 4, N = W * H };
	MTLTextureDescriptor *td = [MTLTextureDescriptor
	    texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:W height:H mipmapped:NO];
	float depths[2][N];            /* [0] the source, [1] the destination: as written, then as Apple's GPU left them */
	unsigned char stencils[2][N];
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *problem = nil;
	id<MTLTexture> tex[2];
	id<MTLBuffer> in[2][2], outs[2][2];
	id<MTLCommandBuffer> b;
	id<MTLBlitCommandEncoder> blit;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
	td.storageMode = MTLStorageModePrivate;
	for (unsigned i = 0; i < N; i++) {
		depths[0][i] = (float)(i + 1) / 64.0f;
		depths[1][i] = 0.5f + (float)i / 128.0f;
		stencils[0][i] = (unsigned char)(i * 37 + 11);
		stencils[1][i] = (unsigned char)(0xc0 ^ i);
	}
	for (unsigned k = 0; k < 2; k++) {
		tex[k] = [g_device newTextureWithDescriptor:td];
		in[k][0] = [g_device newBufferWithBytes:depths[k] length:sizeof(depths[k])
		    options:MTLResourceStorageModeShared];
		in[k][1] = [g_device newBufferWithBytes:stencils[k] length:sizeof(stencils[k])
		    options:MTLResourceStorageModeShared];
		outs[k][0] = [g_device newBufferWithLength:sizeof(depths[k]) options:MTLResourceStorageModeShared];
		outs[k][1] = [g_device newBufferWithLength:sizeof(stencils[k]) options:MTLResourceStorageModeShared];
		if (tex[k] == nil || in[k][0] == nil || in[k][1] == nil || outs[k][0] == nil || outs[k][1] == nil) {
			[t fail:@"no Depth32Float_Stencil8 texture, or a buffer was not made"];
			return;
		}
		memset(outs[k][0].contents, 0xee, outs[k][0].length);
		memset(outs[k][1].contents, 0xee, outs[k][1].length);
	}
	b = [[g_device newCommandQueue] commandBuffer];
	blit = [b blitCommandEncoder];
	for (int k = 1; k >= 0; k--) {         /* (the destination first, as the case does) */
		[blit copyFromBuffer:in[k][0] sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:0
		    sourceSize:MTLSizeMake(W, H, 1) toTexture:tex[k] destinationSlice:0 destinationLevel:0
		    destinationOrigin:MTLOriginMake(0, 0, 0) options:MTLBlitOptionDepthFromDepthStencil];
		[blit copyFromBuffer:in[k][1] sourceOffset:0 sourceBytesPerRow:W sourceBytesPerImage:0
		    sourceSize:MTLSizeMake(W, H, 1) toTexture:tex[k] destinationSlice:0 destinationLevel:0
		    destinationOrigin:MTLOriginMake(0, 0, 0) options:MTLBlitOptionStencilFromDepthStencil];
	}
	[blit copyFromTexture:tex[0] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(1, 1, 0)
	    sourceSize:MTLSizeMake(5, 2, 1) toTexture:tex[1] destinationSlice:0 destinationLevel:0
	    destinationOrigin:MTLOriginMake(2, 2, 0)];
	for (int k = 1; k >= 0; k--) {
		[blit copyFromTexture:tex[k] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		    sourceSize:MTLSizeMake(W, H, 1) toBuffer:outs[k][0] destinationOffset:0 destinationBytesPerRow:W * 4
		    destinationBytesPerImage:0 options:MTLBlitOptionDepthFromDepthStencil];
		[blit copyFromTexture:tex[k] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		    sourceSize:MTLSizeMake(W, H, 1) toBuffer:outs[k][1] destinationOffset:0 destinationBytesPerRow:W
		    destinationBytesPerImage:0 options:MTLBlitOptionStencilFromDepthStencil];
	}
	[blit endEncoding];
	if (!finish(b, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	/* Apple's answer: the destination's 5x2 at (2, 2) is the source's at (1, 1), both planes */
	for (unsigned y = 0; y < 2; y++) {
		for (unsigned x = 0; x < 5; x++) {
			depths[1][(2 + y) * W + 2 + x] = depths[0][(1 + y) * W + 1 + x];
			stencils[1][(2 + y) * W + 2 + x] = stencils[0][(1 + y) * W + 1 + x];
		}
	}
	for (unsigned k = 0; k < 2; k++) {
		for (unsigned plane = 0; plane < 2; plane++) {
			const unsigned char *got = outs[k][plane].contents;
			const unsigned char *want = plane == 0 ? (const unsigned char *)depths[k] : stencils[k];
			unsigned per = plane == 0 ? 4 : 1, wrong = 0, inRegion = 0, first = N;

			for (unsigned i = 0; i < N; i++) {
				if (memcmp(got + i * per, want + i * per, per) != 0) {
					wrong++;
					inRegion += k == 1 && i / W >= 2 && i % W >= 2 && i % W < 7;
					first = first == N ? i : first;
				}
			}
			if (wrong != 0) {
				float g = 0, w = 0;

				if (plane == 0) {
					memcpy(&g, got + first * 4, 4);
					memcpy(&w, want + first * 4, 4);
				}
				[bad addObject:[NSString stringWithFormat:@"the %s's %s: %u of %u texels wrong (%u in the copied "
				    "region), the first (%u,%u) %@", k == 0 ? "source" : "destination", plane == 0 ? "depth" :
				    "stencil", wrong, N, inRegion, first % W, first / W, plane == 0 ? [NSString stringWithFormat:
				    @"%g, not %g", g, w] : [NSString stringWithFormat:@"0x%02x, not 0x%02x", got[first], want[first]]]];
			}
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"as Apple's GPU: each plane of two Depth32Float_Stencil8 textures written through the blit options, a "
	    "texture-to-texture copy of 5x2 moving both planes, and both planes of both read back"];
}

/*
 * metal.apple.packed.read: extended-swizzles-b5g6r5unorm, -a1bgr5unorm, -bgr5a1unorm and -abgr4unorm, their reads
 * ("rf"). An 8x4 texture of each of the four packed 16-bit formats, its 64 bytes the case's (a 64-bit linear
 * congruential sequence seeded by the format's number, each byte its top 8 bits), made with each of five swizzles --
 * none, (alpha, red, one, zero), (zero, alpha, green, one), (blue, green, red, alpha), (green x4) -- and every texel
 * read by read() in a kernel. Apple's words: each channel's code c of b bits is c / (2^b - 1), correctly rounded (a
 * missing alpha 1), then swizzled; worked out here bit for bit. (metal.packed16 has these formats' layouts from a
 * clear; this has every code, through swizzles. The suite's four reads past the texture are left out: MSL before 4.1
 * does not define them.)
 */
static void
test_metal_apple_packed_read(MetalTest *t)
{
	enum { W = 8, H = 4, N = W * H };
	static const struct {
		MTLPixelFormat format;
		const char *name;
		unsigned char ch[4][2];        /* red, green, blue, alpha: (shift, bits) in the 16-bit word; 0 bits: none */
	} formats[4] = {
		{ MTLPixelFormatB5G6R5Unorm, "B5G6R5Unorm", { { 11, 5 }, { 5, 6 }, { 0, 5 }, { 0, 0 } } },
		{ MTLPixelFormatA1BGR5Unorm, "A1BGR5Unorm", { { 11, 5 }, { 6, 5 }, { 1, 5 }, { 0, 1 } } },
		{ MTLPixelFormatBGR5A1Unorm, "BGR5A1Unorm", { { 10, 5 }, { 5, 5 }, { 0, 5 }, { 15, 1 } } },
		{ MTLPixelFormatABGR4Unorm, "ABGR4Unorm", { { 12, 4 }, { 8, 4 }, { 4, 4 }, { 0, 4 } } },
	};
	static const MTLTextureSwizzle swizzles[5][4] = {
		{ MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha },
		{ MTLTextureSwizzleAlpha, MTLTextureSwizzleRed, MTLTextureSwizzleOne, MTLTextureSwizzleZero },
		{ MTLTextureSwizzleZero, MTLTextureSwizzleAlpha, MTLTextureSwizzleGreen, MTLTextureSwizzleOne },
		{ MTLTextureSwizzleBlue, MTLTextureSwizzleGreen, MTLTextureSwizzleRed, MTLTextureSwizzleAlpha },
		{ MTLTextureSwizzleGreen, MTLTextureSwizzleGreen, MTLTextureSwizzleGreen, MTLTextureSwizzleGreen },
	};
	static const char *const swizzleNames[5] = { "rgba", "ar10", "0ag1", "bgra", "gggg" };
	id<MTLLibrary> lib = apple_library(t);
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSError *error = nil;
	id<MTLComputePipelineState> reader;
	id<MTLBuffer> coords, outs;
	id<MTLCommandQueue> queue;
	uint32_t at[N][2];
	unsigned near = 0, reads = 0;

	if (lib == nil) {
		return;
	}
	if ((reader = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"m2v_read"]
	    error:&error]) == nil) {
		[t fail:@"the kernel was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	for (unsigned i = 0; i < N; i++) {
		at[i][0] = i % W;
		at[i][1] = i / W;
	}
	coords = [g_device newBufferWithBytes:at length:sizeof(at) options:MTLResourceStorageModeShared];
	outs = [g_device newBufferWithLength:N * 16 options:MTLResourceStorageModeShared];
	queue = [g_device newCommandQueue];
	for (unsigned f = 0; f < 4; f++) {
		unsigned char bytes[N * 2];
		uint64_t state = 0x9E3779B97F4A7C15ull ^ (uint64_t)formats[f].format;

		for (unsigned i = 0; i < N * 2; i++) {
			state = state * 6364136223846793005ull + 1442695040888963407ull;
			bytes[i] = (unsigned char)(state >> 56);
		}
		for (unsigned s = 0; s < 5; s++) {
			@autoreleasepool {
				MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[f].format
				    width:W height:H mipmapped:NO];
				NSString *problem = nil, *first = nil;
				unsigned wrong = 0;
				id<MTLTexture> tex;
				id<MTLCommandBuffer> b;
				id<MTLComputeCommandEncoder> c;

				td.usage = MTLTextureUsageShaderRead;
				td.swizzle = MTLTextureSwizzleChannelsMake(swizzles[s][0], swizzles[s][1], swizzles[s][2],
				    swizzles[s][3]);
				if ((tex = [g_device newTextureWithDescriptor:td]) == nil || coords == nil || outs == nil) {
					[bad addObject:[NSString stringWithFormat:@"%s %s: the texture was not made", formats[f].name,
					    swizzleNames[s]]];
					continue;
				}
				[tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:bytes bytesPerRow:W * 2];
				memset(outs.contents, 0x5a, outs.length);
				b = [queue commandBuffer];
				c = [b computeCommandEncoder];
				[c setComputePipelineState:reader];
				[c setTexture:tex atIndex:0];
				[c setBuffer:outs offset:0 atIndex:0];
				[c setBuffer:coords offset:0 atIndex:1];
				[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
				[c endEncoding];
				if (!finish(b, &problem)) {
					[bad addObject:[NSString stringWithFormat:@"%s %s: %@", formats[f].name, swizzleNames[s], problem]];
					continue;
				}
				for (unsigned i = 0; i < N; i++) {
					unsigned word = bytes[2 * i] | bytes[2 * i + 1] << 8;
					const float *got = (const float *)outs.contents + i * 4;
					float channel[4], want[4];
					BOOL exact = YES, close = YES;

					for (unsigned k = 0; k < 4; k++) {
						unsigned shift = formats[f].ch[k][0], bits = formats[f].ch[k][1];

						channel[k] = bits == 0 ? 1.0f : (float)((word >> shift) & ((1u << bits) - 1)) /
						    (float)((1u << bits) - 1);
					}
					for (unsigned k = 0; k < 4; k++) {
						MTLTextureSwizzle from = swizzles[s][k];

						want[k] = from == MTLTextureSwizzleZero ? 0.0f : from == MTLTextureSwizzleOne ? 1.0f :
						    channel[from - MTLTextureSwizzleRed];
						exact &= memcmp(&got[k], &want[k], 4) == 0;
						close &= fabsf(got[k] - want[k]) <= 1e-5f;
					}
					reads++;
					near += close && !exact;
					if (!close && wrong++ == 0) {
						first = [NSString stringWithFormat:@"(%u,%u) of 0x%04x: %g %g %g %g, not %g %g %g %g", i % W,
						    i / W, word, got[0], got[1], got[2], got[3], want[0], want[1], want[2], want[3]];
					}
				}
				if (wrong != 0) {
					[bad addObject:[NSString stringWithFormat:@"%s %s: %u of %u texels wrong, the first %@",
					    formats[f].name, swizzleNames[s], wrong, N, first]];
				}
			}
		}
	}
	if (near != 0) {
		[t note:@"%u of %u reads within 1e-5 of Apple's words but not the same bits", near, reads];
	}
	if (bad.count != 0) {
		[t fail:@"%@", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"Apple's words for every texel of B5G6R5Unorm, A1BGR5Unorm, BGR5A1Unorm and ABGR4Unorm through five "
	    "swizzles (%u reads%@)", reads, near != 0 ? [NSString stringWithFormat:@"; %u within 1e-5, not bit for bit",
	    near] : @", bit for bit"];
}

/*
 * metal.msaa.memory (1.8 (47)): Yamanote Rush's scene passes in the shapes and sizes the game draws them (12-22
 * census): a 673x1458 RG11B10Float target at 4x with a 4x Depth32Float_Stencil8 --
 *   pass 1: both cleared; the colour stored MultisampleResolve into a one-sample RG11B10Float (which the K40 port's
 *           driver resolves in its tiles), the depth and stencil stored;
 *   pass 2: the 4x colour, depth and stencil loaded, draws on top, the colour resolved again (on the port: the samples
 *           through memory, then a blit's resolve), the depth and stencil stored;
 *   the sRGB pass: a 4x BGRA8Unorm_sRGB cleared and resolved, its draw tested against the loaded depth and stencil;
 *   pass 3: as pass 2, the depth and stencil not stored.
 * The game on the port: thin horizontal strips in the passes that load (2 and 3); with metal_tile_resolve=0 the whole
 * picture noise but its edges; all of it right with metal_fd_debug=noubwc, and the strips gone with UBWC taken off
 * multisample textures -- UBWC on a 4x texture that goes through memory. The picture: a ramp to 3.0 in red and 1.5 in
 * green (a scene's HDR) over the top 1100 rows, a cleared HDR blue below; a triangle in front (its long edge diagonal:
 * the samples of a pixel there apart); a band of stencil 1 drawn without colour; in pass 2 a rectangle behind the
 * triangle; in pass 3 another behind both and outside the band; in the sRGB pass a ramp, but where the triangle is in
 * front of it or the band's stencil is. Each pass's resolve copied out by a blit, every pixel against the picture
 * worked out here (but those within 1.5 pixels of the diagonal edge), the rows wrong said as ranges: a strip is a few
 * rows. The ways, each one command buffer:
 *   - RG11B10Float with the game's store actions (MultisampleResolve, then loaded): Metal leaves the 4x samples
 *     undefined after a MultisampleResolve, so only what a pass draws counts there (pass 1's and the sRGB pass's every
 *     pixel, pass 2's and 3's rectangles); the rest, which the port's driver keeps, is said in a note when wrong;
 *   - RG11B10Float, the 4x colour kept (StoreAndMultisampleResolve) before each load: every pixel counts;
 *   - the same with the 4x colour BGRA8Unorm_sRGB (the colours a third, in 0-1).
 *
 * (1.8 (48), 2026-12-23) ON RECYCLED MEMORY. Build 47's ways PASSED on the port where the game shows its strips
 * (alioth 4767e58e), and their textures land on clean memory: those were the first 4x 673x1458 textures of their
 * kind in the process. The game's land on memory earlier textures had -- the port's kernel and freedreno's buffer
 * cache give memory back as it was (metal.fresh.contents FAILs there) -- and its first pass resolves in the tiles, so
 * the 4x samples a later pass loads were never written by the GPU: what is read is what the memory held, through
 * UBWC compression metadata that is not this texture's. Its picture was right with UBWC off. So three more ways, each
 * a NEW set of targets made right after this:
 *   - six 4x textures of the target's format at 576x1808 (MM_JUNK_W x MM_JUNK_H): the same 16 MiB of memory as a
 *     673x1458 4x target with or without UBWC (fd6_layout: 16,752,640 and 16,662,528 bytes against 16,654,336 and
 *     16,580,608; freedreno's buffer cache gives a texture a freed one's memory of the same size class and flags) but
 *     another row pitch and another UBWC metadata size, so that what one leaves is not the next one's layout. Each is
 *     drawn with a palette in flat or split 4x4 blocks (kMmJunk: what UBWC compresses, block by block) and stored;
 *     two 16 MiB buffers filled with 0x5a by a blit and one written with 0x5a by the processor (memory the kernel may
 *     give back); all of it let go, then the way before's targets (so that the cache's order hands the new targets the
 *     textures' memory first), then a command buffer waited for;
 *   - the busy picture (k->busy): the ramp, the rectangles and the sRGB pass's ramp drawn as mm_busy_rgb (noise, a
 *     gradient with faint noise, flat 4x4 blocks, dark noise, in 32x32 squares) so that UBWC compresses every block a
 *     different way, pass 2's rectangle the whole width over rows 150-1049 (more of what goes through memory checked);
 *   - RG11B10Float and BGRA8Unorm_sRGB with the game's store actions: the pixels only the loads carry are counted
 *     too (k->recycled), not against the picture (Metal leaves them undefined) but against what memory can hold:
 *     the picture, the recycled textures' palette, the 0x5a fill, zero or pass 1's clear. Anything else is noise --
 *     values nothing wrote, as the game's strips are -- and FAILs, its rows said as ranges. Without UBWC the samples
 *     come back as the palette (a 4x texture is 16 bytes a pixel in both layouts, all of it drawn); with it, read
 *     through metadata that was another layout's or cleared over compressed blocks, they do not;
 *   - RG11B10Float kept before each load: every pixel counts, as above.
 * The way's note says which of the four a loaded pixel matched, so a PASS still shows whether the targets got the
 * recycled memory (palette) or fresh (zero).
 */
static NSString *const kMsaaMemorySource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.msaa.memory: rectangles and a triangle given in pixels, one colour or a ramp ---- */\n"
"vertex float4 mm_v(uint v [[vertex_id]], constant float4 *p [[buffer(0)]])\n"
"{\n"
"    float2 at = p[1u + v].xy;\n"
"    return float4(at.x / p[0].x * 2.0 - 1.0, 1.0 - at.y / p[0].y * 2.0, p[0].z, 1.0);\n"
"}\n"
"fragment float4 mm_flat(constant float4 &c [[buffer(0)]])\n"
"{\n"
"    return c;\n"
"}\n"
"fragment float4 mm_ramp(float4 pos [[position]], constant float4 *k [[buffer(0)]])\n"
"{\n"
"    return float4(k[1].x * pos.x / k[0].x, k[1].y * pos.y / k[0].y, k[1].z, 1.0);\n"
"}\n"
"\n"
"/* (1.8 (48)) the recycled ways' pictures; mm_hash and mm_busy_rgb are the same in the app (mm_busy_rgb there) */\n"
"uint mm_hash(uint x, uint y, uint seed)\n"
"{\n"
"    uint h = x * 0x8da6b343u + y * 0xd8163841u + seed * 0xcb1ab31fu;\n"
"    h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;\n"
"    return h;\n"
"}\n"
"float3 mm_busy_rgb(uint x, uint y, uint seed)\n"
"{\n"
"    uint kind = ((x >> 5) + (y >> 5)) & 3u, h = mm_hash(x, y, seed);\n"
"    if (kind == 0u) {\n"
"        return float3(float(h & 1023u), float((h >> 10) & 1023u), float((h >> 20) & 1023u)) / 1023.0;\n"
"    }\n"
"    if (kind == 1u) {\n"
"        return float3(float(x) / 673.0, float(y) / 1458.0, 0.5) * 0.9 + float(h & 255u) / 255.0 * 0.1;\n"
"    }\n"
"    if (kind == 2u) {\n"
"        uint b = mm_hash(x >> 2, y >> 2, seed + 1u);\n"
"        return float3(float(b & 255u), float((b >> 8) & 255u), float((b >> 16) & 255u)) / 255.0;\n"
"    }\n"
"    return float3(float(h & 63u), float((h >> 6) & 63u), float((h >> 12) & 63u)) / 63.0 * 0.06 + 0.02;\n"
"}\n"
"/* k[0].rgb: the scale; k[1].x: the seed */\n"
"fragment float4 mm_busy(float4 pos [[position]], constant float4 *k [[buffer(0)]])\n"
"{\n"
"    return float4(mm_busy_rgb(uint(pos.x), uint(pos.y), uint(k[1].x)) * k[0].rgb, 1.0);\n"
"}\n"
"/* the memory to recycle: one triangle over the whole target, k[0-7] the palette, flat or split 4x4 blocks */\n"
"vertex float4 mm_full(uint v [[vertex_id]])\n"
"{\n"
"    return float4(v == 1u ? 3.0 : -1.0, v == 2u ? 3.0 : -1.0, 0.0, 1.0);\n"
"}\n"
"fragment float4 mm_junk(float4 pos [[position]], constant float4 *k [[buffer(0)]])\n"
"{\n"
"    uint x = uint(pos.x), y = uint(pos.y), h = mm_hash(x >> 2, y >> 2, 99u);\n"
"    return float4(k[((h >> 6) & 3u) == 3u && (x & 3u) >= 2u ? (h >> 3) & 7u : h & 7u].rgb, 1.0);\n"
"}\n";

enum { MM_EDGE, MM_DRAWN, MM_LOADED };  /* a pixel: by the diagonal edge (unchecked), drawn in the pass, only loaded */
enum { MM_RAMP_ROWS = 1100 };           /* the ramp's rows; the clear's below */

/* the picture's colours, linear (the RG11B10Float ways'; a third of each in the BGRA8Unorm_sRGB way's) */
static const double kMmClear[3] = { 0.2, 0.4, 1.25 };
static const double kMmTri[3] = { 2.0, 0.25, 0.5 };
static const double kMmRect2[3] = { 0.125, 1.75, 0.3125 };
static const double kMmRect3[3] = { 3.0, 3.0, 0.125 };
static const double kMmClearS[3] = { 0.02, 0.6, 0.1 };  /* the sRGB pass's clear */

/* (1.8 (48)) the recycled ways: the busy picture's scale (a third in BGRA8Unorm_sRGB, 1 in the sRGB pass), pass 2's
   rows there, and the palette the memory to recycle is drawn with (each value exact in RG11B10Float) */
static const double kMmBusy[3] = { 2.5, 2.0, 1.5 };
static const double kMmOne[3] = { 1, 1, 1 };
enum { MM_BUSY2_Y0 = 150, MM_BUSY2_Y1 = 1050 };
static const double kMmJunk[8][3] = {
	{ 0.125, 0.875, 0.25 }, { 1.5, 0.1875, 0.0625 }, { 0.5, 0.5, 1.75 }, { 2.25, 1.25, 0.625 },
	{ 0.0625, 0.0625, 0.0625 }, { 0.75, 2.0, 0.1875 }, { 1.125, 0.125, 1.375 }, { 0.3125, 0.625, 0.875 },
};
/* six 4x textures of 576x1808: 16 MiB as a 673x1458 4x target is, in another layout (the case's comment says why);
   two 16 MiB buffers and one of a resolve's size filled with MM_FILL */
enum { MM_JUNK = 6, MM_JUNK_W = 576, MM_JUNK_H = 1808, MM_FILL = 0x5a, MM_FILL_BYTES = 16u << 20 };
/* what a pixel only the loads carry matched on recycled memory, when not the picture: the recycled textures'
   palette, the MM_FILL bytes, zero, pass 1's clear; MM_NOISE: none of them */
enum { MM_STALE_JUNK, MM_STALE_FILL, MM_STALE_ZERO, MM_STALE_CLEAR, MM_NOISE };

/* metal.msaa.memory's pipelines (index 0: RG11B10Float, 1: BGRA8Unorm_sRGB; 4x over Depth32Float_Stencil8), depth and
   stencil states and targets (made when first wanted), and the buffers the four resolves are copied into. (1.8 (48))
   busy: the busy picture; recycled: the pixels only the loads carry are checked for noise, stale[] counting what
   the others matched (MM_STALE_*) */
@interface MsaaMemoryKit : NSObject {
@public
	id<MTLRenderPipelineState> flat[2], ramp[2], mask[2], busyPipe[2], junk[2];
	id<MTLDepthStencilState> write, band, test, rect3;
	id<MTLTexture> colour[2], depth, srgb, resolve[2][3], resolveS;
	id<MTLBuffer> back[4];
	BOOL busy, recycled;
	unsigned stale[MM_NOISE];
}
@end

@implementation MsaaMemoryKit
@end

/* the kit's pipelines and states (nil with SKIP or FAIL said) */
static MsaaMemoryKit *
mm_kit(MetalTest *t)
{
	static const MTLPixelFormat formats[2] = { MTLPixelFormatRG11B10Float, MTLPixelFormatBGRA8Unorm_sRGB };
	static id<MTLLibrary> cache;
	MsaaMemoryKit *k = [MsaaMemoryKit new];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new], *q = [MTLRenderPipelineDescriptor new];
	MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
	MTLStencilDescriptor *s = [MTLStencilDescriptor new];
	id<MTLLibrary> lib = gate_library(t, kMsaaMemorySource, &cache);
	NSError *error = nil;

	if (lib == nil) {
		return nil;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples"];
		return nil;
	}
	p.vertexFunction = [lib newFunctionWithName:@"mm_v"];
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.rasterSampleCount = 4;
	/* (1.8 (48)) the memory to recycle is drawn without depth: a pipeline of its own */
	q.label = @"mm_junk";
	q.vertexFunction = [lib newFunctionWithName:@"mm_full"];
	q.fragmentFunction = [lib newFunctionWithName:@"mm_junk"];
	q.rasterSampleCount = 4;
	for (unsigned f = 0; f < 2; f++) {
		p.colorAttachments[0].pixelFormat = formats[f];
		p.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
		p.label = @"mm_flat";
		p.fragmentFunction = [lib newFunctionWithName:@"mm_flat"];
		k->flat[f] = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
		p.label = @"mm_ramp";
		p.fragmentFunction = [lib newFunctionWithName:@"mm_ramp"];
		k->ramp[f] = k->flat[f] != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
		p.label = @"mm_busy";
		p.fragmentFunction = [lib newFunctionWithName:@"mm_busy"];
		k->busyPipe[f] = k->ramp[f] != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
		q.colorAttachments[0].pixelFormat = formats[f];
		k->junk[f] = k->busyPipe[f] != nil ? [g_device newRenderPipelineStateWithDescriptor:q error:&error] : nil;
		p.label = @"mm_mask";
		p.fragmentFunction = [lib newFunctionWithName:@"mm_flat"];
		p.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
		k->mask[f] = k->junk[f] != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
		if (k->mask[f] == nil) {
			[t fail:@"a 4x %s pipeline was refused: %@", f == 0 ? "RG11B10Float" : "BGRA8Unorm_sRGB",
			    error.localizedDescription ?: @"nil, no error"];
			return nil;
		}
	}
	/* the states: the scene's (Less, written); pass 3's (the same, stencil not 1); the sRGB pass's (Less, not
	   written, stencil not 1); the band's (depth untouched, stencil 1 replaced) */
	d.depthCompareFunction = MTLCompareFunctionLess;
	d.depthWriteEnabled = YES;
	k->write = [g_device newDepthStencilStateWithDescriptor:d];
	s.stencilCompareFunction = MTLCompareFunctionNotEqual;
	d.frontFaceStencil = s;
	d.backFaceStencil = s;
	k->rect3 = [g_device newDepthStencilStateWithDescriptor:d];
	d.depthWriteEnabled = NO;
	k->test = [g_device newDepthStencilStateWithDescriptor:d];
	s.stencilCompareFunction = MTLCompareFunctionAlways;
	s.depthStencilPassOperation = MTLStencilOperationReplace;
	d.frontFaceStencil = s;
	d.backFaceStencil = s;
	d.depthCompareFunction = MTLCompareFunctionAlways;
	k->band = [g_device newDepthStencilStateWithDescriptor:d];
	if (k->write == nil || k->rect3 == nil || k->test == nil || k->band == nil) {
		[t fail:@"a depth and stencil state was not made"];
		return nil;
	}
	return k;
}

/* the targets for 4x colour format f, made the first time; NO when one was not made */
static BOOL
mm_targets(MsaaMemoryKit *k, unsigned f)
{
	static const MTLPixelFormat formats[2] = { MTLPixelFormatRG11B10Float, MTLPixelFormatBGRA8Unorm_sRGB };
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[f] width:PERF_W
	    height:PERF_H mipmapped:NO];

	d.storageMode = MTLStorageModePrivate;
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	for (unsigned r = 0; r < 3; r++) {
		k->resolve[f][r] = k->resolve[f][r] ?: [g_device newTextureWithDescriptor:d];
	}
	d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
	k->resolveS = k->resolveS ?: [g_device newTextureWithDescriptor:d];
	d.textureType = MTLTextureType2DMultisample;
	d.sampleCount = 4;
	d.usage = MTLTextureUsageRenderTarget;
	k->srgb = k->srgb ?: [g_device newTextureWithDescriptor:d];
	d.pixelFormat = formats[f];
	k->colour[f] = k->colour[f] ?: [g_device newTextureWithDescriptor:d];
	d.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	k->depth = k->depth ?: [g_device newTextureWithDescriptor:d];
	for (unsigned i = 0; i < 4; i++) {
		k->back[i] = k->back[i] ?: [g_device newBufferWithLength:PERF_W * PERF_H * 4
		    options:MTLResourceStorageModeShared];
		if (k->back[i] == nil) {
			return NO;
		}
	}
	return k->resolve[f][0] != nil && k->resolve[f][1] != nil && k->resolve[f][2] != nil && k->resolveS != nil &&
	    k->srgb != nil && k->colour[f] != nil && k->depth != nil;
}

/* a triangle (n 3) or a rectangle (n 4: a strip) given in pixels, at depth z, through mm_v */
static void
mm_draw(id<MTLRenderCommandEncoder> e, const float *xy, unsigned n, float z)
{
	float p[4 * 5] = { PERF_W, PERF_H, z, 0 };

	for (unsigned i = 0; i < n; i++) {
		p[4 + 4 * i] = xy[2 * i];
		p[5 + 4 * i] = xy[2 * i + 1];
	}
	[e setVertexBytes:p length:sizeof(float) * 4 * (n + 1) atIndex:0];
	[e drawPrimitives:n == 4 ? MTLPrimitiveTypeTriangleStrip : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:n];
}

/* the pixels [x0, x1) x [y0, y1) at depth z */
static void
mm_rect(id<MTLRenderCommandEncoder> e, float x0, float y0, float x1, float y1, float z)
{
	const float xy[8] = { x0, y0, x1, y0, x0, y1, x1, y1 };

	mm_draw(e, xy, 4, z);
}

/* mm_flat's colour, times s */
static void
mm_colour(id<MTLRenderCommandEncoder> e, const double c[3], double s)
{
	const float v[4] = { (float)(c[0] * s), (float)(c[1] * s), (float)(c[2] * s), 1 };

	[e setFragmentBytes:v length:sizeof(v) atIndex:0];
}

/* mm_ramp over the top `rows` rows at depth z: red r at the right edge, green g at the bottom, blue b */
static void
mm_ramp_rows(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> pipe, float rows, float z, float r, float g,
    float b)
{
	const float k[8] = { PERF_W, PERF_H, 0, 0, r, g, b, 0 };

	[e setRenderPipelineState:pipe];
	[e setFragmentBytes:k length:sizeof(k) atIndex:0];
	mm_rect(e, 0, 0, PERF_W, rows, z);
}

/* (1.8 (48)) the busy picture (mm_busy, seed `seed`, times scale and s) over the pixels [x0, x1) x [y0, y1) at z */
static void
mm_busy_rect(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> pipe, float x0, float y0, float x1, float y1,
    float z, unsigned seed, const double scale[3], double s)
{
	const float k[8] = { (float)(scale[0] * s), (float)(scale[1] * s), (float)(scale[2] * s), 0, (float)seed, 0, 0, 0 };

	[e setRenderPipelineState:pipe];
	[e setFragmentBytes:k length:sizeof(k) atIndex:0];
	mm_rect(e, x0, y0, x1, y1, z);
}

/*
 * A way's passes into b (pass 1, pass 2, the sRGB pass, pass 3), the 4x colour format f, kept before a load (keep) or
 * not, then the four resolves copied into k->back[0-3]. extra (metal.compute.skinning.frame's) draws more into pass 1,
 * before the picture (after NO) and after it (YES). k->busy (1.8 (48)): the busy picture where the ramps and the
 * rectangles are (seeds 1 pass 1, 2 pass 2, 4 the sRGB pass, 3 pass 3), pass 2's over rows MM_BUSY2_Y0-Y1.
 */
static void
mm_encode(MsaaMemoryKit *k, id<MTLCommandBuffer> b, unsigned f, BOOL keep,
    void (^extra)(id<MTLRenderCommandEncoder> e, BOOL after))
{
	static NSString *const labels[4] = { @"pass 1", @"pass 2", @"the sRGB pass", @"pass 3" };
	const double s = f == 0 ? 1 : 1.0 / 3;
	const float tri[6] = { 40, 100, 620, 1300, 40, 1300 };
	id<MTLTexture> from[4] = { k->resolve[f][0], k->resolve[f][1], k->resolveS, k->resolve[f][2] };
	id<MTLBlitCommandEncoder> blit;

	for (unsigned pass = 0; pass < 4; pass++) {
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
		const BOOL srgb = pass == 2;
		id<MTLRenderCommandEncoder> e;

		d.colorAttachments[0].texture = srgb ? k->srgb : k->colour[f];
		d.colorAttachments[0].resolveTexture = srgb ? k->resolveS : k->resolve[f][pass == 3 ? 2 : pass];
		d.colorAttachments[0].loadAction = pass == 0 || srgb ? MTLLoadActionClear : MTLLoadActionLoad;
		d.colorAttachments[0].clearColor = srgb ? MTLClearColorMake(kMmClearS[0], kMmClearS[1], kMmClearS[2], 1) :
		    MTLClearColorMake(kMmClear[0] * s, kMmClear[1] * s, kMmClear[2] * s, 1);
		d.colorAttachments[0].storeAction = keep && pass < 2 ? MTLStoreActionStoreAndMultisampleResolve :
		    MTLStoreActionMultisampleResolve;
		d.depthAttachment.texture = k->depth;
		d.depthAttachment.loadAction = pass == 0 ? MTLLoadActionClear : MTLLoadActionLoad;
		d.depthAttachment.clearDepth = 1;
		d.depthAttachment.storeAction = pass == 3 ? MTLStoreActionDontCare : MTLStoreActionStore;
		d.stencilAttachment.texture = k->depth;
		d.stencilAttachment.loadAction = d.depthAttachment.loadAction;
		d.stencilAttachment.clearStencil = 0;
		d.stencilAttachment.storeAction = d.depthAttachment.storeAction;
		e = [b renderCommandEncoderWithDescriptor:d];
		e.label = labels[pass];
		switch (pass) {
		case 0:
			if (extra != nil) {
				extra(e, NO);
			}
			[e setDepthStencilState:k->write];
			if (k->busy) {
				mm_busy_rect(e, k->busyPipe[f], 0, 0, PERF_W, MM_RAMP_ROWS, 0.5f, 1, kMmBusy, s);
			} else {
				mm_ramp_rows(e, k->ramp[f], MM_RAMP_ROWS, 0.5f, (float)(3 * s), (float)(1.5 * s),
				    (float)(0.5 * s));
			}
			[e setRenderPipelineState:k->flat[f]];
			mm_colour(e, kMmTri, s);
			mm_draw(e, tri, 3, 0.3f);
			[e setRenderPipelineState:k->mask[f]];
			[e setDepthStencilState:k->band];
			[e setStencilReferenceValue:1];
			mm_rect(e, 0, 700, PERF_W, 760, 0.5f);
			if (extra != nil) {
				extra(e, YES);
			}
			break;
		case 1:
			[e setDepthStencilState:k->write];
			if (k->busy) {
				mm_busy_rect(e, k->busyPipe[f], 0, MM_BUSY2_Y0, PERF_W, MM_BUSY2_Y1, 0.4f, 2, kMmBusy, s);
				break;
			}
			[e setRenderPipelineState:k->flat[f]];
			mm_colour(e, kMmRect2, s);
			mm_rect(e, 300, 200, 640, 1000, 0.4f);
			break;
		case 2:
			[e setDepthStencilState:k->test];
			[e setStencilReferenceValue:1];
			if (k->busy) {
				mm_busy_rect(e, k->busyPipe[1], 0, 0, PERF_W, PERF_H, 0.35f, 4, kMmOne, 1);
			} else {
				mm_ramp_rows(e, k->ramp[1], PERF_H, 0.35f, 1, 1, 0.5f);
			}
			break;
		default:
			[e setDepthStencilState:k->rect3];
			[e setStencilReferenceValue:1];
			if (k->busy) {
				mm_busy_rect(e, k->busyPipe[f], 100, 400, 500, 1400, 0.45f, 3, kMmBusy, s);
				break;
			}
			[e setRenderPipelineState:k->flat[f]];
			mm_colour(e, kMmRect3, s);
			mm_rect(e, 100, 400, 500, 1400, 0.45f);
			break;
		}
		[e endEncoding];
	}
	blit = [b blitCommandEncoder];
	for (unsigned i = 0; i < 4; i++) {
		[blit copyFromTexture:from[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		    sourceSize:MTLSizeMake(PERF_W, PERF_H, 1) toBuffer:k->back[i] destinationOffset:0
		    destinationBytesPerRow:PERF_W * 4 destinationBytesPerImage:PERF_W * PERF_H * 4];
	}
	[blit endEncoding];
}

/* (1.8 (48)) the shaders' mm_hash and mm_busy_rgb, in the same 32-bit steps, the result times scale and s */
static uint32_t
mm_hash(uint32_t x, uint32_t y, uint32_t seed)
{
	uint32_t h = x * 0x8da6b343u + y * 0xd8163841u + seed * 0xcb1ab31fu;

	h ^= h >> 16;
	h *= 0x7feb352du;
	h ^= h >> 15;
	h *= 0x846ca68bu;
	h ^= h >> 16;
	return h;
}

static void
mm_busy_rgb(unsigned x, unsigned y, unsigned seed, const double scale[3], double s, double rgb[3])
{
	const uint32_t h = mm_hash(x, y, seed), b = mm_hash(x >> 2, y >> 2, seed + 1);
	const double faint = (h & 255u) / 255.0 * 0.1;

	switch (((x >> 5) + (y >> 5)) & 3u) {
	case 0:         /* noise */
		rgb[0] = (h & 1023u) / 1023.0;
		rgb[1] = ((h >> 10) & 1023u) / 1023.0;
		rgb[2] = ((h >> 20) & 1023u) / 1023.0;
		break;
	case 1:         /* a gradient, faint noise on it */
		rgb[0] = x / 673.0 * 0.9 + faint;
		rgb[1] = y / 1458.0 * 0.9 + faint;
		rgb[2] = 0.5 * 0.9 + faint;
		break;
	case 2:         /* flat 4x4 blocks */
		rgb[0] = (b & 255u) / 255.0;
		rgb[1] = ((b >> 8) & 255u) / 255.0;
		rgb[2] = ((b >> 16) & 255u) / 255.0;
		break;
	default:        /* dark, faint noise */
		rgb[0] = (h & 63u) / 63.0 * 0.06 + 0.02;
		rgb[1] = ((h >> 6) & 63u) / 63.0 * 0.06 + 0.02;
		rgb[2] = ((h >> 12) & 63u) / 63.0 * 0.06 + 0.02;
		break;
	}
	for (unsigned c = 0; c < 3; c++) {
		rgb[c] *= scale[c] * s;
	}
}

/*
 * Pixel (x, y) of resolve r (0: pass 1's, 1: pass 2's, 2: the sRGB pass's, 3: pass 3's) for 4x colour format f, in rgb
 * (linear); quads: metal.compute.skinning.frame's skinned quads, drawn over pass 1's top-left 64x64; busy: the busy
 * picture (1.8 (48)). MM_EDGE (not checked), MM_DRAWN (drawn in that pass) or MM_LOADED (there only through the loads).
 */
static unsigned
mm_want(unsigned r, unsigned x, unsigned y, unsigned f, unsigned quads, BOOL busy, double rgb[3])
{
	const double s = f == 0 ? 1 : 1.0 / 3, cx = x + 0.5, cy = y + 0.5;
	const double edge = (580 * (cy - 100) - 1200 * (cx - 40)) / sqrt(580.0 * 580 + 1200.0 * 1200);
	const BOOL tri = edge > 0 && x >= 40 && y < 1300, band = y >= 700 && y < 760;
	const BOOL in2 = busy ? y >= MM_BUSY2_Y0 && y < MM_BUSY2_Y1 : x >= 300 && x < 640 && y >= 200 && y < 1000;
	const BOOL in3 = x >= 100 && x < 500 && y >= 400 && y < 1400;
	const unsigned q = y / 4 * SKIN_CELLS + x / 4;
	const double *colour = kMmClear;
	unsigned kind = r == 0 ? MM_DRAWN : MM_LOADED;

	if (fabs(edge) < 1.5) {
		return MM_EDGE;
	}
	if (r == 2) {
		if (tri || band) {
			memcpy(rgb, kMmClearS, sizeof(kMmClearS));
		} else if (busy) {
			mm_busy_rgb(x, y, 4, kMmOne, 1, rgb);
		} else {
			rgb[0] = cx / PERF_W;
			rgb[1] = cy / PERF_H;
			rgb[2] = 0.5;
		}
		return MM_DRAWN;
	}
	if (tri) {
		colour = kMmTri;
	} else if (in2 && r != 0) {
		colour = kMmRect2;
		kind = r == 1 ? MM_DRAWN : kind;
		if (busy) {
			mm_busy_rgb(x, y, 2, kMmBusy, s, rgb);
			return kind;
		}
	} else if (in3 && !band && r == 3) {
		colour = kMmRect3;
		kind = MM_DRAWN;
		if (busy) {
			mm_busy_rgb(x, y, 3, kMmBusy, s, rgb);
			return kind;
		}
	} else if (quads != 0 && x < SKIN_SIDE && y < SKIN_SIDE && q < quads) {
		unsigned bone[2];
		float w[2], c[3], move[2];

		skin_quad(q, bone, w, c, move);
		rgb[0] = c[0];
		rgb[1] = c[1];
		rgb[2] = c[2];
		return kind;
	} else if (y >= MM_RAMP_ROWS) {
		colour = kMmClear;
	} else if (busy) {
		mm_busy_rgb(x, y, 1, kMmBusy, s, rgb);
		return kind;
	} else {
		rgb[0] = 3 * s * cx / PERF_W;
		rgb[1] = 1.5 * s * cy / PERF_H;
		rgb[2] = 0.5 * s;
		return kind;
	}
	for (unsigned c = 0; c < 3; c++) {
		rgb[c] = colour[c] * s;
	}
	return kind;
}

/* the rows marked, as ranges ("312-315, 640, ..."; eight at most) */
static NSString *
mm_rows(const unsigned char *rows, unsigned n)
{
	NSMutableArray<NSString *> *ranges = [NSMutableArray array];
	unsigned count = 0;

	for (unsigned y = 0; y < n; y++) {
		unsigned end = y;

		if (!rows[y]) {
			continue;
		}
		while (end + 1 < n && rows[end + 1]) {
			end++;
		}
		if (count++ < 8) {
			[ranges addObject:end == y ? [NSString stringWithFormat:@"%u", y] : [NSString stringWithFormat:@"%u-%u", y,
			    end]];
		}
		y = end;
	}
	return [NSString stringWithFormat:@"%@%@", [ranges componentsJoinedByString:@", "], count > 8 ? [NSString
	    stringWithFormat:@" and %u more", count - 8] : @""];
}

/* a resolved word against rgb (linear): RG11B10Float within 4 % + 0.004, an sRGB format's bytes within 3 (alpha 255);
   got: what was read (an sRGB format's bytes) */
static BOOL
mm_near(uint32_t word, BOOL srgb, const double rgb[3], double got[3])
{
	const unsigned char *q = (const unsigned char *)&word;

	if (srgb) {
		for (unsigned c = 0; c < 3; c++) {
			got[c] = q[2 - c];
		}
		return px_near(q, (unsigned)lround(ui_srgb(rgb[2]) * 255), (unsigned)lround(ui_srgb(rgb[1]) * 255),
		    (unsigned)lround(ui_srgb(rgb[0]) * 255), 255, 3);
	}
	ui_rg11b10(word, got);
	for (unsigned c = 0; c < 3; c++) {
		if (!(fabs(got[c] - rgb[c]) <= 0.04 * rgb[c] + 0.004)) {
			return NO;
		}
	}
	return YES;
}

/*
 * (1.8 (48)) What a pixel only the loads carry, and not the picture, matched of what recycled memory holds, in 4x
 * colour format f (MM_STALE_*), or MM_NOISE: the recycled textures' palette (a third in BGRA8Unorm_sRGB), the MM_FILL
 * bytes, zero, pass 1's clear. A 4x pixel is 16 bytes in every layout, so the samples of one come from one pixel of
 * whatever had the memory, and four equal samples resolve to that pixel's colour.
 */
static unsigned
mm_stale(uint32_t word, unsigned f)
{
	const BOOL srgb = f == 1;
	const double s = f == 0 ? 1 : 1.0 / 3;
	const unsigned char *q = (const unsigned char *)&word;
	double rgb[3], got[3];

	for (unsigned i = 0; i < 8; i++) {
		for (unsigned c = 0; c < 3; c++) {
			rgb[c] = kMmJunk[i][c] * s;
		}
		if (mm_near(word, srgb, rgb, got)) {
			return MM_STALE_JUNK;
		}
	}
	if (srgb) {
		if (px_near(q, MM_FILL, MM_FILL, MM_FILL, MM_FILL, 3)) {
			return MM_STALE_FILL;
		}
		if (q[0] <= 3 && q[1] <= 3 && q[2] <= 3) {
			return MM_STALE_ZERO;
		}
	} else {
		ui_rg11b10(MM_FILL * 0x01010101u, rgb);
		if (mm_near(word, NO, rgb, got)) {
			return MM_STALE_FILL;
		}
		if (got[0] <= 0.004 && got[1] <= 0.004 && got[2] <= 0.004) {
			return MM_STALE_ZERO;
		}
	}
	for (unsigned c = 0; c < 3; c++) {
		rgb[c] = kMmClear[c] * s;
	}
	return mm_near(word, srgb, rgb, got) ? MM_STALE_CLEAR : MM_NOISE;
}

/*
 * Resolve r of a way, copied into k->back[r], against the picture: nil when right, else the pixels wrong among those
 * that count, with the rows they are on. *loose: the pixels wrong that Metal leaves undefined (only loaded, after a
 * MultisampleResolve: keep NO). (1.8 (48)) k->recycled with keep NO: of those, the ones that are none of what memory
 * can hold (mm_stale) count too, as noise; the others are counted in k->stale.
 */
static NSString *
mm_check(MsaaMemoryKit *k, unsigned r, unsigned f, BOOL keep, unsigned quads, unsigned *loose)
{
	static unsigned char rows[PERF_H];
	const uint32_t *px = k->back[r].contents;
	const BOOL srgb = r == 2 || f == 1, noise = k->recycled && !keep;
	unsigned wrong[3] = { 0, 0, 0 }, lines = 0;
	NSString *first = nil;

	memset(rows, 0, sizeof(rows));
	*loose = 0;
	for (unsigned y = 0; y < PERF_H; y++) {
		for (unsigned x = 0; x < PERF_W; x++) {
			const uint32_t word = px[y * PERF_W + x];
			double want[3], got[3];
			const unsigned kind = mm_want(r, x, y, f, quads, k->busy, want);

			if (kind == MM_EDGE || mm_near(word, srgb, want, got)) {
				continue;
			}
			if (kind == MM_LOADED && !keep) {
				const unsigned stale = noise ? mm_stale(word, f) : MM_STALE_JUNK;

				if (stale != MM_NOISE) {
					k->stale[stale] += noise;
					(*loose)++;
					continue;
				}
			}
			lines += !rows[y];
			rows[y] = 1;
			if (wrong[MM_DRAWN] + wrong[MM_LOADED] == 0) {
				for (unsigned c = 0; c < 3 && srgb; c++) {
					want[c] = round(ui_srgb(want[c]) * 255);
				}
				first = [NSString stringWithFormat:@"(%u,%u), %s: R G B %.4g %.4g %.4g, not %.4g %.4g %.4g%s", x, y,
				    kind == MM_DRAWN ? "drawn in the pass" : "loaded", got[0], got[1], got[2], want[0], want[1],
				    want[2], srgb ? " (sRGB bytes)" : ""];
			}
			wrong[kind]++;
		}
	}
	if (wrong[MM_DRAWN] + wrong[MM_LOADED] == 0) {
		return nil;
	}
	return [NSString stringWithFormat:@"%u pixels wrong (%u drawn in the pass, %u only loaded into it%@) on %u rows: "
	    "%@; the first %@", wrong[MM_DRAWN] + wrong[MM_LOADED], wrong[MM_DRAWN], wrong[MM_LOADED], noise ?
	    @" and noise: not the picture, the recycled memory's palette or fill, zero or the clear" : @"", lines,
	    mm_rows(rows, PERF_H), first];
}

/* (1.8 (48)) a command buffer of one small blit, waited for: what was let go before it, the driver lets go too */
static BOOL
mm_settle(id<MTLCommandQueue> queue, BOOL *hung, NSString **problem)
{
	@autoreleasepool {
		id<MTLBuffer> poke = [g_device newBufferWithLength:256 options:MTLResourceStorageModePrivate];
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLBlitCommandEncoder> blit = [b blitCommandEncoder];

		if (poke != nil) {
			[blit fillBuffer:poke range:NSMakeRange(0, 256) value:0];
		}
		[blit endEncoding];
		b.label = @"metal.msaa.memory: let go";
		return finish_within(@[ b ], 10, hung, problem);
	}
}

/*
 * (1.8 (48)) Memory given back as it was, before a recycled way makes its targets (the case's comment says what and
 * why): MM_JUNK 4x textures of format f drawn with kMmJunk and stored, two MM_FILL_BYTES buffers filled with MM_FILL by
 * a blit and one of a resolve's size by the processor, all let go; then the targets the ways before made -- after the
 * junk, as freedreno's cache hands out the longest-freed of a size first and the new targets should get the junk's
 * memory (making the junk took the cache's older ones of that size); then a command buffer waited for. NO, and why,
 * when something was not made or did not finish.
 */
static BOOL
mm_recycle(MsaaMemoryKit *k, id<MTLCommandQueue> queue, unsigned f, BOOL *hung, NSString **problem)
{
	static const MTLPixelFormat formats[2] = { MTLPixelFormatRG11B10Float, MTLPixelFormatBGRA8Unorm_sRGB };
	const double s = f == 0 ? 1 : 1.0 / 3;

	@autoreleasepool {
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[f]
		    width:MM_JUNK_W height:MM_JUNK_H mipmapped:NO];
		id<MTLTexture> junk[MM_JUNK];
		id<MTLBuffer> fill[3];
		id<MTLCommandBuffer> b = [queue commandBuffer];
		id<MTLBlitCommandEncoder> blit;
		float palette[8][4];

		for (unsigned i = 0; i < 8; i++) {
			for (unsigned c = 0; c < 3; c++) {
				palette[i][c] = (float)(kMmJunk[i][c] * s);
			}
			palette[i][3] = 1;
		}
		d.textureType = MTLTextureType2DMultisample;
		d.sampleCount = 4;
		d.storageMode = MTLStorageModePrivate;
		d.usage = MTLTextureUsageRenderTarget;
		b.label = @"metal.msaa.memory: memory to recycle";
		for (unsigned i = 0; i < MM_JUNK; i++) {
			MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLRenderCommandEncoder> e;

			if ((junk[i] = [g_device newTextureWithDescriptor:d]) == nil) {
				*problem = [NSString stringWithFormat:@"a 4x %ux%u texture to recycle was not made", MM_JUNK_W,
				    MM_JUNK_H];
				return NO;
			}
			p.colorAttachments[0].texture = junk[i];
			p.colorAttachments[0].loadAction = MTLLoadActionDontCare;
			p.colorAttachments[0].storeAction = MTLStoreActionStore;
			e = [b renderCommandEncoderWithDescriptor:p];
			e.label = @"memory to recycle";
			[e setRenderPipelineState:k->junk[f]];
			[e setFragmentBytes:palette length:sizeof(palette) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
		}
		fill[0] = [g_device newBufferWithLength:MM_FILL_BYTES options:MTLResourceStorageModePrivate];
		fill[1] = [g_device newBufferWithLength:MM_FILL_BYTES options:MTLResourceStorageModePrivate];
		fill[2] = [g_device newBufferWithLength:PERF_W * PERF_H * 4 options:MTLResourceStorageModeShared];
		if (fill[0] == nil || fill[1] == nil || fill[2] == nil) {
			*problem = @"a buffer to recycle was not made";
			return NO;
		}
		memset(fill[2].contents, MM_FILL, fill[2].length);
		blit = [b blitCommandEncoder];
		for (unsigned i = 0; i < 2; i++) {
			[blit fillBuffer:fill[i] range:NSMakeRange(0, fill[i].length) value:MM_FILL];
		}
		[blit endEncoding];
		if (!finish_within(@[ b ], 10, hung, problem)) {
			return NO;
		}
	}
	for (unsigned g = 0; g < 2; g++) {
		k->colour[g] = nil;
		for (unsigned r = 0; r < 3; r++) {
			k->resolve[g][r] = nil;
		}
	}
	k->srgb = nil;
	k->depth = nil;
	k->resolveS = nil;
	return mm_settle(queue, hung, problem);
}

static NSString *const kMmResolves[4] = { @"pass 1's resolve", @"pass 2's", @"the sRGB pass's", @"pass 3's" };

static void
test_metal_msaa_memory(MetalTest *t)
{
	static const struct {
		unsigned f;
		BOOL keep, recycled;
		const char *name;
	} ways[] = {
		{ 0, NO, NO, "RG11B10Float 4x, the game's store actions (MultisampleResolve, then loaded)" },
		{ 0, YES, NO, "RG11B10Float 4x kept (StoreAndMultisampleResolve) before each load" },
		{ 1, YES, NO, "BGRA8Unorm_sRGB 4x kept before each load" },
		/* (1.8 (48)) new targets on recycled memory, the busy picture (the case's comment) */
		{ 0, NO, YES, "recycled memory, RG11B10Float 4x, the game's store actions" },
		{ 1, NO, YES, "recycled memory, BGRA8Unorm_sRGB 4x, the game's store actions" },
		{ 0, YES, YES, "recycled memory, RG11B10Float 4x kept before each load" },
	};
	enum { WAYS = sizeof(ways) / sizeof(ways[0]) };
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	MsaaMemoryKit *k = mm_kit(t);
	id<MTLCommandQueue> queue;

	if (k == nil) {
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned w = 0; w < WAYS; w++) {
		@autoreleasepool {
			NSMutableArray<NSString *> *parts = [NSMutableArray array];
			NSString *problem = nil;
			unsigned loose = 0, looseAll = 0;
			BOOL hung = NO;
			id<MTLCommandBuffer> b;

			k->busy = ways[w].recycled;
			k->recycled = ways[w].recycled;
			memset(k->stale, 0, sizeof(k->stale));
			if (ways[w].recycled && !mm_recycle(k, queue, ways[w].f, &hung, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"%s: %@%@", ways[w].name, problem, hung && w + 1 < WAYS ?
				    @" (the ways after it were not run)" : @""]];
				if (hung) {
					break;
				}
				continue;
			}
			if (!mm_targets(k, ways[w].f)) {
				[bad addObject:[NSString stringWithFormat:@"%s: a %ux%u target was not made", ways[w].name, PERF_W,
				    PERF_H]];
				continue;
			}
			b = [queue commandBuffer];
			b.label = @"metal.msaa.memory";
			mm_encode(k, b, ways[w].f, ways[w].keep, nil);
			if (!finish_within(@[ b ], 10, &hung, &problem)) {
				[bad addObject:[NSString stringWithFormat:@"%s: %@%@", ways[w].name, problem, hung && w + 1 < WAYS ?
				    @" (the ways after it were not run)" : @""]];
				if (hung) {
					break;
				}
				continue;
			}
			for (unsigned r = 0; r < 4; r++) {
				NSString *s = mm_check(k, r, ways[w].f, ways[w].keep, 0, &loose);

				looseAll += loose;
				if (s != nil) {
					[parts addObject:[NSString stringWithFormat:@"%@ %@", kMmResolves[r], s]];
				}
			}
			if (looseAll != 0 && ways[w].recycled) {
				[t note:@"%s: %u pixels that only the loads carry are not the picture but what memory may hold (Metal "
				    "leaves them undefined after a MultisampleResolve): %u the recycled textures' palette, %u the "
				    "0x%02x fill, %u zero, %u pass 1's clear", ways[w].name, looseAll, k->stale[MM_STALE_JUNK],
				    k->stale[MM_STALE_FILL], MM_FILL, k->stale[MM_STALE_ZERO], k->stale[MM_STALE_CLEAR]];
			} else if (looseAll != 0) {
				[t note:@"%s: %u pixels that only the loads carry differ from the picture (Metal leaves them undefined "
				    "after a MultisampleResolve; the game's frame needs them as they were)", ways[w].name, looseAll];
			}
			if (parts.count != 0) {
				[bad addObject:[NSString stringWithFormat:@"%s: %@", ways[w].name, [parts
				    componentsJoinedByString:@"; "]]];
				continue;
			}
			[good addObject:@(ways[w].name)];
		}
	}
	k->busy = k->recycled = NO;
	if (bad.count != 0) {
		[t fail:@"%@%@ (on the K40 port: UBWC on 4x textures -- a new one on recycled memory loads noise; boot-arg "
		    "metal_msaa_ubwc off, the default from 2026-12-23, or metal_fd_debug=noubwc takes UBWC away)",
		    [bad componentsJoinedByString:@"; "], good.count != 0 ? [NSString stringWithFormat:@" (right: %@)", [good
		    componentsJoinedByString:@"; "]] : @""];
		return;
	}
	[t pass:@"the game's 4x scene passes at %ux%u (cleared and resolved; loaded, drawn on and resolved twice; an sRGB "
	    "4x pass on the loaded depth and stencil) right in every pixel that counts each way, on fresh and on recycled "
	    "memory (no noise where only the loads carry a pixel): %@", PERF_W, PERF_H, [good
	    componentsJoinedByString:@"; "]];
}

/*
 * metal.varyings.names (1.8 (48), 2026-12-23): a fragment input gets the vertex output of the same [[user(NAME)]],
 * whatever else each stage declares and in whatever order. Yamanote Rush's title screen (Unity's UI/Default with a
 * RectMask2D): its vertex stage writes COLOR0, TEXCOORD0, TEXCOORD1 (the world position) and TEXCOORD2 (the clip
 * mask), its fragment stage reads COLOR0, TEXCOORD0 and TEXCOORD2. The K40 port's translator numbered each stage's
 * varyings in the order that stage declares them, nothing linking them by name, so the mask read the world position,
 * its alpha came out 0, and the start button's label and the dot-matrix board were never seen. The game's 3D vertex
 * stage writes TEXCOORD0, 5, 1, 2, 3, 4 in that order. Two pairs of stages, as the game's, through the app's own
 * compile; each fragment input drawn into a pixel of its own (RGBA32Float), every value a different one, so that a
 * wrong read names the output it came from:
 *   - GAP: vertex COLOR0 (half4), TEXCOORD0 (float2), TEXCOORD1, TEXCOORD2 (float4); fragment COLOR0, TEXCOORD0,
 *     TEXCOORD2 -- the vertex's third output not read;
 *   - ORDER: vertex TEXCOORD0, TEXCOORD5, TEXCOORD1; fragment TEXCOORD0, TEXCOORD1, TEXCOORD5 (float4 each).
 * PASS only when every input is its own output. (On the port: boot-arg metal_link_names=1 links them by name,
 * hakios-alioth w23-varnames.)
 */
static NSString *const kVaryingNamesSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.varyings.names: vertex outputs to fragment inputs by [[user(NAME)]] ---- */\n"
"struct VnGapOut {\n"
"    float4 pos [[position]];\n"
"    half4 c [[user(COLOR0)]];\n"
"    float2 uv [[user(TEXCOORD0)]];\n"
"    float4 wpos [[user(TEXCOORD1)]];\n"
"    float4 mask [[user(TEXCOORD2)]];\n"
"};\n"
"struct VnGapIn {\n"
"    half4 c [[user(COLOR0)]];\n"
"    float2 uv [[user(TEXCOORD0)]];\n"
"    float4 mask [[user(TEXCOORD2)]];\n"
"};\n"
"vertex VnGapOut vn_gap_v(uint vid [[vertex_id]], constant float4 *k [[buffer(0)]])\n"
"{\n"
"    VnGapOut o;\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0;\n"
"    o.pos = float4(p, 0.0, 1.0);\n"
"    o.c = half4(k[0]);\n"
"    o.uv = k[1].xy;\n"
"    o.wpos = k[2];\n"
"    o.mask = k[3];\n"
"    return o;\n"
"}\n"
"fragment float4 vn_gap_f(VnGapIn in [[stage_in]], constant uint &which [[buffer(0)]])\n"
"{\n"
"    return which == 0u ? float4(in.c) : which == 1u ? float4(in.uv, 0.0, 0.0) : in.mask;\n"
"}\n"
"struct VnOrderOut {\n"
"    float4 pos [[position]];\n"
"    float4 t0 [[user(TEXCOORD0)]];\n"
"    float4 t5 [[user(TEXCOORD5)]];\n"
"    float4 t1 [[user(TEXCOORD1)]];\n"
"};\n"
"struct VnOrderIn {\n"
"    float4 t0 [[user(TEXCOORD0)]];\n"
"    float4 t1 [[user(TEXCOORD1)]];\n"
"    float4 t5 [[user(TEXCOORD5)]];\n"
"};\n"
"vertex VnOrderOut vn_order_v(uint vid [[vertex_id]], constant float4 *k [[buffer(0)]])\n"
"{\n"
"    VnOrderOut o;\n"
"    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0;\n"
"    o.pos = float4(p, 0.0, 1.0);\n"
"    o.t0 = k[0];\n"
"    o.t5 = k[1];\n"
"    o.t1 = k[2];\n"
"    return o;\n"
"}\n"
"fragment float4 vn_order_f(VnOrderIn in [[stage_in]], constant uint &which [[buffer(0)]])\n"
"{\n"
"    return which == 0u ? in.t0 : which == 1u ? in.t1 : in.t5;\n"
"}\n";

/* a vertex output of metal.varyings.names: its [[user(NAME)]], the components a read is compared on, its value */
typedef struct {
	const char *name;
	unsigned n;
	float v[4];
} VnVarying;

/* a pair of stages: the vertex outputs in the order it declares them (its buffer 0, a float4 each); the fragment
   inputs in the order it declares them, as indexes into out[] (the output of the same name) */
typedef struct {
	const char *label, *vs, *fs, *vertexNames, *fragmentNames;
	unsigned outs, ins;
	VnVarying out[4];
	unsigned in[3];
} VnPair;

static const VnPair kVnPairs[2] = {
	{ "GAP", "vn_gap_v", "vn_gap_f", "COLOR0, TEXCOORD0, TEXCOORD1, TEXCOORD2", "COLOR0, TEXCOORD0, TEXCOORD2", 4, 3,
	  { { "COLOR0", 4, { 0.0625f, 0.1875f, 0.3125f, 0.4375f } }, { "TEXCOORD0", 2, { 0.5625f, 0.6875f, 0, 0 } },
	    { "TEXCOORD1", 4, { 3.5f, 1.25f, 7.0f, 1.0f } }, { "TEXCOORD2", 4, { 0.25f, 0.5f, 0.75f, 1.0f } } },
	  { 0, 1, 3 } },
	{ "ORDER", "vn_order_v", "vn_order_f", "TEXCOORD0, TEXCOORD5, TEXCOORD1", "TEXCOORD0, TEXCOORD1, TEXCOORD5", 3, 3,
	  { { "TEXCOORD0", 4, { 0.125f, 0.25f, 0.375f, 0.5f } }, { "TEXCOORD5", 4, { 1.5f, 2.5f, 3.5f, 4.5f } },
	    { "TEXCOORD1", 4, { 5.25f, 6.25f, 7.25f, 8.25f } } },
	  { 0, 2, 1 } },
};

/* the first n components of a and b within 1e-3 (every value is exact in half and float) */
static BOOL
vn_same(const float *a, const float *b, unsigned n)
{
	for (unsigned c = 0; c < n; c++) {
		if (!(fabsf(a[c] - b[c]) <= 1e-3f)) {
			return NO;
		}
	}
	return YES;
}

static NSString *
vn_text(const float *v, unsigned n)
{
	return n == 2 ? [NSString stringWithFormat:@"%.4g %.4g", v[0], v[1]] : gate_f4(v);
}

static void
test_metal_varyings_names(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kVaryingNamesSource, &cache);
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	id<MTLCommandQueue> queue;

	if (lib == nil) {
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned p = 0; p < 2; p++) {
		const VnPair *pair = &kVnPairs[p];
		NSMutableArray<NSString *> *wrong = [NSMutableArray array];
		NSString *problem = nil;
		id<MTLRenderPipelineState> pipe = gate_pipe(lib, @(pair->vs), @(pair->fs), MTLPixelFormatRGBA32Float, &problem);
		id<MTLTexture> target = gate_texture(MTLPixelFormatRGBA32Float, pair->ins, 1,
		    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
		float k[4][4], px[3][4];
		id<MTLCommandBuffer> b;
		id<MTLRenderCommandEncoder> e;

		if (pipe == nil || target == nil) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", pair->label, pipe == nil ? problem :
			    @"no RGBA32Float target"]];
			continue;
		}
		for (unsigned i = 0; i < pair->outs; i++) {
			memcpy(k[i], pair->out[i].v, sizeof(k[i]));
		}
		b = [queue commandBuffer];
		e = gate_pass(b, target, YES);
		[e setRenderPipelineState:pipe];
		[e setVertexBytes:k length:sizeof(k[0]) * pair->outs atIndex:0];
		for (uint32_t j = 0; j < pair->ins; j++) {
			gate_pixel(e, j, 0);
			[e setFragmentBytes:&j length:sizeof(j) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		[e endEncoding];
		if (!finish(b, &problem)) {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", pair->label, problem]];
			continue;
		}
		[target getBytes:px bytesPerRow:sizeof(px[0]) * pair->ins fromRegion:MTLRegionMake2D(0, 0, pair->ins, 1)
		    mipmapLevel:0];
		for (unsigned j = 0; j < pair->ins; j++) {
			const VnVarying *want = &pair->out[pair->in[j]];
			NSString *from = @"none of the vertex's outputs";

			if (vn_same(px[j], want->v, want->n)) {
				continue;
			}
			for (unsigned i = 0; i < pair->outs; i++) {
				if (i != pair->in[j] && vn_same(px[j], pair->out[i].v, MIN(want->n, pair->out[i].n))) {
					from = [NSString stringWithFormat:@"the vertex's %s", pair->out[i].name];
					break;
				}
			}
			[wrong addObject:[NSString stringWithFormat:@"the fragment's %s read %@: %@ (the vertex's %s is %@)",
			    want->name, vn_text(px[j], want->n), from, want->name, vn_text(want->v, want->n)]];
		}
		if (wrong.count != 0) {
			[bad addObject:[NSString stringWithFormat:@"%s (vertex %s; fragment %s): %@", pair->label,
			    pair->vertexNames, pair->fragmentNames, [wrong componentsJoinedByString:@"; "]]];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@ (on the K40 port: each stage's varyings numbered in its own declaration order; boot-arg "
		    "metal_link_names=1 links them by name)", [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"every fragment input read the vertex output of its own name: GAP (vertex %s; fragment %s) and ORDER "
	    "(vertex %s; fragment %s)", kVnPairs[0].vertexNames, kVnPairs[0].fragmentNames, kVnPairs[1].vertexNames,
	    kVnPairs[1].fragmentNames];
}

/*
 * metal.msaa.bins (1.8 (49), 2026-12-23): Yamanote Rush's second scene pass as the game draws it, at the sizes its
 * dynamic resolution went through: a 4x RG11B10Float colour and nothing else (no depth, no stencil), cleared, one
 * draw over the whole target, stored MultisampleResolve into a one-sample RG11B10Float (the game's own, as the port's
 * trace of it shows: cleared, one draw, resolved). The game's strips of its first seconds: thin bands of 16x4 blocks
 * of other pixels at the same rows of its picture, every 384 rows at 886x1918 and every 256 at 779x1688, gone once it
 * settled at 673x1458. The K40 port's driver under Metal (freedreno) draws such a pass a bin of GMEM at a time and
 * lets a bin fill the whole GMEM, the A650's 1,179,648 bytes: 5x5 bins of 192x384 at 886x1918 (192 x 384 x 4 samples
 * x 4 bytes), 3x7 of 288x256 at 779x1688 (the same bytes), 4x4 of 192x368 at 673x1458 (1,130,496). But the CCU keeps
 * its colour cache in the GMEM's last 48 KB (from 1,130,496), and a format without an event blit, as RG11B10Float
 * is, is resolved by the 2D engine (fd6_resolve_tile), which writes through that cache: the last 48 KB of a bin that
 * fills the GMEM -- its last 16 rows at 192 wide, the last 10.7 at 288 -- are written over before they are read.
 * Each pixel is drawn in a colour of its own (mb_code: x's and y's low 8 bits in red and green, a 6-bit mantissa in
 * one of four octaves, 0.25-4; their high bits in blue, 0.5-2; every value exact in RG11B10Float, no two pixels below
 * 1024x2048 alike), so a block from anywhere else is wrong in every pixel and a wrong pixel names the one whose colour
 * it holds. The resolve copied out by a blit, every pixel against its word (a step off in a channel -- rounding, not
 * a block out of place -- right, but said in a note); the rows wrong said as ranges, with how many pixels: where the
 * bins fill the GMEM, the last rows of every bin (368-383, 752-767, ... at 886x1918). 673x1458 is the control. (On
 * the port: fd6-gmem-ccu.patch ends the bins where the cache begins, on by default; boot-arg metal_gmem_ccu=0 takes
 * it away. hakios-alioth w23-gmemccu.)
 */
static NSString *const kMsaaBinsSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.msaa.bins: one triangle over the whole target, each pixel in a colour of its own ---- */\n"
"vertex float4 mb_v(uint v [[vertex_id]])\n"
"{\n"
"    return float4(v == 1u ? 3.0 : -1.0, v == 2u ? 3.0 : -1.0, 0.0, 1.0);\n"
"}\n"
"/* the app's mb_code: x's (y's) low 8 bits as 1 + the low 6 / 64, times 0.25, 0.5, 1 or 2 by the next 2 */\n"
"float mb_low(uint v)\n"
"{\n"
"    return (1.0 + float(v & 63u) / 64.0) * float(1u << ((v >> 6) & 3u)) * 0.25;\n"
"}\n"
"fragment float4 mb_f(float4 pos [[position]])\n"
"{\n"
"    uint x = uint(pos.x), y = uint(pos.y), n = ((x >> 8) + (y >> 8) * 4u) * 2u;\n"
"    return float4(mb_low(x), mb_low(y), (1.0 + float(n & 31u) / 32.0) * (n >= 32u ? 1.0 : 0.5), 1.0);\n"
"}\n";

/* the sizes: the two the game's strips were seen at, then the control; mb_code tells every pixel apart below
   MB_MAX_W x MB_MAX_H */
enum { MB_SIZES = 3, MB_MAX_W = 1024, MB_MAX_H = 2048 };
static const unsigned kMbSizes[MB_SIZES][2] = { { 886, 1918 }, { 779, 1688 }, { 673, 1458 } };

/* the clear: exact in RG11B10Float and no pixel's colour (MB_CLEAR its word) */
static const double kMbClear[3] = { 0.0625, 0.125, 0.1875 };
#define MB_CLEAR        (704u | (768u << 11) | (400u << 22))

/*
 * Pixel (x, y)'s RG11B10Float word as mb_f draws it: red 832 + (x & 255) -- an 11-bit float of exponent 13-16 (0.25
 * to 4), x's low 6 bits its mantissa --, green the same of y, blue 448 + 2 ((x >> 8) + 4 (y >> 8)) -- a 10-bit float
 * of exponent 14 or 15 (0.5 to 2), every other one, so that no two pixels' blues are a step apart.
 */
static uint32_t
mb_code(unsigned x, unsigned y)
{
	return (832u + (x & 255)) | ((832u + (y & 255)) << 11) | ((448u + 2 * ((x >> 8) + 4 * (y >> 8))) << 22);
}

/* the pixel of a w x h target whose mb_code a word is, in *x and *y; NO when it is no pixel's */
static BOOL
mb_pixel(uint32_t word, unsigned w, unsigned h, unsigned *x, unsigned *y)
{
	const unsigned r = word & 0x7ff, g = (word >> 11) & 0x7ff, b = word >> 22;

	if (r < 832 || r >= 1088 || g < 832 || g >= 1088 || b < 448 || b >= 512 || (b & 1) != 0) {
		return NO;
	}
	*x = r - 832 + 256 * (((b - 448) / 2) & 3);
	*y = g - 832 + 256 * (((b - 448) / 2) >> 2);
	return *x < w && *y < h;
}

/* got within a step of want in every channel: each field at most one apart, the next value up or down */
static BOOL
mb_step(uint32_t got, uint32_t want)
{
	static const unsigned shift[3] = { 0, 11, 22 }, mask[3] = { 0x7ff, 0x7ff, 0x3ff };

	for (unsigned c = 0; c < 3; c++) {
		if (abs((int)((got >> shift[c]) & mask[c]) - (int)((want >> shift[c]) & mask[c])) > 1) {
			return NO;
		}
	}
	return YES;
}

/* what a wrong word holds: another pixel's colour, the clear's, or neither */
static NSString *
mb_whose(uint32_t word, unsigned w, unsigned h)
{
	unsigned x, y;

	if (mb_pixel(word, w, h, &x, &y)) {
		return [NSString stringWithFormat:@"the colour of (%u,%u)", x, y];
	}
	return word == MB_CLEAR ? @"the clear colour" : @"no pixel's colour";
}

/*
 * One size of metal.msaa.bins: the 4x target and its resolve made, cleared, drawn, resolved and copied out in one
 * command buffer (waited for at most 10 s: *hung), every pixel against mb_code. nil when every pixel is right, else
 * what was wrong: the rows as ranges, how many pixels, how many of them hold another pixel's colour, the first. *near
 * counts the pixels a step off (right). All it made is let go before it returns.
 */
static NSString *
mb_size(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipe, unsigned w, unsigned h, unsigned *near,
    BOOL *hung)
{
	static unsigned char rows[MB_MAX_H];

	@autoreleasepool {
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float
		    width:w height:h mipmapped:NO];
		MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLBuffer> back = [g_device newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
		id<MTLTexture> samples, resolve;
		id<MTLCommandBuffer> b;
		id<MTLRenderCommandEncoder> e;
		id<MTLBlitCommandEncoder> blit;
		const uint32_t *px;
		unsigned wrong = 0, others = 0, lines = 0;
		NSString *problem = nil, *first = nil;

		d.storageMode = MTLStorageModePrivate;
		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		resolve = [g_device newTextureWithDescriptor:d];
		d.textureType = MTLTextureType2DMultisample;
		d.sampleCount = 4;
		d.usage = MTLTextureUsageRenderTarget;
		samples = [g_device newTextureWithDescriptor:d];
		if (samples == nil || resolve == nil || back == nil) {
			return [NSString stringWithFormat:@"a %ux%u target was not made", w, h];
		}
		p.colorAttachments[0].texture = samples;
		p.colorAttachments[0].resolveTexture = resolve;
		p.colorAttachments[0].loadAction = MTLLoadActionClear;
		p.colorAttachments[0].clearColor = MTLClearColorMake(kMbClear[0], kMbClear[1], kMbClear[2], 1);
		p.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
		b = [queue commandBuffer];
		b.label = @"metal.msaa.bins";
		e = [b renderCommandEncoderWithDescriptor:p];
		e.label = [NSString stringWithFormat:@"%ux%u 4x, colour only", w, h];
		[e setRenderPipelineState:pipe];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		blit = [b blitCommandEncoder];
		[blit copyFromTexture:resolve sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		    sourceSize:MTLSizeMake(w, h, 1) toBuffer:back destinationOffset:0 destinationBytesPerRow:w * 4
		    destinationBytesPerImage:w * h * 4];
		[blit endEncoding];
		if (!finish_within(@[ b ], 10, hung, &problem)) {
			return problem;
		}
		px = back.contents;
		memset(rows, 0, h);
		for (unsigned y = 0; y < h; y++) {
			for (unsigned x = 0; x < w; x++) {
				const uint32_t got = px[y * w + x], want = mb_code(x, y);
				unsigned ox, oy;

				if (got == want) {
					continue;
				}
				if (mb_step(got, want)) {
					(*near)++;
					continue;
				}
				others += mb_pixel(got, w, h, &ox, &oy);
				lines += !rows[y];
				rows[y] = 1;
				if (wrong++ == 0) {
					double g[3], v[3];

					ui_rg11b10(got, g);
					ui_rg11b10(want, v);
					first = [NSString stringWithFormat:@"(%u,%u): R G B %.6g %.6g %.6g, not %.6g %.6g %.6g -- %@", x,
					    y, g[0], g[1], g[2], v[0], v[1], v[2], mb_whose(got, w, h)];
				}
			}
		}
		if (wrong == 0) {
			return nil;
		}
		return [NSString stringWithFormat:@"rows %@ wrong (%u rows, %u pixels, %u of them another pixel's colour); the "
		    "first %@", mm_rows(rows, h), lines, wrong, others, first];
	}
}

static void
test_metal_msaa_bins(MetalTest *t)
{
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kMsaaBinsSource, &cache);
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	id<MTLRenderPipelineState> pipe;
	id<MTLCommandQueue> queue;
	NSError *error = nil;
	unsigned near = 0;
	BOOL hung = NO;

	if (lib == nil) {
		return;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples"];
		return;
	}
	p.label = @"mb_f";
	p.vertexFunction = [lib newFunctionWithName:@"mb_v"];
	p.fragmentFunction = [lib newFunctionWithName:@"mb_f"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
	p.rasterSampleCount = 4;
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		[t fail:@"no function %s", p.vertexFunction == nil ? "mb_v" : "mb_f"];
		return;
	}
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the 4x RG11B10Float pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned i = 0; i < MB_SIZES && !hung; i++) {
		const unsigned w = kMbSizes[i][0], h = kMbSizes[i][1];
		NSString *size = [NSString stringWithFormat:@"%ux%u%s", w, h, i + 1 == MB_SIZES ? " (the control)" : ""];
		NSString *wrong = mb_size(queue, pipe, w, h, &near, &hung);

		if (wrong == nil) {
			[good addObject:size];
		} else {
			[bad addObject:[NSString stringWithFormat:@"%@: %@%@", size, wrong, hung && i + 1 < MB_SIZES ?
			    @" (the sizes after it were not run)" : @""]];
		}
	}
	if (near != 0) {
		[t note:@"%u pixels a step off in a channel, counted right: rounding, not a block out of place", near];
	}
	if (bad.count != 0) {
		[t fail:@"%@%@ (on the K40 port: freedreno lets a bin fill the whole GMEM -- 5x5 bins of 192x384 at 886x1918, "
		    "3x7 of 288x256 at 779x1688, 1,179,648 bytes each; 673x1458's 4x4 of 192x368 stop short -- and a bin's "
		    "last 48 KB lie under the CCU's colour cache, which the 2D engine's resolve of RG11B10Float writes "
		    "through: the last rows of every bin; fd6-gmem-ccu.patch ends the bins where the cache begins, on by "
		    "default; boot-arg metal_gmem_ccu=0 takes it away)", [bad componentsJoinedByString:@"; "], good.count != 0 ?
		    [NSString stringWithFormat:@" (right: %@)", [good componentsJoinedByString:@", "]] : @""];
		return;
	}
	[t pass:@"the game's 4x RG11B10Float colour-only pass (cleared, one draw over the whole target, MultisampleResolve "
	    "into a one-sample RG11B10Float) right in every pixel at %@: no block out of place at a bin's edge", [good
	    componentsJoinedByString:@", "]];
}

/*
 * metal.compute.skinning.frame (1.8 (47); opt-in, systemcheck://metal/skinning): the skinning kernel in Yamanote Rush's
 * frame, built up a step at a time until the GPU hangs. The game's hung command buffer (12-22): the skinning dispatch
 * first, then ~320 draws (150-185 of them YR/Toon; one the skinned hand, from the kernel's output), a pass that only
 * clears, and the 4x RG11B10Float + Depth32Float_Stencil8 passes metal.msaa.memory draws; it hung the first time the
 * pipeline was used, after the game had been drawing a while, and every frame after. The steps, each kernel a compile
 * of its own (its count read from another word of buffer 1: new code each time, as the game's was new):
 *   (a) the kernel alone, read back;
 *   (b) the kernel and the picture drawn from its output, one command buffer;
 *   (c) the game's frame in one command buffer: the dispatch; a pass that only clears (443x959 RG11B10Float);
 *       metal.msaa.memory's passes with the game's store actions, pass 1 with 300 draws of perf_toon (metal.perf.toon's
 *       shader: 32 samples and 25 derivative pairs a pixel) behind its picture and the skinned quads over its top-left
 *       64x64;
 *   (d) SKIN_FRAMES frames of (c) without the kernel, and only then a kernel made and three frames of (c) with it.
 * Each command buffer waited for 10 s at most: the first that does not complete ends the case, which FAILs saying the
 * step that hung and the steps before it. Not in Run: a GPU that hangs may stay hung until the phone restarts.
 */
enum { SKIN_FRAMES = 30 };
static BOOL g_skinning_frame;           /* systemcheck://metal/skinning's run: metal.compute.skinning.frame runs */

/* a compile of k_skin that reads the count from word `at` of buffer 1 (nil, and why, when refused) */
static id<MTLComputePipelineState>
skin_kernel(unsigned at, NSString **problem)
{
	MTLCompileOptions *o = [MTLCompileOptions new];
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLComputePipelineState> kernel = nil;

	o.preprocessorMacros = @{ @"SKIN_COUNT_AT" : @(at) };
	if ((lib = [g_device newLibraryWithSource:kSkinSource options:o error:&error]) != nil) {
		kernel = [g_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k_skin"] error:&error];
	}
	if (kernel == nil) {
		*problem = [NSString stringWithFormat:@"the kernel (count at word %u) was refused: %@", at,
		    error.localizedDescription ?: @"nil, no error"];
	}
	return kernel;
}

static void
test_metal_compute_skinning_frame(MetalTest *t)
{
	enum { N = 1000, QUADS = N / 6 };
	static const char *const steps[4] = { "(a) the kernel alone", "(b) the kernel and a draw from its output",
	    "(c) the game's frame", "(d) the game's frame after 30 frames without the kernel" };
	static unsigned char px[SKIN_SIDE * SKIN_SIDE * 4];
	const uint32_t counts[4] = { N, N, N, N };
	const float squeeze = (float)MM_RAMP_ROWS / PERF_H;
	NSMutableArray<NSString *> *said = [NSMutableArray array];
	NSString *problem = nil;
	MsaaMemoryKit *k;
	id<MTLLibrary> perf, lib;
	NSError *error = nil;
	BOOL wrongAny = NO;
	unsigned step = 0;

	if (!g_skinning_frame) {
		[t skip:@"opt-in (a GPU that hangs may stay hung until the phone restarts): systemcheck://metal/skinning"];
		return;
	}
	if ((k = mm_kit(t)) == nil || (perf = perf_library(t)) == nil) {
		return;
	}
	if ((lib = [g_device newLibraryWithSource:kSkinSource options:nil error:&error]) == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	id<MTLRenderPipelineState> toon = perf_pipeline(perf, @"perf_toon", YES, &problem);
	NSArray<id<MTLTexture>> *inputs = toon != nil ? toon_inputs(queue, &problem) : nil;
	id<MTLSamplerState> sampler = toon_sampler();
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float
	    width:UI_COPY_W height:UI_COPY_H mipmapped:NO];
	id<MTLRenderPipelineState> flat = nil, skinned = nil;
	id<MTLDepthStencilState> over = [g_device newDepthStencilStateWithDescriptor:dd];
	id<MTLBuffer> src = [g_device newBufferWithLength:N * 24 options:MTLResourceStorageModeShared];
	id<MTLBuffer> skin = [g_device newBufferWithLength:N * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> words = [g_device newBufferWithBytes:counts length:sizeof(counts)
	    options:MTLResourceStorageModeShared];
	id<MTLBuffer> bones = [g_device newBufferWithBytes:kSkinBones length:sizeof(kSkinBones)
	    options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [g_device newBufferWithLength:(N + SKIN_ROOM) * 24 options:MTLResourceStorageModeShared];
	id<MTLTexture> cleared, picture;

	if (inputs == nil) {
		[t fail:@"%@", problem];
		return;
	}
	vd.attributes[0].format = MTLVertexFormatFloat3;
	vd.attributes[0].offset = 0;
	vd.attributes[0].bufferIndex = 0;
	vd.attributes[1].format = MTLVertexFormatFloat3;
	vd.attributes[1].offset = 12;
	vd.attributes[1].bufferIndex = 0;
	vd.layouts[0].stride = 24;
	p.vertexFunction = [lib newFunctionWithName:@"v_skinned"];
	p.fragmentFunction = [lib newFunctionWithName:@"f_skinned"];
	p.vertexDescriptor = vd;
	p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	flat = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	p.label = @"skinned hand";
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.rasterSampleCount = 4;
	skinned = flat != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
	td.storageMode = MTLStorageModePrivate;
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	cleared = [g_device newTextureWithDescriptor:td];
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:SKIN_SIDE
	    height:SKIN_SIDE mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	picture = [g_device newTextureWithDescriptor:td];
	if (skinned == nil) {
		[t fail:@"a pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	if (over == nil || src == nil || skin == nil || words == nil || bones == nil || out == nil || cleared == nil ||
	    picture == nil || !mm_targets(k, 0)) {
		[t fail:@"a buffer, texture or state was not made"];
		return;
	}
	skin_fill(N, src.contents, skin.contents);

	/* the dispatch as Unity encodes it; the frame (the dispatch first when there is a kernel) */
	void (^dispatchSkin)(id<MTLCommandBuffer>, id<MTLComputePipelineState>) = ^(id<MTLCommandBuffer> b,
	    id<MTLComputePipelineState> kernel) {
		id<MTLComputeCommandEncoder> c = [b computeCommandEncoder];

		c.label = @"Internal-Skinning.main";
		[c setComputePipelineState:kernel];
		[c setBuffer:out offset:0 atIndex:0];
		[c setBuffer:words offset:0 atIndex:1];
		[c setBuffer:src offset:0 atIndex:2];
		[c setBuffer:skin offset:0 atIndex:3];
		[c setBuffer:bones offset:0 atIndex:4];
		[c dispatchThreadgroups:MTLSizeMake((N + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c endEncoding];
	};
	id<MTLCommandBuffer> (^frame)(id<MTLComputePipelineState>) = ^id<MTLCommandBuffer>(
	    id<MTLComputePipelineState> kernel) {
		id<MTLCommandBuffer> b = [queue commandBuffer];
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];

		b.label = @"metal.compute.skinning.frame";
		if (kernel != nil) {
			dispatchSkin(b, kernel);
		}
		d.colorAttachments[0].texture = cleared;
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		d.colorAttachments[0].storeAction = MTLStoreActionStore;
		[[b renderCommandEncoderWithDescriptor:d] endEncoding];
		mm_encode(k, b, 0, NO, ^(id<MTLRenderCommandEncoder> e, BOOL after) {
			if (!after) {
				/* 300 toon draws, the tiles three times over, in front each time and all behind the picture */
				[e setRenderPipelineState:toon];
				[e setDepthStencilState:k->write];
				for (NSUInteger i = 0; i < inputs.count; i++) {
					[e setFragmentTexture:inputs[i] atIndex:i];
				}
				[e setFragmentSamplerState:sampler atIndex:0];
				for (unsigned lap = 0; lap < 3; lap++) {
					for (unsigned tile = 0; tile < PERF_DRAWS; tile++) {
						float r[8], c[4];

						perf_rect(tile, r);
						r[1] = 1 - (1 - r[1]) * squeeze;
						r[3] = 1 - (1 - r[3]) * squeeze;
						r[4] = 0.9f - 0.1f * (float)lap - 0.0008f * (float)tile;
						toon_tint(tile, c);
						[e setVertexBytes:r length:sizeof(r) atIndex:0];
						[e setFragmentBytes:c length:sizeof(c) atIndex:1];
						[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
					}
				}
			} else if (kernel != nil) {
				MTLViewport v = { 0, 0, SKIN_SIDE, SKIN_SIDE, 0, 1 };

				[e setViewport:v];
				[e setRenderPipelineState:skinned];
				[e setDepthStencilState:over];
				[e setVertexBuffer:out offset:0 atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:QUADS * 6];
			}
		});
		return b;
	};
	/* the frame's four resolves against the picture, the skinned quads in pass 1's (nil: right) */
	NSString *(^frameWrong)(void) = ^NSString *(void) {
		NSMutableArray<NSString *> *parts = [NSMutableArray array];
		unsigned loose;

		for (unsigned r = 0; r < 4; r++) {
			NSString *s = mm_check(k, r, 0, NO, r == 0 ? QUADS : 0, &loose);

			if (s != nil) {
				[parts addObject:[NSString stringWithFormat:@"%@ %@", kMmResolves[r], s]];
			}
		}
		return parts.count != 0 ? [parts componentsJoinedByString:@"; "] : nil;
	};

	for (step = 0; step < 4; step++) {
		@autoreleasepool {
			NSString *wrong = nil, *first = nil;
			id<MTLComputePipelineState> kernel = nil;
			id<MTLCommandBuffer> b;
			BOOL hung = NO;

			if (step < 3 && (kernel = skin_kernel(step, &problem)) == nil) {
				[said addObject:[NSString stringWithFormat:@"%s: %@", steps[step], problem]];
				wrongAny = YES;
				continue;
			}
			memset(out.contents, step == 0 ? SKIN_FILL : 0, N * 24);
			memset((unsigned char *)out.contents + N * 24, SKIN_FILL, SKIN_ROOM * 24);
			if (step == 0) {
				b = [queue commandBuffer];
				b.label = @"metal.compute.skinning.frame";
				dispatchSkin(b, kernel);
			} else if (step == 1) {
				MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
				id<MTLRenderCommandEncoder> e;

				b = [queue commandBuffer];
				b.label = @"metal.compute.skinning.frame";
				dispatchSkin(b, kernel);
				d.colorAttachments[0].texture = picture;
				d.colorAttachments[0].loadAction = MTLLoadActionClear;
				d.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.25, 0.25, 1);
				d.colorAttachments[0].storeAction = MTLStoreActionStore;
				e = [b renderCommandEncoderWithDescriptor:d];
				[e setRenderPipelineState:flat];
				[e setVertexBuffer:out offset:0 atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:QUADS * 6];
				[e endEncoding];
			} else if (step == 2) {
				b = frame(kernel);
			} else {
				/* the frames without the kernel; only then the kernel, and three frames with it */
				problem = nil;
				for (unsigned n = 0; n < SKIN_FRAMES && !hung; n++) {
					@autoreleasepool {
						if (!finish_within(@[ frame(nil) ], 10, &hung, &problem)) {
							problem = [NSString stringWithFormat:@"frame %u of %u without the kernel: %@", n + 1,
							    SKIN_FRAMES, problem];
							break;
						}
						problem = nil;
					}
				}
				if (problem == nil && (kernel = skin_kernel(3, &problem)) != nil) {
					for (unsigned n = 0; n < 2 && !hung; n++) {
						if (!finish_within(@[ frame(kernel) ], 10, &hung, &problem)) {
							problem = [NSString stringWithFormat:@"frame %u with the kernel: %@", n + 1, problem];
						}
					}
				}
				if (problem != nil) {
					[said addObject:[NSString stringWithFormat:@"%s: %@%@", steps[step], hung ? @"HUNG -- " : @"",
					    problem]];
					wrongAny = YES;
					break;
				}
				b = frame(kernel);
			}
			if (!finish_within(@[ b ], 10, &hung, &problem)) {
				[said addObject:[NSString stringWithFormat:@"%s: %@%@", steps[step], hung ? @"HUNG -- " : @"",
				    problem]];
				wrongAny = YES;
				if (hung) {
					break;
				}
				continue;
			}
			if (step == 0) {
				const float *o = out.contents;
				unsigned bad = 0;

				for (unsigned v = 0; v < N; v++) {
					float want[6];

					skin_vertex(v, want);
					for (unsigned c = 0; c < 6; c++) {
						if (!(fabsf(o[v * 6 + c] - want[c]) <= 1e-5f)) {
							if (bad++ == 0) {
								first = [NSString stringWithFormat:@"vertex %u word %u: %g, not %g", v, c, o[v * 6 + c],
								    want[c]];
							}
							break;
						}
					}
				}
				if (bad != 0) {
					wrong = [NSString stringWithFormat:@"%u of %u vertices wrong, the first %@", bad, N, first];
				}
			} else if (step == 1) {
				unsigned drawn = 0, bad;

				[picture getBytes:px bytesPerRow:SKIN_SIDE * 4 fromRegion:MTLRegionMake2D(0, 0, SKIN_SIDE,
				    SKIN_SIDE) mipmapLevel:0];
				if ((bad = skin_check(px, QUADS, &drawn, &first)) != 0) {
					wrong = [NSString stringWithFormat:@"%u of %u cells wrong%@, the first %@", bad,
					    SKIN_CELLS * SKIN_CELLS, drawn == 0 ? @" (nothing drawn)" : @"", first];
				}
			} else {
				wrong = frameWrong();
			}
			if (wrong != nil) {
				wrongAny = YES;
			}
			[said addObject:[NSString stringWithFormat:@"%s: %@", steps[step], wrong != nil ? [@"completed, wrong: "
			    stringByAppendingString:wrong] : @"completed, right"]];
		}
	}
	for (unsigned rest = step + 1; rest < 4; rest++) {
		[said addObject:[NSString stringWithFormat:@"not run: %s", steps[rest]]];
	}
	if (wrongAny) {
		[t fail:@"%@", [said componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"every step completed and right, no hang: %@", [said componentsJoinedByString:@"; "]];
}

#pragma mark build 57: Yamanote Rush's rain -- a 4x pass resolved in the tiles, loaded by the next pass

/*
 * metal.msaa.reload (1.8 (57)): Yamanote Rush's rain -- a 4x pass resolved in the tiles, loaded by the next pass. A
 * frame of the game at 673x1458, from its draw list: pass 4 clears a 4x RG11B10Float colour M, makes about 200 opaque
 * draws and stores M MultisampleResolve into a one-sample RG11B10Float R, with a 4x Depth32Float_Stencil8 stored;
 * pass 6 loads M, draws the sky (depth-tested) and resolves into R again; pass 10, in rain only, loads M, adds a
 * reflection over the whole target (One/One), alpha-blends the rain and resolves into R again. The K40 port's driver
 * resolves a 4x pass whose colour is stored MultisampleResolve, and not loaded, inside the GPU's tile memory, and that
 * road writes only R, never M's samples: passes 6 and 10 load the samples the frame before left, its added reflection
 * in them, and every frame adds another, up to inf and NaN -- black blots with white bloom edges in the rain. Metal
 * leaves the samples undefined after a store that only resolves (MultisampleResolve, not StoreAndMultisampleResolve),
 * but Unity on this device relies on them being kept, as an immediate-mode GPU keeps them and as the port's driver's
 * own rule has it (colour attachments are always stored); so here a pass that loads M must find what the pass before
 * drew into it.
 *
 * MR_FRAMES frames on one set of targets at the game's size (M and the depth 4x, R one sample), each one command
 * buffer committed and waited for:
 *   pass A: M cleared to the frame's C; a quad over the left half on whole pixels (x < MR_EDGE) in the frame's Q,
 *           depth Less and written; M stored MultisampleResolve into R, the depth and stencil stored;
 *   pass B: M, the depth and stencil loaded; in the game's way one triangle over the whole target adds (0, 0.125, 0)
 *           (One/One, its depth test Always: only the colour decides), in the other way no draw at all; M stored
 *           MultisampleResolve into R again;
 *   R copied out by a blit, every pixel against Q + (0, 0.125, 0) on the left and C + (0, 0.125, 0) on the right
 *   (without the green where pass B draws nothing), exactly: every value is exact in RG11B10Float and the samples of a
 *   pixel alike, so that a resolve copied back into the samples is exact too.
 * Every frame has a C and a Q of its own; the last C (0.25, 0.5, 0.75) and Q (1, 0, 0) want (1, 0.125, 0) on the left
 * and (0.25, 0.625, 0.75) on the right. A wrong pixel is named (mr_whose): pass A's colour without the green (pass B's
 * draw or its resolve lost); an older frame's C or Q, or zero, plus the green as many times as pass B added it
 * (samples pass A did not write, the green piling up a frame at a time as the game's reflection does); none of them
 * (memory from before the case). On the port, metal_tile_unresolve (the fix, on by default since 2026-12-23;
 * metal_tile_unresolve=0 brings back the old road) copies the resolve back into every sample before a pass loads them.
 */
static NSString *const kMsaaReloadSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.msaa.reload: vertices given in clip space, one colour ---- */\n"
"vertex float4 mr_v(uint v [[vertex_id]], constant float4 *p [[buffer(0)]])\n"
"{\n"
"    return p[v];\n"
"}\n"
"fragment float4 mr_f(constant float4 &c [[buffer(0)]])\n"
"{\n"
"    return c;\n"
"}\n";

/* the frames; the quad's right edge in pixels (the left half: x < MR_EDGE); the most times mr_whose takes a wrong
   pixel's green for pass B's, added up */
enum { MR_FRAMES = 4, MR_EDGE = PERF_W / 2, MR_PILE = 64 };
#define MR_GREEN        0.125f  /* what pass B adds to green */

/* each frame's clear (C) and quad (Q): every value, and every value plus MR_GREEN up to MR_PILE times, exact in
   RG11B10Float; no two of them (nor zero) alike in red and blue, so that a wrong pixel's red and blue say whose colour
   it holds and its green how many times the green was added to it */
static const float kMrClear[MR_FRAMES][3] = {
	{ 0.0625f, 0.25f, 0.5f }, { 0.375f, 0, 1 }, { 0.125f, 0.5f, 0.375f }, { 0.25f, 0.5f, 0.75f },
};
static const float kMrQuad[MR_FRAMES][3] = {
	{ 0.5f, 0.75f, 0.0625f }, { 0.75f, 0.25f, 0.25f }, { 1.5f, 0, 1.25f }, { 1, 0, 0 },
};

/* an RG11B10Float word's red, green and blue */
static void
mr_rgb(uint32_t word, float rgb[3])
{
	rgb[0] = small_float(word & 0x7ff, 6);
	rgb[1] = small_float((word >> 11) & 0x7ff, 6);
	rgb[2] = small_float(word >> 22, 5);
}

/*
 * What a wrong colour of frame f (from 0), in half `side` (0 the quad's, 1 the clear's), holds: a colour of this frame
 * or an older one, or zero, plus MR_GREEN n times -- red and blue tell the colour, green the n -- or none of them.
 */
static NSString *
mr_whose(const float got[3], unsigned f, unsigned side)
{
	static const float zero[3] = { 0, 0, 0 };

	if (!isfinite(got[0]) || !isfinite(got[1]) || !isfinite(got[2])) {
		return @"inf or NaN";
	}
	/* this frame's colours first, then the older frames', then zero */
	for (int j = (int)f; j >= -1; j--) {
		for (unsigned s = 0; s < (j >= 0 ? 2u : 1u); s++) {
			const float *c = j < 0 ? zero : s == 0 ? kMrQuad[j] : kMrClear[j];
			const float steps = (got[1] - c[1]) / MR_GREEN;
			NSString *times;
			unsigned n;

			if (got[0] != c[0] || got[2] != c[2] || !(steps >= 0 && steps <= (float)MR_PILE) || steps != floorf(steps)) {
				continue;
			}
			n = (unsigned)steps;
			times = n == 0 ? @"" : n == 1 ? @" plus the green once" :
			    [NSString stringWithFormat:@" plus the green %u times", n];
			if (j < 0) {
				return n == 0 ? @"zero, as new memory is" : [NSString stringWithFormat:@"zero%@: samples pass A never "
				    "wrote%s", times, n > 1 ? ", the green piling up a frame at a time" : ""];
			}
			if (j == (int)f && s == side) {
				return n == 0 ? @"pass A's colour without pass B's green" :
				    [NSString stringWithFormat:@"pass A's colour%@", times];
			}
			if (j == (int)f) {
				return [NSString stringWithFormat:@"this frame's %s%@: the other half's colour", s == 0 ? "quad" :
				    "clear", times];
			}
			return [NSString stringWithFormat:@"frame %d's %s%@: samples an older frame left", j + 1, s == 0 ? "quad" :
			    "clear", times];
		}
	}
	return @"none of this case's colours";
}

/*
 * Frame f's R (PERF_W x PERF_H words, rows from the top) against Q left of MR_EDGE and C from it on, each plus the
 * green where pass B draws, exactly: nil when every pixel is right; else how many are wrong in each half and the
 * first wrong pixel's colour -- with `detail` also what it should be and what it holds, and the other half's first
 * where that holds something else.
 */
static NSString *
mr_check(const uint32_t *px, unsigned f, BOOL draw, BOOL detail)
{
	const float green = draw ? MR_GREEN : 0;
	const float want[2][3] = {
		{ kMrQuad[f][0], kMrQuad[f][1] + green, kMrQuad[f][2] },
		{ kMrClear[f][0], kMrClear[f][1] + green, kMrClear[f][2] },
	};
	const unsigned all[2] = { MR_EDGE * PERF_H, (PERF_W - MR_EDGE) * PERF_H };
	unsigned wrong[2] = { 0, 0 }, first[2] = { 0, 0 }, h, o;
	uint32_t right[2] = { 0, 0 };
	BOOL known[2] = { NO, NO };
	float got[2][3];
	NSMutableString *text;

	for (unsigned y = 0; y < PERF_H; y++) {
		for (unsigned x = 0; x < PERF_W; x++) {
			const unsigned s = x < MR_EDGE ? 0 : 1, at = y * PERF_W + x;
			float rgb[3];

			/* (a word found right once is right again, not decoded) */
			if (known[s] && px[at] == right[s]) {
				continue;
			}
			mr_rgb(px[at], rgb);
			if (rgb[0] == want[s][0] && rgb[1] == want[s][1] && rgb[2] == want[s][2]) {
				right[s] = px[at];
				known[s] = YES;
				continue;
			}
			if (wrong[s]++ == 0) {
				first[s] = at;
			}
		}
	}
	if (wrong[0] + wrong[1] == 0) {
		return nil;
	}
	/* h: the half of the first wrong pixel (rows from the top, each from the left); o: the other */
	h = wrong[0] != 0 && (wrong[1] == 0 || first[0] < first[1]) ? 0 : 1;
	o = 1 - h;
	for (unsigned s = 0; s < 2; s++) {
		if (wrong[s] != 0) {
			mr_rgb(px[first[s]], got[s]);
		}
	}
	text = [NSMutableString stringWithFormat:@"frame %u: %u of %u pixels wrong on the left (the quad), %u of %u on the "
	    "right (the clear); the first (%u,%u) R G B %.6g %.6g %.6g", f + 1, wrong[0], all[0], wrong[1], all[1],
	    first[h] % PERF_W, first[h] / PERF_W, got[h][0], got[h][1], got[h][2]];
	if (detail) {
		NSString *whose = mr_whose(got[h], f, h), *other = wrong[o] != 0 ? mr_whose(got[o], f, o) : nil;

		[text appendFormat:@", not %.6g %.6g %.6g -- %@", want[h][0], want[h][1], want[h][2], whose];
		if (other != nil && ![other isEqualToString:whose]) {
			[text appendFormat:@"; the %s half's first (%u,%u) R G B %.6g %.6g %.6g, not %.6g %.6g %.6g -- %@",
			    o == 0 ? "left" : "right", first[o] % PERF_W, first[o] / PERF_W, got[o][0], got[o][1], got[o][2],
			    want[o][0], want[o][1], want[o][2], other];
		}
	}
	return text;
}

/*
 * One way of metal.msaa.reload: M, R and the depth made, then MR_FRAMES frames on them, each one command buffer -- pass
 * A, pass B (with its draw, or none), R copied out by a blit -- committed and waited for, and checked (mr_check; in
 * detail the first wrong frame and the last). nil when every frame was right; else each wrong frame's text. All it
 * made is let go before it returns.
 */
static NSString *
mr_way(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> opaque, id<MTLRenderPipelineState> additive,
    id<MTLDepthStencilState> written, id<MTLDepthStencilState> always, BOOL draw)
{
	@autoreleasepool {
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float
		    width:PERF_W height:PERF_H mipmapped:NO];
		id<MTLBuffer> back = [g_device newBufferWithLength:PERF_W * PERF_H * 4 options:MTLResourceStorageModeShared];
		NSMutableArray<NSString *> *frames = [NSMutableArray array];
		id<MTLTexture> samples, resolve, depth;
		/* pass A's quad: the left half, from pixel 0 to MR_EDGE (whole pixels: the samples of a pixel all in or all
		   out), a strip at depth 0.5; pass B's triangle: the whole target, with no edge inside it to cover twice */
		const float edge = (float)(2.0 * (double)MR_EDGE / PERF_W - 1);
		const float quad[4][4] = {
			{ -1, -1, 0.5f, 1 }, { edge, -1, 0.5f, 1 }, { -1, 1, 0.5f, 1 }, { edge, 1, 0.5f, 1 },
		};
		const float full[3][4] = { { -1, -1, 0, 1 }, { 3, -1, 0, 1 }, { -1, 3, 0, 1 } };
		const float add[4] = { 0, MR_GREEN, 0, 0 };

		d.storageMode = MTLStorageModePrivate;
		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		resolve = [g_device newTextureWithDescriptor:d];
		d.textureType = MTLTextureType2DMultisample;
		d.sampleCount = 4;
		d.usage = MTLTextureUsageRenderTarget;
		samples = [g_device newTextureWithDescriptor:d];
		d.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
		depth = [g_device newTextureWithDescriptor:d];
		if (samples == nil || resolve == nil || depth == nil || back == nil) {
			return [NSString stringWithFormat:@"the %ux%u targets or the buffer were not made", PERF_W, PERF_H];
		}
		for (unsigned f = 0; f < MR_FRAMES; f++) {
			MTLRenderPassDescriptor *passA = [MTLRenderPassDescriptor renderPassDescriptor];
			MTLRenderPassDescriptor *passB = [MTLRenderPassDescriptor renderPassDescriptor];
			const float q[4] = { kMrQuad[f][0], kMrQuad[f][1], kMrQuad[f][2], 1 };
			id<MTLCommandBuffer> b = [queue commandBuffer];
			id<MTLRenderCommandEncoder> e;
			id<MTLBlitCommandEncoder> blit;
			NSString *problem = nil, *wrong;

			/* pass A, the game's pass 4: cleared, drawn, resolved (in the tiles, on the port), depth and stencil
			   stored */
			passA.colorAttachments[0].texture = samples;
			passA.colorAttachments[0].resolveTexture = resolve;
			passA.colorAttachments[0].loadAction = MTLLoadActionClear;
			passA.colorAttachments[0].clearColor = MTLClearColorMake(kMrClear[f][0], kMrClear[f][1], kMrClear[f][2], 1);
			passA.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
			passA.depthAttachment.texture = depth;
			passA.depthAttachment.loadAction = MTLLoadActionClear;
			passA.depthAttachment.clearDepth = 1.0;
			passA.depthAttachment.storeAction = MTLStoreActionStore;
			passA.stencilAttachment.texture = depth;
			passA.stencilAttachment.loadAction = MTLLoadActionClear;
			passA.stencilAttachment.clearStencil = 0;
			passA.stencilAttachment.storeAction = MTLStoreActionStore;
			/* pass B, the game's pass 6 or 10: all of it loaded, resolved again */
			passB.colorAttachments[0].texture = samples;
			passB.colorAttachments[0].resolveTexture = resolve;
			passB.colorAttachments[0].loadAction = MTLLoadActionLoad;
			passB.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
			passB.depthAttachment.texture = depth;
			passB.depthAttachment.loadAction = MTLLoadActionLoad;
			passB.depthAttachment.storeAction = MTLStoreActionStore;
			passB.stencilAttachment.texture = depth;
			passB.stencilAttachment.loadAction = MTLLoadActionLoad;
			passB.stencilAttachment.storeAction = MTLStoreActionStore;
			b.label = @"metal.msaa.reload";
			e = [b renderCommandEncoderWithDescriptor:passA];
			e.label = @"pass A: cleared, the quad, MultisampleResolve";
			[e setRenderPipelineState:opaque];
			[e setDepthStencilState:written];
			[e setVertexBytes:quad length:sizeof(quad) atIndex:0];
			[e setFragmentBytes:q length:sizeof(q) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
			[e endEncoding];
			e = [b renderCommandEncoderWithDescriptor:passB];
			e.label = draw ? @"pass B: loaded, the green added, MultisampleResolve" :
			    @"pass B: loaded, no draw, MultisampleResolve";
			if (draw) {
				[e setRenderPipelineState:additive];
				[e setDepthStencilState:always];
				[e setVertexBytes:full length:sizeof(full) atIndex:0];
				[e setFragmentBytes:add length:sizeof(add) atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			}
			[e endEncoding];
			blit = [b blitCommandEncoder];
			[blit copyFromTexture:resolve sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
			    sourceSize:MTLSizeMake(PERF_W, PERF_H, 1) toBuffer:back destinationOffset:0
			    destinationBytesPerRow:PERF_W * 4 destinationBytesPerImage:PERF_W * PERF_H * 4];
			[blit endEncoding];
			if (!finish(b, &problem)) {
				[frames addObject:[NSString stringWithFormat:@"frame %u: %@", f + 1, problem]];
				break;
			}
			if ((wrong = mr_check(back.contents, f, draw, frames.count == 0 || f + 1 == MR_FRAMES)) != nil) {
				[frames addObject:wrong];
			}
		}
		return frames.count != 0 ? [frames componentsJoinedByString:@"; "] : nil;
	}
}

static void
test_metal_msaa_reload(MetalTest *t)
{
	static id<MTLLibrary> cache;
	static const struct { const char *name; BOOL draw; } ways[] = {
		{ "the game's way (pass B adds (0, 0.125, 0), One/One)", YES },
		{ "pass B with no draw (loaded, then resolved)", NO },
	};
	id<MTLLibrary> lib = gate_library(t, kMsaaReloadSource, &cache);
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	id<MTLRenderPipelineState> opaque, additive;
	id<MTLDepthStencilState> written, always;
	id<MTLCommandQueue> queue;
	NSError *error = nil;

	if (lib == nil) {
		return;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples"];
		return;
	}
	p.label = @"mr_f";
	p.vertexFunction = [lib newFunctionWithName:@"mr_v"];
	p.fragmentFunction = [lib newFunctionWithName:@"mr_f"];
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
	p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
	p.rasterSampleCount = 4;
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		[t fail:@"no function %s", p.vertexFunction == nil ? "mr_v" : "mr_f"];
		return;
	}
	opaque = [g_device newRenderPipelineStateWithDescriptor:p error:&error];
	/* pass B's: added (One/One), as the game's reflection is */
	p.label = @"mr_f One/One";
	p.colorAttachments[0].blendingEnabled = YES;
	p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
	p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
	additive = opaque != nil ? [g_device newRenderPipelineStateWithDescriptor:p error:&error] : nil;
	if (additive == nil) {
		[t fail:@"the 4x RG11B10Float pipeline%s was refused: %@", opaque != nil ? " with One/One" : "",
		    error.localizedDescription ?: @"nil, no error"];
		return;
	}
	dd.depthCompareFunction = MTLCompareFunctionLess;
	dd.depthWriteEnabled = YES;
	written = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.depthWriteEnabled = NO;
	always = [g_device newDepthStencilStateWithDescriptor:dd];
	if (written == nil || always == nil) {
		[t fail:@"a depth and stencil state was not made"];
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned w = 0; w < sizeof(ways) / sizeof(ways[0]); w++) {
		NSString *wrong = mr_way(queue, opaque, additive, written, always, ways[w].draw);

		if (wrong == nil) {
			[good addObject:@(ways[w].name)];
		} else {
			[bad addObject:[NSString stringWithFormat:@"%s: %@", ways[w].name, wrong]];
		}
	}
	if (bad.count != 0) {
		[t fail:@"%@%@ (Yamanote Rush's rain on the K40 port: its driver resolves a 4x pass that clears and stores "
		    "MultisampleResolve inside the GPU's tiles, writing the resolve and never the 4x samples, which the next "
		    "pass then loads; Metal leaves those samples undefined, but Unity on this device relies on them being "
		    "kept; its fix, metal_tile_unresolve (on by default since 2026-12-23; metal_tile_unresolve=0 is the old road), "
		    "copies the resolve back into every sample before such a load)",
		    [bad componentsJoinedByString:@"; "], good.count != 0 ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@"; "]] : @""];
		return;
	}
	[t pass:@"Yamanote Rush's rain, a 4x pass resolved in the tiles and loaded by the next: %u frames of a %ux%u 4x "
	    "RG11B10Float pass (with a 4x Depth32Float_Stencil8) cleared, drawn and stored MultisampleResolve, then loaded "
	    "and resolved again; the next pass found what the one before drew, every pixel of every frame right, both "
	    "ways: %@ (the game's last frame (1, 0.125, 0) on the left, (0.25, 0.625, 0.75) on the right)",
	    (unsigned)MR_FRAMES, PERF_W, PERF_H, [good componentsJoinedByString:@"; "]];
}

#pragma mark build 58: a shader with many float literals -- the driver's fixed-size program state

/*
 * metal.consts.many (1.8 (58)): a fragment shader and a compute kernel with CM_LITERALS (1,400) distinct float literals
 * each. The K40 port's Metal driver (Mesa 25.0.7's freedreno a6xx underneath) writes a program's state -- the vertex
 * and the fragment shader's registers and every float immediate the shader compiler, ir3, put in the constant file --
 * into a ring of a fixed 4 KB (1,024 dwords), made at the program's first draw; a compute kernel's state likewise, at
 * its first dispatch. ir3 puts there every literal an instruction cannot hold (a mad holds none), once however often it
 * is used, four to a vec4. The ring cannot grow: past its end the driver took it for a ring that can and died on the
 * address 0x1 (SIGSEGV). System Check 55's stress shader (mesh_big: ~9,000 instructions, ~1,000 distinct literals,
 * ir3's "constlen 260") took the application down at its first draw that way. The port's fix (in its alioth branch since
 * 2026-12-23) sizes those rings for the shader's immediates; on the phone this case passed with it and crashed without it
 * (the compute way first).
 *
 * Why 1,400: 350 vec4 of immediates, 1,400 dwords -- past the ring with nothing else in it -- while the fragment shader
 * stays well under ir3's 512 vec4 for the vertex and fragment shader together, past which it would switch to the
 * variant of constlen 100 that it compiles beside any shader over 100 (that one keeps most literals out of the constant
 * file). On the port its ir3 lines (metal_ir3_stats=1) should name cm_f at about constlen 356 (350 vec4 of literals and
 * a few of its own) and again at 100 (that variant, compiled and not used). A compute kernel's constant file is 256
 * vec4 on this GPU, so cm_k fills it (constlen 256: ~1,000 literals there; ir3 moves the other ~400 into registers, an
 * instruction each) -- ~1,000 dwords of literals and ~35 others in its ring of 1,024, past it if ir3 puts no more than
 * 8 vec4 of its own before the literals (a short kernel's constlen on the port is 4).
 *
 * The shaders (cm_source), generated here: a = 0 -- a pixel's x, or a thread's index, times u.y, read at run time and
 * 0, so that the chain is not one ir3 hoists into its once-a-draw preamble -- then CM_STEPS steps of
 *     a = fma(a, s, float4(L, L, L, L));
 * s read at run time (1), so that nothing folds; four literals a step, no two alike: literal j of a way is an odd
 * numerator over 2^22, 4097..10239 (cm_numerator) -- not a value an instruction could hold inline, nor one exact in
 * half precision -- written out exactly. With s = 1 each component ends as the sum of its 350 literals, exact in
 * float32 whatever the order of the additions, fused or not (every partial sum a multiple of 2^-22 below 1): a literal
 * wrong anywhere shows. cm_f is drawn over 64x64 RGBA32Float (cleared to -1: a pixel never drawn says so), every pixel
 * against the exact sums; cm_k writes CM_THREADS float4 (the buffer filled with -1 first), each checked the same. A
 * driver whose ring is too small takes the application down at the dispatch or the draw: CRASHED, which the next launch
 * marks (the case comes late in a Run, so it hides few others: metal.compute.skinning and the GPU counters, which stay
 * after it -- a GPU hang there has the kernel refuse this application's later work). cm_k runs first, its overflow
 * being the less certain, and the note before each way says which was running.
 */
enum { CM_STEPS = 350, CM_LITERALS = 4 * CM_STEPS, CM_SIZE = 64, CM_THREADS = 256 };
#define CM_DENOMINATOR  4194304.0       /* 2^22: a literal is its numerator over this */

/* literal j (0 .. CM_LITERALS - 1) of way w (0 cm_f's, 1 cm_k's) as its numerator over 2^22: odd, 4097..10239, no two
   of a way alike (j * 1001 % 3072 does not repeat for j below 3072: 1001 and 3072 share no factor) */
static unsigned
cm_numerator(unsigned w, unsigned j)
{
	return 4097u + 2u * ((j * 1001u + w * 1536u) % 3072u);
}

/* way w's steps: CM_STEPS lines "    a = fma(a, s, float4(L, L, L, L));", literal 4i + c in component c of line i, each
   written out exactly (a numerator over 2^22 has 22 decimals) */
static void
cm_chain(NSMutableString *text, unsigned w)
{
	for (unsigned i = 0; i < CM_STEPS; i++) {
		[text appendFormat:@"    a = fma(a, s, float4(%.22ff, %.22ff, %.22ff, %.22ff));\n",
		    cm_numerator(w, 4 * i) / CM_DENOMINATOR, cm_numerator(w, 4 * i + 1) / CM_DENOMINATOR,
		    cm_numerator(w, 4 * i + 2) / CM_DENOMINATOR, cm_numerator(w, 4 * i + 3) / CM_DENOMINATOR];
	}
}

/* the source: cm_v, cm_f (way 0) and cm_k (way 1) */
static NSString *
cm_source(void)
{
	NSMutableString *text = [NSMutableString stringWithString:@
	    "#include <metal_stdlib>\n"
	    "using namespace metal;\n"
	    "\n"
	    "/* ---- metal.consts.many: 1,400 distinct float literals in a fragment shader and in a kernel ---- */\n"
	    "struct CmV {\n"
	    "    float4 pos [[position]];\n"
	    "};\n"
	    "\n"
	    "/* a triangle over the viewport */\n"
	    "vertex CmV cm_v(uint vid [[vertex_id]])\n"
	    "{\n"
	    "    CmV o;\n"
	    "    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0 - 1.0;\n"
	    "    o.pos = float4(p, 0.0, 1.0);\n"
	    "    return o;\n"
	    "}\n"
	    "\n"
	    "/* u.x = 1 (s), u.y = 0: from the pixel's x times 0, the literals added one by one */\n"
	    "fragment float4 cm_f(CmV in [[stage_in]], constant float4 &u [[buffer(0)]])\n"
	    "{\n"
	    "    float4 s = float4(u.x);\n"
	    "    float4 a = float4(in.pos.x * u.y);\n"];

	cm_chain(text, 0);
	[text appendString:@
	    "    return a;\n"
	    "}\n"
	    "\n"
	    "/* u[0].x = 1 (s), u[0].y = 0: from the thread's index times 0, the literals added one by one */\n"
	    "kernel void cm_k(device float4 *out [[buffer(0)]], const device float4 *u [[buffer(1)]],\n"
	    "    uint id [[thread_position_in_grid]])\n"
	    "{\n"
	    "    float4 s = float4(u[0].x);\n"
	    "    float4 a = float4(float(id) * u[0].y);\n"];
	cm_chain(text, 1);
	[text appendString:@
	    "    out[id] = a;\n"
	    "}\n"];
	return text;
}

/* what every value of way w must hold: each component the sum of its literals, exact (below 2^22 over 2^22) */
static void
cm_want(unsigned w, float want[4])
{
	for (unsigned c = 0; c < 4; c++) {
		unsigned sum = 0;

		for (unsigned i = 0; i < CM_STEPS; i++) {
			sum += cm_numerator(w, 4 * i + c);
		}
		want[c] = (float)(sum / CM_DENOMINATOR);
	}
}

static NSString *
cm_f4(const float *v)
{
	return [NSString stringWithFormat:@"%.9g %.9g %.9g %.9g", v[0], v[1], v[2], v[3]];
}

/*
 * n float4 (rows of `width` from the top; 0: a list) against want, exactly: nil when every one is right; else how many
 * are wrong and the first -- where, what it holds, and what that looks like: the -1 put there before (never written),
 * inf or NaN, or how far off it is in steps of 2^-22 (a literal is 4097..10239 of them).
 */
static NSString *
cm_check(const float *got, unsigned n, unsigned width, const float want[4], const char *what)
{
	unsigned wrong = 0, first = 0;
	const float *g;
	NSString *where, *looks;

	for (unsigned i = 0; i < n; i++) {
		g = got + 4 * i;
		if (g[0] != want[0] || g[1] != want[1] || g[2] != want[2] || g[3] != want[3]) {
			if (wrong++ == 0) {
				first = i;
			}
		}
	}
	if (wrong == 0) {
		return nil;
	}
	g = got + 4 * first;
	where = width != 0 ? [NSString stringWithFormat:@"(%u,%u)", first % width, first / width] :
	    [NSString stringWithFormat:@"[%u]", first];
	if (g[0] == -1 && g[1] == -1 && g[2] == -1 && g[3] == -1) {
		looks = @"the -1 put there before: never written";
	} else if (!isfinite(g[0]) || !isfinite(g[1]) || !isfinite(g[2]) || !isfinite(g[3])) {
		looks = @"inf or NaN";
	} else {
		looks = [NSString stringWithFormat:@"off by %+.6g %+.6g %+.6g %+.6g steps of 2^-22 (a literal is 4097..10239 "
		    "of them)", ((double)g[0] - want[0]) * CM_DENOMINATOR, ((double)g[1] - want[1]) * CM_DENOMINATOR,
		    ((double)g[2] - want[2]) * CM_DENOMINATOR, ((double)g[3] - want[3]) * CM_DENOMINATOR];
	}
	return [NSString stringWithFormat:@"%u of %u %s wrong; the first %@ R G B A %@, not %@ -- %@", wrong, n, what,
	    where, cm_f4(g), cm_f4(want), looks];
}

/* the fragment way: cm_f drawn over CM_SIZE x CM_SIZE RGBA32Float cleared to -1, read back; nil when every pixel is
   right */
static NSString *
cm_fragment(id<MTLLibrary> lib, id<MTLCommandQueue> queue)
{
	@autoreleasepool {
		const float u[4] = { 1, 0, 0, 0 };
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
		NSMutableData *px = [NSMutableData dataWithLength:CM_SIZE * CM_SIZE * 16];
		NSString *problem = nil;
		id<MTLRenderPipelineState> pipe = gate_pipe(lib, @"cm_v", @"cm_f", MTLPixelFormatRGBA32Float, &problem);
		id<MTLTexture> target;
		id<MTLCommandBuffer> b;
		id<MTLRenderCommandEncoder> e;
		float want[4];

		if (pipe == nil) {
			return problem;
		}
		target = gate_texture(MTLPixelFormatRGBA32Float, CM_SIZE, CM_SIZE, MTLTextureUsageRenderTarget |
		    MTLTextureUsageShaderRead);
		if (target == nil) {
			return [NSString stringWithFormat:@"no %ux%u RGBA32Float target", CM_SIZE, CM_SIZE];
		}
		pass.colorAttachments[0].texture = target;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].clearColor = MTLClearColorMake(-1, -1, -1, -1);
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		b = [queue commandBuffer];
		b.label = @"metal.consts.many cm_f";
		e = [b renderCommandEncoderWithDescriptor:pass];
		[e setRenderPipelineState:pipe];
		[e setFragmentBytes:u length:sizeof(u) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		if (!finish(b, &problem)) {
			return problem;
		}
		[target getBytes:px.mutableBytes bytesPerRow:CM_SIZE * 16 fromRegion:MTLRegionMake2D(0, 0, CM_SIZE, CM_SIZE)
		    mipmapLevel:0];
		cm_want(0, want);
		return cm_check(px.bytes, CM_SIZE * CM_SIZE, CM_SIZE, want, "pixels");
	}
}

/* the compute way: cm_k over CM_THREADS threads into a buffer filled with -1; nil when every value is right */
static NSString *
cm_compute(id<MTLLibrary> lib, id<MTLCommandQueue> queue)
{
	@autoreleasepool {
		const float u[4] = { 1, 0, 0, 0 };
		NSString *problem = nil;
		id<MTLComputePipelineState> k = gate_kernel(lib, @"cm_k", &problem);
		id<MTLBuffer> out, args;
		id<MTLCommandBuffer> b;
		id<MTLComputeCommandEncoder> e;
		NSUInteger group = 64;
		float want[4], *o;

		if (k == nil) {
			return problem;
		}
		out = [g_device newBufferWithLength:CM_THREADS * 16 options:MTLResourceStorageModeShared];
		args = [g_device newBufferWithBytes:u length:sizeof(u) options:MTLResourceStorageModeShared];
		if (out == nil || args == nil) {
			return @"the buffers were not made";
		}
		o = out.contents;
		for (unsigned i = 0; i < CM_THREADS * 4; i++) {
			o[i] = -1;
		}
		while (group > 1 && group > k.maxTotalThreadsPerThreadgroup) {
			group /= 2;
		}
		b = [queue commandBuffer];
		b.label = @"metal.consts.many cm_k";
		e = [b computeCommandEncoder];
		[e setComputePipelineState:k];
		[e setBuffer:out offset:0 atIndex:0];
		[e setBuffer:args offset:0 atIndex:1];
		[e dispatchThreadgroups:MTLSizeMake(CM_THREADS / group, 1, 1) threadsPerThreadgroup:MTLSizeMake(group, 1, 1)];
		[e endEncoding];
		if (!finish(b, &problem)) {
			return problem;
		}
		cm_want(1, want);
		return cm_check(out.contents, CM_THREADS, 0, want, "values");
	}
}

static void
test_metal_consts_many(MetalTest *t)
{
	static id<MTLLibrary> cache;
	static NSString *source;
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	id<MTLLibrary> lib;
	id<MTLCommandQueue> queue;
	NSString *wrong;
	float want[2][4];

	if (source == nil) {
		source = cm_source();
	}
	if ((lib = gate_library(t, source, &cache)) == nil) {
		return;
	}
	queue = [g_device newCommandQueue];
	cm_want(0, want[0]);
	cm_want(1, want[1]);
	/* (each way said before it runs: where the driver's ring is too small, the last note names the way that took the
	   application down. The kernel first: its ~1,000 dwords of literals overflow such a ring only if ir3 puts no more
	   than 8 vec4 of its own before them, the fragment shader's 1,400 overflow it whatever else is there -- so a crash
	   in the kernel says its ring was too small as well, and one in the fragment shader that the kernel's held) */
	[t note:@"compute way: cm_k, %u distinct float literals, %u threads", (unsigned)CM_LITERALS, CM_THREADS];
	if ((wrong = cm_compute(lib, queue)) == nil) {
		[good addObject:@"the kernel cm_k"];
	} else {
		[bad addObject:[NSString stringWithFormat:@"the kernel cm_k (%u threads): %@", CM_THREADS, wrong]];
	}
	[t note:@"fragment way: cm_f, %u distinct float literals, drawn over %ux%u RGBA32Float", (unsigned)CM_LITERALS,
	    CM_SIZE, CM_SIZE];
	if ((wrong = cm_fragment(lib, queue)) == nil) {
		[good addObject:@"the fragment shader cm_f"];
	} else {
		[bad addObject:[NSString stringWithFormat:@"the fragment shader cm_f (%ux%u RGBA32Float): %@", CM_SIZE, CM_SIZE,
		    wrong]];
	}
	if (bad.count != 0) {
		[t fail:@"%@%@ (%u distinct float literals a shader, each component the exact sum of its %u, want cm_k %@, "
		    "cm_f %@; on the K40 port a kernel's state, and a program's, holds every float immediate ir3 put in the "
		    "constant file, and the fixed 4 KB it had took the application down at the first dispatch or draw, as "
		    "System Check 55's mesh_big did; a wrong value here means the literals reached the shader wrong)",
		    [bad componentsJoinedByString:@"; "], good.count != 0 ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@"; "]] : @"", (unsigned)CM_LITERALS, (unsigned)CM_STEPS, cm_f4(want[1]),
		    cm_f4(want[0])];
		return;
	}
	[t pass:@"%u distinct float literals in a kernel and in a fragment shader, each component the exact sum of its %u: "
	    "all %u values of cm_k %@, every pixel of cm_f over %ux%u RGBA32Float %@ (on the K40 port: the compute and "
	    "program state that hold such a shader's immediates, a fixed 4 KB before the fix, are big enough)",
	    (unsigned)CM_LITERALS, (unsigned)CM_STEPS, CM_THREADS, cm_f4(want[1]), CM_SIZE, CM_SIZE, cm_f4(want[0])];
}

#pragma mark build 60: Maps' satellite view -- its 4x pass at the screen's size, one scene drawn eight ways

/*
 * metal.maps.satellite (1.8 (60); hakios-alioth #11): on the K40 port Apple Maps' satellite view draws its roads as a
 * faint blue-grey veil, with thin straight lines running out from the junctions like the edges of triangle fans, not
 * as solid bands, and has blocky squares that never sharpen; with the port's driver holding every texture to one
 * sample (boot-args metal_max_samples=1 metal_samples_clamp=1) the same view is right. Every 4x and stencil case
 * above passes there -- metal.msaa.stencil, metal.stencil.edges (written for this), metal.msaa.depth.screen,
 * metal.msaa.bins, and metal.features' framebuffer read (at one sample, 64x64) -- so here is Maps' main pass as the
 * driver's log has it:
 *   - a 4x BGRA8Unorm colour at the screen's size (UIScreen's nativeBounds: 1125x2436 on the phone), Private (not
 *     memoryless), loaded DontCare, stored MultisampleResolve into a one-sample BGRA8Unorm; a 4x Depth32Float_Stencil8
 *     of that size, Private, its depth and stencil loaded and stored DontCare; a visibility result buffer. The 4x
 *     textures are made anew about every frame (the driver gives them memory at their first use);
 *   - triangles only; the pass cleared by its first draw, one triangle over the whole target (depth Always and
 *     written; stencil Always, all three operations Replace, read and write masks 0xff, reference 128);
 *   - then stencil states (compare / fail, depth fail, pass / read mask / write mask / references): greater-or-equal /
 *     keep, keep, replace / 0x7f / 0xff / 1, 3, 7, 20; equal / keep, keep, invert / 0xff / 0x03 / 1, 2; equal / keep
 *     / 0x7f / 0 / 6; equal / keep / 0x7f / 0x7f / 1, 2; not-equal / keep / 0xff / 0 / 17; always with masks 0 or
 *     0x7f; front and back faces alike. Some draws sample small RGBA8 textures, nearest and linear;
 *   - blending none, One / OneMinusSourceAlpha, and SourceAlpha / OneMinusSourceAlpha into RGB alone; writes into
 *     alpha alone (no blending) and into nothing;
 *   - 3 of its ~30 pipelines read the colour attachment in that 4x pass ([[color(0)]], iOS's programmable blending).
 *     The alpha-only writes look like a mask written into the colour's alpha for them to read.
 *
 * One scene in those states, its picture worked out here:
 *   1. the clear: the triangle over the whole target, opaque black, Maps' first state, reference 128;
 *   2. the satellite: an MS_TW x MS_TH RGBA8 picture of flat blocks sampled nearest over the whole target, greater-or-
 *      equal / replace / 0x7f / 0xff, reference 1 (every sample's stencil becomes 1), the visibility result Boolean at
 *      offset 0 for this draw;
 *   3. its alpha made 0: the whole target, alpha alone, stencil always with masks 0;
 *   4. the road mask: three concave polygons, each a triangle fan from one of its vertices made a list of triangles,
 *      so that the fan's triangles overlap and wind both ways, as a fan of a concave shape does (and cover some ground
 *      outside the polygon); no culling, no colour written, equal / keep, keep, invert / 0xff / 0x03, reference 1: a
 *      sample's first triangle turns its 1 into 2, every later one fails on the 2 -- every sample any of them covers
 *      ends at 2, once. The roads run the target's height, across many of its bins, in long thin parts;
 *   5. the alpha mask: the same triangles, equal / keep / 0x7f / 0, reference 2, alpha alone, 1 written;
 *   6. the road cover: the whole target, the same test, grey 0.6 at alpha 0.5, SourceAlpha / OneMinusSourceAlpha into
 *      RGB alone;
 *   7. the framebuffer read: the whole target, a fragment function that reads [[color(0)]] and tints it by kMsTint
 *      where its alpha is over 0.5 -- the roads -- and returns the rest as it was; stencil always with masks 0.
 * Want: where a road triangle covers the pixel, the cover over the satellite, tinted, alpha 1; elsewhere the
 * satellite, alpha 0 (each step's result stored as a byte before the next reads it). The resolve (or the one-sample
 * colour) is copied into a shared buffer by a blit and every pixel more than MS_MARGIN pixels from the roads' outline
 * (the edge of what the triangles cover) and from a block's edge is counted, within MS_TOL a channel. The pixels by
 * the fans' inner edges are counted: Maps' lines run along them.
 * Eight ways, each A with one thing changed, each with textures of its own (let go before the next) and its own
 * command buffer, waited for 10 s at most:
 *   A  Maps' pass: the screen's size; 4x Private colour and Depth32Float_Stencil8, DontCare, resolved; the visibility
 *      buffer; step 7;
 *   B  64x64: one bin;
 *   C  the 4x textures memoryless;
 *   D  loads that clear (black, depth 1, stencil 128), the clear draw kept;
 *   E  no visibility buffer;
 *   F  no step 7 (want the cover untinted);
 *   G  one sample: a one-sample colour stored as it is, a one-sample Private Depth32Float_Stencil8 -- the control;
 *   H  Stencil8 and no depth attachment (the same depth states).
 * A wrong way says how many of its counted pixels are wrong, on the roads and off them; the first, what it should be
 * and what it matches (the road untinted, the satellite with no road, ...); the rows, as ranges; and what all the
 * wrong ones hold.
 */
static NSString *const kMapsSatSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"/* ---- metal.maps.satellite: every draw's vertices from buffer 0, in clip space (the first three a triangle over\n"
"   the whole target); uv (0, 0) at the top left, (1, 1) at the bottom right ---- */\n"
"struct MsOut { float4 pos [[position]]; float2 uv; };\n"
"vertex MsOut ms_v(uint v [[vertex_id]], constant float2 *p [[buffer(0)]])\n"
"{\n"
"    MsOut o;\n"
"    o.pos = float4(p[v], 0.5, 1.0);\n"
"    o.uv = float2(p[v].x * 0.5 + 0.5, 0.5 - p[v].y * 0.5);\n"
"    return o;\n"
"}\n"
"fragment float4 ms_flat(constant float4 &c [[buffer(0)]])\n"
"{\n"
"    return c;\n"
"}\n"
"fragment float4 ms_satellite(MsOut in [[stage_in]], texture2d<float> t [[texture(0)]])\n"
"{\n"
"    constexpr sampler s(filter::nearest, address::clamp_to_edge);\n"
"    return t.sample(s, in.uv);\n"
"}\n"
"/* programmable blending: the colour attachment read, tinted where its alpha is set (kMsTint) */\n"
"fragment float4 ms_tint(float4 dst [[color(0)]])\n"
"{\n"
"    return float4(dst.a > 0.5 ? dst.rgb * float3(1.0, 0.85, 0.7) : dst.rgb, dst.a);\n"
"}\n";

/* the satellite's blocks across and down; way B's size; the pixels left alone either side of an outline or a block's
   edge; how far a channel may be off */
enum { MS_TW = 3, MS_TH = 5, MS_BLOCKS = MS_TW * MS_TH, MS_SMALL = 64, MS_MARGIN = 2, MS_TOL = 3 };
enum { MS_SKIP, MS_OUT, MS_IN };        /* a pixel: left alone, off the roads, on them */
#define MS_UNWRITTEN    0x5a5a5a5a5a5a5a5aull   /* the visibility buffer before the pass */

/* the satellite, rows from the top: R G B (alpha 255); no channel within 15 of 153 (0.6), where the road's cover would
   leave it as it was */
static const unsigned char kMsBlocks[MS_BLOCKS][3] = {
	{ 52, 84, 40 }, { 118, 104, 78 }, { 34, 62, 96 },
	{ 96, 120, 56 }, { 200, 190, 170 }, { 70, 58, 44 },
	{ 24, 40, 30 }, { 180, 120, 90 }, { 110, 116, 120 },
	{ 60, 100, 70 }, { 226, 214, 190 }, { 88, 72, 110 },
	{ 40, 76, 112 }, { 130, 98, 60 }, { 16, 24, 20 },
};
static const float kMsGrey[4] = { 0.6f, 0.6f, 0.6f, 0.5f };     /* the road cover, blended at its alpha */
static const double kMsTint[3] = { 1.0, 0.85, 0.7 };            /* ms_tint's, on the roads */

/* the roads, in parts of the target's width and height (row 0 the top), three concave polygons each fanned from its
   first vertex: an avenue with a bend, top to bottom; a street across it with a dip; a diagonal road with a side
   street, fanned from a corner of their junction */
static const float kMsRoads[][2] = {
	{ 0.14f, 0.03f }, { 0.14f, 0.33f }, { 0.26f, 0.55f }, { 0.26f, 0.97f }, { 0.40f, 0.97f }, { 0.40f, 0.52f },
	{ 0.28f, 0.30f }, { 0.28f, 0.03f },
	{ 0.03f, 0.16f }, { 0.45f, 0.16f }, { 0.62f, 0.24f }, { 0.97f, 0.24f }, { 0.97f, 0.30f }, { 0.60f, 0.30f },
	{ 0.43f, 0.22f }, { 0.03f, 0.22f },
	{ 0.62f, 0.62f }, { 0.62f, 0.40f }, { 0.76f, 0.40f }, { 0.76f, 0.555f }, { 0.97f, 0.46f }, { 0.97f, 0.53f },
	{ 0.30f, 0.87f }, { 0.30f, 0.97f }, { 0.12f, 0.97f }, { 0.12f, 0.90f }, { 0.30f, 0.80f },
};
static const unsigned kMsRoadSizes[] = { 8, 8, 11 };
enum { MS_ROADS = 3, MS_TRIS = (8 - 2) + (8 - 2) + (11 - 2), MS_EDGES = 3 * MS_TRIS };

/* the ways: each A with one thing changed */
static const struct {
	char key;
	const char *name;
	unsigned samples;
	BOOL small, memoryless, loads, visibility, fetch, stencil8;
} kMsWays[] = {
	{ 'A', "Maps' pass", 4, NO, NO, NO, YES, YES, NO },
	{ 'B', "one bin", 4, YES, NO, NO, YES, YES, NO },
	{ 'C', "memoryless", 4, NO, YES, NO, YES, YES, NO },
	{ 'D', "loads that clear", 4, NO, NO, YES, YES, YES, NO },
	{ 'E', "no visibility buffer", 4, NO, NO, NO, NO, YES, NO },
	{ 'F', "no framebuffer read", 4, NO, NO, NO, YES, NO, NO },
	{ 'G', "one sample, the control", 1, NO, NO, NO, YES, YES, NO },
	{ 'H', "Stencil8, no depth", 4, NO, NO, NO, YES, YES, YES },
};
#define MS_WAYS         (sizeof(kMsWays) / sizeof(kMsWays[0]))

/* what a pixel of a block may hold (B G R A from ms_held), the wanted ones among them: what a wrong one holds */
enum { MS_HELD_TINTED, MS_HELD_ROAD, MS_HELD_GREY0, MS_HELD_BARE, MS_HELD_BARE1, MS_HELD_BARETINT, MS_HELD_BLACK,
	MS_HELD };
static const char *const kMsHeld[MS_HELD] = {
	[MS_HELD_TINTED] = "the road tinted",
	[MS_HELD_ROAD] = "the road untinted",
	[MS_HELD_GREY0] = "the road's cover with alpha 0 (the alpha mask lost)",
	[MS_HELD_BARE] = "the satellite with alpha 0 (no road)",
	[MS_HELD_BARE1] = "the satellite with alpha 1 (the alpha mask drawn, the cover and the tint not)",
	[MS_HELD_BARETINT] = "the satellite tinted (the cover lost)",
	[MS_HELD_BLACK] = "the clear's black",
};

/* metal.maps.satellite's pipelines (MS_P_*, for each of the MS_CONFIGS: 4x over Depth32Float_Stencil8, one sample over
   it, 4x over Stencil8), its depth and stencil states, the satellite and the vertices: the triangle over the whole
   target, then the roads' triangles, in clip space */
enum { MS_P_CLEAR, MS_P_SATELLITE, MS_P_ALPHA, MS_P_MASK, MS_P_COVER, MS_P_TINT, MS_PIPES };
enum { MS_4X, MS_1X, MS_4X_S8, MS_CONFIGS };

@interface MapsSatKit : NSObject {
@public
	id<MTLRenderPipelineState> pipe[MS_CONFIGS][MS_PIPES];
	id<MTLDepthStencilState> dsClear, dsSatellite, dsAny, dsInvert, dsEqual;
	id<MTLTexture> picture;
	id<MTLBuffer> vertices;
}
@end

@implementation MapsSatKit
@end

/* a value 0..1 as the byte a unorm target stores */
static unsigned
ms_byte(double v)
{
	return (unsigned)lround(fmin(fmax(v, 0), 1) * 255);
}

/* what a pixel of block b holds in case k (MS_HELD_*): B G R A, each step's result a byte before the next reads it */
static void
ms_held(unsigned b, unsigned k, unsigned char bgra[4])
{
	unsigned char rgb[3];

	for (unsigned c = 0; c < 3; c++) {
		const unsigned s = kMsBlocks[b][c];
		const unsigned cover = ms_byte(kMsGrey[c] * kMsGrey[3] + s / 255.0 * (1 - kMsGrey[3]));

		switch (k) {
		case MS_HELD_TINTED:
			rgb[c] = (unsigned char)ms_byte(cover / 255.0 * kMsTint[c]);
			break;
		case MS_HELD_ROAD:
		case MS_HELD_GREY0:
			rgb[c] = (unsigned char)cover;
			break;
		case MS_HELD_BARE:
		case MS_HELD_BARE1:
			rgb[c] = (unsigned char)s;
			break;
		case MS_HELD_BARETINT:
			rgb[c] = (unsigned char)ms_byte(s / 255.0 * kMsTint[c]);
			break;
		default:
			rgb[c] = 0;
			break;
		}
	}
	bgra[0] = rgb[2];
	bgra[1] = rgb[1];
	bgra[2] = rgb[0];
	bgra[3] = k == MS_HELD_GREY0 || k == MS_HELD_BARE ? 0 : 255;
}

/* road triangle i's vertices in pixels of a w x h target (row 0 the top) */
static void
ms_triangles(unsigned w, unsigned h, double tri[MS_TRIS][3][2])
{
	unsigned first = 0, n = 0;

	for (unsigned r = 0; r < MS_ROADS; r++) {
		for (unsigned i = 1; i + 1 < kMsRoadSizes[r]; i++, n++) {
			const unsigned at[3] = { first, first + i, first + i + 1 };

			for (unsigned k = 0; k < 3; k++) {
				tri[n][k][0] = kMsRoads[at[k]][0] * (double)w;
				tri[n][k][1] = kMsRoads[at[k]][1] * (double)h;
			}
		}
		first += kMsRoadSizes[r];
	}
}

/* the x a triangle covers on the line y, ends included: NO when none */
static BOOL
ms_span(double t[3][2], double y, double *lo, double *hi)
{
	const double area = (t[1][0] - t[0][0]) * (t[2][1] - t[0][1]) - (t[1][1] - t[0][1]) * (t[2][0] - t[0][0]);
	const double s = area > 0 ? 1 : -1;

	*lo = -HUGE_VAL;
	*hi = HUGE_VAL;
	if (area == 0) {
		return NO;
	}
	for (unsigned k = 0; k < 3; k++) {
		const double *p = t[k], *q = t[(k + 1) % 3];
		/* on the inner side of edge p q: s * cross(q - p, (x, y) - p) >= 0, that is a x + b >= 0 */
		const double a = -s * (q[1] - p[1]), b = s * ((q[0] - p[0]) * (y - p[1]) + (q[1] - p[1]) * p[0]);

		if (a == 0) {
			if (b < 0) {
				return NO;
			}
		} else if (a > 0) {
			*lo = fmax(*lo, -b / a);
		} else {
			*hi = fmin(*hi, -b / a);
		}
	}
	return *lo <= *hi;
}

/* is (x, y) in a road triangle? */
static BOOL
ms_covered(double tri[MS_TRIS][3][2], double x, double y)
{
	double lo, hi;

	for (unsigned i = 0; i < MS_TRIS; i++) {
		if (ms_span(tri[i], y, &lo, &hi) && x >= lo && x <= hi) {
			return YES;
		}
	}
	return NO;
}

static int
ms_order(const void *a, const void *b)
{
	const double x = *(const double *)a, y = *(const double *)b;

	return x < y ? -1 : x > y;
}

/*
 * The roads' outline: the pieces of the triangles' edges, each edge cut wherever another crosses it, with a road on
 * one side of the piece and none on the other (a hundredth of a pixel either side of its middle). Into out (room for
 * MS_EDGES^2 pieces: x0 y0 x1 y1); how many.
 */
static unsigned
ms_outline(double tri[MS_TRIS][3][2], double (*out)[4])
{
	unsigned n = 0;

	for (unsigned i = 0; i < MS_EDGES; i++) {
		const double *p = tri[i / 3][i % 3], *q = tri[i / 3][(i % 3 + 1) % 3];
		const double dx = q[0] - p[0], dy = q[1] - p[1], len = hypot(dx, dy);
		double cut[MS_EDGES + 1];
		unsigned cuts = 0;

		if (len == 0) {
			continue;
		}
		cut[cuts++] = 0;
		cut[cuts++] = 1;
		for (unsigned j = 0; j < MS_EDGES; j++) {
			const double *r = tri[j / 3][j % 3], *s = tri[j / 3][(j % 3 + 1) % 3];
			const double ex = s[0] - r[0], ey = s[1] - r[1], den = dx * ey - dy * ex;
			const double wx = r[0] - p[0], wy = r[1] - p[1];
			double a, b;

			/* (parallel edges, the edge itself among them, cut nothing) */
			if (j == i || fabs(den) < 1e-12 * len * hypot(ex, ey)) {
				continue;
			}
			a = (wx * ey - wy * ex) / den;          /* where they cross: along p q, */
			b = (wx * dy - wy * dx) / den;          /* along r s */
			if (a > 1e-9 && a < 1 - 1e-9 && b >= -1e-9 && b <= 1 + 1e-9) {
				cut[cuts++] = a;
			}
		}
		qsort(cut, cuts, sizeof(cut[0]), ms_order);
		for (unsigned c = 0; c + 1 < cuts; c++) {
			const double m = (cut[c] + cut[c + 1]) / 2, mx = p[0] + dx * m, my = p[1] + dy * m;
			const double nx = -dy / len * 0.01, ny = dx / len * 0.01;

			if (cut[c + 1] - cut[c] < 1e-12 || ms_covered(tri, mx + nx, my + ny) == ms_covered(tri, mx - nx, my - ny)) {
				continue;
			}
			out[n][0] = p[0] + dx * cut[c];
			out[n][1] = p[1] + dy * cut[c];
			out[n][2] = p[0] + dx * cut[c + 1];
			out[n][3] = p[1] + dy * cut[c + 1];
			n++;
		}
	}
	return n;
}

/* the x at most r from piece o (x0 y0 x1 y1) on the line y: the discs about its ends and the band along it; NO when
   none */
static BOOL
ms_near_span(const double o[4], double y, double r, double *lo, double *hi)
{
	const double dx = o[2] - o[0], dy = o[3] - o[1], len = hypot(dx, dy);

	*lo = HUGE_VAL;
	*hi = -HUGE_VAL;
	for (unsigned k = 0; k < 2; k++) {
		const double cx = o[2 * k], cy = o[2 * k + 1], h = r * r - (y - cy) * (y - cy);

		if (h >= 0) {
			*lo = fmin(*lo, cx - sqrt(h));
			*hi = fmax(*hi, cx + sqrt(h));
		}
	}
	if (len > 0) {
		/* the band: -r <= ((x, y) - o0) . n <= r and 0 <= ((x, y) - o0) . u <= len, u along the piece, n across it */
		const double ux = dx / len, uy = dy / len;
		const double rule[2][4] = { { -uy, ux, -r, r }, { ux, uy, 0, len } };
		double l = -HUGE_VAL, u = HUGE_VAL;
		BOOL some = YES;

		for (unsigned k = 0; k < 2 && some; k++) {
			const double cx = rule[k][0], c = (y - o[1]) * rule[k][1];

			if (fabs(cx) < 1e-15) {
				some = c >= rule[k][2] && c <= rule[k][3];
			} else {
				const double x1 = o[0] + (rule[k][2] - c) / cx, x2 = o[0] + (rule[k][3] - c) / cx;

				l = fmax(l, fmin(x1, x2));
				u = fmin(u, fmax(x1, x2));
			}
		}
		if (some && l <= u) {
			*lo = fmin(*lo, l);
			*hi = fmax(*hi, u);
		}
	}
	return *lo <= *hi;
}

/* the pixels of a row of w whose centres lie in lo..hi marked */
static void
ms_mark(unsigned char *row, unsigned w, double lo, double hi)
{
	const double a = fmax(ceil(lo - 0.5), 0), b = fmin(floor(hi - 0.5), (double)w - 1);

	for (long x = (long)a; a <= b && x <= (long)b; x++) {
		row[x] = 1;
	}
}

/*
 * Each pixel of a w x h target, by its centre: MS_IN in a road triangle, MS_OUT not; MS_SKIP within MS_MARGIN pixels
 * of the roads' outline or of a block's edge. counted: the pixels off the roads and on them that are not skipped.
 */
static NSMutableData *
ms_classes(unsigned w, unsigned h, unsigned counted[2])
{
	NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)w * h];
	NSMutableData *pieces = [NSMutableData dataWithLength:sizeof(double[4]) * MS_EDGES * MS_EDGES];
	NSMutableData *rowData = [NSMutableData dataWithLength:2 * (NSUInteger)w];
	unsigned char *cls = data.mutableBytes, *on = rowData.mutableBytes, *margin = on + w;
	double (*outline)[4] = pieces.mutableBytes;
	double tri[MS_TRIS][3][2], lo, hi;
	unsigned n;

	ms_triangles(w, h, tri);
	n = ms_outline(tri, outline);
	counted[0] = counted[1] = 0;
	for (unsigned y = 0; y < h; y++) {
		const double yc = y + 0.5;
		BOOL edge = NO;

		memset(on, 0, 2 * (size_t)w);
		for (unsigned i = 0; i < MS_TRIS; i++) {
			if (ms_span(tri[i], yc, &lo, &hi)) {
				ms_mark(on, w, lo, hi);
			}
		}
		for (unsigned i = 0; i < n; i++) {
			if (ms_near_span(outline[i], yc, MS_MARGIN, &lo, &hi)) {
				ms_mark(margin, w, lo, hi);
			}
		}
		for (unsigned k = 1; k < MS_TH; k++) {
			edge = edge || fabs(yc - (double)k * h / MS_TH) <= MS_MARGIN;
		}
		for (unsigned x = 0; x < w; x++) {
			BOOL skip = edge || margin[x];

			for (unsigned k = 1; k < MS_TW && !skip; k++) {
				skip = fabs(x + 0.5 - (double)k * w / MS_TW) <= MS_MARGIN;
			}
			cls[(size_t)y * w + x] = skip ? MS_SKIP : on[x] ? MS_IN : MS_OUT;
			if (!skip) {
				counted[on[x] ? 1 : 0]++;
			}
		}
	}
	return data;
}

/* the pipelines, the states, the satellite and the vertices (nil with SKIP or FAIL said) */
static MapsSatKit *
ms_kit(MetalTest *t)
{
	static const struct { const char *label, *fs; MTLColorWriteMask mask; BOOL blend; } kinds[MS_PIPES] = {
		[MS_P_CLEAR] = { "the clear", "ms_flat", MTLColorWriteMaskAll, NO },
		[MS_P_SATELLITE] = { "the satellite", "ms_satellite", MTLColorWriteMaskAll, NO },
		[MS_P_ALPHA] = { "alpha alone", "ms_flat", MTLColorWriteMaskAlpha, NO },
		[MS_P_MASK] = { "the road mask", "ms_flat", MTLColorWriteMaskNone, NO },
		[MS_P_COVER] = { "the road cover", "ms_flat", MTLColorWriteMaskRed | MTLColorWriteMaskGreen |
		    MTLColorWriteMaskBlue, YES },
		[MS_P_TINT] = { "the framebuffer read", "ms_tint", MTLColorWriteMaskAll, NO },
	};
	static const char *const configs[MS_CONFIGS] = {
		[MS_4X] = "4x, Depth32Float_Stencil8", [MS_1X] = "one sample, Depth32Float_Stencil8",
		[MS_4X_S8] = "4x, Stencil8",
	};
	static id<MTLLibrary> cache;
	id<MTLLibrary> lib = gate_library(t, kMapsSatSource, &cache);
	MapsSatKit *k = [MapsSatKit new];
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	MTLStencilDescriptor *s = [MTLStencilDescriptor new];
	MTLTextureDescriptor *td;
	unsigned char texels[MS_BLOCKS][4];
	float vertices[3 + 3 * MS_TRIS][2] = { { -1, -1 }, { 3, -1 }, { -1, 3 } };
	unsigned n = 3, first = 0;
	NSError *error = nil;

	if (lib == nil) {
		return nil;
	}
	if (![g_device supportsTextureSampleCount:4]) {
		[t skip:@"the device does not offer 4 samples"];
		return nil;
	}
	for (unsigned c = 0; c < MS_CONFIGS; c++) {
		for (unsigned i = 0; i < MS_PIPES; i++) {
			MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];

			p.label = [NSString stringWithFormat:@"metal.maps.satellite %s (%s)", kinds[i].label, configs[c]];
			p.vertexFunction = [lib newFunctionWithName:@"ms_v"];
			p.fragmentFunction = [lib newFunctionWithName:@(kinds[i].fs)];
			p.rasterSampleCount = c == MS_1X ? 1 : 4;
			p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
			p.colorAttachments[0].writeMask = kinds[i].mask;
			if (kinds[i].blend) {
				p.colorAttachments[0].blendingEnabled = YES;
				p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
				p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
				p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
				p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
			}
			p.depthAttachmentPixelFormat = c == MS_4X_S8 ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8;
			p.stencilAttachmentPixelFormat = c == MS_4X_S8 ? MTLPixelFormatStencil8 :
			    MTLPixelFormatDepth32Float_Stencil8;
			if (p.vertexFunction == nil || p.fragmentFunction == nil) {
				[t fail:@"no function %s", p.vertexFunction == nil ? "ms_v" : kinds[i].fs];
				return nil;
			}
			if ((k->pipe[c][i] = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
				[t fail:@"the pipeline of %s (%s) was refused: %@", kinds[i].label, configs[c],
				    error.localizedDescription ?: @"nil, no error"];
				return nil;
			}
		}
	}
	/* Maps' states: the clear's; the satellite's (greater-or-equal, replace); any (always, masks 0); the road mask's
	   (equal, invert into the low two bits); the tests at 2 (equal, read 0x7f, nothing written); the depth Always,
	   written by the clear alone */
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.depthWriteEnabled = YES;
	s.stencilCompareFunction = MTLCompareFunctionAlways;
	s.stencilFailureOperation = MTLStencilOperationReplace;
	s.depthFailureOperation = MTLStencilOperationReplace;
	s.depthStencilPassOperation = MTLStencilOperationReplace;
	s.readMask = 0xff;
	s.writeMask = 0xff;
	dd.frontFaceStencil = s;
	dd.backFaceStencil = s;
	k->dsClear = [g_device newDepthStencilStateWithDescriptor:dd];
	dd.depthWriteEnabled = NO;
	s.stencilCompareFunction = MTLCompareFunctionGreaterEqual;
	s.stencilFailureOperation = MTLStencilOperationKeep;
	s.depthFailureOperation = MTLStencilOperationKeep;
	s.readMask = 0x7f;
	dd.frontFaceStencil = s;
	dd.backFaceStencil = s;
	k->dsSatellite = [g_device newDepthStencilStateWithDescriptor:dd];
	s.stencilCompareFunction = MTLCompareFunctionEqual;
	s.depthStencilPassOperation = MTLStencilOperationInvert;
	s.readMask = 0xff;
	s.writeMask = 0x03;
	dd.frontFaceStencil = s;
	dd.backFaceStencil = s;
	k->dsInvert = [g_device newDepthStencilStateWithDescriptor:dd];
	s.depthStencilPassOperation = MTLStencilOperationKeep;
	s.readMask = 0x7f;
	s.writeMask = 0;
	dd.frontFaceStencil = s;
	dd.backFaceStencil = s;
	k->dsEqual = [g_device newDepthStencilStateWithDescriptor:dd];
	s.stencilCompareFunction = MTLCompareFunctionAlways;
	s.readMask = 0;
	dd.frontFaceStencil = s;
	dd.backFaceStencil = s;
	k->dsAny = [g_device newDepthStencilStateWithDescriptor:dd];
	/* the satellite's picture; the vertices (the roads' fans as lists of triangles) */
	for (unsigned b = 0; b < MS_BLOCKS; b++) {
		texels[b][0] = kMsBlocks[b][0];
		texels[b][1] = kMsBlocks[b][1];
		texels[b][2] = kMsBlocks[b][2];
		texels[b][3] = 255;
	}
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:MS_TW height:MS_TH
	    mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead;
	k->picture = [g_device newTextureWithDescriptor:td];
	[k->picture replaceRegion:MTLRegionMake2D(0, 0, MS_TW, MS_TH) mipmapLevel:0 withBytes:texels bytesPerRow:MS_TW * 4];
	for (unsigned r = 0; r < MS_ROADS; r++) {
		for (unsigned i = 1; i + 1 < kMsRoadSizes[r]; i++) {
			const unsigned at[3] = { first, first + i, first + i + 1 };

			for (unsigned j = 0; j < 3; j++, n++) {
				vertices[n][0] = kMsRoads[at[j]][0] * 2 - 1;
				vertices[n][1] = 1 - kMsRoads[at[j]][1] * 2;
			}
		}
		first += kMsRoadSizes[r];
	}
	k->vertices = [g_device newBufferWithBytes:vertices length:sizeof(vertices) options:MTLResourceStorageModeShared];
	if (k->dsClear == nil || k->dsSatellite == nil || k->dsInvert == nil || k->dsEqual == nil || k->dsAny == nil ||
	    k->picture == nil || k->vertices == nil) {
		[t fail:@"a depth and stencil state, the satellite's texture or the vertex buffer was not made"];
		return nil;
	}
	return k;
}

/* way i as the note before it says it */
static NSString *
ms_describe(unsigned i, unsigned w, unsigned h)
{
	return [NSString stringWithFormat:@"%c, %s: %ux%u, %s BGRA8Unorm and %s, %s, %s, %s, %s", kMsWays[i].key,
	    kMsWays[i].name, w, h, kMsWays[i].samples == 1 ? "one-sample Private" : kMsWays[i].memoryless ?
	    "4x memoryless" : "4x Private", kMsWays[i].stencil8 ? "Stencil8" : "Depth32Float_Stencil8",
	    kMsWays[i].loads ? "loads that clear" : "DontCare loads", kMsWays[i].samples == 1 ? "stored" : "resolved",
	    kMsWays[i].visibility ? "a visibility buffer" : "no visibility buffer",
	    kMsWays[i].fetch ? "the framebuffer read" : "no framebuffer read"];
}

/*
 * A way's picture (w x h BGRA, rows from the top) against the scene's, at the pixels cls counts (counted: off the roads
 * and on them): nil when all are right; else how many are wrong, the first, the rows, and what the wrong ones hold.
 */
static NSString *
ms_check(const unsigned char *px, const unsigned char *cls, unsigned w, unsigned h, BOOL fetch,
    const unsigned counted[2])
{
	NSMutableData *columnData = [NSMutableData dataWithLength:w], *rowData = [NSMutableData dataWithLength:h];
	unsigned char *bx = columnData.mutableBytes, *rows = rowData.mutableBytes;
	unsigned char held[MS_BLOCKS][MS_HELD][4];
	unsigned wrong[2] = { 0, 0 }, tally[MS_HELD + 1] = { 0 }, lines = 0, first = 0, firstHeld = MS_HELD, firstWant = 0;
	unsigned firstBlock = 0;
	NSMutableArray<NSString *> *holds = [NSMutableArray array];
	const unsigned char *q, *want;

	for (unsigned b = 0; b < MS_BLOCKS; b++) {
		for (unsigned k = 0; k < MS_HELD; k++) {
			ms_held(b, k, held[b][k]);
		}
	}
	/* (the block of a pixel's centre: nearest sampling at the centre, uv = centre / size) */
	for (unsigned x = 0; x < w; x++) {
		bx[x] = (unsigned char)MIN((unsigned)((x + 0.5) * MS_TW / w), MS_TW - 1u);
	}
	for (unsigned y = 0; y < h; y++) {
		const unsigned by = MIN((unsigned)((y + 0.5) * MS_TH / h), MS_TH - 1u);

		for (unsigned x = 0; x < w; x++) {
			const size_t at = (size_t)y * w + x;
			const unsigned c = cls[at], b = by * MS_TW + bx[x];
			unsigned wanted, k = 0;

			if (c == MS_SKIP) {
				continue;
			}
			wanted = c == MS_IN ? (fetch ? MS_HELD_TINTED : MS_HELD_ROAD) : MS_HELD_BARE;
			q = px + at * 4;
			want = held[b][wanted];
			if (px_near(q, want[0], want[1], want[2], want[3], MS_TOL)) {
				continue;
			}
			while (k < MS_HELD && !px_near(q, held[b][k][0], held[b][k][1], held[b][k][2], held[b][k][3], MS_TOL)) {
				k++;
			}
			if (wrong[0] + wrong[1] == 0) {
				first = (unsigned)at;
				firstBlock = b;
				firstHeld = k;
				firstWant = wanted;
			}
			wrong[c == MS_IN ? 1 : 0]++;
			tally[k]++;
			lines += !rows[y];
			rows[y] = 1;
		}
	}
	if (wrong[0] + wrong[1] == 0) {
		return nil;
	}
	for (unsigned k = 0; k <= MS_HELD; k++) {
		if (tally[k] != 0) {
			[holds addObject:[NSString stringWithFormat:@"%u %s", tally[k], k < MS_HELD ? kMsHeld[k] :
			    "none of these"]];
		}
	}
	q = px + (size_t)first * 4;
	want = held[firstBlock][firstWant];
	return [NSString stringWithFormat:@"%u of %u counted pixels wrong (%u of %u on the roads, %u of %u off them); the "
	    "first (%u,%u) BGRA %u %u %u %u, want %u %u %u %u (%s), it holds %s; rows %@ (%u rows); the wrong ones "
	    "hold: %@", wrong[0] + wrong[1], counted[0] + counted[1], wrong[1], counted[1], wrong[0], counted[0],
	    first % w, first / w, q[0], q[1], q[2], q[3], want[0], want[1], want[2], want[3], kMsHeld[firstWant],
	    firstHeld < MS_HELD ? kMsHeld[firstHeld] : "none of these", mm_rows(rows, h), lines,
	    [holds componentsJoinedByString:@", "]];
}

/*
 * Way i at w x h: its textures made, the scene drawn in one pass, the resolve (or the one-sample colour) copied out by
 * a blit, one command buffer waited for 10 s at most (*hung when not back), checked (ms_check). nil when right, else
 * what is wrong; a visibility result of 0, or none written, noted. All it made is let go before it returns.
 */
static NSString *
ms_way(MetalTest *t, MapsSatKit *k, id<MTLCommandQueue> queue, unsigned i, unsigned w, unsigned h,
    const unsigned char *cls, const unsigned counted[2], BOOL *hung)
{
	@autoreleasepool {
		static const float black[4] = { 0, 0, 0, 1 }, alpha0[4] = { 0, 0, 0, 0 }, alpha1[4] = { 0, 0, 0, 1 };
		const BOOL msaa = kMsWays[i].samples > 1, visibility = kMsWays[i].visibility;
		const unsigned c = !msaa ? MS_1X : kMsWays[i].stencil8 ? MS_4X_S8 : MS_4X;
		const MTLLoadAction load = kMsWays[i].loads ? MTLLoadActionClear : MTLLoadActionDontCare;
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		    width:w height:h mipmapped:NO];
		MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLBuffer> back = [g_device newBufferWithLength:(NSUInteger)w * h * 4 options:MTLResourceStorageModeShared];
		id<MTLBuffer> vis = [g_device newBufferWithLength:64 options:MTLResourceStorageModeShared];
		id<MTLTexture> colour, resolve = nil, zs;
		id<MTLCommandBuffer> b;
		id<MTLRenderCommandEncoder> e;
		id<MTLBlitCommandEncoder> blit;
		NSString *problem = nil;
		uint64_t visible;

		d.storageMode = MTLStorageModePrivate;
		d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		if (msaa) {
			resolve = [g_device newTextureWithDescriptor:d];
			d.textureType = MTLTextureType2DMultisample;
			d.sampleCount = kMsWays[i].samples;
			d.storageMode = kMsWays[i].memoryless ? MTLStorageModeMemoryless : MTLStorageModePrivate;
			d.usage = MTLTextureUsageRenderTarget;
		}
		colour = [g_device newTextureWithDescriptor:d];
		d.pixelFormat = kMsWays[i].stencil8 ? MTLPixelFormatStencil8 : MTLPixelFormatDepth32Float_Stencil8;
		d.usage = MTLTextureUsageRenderTarget;
		zs = [g_device newTextureWithDescriptor:d];
		if (colour == nil || zs == nil || (msaa && resolve == nil) || back == nil || vis == nil) {
			return [NSString stringWithFormat:@"the %ux%u textures or the buffers were not made", w, h];
		}
		memset(vis.contents, 0x5a, 64);
		p.colorAttachments[0].texture = colour;
		p.colorAttachments[0].loadAction = load;
		p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
		if (msaa) {
			p.colorAttachments[0].resolveTexture = resolve;
			p.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
		} else {
			p.colorAttachments[0].storeAction = MTLStoreActionStore;
		}
		if (!kMsWays[i].stencil8) {
			p.depthAttachment.texture = zs;
			p.depthAttachment.loadAction = load;
			p.depthAttachment.clearDepth = 1.0;
			p.depthAttachment.storeAction = MTLStoreActionDontCare;
		}
		p.stencilAttachment.texture = zs;
		p.stencilAttachment.loadAction = load;
		p.stencilAttachment.clearStencil = 128;
		p.stencilAttachment.storeAction = MTLStoreActionDontCare;
		if (visibility) {
			p.visibilityResultBuffer = vis;
		}
		b = [queue commandBuffer];
		b.label = [NSString stringWithFormat:@"metal.maps.satellite %c", kMsWays[i].key];
		e = [b renderCommandEncoderWithDescriptor:p];
		e.label = [NSString stringWithFormat:@"%c: %s", kMsWays[i].key, kMsWays[i].name];
		[e setVertexBuffer:k->vertices offset:0 atIndex:0];
		/* 1: the clear, Maps' first draw */
		[e setRenderPipelineState:k->pipe[c][MS_P_CLEAR]];
		[e setDepthStencilState:k->dsClear];
		[e setStencilReferenceValue:128];
		[e setFragmentBytes:black length:sizeof(black) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		/* 2: the satellite, every sample's stencil 1, the visibility result Boolean for this draw */
		[e setRenderPipelineState:k->pipe[c][MS_P_SATELLITE]];
		[e setDepthStencilState:k->dsSatellite];
		[e setStencilReferenceValue:1];
		[e setFragmentTexture:k->picture atIndex:0];
		if (visibility) {
			[e setVisibilityResultMode:MTLVisibilityResultModeBoolean offset:0];
		}
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		if (visibility) {
			[e setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
		}
		/* 3: the alpha 0 everywhere */
		[e setRenderPipelineState:k->pipe[c][MS_P_ALPHA]];
		[e setDepthStencilState:k->dsAny];
		[e setStencilReferenceValue:0];
		[e setFragmentBytes:alpha0 length:sizeof(alpha0) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		/* 4: the road mask, each covered sample 1 -> 2 once */
		[e setRenderPipelineState:k->pipe[c][MS_P_MASK]];
		[e setDepthStencilState:k->dsInvert];
		[e setStencilReferenceValue:1];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:3 vertexCount:3 * MS_TRIS];
		/* 5: the alpha mask where the stencil is 2 */
		[e setRenderPipelineState:k->pipe[c][MS_P_ALPHA]];
		[e setDepthStencilState:k->dsEqual];
		[e setStencilReferenceValue:2];
		[e setFragmentBytes:alpha1 length:sizeof(alpha1) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:3 vertexCount:3 * MS_TRIS];
		/* 6: the road cover there, blended into RGB */
		[e setRenderPipelineState:k->pipe[c][MS_P_COVER]];
		[e setFragmentBytes:kMsGrey length:sizeof(kMsGrey) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		/* 7: the framebuffer read, the roads tinted by their alpha */
		if (kMsWays[i].fetch) {
			[e setRenderPipelineState:k->pipe[c][MS_P_TINT]];
			[e setDepthStencilState:k->dsAny];
			[e setStencilReferenceValue:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		[e endEncoding];
		blit = [b blitCommandEncoder];
		[blit copyFromTexture:msaa ? resolve : colour sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		    sourceSize:MTLSizeMake(w, h, 1) toBuffer:back destinationOffset:0 destinationBytesPerRow:w * 4
		    destinationBytesPerImage:(NSUInteger)w * h * 4];
		[blit endEncoding];
		if (!finish_within(@[ b ], 10, hung, &problem)) {
			return problem;
		}
		memcpy(&visible, vis.contents, sizeof(visible));
		if (visibility && (visible == 0 || visible == MS_UNWRITTEN)) {
			[t note:@"way %c: the visibility result %s, for a draw that passes at every sample", kMsWays[i].key,
			    visible == 0 ? "is 0" : "was not written"];
		}
		return ms_check(back.contents, cls, w, h, kMsWays[i].fetch, counted);
	}
}

static void
test_metal_maps_satellite(MetalTest *t)
{
	const CGSize screen = UIScreen.mainScreen.nativeBounds.size;
	const unsigned sw = (unsigned)screen.width, sh = (unsigned)screen.height;
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	NSMutableArray<NSString *> *badKeys = [NSMutableArray array], *goodKeys = [NSMutableArray array];
	NSString *control = nil;
	NSMutableData *classes[2];
	unsigned counted[2][2];
	id<MTLCommandQueue> queue;
	MapsSatKit *k;
	BOOL hung = NO;

	if ((k = ms_kit(t)) == nil) {
		return;
	}
	if (sw < MS_SMALL || sh < MS_SMALL) {
		[t fail:@"the screen's size (nativeBounds %gx%g) is under %ux%u", screen.width, screen.height,
		    (unsigned)MS_SMALL, (unsigned)MS_SMALL];
		return;
	}
	classes[0] = ms_classes(sw, sh, counted[0]);
	classes[1] = ms_classes(MS_SMALL, MS_SMALL, counted[1]);
	queue = [g_device newCommandQueue];
	for (unsigned i = 0; i < MS_WAYS; i++) {
		const unsigned s = kMsWays[i].small ? 1 : 0, w = s ? MS_SMALL : sw, h = s ? MS_SMALL : sh;
		NSString *what = ms_describe(i, w, h), *wrong;

		if (hung) {
			[bad addObject:[NSString stringWithFormat:@"%c: not run (the GPU hung before it)", kMsWays[i].key]];
			[badKeys addObject:[NSString stringWithFormat:@"%c", kMsWays[i].key]];
			continue;
		}
		/* (each way said before it runs: one that takes the application down is the last note) */
		[t note:@"way %@", what];
		wrong = ms_way(t, k, queue, i, w, h, classes[s].bytes, counted[s], &hung);
		if (wrong == nil) {
			[good addObject:[NSString stringWithFormat:@"%c (%s, %ux%u) all %u (%u on the roads)", kMsWays[i].key,
			    kMsWays[i].name, w, h, counted[s][0] + counted[s][1], counted[s][1]]];
			[goodKeys addObject:[NSString stringWithFormat:@"%c", kMsWays[i].key]];
		} else if (kMsWays[i].samples == 1) {
			control = [NSString stringWithFormat:@"%@: %@", what, wrong];
			[badKeys addObject:[NSString stringWithFormat:@"%c", kMsWays[i].key]];
		} else {
			[bad addObject:[NSString stringWithFormat:@"%@: %@", what, wrong]];
			[badKeys addObject:[NSString stringWithFormat:@"%c", kMsWays[i].key]];
		}
	}
	if (badKeys.count != 0) {
		NSString *right = goodKeys.count != 0 ? [NSString stringWithFormat:@" (right: %@)",
		    [goodKeys componentsJoinedByString:@", "]] : @"";
		NSString *first = control == nil ? @"" : [NSString stringWithFormat:@"%@%@", control, bad.count != 0 ? @"; " :
		    @""];

		[t fail:@"%@ways wrong: %@%@ -- %@%@ (one scene in Maps' states: the clear draw, the satellite, its alpha 0, "
		    "the road fans into the stencil (equal 1, invert, write 0x03), alpha 1 where it is 2, a grey cover there, "
		    "the framebuffer read tinting where alpha is 1; each way is A, Maps' pass, with one thing changed)",
		    control != nil ? @"the control G (one sample) is wrong, so it is not 4x alone; " : @"",
		    [badKeys componentsJoinedByString:@", "], right, first, [bad componentsJoinedByString:@"; "]];
		return;
	}
	[t pass:@"Maps' satellite pass (hakios-alioth #11), one scene drawn eight ways -- the clear draw, the satellite, "
	    "the road fans into the stencil (equal 1, invert, write 0x03), alpha 1 and a grey cover where it is 2, the "
	    "framebuffer read tinting the roads: every counted pixel right in %@", [good componentsJoinedByString:@"; "]];
}

/*
 * metal.prog.overlap (1.8 (65), 2026-12-25): do two draws of DIFFERENT programs run on the GPU at the same time? On the
 * K40 port's Adreno 650 that is what Yamanote Rush's GPU hang needs (2026-12-24): a vertex <-> fragment deadlock with
 * two programs in flight. The port's fix makes its driver wait for the GPU to go idle before every draw whose program
 * changes (boot-arg metal_fd_sync_prog, on by default; =0 turns it off). The hang itself comes rarely even where it is
 * possible (metal.stress: once in ~3,600 s with the fix off), so this case looks for its precondition instead, with
 * an exact answer. A 64x64 target (one tile): the left half drawn by a fragment shader that loops 4,096 to 131,072
 * times (by column and try) and then adds one to a counter; then the right half by a fragment shader that, as it starts, writes down
 * what the counter holds. A right-half fragment that saw less than the left half's whole count ran while the first
 * draw was still running. Control: the second draw with the SAME program (a mode word picks the probe): the fix does
 * not separate those, so they should overlap -- if they never do, the probe sees nothing and the case is a SKIP. Case:
 * the second draw with another program (another vertex function too). On the port it FAILs when they overlap. On any
 * other GPU running them together is fine: a SKIP that says what it saw.
 */
#define OVERLAP_TRIES   6u
#define OVERLAP_SIDE    64u

static NSString *const kOverlapSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct OV { float4 p [[position]]; };\n"
"vertex OV ov_v(uint i [[vertex_id]], constant float4 &r [[buffer(0)]]) {\n"
"    float2 c[6] = { float2(r.x, r.y), float2(r.z, r.y), float2(r.x, r.w), float2(r.z, r.y), float2(r.z, r.w),\n"
"                    float2(r.x, r.w) };\n"
"    OV o; o.p = float4(c[i], 0.0, 1.0); return o;\n"
"}\n"
"vertex OV ov_v2(uint i [[vertex_id]], constant float4 &r [[buffer(0)]]) {\n"
"    float2 c[6] = { float2(r.z, r.w), float2(r.x, r.w), float2(r.z, r.y), float2(r.x, r.w), float2(r.x, r.y),\n"
"                    float2(r.z, r.y) };\n"
"    OV o; o.p = float4(c[i], 0.25, 1.0); return o;\n"
"}\n"
/* mode 0: the long work, then counted; mode 1: the probe (the same program) */
"fragment half4 ov_long(OV in [[stage_in]], device atomic_uint *count [[buffer(0)]], constant uint2 &m [[buffer(1)]],\n"
"    device uint *seen [[buffer(2)]]) {\n"
"    uint2 q = uint2(in.p.xy);\n"
"    if (m.y != 0u) {\n"
"        seen[(q.y % 64u) * 32u + (q.x % 32u)] = atomic_fetch_add_explicit(count, 0u, memory_order_relaxed);\n"
"        return half4(0.0h, 1.0h, 0.0h, 1.0h);\n"
"    }\n"
"    uint n = m.x * (1u + (q.x & 7u));\n"
"    float x = in.p.x * 0.013 + in.p.y * 0.007;\n"
"    for (uint i = 0u; i < n; i++) {\n"
"        x = fract(x * 1.0013 + 0.37);\n"
"    }\n"
"    atomic_fetch_add_explicit(count, 1u, memory_order_relaxed);\n"
"    return half4(half(x), 0.0h, 0.0h, 1.0h);\n"
"}\n"
/* another program: the probe alone */
"fragment half4 ov_probe(OV in [[stage_in]], device atomic_uint *count [[buffer(0)]], device uint *seen [[buffer(2)]]) {\n"
"    uint2 q = uint2(in.p.xy);\n"
"    seen[(q.y % 64u) * 32u + (q.x % 32u)] = atomic_fetch_add_explicit(count, 0u, memory_order_relaxed);\n"
"    return half4(0.0h, 0.0h, 1.0h, 1.0h);\n"
"}\n";

/* one try: the long draw over the left half, then `second` over the right half (mode word 1 for ov_long); the least
   count a right-half fragment saw, the long draw's whole count, and how many right-half fragments wrote */
static BOOL
overlap_try(id<MTLCommandQueue> q, id<MTLTexture> target, id<MTLRenderPipelineState> first,
    id<MTLRenderPipelineState> second, BOOL secondIsFirst, uint32_t loops, uint32_t *least, uint32_t *total,
    uint32_t *wrote, NSString **problem)
{
	static const float left[4] = { -1, -1, 0, 1 }, right[4] = { 0, -1, 1, 1 };
	const NSUInteger cells = OVERLAP_SIDE * OVERLAP_SIDE / 2;
	id<MTLBuffer> count = [g_device newBufferWithLength:16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> seen = [g_device newBufferWithLength:cells * 4 options:MTLResourceStorageModeShared];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

	if (count == nil || seen == nil) {
		*problem = @"no buffers";
		return NO;
	}
	memset(count.contents, 0, 16);
	memset(seen.contents, 0xff, cells * 4);
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLCommandBuffer> b = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:pass];
	const uint32_t longMode[2] = { loops, 0 }, probeMode[2] = { loops, 1 };

	[e setRenderPipelineState:first];
	[e setFragmentBuffer:count offset:0 atIndex:0];
	[e setFragmentBuffer:seen offset:0 atIndex:2];
	[e setVertexBytes:left length:sizeof(left) atIndex:0];
	[e setFragmentBytes:longMode length:sizeof(longMode) atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	if (!secondIsFirst) {
		[e setRenderPipelineState:second];
	}
	[e setVertexBytes:right length:sizeof(right) atIndex:0];
	[e setFragmentBytes:probeMode length:sizeof(probeMode) atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
	[e endEncoding];
	if (!finish(b, problem)) {
		return NO;
	}
	const uint32_t *s = seen.contents;

	*total = *(const uint32_t *)count.contents;
	*least = UINT32_MAX;
	*wrote = 0;
	for (NSUInteger i = 0; i < cells; i++) {
		if (s[i] != UINT32_MAX) {
			(*wrote)++;
			*least = MIN(*least, s[i]);
		}
	}
	return YES;
}

static void
test_metal_prog_overlap(MetalTest *t)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:OVERLAP_SIDE height:OVERLAP_SIDE mipmapped:NO];
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	const uint32_t cells = OVERLAP_SIDE * OVERLAP_SIDE / 2;
	NSMutableArray<NSString *> *same = [NSMutableArray array], *other = [NSMutableArray array];
	unsigned sameOverlaps = 0, otherOverlaps = 0;
	NSError *error = nil;
	NSString *problem = nil;
	uint32_t hangs;
	const BOOL port = hakios_number("kern.hakios.gpu_hangs", &hangs);

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	id<MTLLibrary> lib = [g_device newLibraryWithSource:kOverlapSource options:nil error:&error];
	if (lib == nil) {
		[t fail:@"the shaders did not compile: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	pd.vertexFunction = [lib newFunctionWithName:@"ov_v"];
	pd.fragmentFunction = [lib newFunctionWithName:@"ov_long"];
	pd.label = @"ov_long";
	id<MTLRenderPipelineState> first = [g_device newRenderPipelineStateWithDescriptor:pd error:&error];
	pd.vertexFunction = [lib newFunctionWithName:@"ov_v2"];
	pd.fragmentFunction = [lib newFunctionWithName:@"ov_probe"];
	pd.label = @"ov_probe";
	id<MTLRenderPipelineState> second = first == nil ? nil : [g_device newRenderPipelineStateWithDescriptor:pd
	    error:&error];
	if (first == nil || second == nil) {
		[t fail:@"a pipeline was refused: %@", error.localizedDescription ?: @"nil, no error"];
		return;
	}
	d.usage = MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModePrivate;
	id<MTLTexture> target = [g_device newTextureWithDescriptor:d];
	id<MTLCommandQueue> q = [g_device newCommandQueue];
	if (target == nil || q == nil) {
		[t fail:@"no 64x64 target or no queue"];
		return;
	}
	/* each try: the control (same program) and the case (another program) in turn, so the GPU's speed is shared */
	for (unsigned i = 0; i < OVERLAP_TRIES; i++) {
		for (unsigned k = 0; k < 2; k++) {
			uint32_t least, total, wrote;
			const uint32_t loops = 4096u << (i % 3);        /* 4,096..16,384 a column step, 8 steps: up to 131,072 */

			if (!overlap_try(q, target, first, second, k == 0, loops, &least, &total, &wrote, &problem)) {
				[t fail:@"try %u (%@): %@", i + 1, k == 0 ? @"the same program" : @"another program", problem];
				return;
			}
			if (total != cells || wrote != cells) {
				[t fail:@"try %u (%@): the first draw counted %u fragments and the second wrote %u (both should be %u)",
				    i + 1, k == 0 ? @"the same program" : @"another program", total, wrote, cells];
				return;
			}
			[(k == 0 ? same : other) addObject:[NSString stringWithFormat:@"%u", least]];
			if (least < total) {
				k == 0 ? sameOverlaps++ : otherOverlaps++;
			}
		}
	}
	NSString *numbers = [NSString stringWithFormat:@"the least count a second-draw fragment saw, of %u, try by try: "
	    "same program %@; another program %@", cells, [same componentsJoinedByString:@" "],
	    [other componentsJoinedByString:@" "]];

	if (!port) {
		[t skip:@"not the K40 port (no kern.hakios.gpu_hangs): other GPUs may run such draws together (%u of %u tries "
		    "overlapped with another program, %u of %u with the same): %@", otherOverlaps, OVERLAP_TRIES, sameOverlaps,
		    OVERLAP_TRIES, numbers];
		return;
	}
	if (otherOverlaps != 0) {
		[t fail:@"two draws of different programs ran on the GPU at once in %u of %u tries -- the precondition of the "
		    "Adreno 650 deadlock that hung Yamanote Rush (the port's driver waits for idle at each program change "
		    "unless boot-arg metal_fd_sync_prog=0): %@", otherOverlaps, OVERLAP_TRIES, numbers];
		return;
	}
	if (sameOverlaps == 0) {
		[t skip:@"draws of the same program never overlapped either, so this probe cannot see two draws at once "
		    "here: %@", numbers];
		return;
	}
	[t pass:@"a draw whose program changed never started before the one before it had ended (%u of %u tries with "
	    "the same program overlapped, as they may): %@", sameOverlaps, OVERLAP_TRIES, numbers];
}

/*
 * metal.mem.room (1.9 (67), 2026-12-25): room for what Apple Maps asks for. On the K40 port every MTLBuffer's and
 * MTLTexture's memory used to be made in ONE kernel address range, the kernel's range for big data buffers (about
 * 1.8-2.1 GB, shared by every app, IOSurfaces and the kernel's own data). After a few Metal apps it had no hole big
 * enough: Maps' 48 MB buffers and its 1125x2436 4x Depth32Float_Stencil8 texture were refused, and Maps drew no map.
 * The port's fix (boot-arg gpu_umem=1) makes big buffers in the app's own memory instead. This case asks for the same:
 * shared buffers of 48 MB (50,331,648 bytes, Maps' size), one at a time, until 32 (1.5 GB) are held, then Maps' depth
 * texture (4x, Private, render target); it stops at the first nil and FAILs with how far it got. Memory made the new
 * way must be coherent, so each buffer is checked as it is made: its first and last 4 KB zero on the CPU; the CPU's
 * words at 0, the middle and the end, and a word the CPU never touched (zero), copied by a blit into a small buffer;
 * 64 KB past the middle filled by a blit and read on the CPU, the words around it still zero. The texture: one pass
 * that clears depth to 0.5 and stencil to 0x5a, stored DontCare, must complete. All of it is let go before the case
 * returns. The app's footprint and its room before the memory limit are noted before and with everything held.
 * Skipped where the app's memory limit leaves less than all of it needs (1.9.1 (69)).
 */
#define ROOM_BUFFERS    32u
#define ROOM_MB         48u
#define ROOM_BYTES      ((NSUInteger)ROOM_MB << 20)     /* 50,331,648 */
#define ROOM_FILL       ((NSUInteger)64 << 10)          /* the GPU's fill, 64 KB past the middle */
#define ROOM_UNSET      0xa5a5a5a5u                     /* the copies' words before the GPU writes them */
/* what the CPU writes into buffer i (from 0) at place k (0, the middle, the end) */
#define ROOM_WORD(i, k) (0x6d650000u + ((uint32_t)(i) << 8) + (uint32_t)(k) + 1u)

/* the application's footprint (phys_footprint, what the memory limit counts) in MB; 0 when not known */
static unsigned long long
room_footprint_mb(void)
{
	task_vm_info_data_t info;
	mach_msg_type_number_t count = TASK_VM_INFO_COUNT;

	return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS ?
	    (unsigned long long)info.phys_footprint >> 20 : 0;
}

/*
 * Buffer i (from 0), just made: its first and last 4 KB zero; then, while *gpu, one command buffer -- the CPU's words
 * at 0, the middle and the end and a word a quarter in that the CPU never touched, copied by a blit into `words`, and
 * 64 KB past the middle filled with 0x40 + i -- each read on the CPU once it completed. nil when all is right, else
 * what is wrong (*gpu made NO when the command buffer did not complete: no more blits after it).
 */
static NSString *
room_check(id<MTLCommandQueue> q, id<MTLBuffer> big, id<MTLBuffer> words, unsigned i, BOOL *gpu)
{
	const NSUInteger n = big.length, fill = n / 2 + ROOM_FILL, at[4] = { 0, n / 2, n - 4, n / 4 };
	const uint8_t pattern = (uint8_t)(0x40 + i);
	unsigned char *bytes = big.contents;
	uint32_t *got = words.contents;
	NSString *problem = nil;
	size_t first = 0;
	unsigned wrong;

	if (bytes == NULL) {
		return @"its contents (the CPU's address of a shared buffer) are NULL";
	}
	for (unsigned k = 0; k < 2; k++) {
		const NSUInteger from = k == 0 ? 0 : n - 4096;

		if ((wrong = nonzero_bytes(bytes + from, 4096, &first)) != 0) {
			return [NSString stringWithFormat:@"new memory not zero at offset 0x%lx (0x%02x; %u of the %s 4 KB's "
			    "bytes not zero)", (unsigned long)(from + first), bytes[from + first], wrong, k == 0 ? "first" :
			    "last"];
		}
	}
	if (!*gpu) {
		return nil;
	}
	for (unsigned k = 0; k < 3; k++) {
		*(uint32_t *)(bytes + at[k]) = ROOM_WORD(i, k);
	}
	for (unsigned k = 0; k < 4; k++) {
		got[k] = ROOM_UNSET;
	}
	id<MTLCommandBuffer> b = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [b blitCommandEncoder];

	for (unsigned k = 0; k < 4; k++) {
		[e copyFromBuffer:big sourceOffset:at[k] toBuffer:words destinationOffset:k * 4 size:4];
	}
	[e fillBuffer:big range:NSMakeRange(fill, ROOM_FILL) value:pattern];
	[e endEncoding];
	if (!finish(b, &problem)) {
		*gpu = NO;
		return [NSString stringWithFormat:@"its blits (four word copies and a 64 KB fill): %@", problem];
	}
	for (unsigned k = 0; k < 3; k++) {
		if (got[k] != ROOM_WORD(i, k)) {
			return [NSString stringWithFormat:@"the CPU's word at 0x%lx did not reach the GPU (its copy read 0x%08x%@, "
			    "the CPU wrote 0x%08x)", (unsigned long)at[k], got[k], got[k] == ROOM_UNSET ? @": the copy wrote "
			    "nothing" : @"", ROOM_WORD(i, k)];
		}
	}
	if (got[3] != 0) {
		return [NSString stringWithFormat:@"new memory not zero for the GPU: its copy of the word at 0x%lx, which the "
		    "CPU never touched, read 0x%08x%@", (unsigned long)at[3], got[3], got[3] == ROOM_UNSET ?
		    @" (the copy wrote nothing)" : @""];
	}
	wrong = 0;
	for (NSUInteger k = 0; k < ROOM_FILL; k++) {
		if (bytes[fill + k] != pattern && wrong++ == 0) {
			first = k;
		}
	}
	if (wrong != 0) {
		const NSUInteger word = fill + (first & ~(size_t)3);

		return [NSString stringWithFormat:@"the GPU's fill did not arrive (word at 0x%lx = 0x%08x, the fill 0x%08x; %u "
		    "of its %lu bytes wrong)", (unsigned long)word, *(const uint32_t *)(bytes + word), pattern * 0x01010101u,
		    wrong, (unsigned long)ROOM_FILL];
	}
	if (*(const uint32_t *)(bytes + fill - 4) != 0 || *(const uint32_t *)(bytes + fill + ROOM_FILL) != 0) {
		return [NSString stringWithFormat:@"the GPU's fill at 0x%lx went past its 64 KB (the word before it 0x%08x, "
		    "the word after it 0x%08x; both should be 0)", (unsigned long)fill, *(const uint32_t *)(bytes + fill - 4),
		    *(const uint32_t *)(bytes + fill + ROOM_FILL)];
	}
	return nil;
}

static void
test_metal_mem_room(MetalTest *t)
{
	NSMutableArray<NSString *> *bad = [NSMutableArray array];
	NSString *firstWrong = nil, *texture = nil;
	unsigned made = 0, wrongBuffers = 0;
	BOOL gpu = YES, depthMade = NO;
	double slowest = 0, elapsed = 0;
	CFAbsoluteTime began;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	/*
	 * (1.9.1 (69)) Where the app has a memory limit and it leaves less than all of it needs (the buffers, the texture's
	 * ~55 MB and 256 MB besides), the system would end the app half way (jetsam): skipped. The K40 port sets no limit
	 * for it (os_proc_available_memory: about 2^31 MB).
	 */
	const size_t room = os_proc_available_memory(), need = (size_t)ROOM_BUFFERS * ROOM_BYTES + ((size_t)320 << 20);

	if (room < need) {
		[t skip:@"the app's memory limit leaves %zu MB, and this case needs about %zu MB (%u buffers of %u MB, the 4x "
		    "depth texture and room besides): the system would end the app before it was done", room >> 20, need >> 20,
		    ROOM_BUFFERS, ROOM_MB];
		return;
	}
	[t note:@"before: the app's footprint %llu MB, its room before the memory limit (os_proc_available_memory) %zu MB",
	    room_footprint_mb(), room >> 20];
	began = CFAbsoluteTimeGetCurrent();
	/* (everything made here, and the command buffers that hold on to it, let go at the pool's end) */
	@autoreleasepool {
		NSMutableArray<id<MTLBuffer>> *held = [NSMutableArray arrayWithCapacity:ROOM_BUFFERS];
		id<MTLCommandQueue> q = [g_device newCommandQueue];
		id<MTLBuffer> words = [g_device newBufferWithLength:16 options:MTLResourceStorageModeShared];

		if (q == nil || words == nil) {
			[t fail:@"no queue or no 16-byte buffer for the copies"];
			return;
		}
		for (unsigned i = 0; i < ROOM_BUFFERS; i++) {
			const CFAbsoluteTime asked = CFAbsoluteTimeGetCurrent();
			id<MTLBuffer> big = [g_device newBufferWithLength:ROOM_BYTES options:MTLResourceStorageModeShared];
			NSString *wrong;

			slowest = MAX(slowest, CFAbsoluteTimeGetCurrent() - asked);
			if (big == nil) {
				break;
			}
			[held addObject:big];
			made++;
			if ((wrong = room_check(q, big, words, i, &gpu)) != nil && wrongBuffers++ == 0) {
				firstWrong = [NSString stringWithFormat:@"buffer %u: %@", i + 1, wrong];
			}
		}
		/* Maps' depth texture, once all the buffers are there */
		if (made == ROOM_BUFFERS) {
			MTLTextureDescriptor *d = [MTLTextureDescriptor
			    texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:1125 height:2436
			    mipmapped:NO];
			MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
			NSString *problem = nil;

			d.textureType = MTLTextureType2DMultisample;
			d.sampleCount = 4;
			d.storageMode = MTLStorageModePrivate;
			d.usage = MTLTextureUsageRenderTarget;
			id<MTLTexture> depth = [g_device newTextureWithDescriptor:d];

			if (depth == nil) {
				texture = @"-newTextureWithDescriptor: returned nil";
			} else {
				depthMade = YES;
				p.depthAttachment.texture = depth;
				p.depthAttachment.loadAction = MTLLoadActionClear;
				p.depthAttachment.clearDepth = 0.5;
				p.depthAttachment.storeAction = MTLStoreActionDontCare;
				p.stencilAttachment.texture = depth;
				p.stencilAttachment.loadAction = MTLLoadActionClear;
				p.stencilAttachment.clearStencil = 0x5a;
				p.stencilAttachment.storeAction = MTLStoreActionDontCare;
				id<MTLCommandBuffer> b = [q commandBuffer];
				id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:p];

				if (e == nil) {
					texture = @"made, but no render encoder for its pass";
				} else {
					[e endEncoding];
					if (!finish(b, &problem)) {
						texture = [NSString stringWithFormat:@"made, but its pass (depth cleared to 0.5, stencil "
						    "to 0x5a) failed: %@", problem];
					}
				}
			}
		}
		elapsed = CFAbsoluteTimeGetCurrent() - began;
		[t note:@"with %u buffers of %u MB%@ held: the app's footprint %llu MB, its room before the memory limit "
		    "%zu MB", made, ROOM_MB, depthMade ? @" and the 4x depth texture" : @"", room_footprint_mb(),
		    os_proc_available_memory() >> 20];
		[held removeAllObjects];
	}
	if (made < ROOM_BUFFERS) {
		[bad addObject:[NSString stringWithFormat:@"made %u of %u buffers of %u MB (%u MB) before "
		    "-newBufferWithLength: returned nil; the 4x depth texture: not tried", made, ROOM_BUFFERS, ROOM_MB,
		    made * ROOM_MB]];
	} else if (texture != nil) {
		[bad addObject:[NSString stringWithFormat:@"made all %u buffers of %u MB (%u MB); the 4x depth texture "
		    "(1125x2436 Depth32Float_Stencil8, Private, render target): %@", ROOM_BUFFERS, ROOM_MB,
		    ROOM_BUFFERS * ROOM_MB, texture]];
	}
	if (firstWrong != nil) {
		[bad addObject:[NSString stringWithFormat:@"%@ (%u of the %u buffers made wrong%@)", firstWrong, wrongBuffers,
		    made, gpu ? @"" : @"; no blits after the command buffer that failed"]];
	}
	if (bad.count != 0) {
		[t fail:@"%@, in %.2f s -- what Apple Maps asked for (on the K40 port's old kernel all Metal memory came from "
		    "one kernel range shared by every app, and Maps drew no map; boot-arg gpu_umem=1 makes big buffers in the "
		    "app's own memory)", [bad componentsJoinedByString:@"; "], elapsed];
		return;
	}
	[t pass:@"made %u buffers of %u MB (%u MB) and Maps' 4x depth texture (1125x2436 Depth32Float_Stencil8) in %.2f s "
	    "(the slowest buffer %.0f ms), every check right: new memory zero (each buffer's first and last 4 KB on the "
	    "CPU, a word the CPU never touched in a GPU copy), the CPU's words at 0, the middle and the end copied by the "
	    "GPU, the GPU's 64 KB fill read back by the CPU, and the texture's pass (depth cleared to 0.5, stencil to "
	    "0x5a) completed", ROOM_BUFFERS, ROOM_MB, ROOM_BUFFERS * ROOM_MB, elapsed, slowest * 1000];
}

/*
 *   metal.signed.base     an indexed draw whose base vertex is negative
 *   metal.vertex.stride   the vertex layout's stride given with each binding (iOS 17)
 */
static void
test_metal_signed_base(MetalTest *t)
{
	/* Each of the 4 rows must contain four RGBA8 pixels FF 00 00 FF.
	 * Only the effective IDs 0,1,2 form the oversized triangle. An unadjusted
	 * index or an underflow goes to its centre, never outside a lookup table. */
	NSString *source = @"#include <metal_stdlib>\n"
	    "using namespace metal;\n"
	    "struct Out { float4 p [[position]]; };\n"
	    "vertex Out sb_v(uint v [[vertex_id]]) {\n"
	    "    Out o;\n"
	    "    float2 xy = v == 0u ? float2(-1,-1) : v == 1u ? float2(3,-1) :\n"
	    "                v == 2u ? float2(-1,3) : float2(0,0);\n"
	    "    o.p = float4(xy, 0, 1);\n"
	    "    return o;\n"
	    "}\n"
	    "fragment float4 sb_f() { return float4(1,0,0,1); }\n";
	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	NSError *error = nil;
	id<MTLLibrary> lib = [g_device newLibraryWithSource:source options:nil error:&error];
	if (lib == nil) {
		[t fail:@"signed base MSL: %@", error.localizedDescription ?: @"no library"];
		return;
	}
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	id<MTLFunction> vf = [lib newFunctionWithName:@"sb_v"];
	id<MTLFunction> ff = [lib newFunctionWithName:@"sb_f"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	if (!vf || !ff) {
		[t fail:@"signed base MSL missing sb_v or sb_f"];
		return;
	}
	pd.vertexFunction = vf;
	pd.fragmentFunction = ff;
	error = nil;
	id<MTLRenderPipelineState> pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&error];
	if (pipeline == nil) {
		[t fail:@"signed base pipeline: %@", error.localizedDescription ?: @"refused without error"];
		return;
	}
	const uint16_t indices[] = { 3, 4, 5 };
	id<MTLBuffer> ib = [g_device newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	    width:4 height:4 mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget;
	td.storageMode = MTLStorageModeShared;
	id<MTLTexture> rt = [g_device newTextureWithDescriptor:td];
	id<MTLCommandBuffer> cb = [[g_device newCommandQueue] commandBuffer];
	if (!ib || !rt || !cb) {
		[t fail:@"signed base: missing %@", !ib ? @"index buffer" : !rt ? @"4x4 target" : @"command buffer"];
		return;
	}
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = rt;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
	if (!enc) {
		[t fail:@"signed base: no render encoder"];
		return;
	}
	[enc setRenderPipelineState:pipeline];
	[enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16
	    indexBuffer:ib indexBufferOffset:0 instanceCount:1 baseVertex:-3 baseInstance:0];
	[enc endEncoding];
	NSString *problem = nil;
	if (!finish(cb, &problem)) {
		[t fail:@"indexed ushort 3,4,5 baseVertex -3: %@", problem];
		return;
	}
	uint8_t pixels[4][4][4];
	memset(pixels, 0xcd, sizeof(pixels));
	[rt getBytes:pixels bytesPerRow:sizeof(pixels[0]) fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
	for (unsigned y = 0; y < 4; ++y) {
		for (unsigned x = 0; x < 4; ++x) {
			const uint8_t *p = pixels[y][x];
			if (p[0] != 255 || p[1] || p[2] || p[3] != 255) {
				[t fail:@"baseVertex -3 at (%u,%u): %02x %02x %02x %02x, expected ff 00 00 ff",
				    x, y, p[0], p[1], p[2], p[3]];
				return;
			}
		}
	}
	[t pass:@"ushort 3,4,5 + baseVertex -3 gave vertex IDs 0,1,2 and 16 red pixels"];
}

static void
test_metal_vertex_stride(MetalTest *t)
{
	/* Every RGBA8 row must be FF 00 00 FF | FF 00 00 FF | 00 FF 00 FF | 00 FF 00 FF.
	 * The halves use one pipeline, one pass and two guarded ranges of one buffer.
	 * Blue marks a missed pixel, magenta a bad normalized alpha (including padding). */
	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	/* MTLBufferLayoutStrideDynamic, which this SDK predates. It is a constant of Metal's headers, not a symbol of Metal. */
	const NSUInteger dynamicStride = NSUIntegerMax;
	SEL bind = sel_registerName("setVertexBuffer:offset:attributeStride:atIndex:");
	typedef void (*BindVertexStride)(id, SEL, id<MTLBuffer>, NSUInteger, NSUInteger, NSUInteger);
	if (![NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){ 17, 0, 0 }]) {
		[t skip:@"dynamic vertex stride needs iOS 17"];
		return;
	}
	NSString *source = @"#include <metal_stdlib>\n"
	    "using namespace metal;\n"
	    "struct In { float2 xy [[attribute(0)]]; float4 c [[attribute(1)]]; };\n"
	    "struct Out { float4 p [[position]]; float4 c; };\n"
	    "vertex Out vs_v(In i [[stage_in]]) {\n"
	    "    Out o;\n"
	    "    o.p = float4(i.xy, 0, 1);\n"
	    "    o.c = i.c.a == 1.0f ? i.c : float4(1,0,1,1);\n"
	    "    return o;\n"
	    "}\n"
	    "fragment float4 vs_f(Out i [[stage_in]]) { return i.c; }\n";
	NSError *error = nil;
	id<MTLLibrary> lib = [g_device newLibraryWithSource:source options:nil error:&error];
	if (!lib) {
		[t fail:@"dynamic stride MSL: %@", error.localizedDescription ?: @"no library"];
		return;
	}
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	vd.attributes[0].format = MTLVertexFormatFloat2;
	vd.attributes[0].bufferIndex = 0;
	vd.attributes[0].offset = 0;
	vd.attributes[1].format = MTLVertexFormatUChar4Normalized;
	vd.attributes[1].bufferIndex = 0;
	vd.attributes[1].offset = 8;
	vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;
	vd.layouts[0].stepRate = 1;
	vd.layouts[0].stride = dynamicStride;
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	id<MTLFunction> vf = [lib newFunctionWithName:@"vs_v"];
	id<MTLFunction> ff = [lib newFunctionWithName:@"vs_f"];
	pd.vertexDescriptor = vd;
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	if (!vf || !ff) {
		[t fail:@"dynamic stride MSL missing vs_v or vs_f"];
		return;
	}
	pd.vertexFunction = vf;
	pd.fragmentFunction = ff;
	error = nil;
	id<MTLRenderPipelineState> pipeline = [g_device newRenderPipelineStateWithDescriptor:pd error:&error];
	if (!pipeline) {
		[t fail:@"dynamic layout pipeline: %@", error.localizedDescription ?: @"refused without error"];
		return;
	}
	const float xy[3][2] = { { -1, -1 }, { 3, -1 }, { -1, 3 } };
	const uint8_t rgba[2][4] = { { 255, 0, 0, 255 }, { 0, 255, 0, 255 } };
	const NSUInteger stride[2] = { 12, 16 };
	uint8_t bytes[2][64];
	memset(bytes, 0x42, sizeof(bytes)); /* Both ranges fit even a stale 16-byte stride. */
	for (unsigned half = 0; half < 2; ++half) {
		for (unsigned v = 0; v < 3; ++v) {
			uint8_t *row = bytes[half] + v * stride[half];
			memcpy(row, xy[v], sizeof(xy[v]));
			memcpy(row + 8, rgba[half], 4);
		}
	}
	id<MTLBuffer> vb = [g_device newBufferWithBytes:bytes length:sizeof(bytes) options:MTLResourceStorageModeShared];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	    width:4 height:4 mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget;
	td.storageMode = MTLStorageModeShared;
	id<MTLTexture> rt = [g_device newTextureWithDescriptor:td];
	id<MTLCommandBuffer> cb = [[g_device newCommandQueue] commandBuffer];
	if (!vb || !rt || !cb) {
		[t fail:@"dynamic stride: missing %@", !vb ? @"vertex buffer" : !rt ? @"4x4 target" : @"command buffer"];
		return;
	}
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = rt;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
	if (!enc) {
		[t fail:@"dynamic stride: no render encoder"];
		return;
	}
	SEL offset = sel_registerName("setVertexBufferOffset:attributeStride:atIndex:");
	SEL binds = sel_registerName("setVertexBuffers:offsets:attributeStrides:withRange:");
	SEL data = sel_registerName("setVertexBytes:length:attributeStride:atIndex:");
	SEL entries[] = {bind, offset, binds, data};
	typedef void (*Move)(id, SEL, NSUInteger, NSUInteger, NSUInteger);
	typedef void (*Range)(id, SEL, const id<MTLBuffer> __unsafe_unretained *, const NSUInteger *, const NSUInteger *, NSRange);
	typedef void (*Bytes)(id, SEL, const void *, NSUInteger, NSUInteger, NSUInteger);
	for (unsigned i = 0; i < 4; i++) {
		if (![enc respondsToSelector:entries[i]]) {
			[enc endEncoding];
			[t fail:@"encoder missing %@", NSStringFromSelector(entries[i])];
			return;
		}
	}
	[enc setRenderPipelineState:pipeline];
	/* Each quadrant has its own bind. An ordinary offset move that forgets
	 * to change the stride would give the top right quadrant stale values. */
	id<MTLBuffer> __unsafe_unretained one[1] = {vb};
	const NSUInteger zero[] = {0};
	for (unsigned part = 0; part < 4; ++part) {
		[enc setScissorRect:(MTLScissorRect){ 2 * (part & 1), 2 * (part >> 1), 2, 2 }];
		switch (part) {
		case 0: ((BindVertexStride)objc_msgSend)(enc, bind, vb, 0, stride[0], 0); break;
		case 1: ((Move)objc_msgSend)(enc, offset, sizeof(bytes[0]), stride[1], 0); break;
		case 2: ((Range)objc_msgSend)(enc, binds, one, zero, stride, NSMakeRange(0, 1)); break;
		case 3: ((Bytes)objc_msgSend)(enc, data, bytes[1], sizeof(bytes[1]), stride[1], 0); break;
		}
		[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	}
	[enc endEncoding];
	NSString *problem = nil;
	if (!finish(cb, &problem)) {
		[t fail:@"dynamic stride 12 then 16: %@", problem];
		return;
	}
	uint8_t pixels[4][4][4];
	memset(pixels, 0xcd, sizeof(pixels));
	[rt getBytes:pixels bytesPerRow:sizeof(pixels[0]) fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
	for (unsigned y = 0; y < 4; ++y) {
		for (unsigned x = 0; x < 4; ++x) {
			const uint8_t *p = pixels[y][x], *expected = rgba[x / 2];
			if (memcmp(p, expected, 4)) {
				[t fail:@"stride %lu at (%u,%u): %02x %02x %02x %02x, expected %02x %02x 00 ff",
				    (unsigned long)stride[x / 2], x, y, p[0], p[1], p[2], p[3], expected[0], expected[1]];
				return;
			}
		}
	}
	[t pass:@"one dynamic layout and pass: stride 12 left red, stride 16 right green, all 16 pixels"];
}

/*
 * Indirect command buffers, written by the CPU. Execute slots [1,5) twice. Slots 0 and 5 hold live guard commands outside
 * the range. After the first completion only slot 3 is reset, the output is cleared and the same buffer is replayed: slots
 * 1 and 4 must survive both the empty slot 2 and the partial reset. A device that does not promise them says so by its
 * family (Apple3 for draws, Apple4 for dispatches).
 */
static BOOL
icb_made(MetalTest *t, id icb, MTLGPUFamily family, NSString *chip)
{
	if (icb != nil) {
		return YES;
	}
	if ([g_device supportsFamily:family]) {
		[t fail:@"no indirect command buffer from a device of the %@'s family", chip];
	} else {
		[t skip:@"indirect command buffers begin with the %@, and this device answers for an older one", chip];
	}
	return NO;
}

static void
test_metal_icb_compute(MetalTest *t)
{
	/* Six disjoint 256-byte blocks. Slot s launches (s+1) groups of 2.
	 * For i in 0..(2*(s+1)-1), bytes at s*256 + 4*i on little-endian iOS
	 * must be [i,00,34,12]. All other bytes, including tails, stay A5.
	 * Active word counts before reset: 0,4,0,8,10,0. After: 0,4,0,0,10,0.
	 * No dispatch depends on another dispatch's writes. */
	enum { Slots = 6, Block = 256 };
	if (!g_device) {
		[t skip:@"no device"];
		return;
	}
	MTLIndirectCommandBufferDescriptor *desc = [MTLIndirectCommandBufferDescriptor new];
	/* iPhoneOS16.5.sdk names the threadgroups bit ConcurrentDispatch.
	 * ConcurrentDispatchThreads is a different operation. */
	desc.commandTypes = MTLIndirectCommandTypeConcurrentDispatch;
	desc.inheritPipelineState = YES;
	desc.inheritBuffers = NO;
	desc.maxKernelBufferBindCount = 1;
	id<MTLIndirectCommandBuffer> icb = [g_device newIndirectCommandBufferWithDescriptor:desc
	    maxCommandCount:Slots options:0];
	if (!icb_made(t, icb, MTLGPUFamilyApple4, @"A11")) {
		return;
	}
	NSString *source = @"#include <metal_stdlib>\n"
	    "using namespace metal;\n"
	    "kernel void icb_c(device uint *out [[buffer(0)]], uint x [[thread_position_in_grid]]) {\n"
	    "    out[x] = 0x12340000u + x;\n"
	    "}\n";
	NSError *error = nil;
	id<MTLLibrary> lib = [g_device newLibraryWithSource:source options:nil error:&error];
	MTLComputePipelineDescriptor *pd = [MTLComputePipelineDescriptor new];
	pd.computeFunction = [lib newFunctionWithName:@"icb_c"];
	pd.supportIndirectCommandBuffers = YES;
	if (!pd.computeFunction) {
		[t fail:@"compute ICB shader icb_c: %@", error.localizedDescription ?: @"missing function"];
		return;
	}
	error = nil;
	id<MTLComputePipelineState> pso = [g_device newComputePipelineStateWithDescriptor:pd
	    options:MTLPipelineOptionNone reflection:NULL error:&error];
	if (!pso) {
		[t fail:@"compute ICB pipeline: %@", error.localizedDescription ?: @"refused without error"];
		return;
	}
	if (!pso.supportIndirectCommandBuffers) {
		[t fail:@"compute pipeline did not retain supportIndirectCommandBuffers=YES"];
		return;
	}
	id<MTLBuffer> output = [g_device newBufferWithLength:Slots * Block options:MTLResourceStorageModeShared];
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	if (!output.contents || !queue) {
		[t fail:@"compute ICB: missing %@", !output.contents ? @"output" : @"queue"];
		return;
	}
	[icb resetWithRange:NSMakeRange(0, Slots)];
	for (unsigned s = 0; s < Slots; ++s) {
		if (s == 2) continue;
		id<MTLIndirectComputeCommand> cmd = [icb indirectComputeCommandAtIndex:s];
		if (!cmd) {
			[t fail:@"compute ICB missing command %u", s];
			return;
		}
		[cmd setKernelBuffer:output offset:s * Block atIndex:0];
		[cmd concurrentDispatchThreadgroups:MTLSizeMake(s + 1, 1, 1) threadsPerThreadgroup:MTLSizeMake(2, 1, 1)];
	}
	for (unsigned round = 0; round < 2; ++round) {
		if (round) [icb resetWithRange:NSMakeRange(3, 1)];
		memset(output.contents, 0xa5, Slots * Block);
		id<MTLCommandBuffer> cb = [queue commandBuffer];
		id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
		if (!enc) {
			[t fail:@"compute ICB round %u: no command buffer or encoder", round + 1];
			return;
		}
		[enc setComputePipelineState:pso];
		[enc useResource:output usage:MTLResourceUsageWrite];
		[enc executeCommandsInBuffer:icb withRange:NSMakeRange(1, 4)];
		[enc endEncoding];
		NSString *problem = nil;
		if (!finish(cb, &problem)) {
			[t fail:@"compute ICB round %u: %@", round + 1, problem];
			return;
		}
		const uint32_t *words = output.contents;
		for (unsigned s = 0; s < Slots; ++s) {
			BOOL live = s == 1 || s == 4 || (s == 3 && !round);
			for (unsigned i = 0; i < Block / sizeof(uint32_t); ++i) {
				uint32_t want = live && i < 2 * (s + 1) ? 0x12340000u + i : 0xa5a5a5a5u;
				uint32_t got = words[s * (Block / sizeof(uint32_t)) + i];
				if (got != want) {
					[t fail:@"compute ICB round %u slot %u word %u: %08x, expected %08x",
					    round + 1, s, i, got, want];
					return;
				}
			}
		}
	}
	[t pass:@"ICB [1,5) wrote 4/8/10 words in slots 1/3/4, then 4/0/10 after reset. All guards intact"];
}

static void
test_metal_icb_render(MetalTest *t)
{
	/* RGBA8, eight columns by four rows. Each row must be
	 *   blue red blue green  yellow blue blue blue
	 *   blue red blue blue   yellow blue blue blue  (after reset).
	 * B=00 00 FF FF, R=FF 00 00 FF, G=00 FF 00 FF, Y=FF FF 00 FF.
	 * A guard draw is magenta, and so is slot 2, whose instanceCount 0 must draw nothing. The column comes from [[instance_id]],
	 * the colour from the buffer offset encoded on the individual command. */
	enum { Slots = 6, Block = 256, W = 8, H = 4 };
	if (!g_device) {
		[t skip:@"no device"];
		return;
	}
	MTLIndirectCommandBufferDescriptor *desc = [MTLIndirectCommandBufferDescriptor new];
	desc.commandTypes = MTLIndirectCommandTypeDraw;
	desc.inheritPipelineState = YES;
	desc.inheritBuffers = NO;
	desc.maxVertexBufferBindCount = 1;
	desc.maxFragmentBufferBindCount = 0;
	id<MTLIndirectCommandBuffer> icb = [g_device newIndirectCommandBufferWithDescriptor:desc
	    maxCommandCount:Slots options:0];
	if (!icb_made(t, icb, MTLGPUFamilyApple3, @"A9")) {
		return;
	}
	NSString *source = @"#include <metal_stdlib>\n"
	    "using namespace metal;\n"
	    "struct ICBOut { float4 pos [[position]]; float4 color; };\n"
	    "vertex ICBOut icb_v(uint v [[vertex_id]], uint s [[instance_id]],\n"
	    "                    constant float4 &col [[buffer(0)]]) {\n"
	    "    float right = (v == 1u || v == 4u || v == 5u) ? 1.0f : 0.0f;\n"
	    "    float y = (v == 0u || v == 1u || v == 4u) ? -1.0f : 1.0f;\n"
	    "    ICBOut o;\n"
	    "    o.pos = float4((float(s) + right) * 0.25f - 1.0f, y, 0.0f, 1.0f);\n"
	    "    o.color = col;\n"
	    "    return o;\n"
	    "}\n"
	    "fragment float4 icb_f(ICBOut i [[stage_in]]) { return i.color; }\n";
	NSError *error = nil;
	id<MTLLibrary> lib = [g_device newLibraryWithSource:source options:nil error:&error];
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"icb_v"];
	pd.fragmentFunction = [lib newFunctionWithName:@"icb_f"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	pd.supportIndirectCommandBuffers = YES;
	if (!pd.vertexFunction || !pd.fragmentFunction) {
		[t fail:@"render ICB shaders icb_v/icb_f: %@", error.localizedDescription ?: @"missing function"];
		return;
	}
	error = nil;
	id<MTLRenderPipelineState> pso = [g_device newRenderPipelineStateWithDescriptor:pd error:&error];
	if (!pso) {
		[t fail:@"render ICB pipeline: %@", error.localizedDescription ?: @"refused without error"];
		return;
	}
	if (!pso.supportIndirectCommandBuffers) {
		[t fail:@"render pipeline did not retain supportIndirectCommandBuffers=YES"];
		return;
	}
	id<MTLBuffer> colors = [g_device newBufferWithLength:Slots * Block options:MTLResourceStorageModeShared];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	    width:W height:H mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	td.usage = MTLTextureUsageRenderTarget;
	id<MTLTexture> target = [g_device newTextureWithDescriptor:td];
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	if (!colors.contents || !target || !queue) {
		[t fail:@"render ICB: missing %@", !colors.contents ? @"colors" :
		    !target ? @"RGBA8 target" : @"queue"];
		return;
	}
	const float palette[Slots][4] = {
		{1,0,1,1}, {1,0,0,1}, {1,0,1,1}, {0,1,0,1}, {1,1,0,1}, {1,0,1,1},
	};
	memset(colors.contents, 0, Slots * Block);
	[icb resetWithRange:NSMakeRange(0, Slots)];
	for (unsigned s = 0; s < Slots; ++s) {
		memcpy((uint8_t *)colors.contents + s * Block, palette[s], sizeof(palette[s]));
		id<MTLIndirectRenderCommand> cmd = [icb indirectRenderCommandAtIndex:s];
		if (!cmd) {
			[t fail:@"render ICB missing command %u", s];
			return;
		}
		[cmd setVertexBuffer:colors offset:s * Block atIndex:0];
		[cmd drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6
		    instanceCount:s == 2 ? 0 : 1 baseInstance:s];
	}
	const uint8_t blue[4] = {0, 0, 255, 255}, red[4] = {255, 0, 0, 255};
	const uint8_t green[4] = {0, 255, 0, 255}, yellow[4] = {255, 255, 0, 255};
	for (unsigned round = 0; round < 2; ++round) {
		if (round) [icb resetWithRange:NSMakeRange(3, 1)];
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
		pass.colorAttachments[0].texture = target;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLCommandBuffer> cb = [queue commandBuffer];
		id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
		if (!enc) {
			[t fail:@"render ICB round %u: no command buffer or encoder", round + 1];
			return;
		}
		[enc setRenderPipelineState:pso];
		[enc useResource:colors usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
		[enc executeCommandsInBuffer:icb withRange:NSMakeRange(1, 4)];
		[enc endEncoding];
		NSString *problem = nil;
		if (!finish(cb, &problem)) {
			[t fail:@"render ICB round %u: %@", round + 1, problem];
			return;
		}
		uint8_t pixels[H][W][4];
		memset(pixels, 0xcd, sizeof(pixels));
		[target getBytes:pixels bytesPerRow:sizeof(pixels[0]) fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		for (unsigned y = 0; y < H; ++y) {
			for (unsigned x = 0; x < W; ++x) {
				const uint8_t *p = pixels[y][x];
				const uint8_t *want = x == 1 ? red : x == 3 && !round ? green : x == 4 ? yellow : blue;
				if (memcmp(p, want, 4)) {
					[t fail:@"render ICB round %u (%u,%u): %02x %02x %02x %02x, expected %02x %02x %02x %02x",
					    round + 1, x, y, p[0], p[1], p[2], p[3], want[0], want[1], want[2], want[3]];
					return;
				}
			}
		}
	}
	[t pass:@"ICB [1,5) drew columns 1/3/4 by baseInstance, then 1/4 after reset. All 64 pixels matched"];
}

static const struct {
	const char *ident;
	void (*run)(MetalTest *);
} g_tests[] = {
	{ "system", test_system },
	{ "app.no_opengles", test_no_opengles },
	{ "gpu.service", test_gpu_service },
	{ "gpu.params", test_gpu_params },
	/* (build 50: the speeds and supply levels the GPU runs at, said; gpu.hangs, the very last, judges the hangs) */
	{ "gpu.supply", test_gpu_supply },
	{ "metal.services", test_metal_services },
	{ "metal.private", test_metal_private },
	{ "metal.adddevice", test_metal_adddevice },
	{ "metal.device", test_metal_device },
	{ "metal.register", test_metal_register },
	{ "metal.queue70", test_metal_queue70 },
	{ "metal.clear.offscreen", test_metal_clear_offscreen },
	{ "metal.clear.layer", test_metal_clear_layer },
	{ "metal.triangle.offscreen", test_metal_triangle_offscreen },
	{ "metal.triangle.layer", test_metal_triangle_layer },
	{ "metal.compute", test_metal_compute },
	{ "metal.compute.unorm8", test_metal_compute8 },
	{ "metal.lib", test_metal_lib },
	{ "metal.vertex", test_metal_vertex },
	{ "metal.vbuffer", test_metal_vbuffer },
	{ "metal.texture", test_metal_texture },
	{ "metal.compressed", test_metal_compressed },
	{ "metal.packed32", test_metal_packed32 },
	{ "metal.blend", test_metal_blend },
	{ "metal.viewport", test_metal_viewport },
	{ "metal.scissor", test_metal_scissor },
	{ "metal.cull", test_metal_cull },
	{ "metal.clip", test_metal_clip },
	{ "metal.blendcolor", test_metal_blendcolor },
	{ "metal.indirect", test_metal_indirect },
	{ "metal.heap", test_metal_heap },
	{ "metal.indirect.dispatch", test_metal_indirect_dispatch },
	{ "metal.depth", test_metal_depth },
	{ "metal.msaa", test_metal_msaa },
	{ "metal.iota", test_metal_iota },
	{ "metal.event", test_metal_event },
	{ "metal.add", test_metal_add },
	{ "metal.gradient", test_metal_gradient },
	{ "metal.sizes", test_metal_sizes },
	{ "metal.gradient.n", test_metal_gradient_n },
	{ "metal.gradient16", test_metal_gradient16 },
	{ "metal.store.uint", test_metal_store_uint },
	{ "metal.reduce", test_metal_reduce },
	{ "metal.constants", test_metal_constants },
	{ "metal.blit", test_metal_blit },
	{ "metal.blit.copy", test_metal_blit_copy },
	{ "metal.view.range", test_metal_view_range },
	{ "metal.mipmaps", test_metal_mipmaps },
	{ "metal.spritekit", test_metal_spritekit },
	{ "metal.scenekit", test_metal_scenekit },
	{ "metal.mtkview", test_metal_mtkview },
	{ "metal.engine", test_metal_engine },
	{ "metal.engine.screen", test_metal_engine_screen },
	{ "metal.engine.screen2", test_metal_engine_screen2 },
	{ "metal.features", test_metal_features },
	{ "metal.parallel", test_metal_parallel },
	{ "metal.swizzle", test_metal_swizzle },
	{ "metal.vertex.texture", test_metal_vertex_texture },
	{ "metal.mps", test_metal_mps },
	{ "mps.histogram", test_mps_histogram },
	{ "mps.blur", test_mps_blur },
	{ "mps.convolution", test_mps_convolution },
	{ "mps.scale", test_mps_scale },
	{ "mps.probe", test_mps_probe },
	{ "metal.cvtexture", test_metal_cvtexture },
	{ "metal.msaa.stencil", test_metal_msaa_stencil },
	{ "metal.stencil.levels", test_metal_stencil_levels },
	{ "metal.stencil.ref", test_metal_stencil_ref },
	{ "metal.fresh.contents", test_metal_fresh_contents },
	{ "metal.stencil.edges", test_metal_stencil_edges },
	/* (build 60: Maps' satellite pass -- its 4x pass at the screen's size, one scene drawn eight ways) */
	{ "metal.maps.satellite", test_metal_maps_satellite },
	{ "metal.restart", test_metal_restart },
	{ "metal.enqueue", test_metal_enqueue },
	{ "metal.status", test_metal_status },
	{ "metal.mrt.clear", test_metal_mrt_clear },
	{ "metal.lod.clamp", test_metal_lod_clamp },
	{ "metal.depth.clamp", test_metal_depth_clamp },
	{ "metal.refused.skip", test_metal_refused_skip },
	{ "metal.dontcare", test_metal_dontcare },
	{ "metal.setbytes.many", test_metal_setbytes_many },
	{ "metal.simd", test_metal_simd },
	{ "metal.dispatch.nonuniform", test_metal_nonuniform },
	{ "metal.dispatch.nonuniform.grid", test_metal_nonuniform_grid },
	{ "metal.functions.more", test_metal_more_functions },
	{ "metal.pointer.loop", test_metal_pointer_loop },
	{ "metal.bitcast.repack", test_metal_repack },
	{ "metal.cube.write", test_metal_cube_write },
	{ "metal.cube.read", test_metal_cube_read },
	{ "metal.atomic.cmpxchg", test_metal_atomic_cmpxchg },
	{ "metal.threadgroup.multi", test_metal_threadgroup_multi },
	{ "metal.point.coord", test_metal_point_coord },
	{ "metal.const.array", test_metal_const_array },
	{ "metal.occlusion", test_metal_occlusion },
	{ "metal.msaa.memoryless", test_metal_msaa_memoryless },
	{ "metal.msaa.drawable", test_metal_msaa_drawable },
	{ "metal.msaa.screen", test_metal_msaa_screen },
	{ "metal.msaa.many", test_metal_msaa_many },
	{ "metal.msaa.many.screen", test_metal_msaa_many_screen },
	{ "metal.msaa.depth", test_metal_msaa_depth },
	{ "metal.msaa.depth.screen", test_metal_msaa_depth_screen },
	{ "metal.msaa.chain", test_metal_msaa_chain },
	{ "metal.msaa.chain.screen", test_metal_msaa_chain_screen },
	{ "metal.msaa.vsout", test_metal_msaa_vsout },
	{ "metal.api", test_metal_api },
	/* (build 32, W10 P3.4: last, so that one of them taking the application down hides none of the others) */
	{ "metal.simd2", test_metal_simd2 },
	{ "metal.simdmatrix", test_metal_simdmatrix },
	{ "metal.samplepos", test_metal_samplepos },
	/* (build 34, W12: what a Unity game showed -- three of its fixes, then what a frame costs, control first; the
	 * stress last and only from the Stress button) */
	{ "metal.stencil.view", test_metal_stencil_view },
	{ "metal.vertex.widen", test_metal_vertex_widen },
	{ "metal.local.arrays", test_metal_local_arrays },
	{ "metal.perf.control", test_metal_perf_control },
	{ "metal.perf.arrays", test_metal_perf_arrays },
	{ "metal.perf.toon", test_metal_perf_toon },
	/* (build 41: the driver bugs the Scene tab found on 12-22, each bug's class a case) */
	{ "metal.sampler.index", test_metal_sampler_index },
	{ "metal.varying.matrix", test_metal_varying_matrix },
	{ "metal.target.float", test_metal_target_float },
	{ "metal.sample.edge", test_metal_sample_edge },
	{ "metal.texture3d", test_metal_texture3d },
	{ "metal.packed16", test_metal_packed16 },
	/* (build 47: Metal features against expected results -- what Yamanote Rush draws, and Apple's own answers) */
	{ "metal.msaa.memory", test_metal_msaa_memory },
	{ "metal.ui.text", test_metal_ui_text },
	{ "metal.apple.stencil.refs", test_metal_apple_stencil_refs },
	{ "metal.apple.stencil.masks", test_metal_apple_stencil_masks },
	{ "metal.apple.ds.copy", test_metal_apple_ds_copy },
	{ "metal.apple.packed.read", test_metal_apple_packed_read },
	/* (build 48: Yamanote Rush's UI mask -- a fragment stage that skips a vertex output or orders them otherwise) */
	{ "metal.varyings.names", test_metal_varyings_names },
	/* (build 49: Yamanote Rush's strips -- a 4x colour-only pass whose bins fill the GMEM, every pixel checked) */
	{ "metal.msaa.bins", test_metal_msaa_bins },
	/* (build 57: Yamanote Rush's rain -- a 4x pass resolved in the tiles, loaded by the next pass) */
	{ "metal.msaa.reload", test_metal_msaa_reload },
	/* (build 65: Yamanote Rush's GPU hang -- its precondition, two draws of different programs running at once) */
	{ "metal.prog.overlap", test_metal_prog_overlap },
	/* (build 74: hakios-alioth #19's games -- a Depth32Float and a Stencil8 as two attachments of one pass) */
	{ "metal.depth.split", test_metal_depth_split },
	{ "metal.clip.one", test_metal_clip_one },
	{ "metal.lod.query", test_metal_lod_query },
	{ "metal.pack.srgb", test_metal_pack_srgb },
	{ "metal.ints.more", test_metal_ints_more },
	{ "metal.quad.index", test_metal_quad_index },
	{ "metal.copy.struct", test_metal_copy_struct },
	{ "metal.global.texture", test_metal_global_texture },
	{ "metal.signed.base", test_metal_signed_base },
	{ "metal.vertex.stride", test_metal_vertex_stride },
	{ "metal.icb.compute", test_metal_icb_compute },
	{ "metal.icb.render", test_metal_icb_render },
	/* (build 67: Apple Maps' big allocations -- 32 buffers of 48 MB and its 4x depth texture, made and checked one by
	 * one, all let go before the next case) */
	{ "metal.mem.room", test_metal_mem_room },
	{ "metal.gputime", test_metal_gputime },
	/* (build 58: 1,400 distinct float literals a shader -- on a driver whose program state is a fixed 4 KB it takes the
	 * application down, so it comes late in a Run, where a crash hides few cases; before metal.compute.skinning, whose
	 * GPU hang has the kernel refuse this application's later work) */
	{ "metal.consts.many", test_metal_consts_many },
	/* (build 47: last of the run, its waits bounded -- a GPU that hangs on it FAILs it, the application goes on) */
	{ "metal.compute.skinning", test_metal_compute_skinning },
	{ "metal.stress", test_metal_stress },
	/* (build 47: only from systemcheck://metal/skinning -- the game's frame built up until the GPU hangs) */
	{ "metal.compute.skinning.frame", test_metal_compute_skinning_frame },
	/* (build 50: the very last -- every GPU hang since the phone started, the run's own and an app's before it; build
	 * 59: with it, every GPU submission the kernel dropped since then, its work never drawn) */
	{ "gpu.hangs", test_gpu_hangs },
	{ "gpu.dropped", test_gpu_dropped },
};
#define TEST_COUNT      (sizeof(g_tests) / sizeof(g_tests[0]))

#pragma mark a crash: written down on the way out

static volatile sig_atomic_t g_running = -1;   /* the test running now, by index; -1: none */

/* (called by the process's handler, main.m's, which then lets the signal take the application down) */
static void
crashed(int signal_number)
{
	static const char *const names[NSIG] = { [SIGSEGV] = "SIGSEGV", [SIGBUS] = "SIGBUS", [SIGILL] = "SIGILL",
	    [SIGABRT] = "SIGABRT", [SIGTRAP] = "SIGTRAP", [SIGFPE] = "SIGFPE" };
	const char *name = signal_number > 0 && signal_number < NSIG && names[signal_number] != NULL ? names[signal_number] :
	    "a signal";
	int running = g_running;

	if (running >= 0 && running < (int)TEST_COUNT) {
		const char *ident = g_tests[running].ident;
		char line[256];
		int n;

		n = snprintf(line, sizeof(line), "crashed\t%s\t%s\n", ident, name);
		if (g_log >= 0 && n > 0) {
			(void)write(g_log, line, (size_t)n);
			/* (where, by image: main.m's line, which the console alone loses when its buffer wraps) */
			if (check_crash_where[0] != '\0') {
				char where[1200];
				int m = snprintf(where, sizeof(where), "note\t%s\twhere: %s", ident, check_crash_where);

				if (m > 0) {
					(void)write(g_log, where, (size_t)(m < (int)sizeof(where) ? m : (int)sizeof(where) - 1));
				}
			}
			(void)fsync(g_log);
		}
		n = snprintf(line, sizeof(line), "metalcheck: %s CRASHED %s (the next launch marks it and goes on)\n", ident,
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

	if (running >= 0 && running < (int)TEST_COUNT) {
		record("crashed", g_tests[running].ident, [NSString stringWithFormat:@"%@: %@ (%@)", exception.name,
		    exception.reason, check_backtrace(exception)]);
		say(@"%s CRASHED %@: %@ (the next launch marks it and goes on)", g_tests[running].ident, exception.name,
		    exception.reason);
	}
}

#pragma mark the screen

@interface MetalController : UITableViewController
@end

@implementation MetalController {
	NSMutableArray<MetalTest *> *_tests;
	NSMutableSet<NSString *> *_marked;
	NSString *_summary;
	BOOL _ran, _runWhenShown, _stressWhenShown, _skinningWhenShown;
	CGFloat _laidOut;               /* the width the header was laid out for */
}

- (instancetype)init
{
	if ((self = [super initWithStyle:UITableViewStyleInsetGrouped]) != nil) {
		self.navigationItem.title = @"Metal Check";
		self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Run"
		    style:UIBarButtonItemStylePlain target:self action:@selector(runButton)];
		self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Stress"
		    style:UIBarButtonItemStylePlain target:self action:@selector(stressButton)];
		_marked = [NSMutableSet set];
		_summary = [NSString stringWithFormat:@"Run: the tests, in order (they take a few seconds). Stress: "
		    "metal.stress alone, about %.0f s in which the screen does not change", STRESS_SECONDS];
	}
	return self;
}

/* the on-screen tests' stage: a black square at the top right of the list, the triangle's below it (the test puts it
   there, from the first one's frame), what they are on the left */
- (void)viewDidLoad
{
	UIView *header;
	UILabel *what;

	[super viewDidLoad];
	header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 8 + 120 + 16 + 120 + 8)];
	g_stage = [[UIView alloc] initWithFrame:CGRectMake(0, 8, 120, 120)];
	g_stage.backgroundColor = UIColor.blackColor;
	g_stage.userInteractionEnabled = NO;
	[header addSubview:g_stage];
	what = [UILabel new];
	what.tag = 1;
	what.numberOfLines = 0;
	what.font = [UIFont systemFontOfSize:12];
	what.textColor = UIColor.secondaryLabelColor;
	what.text = @"On the right, what the on-screen tests leave up: the top square cleared to blue "
	    "(metal.clear.layer), the one below it with an orange triangle (metal.triangle.layer), left of that a white one "
	    "resolved from 4x samples (metal.msaa.screen). Black: not drawn.";
	[header addSubview:what];
	self.tableView.tableHeaderView = header;
}

/* (the frames once the table has its width; the triangle's stage is only made by its test, after this) */
- (void)viewDidLayoutSubviews
{
	UIView *header = self.tableView.tableHeaderView;
	CGFloat width = self.tableView.bounds.size.width;
	UILabel *what = [header viewWithTag:1];
	CGSize fits;

	[super viewDidLayoutSubviews];
	/* (not the header's own width: the table sets that itself) */
	if (width <= 0 || _laidOut == width) {
		return;
	}
	_laidOut = width;
	header.frame = CGRectMake(0, 0, width, header.frame.size.height);
	g_stage.frame = CGRectMake(width - 136, 8, 120, 120);
	fits = [what sizeThatFits:CGSizeMake(width - 136 - 36, CGFLOAT_MAX)];
	what.frame = CGRectMake(20, 8, width - 136 - 36, fits.height);
	self.tableView.tableHeaderView = header;
}

- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	if (_runWhenShown) {
		_runWhenShown = NO;
		[self runButton];
	} else if (_stressWhenShown) {
		_stressWhenShown = NO;
		[self stressButton];
	} else if (_skinningWhenShown) {
		_skinningWhenShown = NO;
		[self skinningRun];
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

/* systemcheck://metal/stress: the Stress button, once the URL has been delivered (not inside its delivery: the run
   holds this thread for half a minute) */
- (void)stressWhenShown
{
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
		if (self.viewIfLoaded.window != nil) {
			[self stressButton];
		} else {
			self->_stressWhenShown = YES;
		}
	});
}

/* Stress: metal.register (for the device), then metal.stress -- whatever the marks of earlier launches say; (build 50)
   between gpu.supply and gpu.hangs, the GPU's supply table and its hangs since the phone started; (build 59) then
   gpu.dropped, the submissions the kernel never gave to the GPU; (build 65) metal.prog.overlap before the stress, the
   hang's precondition with an exact answer */
- (void)stressButton
{
	g_stress = YES;
	[self runOnly:@[ @"metal.register", @"gpu.supply", @"metal.prog.overlap", @"metal.stress", @"gpu.hangs",
	    @"gpu.dropped" ]];
	g_stress = NO;
	g_stress_seconds = STRESS_SECONDS;
}

/* systemcheck://metal/skinning: metal.register, then metal.compute.skinning.frame alone (as Stress, once shown) */
- (void)skinningWhenShown
{
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
		if (self.viewIfLoaded.window != nil) {
			[self skinningRun];
		} else {
			self->_skinningWhenShown = YES;
		}
	});
}

- (void)skinningRun
{
	g_skinning_frame = YES;
	[self runOnly:@[ @"metal.register", @"metal.compute.skinning.frame" ]];
	g_skinning_frame = NO;
}

/* Run: the first in a launch keeps the marks of earlier launches; Run again forgets them */
- (void)runButton
{
	if (_ran) {
		[self runAgain];
	} else {
		_ran = YES;
		self.navigationItem.rightBarButtonItem.title = @"Run again";
		[self run];
	}
}

/* What the log says of earlier launches: the tests marked since the last Run again, and the one that took the last
 * launch down (it was "running" and has no result), which is marked now. */
- (NSString *)readMarks
{
	NSString *text = [NSString stringWithContentsOfFile:log_path() encoding:NSUTF8StringEncoding error:nil] ?: @"";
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

- (void)runAgain
{
	record("again", "-", @"the marks forgotten");
	[_marked removeAllObjects];
	[self run];
}

- (void)run
{
	[self runOnly:nil];
}

/* the tests in order; or only those named (the Stress button's), which run whatever the marks say */
- (void)runOnly:(NSArray<NSString *> *)only
{
	NSString *crashedLast = [self readMarks];
	CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
	int counts[ST_COUNT] = { 0 };

	_tests = [NSMutableArray array];
	g_perf_control = -1;            /* (metal.perf.control's time is this run's or none) */
	if (!hakios_number("kern.hakios.gpu_hangs", &g_hangs_at_run)) {
		g_hangs_at_run = UINT32_MAX;
	}
	record("run", "-", [NSString stringWithFormat:@"%@ %@%@", UIDevice.currentDevice.systemVersion,
	    sysctl_string("kern.osversion"), only != nil ? [NSString stringWithFormat:@" (only %@)",
	    [only componentsJoinedByString:@" "]] : @""]);
	say(@"run: %zu tests%@", only != nil ? (size_t)only.count : TEST_COUNT, crashedLast != nil ? [NSString
	    stringWithFormat:@" (%@ took the last launch down: marked, skipped until Run again)", crashedLast] : @"");
	for (size_t i = 0; i < TEST_COUNT; i++) {
		if (only != nil && ![only containsObject:@(g_tests[i].ident)]) {
			continue;
		}
		MetalTest *t = [[MetalTest alloc] initWithIdent:g_tests[i].ident];

		[_tests addObject:t];
		if (only == nil && [_marked containsObject:@(t.ident)]) {
			[t verdict:ST_CRASHED detail:@"took the application down at an earlier launch (Run again to try it)"];
		} else {
			record("running", t.ident, @"");
			g_running = (sig_atomic_t)i;
			g_fails_before = counts[ST_FAIL];
			[t verdict:ST_RUNNING detail:@""];
			/*
			 * (an exception the test's calls throw is its FAIL, with where it came from)
			 * (1.9 (68): each test in a pool of its own -- what a test left autoreleased, its command buffers and the
			 * buffers and textures they hold, was let go of only at the end of the run. On the K40 port with gpu_umem,
			 * where the GPU's memory counts in the app's footprint, metal.mem.room began at 970 MB and its 23rd 48 MB
			 * buffer did not fit in one app's GPU address space)
			 */
			@try {
				@autoreleasepool {
					g_tests[i].run(t);
				}
			} @catch (NSException *exception) {
				[t fail:@"exception %@: %@ (%@)", exception.name, exception.reason, check_backtrace(exception)];
			}
			g_running = -1;
		}
		counts[t.status]++;
		record("result", t.ident, [NSString stringWithFormat:@"%s\t%@", status_c[t.status], t.detail]);
		say(@"%s %s %@", t.ident, status_c[t.status], t.detail);
	}
	_summary = [NSString stringWithFormat:@"done %d pass, %d fail, %d crashed, %d skipped (%lu tests, %.1f s)",
	    counts[ST_PASS], counts[ST_FAIL], counts[ST_CRASHED], counts[ST_SKIP], (unsigned long)_tests.count,
	    CFAbsoluteTimeGetCurrent() - began];
	record("done", "-", _summary);
	say(@"%@", _summary);
	[self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	return (NSInteger)_tests.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	return [NSString stringWithFormat:@"iOS %@ (%@), %@", UIDevice.currentDevice.systemVersion,
	    sysctl_string("kern.osversion"), sysctl_string("hw.machine")];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	return _summary;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"test"] ?:
	    [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"test"];
	MetalTest *t = _tests[(NSUInteger)indexPath.row];
	NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithObject:t.detail];

	[lines addObjectsFromArray:t.notes];
	cell.textLabel.text = [NSString stringWithFormat:@"%s  %s", status_c[t.status], t.ident];
	cell.textLabel.textColor = status_color(t.status);
	cell.textLabel.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightSemibold];
	cell.detailTextLabel.text = [lines componentsJoinedByString:@"\n"];
	cell.detailTextLabel.numberOfLines = 0;
	cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
	cell.selectionStyle = UITableViewCellSelectionStyleNone;
	return cell;
}

@end

#pragma mark the tab

static MetalController *g_controller;

UIViewController *
metal_controller(void)
{
	if (g_controller == nil) {
		g_log = open(log_path().fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
		g_console = open("/dev/console", O_WRONLY | O_NOCTTY);
		if (g_console < 0) {
			NSLog(@"metalcheck: /dev/console: %s (results go to NSLog and the log only)", strerror(errno));
		}
		check_watch_crashes(crashed, uncaught);
		g_controller = [MetalController new];
	}
	return g_controller;
}

void
metal_run(void)
{
	[(MetalController *)metal_controller() runWhenShown];
}

void
metal_stress(double seconds)
{
	/* (build 50: seconds= of the URL, for as long as a game took to hang the GPU; 0 or none: STRESS_SECONDS) */
	g_stress_seconds = seconds > 0 ? fmin(seconds, STRESS_SECONDS_MAX) : STRESS_SECONDS;
	[(MetalController *)metal_controller() stressWhenShown];
}

void
metal_skinning(void)
{
	[(MetalController *)metal_controller() skinningWhenShown];
}
