#!/bin/zsh
#
# llmster-server.sh — run LM Studio's headless daemon (llmster) at boot, start
# its OpenAI-compatible server and load the pinned models into it.
#
# Supervisor wrapper, same shape as nas/scripts/nas-jellyfin/jellyfin-server.sh:
# it starts llmster as a child, configures it through `lms`, then waits on it
# for as long as it lives. launchd (com.local.llmster) restarts the whole thing.
#
# ---------------------------------------------------------------------------
# Decision 1: a LaunchDaemon, not `lms daemon up` or a login item.
#
# This machine has no automatic login, so anything in the user session waits
# until someone is at the keyboard. `lms daemon up` forks llmster and returns,
# which launchd can't supervise; and llmster forgets its server state and its
# loaded models on every restart. Running it in the foreground here gets us
# KeepAlive, and the steps after it put the server and model back each time.
#
# Verified 2026-10-11: llmster run directly stays in the foreground, and `lms`
# talks to that instance rather than spawning a second one.
#
# ---------------------------------------------------------------------------
# Decision 2: the llmster path is read at runtime, not hard-coded.
#
# llmster lives in a versioned directory (~/.lmstudio/llmster/<ver>/) that
# `lms daemon update` replaces. It records the current one in
# llmster-install-location.json, so an update doesn't break boot.
#
# ---------------------------------------------------------------------------
# Decision 3: a failed model load doesn't take the server down.
#
# The server is still useful without the pinned model: JIT loading means a
# request naming any downloaded model loads it on demand. So a load failure
# (e.g. memory guardrails tripping because ComfyUI is holding a lot) is logged
# and the wrapper carries on waiting on llmster.
#
# ---------------------------------------------------------------------------
# Decision 4: no big model is pinned. LM Studio selects, loads and evicts.
#
# Until 2026-12-24 this script pinned one big model under an alias and a
# watchdog kept it loaded. That is gone. Three settings in
# ~/.lmstudio/settings.json (NOT .internal/) now do the whole job, verified
# live that day:
#
#   defaultContextLength            {"type":"custom","value":262144}
#   developer.unloadPreviousJITModelOnLoad   true   (was already true)
#   justInTimeModelLoading          true   (.internal/http-server-config.json)
#
# A request naming a MODEL KEY is JIT-loaded at defaultContextLength with a 60
# minute TTL, and loading one JIT model unloads the previous one. So the big
# models are mutually exclusive for free, evict themselves after an hour idle,
# and come back at the right context. Measured: Nano resident, request qwen4's
# key -> 19.9 s, ctx 262144, Nano evicted, cleanup untouched, 59% memory free.
#
# The two keys this machine serves:
#
#   mistral-5-nano-95b-a7b-preview-abliterated   58.52 GB, 449 tok/s prefill
#   qwen4-35b-a3b-abliterated-ud                 53.11 GB, 986 tok/s prefill
#
# They CANNOT both be resident: 58.52 + 53.11 + 3.28 = 114.9 GB of 128. That
# happened on 2026-12-24 (swap full, 7% memory free) because one of them had
# been loaded BY HAND -- unloadPreviousJITModelOnLoad only evicts the previous
# *JIT* model. Hence the rule: never `lms load` a big model here. Load it by
# asking for its key over the API, or JIT's bookkeeping loses track of it.
#
# ALIASES ARE GONE for the big models, on purpose. An alias exists only while
# its model is loaded, JIT cannot resolve one, and a request naming an unloaded
# alias does NOT fail: on 2026-12-24 `{"model":"mistral5-nano"}` returned HTTP
# 200 in 0.635 s answered by `cleanup`, the 4B dictation model, reporting
# itself as such in the response. Clients therefore name model keys. `cleanup`
# keeps its alias because it is always resident (Decision 7) and so can never
# degrade that way.
#
# MTP stays OFF for Nano and ON for qwen4, which is a per-model property --
# another reason not to pin: a JIT load applies neither, and Nano measured a
# 10-19% PENALTY with MTP (31.0-34.4 vs 38.1 tok/s) against qwen4's gain.
#
# --- the predecessor, kept because the GGUF-vs-MLX lesson still applies -----
#
# GGUF, not MLX, on purpose. Measured 2026-12-12, 262144 context:
#
#   Qwen3.8-27B   MLX oQ6e        decode 18.3 tok/s   prefill  168 tok/s
#   Qwen4-35B     MLX 6-bit       decode 10.6 tok/s
#   Qwen4-35B     GGUF Q6_K_XL    decode 47-73 tok/s  prefill  987 tok/s
#
# That decode range is not noise, it is the MTP drafter's hit rate varying
# with how predictable the output is. Controlled A/B, both arms freshly
# loaded at 262144 and measured only while the server was idle:
#
#                        MTP off   MTP on    gain
#   counting 1..60       49.7      72.7      1.46x
#   free prose           46.9      47.3      1.01x
#   code                 47.7      58.6      1.23x
#
# So the base rate is ~47-50 tok/s whatever the content, and MTP adds between
# nothing and half again on top. Quote 47 tok/s for prose and ~59 for code,
# not the counting figure: "count to 60 in words" is the most predictable
# text there is and flatters a speculative drafter more than any real work.
# The engine logs per-request `draft acceptance` -- 0.83 on counting against
# 0.31-0.56 on prose and code -- which is the same story from the inside.
#
# The same model, same bit width, is 6.8x faster on llama.cpp than on MLX.
# LM Studio's mlx_vlm qwen4_moe path is the cause, not the model or the quant:
# every fast community figure for this model is llama.cpp or oMLX, and nobody
# ever published an LM Studio MLX number for it. Do not "upgrade" either pin
# back to an MLX build without re-measuring.
#
# Benchmark on a quiet server or not at all. Recreating the hindsight
# container makes it flush its queued memory work at once over the same 4
# slots; a run taken during that backlog gave 46.0/14.0/32.6 tok/s on the
# three Qwen4 prompts above, with TTFT up from 0.11 s to 9.11 s. Check
# `lms ps` for `generating` and `docker logs hindsight` for `my_active:`
# first. The Nano figures above were taken with hindsight live but idle.
#
# Switching model is no longer a change to this file: name the other key in
# the client, or pick it from hermes' /model, and JIT does the rest. The
# clients that carry a default are ~/.hermes/config.yaml (plus
# profiles/lili/config.yaml), ~/repos/local_llm/docker-compose.yml and
# .openclaw/openclaw.json -- grep them for the old key when a model is
# retired. The 27B, two models back, was
# qwen3.8-27b-huihui-abliterated-oq6e-mtp-mlx, no MTP.
#
# ---------------------------------------------------------------------------
# Decision 5: the watchdog now has exactly one job -- keep `cleanup` loaded.
# (Decision 6, "idle KV is purged by reloading, not by a TTL", is retired: the
# TTL does it now. The number is left unused so older notes still line up.)
#
# It used to reload the pinned big model (the 2026-11-09 worker crash left
# clients with "No models loaded" for 2.5 h) and purge idle KV by reloading
# (the KV cache is not released when a reply ends). Both are now handled by
# LM Studio itself: a JIT TTL unload frees weights and KV together, and a
# missing big model is simply JIT-loaded by the next request naming its key.
#
# What is NOT handled is `cleanup`, which is loaded by hand precisely so JIT
# eviction cannot touch it -- so nothing would bring it back. Every
# WATCH_EVERY seconds the watchdog reloads it if missing or at the wrong
# context, and does nothing else. A failed load backs off RETRY_AFTER. Touch
# PAUSE_FILE to stop it acting.
#
# ---------------------------------------------------------------------------
# Decision 7: the dictation cleanup model is pinned here too.
#
# Handy's post-process step asks this server for the identifier "cleanup" (a
# 4B instruct model, ~0.6 s for a paragraph). Until 2026-11-30 that model was
# loaded by hand, so the first reboot after the dictation stack was built lost
# it -- and a missing identifier does NOT fail the request: LM Studio answered
# from the only thing still loaded, the 27B. Every dictation then went to a
# reasoning model, which spent its whole budget on <think> and blew past
# Handy's 60 s timeout, so Handy pasted the raw transcript a minute late.
#
# Decision 3's "JIT loading means a request naming any downloaded model loads
# it on demand" is the escape hatch for *model keys*, not for aliases -- which
# is exactly why the big models now use keys (Decision 4) and why `cleanup`,
# the one alias left, has to be pinned and watched here. Loading it by hand
# also keeps it out of unloadPreviousJITModelOnLoad's reach, so switching big
# model never takes dictation down with it.

