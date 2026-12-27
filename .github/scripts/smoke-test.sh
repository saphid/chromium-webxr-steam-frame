#!/bin/bash
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/test home"
unset CHROMIUM_XR_HOME CHROMIUM_XR_JOBS FAKE_NINJA_RC

out=$tmp/src/out/XR
theme=$tmp/src/chrome/app/theme/chromium
mkdir -p "$theme" "$out/locales"
touch "$theme/product_logo_256.png"
files=(chrome_sandbox chrome_crashpad_handler resources.pak snapshot_blob.bin
       icudtl.dat locales/en-US.pak libEGL.so)
for file in "${files[@]}"; do touch "$out/$file"; done
cat > "$out/chrome" <<'EOF'
#!/bin/bash
printf '%s\n' "$@"
preload=${LD_PRELOAD-}
printf 'LD_PRELOAD=%s\n' "${preload// /:}"
EOF
chmod +x "$out/chrome"

touch -t 200001010000 "$out/chrome"
CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=package build/build.sh
dest=$HOME/chromium-xr
mkdir -p "$dest"
package=$tmp/chromium-xr-arm64.tar.xz
tar -xJf "$package" -C "$dest"
for file in "${files[@]}" product_logo_256.png; do
  [[ -f "$dest/$file" ]] || { echo "Missing from package: $file" >&2; exit 1; }
done

url='https://example.invalid/?a=1&b=2'
frame/chromium-xr "$url" > "$tmp/args"
grep -Eq '^--enable-features=([^,]+,)*OpenXR(,|$)' "$tmp/args" || { echo "OpenXR disabled" >&2; exit 1; }
for arg in "--user-data-dir=$HOME/.config/chromium-xr" "$url"; do
  grep -Fxq -- "$arg" "$tmp/args" || { echo "Missing browser argument: $arg" >&2; exit 1; }
done

# Set LD_PRELOAD after Bash starts so its loader doesn't try to load the fake overlay.
check_preload() {
  (
    export LD_PRELOAD="$1"
    set --
    source frame/chromium-xr
  ) > "$tmp/steam-args"
  grep -Fxq "LD_PRELOAD=$2" "$tmp/steam-args" || {
    echo "Expected the launcher to pass LD_PRELOAD=$2 for $1" >&2
    exit 1
  }
}
overlay32=/steam/32/gameoverlayrenderer.so
overlay64=/steam/64/gameoverlayrenderer.so
check_preload "$overlay32 libm.so.6:$overlay64" libm.so.6
check_preload "libm.so.6:$overlay32 libc.so.6" libm.so.6:libc.so.6
check_preload "$overlay64" ''

# Repeating the package step should leave an identical archive untouched.
touch -t 200101010000 "$package" "$tmp/packed"
CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=package build/build.sh
if [[ "$package" -nt "$tmp/packed" ]]; then
  echo "Rewrote an unchanged package" >&2
  exit 1
fi

# A backdated change still needs to reach the archive.
echo updated > "$out/locales/en-US.pak"
touch -r "$out/chrome" "$out/locales/en-US.pak"
CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=package build/build.sh
tar -xJOf "$package" locales/en-US.pak | cmp - "$out/locales/en-US.pak"

# xz can emit all the right bytes before reporting a damaged stream.
printf x >> "$package"
CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=package build/build.sh
xz -t "$package"

# Repackage without optional GPU libraries in two relative build directories.
rm "$out/libEGL.so" "$package"
build=$PWD/build/build.sh
(
  cd "$tmp"
  mkdir 'build tree'
  cp -R src 'build tree/'
  for dir in . 'build tree'; do
    CHROMIUM_XR_DIR="$dir" CHROMIUM_XR_STEPS=package "$build"
    tar -tJf "$dir/chromium-xr-arm64.tar.xz" chrome > /dev/null
  done
)

# Finish a build while the disk guard is asleep. Its timer inherits the log pipe.
mkdir -p "$tmp/depot_tools"
ln -s /usr/bin/false "$tmp/depot_tools/pkill"
cat > "$tmp/depot_tools/sleep" <<'EOF'
#!/bin/bash
echo $$ > "$CHROMIUM_XR_DIR/timer.pid"
exec /bin/sleep 10
EOF
cat > "$tmp/depot_tools/autoninja" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$CHROMIUM_XR_DIR/build.args"
for ((i=0; i<100; i++)); do
  [[ -s "$CHROMIUM_XR_DIR/timer.pid" ]] && exit "${FAKE_NINJA_RC:-0}"
  /bin/sleep 0.01
done
echo "Disk guard timer did not start" >&2
exit 125
EOF
chmod +x "$tmp/depot_tools/"{sleep,autoninja}
CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=build "$build"
if kill -0 "$(cat "$tmp/timer.pid")" 2>/dev/null; then
  echo "Disk guard timer still running after build" >&2
  exit 1
