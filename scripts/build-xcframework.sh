#!/bin/bash
#
# Build WebDAV.xcframework (dynamic, SWXMLHash statically linked in) and emit a zip + sha256.
#
#   scripts/build-xcframework.sh [output-dir]
#
# Used by CI (on tag / manual dispatch) to attach the zip to a GitHub Release,
# and usable locally to verify the artifact.
#
# Design notes (each of these is a pitfall we hit):
#   1. SwiftPM library products are static by default; archive would produce .o files.
#      The product is switched to `type: .dynamic` in a temporary copy (never committed).
#   2. BUILD_LIBRARY_FOR_DISTRIBUTION=YES is required, otherwise no .swiftinterface is
#      emitted and the module cannot be imported by consumers.
#   3. SwiftPM places <Module>.swiftinterface under BuildProductsPath (sibling of the
#      framework), not inside it; it must be copied into Modules/<Module>.swiftmodule/.
#   4. Only the public interface is shipped: .private.swiftinterface pulls in transitive
#      imports that consumers do not have.
#   5. The public interface carries an `import SWXMLHash` injected by SwiftPM; consumers
#      do not depend on SWXMLHash, so that line is stripped (XMLIndexer is not exposed).
#   6. ARCHS must be passed as a single argument ("arm64 x86_64"), otherwise it is
#      word-split and xcodebuild fails with "Unknown build action".
#   7. Normalize mtimes and use `zip -X` so repeated packaging is stable.
#   8. Every slice is typechecked (`swiftc -typecheck`) before publishing: a broken
#      interface must fail here, not in a consumer's build.
#   9. Requires Swift 6.4+ (Xcode 27.x). Swift 6.2 emits `WebDAV.AccountPath`, which is
#      ambiguous because `WebDAV` is both the module name and a class name.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/artifacts}"
WORK="$OUT/.work"
MODULE="WebDAV"
IOS_DEPLOYMENT_TARGET="${IOS_DEPLOYMENT_TARGET:-17.0}"
MACOS_DEPLOYMENT_TARGET="${MACOS_DEPLOYMENT_TARGET:-14.0}"

log() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }

command -v xcodebuild >/dev/null || fail "xcodebuild not found"

rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"

# Copy the sources into the work directory and patch the manifest on the copy
# (the repository itself is left untouched).
SRC="$WORK/src"
mkdir -p "$SRC"
rsync -a --exclude '.git' --exclude 'artifacts' "$ROOT/" "$SRC/"

log "switch the $MODULE library product to dynamic (copy only)"
python3 - "$SRC" "$MODULE" <<'PY'
import glob, re, sys
src_dir, module = sys.argv[1], sys.argv[2]
changed = 0
for path in glob.glob(f"{src_dir}/Package*.swift"):
    src = open(path).read()
    if "type: .dynamic" in src:
        changed += 1
        continue
    pattern = re.compile(r'(\.library\(\s*\n(\s*)name:\s*"%s",\s*\n)' % re.escape(module))
    new, n = pattern.subn(lambda m: m.group(1) + m.group(2) + "type: .dynamic,\n", src, count=1)
    if n:
        open(path, "w").write(new)
        changed += 1
if changed == 0:
    sys.exit("could not rewrite product to dynamic: " + module)
PY

