// System Check's Flutter tab: Flutter's own renderer -- Impeller on Metal, the only one Flutter has on an iPhone --
// checked by Flutter Check's Dart code (flutter/lib/main.dart: the eight checks of the separate Flutter Check app of
// github.com/xiongnemo/ios-alioth-devtools), run in a Flutter engine inside this application.
//
// The engine is here for this tab only, and starts only here. Flutter.framework (the engine) and App.framework (the
// Dart program, compiled ahead of time, with its shader and assets) are in the application's Frameworks folder, but the
// program does not link them: this tab loads Flutter.framework (dlopen) and makes a FlutterEngine when it is opened,
// or at systemcheck://flutter/run -- never at launch, never for another tab (main.m never reopens the application on
// this tab). Flutter's engine stops an application that has no Metal device, and the other tabs must still be there to
// say why; so first the tab gets Metal's device as the Pixels and Scene tabs do (check_metal_device: the port's driver
// registered where Metal has none), and starts no engine without one.
//
// The results: on the screen -- Flutter's own page, and the same lines in a list of this tab's own under it, in case
// Flutter draws nothing -- and in Documents/fluttercheck.log as Flutter Check writes it, written by the Dart code:
// "run", a line a check, VERDICT<TAB>name<TAB>detail, then "done<TAB>-<TAB>N pass, M fail". This tab writes there itself
// only what the Dart code cannot: the whole log when no Dart program ran the checks -- no Metal device, no engine, or
// no word from it in 30 s ("run", a FAIL or CRASHED line named "engine", "done") -- and the CRASHED line of a crash.
//
// A crash: over the channel "systemcheck/flutter" the Dart code says which check it starts and each result; the tab
// keeps that in Documents/fluttercheck.state (the check now -- "engine" while the engine starts -- flushed before the
// check begins). A check that takes the application down gets "CRASHED<TAB>name<TAB>signal ..." in the log on the way
// out (through the process's crash handler, main.m's); at the next run, in a later launch, it is CRASHED again with
// what was known of it and skipped, so that the others still give their results, until Run again -- as on the Pixels
// tab. One ended from outside (no handler runs) is marked the same way, from the state file alone.
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#import "check.h"

#define WORD_SECONDS    30      /* the Dart program's first word ("begin") after the engine starts, at most */

/*
 * What this file calls of Flutter's iOS API (Flutter.framework's FlutterDartProject.h, FlutterEngine.h,
 * FlutterViewController.h, FlutterChannels.h), declared here: the classes are looked up by name once the framework is
 * loaded, so nothing in the program refers to Flutter and it builds without Flutter's headers.
 */
typedef void (^SCFlutterReply)(id result);

@protocol SCFlutterCall <NSObject>
@property (readonly, nonatomic) NSString *method;
@property (readonly, nonatomic) id arguments;
@end

@protocol SCFlutterAPI <NSObject>
@optional
/* FlutterDartProject */
- (instancetype)initWithPrecompiledDartBundle:(NSBundle *)bundle;
/* FlutterEngine */
- (instancetype)initWithName:(NSString *)labelPrefix project:(id)project allowHeadlessExecution:(BOOL)headless;
- (BOOL)runWithEntrypoint:(NSString *)entrypoint;
- (NSObject *)binaryMessenger;
- (void)destroyContext;
/* FlutterViewController */
- (instancetype)initWithEngine:(id)engine nibName:(NSString *)nibName bundle:(NSBundle *)nibBundle;
/* FlutterMethodChannel */
+ (instancetype)methodChannelWithName:(NSString *)name binaryMessenger:(NSObject *)messenger;
- (void)setMethodCallHandler:(void (^)(id<SCFlutterCall> call, SCFlutterReply reply))handler;
@end

#pragma mark the record: Documents/fluttercheck.log, fluttercheck.state, /dev/console and NSLog

