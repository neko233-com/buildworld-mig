#!/usr/bin/env bash
# Regression tests for release asset downloads in scripts/install.sh:
# current releases ship one archive asset; older releases (through v1.17.15)
# shipped 900 KiB .partNNN chunks and must still install.
set -eu

script="${1:?install.sh path required}"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

asset="buildworld-linux-amd64.tar.gz"
bundle="$fixture/$asset"
bundle_dir="$fixture/bundle"
mkdir -p "$bundle_dir"
cat > "$bundle_dir/buildworld" <<'EOF'
#!/usr/bin/env sh
case "${1:-}" in
  status) echo "BuildWorld is not running" ;;
esac
exit 0
EOF
chmod +x "$bundle_dir/buildworld"
for name in buildworld-server buildworld-worker apply-update.sh; do
  printf 'fixture\n' > "$bundle_dir/$name"
done
tar -czf "$bundle" -C "$bundle_dir" .
bundle_sum="$(sha256sum "$bundle" | awk '{print $1}')"

stub="$fixture/stub"
mkdir -p "$stub"
cat > "$stub/uname" <<'EOF'
#!/usr/bin/env sh
case "${1:-}" in
  -s) echo Linux ;;
  -m) echo x86_64 ;;
  *) echo Linux ;;
esac
EOF
cat > "$stub/gh" <<'EOF'
#!/usr/bin/env sh
exit 1
EOF
cat > "$stub/curl" <<'EOF'
#!/usr/bin/env sh
destination=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) destination="$2"; shift 2 ;;
    -H|-X) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
name="${url##*/}"
case "$url" in *"?"*) name="${name%%\?*}" ;; esac
printf '%s\n' "$name" >> "$CURL_LOG"
[ -f "$FIXTURE_DIR/$name" ] || exit 22
cp "$FIXTURE_DIR/$name" "$destination"
EOF
chmod +x "$stub/uname" "$stub/gh" "$stub/curl"

run_install() {
  case_name="$1"
  expected_part="$2"
  case_dir="$fixture/$case_name"
  mkdir -p "$case_dir/home" "$case_dir/files"
  if [ "$expected_part" = "1" ]; then
    cp "$bundle" "$case_dir/files/$asset"
    size="$(wc -c < "$bundle" | tr -d ' ')"
    half="$((size / 2))"
    head -c "$half" "$bundle" > "$case_dir/files/$asset.part000"
    tail -c "+$((half + 1))" "$bundle" > "$case_dir/files/$asset.part001"
    part0_sum="$(sha256sum "$case_dir/files/$asset.part000" | awk '{print $1}')"
    part1_sum="$(sha256sum "$case_dir/files/$asset.part001" | awk '{print $1}')"
    printf '%s  %s\n%s  %s\n%s  %s\n' "$bundle_sum" "$asset" "$part0_sum" "$asset.part000" "$part1_sum" "$asset.part001" > "$case_dir/files/checksums.txt"
  else
    cp "$bundle" "$case_dir/files/$asset"
    printf '%s  %s\n' "$bundle_sum" "$asset" > "$case_dir/files/checksums.txt"
  fi
  : > "$case_dir/curl.log"
  PATH="$stub:$PATH" \
    FIXTURE_DIR="$case_dir/files" \
    CURL_LOG="$case_dir/curl.log" \
    HOME="$case_dir/home" \
    BUILDWORLD_INSTALL_DIR="$case_dir/install" \
    BUILDWORLD_BIN_DIR="$case_dir/bin" \
    BUILDWORLD_NO_AUTOSTART=1 \
    BUILDWORLD_GITHUB_MIRROR="https://mirror.test" \
    sh "$script" 1.17.16 > "$case_dir/install.log" 2>&1 || {
      cat "$case_dir/install.log" >&2
      echo "install.sh failed for $case_name" >&2
      exit 1
    }
  [ -x "$case_dir/install/buildworld" ] || { echo "$case_name: CLI was not installed" >&2; exit 1; }
  if [ "$expected_part" = "1" ]; then
    grep -qx "$asset.part000" "$case_dir/curl.log" || { echo "$case_name: legacy part000 was not downloaded" >&2; exit 1; }
    grep -qx "$asset.part001" "$case_dir/curl.log" || { echo "$case_name: legacy part001 was not downloaded" >&2; exit 1; }
  else
    grep -qx "$asset" "$case_dir/curl.log" || { echo "$case_name: single archive was not downloaded" >&2; exit 1; }
    if grep -q '\.part' "$case_dir/curl.log"; then
      echo "$case_name: single-asset release downloaded multipart chunks" >&2
      exit 1
    fi
  fi
}

run_install single 0
run_install legacy-parts 1
echo "Single-asset release installer regressions passed (2 cases)."
