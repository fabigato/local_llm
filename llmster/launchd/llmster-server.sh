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
# Decision 4: the model, and why MTP is off.
#
# grokked-it's abliterated Mistral 5 Nano (base mistralai/NemoChonk-Nano-95B-
# A7B-Preview), GGUF tier MXFP4-Q8_0: routed experts MXFP4 exactly as Mistral
# released them, every other tensor Q8_0 and abliterated. 51.3 GiB on disk,
# 54.5 GiB resident. 95.2B total / 6.7B active MoE, 72 sublayers, 512 routed
# experts (top-10) plus one shared, a GDP linear-attention hybrid, 1048576
# maximum context, text and image in. Replaced SC117's abliterated
# Qwen4-35B-A3B (UD-Q6_K_XL GGUF, 49.5 GiB) on 2026-12-23. Both predecessors
# are still on disk; see the rollback note at the end of this block.
#
# Why switch to a slower model: Artificial Analysis Intelligence Index 35.6
# against Qwen4-35B-A3B's 24.7 (Mistral's own card, AA-run, max reasoning
# effort; AA's published listing says 33 for Nano). Measured here, same
# streaming harness, --parallel 4, decode timed after the first token, server
# idle:
#
#   Qwen4-35B      GGUF Q6_K_XL    decode 47-73 tok/s  (MTP on, see below)
#   Mistral 5 Nano GGUF MXFP4-Q8_0 decode 38.1 tok/s   TTFT 0.28-1.76 s
#
# Nano's 38.1 is flat across prose, code and reasoning_effort high -- three
# runs each inside 0.2 tok/s -- so there is no content-dependent range to
# quote, unlike Qwen4. That is ~19% slower than Qwen4's prose rate, knowingly
# traded for the intelligence gap above.
#
# MTP is NOT enabled for this model, which is the opposite of the Qwen4
# finding below. Measured 2026-12-23, both arms freshly loaded at 131072:
#
#                        MTP off   MTP on
#   free prose           38.1      31.6
#   code                 38.1      34.4
#   reasoning_effort high 37.9     31.0
#
# A 10-19% penalty on every prompt. It is NOT a silent no-op the way MLX was:
# the engine log does print "creating MTP draft context" naming the Nano file,
# so the drafter genuinely runs -- it just never pays for itself at 6.7B
# active. Do not copy --speculative-draft-mtp across from a Qwen4 load.
#
# Requires the llama.cpp runtime >= 2.89.0 (llama.cpp b13489). 2.86.1 (b12973)
# cannot load the arch at all: nemochonk support is PR #35028, merged
# 2026-12-17, after that build. To check a runtime without downloading a
# model, grep its binary: `strings libllama.dylib | grep nemochonk` hits on
# 2.89.0 and is empty on 2.86.1.
#
# Vision needs mmproj-Mistral-5-Nano-95B-A7B-F16.gguf (3.3 GB) beside the
# model file, exactly as the Qwen4 pin needed its own mmproj; without it
# `lms ls --json` reports vision=false and image requests fail. Verified live
# through the API on 2026-12-23 with a generated test image: three shapes with
# the right colours and positions, both text strings read back verbatim. The
# abliteration leaves the 512 routed experts untouched -- they write into the
# 768-dim latent space, upstream of the edited up projection -- which is why
# the experts stay MXFP4 as released and why the vision path survives it.
#
# Not fully uncensored, by the publisher's own measurement: explicit refusals
# 39/40 -> 0, but 10 of 40 still return a sanitized substitute. Perplexity
# 4.948 -> 5.032 against its own unmodified base.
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
# Rollback to Qwen4-35B-A3B: set MODEL_KEY back to
# qwen4-35b-a3b-abliterated-ud, MODEL_IDENTIFIER to qwen4-35b, put
# --speculative-draft-mtp back in load_model, and undo the alias rename in
# ~/.hermes/config.yaml, ~/repos/local_llm/docker-compose.yml and
# .openclaw/openclaw.json. Further back, the 27B is
# qwen3.8-27b-huihui-abliterated-oq6e-mtp-mlx / qwen3.8-27b, no MTP.
#
# ---------------------------------------------------------------------------
# Decision 5: a watchdog keeps the pinned load right, not just at startup.
#
# On 2026-11-09 only the model worker crashed (`Prediction failed: Error:
# Channel Error`); llmster stayed up, so nothing re-ran the load below. Clients
# ask for the pinned alias, which JIT can't resolve, so they got "No
# models loaded" for 2.5 h. Then a request naming the full model key JIT-loaded
# it with LM Studio's defaults (8192 context, 1 h TTL), and OpenClaw failed
# with "tokens to keep ... greater than the context length".
#
# Every WATCH_EVERY seconds the watchdog reloads the alias if it's missing, has
# the wrong context or has a TTL, and unloads any other copy of the same model
# key (a stray JIT load would hold another 22 GiB). Other models are left
# alone. A failed load backs off RETRY_AFTER. Touch PAUSE_FILE to unload the
# model by hand (e.g. to give ComfyUI the memory) without it coming back.
#
# ---------------------------------------------------------------------------
# Decision 6: idle KV is purged by reloading, not by a TTL.
#
# The KV cache is NOT released when a reply ends. Measured 2026-11-09: worker
# 24 GB idle, 38 GB during a 60k-token request, still 27 GB a minute after it.
# Each of the 4 slots keeps its last conversation, so forgotten full-context
# chats could pin ~64 GiB. LM Studio has no call to drop it short of unloading.
#
# A TTL would unload the weights too, and then the next alias request fails
# (see Decision 5). Instead, after PURGE_IDLE with no request, and only if the
# worker holds more than PURGE_SLACK over the weights, the watchdog unloads and
# immediately reloads: ~25 s of downtime when nobody is using it, weights stay.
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
# it on demand" is the escape hatch for *model keys*, not for aliases. Both
# aliases this machine serves are therefore pinned and watched here.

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
MODEL_KEY="mistral-5-nano-95b-a7b-preview-abliterated"
MODEL_IDENTIFIER="mistral5-nano"
# 262144 of this model's 1048576 maximum, held at exactly what Qwen4 and the
# 27B served before it so the switch changes nothing for clients -- in
# particular openclaw.json's contextWindow is 262144, and asking for more than
# the server pins is the "tokens to keep ... greater than the context length"
# failure in Decision 5. Nano's KV is cheap: `lms load --estimate-only` says
# 58.44 GiB at 131072 and 60.74 GiB at 262144, i.e. ~2.3 GiB for the extra
# 128k, against 54.5 GiB of weights. Still allocated as it fills and still not
# freed when a reply ends: see Decision 6. Note the estimate is taken against
# currently free memory, so it reports "will fail to load" if a copy of the
# model is already resident -- unload first, then estimate.
CONTEXT_LENGTH=262144