static int g_log = -1;          /* fluttercheck.log, appended to (the crash handler's CRASHED line); begun at each run */
static int g_state = -1;        /* fluttercheck.state, appended to; begun at each run with the marks */
static int g_console = -1;
static char g_item[64];         /* the check running now ("engine" while the engine starts); "": none */

static NSString *
docs_path(NSString *name)
{
	NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?:
	    NSTemporaryDirectory();

	[NSFileManager.defaultManager createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil
	    error:nil];
	return [documents stringByAppendingPathComponent:name];
}

/* "fluttercheck: TEXT" on the console and in NSLog (the Dart code's own lines come as "flutter: fluttercheck: ...") */
static void say(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

static void
say(NSString *format, ...)
{
	va_list arguments;
	NSString *text;
	NSData *bytes;

	va_start(arguments, format);
	text = [[NSString alloc] initWithFormat:format arguments:arguments];
	va_end(arguments);
	NSLog(@"fluttercheck: %@", text);
	bytes = [[NSString stringWithFormat:@"fluttercheck: %@\n", text] dataUsingEncoding:NSUTF8StringEncoding];
	if (g_console >= 0) {
		(void)write(g_console, bytes.bytes, bytes.length);
	}
}

static NSString *
one_line(NSString *text)
{
	return [[text ?: @"" stringByReplacingOccurrencesOfString:@"\t" withString:@" "]
	    stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
}

static void
write_line(int fd, NSString *line)
{
	NSData *bytes = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];

	if (fd >= 0) {
		(void)write(fd, bytes.bytes, bytes.length);
		(void)fsync(fd);
	}
}

/* a line of the log as the Dart code writes them, KIND<TAB>name<TAB>detail, and on the console */
static void
log_line(NSString *kind, NSString *name, NSString *detail)
{
	NSString *line = [NSString stringWithFormat:@"%@\t%@\t%@", kind, name, one_line(detail)];

	write_line(g_log, line);
	say(@"%@", line);
}

/*
 * The state file, a line an event, KIND<TAB>name[<TAB>what is known]: "mark" (a check that took a launch down: skipped
 * until Run again), "running" (a check starts; written before it does), "ended", "done". What the last launch left
 * "running" is what took it down.
 */
static void
state_line(NSString *kind, NSString *name, NSString *known)
{
	write_line(g_state, known != nil ? [NSString stringWithFormat:@"%@\t%@\t%@", kind, name, one_line(known)] :
	    [NSString stringWithFormat:@"%@\t%@", kind, name]);
}

/* the check running now: in the state file first, then where the crash handler looks; nil: it has ended */
static void
running(NSString *name)
{
	if (name != nil) {
		state_line(@"running", name, nil);
		strlcpy(g_item, name.UTF8String ?: "?", sizeof(g_item));
	} else if (g_item[0] != '\0') {
		state_line(@"ended", @(g_item), nil);
		g_item[0] = '\0';
	}
}

/*
 * What the state file says of earlier launches: the checks marked since the last Run again (name -> what is known),
 * and the one a launch ended in the middle of ("running", never ended), marked now -- with the CRASHED line the crash
 * handler left in the log for it, if it did (*down: its name). Run again forgets them all. The state file is begun
 * again with the marks alone.
 */
static NSDictionary<NSString *, NSString *> *
marks_begin(BOOL again, NSString **down)
{
	NSString *state = [NSString stringWithContentsOfFile:docs_path(@"fluttercheck.state") encoding:NSUTF8StringEncoding
	    error:nil] ?: @"";
	NSMutableDictionary<NSString *, NSString *> *marks = [NSMutableDictionary dictionary];
	NSString *now = nil;

	*down = nil;
	for (NSString *line in [state componentsSeparatedByString:@"\n"]) {
		NSArray<NSString *> *f = [line componentsSeparatedByString:@"\t"];

		if (f.count < 2) {
			continue;
		}
		if ([f[0] isEqualToString:@"mark"]) {
			marks[f[1]] = f.count > 2 ? f[2] : @"took an earlier launch down";
		} else if ([f[0] isEqualToString:@"running"]) {
			now = f[1];
		} else if ([f[0] isEqualToString:@"ended"] || [f[0] isEqualToString:@"done"]) {
			now = nil;
		}
	}
	if (again) {
		[marks removeAllObjects];
	} else if (now != nil && marks[now] == nil) {
		NSString *log = [NSString stringWithContentsOfFile:docs_path(@"fluttercheck.log") encoding:NSUTF8StringEncoding
		    error:nil] ?: @"";
		NSString *prefix = [NSString stringWithFormat:@"CRASHED\t%@\t", now], *known = nil;

		for (NSString *line in [log componentsSeparatedByString:@"\n"]) {
			if ([line hasPrefix:prefix]) {
				known = [line substringFromIndex:prefix.length];
			}
		}
		marks[now] = [NSString stringWithFormat:@"took the application down at an earlier launch (%@); skipped until "
		    "Run again", known ?: @"nothing was written on the way down: ended from outside, or by the system"];
		*down = now;
	}
	if (g_state >= 0) {
		close(g_state);
	}
	g_state = open(docs_path(@"fluttercheck.state").fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND,
	    0644);
	for (NSString *name in marks) {
		state_line(@"mark", name, marks[name]);
	}
	return marks;
}

#pragma mark a crash: written down on the way out

/* (called by the process's handler, main.m's, which then lets the signal take the application down) */
static void
crashed(int signal_number)
{
	static const char *const names[NSIG] = { [SIGSEGV] = "SIGSEGV", [SIGBUS] = "SIGBUS", [SIGILL] = "SIGILL",
	    [SIGABRT] = "SIGABRT", [SIGTRAP] = "SIGTRAP", [SIGFPE] = "SIGFPE", [SIGSYS] = "SIGSYS" };
	const char *name = signal_number > 0 && signal_number < NSIG && names[signal_number] != NULL ? names[signal_number] :
	    "a signal";
	char line[1400];
	int n;

	if (g_item[0] == '\0') {
		return;
	}
	/* (check_crash_where: "signal N at pc image+0x..., lr ..., frames ...\n") */
	n = snprintf(line, sizeof(line), "CRASHED\t%s\t%s: %s", g_item, name, check_crash_where[0] != '\0' ?
	    check_crash_where : "where is not known\n");
	if (n <= 0) {
		return;
	}
	if (n >= (int)sizeof(line)) {
		n = (int)sizeof(line) - 1;
		line[n - 1] = '\n';
	}
	if (g_log >= 0) {
		(void)write(g_log, line, (size_t)n);
		(void)fsync(g_log);
	}
	n = snprintf(line, sizeof(line), "fluttercheck: %s CRASHED %s (the next run marks it and goes on)\n", g_item, name);
	if (g_console >= 0 && n > 0) {
		(void)write(g_console, line, (size_t)(n < (int)sizeof(line) ? n : (int)sizeof(line) - 1));
	}
}

static void
uncaught(NSException *exception)
{
	if (g_item[0] != '\0') {
		log_line(@"CRASHED", @(g_item), [NSString stringWithFormat:@"%@: %@ (%@)", exception.name, exception.reason,
		    check_backtrace(exception)]);
	}
}

#pragma mark the screen

@interface FlutterTabController : UIViewController
- (void)askedToRun;
- (void)note:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
@end

#define TAKE_TRIES      20      /* a run asked for by URL waits for the tab on the screen: tried this often, 0.5 s apart */

@implementation FlutterTabController {
	UIView *_stage;                 /* where Flutter's view goes */
	UITextView *_list;              /* this tab's own lines: what it did, and each result as the Dart code gives it */
	NSMutableAttributedString *_text;
	UIViewController *_flutter;     /* the FlutterViewController, while an engine is up */
	id _engine, _channel;
	NSDictionary<NSString *, NSString *> *_marks;
	NSTimer *_wait;                 /* for the Dart program's first word */
	BOOL _ran, _busy;
	BOOL _asked;                    /* a run asked for by systemcheck://flutter/run, not begun yet (one at most) */
	BOOL _openedNow;                /* the tab's opening run began in this turn of the main thread */
}

- (instancetype)init
{
	if ((self = [super init]) != nil) {
		self.navigationItem.title = @"Flutter Check";
		self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Run"
		    style:UIBarButtonItemStylePlain target:self action:@selector(runButton)];
		_text = [NSMutableAttributedString new];
		[self intro];
	}
	return self;
}

