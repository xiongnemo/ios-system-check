// System Check's Metal tab (what was Metal Check): what an iOS application finds of Metal, tested one at a time, each
// with PASS, FAIL or SKIP -- or CRASHED when it took the application down. Written for the iOS 16.5 port to the Redmi
// K40, where Metal is being built over the port's own GPU driver (an Adreno 650, reached through the kernel's
// HakiosGPU service); on an iPhone it is an ordinary application. The system, the GPU's kernel service and what it
// says, what Metal's discovery finds (the services it looks for, the device it gives), the private parts of Metal the
// port's driver stands on; then, where Metal has no device of its own, the port's driver registered by this
// application, and with it a queue, clears, a triangle and compute, off screen and on (the two squares at the top).
// Run (or systemcheck://metal/run) runs everything in order but metal.stress, which only Stress (or
// systemcheck://metal/stress) runs. Each test is written down in Documents/metalcheck.log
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
 */
static void
test_metal_stencil_levels(MetalTest *t)
{
	enum { TS = 64 };
	static const struct { const char *name; MTLPixelFormat zf; unsigned samples; BOOL split; } ways[] = {
		{ "one memoryless 4x pass, Depth32Float_Stencil8", MTLPixelFormatDepth32Float_Stencil8, 4, NO },
		{ "two 4x passes, Depth32Float_Stencil8 stored and loaded", MTLPixelFormatDepth32Float_Stencil8, 4, YES },
		{ "two 1x passes, Depth32Float_Stencil8 stored and loaded", MTLPixelFormatDepth32Float_Stencil8, 1, YES },
		{ "two 4x passes, Stencil8 stored and loaded", MTLPixelFormatStencil8, 4, YES },
	};
	NSMutableArray<NSString *> *good = [NSMutableArray array], *bad = [NSMutableArray array];
	NSError *error = nil;
	id<MTLLibrary> lib;
	id<MTLCommandQueue> queue;
	id<MTLDepthStencilState> seed, notEqual, greaterEqual, highBit;
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];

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
		id<MTLRenderPipelineState> clip, cover;
		id<MTLTexture> colour = nil, resolved, zs;
		id<MTLCommandBuffer> b;
		NSString *problem = nil;
		unsigned char px[TS * TS * 4];
		unsigned wrong = 0;
		int first = -1;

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
		if (clip == nil || cover == nil || seed == nil || notEqual == nil || greaterEqual == nil || highBit == nil) {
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
		if (wrong == 0) {
			[good addObject:@(ways[w].name)];
		} else {
			const unsigned char *q = px + first * 4;

			[bad addObject:[NSString stringWithFormat:@"%s: %u pixels wrong, the first (%d,%d) BGRA %u %u %u %u",
			    ways[w].name, wrong, first % TS, first / TS, q[0], q[1], q[2], q[3]]];
		}
	}
	if (bad.count == 0) {
		[t pass:@"Maps' tile-level stencil (not-equal / greater-or-equal on 0x7f, equal on 0x80, the reference changed "
		    "between draws) right in every way: %@", [good componentsJoinedByString:@"; "]];
	} else {
		[t fail:@"%@%@", [bad componentsJoinedByString:@"; "], good.count ? [NSString stringWithFormat:@" (right: %@)",
		    [good componentsJoinedByString:@"; "]] : @""];
	}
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
#define STRESS_SECONDS          30.0    /* metal.stress: how long it goes on */
#define STRESS_SLOW_S           2.0     /* ... a command buffer longer than this from commit to completion fails it */
#define STRESS_IN_FLIGHT        3u      /* ... command buffers committed and not yet completed, at most */