# The dictation cleanup model, see Decision 7. 8k is plenty: the prompt is one
# transcript plus the cleanup instructions, and Handy sends no history.
CLEANUP_KEY="qwen3-4b-instruct-2507-mlx"
CLEANUP_IDENTIFIER="cleanup"
CLEANUP_CONTEXT_LENGTH=8192

# Watchdog, see Decisions 5 and 6.
WATCH_EVERY=30                     # seconds between checks
PURGE_IDLE=3600                    # purge KV after this long with no request
PURGE_SLACK=$((2 * 1024 ** 3))     # ...if the worker holds this much over the weights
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

load_model() {
	lms load "$MODEL_KEY" --identifier "$MODEL_IDENTIFIER" \
		--context-length $CONTEXT_LENGTH -y \
		| while read -r l; do log "load: $l"; done
}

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

# Largest phys_footprint among model workers, in bytes.
worker_bytes() {
	local pid max=0 b
	for pid in $(pgrep -f 'lib/llmworker.js'); do
		b=$(footprint -f bytes $pid 2>/dev/null | awk '/phys_footprint:/{print $2; exit}')
		(( ${b:-0} > max )) && max=$b
	done
	print $max
}

watchdog() {
	# next_*: back-offs, so an action that silently fails isn't retried every tick.
	local st used size stray cst crest next_try=0 next_stray=0 next_purge=0 next_cleanup=0 now
	while sleep $WATCH_EVERY; do
		[[ -e $PAUSE_FILE ]] && continue
		read -r st used size stray <<<"$(model_state "$MODEL_KEY" "$MODEL_IDENTIFIER" $CONTEXT_LENGTH)"
		now=$(date +%s)

		# The cleanup alias (Decision 7). Checked before the big model's case
		# below, which uses `continue`. It is left out of the KV purge: 8k of
		# context over 3 GiB of weights has nothing worth reclaiming.
		if (( now >= next_cleanup )); then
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
		fi

		if [[ -n $stray ]] && (( now >= next_stray )); then
			for s in ${=stray}; do
				log "watchdog: unloading stray copy '$s'"
				lms unload "$s" | while read -r l; do log "unload: $l"; done
			done
			next_stray=$((now + RETRY_AFTER))
		fi

		case $st in
		missing|wrong)
			(( now < next_try )) && continue
			log "watchdog: '$MODEL_IDENTIFIER' is $st, reloading"
			[[ $st == wrong ]] && lms unload "$MODEL_IDENTIFIER" | while read -r l; do log "unload: $l"; done
			load_model
			[[ $(model_state "$MODEL_KEY" "$MODEL_IDENTIFIER" $CONTEXT_LENGTH) == ok* ]] || { log "watchdog: reload failed, retry in ${RETRY_AFTER}s"; next_try=$((now + RETRY_AFTER)); }
			;;
		ok)
			(( now >= next_purge && used > 0 && now - used / 1000 >= PURGE_IDLE )) || continue
			local held=$(worker_bytes)
			(( held > size + PURGE_SLACK )) || continue
			log "watchdog: idle $(( (now - used / 1000) / 60 )) min, worker $((held / 1024 ** 2)) MiB vs weights $((size / 1024 ** 2)) MiB; reloading to free KV"
			next_purge=$((now + PURGE_IDLE))
			lms unload "$MODEL_IDENTIFIER" | while read -r l; do log "unload: $l"; done
			load_model
			;;
		esac
	done
}

load_model
load_cleanup

watchdog &
WATCHDOG_PID=$!
trap 'log "SIGTERM, stopping llmster"; kill $WATCHDOG_PID 2>/dev/null; kill -TERM $LLMSTER_PID 2>/dev/null; wait $LLMSTER_PID; exit 0' TERM INT

wait $LLMSTER_PID
rc=$?
kill $WATCHDOG_PID 2>/dev/null
log "llmster exited with $rc"
exit $rc