- (void)intro
{
	[_text setAttributedString:[NSAttributedString new]];
	[self line:@"Flutter Check's checks (frames, tree, shapes, layers, shader, blur, image, text) in Flutter's engine -- "
	    "Impeller on Metal -- which this app starts only on this tab. Log: Documents/fluttercheck.log." color:nil];
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = UIColor.blackColor;
	_stage = [UIView new];
	_stage.backgroundColor = UIColor.blackColor;
	_stage.clipsToBounds = YES;
	[self.view addSubview:_stage];
	_list = [UITextView new];
	_list.editable = NO;
	_list.backgroundColor = UIColor.blackColor;
	_list.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
	_list.attributedText = _text;
	[self.view addSubview:_list];
}

- (void)viewDidLayoutSubviews
{
	CGRect all = self.view.bounds;
	UIEdgeInsets safe = self.view.safeAreaInsets;
	CGFloat height = MAX(all.size.height - safe.top - safe.bottom, 0), stage = floor(height * 0.6);

	[super viewDidLayoutSubviews];
	_stage.frame = CGRectMake(0, safe.top, all.size.width, stage);
	_list.frame = CGRectMake(0, safe.top + stage, all.size.width, height - stage);
	_flutter.view.frame = _stage.bounds;
}

/* opened: the first run of this launch (which is also the run of a systemcheck://flutter/run that opened the tab) */
- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	if (!_ran && !_busy) {
		_openedNow = YES;
		dispatch_async(dispatch_get_main_queue(), ^{
			self->_openedNow = NO;
		});
		[self runButton];
	} else {
		[self takeAsked:0];
	}
}

