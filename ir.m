// System Check's IR tab: the Redmi K40's infrared LED (the IR blaster on its top edge) through the iOS 16.5 port's
// driver for it, /dev/hakios-ir (hakios-alioth's bsd/dev/hakios.ir.c; its ioctls and structures in ir.h). The node is
// there only on the port with the boot-arg ir=1 (probe and status only: frames refused) or ir=2 (frames too); anywhere
// else -- an iPhone, the port without the boot-arg -- every case is a SKIP that says so.
//   Run (or systemcheck://ir/run): the node opened, PROBE twice (the driver votes the clocks on, reads the engine, the
//   clock's presets and the SMMU, and withdraws the engine's clock vote: nothing is written to the engine, the pins or
//   the SMMU, nothing is lit), then STATUS. Six cases, from the driver's own numbers:
//     ir.node      /dev/hakios-ir is a character device and opens read-write
//     ir.probe     both probes end at step 1 (ok), and STATUS answers
//     ir.engine    serial engine 2's firmware is SPI (protocol 1) and its own DMA interface is on (what ir=2 sends by)
//     ir.rate      the clock preset the driver chose is one it read, and divides exactly into the 1.92 MHz sample
//                  rate (times the oversampling) with the divider it gives
//     ir.restore   the engine's clock vote (bit 12 of GCC 0x52008) and GPIO115-118 are back as they were found
//     ir.smmu      stream 0x5a3 has a way through the SMMU: untranslated, or a free match register and a free context
//   Test flash (or systemcheck://ir/flash), never part of Run: one 38 kHz frame of 5000, 5000, 5000 us (lit, dark,
//   lit: about 15 ms), then STATUS:
//     ir.flash     the frame counter went up by one, the error counter did not, and the engine took 14.5 to 25 ms
//                  (FLASH_MIN_US, FLASH_MAX_US); a SKIP where the driver refuses frames (ir=1: EPERM)
//   The light is infrared: the eye does not see it, a phone's camera does -- the page says to watch the top edge
//   through another phone's camera.
// The page shows each case and the driver's status field by field. Documents/ircheck.log (appended) is in Flutter
// Check's format, a line an event, KIND <tab> NAME <tab> TEXT: "run", the driver's numbers ("note"), a line a case
// (PASS, FAIL or SKIP, its name, its details), "done" (N pass, M fail, K skipped); each also a line on /dev/console and
// in NSLog, "ircheck: ...".
#import <UIKit/UIKit.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#import "check.h"
#import "ir.h"

#define LINE_BYTES      260     /* a console line, after "ircheck: ", at most */

#define NO_NODE         @"no /dev/hakios-ir (not the K40 port, or boot-arg ir= not set)"

/* What the cases read the status by: the driver's numbers (bsd/dev/hakios.ir.c), named here */
#define IR_SAMPLE_HZ            1920000u        /* the waveform: 1.92 MHz, one bit a sample (sys/hakios.ir.h) */
#define IR_DIVIDER_MAX          0xfffu          /* GENI_SER_M_CLK_CFG's divider, [15:4] */
#define IR_ENGINE_ACTIVE        (1u | 1u << 12) /* SE_GENI_STATUS: a command running on either sequencer */
#define IR_VOTE_SE2             (1u << 12)      /* GCC 0x52008: serial engine 2's clock, the IR's own vote */
#define IR_PIN_FIELDS           0x3ffu          /* a pin's control register: [1:0] pull, [5:2] function, [8:6] drive,
						   [9] output */
#define IR_PIN_LENT             (0xfu << 2 | 1u << 9)   /* a function other than GPIO, or an output */
#define IR_PIN_REST             0x80u           /* at rest: GPIO, an input, 6 mA, no pull (Android's se2_spi_sleep) */
#define IR_SCR0_CLIENTPD        (1u << 0)       /* SMMU sCR0: every stream passes untranslated */
#define IR_SCR0_USFCFG          (1u << 10)      /* sCR0: a stream nobody matches faults */
#define IR_S2CR_BYPASS          1u              /* S2CR [17:16]: 0 translated, 1 untranslated, 2 faulted */
#define IR_NONE                 (~0u)           /* an index the driver did not find */

/*
 * Test flash's frame, and how long the engine may take with it. The frame is 15,000 us; the driver renders it as
 * (15,000 - 5) x 1.92 = 28,790 samples, 900 words of 32 bits, which the engine shifts out at exactly 1.92 MHz:
 * 900 x 32 / 1.92 MHz = 15,000 us. elapsed_us runs from the DMA's start to the driver seeing the engine idle, so it
 * cannot be shorter unless the engine ran fast or stopped early -- a wrong light: under FLASH_MIN_US (3 % short) FAILs.
 * The driver sleeps through all but the last 2 ms and then looks every 10 us, so a late wake-up adds to the time
 * without changing the light; up to 10 ms of that is allowed (FLASH_MAX_US). The driver's own limit is 65 ms (the
 * frame and 50 ms: step timeout).
 */
#define FLASH_HZ                38000u
#define FLASH_US                5000u           /* each of the three times: lit, dark, lit */
#define FLASH_MIN_US            14500u
#define FLASH_MAX_US            25000u

/* a case's verdict */
enum { V_WAITING, V_PASS, V_SKIP, V_FAIL, V_COUNT };

static const char *const verdict_c[V_COUNT] = { [V_WAITING] = "-", [V_PASS] = "PASS", [V_SKIP] = "SKIP",
	[V_FAIL] = "FAIL" };

