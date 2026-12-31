#!/bin/bash
set -e
#
# Syncs and patches the V8 checkout the build scripts work from.
#
# Usage: fetch.sh --platform <android|ios> [--v8-dir <path>]
#
# <path> is the directory that will *contain* the checkout; sources land in
# <path>/v8 and the .gclient file in <path>. Requires depot_tools on PATH.
#

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT_DIR/config.env"

PLATFORM=""
V8_PARENT="$ROOT_DIR/.v8"
NO_HISTORY=""

usage() {
    cat <<EOF
Usage: $(basename "$0") --platform <android|ios> [--v8-dir <path>] [--no-history]

  --platform       Which DEPS set to sync and which patches to apply.
  --v8-dir <path>  Directory to hold the checkout (default: $V8_PARENT).
                   Sources land in <path>/v8.
  --no-history     Shallow-fetch every repo in the DEPS tree. Leaves a checkout
                   that later syncs to a different version may have to re-fetch,
                   so best suited to throwaway checkouts.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --platform)   PLATFORM="$2"; shift 2 ;;
        --platform=*) PLATFORM="${1#*=}"; shift ;;
        --v8-dir)     V8_PARENT="$2"; shift 2 ;;
        --v8-dir=*)   V8_PARENT="${1#*=}"; shift ;;
        --no-history) NO_HISTORY="--no-history"; shift ;;
        -h|--help)    usage; exit 0 ;;
        *)            echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

case "$PLATFORM" in
    android|ios) ;;
    *) echo "--platform must be android or ios" >&2; usage >&2; exit 1 ;;
esac

checkpoint() {
    echo ""
    echo "--------------------------------------------------------------------------------"
    echo "--- $(date +'%T') --- $1"
    echo "--------------------------------------------------------------------------------"
}

mkdir -p "$V8_PARENT"
cd "$V8_PARENT"

checkpoint "Fetching V8 $V8_VERSION for $PLATFORM"
gclient config --name v8 --unmanaged "https://chromium.googlesource.com/v8/v8.git"

# gclient config does not write a target_os, and the platform-specific DEPS
# (android_toolchain, the iOS SDK bits) are only pulled when it is present.
if ! grep -q "target_os" .gclient; then
    echo "target_os = ['$PLATFORM']" >> .gclient
elif ! grep -q "'$PLATFORM'" .gclient; then
    sed -i.bak "s/target_os = \[/target_os = ['$PLATFORM', /" .gclient && rm -f .gclient.bak
fi

checkpoint "Syncing"
# No --deps here on purpose. Restricting the DEPS OS list to the target platform
# also drops the *host* entries, and the linux sysroot hook is one of them --
# which then fails gn gen with "Missing sysroot
# (//build/linux/debian_bullseye_amd64-sysroot)" for the host toolchain that
# torque and mksnapshot are built with. target_os in .gclient already selects
# the target deps, and additionally keeping the host ones is what we want.
gclient sync --reset --with_branch_head $NO_HISTORY \
    --revision "$V8_VERSION" --delete_unversioned_trees

checkpoint "Patching"
# Restores WeakCallbackType::kFinalizer, removed upstream right after 10.3.22.
# Both runtimes' object managers depend on resurrecting finalizers.
git -C v8 apply "$ROOT_DIR/patches/v8_resurrecting_finalizers.patch"

# Makes the per-isolate JS dispatch table reservation an embedder parameter.
# iOS budgets virtual address space per process, and the 256MB default is
# reserved once per isolate.
git -C v8 apply "$ROOT_DIR/patches/v8_js_dispatch_table_reservation.patch"

# Own-property lookups through a kNonMasking named interceptor ended on a
# prototype that has a named interceptor of its own (crbug 585053531).
git -C v8 apply "$ROOT_DIR/patches/v8_nonmasking_own_lookup.patch"

# CreateDataProperty (class fields, v8::Object::CreateDataProperty) added the
# property behind a named interceptor's back, and the definer it did reach got
# the field's attributes inverted.
git -C v8 apply "$ROOT_DIR/patches/v8_create_data_property_interceptor.patch"
git -C v8 apply "$ROOT_DIR/patches/v8_interceptor_define_descriptor.patch"

# Store ICs finish overwriting an existing own data field after a masking
# named interceptor's setter declines, instead of redoing the store in the
# runtime. Behavior-preserving; --no-store-ic-declined-interceptor-fast-path
# turns it off.
git -C v8 apply "$ROOT_DIR/patches/v8_declined_interceptor_store_fast_path.patch"

# Lets the embedder accept identifier characters that V8 built without ICU
# rejects: everything above U+FFFF, and letters newer than its 2014 tables.
git -C v8 apply "$ROOT_DIR/patches/v8_identifier_code_point_callback.patch"

if [ "$PLATFORM" = "ios" ]; then
    # Mac Catalyst compiles as iOS but runs on macOS; this gives its JIT build
    # the macOS MAP_JIT + pthread_jit_write_protect_np handling.
    git -C v8 apply "$ROOT_DIR/patches/v8_catalyst_jit_write_protect.patch"
fi

if [ "$PLATFORM" = "android" ]; then
    # API 21 and a selectable android_ndk_root are needed on every host; the
    # host-assert change in the same patch is a no-op on Linux.
    git -C v8/build apply "$ROOT_DIR/patches/android_build.patch"
fi

checkpoint "Done"