static BOOL g_stress;                   /* the Stress button's run (systemcheck://metal/stress): metal.stress runs */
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
perf_pipeline(id<MTLLibrary> lib, NSString *fragment, BOOL msaa, NSString **problem)
{
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLRenderPipelineState> pipe;
	NSError *error = nil;

	p.label = fragment;
	p.vertexFunction = [lib newFunctionWithName:@"perf_v"];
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
 * or if one never comes back.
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
		[t skip:@"opt-in, about %.0f s: the Stress button (top left), or systemcheck://metal/stress", STRESS_SECONDS];
		return;
	}
	id<MTLLibrary> lib = perf_library(t);
	if (lib == nil) {
		return;
	}
	id<MTLRenderPipelineState> arrays = perf_pipeline(lib, @"perf_arrays", YES, &problem);
	id<MTLRenderPipelineState> toon = arrays != nil ? perf_pipeline(lib, @"perf_toon", YES, &problem) : nil;
	id<MTLComputePipelineState> kernel = toon != nil ? la_pipeline(&problem) : nil;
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
		while (CFAbsoluteTimeGetCurrent() - began < STRESS_SECONDS) {
			@autoreleasepool {
				if (dispatch_semaphore_wait(slots, dispatch_time(DISPATCH_TIME_NOW, 10 * (int64_t)NSEC_PER_SEC)) != 0) {
					stuck = [NSString stringWithFormat:@"none of the %u command buffers in flight came back in 10 s "
					    "(%u committed)", STRESS_IN_FLIGHT, committed];
					break;
				}
				id<MTLBuffer> out = outs[committed % STRESS_IN_FLIGHT];
				id<MTLCommandBuffer> b = [queue commandBuffer];
				id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:pass];

				b.label = [NSString stringWithFormat:@"metal.stress %u", committed + 1];
				for (NSUInteger i = 0; i < inputs.count; i++) {
					[e setFragmentTexture:inputs[i] atIndex:i];
				}
				[e setFragmentSamplerState:sampler atIndex:0];
				[e setFragmentBytes:kd.bytes length:kd.length atIndex:0];
				[e setFragmentBuffer:tb offset:0 atIndex:2];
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
	if (dispatch_semaphore_wait(over, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((STRESS_SECONDS + 30) *
	    NSEC_PER_SEC))) != 0) {
		[t fail:@"the frames had not ended %.0f s after they began: %u committed, %u completed (a commit or an encoder "
		    "that never returns)", STRESS_SECONDS + 30, committed, tally.completed];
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
	    "second, %u in flight at most), each 100 draws at 4x (perf_toon and perf_arrays in turn) and a %u-thread "
	    "local_arrays dispatch; the longest %.3f s from commit to completion (gate %.0f s), GPU %.1f ms median, %.1f ms "
	    "the longest", committed, completed, seconds, completed / seconds, STRESS_IN_FLIGHT, (unsigned)N, tally.worst,
	    STRESS_SLOW_S, median * 1000, tally.worstGPU * 1000];

	if (stuck != nil) {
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
 * marks (the case is the last of a Run, so it hides no other). cm_k runs first, its overflow being the less certain,
 * and the note before each way says which was running.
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

static const struct {
	const char *ident;
	void (*run)(MetalTest *);
} g_tests[] = {
	{ "system", test_system },
	{ "app.no_opengles", test_no_opengles },
	{ "gpu.service", test_gpu_service },
	{ "gpu.params", test_gpu_params },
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
	{ "metal.stencil.edges", test_metal_stencil_edges },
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
	/* (build 57: Yamanote Rush's rain -- a 4x pass resolved in the tiles, loaded by the next pass) */
	{ "metal.msaa.reload", test_metal_msaa_reload },
	{ "metal.gputime", test_metal_gputime },
	/* (build 58: 1,400 distinct float literals a shader -- on a driver whose program state is a fixed 4 KB it takes the
	 * application down, so it is the last of a Run, where a crash hides no other case) */
	{ "metal.consts.many", test_metal_consts_many },
	{ "metal.stress", test_metal_stress },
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
	BOOL _ran, _runWhenShown, _stressWhenShown;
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

/* Stress: metal.register (for the device), then metal.stress -- whatever the marks of earlier launches say */
- (void)stressButton
{
	g_stress = YES;
	[self runOnly:@[ @"metal.register", @"metal.stress" ]];
	g_stress = NO;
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
			[t verdict:ST_RUNNING detail:@""];
			/* (an exception the test's calls throw is its FAIL, with where it came from) */
			@try {
				g_tests[i].run(t);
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
metal_stress(void)
{
	[(MetalController *)metal_controller() stressWhenShown];
}
