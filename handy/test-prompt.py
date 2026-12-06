#!/usr/bin/env python3
"""Run the assembled cleanup prompt against the local `cleanup` model.

    ./test-prompt.py                     # all cases, 1 run each
    ./test-prompt.py --reps 3            # 3 runs each, to catch flaky rules
    ./test-prompt.py --temperature 0     # reproducible, but NOT how Handy calls it
    ./test-prompt.py --show              # print every output, not just failures

By default no `temperature` is sent, because Handy doesn't send one either --
its chat-completion request carries only model, stream, max_tokens and
response_format, so the model's own default sampling applies. A prompt tuned at
temperature 0 can look perfect here and still misfire in the app, so test the
way Handy actually calls it.

Each case in test-cases.json is {"in": <raw transcript>, "want": <substring the
cleaned text must contain>}. Substrings, not exact matches: the model is free to
punctuate as it likes, we only pin the behaviour under test.
"""
import argparse, json, pathlib, sys, time, urllib.error, urllib.request

from assemble_prompt import assemble

HERE = pathlib.Path(__file__).resolve().parent
URL = "http://127.0.0.1:1234/v1/chat/completions"
MODEL = "cleanup"


def clean(prompt_tpl, transcript, temperature=None):
    body = {
        "model": MODEL,
        "messages": [{"role": "user", "content": prompt_tpl.replace("${output}", transcript)}],
        "max_tokens": 400,
    }
    if temperature is not None:
        body["temperature"] = temperature
    req = urllib.request.Request(
        URL, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"}
    )
    t = time.time()
    with urllib.request.urlopen(req, timeout=120) as r:
        d = json.load(r)
    served = d.get("model", "?")
    if served != MODEL:
        # A missing identifier does not 404: LM Studio answers from whatever
        # else is loaded, which is how every dictation once went to the 27B.
        sys.exit(f"ERROR: asked for {MODEL!r}, served by {served!r} -- run `lms ps`")
    return d["choices"][0]["message"]["content"].strip(), (time.time() - t) * 1000


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--prompt", type=pathlib.Path,
                    help="a prompt file to test instead of the assembled one")
    ap.add_argument("--cases", default=HERE / "test-cases.json", type=pathlib.Path)
    ap.add_argument("--reps", type=int, default=1)
    ap.add_argument("--temperature", type=float, default=None)
    ap.add_argument("--show", action="store_true", help="print passing outputs too")
    a = ap.parse_args()

    tpl = a.prompt.read_text() if a.prompt else assemble()
    cases = json.loads(a.cases.read_text())
    # The cases that exercise the git-ignored local rules live beside them.
    local_cases = a.cases.with_name(a.cases.stem + ".local" + a.cases.suffix)
    if local_cases.is_file():
        cases += json.loads(local_cases.read_text())
    runs = fails = known = 0
    slowest = 0.0

    for c in cases:
        for i in range(a.reps):
            try:
                out, ms = clean(tpl, c["in"], a.temperature)
            except urllib.error.URLError as e:
                sys.exit(f"ERROR: {URL} unreachable ({e}) -- is llmster up?")
            runs += 1
            slowest = max(slowest, ms)
            ok = c["want"].lower() in out.lower()
            # xfail: a rule known to misfire. Reported, but it doesn't fail the
            # run -- so a red suite always means something new broke.
            xfail = c.get("xfail")
            if not ok:
                known += 1 if xfail else 0
                fails += 0 if xfail else 1
            if not ok or a.show:
                label = "PASS" if ok else ("KNOWN" if xfail else "FAIL")
                print(f"{label} rep{i + 1} [{ms:.0f} ms]")
                print(f"  in  : {c['in']}")
                print(f"  out : {out}")
                if not ok:
                    print(f"  want: ...{c['want']}...")
                    if xfail:
                        print(f"  known: {xfail}")
                print()

    temp = "model default" if a.temperature is None else a.temperature
    extra = f", {known} known misfire(s)" if known else ""
    print(f"{runs - fails - known}/{runs} passed (temperature: {temp}){extra}, "
          f"slowest {slowest:.0f} ms")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
