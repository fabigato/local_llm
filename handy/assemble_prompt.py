#!/usr/bin/env python3
"""Print the full cleanup prompt: cleanup-prompt.txt with the local rules in it.

cleanup-prompt.txt is committed and carries a bare `__LOCAL_RULES__` line.
cleanup-prompt.local.txt is git-ignored and holds the rules naming real people
and the speaker's own register -- this repo is public, so those stay off GitHub
while the prompt they belong to stays versioned.

The placeholder line is replaced by the local file's lines, or dropped when
there is no local file. Both install-prompt.sh and test-prompt.py go through
here, so what gets tested is what gets installed.
"""
import pathlib, sys

HERE = pathlib.Path(__file__).resolve().parent
PLACEHOLDER = "__LOCAL_RULES__"


def assemble(base=None, local=None):
    base = pathlib.Path(base or HERE / "cleanup-prompt.txt")
    local = pathlib.Path(local or HERE / "cleanup-prompt.local.txt")
    text = base.read_text()
    if PLACEHOLDER not in text:
        return text
    extra = local.read_text().strip("\n") if local.is_file() else None
    out = []
    for line in text.split("\n"):
        if line.strip() != PLACEHOLDER:
            out.append(line)
        elif extra:
            out.extend(extra.split("\n"))
    return "\n".join(out)


if __name__ == "__main__":
    sys.stdout.write(assemble())
