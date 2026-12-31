#!/bin/bash
# SystemCheck.ipa, not signed by Apple: for an iOS that installs apps without Apple's signature (the K40 port), or for
# whatever re-signs it to put it on an iPhone.
#   macOS:      ./build.sh                      (Xcode's clang and iPhoneOS SDK, through xcrun)
#   elsewhere:  CC=<a clang that targets iOS and links with ld64> SDK=<an iPhoneOS SDK> ./build.sh
#               e.g. CC=xnu-clang SDK=$THEOS/sdks/iPhoneOS16.5.sdk
# OUT=DIR (default build/): DIR/Payload/SystemCheck.app and DIR/SystemCheck.ipa.
# With ldid on PATH (or LDID=another one) the program is signed with Entitlements.plist, the entitlement the light
# sensor's HID events need; without it, it keeps whatever signature the linker gave it, and the Sensors tab sees no
# light sensor.
# The Flutter tab's Flutter.framework (Flutter's engine) and App.framework (its Dart program) come from
# FLUTTER_FRAMEWORKS=DIR (default OUT/flutter, where flutter/build.sh puts them: macOS, Flutter, Xcode) into the app's
# Frameworks, signed by ldid as the program is (ad hoc, no entitlements). The program does not link them -- the tab
# loads Flutter.framework itself when it is opened -- so without them the app is built all the same, and its Flutter
# tab says that there is no engine.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HERE/build}
FLUTTER_FRAMEWORKS=${FLUTTER_FRAMEWORKS:-$OUT/flutter}
if [ -z "${SDK:-}" ] && command -v xcrun >/dev/null 2>&1; then
	SDK=$(xcrun --sdk iphoneos --show-sdk-path)
	CC=${CC:-$(xcrun --sdk iphoneos --find clang)}
fi
: "${SDK:?SDK: an iPhoneOS SDK (on macOS xcrun finds it)}"
CC=${CC:-clang}
LDID=${LDID:-ldid}
APP=$OUT/Payload/SystemCheck.app

rm -rf "$OUT/Payload" "$OUT/SystemCheck.ipa"
mkdir -p "$APP"
# (-target, not -arch and -miphoneos-version-min: a wrapper such as xnu-clang puts its own -target ios16.5 first, which
# wins over -miphoneos-version-min, and the program would then ask for iOS 16.5; the last -target is the one that counts)
# (OpenGLES linked by the program itself, not only through GLKit: the K40 port gives an application the GPU's OpenGL ES
# only when its main binary loads OpenGLES.framework. Metal, SpriteKit and SceneKit weakly: where one is missing, the
# application still starts and that test says so. IOKit: the SDK has its library, not its headers; the GPU's kernel
# service and the light sensor are reached through it. Accelerate: vImage, what the Pixels tab checks MPS against.
# No Flutter: the Flutter tab dlopens it from Frameworks, the rpath's folder, for what names itself @rpath/.)
$CC -target arm64-apple-ios15.0 -isysroot "$SDK" -O1 -fobjc-arc -Wl,-rpath,@executable_path/Frameworks \
	-framework UIKit -framework Foundation -framework CoreFoundation -framework CoreGraphics -framework QuartzCore \
	-framework OpenGLES -framework GLKit -framework CoreImage -framework AVFoundation -framework CoreMedia \
	-framework AudioToolbox -framework CoreMotion -framework CoreLocation -framework CoreBluetooth -framework CoreVideo \
	-framework CoreHaptics -framework IOKit -framework Accelerate \
	-weak_framework Metal -weak_framework MetalKit -weak_framework SpriteKit -weak_framework SceneKit \
	-weak_framework MetalPerformanceShaders -weak_framework Photos \
	-o "$APP/SystemCheck" "$HERE/main.m" "$HERE/gpu.m" "$HERE/metal.m" "$HERE/video.m" "$HERE/sensors.m" \
	"$HERE/motion.m" "$HERE/gps.m" "$HERE/effects.m" "$HERE/pixels.m" "$HERE/scene.m" "$HERE/flutter.m" "$HERE/ir.m" "$HERE/heapwatch.c"
if [ -f "$FLUTTER_FRAMEWORKS/Flutter.framework/Flutter" ] && [ -f "$FLUTTER_FRAMEWORKS/App.framework/App" ]; then
	mkdir -p "$APP/Frameworks"
	for name in Flutter App; do
		cp -R "$FLUTTER_FRAMEWORKS/$name.framework" "$APP/Frameworks/"
		# (what Xcode leaves out when it embeds a framework: its headers and module map)
		rm -rf "$APP/Frameworks/$name.framework/Headers" "$APP/Frameworks/$name.framework/Modules"
	done
	echo "build.sh: the Flutter tab's Flutter.framework and App.framework from $FLUTTER_FRAMEWORKS"
else
	echo "build.sh: no Flutter.framework and App.framework in $FLUTTER_FRAMEWORKS (flutter/build.sh makes them): the" \
	    "Flutter tab will have no engine"
fi
if command -v "$LDID" >/dev/null 2>&1; then
	sed 's/\r$//' "$HERE/Entitlements.plist" > "$OUT/Entitlements.plist"
	"$LDID" -S"$OUT/Entitlements.plist" "$APP/SystemCheck"
	echo "build.sh: signed by $LDID with Entitlements.plist"
	# (the frameworks ad hoc as the program is, in place of the signature they came with, whose seal of their files no
	# longer holds without the headers)
	for f in "$APP"/Frameworks/*.framework; do
		[ -d "$f" ] || continue
		rm -rf "$f/_CodeSignature"
		"$LDID" -S "$f/$(basename "$f" .framework)"
		echo "build.sh: $(basename "$f") signed by $LDID"
	done
fi
sed 's/\r$//' "$HERE/Info.plist" > "$APP/Info.plist"
cp "$HERE/test.mp4" "$APP/"
# the Metal tab's own shaders, built from source by github.com/xiongnemo/ios-alioth-devtools (metal/alioth-tests.metal,
# Xcode's compiler, for iOS 16): its release's alioth-tests.metallib, fetched once into build/ (METALLIB=FILE: that one)
METALLIB=${METALLIB:-$OUT/alioth-tests-v3.metallib}
if [ ! -f "$METALLIB" ]; then
	# (retried for two minutes: GitHub's release downloads answered 504 for a while on 2026-11-09)
	curl -fsSL --retry 6 --retry-delay 20 --retry-all-errors -o "$METALLIB" \
		https://github.com/xiongnemo/ios-alioth-devtools/releases/download/v3/alioth-tests.metallib
fi
cp "$METALLIB" "$APP/alioth-tests.metallib"
python3 -I "$HERE/mkicon.py" "$APP"
printf 'APPL????' > "$APP/PkgInfo"
(cd "$OUT" && python3 -c "import shutil; shutil.make_archive('SystemCheck', 'zip', '.', 'Payload')" && mv SystemCheck.zip SystemCheck.ipa)
ls -l "$OUT/SystemCheck.ipa"