/*
 * systemcheck://flutter/run: a run as the button starts one -- Run, or Run again (a new engine) once the tab has run --
 * at every URL, the tab in front or not, a run finished or not: one asked for during a run starts when it ends (one,
 * however many were asked for). Not inside the URL's delivery: the tab the URL brings to the front settles first (under
 * More, the tab brought to the front again was off the screen for a moment then, and the run asked for never came,
 * 2026-12-25), and the run begins once the tab is on the screen.
 */
- (void)askedToRun
{
	if (_openedNow) {
		/* (the URL opened the tab, and the tab's opening run has begun in this same turn: that is the run asked for) */
		_openedNow = NO;
		return;
	}
	_asked = YES;
	if (_busy) {
		say(@"systemcheck://flutter/run during a run: another starts when it ends");
	}
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
		[self takeAsked:TAKE_TRIES];
	});
}

/* the run asked for, if there is one and no run is going on, once the tab is on the screen: tried again 0.5 s later
   `left` more times; after that it waits for the tab to appear */
- (void)takeAsked:(int)left
{
	if (!_asked || _busy) {
		return;
	}
	if (self.viewIfLoaded.window == nil) {
		if (left > 0) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
				[self takeAsked:left - 1];
			});
		} else {
			say(@"systemcheck://flutter/run: the tab is not on the screen; the run starts when it is");
		}
		return;
	}
	say(@"systemcheck://flutter/run: %@", _ran ? @"Run again" : @"Run");
	[self runButton];
}