static UIColor *
verdict_color(int verdict)
{
	switch (verdict) {
	case V_PASS:
		return UIColor.systemGreenColor;
	case V_FAIL:
		return UIColor.systemRedColor;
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

#pragma mark the record: Documents/ircheck.log, /dev/console and NSLog

static int g_log = -1, g_console = -1;

static NSString *
log_path(void)
{
	NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?:
	    NSTemporaryDirectory();

	[NSFileManager.defaultManager createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil
	    error:nil];
	return [documents stringByAppendingPathComponent:@"ircheck.log"];
}

static NSString *
one_line(NSString *text)
{
	return [[text ?: @"" stringByReplacingOccurrencesOfString:@"\t" withString:@" "]
	    stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
}

/* a line of the log, KIND <tab> NAME <tab> TEXT, appended and flushed to the disk */
static void
record(NSString *kind, NSString *name, NSString *text)
{
	NSData *bytes = [[NSString stringWithFormat:@"%@\t%@\t%@\n", kind, name, one_line(text)]
	    dataUsingEncoding:NSUTF8StringEncoding];

	if (g_log >= 0) {
		(void)write(g_log, bytes.bytes, bytes.length);
		(void)fsync(g_log);
	}
}

/* a line for whoever reads the console, "ircheck: TEXT", cut into pieces of at most LINE_BYTES; and NSLog */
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
	NSLog(@"ircheck: %@", text);
	if (g_console < 0) {
		return;
	}
	bytes = [one_line(text) dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:YES];
	p = bytes.bytes;
	left = bytes.length;
	do {
		const char *head = first ? "ircheck: " : "ircheck: ... ";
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

/* a run's first line: which action, in which build, on which system */
static void
record_run(NSString *what)
{
	NSDictionary *info = NSBundle.mainBundle.infoDictionary;

	record(@"run", @"-", [NSString stringWithFormat:@"System Check %@ (%@), the IR tab, %@: iOS %@ (%@)",
	    info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"], what, UIDevice.currentDevice.systemVersion,
	    sysctl_string("kern.osversion")]);
	say(@"run: %@", what);
}

/* the driver's numbers, a "note" line each */
static void
record_note(NSString *name, NSString *text)
{
	record(@"note", name, text);
	say(@"%@: %@", name, text);
}

#pragma mark a case

@interface IRCase : NSObject
@property (readonly, nonatomic) NSString *name;
@property (readonly, nonatomic) int verdict;
@property (readonly, nonatomic) NSString *detail;
- (instancetype)initWithName:(NSString *)name;
- (void)pass:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)skip:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)fail:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
- (void)verdict:(int)verdict text:(NSString *)detail;
@end

@implementation IRCase

- (instancetype)initWithName:(NSString *)name
{
	if ((self = [super init]) != nil) {
		_name = name;
		_verdict = V_WAITING;
		_detail = @"";
	}
	return self;
}

- (void)verdict:(int)verdict text:(NSString *)detail
{
	_verdict = verdict;
	_detail = detail ?: @"";
}

#define VERDICT(v) \
	va_list arguments; \
	va_start(arguments, format); \
	[self verdict:(v) text:[[NSString alloc] initWithFormat:format arguments:arguments]]; \
	va_end(arguments)

- (void)pass:(NSString *)format, ...
{
	VERDICT(V_PASS);
}

- (void)skip:(NSString *)format, ...
{
	VERDICT(V_SKIP);
}

- (void)fail:(NSString *)format, ...
{
	VERDICT(V_FAIL);
}

@end

/* a case's line in the log and on the console, counted */
static void
record_case(IRCase *c, int counts[V_COUNT])
{
	counts[c.verdict]++;
	record(@(verdict_c[c.verdict]), c.name, c.detail);
	say(@"%@ %s %@", c.name, verdict_c[c.verdict], c.detail);
}

static NSString *
record_done(const int counts[V_COUNT])
{
	NSString *summary = [NSString stringWithFormat:@"%d pass, %d fail, %d skipped", counts[V_PASS], counts[V_FAIL],
	    counts[V_SKIP]];

	record(@"done", @"-", summary);
	say(@"done %@", summary);
	return summary;
}

#pragma mark the driver's numbers in words

static NSString *
step_text(uint32_t step)
{
	static const char *const names[] = HAKIOS_IR_STEP_NAMES;

	return [NSString stringWithFormat:@"%u (%s)", step, step < HAKIOS_IR_STEPS ? names[step] : "?"];
}

static NSString *
index_text(uint32_t index)
{
	return index == IR_NONE ? @"none" : [NSString stringWithFormat:@"%u", index];
}

static NSString *
errno_text(int error)
{
	return [NSString stringWithFormat:@"%s (errno %d)", strerror(error), error];
}

static NSString *
route_text(uint32_t route)
{
	return route == HAKIOS_IR_ROUTE_NONE ? @"none" : route == HAKIOS_IR_ROUTE_OURS ? @"ours" :
	    route == HAKIOS_IR_ROUTE_BYPASS ? @"untranslated" : [NSString stringWithFormat:@"%u (?)", route];
}

/* the presets the driver read, " 19200000 ..." (eight with DFS, else the one rate) */
static NSString *
sources_text(const struct hakios_ir_status *s)
{
	NSMutableString *text = [NSMutableString string];

	for (unsigned l = 0; l < (s->dfs ? 8u : 1u); l++) {
		[text appendFormat:@" %u", s->source_hz[l]];
	}
	return text;
}

static NSString *
pins_text(const uint32_t pins[4])
{
	return [NSString stringWithFormat:@"%#x %#x %#x %#x", pins[0], pins[1], pins[2], pins[3]];
}

/*
 * A pin after a probe or frame: "as found", or "at rest" as the driver leaves a pin it found lent out (hakios.ir.c's
 * take_found: one found as a GPIO input is put back as found, another goes to rest, IR_PIN_REST) -- else NULL.
 */
static const char *
pin_state(uint32_t found, uint32_t after)
{
	if (after == found) {
		return "as found";
	}
	if ((found & IR_PIN_LENT) != 0 && after == ((found & ~IR_PIN_FIELDS) | IR_PIN_REST)) {
		return "at rest";
	}
	return NULL;
}

/* GPIO115-118 after, against as found: "as found", "at rest (...)", or what is wrong (*ok: NO) */
static NSString *
pins_after_text(const struct hakios_ir_status *s, BOOL *ok)
{
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	BOOL rest = NO;

	for (unsigned i = 0; i < 4; i++) {
		const char *state = pin_state(s->pins[i], s->pins_after[i]);

		if (state == NULL) {
			[wrong addObject:[NSString stringWithFormat:@"GPIO%u %#x (found %#x)", 115 + i, s->pins_after[i],
			    s->pins[i]]];
		} else if (strcmp(state, "at rest") == 0) {
			rest = YES;
		}
	}
	*ok = wrong.count == 0;
	if (wrong.count != 0) {
		return [NSString stringWithFormat:@"GPIO115-118 NOT back: %@", [wrong componentsJoinedByString:@", "]];
	}
	return [NSString stringWithFormat:@"GPIO115-118 %@ (%@)", rest ? @"back, at rest where they were found lent out" :
	    @"as found", pins_text(s->pins_after)];
}

/* the status, field by field, as the page shows it and the log's notes have it: (title, text) pairs */
static NSArray<NSArray<NSString *> *> *
status_rows(const struct hakios_ir_status *s)
{
	uint32_t protocol = s->firmware >> 8 & 0xff;
	NSString *rate = s->engine_hz != 0 && s->divider != 0 ? [NSString stringWithFormat:@"preset %@: %u Hz / %u = %u Hz",
	    index_text(s->preset), s->engine_hz, s->divider, s->engine_hz / s->divider] : @"none chosen";
	NSString *frame = s->words != 0 ? [NSString stringWithFormat:@"carrier %u of %u samples lit (%u Hz); %u samples, "
	    "%u words; dma %#x, engine %#x; %u us", s->high, s->period, s->period != 0 ? IR_SAMPLE_HZ / s->period : 0,
	    s->samples, s->words, s->dma_status, s->irq_status, s->elapsed_us] : @"none sent";

	return @[
		@[ @"step", [NSString stringWithFormat:@"%@; ir=%u (%@); frames %u, errors %u", step_text(s->step), s->level,
		    s->level >= 2 ? @"probe, status and frames" : @"probe and status only", s->frames, s->errors] ],
		@[ @"engine", [NSString stringWithFormat:@"firmware %#x: protocol %u%@; FIFO interface %@, DMA interface %@; "
		    "FIFO %u words of %u bits; status %#x (%@)", s->firmware, protocol, protocol == 1 ? @" (SPI)" : @"",
		    s->fifo_off ? @"off" : @"on", s->dma_on ? @"on" : @"off", s->fifo_depth, s->fifo_width, s->se_status,
		    (s->se_status & IR_ENGINE_ACTIVE) ? @"busy" : @"idle"] ],
		@[ @"QUP wrapper 0", [NSString stringWithFormat:@"version %#x (%u.%u.%u): oversampling %u", s->qup_version,
		    s->qup_version >> 28, s->qup_version >> 16 & 0xfff, s->qup_version & 0xffff, s->oversampling] ],
		@[ @"rate", [NSString stringWithFormat:@"%@ (Hz):%@; %@", s->dfs ? @"DFS presets" : @"no DFS, the source",
		    sources_text(s), rate] ],
		@[ @"clocks as found", [NSString stringWithFormat:@"clk_sel %u, m_clk_cfg %#x; CBCR m_ahb %#x, s_ahb %#x, "
		    "core %#x, core_2x %#x, se2 %#x", s->clk_sel, s->m_clk_cfg, s->cbcr[0], s->cbcr[1], s->cbcr[2], s->cbcr[3],
		    s->cbcr[4]] ],
		@[ @"clock vote", [NSString stringWithFormat:@"GCC 0x52008 found %#x, after %#x (bit 12 %@)", s->clock_vote,
		    s->clock_vote_after, ((s->clock_vote ^ s->clock_vote_after) & IR_VOTE_SE2) ? @"NOT as found" :
		    @"as found"] ],
		@[ @"pins found", [NSString stringWithFormat:@"GPIO115-118 cfg %@, io %@", pins_text(s->pins),
		    pins_text(s->pins_io)] ],
		@[ @"pins after", [NSString stringWithFormat:@"GPIO115-118 cfg %@", pins_text(s->pins_after)] ],
		@[ @"SMMU", [NSString stringWithFormat:@"scr0 %#x; somebody's match register for stream 0x5a3: %@ (s2cr %#x); "
		    "free match register %@, free context %@; route %@; fault status %#x", s->smmu_scr0,
		    index_text(s->smmu_match), s->smmu_match_s2cr, index_text(s->smmu_slot), index_text(s->smmu_context),
		    route_text(s->smmu_route), s->smmu_fsr] ],
		@[ @"last frame", frame ],
	];
}

#pragma mark the cases

/* /dev/hakios-ir opened read-write (*fd), or why not: there is no node (SKIP), or it is there and will not open (FAIL) */
enum { NODE_OPEN, NODE_MISSING, NODE_REFUSED };

static int
node_open(int *fd, NSString **detail)
{
	struct stat sb;

	*fd = -1;
	/* (not there: nothing to see -- whatever stat says, an iPhone's sandbox may answer EPERM for a name in /dev) */
	if (stat(HAKIOS_IR_DEVICE, &sb) != 0) {
		int error = errno;

		*detail = error == ENOENT ? NO_NODE : [NSString stringWithFormat:@"%@ (stat: %@)", NO_NODE, errno_text(error)];
		return NODE_MISSING;
	}
	*fd = open(HAKIOS_IR_DEVICE, O_RDWR | O_CLOEXEC);
	if (*fd < 0) {
		int error = errno;

		if (error == ENOENT) {
			*detail = NO_NODE;
			return NODE_MISSING;
		}
		*detail = [NSString stringWithFormat:@"%s is there (mode %03o) but does not open read-write: %@",
		    HAKIOS_IR_DEVICE, sb.st_mode & 0777, errno_text(error)];
		return NODE_REFUSED;
	}
	if (fstat(*fd, &sb) != 0 || !S_ISCHR(sb.st_mode)) {
		*detail = [NSString stringWithFormat:@"%s opened, but it is not a character device (mode %#o)",
		    HAKIOS_IR_DEVICE, sb.st_mode];
		close(*fd);
		*fd = -1;
		return NODE_REFUSED;
	}
	*detail = [NSString stringWithFormat:@"opened read-write: a character device (%d, %d), mode %03o",
	    major(sb.st_rdev), minor(sb.st_rdev), sb.st_mode & 0777];
	return NODE_OPEN;
}

/* whether the probe or frame that left `s` got as far as reading the engine (none: nothing tried; map, bus clock and
   engine clock end it before) */
static BOOL
engine_read(const struct hakios_ir_status *s)
{
	return s->step != HAKIOS_IR_STEP_NONE && s->step != HAKIOS_IR_STEP_MAP && s->step != HAKIOS_IR_STEP_BUS_CLOCK &&
	    s->step != HAKIOS_IR_STEP_ENGINE_CLOCK;
}

/* ir.engine: SPI firmware and the engine's own DMA interface, the two things a frame by DMA needs of the engine */
static void
case_engine(IRCase *c, const struct hakios_ir_status *s)
{
	uint32_t protocol = s->firmware >> 8 & 0xff;
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];
	NSString *more = [NSString stringWithFormat:@"FIFO interface %@, FIFO %u words of %u bits; engine %@ (status %#x); "
	    "QUP wrapper 0 version %#x", s->fifo_off ? @"off" : @"on", s->fifo_depth, s->fifo_width,
	    (s->se_status & IR_ENGINE_ACTIVE) ? @"busy" : @"idle", s->se_status, s->qup_version];

	if (!engine_read(s)) {
		[c skip:@"the engine was not read: the probe ended at step %@ before it", step_text(s->step)];
		return;
	}
	if (protocol != 1) {
		[wrong addObject:[NSString stringWithFormat:@"firmware %#x: protocol %u, not 1 (SPI)", s->firmware, protocol]];
	}
	if (!s->dma_on) {
		[wrong addObject:@"the engine's DMA interface is off: ir=2 cannot send (ir=3, the FIFO, is not written yet)"];
	}
	if (wrong.count != 0) {
		[c fail:@"%@; %@", [wrong componentsJoinedByString:@"; "], more];
	} else {
		[c pass:@"firmware %#x: protocol 1 (SPI); DMA interface on (frames go by the engine's own DMA); %@",
		    s->firmware, more];
	}
}

/* ir.rate: the preset the driver chose -- one of those it read -- divides exactly into the sample rate */
static void
case_rate(IRCase *c, const struct hakios_ir_status *s)
{
	uint32_t levels = s->dfs ? 8 : 1, want = IR_SAMPLE_HZ * s->oversampling, slowest = 0;
	NSString *sources = [NSString stringWithFormat:@"%@ (Hz):%@", s->dfs ? @"DFS presets" : @"no DFS, the source",
	    sources_text(s)];
	NSMutableArray<NSString *> *wrong = [NSMutableArray array];

	if (!engine_read(s)) {
		[c skip:@"the clock's presets were not read: the probe ended at step %@ before the engine", step_text(s->step)];
		return;
	}
	if (s->oversampling != 1 && s->oversampling != 2) {
		[c fail:@"oversampling %u (1, or 2 on QUP v1.0); %@", s->oversampling, sources];
		return;
	}
	/* (the driver's rule, done again here: the slowest source that is an exact multiple, the divider at most 0xfff) */
	for (uint32_t l = 0; l < levels; l++) {
		uint32_t hz = s->source_hz[l];

		if (hz != 0 && hz % want == 0 && hz / want <= IR_DIVIDER_MAX && (slowest == 0 || hz < slowest)) {
			slowest = hz;
		}
	}
	if (s->step == HAKIOS_IR_STEP_RATE || s->engine_hz == 0) {
		[c fail:@"no preset chosen: none of the sources divides exactly into %u Hz (%u Hz x oversampling %u); %@", want,
		    IR_SAMPLE_HZ, s->oversampling, sources];
		return;
	}
	if (s->preset == IR_NONE || s->preset >= levels) {
		[wrong addObject:[NSString stringWithFormat:@"preset %@ is not one of the %u read", index_text(s->preset),
		    levels]];
	} else if (s->source_hz[s->preset] != s->engine_hz) {
		[wrong addObject:[NSString stringWithFormat:@"preset %u reads %u Hz, not the %u Hz the driver gives", s->preset,
		    s->source_hz[s->preset], s->engine_hz]];
	}
	if (s->divider == 0 || s->divider > IR_DIVIDER_MAX) {
		[wrong addObject:[NSString stringWithFormat:@"divider %u is outside 1-%u", s->divider, IR_DIVIDER_MAX]];
	} else if ((uint64_t)s->divider * want != s->engine_hz) {
		[wrong addObject:[NSString stringWithFormat:@"%u Hz / %u is not %u Hz exactly", s->engine_hz, s->divider,
		    want]];
	}
	if (wrong.count != 0) {
		[c fail:@"%@; %@", [wrong componentsJoinedByString:@"; "], sources];
		return;
	}
	[c pass:@"preset %u: %u Hz / %u = %u Hz exactly (1.92 MHz x oversampling %u); %@%@", s->preset, s->engine_hz,
	    s->divider, want, s->oversampling, sources, slowest == s->engine_hz ? @"; the slowest that divides, as the "
	    "driver's rule is" : [NSString stringWithFormat:@"; (not the slowest that divides: %u Hz would)", slowest]];
}

/* ir.restore: the engine's clock vote and the pins as found */
static void
case_restore(IRCase *c, const struct hakios_ir_status *s)
{
	uint32_t other = (s->clock_vote ^ s->clock_vote_after) & ~IR_VOTE_SE2;
	BOOL vote = ((s->clock_vote ^ s->clock_vote_after) & IR_VOTE_SE2) == 0, pins;
	NSString *pin_text, *vote_text;

	if (s->step == HAKIOS_IR_STEP_MAP) {
		[c skip:@"nothing was touched: the probe ended at step %@ before the clocks and pins were read",
		    step_text(s->step)];
		return;
	}
	if (s->step == HAKIOS_IR_STEP_STUCK) {
		[c fail:@"the engine is stuck since a frame (step %@): the driver keeps its clock vote and reads nothing until "
		    "the next boot", step_text(s->step)];
		return;
	}
	pin_text = pins_after_text(s, &pins);
	vote_text = [NSString stringWithFormat:@"the engine's clock vote (GCC 0x52008 bit 12) %@: found %#x, after %#x%@",
	    vote ? @"as found" : @"NOT as found", s->clock_vote, s->clock_vote_after, other == 0 ? @"" : [NSString
	    stringWithFormat:@" (other bits differ, %#x: bits 6-9 are QUP wrapper 0's bus clocks, which the driver sets "
	    "and keeps for the touch screen and Bluetooth on the same wrapper; others are other drivers' votes)", other]];
	if (vote && pins) {
		[c pass:@"%@; %@", vote_text, pin_text];
	} else {
		[c fail:@"%@; %@", vote_text, pin_text];
	}
}

/* ir.smmu: a way through the SMMU for stream 0x5a3, as the driver's smmu_find would take it */
static void
case_smmu(IRCase *c, const struct hakios_ir_status *s)
{
	uint32_t type = s->smmu_match_s2cr >> 16 & 3;
	NSString *scr0 = [NSString stringWithFormat:@"scr0 %#x: a stream nobody matches %@", s->smmu_scr0,
	    (s->smmu_scr0 & IR_SCR0_USFCFG) ? @"faults" : @"passes untranslated"];

	if (s->step == HAKIOS_IR_STEP_MAP) {
		[c skip:@"the SMMU was not looked at: the probe ended at step %@", step_text(s->step)];
	} else if (s->smmu_route == HAKIOS_IR_ROUTE_OURS) {
		[c pass:@"set up by a frame: the driver's own match register %@ and context %@ (the waveform's pages only, "
		    "read-only); fault status %#x", index_text(s->smmu_slot), index_text(s->smmu_context), s->smmu_fsr];
	} else if (s->smmu_route == HAKIOS_IR_ROUTE_BYPASS) {
		[c pass:@"set up by a frame: stream 0x5a3 untranslated (match register %@, s2cr %#x; %@)",
		    index_text(s->smmu_match), s->smmu_match_s2cr, scr0];
	} else if (s->smmu_route != HAKIOS_IR_ROUTE_NONE) {
		[c fail:@"route %u is not one ir.h knows", s->smmu_route];
	} else if (s->smmu_scr0 & IR_SCR0_CLIENTPD) {
		[c pass:@"untranslated: the SMMU passes every stream (scr0 %#x)", s->smmu_scr0];
	} else if (s->smmu_match != IR_NONE && type == IR_S2CR_BYPASS) {
		[c pass:@"untranslated: somebody's match register %u passes stream 0x5a3 (s2cr %#x)", s->smmu_match,
		    s->smmu_match_s2cr];
	} else if (s->smmu_match != IR_NONE) {
		[c fail:@"somebody's match register %u %@ stream 0x5a3 (s2cr %#x): the driver leaves it alone and sends no "
		    "frames", s->smmu_match, type == 0 ? @"translates" : type == 2 ? @"faults" : @"does something unknown to",
		    s->smmu_match_s2cr];
	} else if (s->smmu_slot != IR_NONE && s->smmu_context != IR_NONE) {
		[c pass:@"no match register for stream 0x5a3 yet; free match register %u and free context %u for the driver's "
		    "own (the waveform's pages only, read-only); %@", s->smmu_slot, s->smmu_context, scr0];
	} else {
		[c fail:@"no way through: no match register for stream 0x5a3, free match register %@, free context %@; %@",
		    index_text(s->smmu_slot), index_text(s->smmu_context), scr0];
	}
}

static NSArray<IRCase *> *
run_cases(void)
{
	NSMutableArray<IRCase *> *cases = [NSMutableArray array];

	for (NSString *name in @[ @"ir.node", @"ir.probe", @"ir.engine", @"ir.rate", @"ir.restore", @"ir.smmu" ]) {
		[cases addObject:[[IRCase alloc] initWithName:name]];
	}
	return cases;
}

/* What a Run or a Test flash found: its cases, the driver's status after it (nil: none read) and the summary. */
@interface IRResult : NSObject
@property (nonatomic) NSArray<IRCase *> *cases;
@property (nonatomic) NSArray<NSArray<NSString *> *> *rows;
@property (nonatomic) NSString *rowsFrom, *summary;
@end

@implementation IRResult
@end

/* Run: the node, two probes, the status, six cases (on the tab's own queue) */
static IRResult *
ir_run_cases(void)
{
	IRResult *result = [IRResult new];
	NSArray<IRCase *> *cases = run_cases();
	IRCase *node = cases[0], *probe = cases[1];
	struct hakios_ir_status probes[2], status;
	const struct hakios_ir_status *s = NULL;
	int probe_error[2] = { 0, 0 }, status_error = 0, counts[V_COUNT] = { 0 }, fd, opened;
	NSString *detail = nil;
	NSMutableArray<NSString *> *parts = [NSMutableArray array];
	BOOL ok = YES;

	record_run(@"Run");
	result.cases = cases;
	opened = node_open(&fd, &detail);
	if (opened != NODE_OPEN) {
		for (IRCase *c in cases) {
			if (opened == NODE_MISSING) {
				[c skip:@"%@", detail];
			} else if (c == node) {
				[c fail:@"%@", detail];
			} else {
				[c skip:@"/dev/hakios-ir did not open"];
			}
			record_case(c, counts);
		}
		result.rowsFrom = detail;
		result.summary = record_done(counts);
		return result;
	}
	for (int i = 0; i < 2; i++) {
		memset(&probes[i], 0, sizeof(probes[i]));
		probe_error[i] = ioctl(fd, HAKIOS_IR_PROBE, &probes[i]) == 0 ? 0 : errno;
		record_note([NSString stringWithFormat:@"probe %d", i + 1], probe_error[i] != 0 ? [NSString
		    stringWithFormat:@"PROBE: %@", errno_text(probe_error[i])] : [NSString
		    stringWithFormat:@"step %@, errors %u", step_text(probes[i].step), probes[i].errors]);
	}
	memset(&status, 0, sizeof(status));
	status_error = ioctl(fd, HAKIOS_IR_STATUS, &status) == 0 ? 0 : errno;
	close(fd);
	if (status_error == 0) {
		s = &status;
	} else {
		record_note(@"status", [NSString stringWithFormat:@"STATUS: %@", errno_text(status_error)]);
		s = probe_error[1] == 0 ? &probes[1] : NULL;
	}
	if (s != NULL) {
		result.rows = status_rows(s);
		result.rowsFrom = status_error == 0 ? @"after Run (STATUS)" : @"after Run (the second PROBE: STATUS failed)";
		for (NSArray<NSString *> *row in result.rows) {
			record_note(@"status", [NSString stringWithFormat:@"%@: %@", row[0], row[1]]);
		}
	} else {
		result.rowsFrom = @"after Run: PROBE and STATUS failed";
	}

	/* ir.node */
	if (s != NULL) {
		[node pass:@"%@; the driver at ir=%u (%@)", detail, s->level, s->level >= 2 ? @"probe, status and frames" :
		    @"probe and status only"];
	} else {
		[node pass:@"%@", detail];
	}
	/* ir.probe: step 1 both times, and STATUS answering */
	for (int i = 0; i < 2; i++) {
		if (probe_error[i] != 0) {
			ok = NO;
			[parts addObject:[NSString stringWithFormat:@"probe %d: PROBE failed: %@", i + 1,
			    errno_text(probe_error[i])]];
		} else {
			ok = ok && probes[i].step == HAKIOS_IR_STEP_OK;
			[parts addObject:[NSString stringWithFormat:@"probe %d: step %@", i + 1, step_text(probes[i].step)]];
		}
	}
	if (status_error != 0) {
		ok = NO;
		[parts addObject:[NSString stringWithFormat:@"STATUS failed: %@", errno_text(status_error)]];
	} else {
		BOOL agrees = probe_error[1] != 0 || (status.step == probes[1].step && status.errors == probes[1].errors);

		[parts addObject:[NSString stringWithFormat:@"STATUS: step %@, errors %u%@", step_text(status.step),
		    status.errors, agrees ? @"" : @" (not what probe 2 gave: another program probed or sent in between)"]];
	}
	if (s != NULL && s->step == HAKIOS_IR_STEP_STUCK) {
		[parts addObject:@"the engine is stuck since a frame: the driver looks at nothing until the next boot"];
	}
	if (ok) {
		[probe pass:@"%@", [parts componentsJoinedByString:@"; "]];
	} else {
		[probe fail:@"%@ (the kernel's log has the driver's lines, \"ir: ...\")",
		    [parts componentsJoinedByString:@"; "]];
	}
	/* the others, from the driver's status */
	if (s == NULL) {
		for (NSUInteger i = 2; i < cases.count; i++) {
			[cases[i] fail:@"no status: PROBE and STATUS failed"];
		}
	} else {
		case_engine(cases[2], s);
		case_rate(cases[3], s);
		case_restore(cases[4], s);
		case_smmu(cases[5], s);
	}
	for (IRCase *c in cases) {
		record_case(c, counts);
	}
	result.summary = record_done(counts);
	return result;
}

/* Test flash: one 38 kHz frame, then the status (on the tab's own queue) */
static IRResult *
ir_flash_case(void)
{
	IRResult *result = [IRResult new];
	IRCase *c = [[IRCase alloc] initWithName:@"ir.flash"];
	struct hakios_ir_frame frame;
	struct hakios_ir_status before, after;
	int fd, opened, send_error, after_error, counts[V_COUNT] = { 0 };
	uint64_t began, ended;
	double ms;
	NSString *detail = nil;

	record_run(@"Test flash");
	result.cases = @[ c ];
	opened = node_open(&fd, &detail);
	if (opened != NODE_OPEN) {
		if (opened == NODE_MISSING) {
			[c skip:@"%@", detail];
		} else {
			[c fail:@"%@", detail];
		}
		record_case(c, counts);
		result.rowsFrom = detail;
		result.summary = record_done(counts);
		return result;
	}
	memset(&before, 0, sizeof(before));
	if (ioctl(fd, HAKIOS_IR_STATUS, &before) != 0) {
		[c fail:@"STATUS before the frame: %@", errno_text(errno)];
		close(fd);
		record_case(c, counts);
		result.rowsFrom = @"STATUS failed";
		result.summary = record_done(counts);
		return result;
	}
	memset(&frame, 0, sizeof(frame));
	frame.carrier_hz = FLASH_HZ;
	frame.count = 3;
	frame.times_us[0] = frame.times_us[1] = frame.times_us[2] = FLASH_US;
	began = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	send_error = ioctl(fd, HAKIOS_IR_SEND, &frame) == 0 ? 0 : errno;
	ended = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	ms = (double)(ended - began) / 1e6;
	memset(&after, 0, sizeof(after));
	after_error = ioctl(fd, HAKIOS_IR_STATUS, &after) == 0 ? 0 : errno;
	close(fd);
	record_note(@"send", [NSString stringWithFormat:@"%u Hz, %u %u %u us: %@ in %.1f ms", frame.carrier_hz,
	    frame.times_us[0], frame.times_us[1], frame.times_us[2], send_error == 0 ? @"sent" : errno_text(send_error),
	    ms]);
	if (after_error == 0) {
		result.rows = status_rows(&after);
		result.rowsFrom = @"after Test flash (STATUS)";
		for (NSArray<NSString *> *row in result.rows) {
			record_note(@"status", [NSString stringWithFormat:@"%@: %@", row[0], row[1]]);
		}
	} else {
		record_note(@"status", [NSString stringWithFormat:@"STATUS after the frame: %@", errno_text(after_error)]);
		result.rows = status_rows(&before);
		result.rowsFrom = @"before Test flash (STATUS after it failed)";
	}

	if (send_error == EPERM && before.level < 2) {
		/* (ir=1, and ir=3 which is not written yet: the driver refuses frames before it touches anything) */
		[c skip:@"frames need boot-arg ir=2: the driver is at ir=%u (probe and status only) and refused the frame with "
		    "EPERM; frames %u, errors %u%@", before.level, before.frames, before.errors, (after_error == 0 &&
		    (after.frames != before.frames || after.errors != before.errors)) ? [NSString stringWithFormat:@" (now %u, "
		    "%u: another program?)", after.frames, after.errors] : @", unchanged"];
	} else if (send_error != 0) {
		NSString *why = send_error == EPERM ? @"EPERM although the driver says ir=2" :
		    (send_error == EINVAL || send_error == EMSGSIZE) ? @"the frame is within ir.h's limits: the app's and the "
		    "kernel's ABI differ?" : send_error == ENOTTY ? @"not the driver's ioctl: ir.h and the kernel differ?" :
		    after_error == 0 ? [NSString stringWithFormat:@"step %@", step_text(after.step)] : @"no status after it";

		[c fail:@"SEND: %@ (%@) after %.1f ms; frames %u -> %u, errors %u -> %u", errno_text(send_error), why, ms,
		    before.frames, after_error == 0 ? after.frames : before.frames, before.errors, after_error == 0 ?
		    after.errors : before.errors];
	} else if (after_error != 0) {
		[c fail:@"sent in %.1f ms, but STATUS after it failed: %@", ms, errno_text(after_error)];
	} else {
		/* the frame's bits at 1.92 MHz, from the words the driver rendered: 32 bits a word, 50/3 us */
		uint32_t bits_us = (uint32_t)((uint64_t)after.words * 50 / 3);
		BOOL counted = after.frames == before.frames + 1, clean = after.errors == before.errors;
		BOOL timely = after.elapsed_us >= FLASH_MIN_US && after.elapsed_us <= FLASH_MAX_US, pins_ok;
		NSString *pins = pins_after_text(&after, &pins_ok);
		NSString *text = [NSString stringWithFormat:@"frames %u -> %u%@, errors %u -> %u%@ (step %@); the engine took "
		    "%u us (%@ %u-%u: %u words, %u us of bits at 1.92 MHz), the ioctl %.1f ms; carrier %u of %u samples lit "
		    "(%u Hz); vote bit 12 %@; %@; SMMU route %@, fault status %#x", before.frames, after.frames, counted ? @"" :
		    @" (NOT up by one)", before.errors, after.errors, clean ? @"" : @" (UP)", step_text(after.step),
		    after.elapsed_us, timely ? @"within" : @"NOT within", FLASH_MIN_US, FLASH_MAX_US, after.words, bits_us, ms,
		    after.high, after.period, after.period != 0 ? IR_SAMPLE_HZ / after.period : 0,
		    ((after.clock_vote ^ after.clock_vote_after) & IR_VOTE_SE2) ? @"NOT as found" : @"as found", pins,
		    route_text(after.smmu_route), after.smmu_fsr];

		if (counted && clean && timely) {
			[c pass:@"%@", text];
		} else {
			[c fail:@"%@", text];
		}
	}
	record_case(c, counts);
	result.summary = record_done(counts);
	return result;
}

#pragma mark the screen

enum { SECTION_RUN, SECTION_FLASH, SECTION_STATUS, SECTION_COUNT };

@interface IRController : UITableViewController
- (void)runButton;
- (void)flashButton;
@end

@implementation IRController {
	NSArray<IRCase *> *_cases;      /* Run's six */
	IRCase *_flash;
	NSArray<NSArray<NSString *> *> *_rows;  /* the driver's status, field by field (nil: none) */
	NSString *_rowsFrom, *_runSummary, *_flashSummary;
	BOOL _busy;
	CGFloat _laidOut;               /* the width the header was laid out for */
	dispatch_queue_t _work;
}

- (instancetype)init
{
	if ((self = [super initWithStyle:UITableViewStyleInsetGrouped]) != nil) {
		self.navigationItem.title = @"IR Check";
		self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Run"
		    style:UIBarButtonItemStylePlain target:self action:@selector(runButton)];
		self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Test flash"
		    style:UIBarButtonItemStylePlain target:self action:@selector(flashButton)];
		_cases = run_cases();
		_flash = [[IRCase alloc] initWithName:@"ir.flash"];
		_rowsFrom = @"nothing read yet: Run or Test flash";
		_runSummary = @"Run: /dev/hakios-ir opened, probed twice, its status read. Nothing is lit.";
		_flashSummary = @"Test flash: one 38 kHz frame from the infrared LED on the phone's top edge -- 5 ms lit, "
		    "5 ms dark, 5 ms lit -- then the status. The eye does not see infrared: watch the top edge through another "
		    "phone's camera as you tap it. Frames need the boot-arg ir=2 (ir=1 refuses them: SKIP).";
		_work = dispatch_queue_create("ircheck", DISPATCH_QUEUE_SERIAL);
	}
	return self;
}