fi
targets=(chrome chrome_sandbox chrome_crashpad_handler)
printf '%s\n' -C out/XR "${targets[@]}" | diff -u - "$tmp/build.args"

rm "$tmp/timer.pid"
CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=build CHROMIUM_XR_JOBS=2 BUILD_TIMEOUT=30 "$build"
printf '%s\n' -C out/XR -j 2 "${targets[@]}" | diff -u - "$tmp/build.args"

# Ninja treats zero as unlimited parallelism.
rm "$tmp/build.args"
rc=0
CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=build CHROMIUM_XR_JOBS=0 "$build" || rc=$?
if [[ $rc != 2 || -e "$tmp/build.args" ]]; then
  echo "Expected a zero job limit to be rejected before compilation" >&2
  exit 1
fi

# A slow restore can use up the whole 5 h 15 min compile window.
export RUNNER_TEMP="$tmp" CHROMIUM_XR_DIR="$tmp" GITHUB_OUTPUT="$tmp/status"
export PATH="$tmp/depot_tools:$PATH" JOB_START=0
printf '%s\n' '#!/bin/bash' 'echo "$NOW"' > "$tmp/depot_tools/date"
chmod +x "$tmp/depot_tools/date"
deadline=$((5 * 3600 + 15 * 60))
for now in "$deadline" "$((deadline + 1))"; do
  : > "$GITHUB_OUTPUT"
  NOW=$now .github/scripts/ci.sh build false false
  if [[ $(<"$GITHUB_OUTPUT") != status=running || -e "$tmp/build.args" ]]; then
    echo "Expected handoff without compilation at $now seconds" >&2
    exit 1
  fi
done

# A restored tree that didn't get any compile time is already packed.
mkdir "$tmp/checkpoint" "$tmp/restored"
echo object > "$tmp/checkpoint/test.o"
CHROMIUM_XR_DIR="$tmp/checkpoint" .github/scripts/ci.sh save
archive=$RUNNER_TEMP/build-tree/build-tree.tar.zst
cp "$archive" "$tmp/original.tar.zst"
: > "$GITHUB_OUTPUT"
NOW=$deadline CHROMIUM_XR_DIR="$tmp/restored" .github/scripts/ci.sh restore
NOW=$deadline CHROMIUM_XR_DIR="$tmp/restored" .github/scripts/ci.sh build false false
cmp "$tmp/checkpoint/test.o" "$tmp/restored/test.o"
cmp "$tmp/original.tar.zst" "$archive"
grep -Fxq 'status=running' "$GITHUB_OUTPUT"
grep -Fxq 'packed=true' "$GITHUB_OUTPUT"

# When compilation can run, free the download and pack the new work instead.
NOW=$((deadline - 30)) CHROMIUM_XR_DIR="$tmp/restored" .github/scripts/ci.sh restore
if [[ -e "$archive" ]]; then
  echo "Expected the download to be removed before compilation" >&2
  exit 1
fi

: > "$GITHUB_OUTPUT"
rc=0
NOW=$deadline .github/scripts/ci.sh build false true || rc=$?
if [[ $rc != 124 || -s "$GITHUB_OUTPUT" || -e "$tmp/build.args" ]]; then
  echo "Expected the last part to time out without compilation" >&2
  exit 1
fi

# With time left, only a timeout on a nonfinal part should request a handoff.
check_compile() {
  local ninja_rc=$1 last=$2 expected_rc=$3 expected_output=$4 rc=0 output
  rm -f "$tmp/timer.pid" "$tmp/build.args" "$package"
  : > "$GITHUB_OUTPUT"
  NOW=$((deadline - 30)) FAKE_NINJA_RC=$ninja_rc \
    .github/scripts/ci.sh build false "$last" || rc=$?
  if [[ ! -s "$tmp/build.args" || ! -s "$tmp/timer.pid" ]]; then
    echo "Expected compilation while time remains" >&2
    exit 1
  fi
  if [[ $expected_output == status=completed ]]; then
    tar -tJf "$package" chrome > /dev/null
  elif [[ -e "$package" ]]; then
    echo "Unexpected package after autoninja exit $ninja_rc" >&2
    exit 1
  fi
  output=$(<"$GITHUB_OUTPUT")
  if [[ $rc != "$expected_rc" || $output != "$expected_output" ]]; then
    echo "autoninja exit $ninja_rc, last=$last: expected $expected_rc '$expected_output', got $rc '$output'" >&2
    exit 1
  fi
}
check_compile 124 false 0 status=running
check_compile 124 true 124 ''
check_compile 1 false 1 ''
check_compile 0 true 0 status=completed
