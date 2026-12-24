"""Local LFM3-VL Metal benchmark. Requires the separate upstream tokenizer and converted weights."""
import argparse
import io
import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import time

from PIL import Image
import lfm
import images


def selections(path, infer, limit):
    cases = json.loads(path.read_text())
    results = []
    for case in cases:
        labels = case["elements"]
        if not 0 < len(labels) <= 26:
            raise ValueError("Expected 1–26 candidates")
        choices = {chr(65 + i): i for i in range(len(labels))}
        lines = "\n".join(f"{key}: {labels[i]['label']} [{labels[i]['role']}]" for key, i in choices.items())
        system = (f"Identify which control in {case['app']} best matches the user's intended target. "
                  "Match the meaning even if the wording is different. A different item, location, setting "
                  "or operation is not a match. Reply with only the letter, or none if the target is missing.\n" + lines)
        if not results:
            infer(case["task"], system=system, limit=limit)
        start = time.perf_counter()
        answer = infer(case["task"], system=system, limit=limit)
        ms = (time.perf_counter() - start) * 1000
        got = None if answer.casefold() == "none" else choices.get(answer, "INVALID")
        correct = got == case["expected"]
        results.append((correct, case["expected"] is None, ms))
        print(json.dumps(dict(id=case["id"], answer=answer, got=got, correct=correct, ms=ms)), flush=True)
    samples = sorted(ms for _, _, ms in results)
    missing = [ok for ok, absent, _ in results if absent]
    n = len(samples)
    print(f"METAL correct={sum(ok for ok, _, _ in results)}/{n} absent={sum(missing)}/{len(missing)} "
          f"p50={samples[n//2]:.1f} p95={samples[math.ceil(n*.95)-1]:.1f} ms", file=sys.stderr)


def run(args, child):
    tokenizer = lfm.tokenizer(args.config)
    template = lfm.vl_template(args.config)
    eos = tokenizer.token_to_id("<|im_end|>")

    def infer(prompt, *, limit, system=None, png=None):
        contents = [{"type": "text", "text": prompt}]
        messages = [{"role": "system", "content": system}] if system else []
        specs = []
        w = h = rows = cols = 0
        if png:
            image = Image.open(io.BytesIO(png)).convert("RGB")
            w, h = image.size
            rows, cols = lfm.picture_grid(w, h, args.config)
            if args.max_edge and max(rows, cols) > args.max_edge:
                scale = args.max_edge / max(rows, cols)
                rows, cols = (max(32, round(d * scale / 32) * 32) for d in (rows, cols))
            contents.append({"type": "image"})
            specs.append(f"image {w} {h} {rows} {cols}")
        messages.append({"role": "user", "content": contents})
        ids = lfm.vl_ids(tokenizer, template, messages, specs, False)
        if len(ids) > 3840:
            raise ValueError("Prompt exceeds the configured context")
        child.stdin.write(struct.pack("<7i", w, h, rows, cols, len(ids), limit, eos))
        child.stdin.write(struct.pack(f"<{len(ids)}i", *ids))
        if png:
            child.stdin.write(image.tobytes())
        child.stdin.flush()
        length, = struct.unpack("<i", child.stdout.read(4))
        if not 0 <= length <= limit:
            raise ValueError("Bad reply length")
        tokens = struct.unpack(f"<{length}i", child.stdout.read(4 * length))
        return tokenizer.decode(list(tokens)).strip()

    if args.fixture:
        selections(args.fixture, infer, args.tokens)
    else:
        images.run(lambda png, task, point: infer(images.liquid_prompt(task, point), png=png, limit=32 if point else 160))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("driver", "model", "config"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--draft", type=Path)
    parser.add_argument("--max-edge", type=int)
    parser.add_argument("--tokens", type=int, choices=[1, 8], default=8,
                        help="Selection only: one ID token or a complete short answer")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--projector", type=Path)
    mode.add_argument("--fixture", type=Path)
    args = parser.parse_args()
    cmd = [str(p.resolve(strict=True)) if p else "-" for p in (args.driver, args.model, args.draft, args.projector)]
    cmd.append(str(Path(lfm.__file__).resolve().parent))
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
        try:
            run(args, process)
        finally:
            process.stdin.close()
        if process.wait():
            raise RuntimeError("Metal child failed")
