#!/bin/bash
# Cross-compile arm64 Chromium with WebXR over OpenXR on Linux, for the
# Steam Frame. Runs on an x86-64 Linux machine, no root needed.
#
#   build/build.sh            # checkout, patch, build, package
#
# Needs about 90 GB free disk and several hours (about 9.5 h on a 6-core
# machine for the first build). Run it detached, e.g. in tmux:
#   tmux new -d -s chromium-xr 'build/build.sh > ~/chromium-xr/build.log 2>&1'
#
# Progress lines go to $CHROMIUM_XR_DIR/stage. The result is
# $CHROMIUM_XR_DIR/chromium-xr-arm64.tar.xz. Re-running resumes: the
# existing checkout and out/XR are reused, so a rebuild takes minutes.
# Set CHROMIUM_VERSION to build a different Chromium release (see README).
# Set CHROMIUM_XR_JOBS to limit parallel work during sync and compilation.
#
# For CI, where one job can't run for the whole build:
#   CHROMIUM_XR_STEPS  steps to run, in order (default "prepare build package")
#   BUILD_TIMEOUT      stop the build step after this many seconds and exit
#                      with 124; running the build step again continues it
#   CHROMIUM_XR_SISO   false builds with ninja instead of siso (default true)
set -euo pipefail

W=${CHROMIUM_XR_DIR:-$HOME/chromium-xr}
PATCHES=$(cd "$(dirname "$0")/../patches" && pwd)
# A Chromium release tag. 157.0.8088.0 (Canary) is the first release with all
# the upstream Linux OpenXR changes this build needs (see README).
CHROMIUM_VERSION=${CHROMIUM_VERSION:-159.0.8154.112}
REF=refs/tags/$CHROMIUM_VERSION
STEPS=${CHROMIUM_XR_STEPS:-prepare build package}
SYNC_JOBS=8
if [[ -n ${CHROMIUM_XR_JOBS:-} ]]; then
  if [[ ! $CHROMIUM_XR_JOBS =~ ^[1-9][0-9]*$ ]]; then
    echo "CHROMIUM_XR_JOBS must be a positive integer" >&2
    exit 2
  fi
  # A higher compile limit shouldn't increase sync concurrency.
  if [[ $CHROMIUM_XR_JOBS == [1-7] ]]; then SYNC_JOBS=$CHROMIUM_XR_JOBS; fi
fi

mkdir -p "$W"
# Absolute, so the paths below still work after the cd (e.g. CHROMIUM_XR_DIR=work).
W=$(cd "$W" && pwd)
cd "$W"
stage() { echo "$(date -Iseconds) $*" | tee -a "$W/stage"; }
# Stops the build before the disk fills up.
guard() {
  avail=$(df --output=avail -BG "$W" | tail -n 1 | tr -dc 0-9)
  if [ "$avail" -lt 12 ]; then stage "ABORT: only ${avail}G free for $W"; return 3; fi
}
export PATH="$W/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=${DEPOT_TOOLS_UPDATE:-1} DEPOT_TOOLS_METRICS=0

