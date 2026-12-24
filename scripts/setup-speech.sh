#!/bin/bash
# Reuse the on-disk Cohere export without touching it. Only a missing
# bundle needs Python dependencies and the pinned upstream checkpoint.
set -euo pipefail
cd "$(dirname "$0")/.."
dest="$HOME/.cache/cohere-metal/nano-q8q4"
verify() {
    (cd "$1" && shasum -a 256 -c --status <<'SUMS'
8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3  alignment.json
af3daac0b9a218d74a8322bbe0f0896d6de3fcbc5a801ad195973d39fe0bb9e0  index.json
71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e  vocab.json
611d35c61de34ddea2b4671a5b60ee4dd01d93dd563df1a953e6f509bd55629e  weights.bin
SUMS
    )
}
if [[ -e "$dest" || -L "$dest" ]]; then
    verify "$dest" || { echo "Different or incomplete speech bundle at $dest. Existing files left untouched." >&2; exit 1; }
    echo "Cohere Nano q8/q4 verified. No install needed."
    exit 0
fi
command -v uv >/dev/null || { echo 'Install uv to export Cohere Nano once.' >&2; exit 1; }
pin=7106cb6117c6bc922780ef7d456ee28f545f141a
src=.build/checkouts/cohere-metal
if ! git -C "$src" cat-file -e "$pin^{commit}" 2>/dev/null; then swift package resolve; fi
mkdir -p "$(dirname "$dest")"
work=$(mktemp -d "$(dirname "$dest")/.skydive-export.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# Never execute a modified file from the shared SwiftPM working tree.
git -C "$src" archive "$pin" tools | tar -x -C "$work"
# Same pinned source archive, without cloning the history of transformers.
sed -e 's|git+https://github.com/huggingface/transformers@|https://github.com/huggingface/transformers/archive/|' \
    -e '/^transformers.*archive/s/$/.tar.gz/' "$work/tools/requirements.txt" > "$work/requirements.txt"
export HF_HUB_DISABLE_TELEMETRY=1 HF_HUB_DISABLE_IMPLICIT_TOKEN=1 OMP_NUM_THREADS=2
uv run --no-project --python 3.12 --with-requirements "$work/requirements.txt" python - "$work" "$work/model" <<'PY'
import os, subprocess, sys
from huggingface_hub import snapshot_download
snapshot = snapshot_download("CohereLabs/cohere-transcribe-2.0-nano",
    revision="bb5db01cc62986c11ea68c7e141ca95a262cc35b", ignore_patterns=["tests/*"])
os.environ["HF_HUB_OFFLINE"] = "1"
subprocess.run([sys.executable, sys.argv[1] + "/tools/export.py", "--model-dir", snapshot,
                "--encoder-quant", "q8", "--decoder-quant", "q4", "--out", sys.argv[2]], check=True)
PY
verify "$work/model" || { echo "Unexpected export. Nothing installed." >&2; exit 1; }
xcrun swift scripts/promote.swift new "$work/model" "$dest"
echo "Cohere Nano q8/q4 exported and verified."