set -u

export HOME=/Users/fabigato
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

LMS="$HOME/.lmstudio/bin/lms"
LOCATION_JSON="$HOME/.lmstudio/.internal/llmster-install-location.json"
# Logging is this script's job, not launchd's: the plist deliberately sets no
# StandardOutPath, because launchd opening it as fabigato before exec is what
# took this daemon down for ~29 h on 2026-11-20. See the long note there.
# /usr/local/var/log is owned fabigato:staff and /usr/local is untouched by the
# macOS installer, so the directory below can always be recreated from here.
LOGDIR=/usr/local/var/log/llmster
LOG="$LOGDIR/wrapper.log"      # this wrapper's own messages
CONSOLE="$LOGDIR/console.log"  # llmster's console, chatty at DEBUG

PORT=1234
BIND=127.0.0.1
# The dictation cleanup model, see Decision 7. 8k is plenty: the prompt is one
# transcript plus the cleanup instructions, and Handy sends no history.
CLEANUP_KEY="qwen3-4b-instruct-2507-mlx"
CLEANUP_IDENTIFIER="cleanup"
CLEANUP_CONTEXT_LENGTH=8192

# Watchdog, see Decision 5. It only maintains `cleanup`.
WATCH_EVERY=30                     # seconds between checks
RETRY_AFTER=300                    # back-off after a failed load
PAUSE_FILE="$HOME/.lmstudio/watchdog.pause"   # touch it to stop the watchdog acting

