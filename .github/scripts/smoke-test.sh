#!/bin/bash
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/test home"
unset CHROMIUM_XR_HOME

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
printf 'LD_PRELOAD=%s\n' "${LD_PRELOAD-}"
EOF
chmod +x "$out/chrome"

CHROMIUM_XR_DIR="$tmp" CHROMIUM_XR_STEPS=package build/build.sh
dest=$HOME/chromium-xr
mkdir -p "$dest"
tar -xJf "$tmp/chromium-xr-arm64.tar.xz" -C "$dest"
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
(
  export LD_PRELOAD='/steam/32/gameoverlayrenderer.so libm.so.6:/steam/64/gameoverlayrenderer.so'
  source frame/chromium-xr
) > "$tmp/steam-args"
grep -Fxq 'LD_PRELOAD=libm.so.6' "$tmp/steam-args" || {
  echo "Expected the launcher to remove both Steam overlays and keep libm.so.6" >&2
  exit 1
}

# Repackage without optional GPU libraries, this time with a relative build directory.
rm "$out/libEGL.so" "$tmp/chromium-xr-arm64.tar.xz"
build=$PWD/build/build.sh
(
  cd "$tmp"
  CHROMIUM_XR_DIR=. CHROMIUM_XR_STEPS=package "$build"
)
tar -tJf "$tmp/chromium-xr-arm64.tar.xz" chrome > /dev/null