# assemble_framework <archive> <derived-data> <dest framework>
assemble_framework() {
  local archive="$1" dd="$2" dest="$3"
  local built
  built="$(find "$archive/Products" -maxdepth 4 -name "$MODULE.framework" -type d | head -1)"
  [ -n "$built" ] || fail "framework not found in $archive"
  rm -rf "$dest"; mkdir -p "$(dirname "$dest")"
  cp -R "$built" "$dest"

  local interface_dir
  interface_dir="$(find "$dd" -maxdepth 8 -path "*BuildProductsPath*" -name "$MODULE.swiftmodule" -type d | head -1)"
  [ -n "$interface_dir" ] || fail "swiftmodule not found in $dd"

  local modules="$dest/Modules/$MODULE.swiftmodule"
  mkdir -p "$modules"
  # Ship the public interface only: .private.swiftinterface leaks transitive imports
  find "$interface_dir" -maxdepth 1 -name "*.swiftinterface" \
    ! -name "*.package.swiftinterface" ! -name "*.private.swiftinterface" \
    -exec cp {} "$modules"/ \;
  ls "$modules"/*.swiftinterface >/dev/null 2>&1 || fail "no swiftinterface copied"

  # Strip `import SWXMLHash` from the public interface: consumers do not depend on it,
  # otherwise interface parsing fails with "Unable to resolve module dependency".
  sed -i '' '/^import SWXMLHash$/d' "$modules"/*.swiftinterface
  if grep -q '^import SWXMLHash$' "$modules"/*.swiftinterface; then
    fail "import SWXMLHash still present in $modules"
  fi

  # SWXMLHash is statically linked into the framework, so it is not part of the
  # client's dependency graph, yet SwiftPM unconditionally writes an
  # `import SWXMLHash` line into the interface, which makes clients fail with
  # "unable to resolve module dependency". No SWXMLHash type appears in the
  # public API (XMLIndexer only shows up in internal initialisers), so the
  # line is simply removed.
  find "$modules" -name "*.swiftinterface" -exec sed -i '' '/^import SWXMLHash$/d' {} +
  if grep -q 'SWXMLHash' "$modules"/*.swiftinterface; then
    fail "swiftinterface still references SWXMLHash: $modules"
  fi

  local dsym
  dsym="$(find "$archive/dSYMs" -maxdepth 1 -name "$MODULE.framework.dSYM" | head -1)"
  if [ -n "$dsym" ]; then
    mkdir -p "$(dirname "$dest")/dSYMs"
    cp -R "$dsym" "$(dirname "$dest")/dSYMs/"
  fi
}

mkdir -p "$WORK/build"
ARGS=()
for platform in ios iossim macos; do
  case "$platform" in
    ios)      destination="generic/platform=iOS";         extra=(ARCHS=arm64 IPHONEOS_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET") ;;
    iossim)   destination="generic/platform=iOS Simulator"; extra=("ARCHS=arm64 x86_64" IPHONEOS_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET") ;;
    macos)    destination="generic/platform=macOS";       extra=("ARCHS=arm64 x86_64" MACOSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET") ;;
  esac
  archive="$WORK/build/$platform.xcarchive"
  dd="$WORK/build/dd-$platform"
  fw="$WORK/build/$platform/$MODULE.framework"
  log "archive $platform"
  if ! ( cd "$SRC" && xcodebuild archive \
      -scheme "$MODULE" -destination "$destination" -configuration Release \
      -archivePath "$archive" -derivedDataPath "$dd" \
      SKIP_INSTALL=NO BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
      "${extra[@]}" > "$WORK/build/$platform.log" 2>&1 ); then
    tail -40 "$WORK/build/$platform.log"; fail "archive failed: $platform"
  fi
  grep -q 'ARCHIVE SUCCEEDED' "$WORK/build/$platform.log" || { tail -40 "$WORK/build/$platform.log"; fail "archive not succeeded: $platform"; }
  assemble_framework "$archive" "$dd" "$fw"
  ARGS+=( -framework "$fw" )
  [ -d "$WORK/build/$platform/dSYMs/$MODULE.framework.dSYM" ] && ARGS+=( -debug-symbols "$WORK/build/$platform/dSYMs/$MODULE.framework.dSYM" )
done

log "create-xcframework"
XCF="$WORK/out/$MODULE.xcframework"
mkdir -p "$(dirname "$XCF")"; rm -rf "$XCF"
xcodebuild -create-xcframework "${ARGS[@]}" -output "$XCF" >/dev/null

# Self check: three slices, each with a binary and a swiftinterface, and each
# binary must be a dynamic library.
slices=0
for slice in "$XCF"/*/; do
  case "$slice" in *dSYMs*) continue ;; esac
  slices=$((slices + 1))
  [ -f "$slice/$MODULE.framework/$MODULE" ] || fail "$slice missing binary"
  compgen -G "$slice/$MODULE.framework/Modules/$MODULE.swiftmodule/*.swiftinterface" >/dev/null || fail "$slice missing swiftinterface"
  otool -hv "$slice/$MODULE.framework/$MODULE" | grep -q DYLIB || fail "$slice is not dynamic"