mkdir -p "$LOGDIR" 2>/dev/null

# llmster inherits our stdout/stderr, so this is what captures its console.
# Guarded on purpose: if the redirect cannot be made the server still starts,
# with its console going wherever launchd sends it, rather than the shell dying
# on a failed redirect and taking the service with it.
if : >>"$CONSOLE" 2>/dev/null; then
	exec >>"$CONSOLE" 2>&1
fi

log() { print -r -- "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null; }

# lms prints ANSI colour and cursor codes even when not on a tty, and `load`
# draws a progress spinner by redrawing "Loading ... N%" after each \r.
lms() {
	"$LMS" "$@" 2>&1 | tr '\r' '\n' | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' | grep -v -E '^Loading .*%|^[[:space:]]*$'
}

LLMSTER=$(plutil -extract path raw "$LOCATION_JSON" 2>/dev/null)
if [[ -z "$LLMSTER" || ! -x "$LLMSTER" ]]; then
	log "llmster not found via $LOCATION_JSON; exiting"
	exit 1
fi

log "starting $LLMSTER"
cd "${LLMSTER:h}" || exit 1
"$LLMSTER" &
LLMSTER_PID=$!

# launchd sends SIGTERM to the wrapper on shutdown/bootout; pass it on so
# llmster shuts down cleanly instead of being SIGKILLed after ExitTimeOut.
trap 'log "SIGTERM, stopping llmster"; kill -TERM $LLMSTER_PID 2>/dev/null; wait $LLMSTER_PID; exit 0' TERM INT

# Wait until it's our llmster that answers, not merely "something does".
for _ in {1..60}; do
	lms daemon status | grep -q "PID: $LLMSTER_PID" && break
	kill -0 $LLMSTER_PID 2>/dev/null || { log "llmster exited during startup"; exit 1; }
	sleep 2
done

lms server start --port $PORT --bind $BIND | while read -r l; do log "server: $l"; done

load_cleanup() {
	lms load "$CLEANUP_KEY" --identifier "$CLEANUP_IDENTIFIER" \
		--context-length $CLEANUP_CONTEXT_LENGTH -y | while read -r l; do log "load(cleanup): $l"; done
}

# model_state <model-key> <identifier> <context-length>
# One line: <state> <lastUsedTime ms> <sizeBytes> [stray identifiers...]
# state: ok | missing | wrong (context or TTL differs from the pinned load)
model_state() {
	"$LMS" ps --json 2>/dev/null | /usr/bin/python3 -I -c '
import json, sys
key, ident, ctx = sys.argv[1], sys.argv[2], int(sys.argv[3])
try: ps = json.load(sys.stdin)
except Exception: print("unknown 0 0"); sys.exit()
mine = [m for m in ps if m.get("identifier") == ident]
stray = [m["identifier"] for m in ps if m.get("modelKey") == key and m.get("identifier") != ident]
if not mine: st = "missing"
elif mine[0].get("contextLength") != ctx or mine[0].get("ttlMs"): st = "wrong"
elif mine[0].get("status") != "idle" or mine[0].get("queued"): st = "busy"
else: st = "ok"
m = mine[0] if mine else {}
print(st, m.get("lastUsedTime") or 0, m.get("sizeBytes") or 0, *stray)
' "$1" "$2" "$3"
}

watchdog() {
	# next_cleanup: a back-off, so a silently failing load isn't retried every tick.
	local cst crest next_cleanup=0 now
	while sleep $WATCH_EVERY; do
		[[ -e $PAUSE_FILE ]] && continue
		now=$(date +%s)
		(( now < next_cleanup )) && continue
		# Two names on purpose: `read` with a single variable swallows the
		# whole line, state and counters together, and then no [[ ]] below
		# ever matches.
		read -r cst crest <<<"$(model_state "$CLEANUP_KEY" "$CLEANUP_IDENTIFIER" $CLEANUP_CONTEXT_LENGTH)"
		if [[ $cst == missing || $cst == wrong ]]; then
			log "watchdog: '$CLEANUP_IDENTIFIER' is $cst, reloading"
			[[ $cst == wrong ]] && lms unload "$CLEANUP_IDENTIFIER" | while read -r l; do log "unload: $l"; done
			load_cleanup
			[[ $(model_state "$CLEANUP_KEY" "$CLEANUP_IDENTIFIER" $CLEANUP_CONTEXT_LENGTH) == ok* ]] ||
				{ log "watchdog: cleanup reload failed, retry in ${RETRY_AFTER}s"; next_cleanup=$((now + RETRY_AFTER)); }
		fi
	done
}

load_cleanup

watchdog &
WATCHDOG_PID=$!
trap 'log "SIGTERM, stopping llmster"; kill $WATCHDOG_PID 2>/dev/null; kill -TERM $LLMSTER_PID 2>/dev/null; wait $LLMSTER_PID; exit 0' TERM INT

wait $LLMSTER_PID
rc=$?
kill $WATCHDOG_PID 2>/dev/null
log "llmster exited with $rc"
exit $rc
