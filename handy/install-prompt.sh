#!/bin/zsh
#
# install-prompt.sh — put cleanup-prompt.txt into Handy's settings, or check
# whether what's installed still matches it.
#
#   ./install-prompt.sh            install (quits and relaunches Handy)
#   ./install-prompt.sh --check    diff the repo prompt against the installed one
#
# ---------------------------------------------------------------------------
# Why this script exists at all.
#
# Handy has no file to point at for a custom post-process prompt: the text is a
# string inside its Tauri settings store, which is also the only copy there is.
# Editing it means editing JSON, and two things make that worse than it sounds:
#
#  1. Handy rewrites settings_store.json when it exits. Edit the file with the
#     app running and your change is gone the next time it quits, which can be
#     hours later -- so this script quits Handy first and refuses to write
#     until the process is actually gone.
#  2. The prompt is ~3.3 KB of rules and few-shot examples with newlines and
#     accented characters in it. Hand-escaping that into JSON is how you end up
#     with a prompt that still parses and quietly stopped working.
#
# The settings file is the live config; this repo holds the source of truth.
set -u

CFG="$HOME/Library/Application Support/com.pais.handy/settings_store.json"
PROMPT_ID="local-dictation-cleanup"
HERE="${0:A:h}"
BASE="$HERE/cleanup-prompt.txt"

[[ -r $BASE ]] || { print -u2 "no prompt at $BASE"; exit 1 }
[[ -r $CFG ]] || { print -u2 "no Handy settings at $CFG"; exit 1 }

# The prompt that gets installed is assembled: the committed base plus the
# git-ignored local rules. See assemble_prompt.py.
WANT=$(/usr/bin/python3 -I "$HERE/assemble_prompt.py") || {
	print -u2 "could not assemble the prompt"; exit 1
}

# Pull the installed prompt out of the JSON. Exits 3 if the entry is missing.
installed() {
	/usr/bin/python3 -I -c '
import json, sys
cfg, pid = sys.argv[1], sys.argv[2]
d = json.load(open(cfg))["settings"]
hit = [p for p in d["post_process_prompts"] if p["id"] == pid]
if not hit:
    sys.exit(3)
sys.stdout.write(hit[0]["prompt"])
' "$CFG" "$PROMPT_ID"
}

if [[ ${1:-} == --check ]]; then
	cur=$(installed) || { print "prompt '$PROMPT_ID' is not in Handy's settings"; exit 3 }
	if [[ $cur == $WANT ]]; then
		print "installed prompt matches the assembled one"
		exit 0
	fi
	print "installed prompt DIFFERS from the assembled one (repo < | installed >)"
	diff <(print -r -- "$WANT") <(print -r -- "$cur")
	exit 1
fi

# --- install ---------------------------------------------------------------

# Quit first: see note 1 above. `quit app` is the graceful path, so Handy gets
# to write its settings out before we touch them.
print "quitting Handy"
osascript -e 'quit app "Handy"' 2>/dev/null
for _ in {1..20}; do
	pgrep -f 'Handy.app/Contents/MacOS/handy' >/dev/null || break
	sleep 1
done
if pgrep -f 'Handy.app/Contents/MacOS/handy' >/dev/null; then
	print -u2 "Handy is still running; refusing to write (it would overwrite the file on exit)"
	exit 1
fi

BACKUP="$CFG.bak-$(date +%Y%m%dT%H%M%S)"
cp -p "$CFG" "$BACKUP"
print "backed up to ${BACKUP:t}"

# Writing is a load/modify/dump so the rest of the settings keep their shape:
# Tauri's store writes this file 2-space indented with sorted keys, which is
# what json.dump reproduces here. Only the one prompt string changes.
print -r -- "$WANT" | /usr/bin/python3 -I -c '
import json, sys
cfg, pid = sys.argv[1], sys.argv[2]
new = sys.stdin.read()
d = json.load(open(cfg))
prompts = d["settings"]["post_process_prompts"]
hit = [p for p in prompts if p["id"] == pid]
if not hit:
    print(f"prompt id {pid!r} not found in settings; add it in Handy first", file=sys.stderr)
    sys.exit(3)
hit[0]["prompt"] = new
with open(cfg, "w") as f:
    json.dump(d, f, indent=2, ensure_ascii=False, sort_keys=True)
    f.write("\n")
sel = d["settings"]["post_process_selected_prompt_id"]
print(f"wrote {len(new)} chars into {pid!r}")
if sel != pid:
    print(f"note: Handy is set to use {sel!r}, not {pid!r}", file=sys.stderr)
' "$CFG" "$PROMPT_ID" || exit $?

print "relaunching Handy"
open -a Handy
sleep 4
# Handy rewrites the file at startup too, so confirm the prompt survived that.
if [[ $(installed) == $WANT ]]; then
	print "installed and verified after relaunch"
else
	print -u2 "the prompt did NOT survive Handy's relaunch; restore with:"
	print -u2 "  cp '$BACKUP' '$CFG'"
	exit 1
fi