/* Run: the first in a launch keeps the marks of earlier launches; Run again forgets them */
- (void)runButton
{
	BOOL again = _ran;

	if (_busy) {
		say(@"a run is going on: not started again");
		return;
	}
	_asked = NO;            /* (whatever starts a run now is the run asked for) */
	_ran = YES;
	self.navigationItem.rightBarButtonItem.title = @"Run again";
	[self run:again];
}

- (void)line:(NSString *)text color:(UIColor *)color
{
	NSDictionary *style = @{
		NSFontAttributeName: [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular],
		NSForegroundColorAttributeName: color ?: [UIColor colorWithWhite:0.62 alpha:1],
	};

	[_text appendAttributedString:[[NSAttributedString alloc] initWithString:[text stringByAppendingString:@"\n"]
	    attributes:style]];
	if (_list != nil) {
		_list.attributedText = _text;
		[_list scrollRangeToVisible:NSMakeRange(_text.length, 0)];
	}
}

- (void)note:(NSString *)format, ...
{
	va_list arguments;
	NSString *text;

	va_start(arguments, format);
	text = [[NSString alloc] initWithFormat:format arguments:arguments];
	va_end(arguments);
	say(@"%@", text);
	[self line:text color:nil];
}

- (void)result:(NSString *)verdict name:(NSString *)name detail:(NSString *)detail
{
	UIColor *color = [verdict isEqualToString:@"PASS"] ? [UIColor colorWithRed:0.42 green:0.6 blue:0.42 alpha:1] :
	    [verdict isEqualToString:@"CRASHED"] ? [UIColor colorWithRed:0.62 green:0.45 blue:0.75 alpha:1] :
	    [UIColor colorWithRed:0.69 green:0.38 blue:0.38 alpha:1];

	[self line:[NSString stringWithFormat:@"%@  %@: %@", verdict, name, detail] color:color];
}

