// What the parts of System Check share: each tab's controller, what a URL can ask of a tab, and the one crash handler
// of the process.
#import <UIKit/UIKit.h>

/* the tabs' controllers, made once (main.m puts the list-like ones in a navigation controller) */
UIViewController *gpu_controller(void);         /* gpu.m: GPU Check */
UIViewController *metal_controller(void);       /* metal.m: Metal Check */
UIViewController *video_controller(void);       /* video.m: a video through AVPlayer */
UIViewController *sensor_controller(void);      /* sensors.m: Sensor Check */
UIViewController *motion_controller(void);      /* motion.m: Motion Test */
UIViewController *gps_controller(void);         /* gps.m: the satellites, the fix (after the GPS Status app) */
UIViewController *effects_controller(void);     /* effects.m: backdrop blurs, springs, thumbnails, Metal -- timed */
UIViewController *pixels_controller(void);      /* pixels.m: Metal's and Core Image's pixels against references */
UIViewController *scene_controller(void);       /* scene.m: a game-like Metal scene, timed pass by pass, hashed */
/* flutter.m: Flutter Check's checks in Flutter's engine -- a plain controller: the engine is loaded only when the tab
   is opened (or at flutter_run), never by making the controller */
UIViewController *flutter_controller(void);
UIViewController *ir_controller(void);          /* ir.m: the K40 port's infrared LED (/dev/hakios-ir) */

/* systemcheck://<tab>/run: the tab's tests, as its Run button would start them (the tab is in front by then) */
void gpu_run(void);
void metal_run(void);
/* systemcheck://metal/stress[?seconds=N]: the Metal tab's Stress button (~30 s; N s asked for, at most 1800 -- 0: 30) */
void metal_stress(double seconds);
void metal_only(NSString *names);                /* systemcheck://metal/only?tests=NAME[,NAME...]: those alone */
void metal_skinning(void);                      /* systemcheck://metal/skinning: metal.compute.skinning.frame alone */
void video_run(void);
void gps_run(void);                             /* a DEMO sky: made-up satellites, to check the drawing */
void effects_run(void);                         /* every scenario, 10 s each */
void effects_photos(void);                      /* systemcheck://effects/photos: 60 made-up photos into the library */
void effects_camera(void);                      /* systemcheck://effects/camera: the camera as an application sees it */
/* systemcheck://effects/still[?scene=NAME][&hold=SECONDS]: NAME (nil: every scenario in turn) frozen, then
   "effectscheck: still NAME ready" and held HOLD seconds (<= 0: 2) for a screenshot */
void effects_still(NSString *scene, double hold);
void pixels_run(void);                          /* every case of the Pixels tab, on a thread of its own */
/* systemcheck://scene/run[?seconds=N][&scale=S][&cbs=6|2|1][&view=NAME][&resolve=opaque], the query as names and
   values: the Scene tab's Run -- 1 s of warm-up, N s measured (30; 0: only the checked frames), the 3D passes at S of
   the screen's size (0.6; 0.25..1), the frame in 6 command buffers (one a part), 2 (as a Unity game commits it) or 1;
   view final (the default), hdr, post, depth, normal, albedo, nodepth or shadow; resolve=opaque: no transparent pass;
   lut=off, tonemap=off, bloom=off, vignette=off, fxaa=off: that post stage left out */
void scene_run(NSDictionary<NSString *, NSString *> *query);
/* systemcheck://scene/pattern[?seconds=N][&pattern=anim] (build 41): a fixed test pattern on the full-screen
   CAMetalLayer, BGRA8Unorm, a drawable a frame for N s (10; 0.5..600); anim: its counter band the drawable's number */
void scene_pattern(NSDictionary<NSString *, NSString *> *query);
/* systemcheck://flutter/run: a Flutter tab run at every call, as its button starts one (the first in a launch: Run,
   when the tab is first shown; then Run again: a new engine, the marks of earlier launches forgotten); one asked for
   during a run starts when that run ends */
void flutter_run(void);
/* systemcheck://ir/run: the IR tab's Run -- /dev/hakios-ir probed twice, its status read, nothing lit (SKIP without the
   node); systemcheck://ir/flash: its Test flash, one 38 kHz frame of 5000, 5000, 5000 us (boot-arg ir=2; ir=1: SKIP).
   Either starts at once, on the tab's own queue; one asked for while the other runs is not started */
void ir_run(void);
void ir_flash(void);

/*
 * Metal's device for the process (metal.m): Metal's own, or -- where Metal has none -- the K40 port's driver,
 * registered by this application once (as the Metal tab's metal.register does; Metal aborts a process with two). nil
 * when there is none, with why in *how; otherwise *how says where it came from.
 */
@protocol MTLDevice;
id<MTLDevice> check_metal_device(NSString **how);

/* Whether the GPU tab has made an SKView / SCNView in this process (gpu.m sets them). SpriteKit and SceneKit pick
   OpenGL ES or Metal once a process, so the Metal tab's spritekit and scenekit tests mean something only before. */
extern BOOL check_gl_spritekit_used, check_gl_scenekit_used;

/*
 * The process's one crash handler, shared by the tabs that keep a log of what they ran: on a fatal signal each
 * on_signal is called (it may only write(2) and fsync(2), to descriptors opened before), then the signal takes the
 * application down as it would have; on an uncaught exception, each on_exception. Either may be NULL.
 */
void check_watch_crashes(void (*on_signal)(int signal), void (*on_exception)(NSException *exception));

/* the fatal signal's "signal N at pc image+0x..., lr ..., frames ..." (newline-terminated), set before the on_signal
   hooks run, so that a tab's log says where as well as which test: the console line alone is lost when the kernel's
   message buffer wraps in a long run (2026-11-09) */
extern char check_crash_where[1024];

/* where an exception was thrown, for a log line: "slide 0x...: 0x... 0x..." -- the shared cache's slide and the
   return addresses, which the port's tools turn into names (work/wsl/dsc-a2s.sh SLIDE ADDR...) */
NSString *check_backtrace(NSException *exception);
