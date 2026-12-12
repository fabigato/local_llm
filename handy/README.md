# Handy (dictation) — the cleanup prompt

[Handy](https://github.com/cjpais/Handy) is the dictation app on this Mac: a
hotkey records, [Parakeet TDT 0.6B
v3](https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v3-gguf) transcribes
locally (~0.13 s for 19 s of audio), and `option+shift+space` then sends the raw
transcript through an LLM to be cleaned up. That second step is the only part
this folder is about.

The app itself isn't in this repo — it's `brew install --cask handy`. What lives
here is the **cleanup prompt**, because Handy keeps it nowhere else.

| File | What it is |
| --- | --- |
| [cleanup-prompt.txt](cleanup-prompt.txt) | the prompt, source of truth |
| `cleanup-prompt.local.txt` | the rules naming real people — git-ignored, see below |
| [assemble_prompt.py](assemble_prompt.py) | prints the two of them as one prompt |
| [install-prompt.sh](install-prompt.sh) | writes the assembled prompt into Handy's settings, or `--check`s it |
| [test-prompt.py](test-prompt.py) | runs it against the model and checks the output |
| [test-cases.json](test-cases.json) | the cases it checks (plus a git-ignored `.local.json`) |

## Two files, because this repo is public

The prompt carries rules about real people — a name the recogniser keeps
mangling, the speaker's own Costa Rican register — and
`github.com/fabigato/local_llm` is a public repo. So the prompt is split:

- **[cleanup-prompt.txt](cleanup-prompt.txt)** is committed and holds a bare
  `__LOCAL_RULES__` line where those rules go.
- **`cleanup-prompt.local.txt`** holds the rules themselves and is git-ignored.

[assemble_prompt.py](assemble_prompt.py) substitutes one into the other, and
both `install-prompt.sh` and `test-prompt.py` go through it — so what gets
tested is exactly what gets installed. With no local file present (a fresh
clone) the placeholder line is simply dropped and the rest of the prompt works
unchanged. Test cases split the same way: `test-cases.local.json` is git-ignored
and merged in automatically when it's there.

**The local file is not backed up by git.** Its only other copy is the live one
inside Handy's settings, which `install-prompt.sh --check` compares against.

## How the cleanup step is wired

Handy's post-process provider is `custom`, the only one whose base URL is
editable, pointed at `http://127.0.0.1:1234/v1` — the LM Studio daemon in
[llmster/launchd](../llmster/launchd/README.md). The model it asks for is the
identifier **`cleanup`**: Qwen3-4B-Instruct-2507 at 6-bit, 8k context, pinned by
the llmster wrapper. Cleaning a paragraph takes ~0.6–1.1 s, so the whole
`option+shift+space` path lands around a second.

Deliberately a 4B. Cleaning up a transcript is a grammar chore, not a reasoning
task, and running it on the 27B is what made local dictation feel slow in the
first place.

> **`cleanup` must stay pinned.** A missing LM Studio identifier does not fail
> the request — the server answers from whatever else is loaded. When this alias
> went missing, every dictation was cleaned up by the 27B *reasoning* model,
> which spent its whole token budget inside `<think>` and never answered, so
> Handy hit its 60 s timeout and pasted the raw transcript a minute late. See
> the llmster README, "Why `cleanup` is pinned here and not loaded by hand".

## Editing the prompt

Edit [cleanup-prompt.txt](cleanup-prompt.txt), test it, then install it:

```sh
./test-prompt.py --reps 3
./install-prompt.sh
```

`install-prompt.sh` quits Handy, backs up `settings_store.json`, writes the
prompt into the `local-dictation-cleanup` entry, relaunches, and verifies the
text survived the relaunch. `./install-prompt.sh --check` diffs the repo copy
against what's installed, which is also how you notice someone edited the prompt
in Handy's own UI.

**Why a script rather than "just edit the JSON".** Handy has no prompt file: the
text is a string inside its Tauri settings store at
`~/Library/Application Support/com.pais.handy/settings_store.json`, and **Handy
rewrites that file when it exits** — edit it while the app is running and the
change vanishes at the next quit, possibly hours later. The prompt is also
~3.3 KB of rules, few-shot examples, newlines and accented characters, which is
no fun to hand-escape into JSON and easy to half-break in a way that still
parses.

## Testing it the way Handy calls it

`test-prompt.py` sends **no `temperature`**, because Handy doesn't either — its
chat-completion request carries only `model`, `stream`, `max_tokens` and
`response_format`, so the model's default sampling applies. This matters: the
prompt that shipped before 2026-12-06 scored 14/14 at temperature 0 and only
33/42 at the default. Tune at the default, not at 0.

Cases assert that the cleaned text *contains* a substring, not that it equals
some gold output — the model may punctuate as it likes, and only the behaviour
under test is pinned.

## What the prompt is for

The speaker mixes English, Spanish (Costa Rican), Dutch and Russian, sometimes
inside one sentence, so most of the prompt is about *not* helping too much: never translate,
never paraphrase, never answer a dictated question. The rest is local knowledge
the recogniser can't have — personal names it reliably mishears, and dialect
words it mistakes for filler. Those rules are the ones in the git-ignored local
file. The few-shot examples do more work than the rules: the 4B follows a
demonstrated behaviour far more reliably than a described one.

### Spoken numbers (added 2026-12-06)

Dictated version strings used to come out as words — "four point zero point one"
stayed "four point zero point one" unless the word "version" happened to precede
it, and once the model decided "point" was a word, plain numbers in the same
sentence stayed words too ("Node twenty two"). The fix is one rule plus one
example: between two numbers, `point` / `punto` / `punt` is a separator and the
whole run becomes digits joined by dots (`4.0.1`, `3.5`, `Python 3.12`,
`2.3.9.1`); everywhere else it stays an ordinary word ("a fair point", "point of
view"). 33/42 → 42/42, 14 cases × 3 reps at the model's default temperature.

### Russian (added 2026-12-12)

Russian dictates fine on this path — Parakeet TDT v3 covers `ru` (it does *not*
cover Chinese, so Mandarin can't reach this prompt at all) — but the prompt
named only three languages. Easy Russian was already safe: 6 of 6 clean
transcripts came through untouched before any change, because "never translate"
plus the existing examples generalize. Harder ones were not, at **15/24**:

```
скажи мне, сколько будет два плюс два   ->  ¿Cuánto será dos más dos?      (into Spanish!)
I think мы должны это сделать tomorrow  ->  I think we should do this tomorrow.
```

One Russian example, plus `точка` in the separator rule and Russian in the
mixing rule, took that to **22/24** — both of the above fixed, three reps each.
It also improved instruction-shaped transcripts as a side effect (9/18 → 12/18
on a held-out set), which no rule text had managed.

**A fourth example was tried and reverted.** Adding an instruction-shaped
example (`переведи это на английский` → itself) fixed that case but pulled other
languages toward Russian: `traduce esto al inglés por favor` came back as
*«Трансляция этого на английский, пожалуйста.»* Same 12/18 overall, with a worse
failure mode, so it is not in the prompt. Weighting the examples toward one
language has a cost, which is worth knowing before adding a fifth.

### Known misfires

Two rules don't take, both of them in the local file: one spells a name whose
sound is ambiguous, the other keeps a dialect word exactly as spoken and loses
to the model's urge to capitalize it (about half the time). Both are the 4B
ignoring a rule buried in a long list, and both probably want to become few-shot
examples instead.

A third, not local and not Russian-specific: **an instruction-shaped transcript
gets acted on instead of cleaned**, despite two rules saying otherwise
("translate this into dutch please" comes back as "Vertaal dit naar het
Nederlands"). Dictating a request to someone else is an ordinary thing to do, so
this is a real hole; see the Russian section for the example that fixed it in one
language and broke another.

Their cases carry `"xfail": "<why>"`, so the harness prints them as `KNOWN` and
doesn't fail the run on them — a red suite then means something new broke. Drop
the `xfail` key once a rule is fixed.
