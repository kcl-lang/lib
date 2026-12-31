#!/usr/bin/env bash
#
# Fetch a prebuilt Swift static library from the kcl-lang/lib GitHub Release
# into swift/Sources/CKclLib/lib/libkcl_lib_c.a.
#
# The archive is ~80 MB per architecture (~167 MB universal). GitHub rejects
# git blobs over 100 MB, so release tags do not carry the .a. The
# swift-release workflow publishes the files as GitHub Release assets
# instead. Local development can still build from source with `make cargo`.
#
# Usage:
#   hack/download-swift-lib.sh                     # host arch, exact git tag
#   hack/download-swift-lib.sh --version v0.13.5   # pin a release
#   hack/download-swift-lib.sh --universal         # fat x86_64+arm64 archive
#
# v0.13.4 and earlier never published these assets: those tags' swift-release
# runs failed while trying to commit the universal archive into git.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELEASE_REPO="kcl-lang/lib"
DEST_DIR="${REPO_ROOT}/swift/Sources/CKclLib/lib"
DEST_FILE="${DEST_DIR}/libkcl_lib_c.a"

VERSION=""
UNIVERSAL=0

usage() {
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            VERSION="${2:-}"
            if [[ -z "$VERSION" ]]; then
                echo "error: --version requires a tag, e.g. v0.13.5" >&2
                exit 1
            fi
            shift 2
            ;;
        --universal)
            UNIVERSAL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: prebuilt Swift archives are published for macOS only" >&2
    echo "build from source with: (cd swift && make cargo)" >&2
    exit 1
fi

if [[ -z "$VERSION" ]]; then
    if VERSION="$(git -C "$REPO_ROOT" describe --tags --exact-match 2>/dev/null)"; then
        :
    else
        echo "error: not on a release tag; pass --version vX.Y.Z or build with make cargo" >&2
        exit 1
    fi
fi

if [[ "$UNIVERSAL" -eq 1 ]]; then
    ASSET="libkcl_lib_c-darwin-universal.a"
else
    case "$(uname -m)" in
        arm64|aarch64) ASSET="libkcl_lib_c-darwin-arm64.a" ;;
        x86_64)        ASSET="libkcl_lib_c-darwin-x86_64.a" ;;
        *)
            echo "error: unsupported macOS architecture: $(uname -m)" >&2
            exit 1
            ;;
    esac
fi

URL="https://github.com/${RELEASE_REPO}/releases/download/${VERSION}/${ASSET}"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

echo "Downloading ${URL}"
if ! curl -fL --retry 3 --retry-delay 2 -o "$TMP" "$URL"; then
    echo "error: failed to download ${ASSET} from ${VERSION}" >&2
    echo "that release may predate GitHub Release publishing of the Swift archive" >&2
    exit 1
fi

mkdir -p "$DEST_DIR"
mv "$TMP" "$DEST_FILE"
trap - EXIT
echo "Installed ${DEST_FILE}"
ls -la "$DEST_FILE"
