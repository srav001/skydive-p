#!/bin/bash
# Fetch only the pinned Gemma model and two arm64 native runtime libraries.
# Pins from Skyfall MIT commit 660335cb9220cb9ad1d5fc0aaf26fb249a54098d.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
runtime="$root/.build/gemma/runtime"
models="$HOME/.cache/skydive/models"
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo "Gemma requires Apple silicon macOS." >&2; exit 1; }
lm_hash=2cf700abd2b3ccce104a8728689c2e2e9ca2bdcbc530707f3ae6f132ad56c5a8
dispatch_hash=cbc11f6b32e828cf7664760e52b01db5e51fd0e012e2a0dfea034b26bb388f91
model=gemma-4-E2B-skyfall_coreai_4k.litertlm
model_hash=205e18aeb786ebbc435af080a42545948f90e974969baae90482993c3fc57278

verify() {
    [[ -f "$1" && ! -L "$1" ]] && [[ "$(shasum -a 256 "$1" | awk '{print $1}')" == "$2" ]]
}
require_hash() {
    verify "$1" "$2" || { echo "SHA-256 mismatch: $(basename "$1")" >&2; exit 1; }
}
fetch() {
    curl --fail --location --retry 3 --proto '=https' --proto-redir '=https' "$@"
}

if [[ $# == 2 && "$1" == --check-libraries ]]; then
    require_hash "$2/liblitert-lm.dylib" "$lm_hash"
    require_hash "$2/libLiteRtDispatch_AppleCoreAI.dylib" "$dispatch_hash"
    exit 0
fi
[[ $# == 0 ]] || { echo "Usage: $0 [--check-libraries directory]" >&2; exit 2; }
for path in "$runtime/liblitert-lm.dylib" "$runtime/libLiteRtDispatch_AppleCoreAI.dylib" "$models/$model"; do
    if [[ -L "$path" || -e "$path" && ! -f "$path" ]]; then
        echo "Existing non-regular item left untouched at $path." >&2
        exit 1
    fi
done
mkdir -p "$runtime" "$models"
work="$(mktemp -d "$root/.build/gemma/setup.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
model_work="$(mktemp -d "$models/.setup.XXXXXXXX")"
trap 'rm -rf "$work" "$model_work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 0.21.0.dev20261217, direct pinned macOS arm64 PyPI wheel.
if ! verify "$runtime/liblitert-lm.dylib" "$lm_hash"; then
    fetch 'https://files.pythonhosted.org/packages/52/6d/2341e0fb16e79f9e7cd694ed283cd36585b295746e27b3a6275e50ee41cd/litert_lm_api_nightly-0.21.0.dev20261217-py3-none-macosx_12_0_arm64.whl' -o "$work/api.whl"
    require_hash "$work/api.whl" 7f857609007c86bdaa64dbf00c51f046297a26746ef905ed0e8e3cde076ac575
    unzip -p "$work/api.whl" litert_lm/liblitert-lm.dylib > "$work/liblitert-lm.dylib"
    require_hash "$work/liblitert-lm.dylib" "$lm_hash"
    chmod 755 "$work/liblitert-lm.dylib"
fi

# 2.6.0.dev20261218. Download just the compressed bytes of
# macos_arm64/libLiteRtDispatch_AppleCoreAI.dylib from the pinned ZIP:
# [317728810,318080258], verified against both the compressed entry and
# the final dylib. No remote scripts or installer code are executed.
if ! verify "$runtime/libLiteRtDispatch_AppleCoreAI.dylib" "$dispatch_hash"; then
    fetch --range 317728810-318080258 --max-filesize 351449 'https://storage.googleapis.com/litert/binaries/nightly/archive/litert_prebuilts_20261218.zip' -o "$work/dispatch.deflate"
    require_hash "$work/dispatch.deflate" 742ba5904ef182db03140b5c4d988d59a28be9f568b890a1b5770801c1f760a2
    python3 - "$work" <<'PY'
import pathlib
import sys
import zlib
work = pathlib.Path(sys.argv[1])
(work / 'libLiteRtDispatch_AppleCoreAI.dylib').write_bytes(zlib.decompress((work / 'dispatch.deflate').read_bytes(), -15))
PY
    require_hash "$work/libLiteRtDispatch_AppleCoreAI.dylib" "$dispatch_hash"
    chmod 755 "$work/libLiteRtDispatch_AppleCoreAI.dylib"
fi

if ! verify "$models/$model" "$model_hash"; then
    fetch "https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai/resolve/3b011f7cc4efee7ea2b7d17cc629ec04f8060104/$model" -o "$model_work/$model"
    require_hash "$model_work/$model" "$model_hash"
fi
# Promote only after all required artifacts have been verified. Each rename
# replaces the whole file on its own filesystem, never an in-progress download.
for dylib in liblitert-lm.dylib libLiteRtDispatch_AppleCoreAI.dylib; do
    if [[ -f "$work/$dylib" ]]; then
        xcrun swift "$root/scripts/promote.swift" file "$work/$dylib" "$runtime/$dylib"
    fi
done
if [[ -f "$model_work/$model" ]]; then
    xcrun swift "$root/scripts/promote.swift" file "$model_work/$model" "$models/$model"
fi
echo "Gemma model and native runtime verified. First load compiles for this Mac."