done
[ "$slices" -eq 3 ] || fail "expected 3 slices, got $slices"

# Type-check every shipped .swiftinterface on its own. This catches interfaces
# that were emitted but cannot be imported by a client, which the archive step
# itself does not notice.
log "verify swiftinterface"
verify_interface() {
  local file="$1" target="$2" sdk="$3"
  local log_file="$WORK/build/interface-check.log"
  xcrun swift-frontend -typecheck-module-from-interface "$file" \
    -module-name "$MODULE" -target "$target" -sdk "$(xcrun --show-sdk-path --sdk "$sdk")" \
    > "$log_file" 2>&1 || { tail -20 "$log_file"; fail "swiftinterface does not typecheck: $file"; }
}

for slice in "$XCF"/*/; do
  case "$slice" in *dSYMs*) continue ;; esac
  for file in "$slice/$MODULE.framework/Modules/$MODULE.swiftmodule"/*.swiftinterface; do
    base="$(basename "$file")"
    arch="${base%%-*}"
    case "$base" in
      *-apple-ios-simulator.*) verify_interface "$file" "$arch-apple-ios$IOS_DEPLOYMENT_TARGET-simulator" iphonesimulator ;;
      *-apple-ios.*)           verify_interface "$file" "$arch-apple-ios$IOS_DEPLOYMENT_TARGET" iphoneos ;;
      *-apple-macos.*)         verify_interface "$file" "$arch-apple-macos$MACOS_DEPLOYMENT_TARGET" macosx ;;
      *) fail "unexpected swiftinterface name: $base" ;;
    esac
  done
done

log "smoke test (typecheck each slice)"
SMOKE_SRC="$WORK/smoke/main.swift"
mkdir -p "$(dirname "$SMOKE_SRC")"
echo 'import WebDAV' > "$SMOKE_SRC"
for slice in "$XCF"/*/; do
  case "$slice" in *dSYMs*) continue ;; esac
  slice_name="$(basename "$slice")"
  case "$slice_name" in
    ios-arm64)
      sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
      triple="arm64-apple-ios${IOS_DEPLOYMENT_TARGET}" ;;
    *simulator*)
      sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
      triple="arm64-apple-ios${IOS_DEPLOYMENT_TARGET}-simulator" ;;
    macos*)
      sdk="$(xcrun --sdk macosx --show-sdk-path)"
      triple="arm64-apple-macos${MACOS_DEPLOYMENT_TARGET}" ;;
    *) fail "unknown slice: $slice_name" ;;
  esac
  log_file="$WORK/smoke/$slice_name.log"
  if ! xcrun swiftc -typecheck -F "$slice" -sdk "$sdk" -target "$triple" "$SMOKE_SRC" > "$log_file" 2>&1; then
    tail -20 "$log_file"
    fail "slice $slice_name interface is not importable"
  fi
done

log "zip"
VERSION="$(git -C "$ROOT" describe --tags --always 2>/dev/null || echo dev)"
ZIP="$OUT/$MODULE.xcframework.zip"
rm -f "$ZIP"
find "$XCF" -exec touch -h -t 202001010000 {} +
( cd "$(dirname "$XCF")" && zip -qrX -y "$ZIP" "$MODULE.xcframework" -x '*.DS_Store' )
CHECKSUM="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
printf '%s  %s\n' "$CHECKSUM" "$(basename "$ZIP")" > "$OUT/checksums.txt"

log "done"
echo "version:  $VERSION"
echo "zip:      $ZIP"
echo "checksum: $CHECKSUM"
echo
echo "Use these two values for binaryTarget(url:checksum:):"
echo "  url:      <release asset url>"
echo "  checksum: $CHECKSUM"