# Checkout, sync, local patches and gn gen.
prepare() {
  cd "$W"
  # Checks for a file, not the directory, so an interrupted clone is retried.
  if [ ! -x depot_tools/gclient ]; then
    rm -rf depot_tools
    git clone -q https://chromium.googlesource.com/chromium/tools/depot_tools.git
  fi

  if [ ! -f .gclient ]; then
    cat > .gclient <<'G'
solutions = [{ "name": "src", "url": "https://chromium.googlesource.com/chromium/src.git",
  "managed": False, "custom_deps": {}, "custom_vars": { "checkout_nacl": False } }]
target_os = ["linux"]
target_cpu = ["arm64"]
G
  fi

  # Fetch when there's no checkout yet (or the first fetch was interrupted), or
  # when CHROMIUM_VERSION names a different release than last time.
  if ! git -C src rev-parse -q --verify HEAD >/dev/null 2>&1 ||
      [ "$(cat "$W/ref" 2>/dev/null)" != "$REF" ]; then
    stage "fetch src at $REF"
    mkdir -p src
    [ -d src/.git ] || git -C src init -q
    git -C src remote get-url origin >/dev/null 2>&1 ||
      git -C src remote add origin https://chromium.googlesource.com/chromium/src.git
    git -C src fetch -q --depth=1 origin "$REF"
    # Drops the local patches; they're re-applied below.
    git -C src checkout -q --force FETCH_HEAD
    echo "$REF" > "$W/ref"
  fi
  guard
  stage "src at $(git -C src log -1 --format='%h %s')"

  rev=$(git -C src rev-parse HEAD)
  # Sync once per revision. After the patches below are applied, gclient sync
  # refuses to run on the modified checkout, so re-runs must skip it.
  if [ "$(cat "$W/synced" 2>/dev/null)" != "$rev" ]; then
    stage "gclient sync"
    gclient sync --nohooks --no-history -D --shallow --revision "src@$rev" -j "$SYNC_JOBS"
    guard
    stage "runhooks"
    gclient runhooks
    src/build/linux/sysroot_scripts/install-sysroot.py --arch=arm64
    echo "$rev" > "$W/synced"
  fi
  guard

  cd "$W/src"
  # Local fixes on top of the CLs. Each is applied once; re-runs skip it.
  for p in "$PATCHES"/*.patch; do
    if ! git apply --reverse --check "$p" 2>/dev/null; then
      git apply "$p"
      stage "applied $(basename "$p")"
    fi
  done

  mkdir -p out/XR
  # Rewritten on every run: change build settings here, not in out/XR/args.gn.
  # use_v4l2_codec: decode video on the Frame's V4L2 hardware decoder. That's
  # the only HEVC (H.265) decoder Chromium has on Linux, and most VR180/360
  # video is HEVC. The Frame has no VA-API driver, so VA-API is off; with both
  # on, Chromium would pick VA-API. Same pair as upstream's
  # linux-v4l2-codec-rel builder.
  cat > out/XR/args.gn <<A
target_os = "linux"
target_cpu = "arm64"
is_debug = false
is_official_build = false
is_component_build = false
dcheck_always_on = false
symbol_level = 0
blink_symbol_level = 0
v8_symbol_level = 0
proprietary_codecs = true
ffmpeg_branding = "Chrome"
use_v4l2_codec = true
use_vaapi = false
enable_nacl = false
use_remoteexec = false
use_siso = ${CHROMIUM_XR_SISO:-true}
treat_warnings_as_errors = false
A
  stage "gn gen"
  gn gen out/XR
  gn args out/XR --list=enable_openxr --short | tee -a "$W/stage"
  gn args out/XR --list=use_v4l2_codec --short | tee -a "$W/stage"
}

build() {
  cd "$W/src"
  stage "build"
  (
    # A foreground sleep would outlive the guard and hold the build log open.
    trap '
      if [[ -n "${timer:-}" ]]; then
        kill "$timer" 2>/dev/null || true
        wait "$timer" || true
      fi
      exit 0
    ' TERM
    while true; do
      sleep 600 &
      timer=$!
      wait "$timer" || exit
      unset timer
      guard || { pkill -u "$(id -u)" -f "(siso|ninja).*out/XR"; exit 3; }
    done
  ) &
  GUARD=$!
  trap 'kill $GUARD 2>/dev/null || true' EXIT
  local cmd=(autoninja -C out/XR)
  if [[ -n ${CHROMIUM_XR_JOBS:-} ]]; then cmd+=(-j "$CHROMIUM_XR_JOBS"); fi
  if [ -n "${BUILD_TIMEOUT:-}" ]; then
    # SIGINT lets the build save its state, so the next run picks it up.
    cmd=(timeout -k 5m -s INT "$BUILD_TIMEOUT" "${cmd[@]}")
  fi
  rc=0
  "${cmd[@]}" chrome chrome_sandbox chrome_crashpad_handler || rc=$?
  kill $GUARD 2>/dev/null || true
  wait "$GUARD" 2>/dev/null || true
  trap - EXIT
  [ "$rc" != 124 ] || stage "build stopped after ${BUILD_TIMEOUT}s, run again to continue"
  return "$rc"
}

package() {
  cd "$W/src"
  stage "package"
  cp -p chrome/app/theme/chromium/product_logo_256.png out/XR/product_logo_256.png
  cd out/XR
  files=(chrome chrome_sandbox chrome_crashpad_handler *.pak *.bin icudtl.dat locales product_logo_256.png)
  # GPU libraries aren't produced by every config; pack the ones that exist.
  for f in libEGL.so libGLESv2.so libvk_swiftshader.so libvulkan.so.1 vk_swiftshader_icd.json; do
    [ -e "$f" ] && files+=("$f")
  done
  local archive=$W/chromium-xr-arm64.tar.xz previous current
  local pack=(tar -cf - "${files[@]}")
  # A relink rules out reuse. Otherwise compare the complete tar streams,
  # including file modes and any additions or removals under locales/.
  if [[ -f "$archive" && ! chrome -nt "$archive" ]] &&
      previous=$(xz -dc --format=xz "$archive" 2>/dev/null | sha256sum) &&
      current=$("${pack[@]}" | sha256sum) &&
      [[ "$previous" == "$current" ]]; then
    stage "package unchanged"
  else
    "${pack[@]}" | xz -c > "$archive"
  fi
  stage "DONE $(ls -la "$archive")"
}

for step in $STEPS; do
  case $step in
    prepare|build|package) "$step" ;;
    *) echo "unknown step: $step" >&2; exit 2 ;;
  esac
done
