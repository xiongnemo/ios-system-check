#!/bin/bash
# The Flutter tab's engine and Dart program: lib/main.dart and shaders/ (Flutter Check's checks) built as a Flutter
# module by `flutter build ios-framework`, release (the Dart code compiled ahead of time), into Flutter.framework (the
# engine) and App.framework (the Dart program, its shader and assets) -- the iOS arm64 slices of the two .xcframeworks,
# put in OUT (default build/flutter), where ../build.sh takes them from. macOS with Xcode, `flutter` on the PATH: the
# version .fvmrc names (GitHub Actions clones that one; another one only gets a warning).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HERE/../build/flutter}
WORK=$(mktemp -d)
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

have=$(flutter --version)
echo "$have"
want=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["flutter"])' "$HERE/.fvmrc")
if ! grep -q "^Flutter $want " <<< "$have"; then
	echo "flutter/build.sh: this is not Flutter $want, the version .fvmrc names: built with it all the same" >&2
fi
# (the module around the Dart code is Flutter's own template, made afresh: only pubspec.yaml, lib/ and shaders/ are ours)
flutter create --template module --org com.anzupop.ios --project-name fluttercheck "$WORK/fluttercheck"
cd "$WORK/fluttercheck"
cp "$HERE/pubspec.yaml" pubspec.yaml
rm -rf lib test
cp -R "$HERE/lib" lib
cp -R "$HERE/shaders" shaders
flutter pub get
# (not signed here: ../build.sh signs them with ldid, ad hoc, as it signs the program)
flutter build ios-framework --no-debug --no-profile --release --no-codesign --output="$WORK/frameworks"
find "$WORK/frameworks" -maxdepth 3 | sort
rm -rf "$OUT/Flutter.framework" "$OUT/App.framework"
for name in Flutter App; do
	# (the device's slice: ios-arm64, not ios-arm64_x86_64-simulator)
	slice=
	for d in "$WORK/frameworks/Release/$name.xcframework"/ios-arm64*; do
		case "$d" in
		*simulator*) ;;
		*) slice=$d ;;
		esac
	done
	[ -n "$slice" ] && [ -f "$slice/$name.framework/$name" ] || { echo "flutter/build.sh: no iOS device slice of $name.xcframework" >&2; exit 1; }
	cp -R "$slice/$name.framework" "$OUT/"
done
ls -l "$OUT/Flutter.framework/Flutter" "$OUT/App.framework/App"
du -sh "$OUT/Flutter.framework" "$OUT/App.framework"