- (void)viewDidLoad
{
	UILabel *what = [UILabel new];

	[super viewDidLoad];
	what.numberOfLines = 0;
	what.font = [UIFont systemFontOfSize:12];
	what.textColor = UIColor.secondaryLabelColor;
	what.text = @"The K40 port's infrared LED (the IR blaster on the top edge), through its driver /dev/hakios-ir: the "
	    "boot-arg ir=1 probes and reads only, ir=2 sends as well. Run looks at the hardware without lighting anything; "
	    "Test flash sends one short frame -- look at the phone's top edge through another phone's camera to see it. "
	    "Log: Documents/ircheck.log.";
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

- (void)reload
{
	if (self.isViewLoaded) {
		[self.tableView reloadData];
	}
}

/* the buttons off while one runs; NO if one is running already */
- (BOOL)begin:(NSString *)what
{
	if (_busy) {
		say(@"%@: something is running already, not started", what);
		return NO;
	}
	_busy = YES;
	self.navigationItem.rightBarButtonItem.enabled = NO;
	self.navigationItem.leftBarButtonItem.enabled = NO;
	return YES;
}

- (void)end:(IRResult *)result
{
	_rows = result.rows;
	_rowsFrom = result.rowsFrom ?: @"";
	_busy = NO;
	self.navigationItem.rightBarButtonItem.enabled = YES;
	self.navigationItem.leftBarButtonItem.enabled = YES;
	[self reload];
}

/* Run (and systemcheck://ir/run): at once, the tab on the screen or not -- the page shows what it found when it is */
- (void)runButton
{
	if (![self begin:@"Run"]) {
		return;
	}
	_cases = run_cases();
	_runSummary = @"running...";
	[self reload];
	dispatch_async(_work, ^{
		IRResult *result = ir_run_cases();

		dispatch_async(dispatch_get_main_queue(), ^{
			self->_cases = result.cases;
			self->_runSummary = [NSString stringWithFormat:@"done %@", result.summary];
			[self end:result];
		});
	});
}

/* Test flash (and systemcheck://ir/flash) */
- (void)flashButton
{
	if (![self begin:@"Test flash"]) {
		return;
	}
	_flash = [[IRCase alloc] initWithName:@"ir.flash"];
	[self reload];
	dispatch_async(_work, ^{
		IRResult *result = ir_flash_case();

		dispatch_async(dispatch_get_main_queue(), ^{
			self->_flash = result.cases.firstObject;
			[self end:result];
		});
	});
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	return SECTION_COUNT;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	switch (section) {
	case SECTION_RUN:
		return (NSInteger)_cases.count;
	case SECTION_FLASH:
		return 1;
	default:
		return _rows != nil ? (NSInteger)_rows.count : 1;
	}
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	switch (section) {
	case SECTION_RUN:
		return @"Run: probe and status, no light";
	case SECTION_FLASH:
		return @"Test flash: one frame (not part of Run)";
	default:
		return @"The driver's status";
	}
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	switch (section) {
	case SECTION_RUN:
		return _runSummary;
	case SECTION_FLASH:
		return _flashSummary;
	default:
		return _rowsFrom;
	}
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"row"] ?:
	    [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"row"];

	cell.selectionStyle = UITableViewCellSelectionStyleNone;
	cell.detailTextLabel.numberOfLines = 0;
	if (indexPath.section == SECTION_STATUS) {
		NSArray<NSString *> *row = _rows != nil ? _rows[(NSUInteger)indexPath.row] : @[ @"-", @"" ];

		cell.textLabel.text = row[0];
		cell.textLabel.textColor = UIColor.labelColor;
		cell.textLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
		cell.detailTextLabel.text = row[1];
		cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
		return cell;
	}

	IRCase *c = indexPath.section == SECTION_RUN ? _cases[(NSUInteger)indexPath.row] : _flash;

	cell.textLabel.text = [NSString stringWithFormat:@"%s  %@", verdict_c[c.verdict], c.name];
	cell.textLabel.textColor = verdict_color(c.verdict);
	cell.textLabel.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightSemibold];
	cell.detailTextLabel.text = c.detail;
	cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
	return cell;
}

@end

#pragma mark the tab

static IRController *g_controller;

UIViewController *
ir_controller(void)
{
	if (g_controller == nil) {
		g_log = open(log_path().fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
		g_console = open("/dev/console", O_WRONLY | O_NOCTTY);
		g_controller = [IRController new];
	}
	return g_controller;
}

void
ir_run(void)
{
	[(IRController *)ir_controller() runButton];
}

void
ir_flash(void)
{
	[(IRController *)ir_controller() flashButton];
}
