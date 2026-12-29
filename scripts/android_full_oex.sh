#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CXX="${CXX:-clang++}"
CC="${CC:-clang}"
PYTHON="${PYTHON:-python3}"
NET="${NET:-nn-b1a57edbea57.nnue}"
OEX_TEMPLATE_DIR="${OEX_TEMPLATE_DIR:-$HOME/OEX-Template}"
BUILD_DIR="$ROOT/build/android-full-oex"
PROFILE_DIR="$BUILD_DIR/profile"
STAGE_DIR="$BUILD_DIR/oex-project"
ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"
export ANDROID_HOME ANDROID_SDK_ROOT

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

need "$CXX"
need "$CC"
need "$PYTHON"
need llvm-profdata
READELF="$(command -v llvm-readelf || command -v readelf || true)"
[[ -n "$READELF" ]] || die "Install llvm or binutils to provide readelf."
[[ -f "$NET" ]] || die "NNUE not found: $NET"
[[ -d "$OEX_TEMPLATE_DIR" ]] || die "OEX template not found: $OEX_TEMPLATE_DIR"
[[ -n "$ANDROID_HOME" ]] || die "Set ANDROID_HOME to your Android SDK directory."
[[ -f "$ANDROID_HOME/platforms/android-35/android.jar" ]] || die "Install Android SDK platform 35 first."
[[ -d "$ANDROID_HOME/build-tools" ]] || die "Android SDK build-tools directory missing."

AAPT2="$(command -v aapt2 || true)"
ZIPALIGN="$(command -v zipalign || true)"
[[ -n "$AAPT2" ]] || die "Termux ARM64 aapt2 is required."
[[ -n "$ZIPALIGN" ]] || die "Termux ARM64 zipalign is required."