- (void)run:(BOOL)again
{
	NSString *down = nil, *how = nil, *problem = nil;

	[self loadViewIfNeeded];
	_busy = YES;
	self.navigationItem.rightBarButtonItem.enabled = NO;
	[self intro];
	_marks = marks_begin(again, &down);
	if (down != nil) {
		[self note:@"%@ took the last launch down: marked, skipped until Run again", down];
	} else if (_marks.count != 0) {
		[self note:@"marked at an earlier launch, skipped until Run again: %@",
		    [_marks.allKeys componentsJoinedByString:@", "]];
	}
	/* (the log begun afresh here -- the Dart code begins it again when it starts, as Flutter Check does) */
	if (g_log >= 0) {
		close(g_log);
	}
	g_log = open(docs_path(@"fluttercheck.log").fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
	if (_marks[@"engine"] != nil) {
		[self stopEngine];
		[self alone:@"CRASHED" detail:_marks[@"engine"]];
		return;
	}
	running(@"engine");
	[self stopEngine];      /* (Run again: the last run's engine let go first) */
	if (check_metal_device(&how) == nil) {
		problem = [NSString stringWithFormat:@"no Metal device (%@): Flutter's engine stops an application that has "
		    "none, so it was not started", how];
	} else {
		[self note:@"Metal: %@", how];
		problem = [self startEngine];
	}
	if (problem != nil) {
		[self stopEngine];
		running(nil);
		[self alone:@"FAIL" detail:problem];
		return;
	}
	[self note:@"engine: started (Flutter.framework, App.framework); waiting for the Dart program"];
	_wait = [NSTimer scheduledTimerWithTimeInterval:WORD_SECONDS target:self selector:@selector(noWord) userInfo:nil
	    repeats:NO];
}

/* the run's whole log written here, when no Dart program runs the checks: run, the engine's line, done */
- (void)alone:(NSString *)verdict detail:(NSString *)detail
{
	NSDictionary *info = NSBundle.mainBundle.infoDictionary;
	BOOL crash = [verdict isEqualToString:@"CRASHED"];
	NSString *summary = crash ? @"0 pass, 0 fail, 1 crashed" : @"0 pass, 1 fail";

	log_line(@"run", @"-", [NSString stringWithFormat:@"System Check %@ (%@), the Flutter tab: no checks ran",
	    info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"]]);
	log_line(verdict, @"engine", detail);
	[self result:verdict name:@"engine" detail:detail];
	log_line(@"done", @"-", summary);
	state_line(@"done", @"-", nil);
	[self finish:summary];
}

- (void)finish:(NSString *)summary
{
	[_wait invalidate];
	_wait = nil;
	[self line:[NSString stringWithFormat:@"done: %@", summary] color:nil];
	_busy = NO;
	self.navigationItem.rightBarButtonItem.enabled = YES;
	if (_asked) {
		/* (one asked for by URL during this run: it starts now, as Run again) */
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
			[self takeAsked:TAKE_TRIES];
		});
	}
}

/* the engine runs and its Dart program has said nothing: the run ends as failed (it is taken if it speaks later) */
- (void)noWord
{
	NSString *detail = [NSString stringWithFormat:@"the engine started, and its Dart program said nothing in %d s",
	    WORD_SECONDS];

	_wait = nil;
	running(nil);
	[self alone:@"FAIL" detail:detail];
}

/* Flutter.framework loaded, an engine made and run, its view put on the stage; nil, or what went wrong */
- (NSString *)startEngine
{
	static void *handle;
	NSString *frameworks = NSBundle.mainBundle.privateFrameworksPath;
	NSString *library = [frameworks stringByAppendingPathComponent:@"Flutter.framework/Flutter"];
	NSString *program = [frameworks stringByAppendingPathComponent:@"App.framework"];
	Class project, engine, view, channel;
	__weak FlutterTabController *weak = self;

	if (![NSFileManager.defaultManager fileExistsAtPath:library]) {
		return @"no Flutter.framework in the app (it was built without the Flutter tab's frameworks: flutter/build.sh "
		    "makes them)";
	}
	if (![NSFileManager.defaultManager fileExistsAtPath:[program stringByAppendingPathComponent:@"App"]]) {
		return @"no App.framework (the Dart program) in the app";
	}
	if (handle == NULL && (handle = dlopen(library.fileSystemRepresentation, RTLD_NOW)) == NULL) {
		return [NSString stringWithFormat:@"Flutter.framework would not load: %s", dlerror()];
	}
	project = NSClassFromString(@"FlutterDartProject");
	engine = NSClassFromString(@"FlutterEngine");
	view = NSClassFromString(@"FlutterViewController");
	channel = NSClassFromString(@"FlutterMethodChannel");
	if (project == Nil || engine == Nil || view == Nil || channel == Nil) {
		return @"Flutter.framework loaded, without one of FlutterDartProject, FlutterEngine, FlutterViewController, "
		    "FlutterMethodChannel";
	}
	if (![project instancesRespondToSelector:@selector(initWithPrecompiledDartBundle:)] ||
	    ![engine instancesRespondToSelector:@selector(initWithName:project:allowHeadlessExecution:)] ||
	    ![engine instancesRespondToSelector:@selector(runWithEntrypoint:)] ||
	    ![engine instancesRespondToSelector:@selector(binaryMessenger)] ||
	    ![engine instancesRespondToSelector:@selector(destroyContext)] ||
	    ![view instancesRespondToSelector:@selector(initWithEngine:nibName:bundle:)] ||
	    ![channel respondsToSelector:@selector(methodChannelWithName:binaryMessenger:)] ||
	    ![channel instancesRespondToSelector:@selector(setMethodCallHandler:)]) {
		return @"Flutter.framework's classes lack a method this tab calls";
	}
	@try {
		/* (the Dart program's bundle named, not searched for: App.framework is in Frameworks, and nothing loaded it) */
		id dart = [(id<SCFlutterAPI>)[project alloc] initWithPrecompiledDartBundle:[NSBundle bundleWithPath:program]];
		id<SCFlutterAPI> e = [(id<SCFlutterAPI>)[engine alloc] initWithName:@"systemcheck" project:dart
		    allowHeadlessExecution:YES];

		if (e == nil) {
			return @"FlutterEngine's init gave nil";
		}
		_engine = e;
		if (![e runWithEntrypoint:nil]) {
			return @"-[FlutterEngine runWithEntrypoint:] said NO: the engine did not start (its own console lines say "
			    "why)";
		}
		/* (the channel's handler set at once, on the main thread the Dart program's calls come to: none comes first) */
		_channel = [(Class<SCFlutterAPI>)channel methodChannelWithName:@"systemcheck/flutter"
		    binaryMessenger:[e binaryMessenger]];
		[(id<SCFlutterAPI>)_channel setMethodCallHandler:^(id<SCFlutterCall> call, SCFlutterReply reply) {
			FlutterTabController *me = weak;

			if (me != nil) {
				[me call:call reply:reply];
			} else {
				reply(nil);
			}
		}];
		_flutter = (UIViewController *)[(id<SCFlutterAPI>)[view alloc] initWithEngine:e nibName:nil bundle:nil];
		[self addChildViewController:_flutter];
		_flutter.view.frame = _stage.bounds;
		_flutter.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		[_stage addSubview:_flutter.view];
		[_flutter didMoveToParentViewController:self];
	} @catch (NSException *exception) {
		return [NSString stringWithFormat:@"%@: %@ (%@)", exception.name, exception.reason, check_backtrace(exception)];
	}
	return nil;
}

- (void)stopEngine
{
	[_wait invalidate];
	_wait = nil;
	if (_flutter != nil) {
		[_flutter willMoveToParentViewController:nil];
		[_flutter.view removeFromSuperview];
		[_flutter removeFromParentViewController];
		_flutter = nil;
	}
	if (_channel != nil) {
		[(id<SCFlutterAPI>)_channel setMethodCallHandler:nil];
		_channel = nil;
	}
	if (_engine != nil) {
		[(id<SCFlutterAPI>)_engine destroyContext];
		_engine = nil;
	}
}

/* the Dart program's calls (flutter/lib/main.dart's Host), on the main thread */
- (void)call:(id<SCFlutterCall>)call reply:(SCFlutterReply)reply
{
	NSString *method = call.method;
	id arguments = call.arguments;

	if ([method isEqualToString:@"begin"]) {
		[_wait invalidate];
		_wait = nil;
		running(nil);
		[self note:@"the Dart program runs the checks"];
		reply(_marks ?: @{});
	} else if ([method isEqualToString:@"running"] && [arguments isKindOfClass:NSString.class]) {
		running(arguments);
		reply(nil);
	} else if ([method isEqualToString:@"result"] && [arguments isKindOfClass:NSArray.class] &&
	    [(NSArray *)arguments count] == 3) {
		NSArray *f = arguments;

		running(nil);
		[self result:[NSString stringWithFormat:@"%@", f[0]] name:[NSString stringWithFormat:@"%@", f[1]]
		    detail:[NSString stringWithFormat:@"%@", f[2]]];
		reply(nil);
	} else if ([method isEqualToString:@"done"]) {
		running(nil);
		state_line(@"done", @"-", nil);
		[self finish:[NSString stringWithFormat:@"%@", arguments]];
		reply(nil);
	} else {
		/* (Flutter's FlutterMethodNotImplemented is one of its constants, not referred to here) */
		reply(nil);
	}
}

@end

#pragma mark the tab

static FlutterTabController *g_controller;

UIViewController *
flutter_controller(void)
{
	if (g_controller == nil) {
		g_console = open("/dev/console", O_WRONLY | O_NOCTTY);
		check_watch_crashes(crashed, uncaught);
		g_controller = [FlutterTabController new];
	}
	return g_controller;
}

void
flutter_run(void)
{
	[(FlutterTabController *)flutter_controller() askedToRun];
}
