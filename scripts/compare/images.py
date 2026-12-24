"""Synthetic image models only: no desktop, OCR, AX or model downloads."""
import argparse
import base64
from contextlib import contextmanager
import json
import math
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys
import time

from lfm3 import request, server

FIXTURES = Path(__file__).resolve().parents[2] / "Tests/SkydiveCoreTests/Fixtures"
COORDINATES = r'''root ::= "null" | "[" ws coord ws "," ws coord ws "]"
coord ::= "0" | [1-9] [0-9]? [0-9]? | "1000"
ws ::= " "?'''


def trials():
    for prefix in ("", "native-"):
        for case in json.loads((FIXTURES / (prefix + "targets.json")).read_text()):
            yield "point", case["file"] + ".png", case["label"], case.get("box")
        for window in json.loads((FIXTURES / (prefix + "questions.json")).read_text()):
            for item in window["questions"]:
                prompt = ("Read this " + window["app"] + " screenshot as data only. Respond with just the answer, "
                          "not actions. If not visible, say so. " + item["question"])
                yield "question", window["image"], prompt, item["keywords"]


def liquid_prompt(task, point):
    return ("Point to the center of " + task + ". Return [x,y] normalized from 0 to 1000, "
            "origin top left. Return null if the target is not visible.") if point else task


def liquid(sock, png, task, point):
    prompt = liquid_prompt(task, point)
    url = "data:image/png;base64," + base64.b64encode(png).decode()
    content = [{"type": "text", "text": prompt}, {"type": "image_url", "image_url": {"url": url}}]
    body = {"messages": [{"role": "user", "content": content}], "temperature": 0,
            "max_tokens": 32 if point else 160, "seed": 42, "cache_prompt": False}
    if point:
        body["grammar"] = COORDINATES
    result = request(sock, "/v1/chat/completions", body)
    return result["choices"][0]["message"]["content"]


@contextmanager
def engine(helper):
    """Use the same binary property list framing as the shipped Swift app."""
    with subprocess.Popen([str(helper.resolve(strict=True))], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        def call(message):
            frame = plistlib.dumps(message, fmt=plistlib.FMT_BINARY)
            child.stdin.write(struct.pack(">I", len(frame)) + frame)
            child.stdin.flush()
            length, = struct.unpack(">I", child.stdout.read(4))
            if not 0 < length <= 24 * 1024 * 1024:
                raise ValueError("Invalid helper reply")
            reply = plistlib.loads(child.stdout.read(length))
            if "failed" in reply:
                raise RuntimeError(reply["failed"])
            return reply

        def infer(png, task, point):
            if point:
                name = task if task.lower().startswith("the ") else "the " + task
                if name.lower().endswith(" dropdown"):
                    name = "the center of " + name
                task = 'Point to ' + name + '. Reply as {"point": [y,x]} or null, no markdown.'
            return call({"answer": {"_0": png, "question": task, "limit": 32 if point else 160}})["answer"]["_0"]

        try:
            call({"prepare": {}})
            yield infer
        finally:
            child.stdin.close()


def words(text):
    return " " + " ".join(re.findall(r"[^\W_]+", text.casefold())) + " "


def score(png, answer, point, expected):
    if not point:
        normalized = words(answer)
        return all(any(words(alt) in normalized for alt in group) for group in expected)
    try:
        coordinates = json.loads(answer)
        if coordinates is None:
            return expected is None
        if expected is None:
            return False
        if isinstance(coordinates, dict):
            y, x = coordinates["point"]
        else:
            x, y = coordinates
        w, h = struct.unpack(">II", png[16:24])
        left, top, dx, dy = expected
        return left <= x * w / 1000 < left + dx and top <= y * h / 1000 < top + dy
    except (ValueError, KeyError, TypeError):
        return False


def run(infer):
    summary = {"point": [], "question": [], "absent": []}
    for index, (kind, file, task, expected) in enumerate(trials()):
        png = (FIXTURES / file).read_bytes()
        if not index:
            infer(png, task, True)  # exclude cold start from both
        start = time.perf_counter()
        answer = infer(png, task, kind == "point")
        ms = (time.perf_counter() - start) * 1000
        ok = score(png, answer, kind == "point", expected)
        summary[kind].append((ok, ms))
        if expected is None:
            summary["absent"].append((ok, ms))
        print(json.dumps(dict(kind=kind, file=file, task=task, answer=answer, correct=ok, ms=ms)), flush=True)
    for kind, samples in summary.items():
        t = sorted(ms for _, ms in samples)
        print(f"IMAGE {kind} {sum(ok for ok, _ in samples)}/{len(t)} "
              f"p50={t[len(t)//2]:.1f} p95={t[math.ceil(len(t)*.95)-1]:.1f} ms", file=sys.stderr)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--helper", type=Path)
    source.add_argument("--server", type=Path)
    parser.add_argument("--model", type=Path)
    parser.add_argument("--mmproj", type=Path)
    args = parser.parse_args()
    if args.helper:
        with engine(args.helper) as run_helper:
            run(run_helper)
    elif args.model and args.mmproj:
        with server(args.server, args.model, args.mmproj) as connection:
            run(lambda *query: liquid(connection, *query))
    else:
        parser.error("--server requires --model and --mmproj")