mkdir -p "$BUILD_DIR" "$PROFILE_DIR"
rm -f "$PROFILE_DIR"/*.profraw "$PROFILE_DIR/axiom.profdata"

printf '\n==> Generate Axiom source\n'
"$PYTHON" src/amalgamate.py

printf '\n==> Embed Stockfish 16.1 Big NNUE\n'
"$CXX" -O2 -std=c++17 embed_nnue.cpp -o "$BUILD_DIR/embed_nnue"
"$BUILD_DIR/embed_nnue" "$NET" "$BUILD_DIR/nnue_blob.cpp"

COMMON_FLAGS=(-O3 -std=c++17 -pthread -DNDEBUG -fno-exceptions -fno-rtti -flto -fPIE -march=armv8-a -DEMBED_NNUE -DUSE_FATHOM -Ifathom)
LINK_FLAGS=(-flto -pie -pthread -Wl,-z,max-page-size=16384)

printf '\n==> Compile NNUE and Fathom objects\n'
"$CXX" -O2 -std=c++17 -fPIE -c "$BUILD_DIR/nnue_blob.cpp" -o "$BUILD_DIR/nnue_blob.o"
"$CC" -O3 -march=armv8-a -fPIE -DUSE_FATHOM -Ifathom -c fathom/tbprobe.c -o "$BUILD_DIR/fathom_tbprobe.o"

printf '\n==> PGO instrumentation build\n'
"$CXX" "${COMMON_FLAGS[@]}" -fprofile-instr-generate engine.cpp "$BUILD_DIR/nnue_blob.o" "$BUILD_DIR/fathom_tbprobe.o" "${LINK_FLAGS[@]}" -fprofile-instr-generate -o "$BUILD_DIR/axiom-pgo"

printf '\n==> Run bench 13 to collect PGO data\n'
LLVM_PROFILE_FILE="$PROFILE_DIR/axiom-%p.profraw" "$BUILD_DIR/axiom-pgo" bench 13
shopt -s nullglob
PROFILES=("$PROFILE_DIR"/*.profraw)
(( ${#PROFILES[@]} > 0 )) || die "PGO generated no profile data."
llvm-profdata merge -o "$PROFILE_DIR/axiom.profdata" "${PROFILES[@]}"

printf '\n==> Final PGO-optimized ARM64 PIE build\n'
"$CXX" "${COMMON_FLAGS[@]}" -fprofile-instr-use="$PROFILE_DIR/axiom.profdata" engine.cpp "$BUILD_DIR/nnue_blob.o" "$BUILD_DIR/fathom_tbprobe.o" "${LINK_FLAGS[@]}" -o "$BUILD_DIR/libaxiom.so"
"$READELF" -h "$BUILD_DIR/libaxiom.so" | grep -E 'Class:|Machine:|Type:'
"$READELF" -l "$BUILD_DIR/libaxiom.so" | grep -q 'Requesting program interpreter' || die "Missing Android ELF interpreter."

printf '\n==> Stage OEX project\n'
rm -rf "$STAGE_DIR"
mkdir -p "$(dirname "$STAGE_DIR")"
cp -a "$OEX_TEMPLATE_DIR" "$STAGE_DIR"
APP_DIR="$STAGE_DIR/app"
ENGINE_DIR="$APP_DIR/src/main/jniLibs/arm64-v8a"
ENGINE_LIST="$APP_DIR/src/main/res/xml/enginelist.xml"
[[ -d "$APP_DIR" ]] || die "OEX template is missing app/."
[[ -f "$ENGINE_LIST" ]] || die "OEX template is missing enginelist.xml."
mkdir -p "$ENGINE_DIR"
install -m 755 "$BUILD_DIR/libaxiom.so" "$ENGINE_DIR/libaxiom.so"
if "$READELF" -d "$BUILD_DIR/libaxiom.so" | grep -q 'libc++_shared.so'; then
  [[ -f "$PREFIX/lib/libc++_shared.so" ]] || die "Axiom needs libc++_shared.so, but it was not found in $PREFIX/lib."
  install -m 755 "$PREFIX/lib/libc++_shared.so" "$ENGINE_DIR/libc++_shared.so"
fi

"$PYTHON" - "$ENGINE_LIST" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
if 'filename="libaxiom.so"' not in s:
    s = s.replace("</enginelist>", '    <engine name="Axiom" filename="libaxiom.so" target="arm64-v8a" />\n</enginelist>')
p.write_text(s, encoding="utf-8")
PY

printf '\n==> Upgrade copied OEX project for Java 21 / Gradle 8.7\n'
"$PYTHON" - "$STAGE_DIR" "$AAPT2" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
aapt2 = sys.argv[2]

(root / "build.gradle").write_text("""buildscript {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
    dependencies { classpath 'com.android.tools.build:gradle:8.5.2' }
}
allprojects { repositories { google(); mavenCentral() } }
""", encoding="utf-8")

app = root / "app" / "build.gradle"
s = app.read_text(encoding="utf-8")
s = s.replace('buildToolsVersion "29.0.3"', '')
s = s.replace('buildToolsVersion "28.0.3"', '')
s = s.replace('compileSdkVersion 29', 'compileSdkVersion 35')
if "namespace " not in s:
    s = s.replace("android {", "android {\n    namespace 'ccc.chess.engines'", 1)

candidates = [
    root / "app" / "chessEngineSupportLibrary",
    root / "chessEngineSupportLibrary",
    root / "ChessEngineSupportLibrary" / "chessEngineSupportLibrary",
]
lib = next((p for p in candidates if (p / "build.gradle").is_file()), None)
settings = ["include ':app'"]
if lib:
    rel = lib.relative_to(root).as_posix()
    settings += [
        "include ':chessEngineSupportLibrary'",
        "project(':chessEngineSupportLibrary').projectDir = file('%s')" % rel
    ]
    if "project(':chessEngineSupportLibrary')" not in s:
        s = s.replace("dependencies {", "dependencies {\n    implementation project(':chessEngineSupportLibrary')", 1)
    lp = lib / "build.gradle"
    ls = lp.read_text(encoding="utf-8")
    ls = ls.replace('buildToolsVersion "29.0.3"', '')
    ls = ls.replace('buildToolsVersion "28.0.3"', '')
    ls = ls.replace('compileSdkVersion 29', 'compileSdkVersion 35')
    if "namespace " not in ls:
        ls = ls.replace("android {", "android {\n    namespace 'com.kalab.chess.enginesupport'", 1)
    lp.write_text(ls, encoding="utf-8")

app.write_text(s, encoding="utf-8")
manifest = root / "app" / "src" / "main" / "AndroidManifest.xml"
ms = manifest.read_text(encoding="utf-8")
ms = ms.replace(' package="ccc.chess.engines"', '')
if "android:extractNativeLibs" not in ms:
    ms = ms.replace("<application", '<application android:extractNativeLibs="true"', 1)
manifest.write_text(ms, encoding="utf-8")
if lib:
    lm = lib / "src" / "main" / "AndroidManifest.xml"
    if lm.exists():
        ls = lm.read_text(encoding="utf-8")
        ls = ls.replace(' package="com.kalab.chess.enginesupport"', '')
        lm.write_text(ls, encoding="utf-8")
(root / "settings.gradle").write_text("\n".join(settings) + "\n", encoding="utf-8")
(root / "gradle" / "wrapper" / "gradle-wrapper.properties").write_text(
    "distributionBase=GRADLE_USER_HOME\ndistributionPath=wrapper/dists\n"
    "zipStoreBase=GRADLE_USER_HOME\nzipStorePath=wrapper/dists\n"
    "distributionUrl=https\\://services.gradle.org/distributions/gradle-8.7-bin.zip\n",
    encoding="utf-8")
props = root / "gradle.properties"
old = props.read_text(encoding="utf-8") if props.exists() else ""
lines = [line for line in old.splitlines() if not line.startswith("android.aapt2FromMavenOverride=")]
lines += ["android.useAndroidX=true", "android.enableJetifier=true",
          "android.aapt2FromMavenOverride=" + aapt2]
props.write_text("\n".join(dict.fromkeys(lines)) + "\n", encoding="utf-8")
PY

BT="$(find "$ANDROID_HOME/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
[[ -n "$BT" ]] || die "No Android build-tools version installed."
ln -sf "$ZIPALIGN" "$BT/zipalign"

printf '\n==> Build OEX APK\n'
(cd "$STAGE_DIR" && bash ./gradlew --no-daemon --max-workers=2 :app:assembleDebug)

APK="$APP_DIR/build/outputs/apk/debug/app-debug.apk"
[[ -f "$APK" ]] || die "APK not found after Gradle build."
OUT="$BUILD_DIR/Axiom-OEX.apk"
cp "$APK" "$OUT"
printf '\nSUCCESS: %s\n' "$OUT"
