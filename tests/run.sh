#!/bin/sh
# TDD harness for assets/statusline.mjs. Runs the statusline under `node` with
# fixture JSON and asserts exit code + (ANSI-stripped) output substrings.
# Usage: sh tests/run.sh   (exits non-zero if any assertion fails)
set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$DIR/../assets/statusline.mjs"
NODE=${TEST_NODE:-node}

pass=0
fail=0

strip() { sed 's/\x1b\[[0-9;]*m//g'; }

# run NAME JSON  -> sets $OUT (stripped), $RAW, $EC
run() {
  RAW=$(printf '%s' "$2" | "$NODE" "$SCRIPT" 2>/dev/null)
  EC=$?
  OUT=$(printf '%s' "$RAW" | strip)
}

# run_env NAME "VAR=val VAR2=val2" JSON  -> same, with env vars set
run_env() {
  RAW=$(printf '%s' "$3" | env $2 "$NODE" "$SCRIPT" 2>/dev/null)
  EC=$?
  OUT=$(printf '%s' "$RAW" | strip)
}

ok()   { pass=$((pass + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

assert_exit0()    { [ "$EC" -eq 0 ] && ok "$1: exit 0" || bad "$1: exit $EC (expected 0)"; }
assert_nonempty() { [ -n "$RAW" ] && ok "$1: non-empty" || bad "$1: empty output"; }
assert_has()      { case "$OUT" in *"$2"*) ok "$1: contains '$2'" ;; *) bad "$1: missing '$2' (got: $OUT)" ;; esac; }
assert_lacks()    { case "$OUT" in *"$2"*) bad "$1: should NOT contain '$2' (got: $OUT)" ;; *) ok "$1: lacks '$2'" ;; esac; }
assert_raw_has()  { case "$RAW" in *"$2"*) ok "$1: raw contains '$2'" ;; *) bad "$1: raw missing '$2'" ;; esac; }

# ---- fixtures ----
# mktemp under Git Bash (Windows) yields MSYS virtual paths like /tmp/... that the
# native-Windows `node` process can't resolve. Convert paths we hand to node (via
# JSON) into a node-resolvable form with cygpath; on macOS/Linux cygpath is absent
# and we pass through unchanged. The renderer itself is fine — real Claude Code
# sends native Windows paths (see the win-path case), only this harness uses mktemp.
to_node_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

GITDIR=$(mktemp -d)
( cd "$GITDIR" && git init -q && git checkout -q -b feature/EXAMPLE-1234-long-descriptive-release-merge \
  && echo x > f && git add f && git -c user.email=a@b -c user.name=a commit -qm i && echo y >> f ) >/dev/null 2>&1
GITDIR_N=$(to_node_path "$GITDIR")

CLEANDIR=$(mktemp -d)
( cd "$CLEANDIR" && git init -q && git checkout -q -b main \
  && echo x > f && git add f && git -c user.email=a@b -c user.name=a commit -qm i ) >/dev/null 2>&1
CLEANDIR_N=$(to_node_path "$CLEANDIR")

TF_1H=$(mktemp)
NOW=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
printf '{"type":"assistant","timestamp":"%s","message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":500}}}}\n' "$NOW" > "$TF_1H"
TF_1H_N=$(to_node_path "$TF_1H")

TF_COLD=$(mktemp)
printf '{"type":"assistant","timestamp":"2000-01-01T00:00:00.000Z","message":{"usage":{"cache_creation":{"ephemeral_5m_input_tokens":500}}}}\n' > "$TF_COLD"
TF_COLD_N=$(to_node_path "$TF_COLD")

echo "statusline tests (NODE=$NODE)"

# 1. full, no git/cache
echo "[case] full"
run full '{"model":{"display_name":"Opus 4.8 (1M context)"},"context_window":{"used_percentage":15},"cost":{"total_cost_usd":6.0761855,"total_duration_ms":1380000},"version":"2.1.181"}'
assert_exit0 full; assert_nonempty full
assert_has full "Opus 4.8 (1M context)"
assert_has full "15%"
assert_has full "\$ 6.0762"
assert_has full "23m"
assert_has full "v2.1.181"

# 2. empty model -> Claude fallback, no orphan leading separator
echo "[case] empty-model"
run empty '{"model":{"display_name":""},"context_window":{"used_percentage":85},"cost":{"total_cost_usd":1.5,"total_duration_ms":45000}}'
assert_exit0 empty; assert_nonempty empty
assert_has empty "Claude"
assert_has empty "85%"
# first segment is model (Claude fallback) — must not start with a separator/space
case "$OUT" in
  [Cc]laude*) ok "empty: starts with model, no leading separator" ;;
  *)          bad "empty: leading junk (got: $OUT)" ;;
esac

# 3. minimal (only context)
echo "[case] minimal"
run min '{"context_window":{"used_percentage":40}}'
assert_exit0 min; assert_nonempty min
assert_has min "40%"

# 3b. NO context field -> bar (bg-color track) still renders at 0%
echo "[case] no-context"
run noctx '{"model":{"display_name":"Opus"}}'
assert_exit0 noctx; assert_nonempty noctx
assert_has noctx "0%"
assert_raw_has noctx "[100m"   # empty-track background code present

# 4. git: long branch truncated + dirty
echo "[case] git-long-dirty"
run git "$(printf '{"model":{"display_name":"Opus"},"workspace":{"current_dir":"%s"},"context_window":{"used_percentage":50}}' "$GITDIR_N")"
assert_exit0 git; assert_nonempty git
assert_has git "(..."             # truncation marker, inside opening paren
assert_has git "release-merge)"   # tail preserved, inside closing paren
assert_lacks git "feature/EXAMPLE"  # truncated-away head not shown
assert_lacks git "*"                   # dirty shown via color now, not an asterisk

# 5. git clean short branch (no dirty marker, no ellipsis)
echo "[case] git-clean"
run clean "$(printf '{"model":{"display_name":"Opus"},"workspace":{"current_dir":"%s"},"context_window":{"used_percentage":50}}' "$CLEANDIR_N")"
assert_exit0 clean
assert_has clean "main"
assert_lacks clean "*"

# 6. cache 1h active
echo "[case] cache-1h"
run c1h "$(printf '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":10},"transcript_path":"%s"}' "$TF_1H_N")"
assert_exit0 c1h
assert_has c1h "cache"
assert_has c1h "(1h)"

# 7. cache cold
echo "[case] cache-cold"
run cold "$(printf '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":10},"transcript_path":"%s"}' "$TF_COLD_N")"
assert_exit0 cold
assert_has cold "COLD"

# 8. config: CCSL_HIDE removes segments
echo "[case] cfg-hide"
FULL='{"model":{"display_name":"Opus"},"context_window":{"used_percentage":15},"cost":{"total_cost_usd":6.07,"total_duration_ms":1380000},"version":"2.1.181"}'
run_env hide "CCSL_HIDE=version,duration" "$FULL"
assert_exit0 hide
assert_has   hide "Opus"
assert_has   hide "\$ 6.0700"
assert_lacks hide "v2.1.181"
assert_lacks hide "23m"

# 9. config: CCSL_ORDER reorders (cost before model)
echo "[case] cfg-order"
run_env order "CCSL_ORDER=cost,model" "$FULL"
assert_exit0 order
case "$OUT" in '$'*) ok "order: cost is first" ;; *) bad "order: cost not first (got: $OUT)" ;; esac

# 10. config: CCSL_BAR_WIDTH changes bar length (wider => longer output)
echo "[case] cfg-bar-width"
run_env narrow "CCSL_BAR_WIDTH=4 CCSL_ORDER=ctx" '{"context_window":{"used_percentage":50}}'
ln=${#OUT}
run_env wide "CCSL_BAR_WIDTH=30 CCSL_ORDER=ctx" '{"context_window":{"used_percentage":50}}'
lw=${#OUT}
[ "$lw" -gt "$ln" ] && ok "bar-width: 30 wider than 4 ($lw>$ln)" || bad "bar-width: no effect ($lw vs $ln)"

# 11. config: invalid CCSL_BAR_WIDTH falls back, doesn't crash
echo "[case] cfg-bad-width"
run_env badw "CCSL_BAR_WIDTH=abc" "$FULL"
assert_exit0 badw; assert_nonempty badw

# 12. Windows-style cwd (backslashes) -> dir segment is the basename
echo "[case] win-path"
run win '{"model":{"display_name":"Opus"},"workspace":{"current_dir":"C:\\Users\\foo\\my-app"},"context_window":{"used_percentage":10}}'
assert_exit0 win; assert_nonempty win
assert_has win "my-app"
assert_lacks win "Users"          # full path not leaked into the dir segment

# 13. bad JSON on stdin -> degrades, exits 0, still renders the bar
echo "[case] bad-json"
run bad 'not json {{{'
assert_exit0 bad; assert_nonempty bad
assert_has bad "0%"

# 14. empty stdin -> degrades, exits 0
echo "[case] empty-stdin"
run estdin ''
assert_exit0 estdin; assert_nonempty estdin
assert_has estdin "0%"

# 15. effort: read from user ~/.claude/settings.json (homedir override via HOME)
echo "[case] effort-user"
FAKE_HOME=$(mktemp -d)
mkdir -p "$FAKE_HOME/.claude"
printf '{"effortLevel":"xhigh"}\n' > "$FAKE_HOME/.claude/settings.json"
FAKE_HOME_N=$(to_node_path "$FAKE_HOME")
run_env eff "HOME=$FAKE_HOME_N USERPROFILE=$FAKE_HOME_N CCSL_ORDER=effort" '{}'
assert_exit0 eff
assert_has eff "effort xhigh"

# 16. effort: project .claude/settings.local.json overrides user settings
echo "[case] effort-project-override"
PROJDIR=$(mktemp -d)
mkdir -p "$PROJDIR/.claude"
printf '{"effortLevel":"low"}\n' > "$PROJDIR/.claude/settings.local.json"
PROJDIR_N=$(to_node_path "$PROJDIR")
run_env effproj "HOME=$FAKE_HOME_N USERPROFILE=$FAKE_HOME_N CCSL_ORDER=effort" \
  "$(printf '{"workspace":{"current_dir":"%s"}}' "$PROJDIR_N")"
assert_exit0 effproj
assert_has   effproj "effort low"
assert_lacks effproj "xhigh"

# 17. effort: CCSL_EFFORT env wins over settings.json
echo "[case] effort-env-override"
run_env effenv "HOME=$FAKE_HOME_N USERPROFILE=$FAKE_HOME_N CCSL_EFFORT=max CCSL_ORDER=effort" '{}'
assert_exit0 effenv
assert_has effenv "effort max"

# 18. effort: absent settings -> no effort segment
echo "[case] effort-absent"
EMPTY_HOME=$(mktemp -d)
EMPTY_HOME_N=$(to_node_path "$EMPTY_HOME")
run_env effabs "HOME=$EMPTY_HOME_N USERPROFILE=$EMPTY_HOME_N CCSL_ORDER=model,effort,ctx" \
  '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":10}}'
assert_exit0 effabs
assert_lacks effabs "effort"
assert_has   effabs "Opus"
assert_has   effabs "10%"

# 19. effort: CCSL_HIDE=effort suppresses it
echo "[case] effort-hide"
run_env effhide "HOME=$FAKE_HOME_N USERPROFILE=$FAKE_HOME_N CCSL_ORDER=effort,ctx CCSL_HIDE=effort" \
  '{"context_window":{"used_percentage":10}}'
assert_exit0 effhide
assert_lacks effhide "effort"
assert_has   effhide "10%"

# 20. effort: live stdin effort.level (CC v2.1.119+) renders
echo "[case] effort-stdin"
run_env effstdin "HOME=$EMPTY_HOME_N USERPROFILE=$EMPTY_HOME_N CCSL_ORDER=effort" \
  '{"effort":{"level":"max"}}'
assert_exit0 effstdin
assert_has effstdin "effort max"

# 21. effort: stdin wins over settings.json (live session beats persisted config)
echo "[case] effort-stdin-over-settings"
run_env effstdo "HOME=$FAKE_HOME_N USERPROFILE=$FAKE_HOME_N CCSL_ORDER=effort" \
  '{"effort":{"level":"low"}}'
assert_exit0 effstdo
assert_has   effstdo "effort low"
assert_lacks effstdo "xhigh"

# 22. effort: ultracode / auto render (stdin never sends them; CCSL_EFFORT can)
echo "[case] effort-extended-values"
run_env effext "HOME=$EMPTY_HOME_N USERPROFILE=$EMPTY_HOME_N CCSL_EFFORT=ultracode CCSL_ORDER=effort" '{}'
assert_exit0 effext
assert_has effext "effort ultracode"
run_env effauto "HOME=$EMPTY_HOME_N USERPROFILE=$EMPTY_HOME_N CCSL_EFFORT=auto CCSL_ORDER=effort" '{}'
assert_exit0 effauto
assert_has effauto "effort auto"

# 23. cache: live stdin prompt_cache (CC v2.1.251+) warm + wins over transcript
echo "[case] cache-stdin-warm"
EXP_WARM=$("$NODE" -e 'process.stdout.write(String(Math.floor(Date.now()/1000) + 1800))')
EXP_PAST=$("$NODE" -e 'process.stdout.write(String(Math.floor(Date.now()/1000) - 30))')
run_env cstdin "CCSL_ORDER=cache" \
  "$(printf '{"transcript_path":"%s","prompt_cache":{"warm":true,"caching_observed":true,"ttl":"1h","expires_at":%s}}' "$TF_COLD_N" "$EXP_WARM")"
assert_exit0 cstdin
assert_has   cstdin "cache"
assert_has   cstdin "(1h)"
assert_lacks cstdin "COLD"
assert_lacks cstdin "(5m)"

# 24. cache: stdin prompt_cache expired while idle -> COLD
echo "[case] cache-stdin-expired"
run_env cstdexp "CCSL_ORDER=cache" \
  "$(printf '{"prompt_cache":{"warm":true,"caching_observed":true,"ttl":"5m","expires_at":%s}}' "$EXP_PAST")"
assert_exit0 cstdexp
assert_has   cstdexp "COLD"
assert_has   cstdexp "(5m)"

# 25. cache: stdin prompt_cache warm=false + expires_at=null (e.g. post-/compact) -> COLD, no fallback to warm transcript
echo "[case] cache-stdin-cold-null-exp"
run_env cstdcold "CCSL_ORDER=cache" \
  "$(printf '{"transcript_path":"%s","prompt_cache":{"warm":false,"caching_observed":true,"ttl":"1h","expires_at":null}}' "$TF_1H_N")"
assert_exit0 cstdcold
assert_has   cstdcold "COLD"
assert_has   cstdcold "(1h)"

# 26. cache: stdin prompt_cache caching_observed=false -> segment hidden (no fallback to transcript)
echo "[case] cache-stdin-unobserved"
run_env cstdno "CCSL_ORDER=model,cache" \
  "$(printf '{"model":{"display_name":"Opus"},"transcript_path":"%s","prompt_cache":{"warm":false,"caching_observed":false,"ttl":"5m","expires_at":null}}' "$TF_1H_N")"
assert_exit0 cstdno
assert_lacks cstdno "cache"

# 27. cache transcript fallback: pure cache hit (cc=0) inherits 1h TTL from earlier same-model row
echo "[case] cache-tx-pure-hit-1h"
TF_HIT=$(mktemp)
printf '{"type":"assistant","timestamp":"%s","message":{"id":"m1","model":"claude-opus-5-5","usage":{"cache_creation":{"ephemeral_1h_input_tokens":500,"ephemeral_5m_input_tokens":0},"cache_read_input_tokens":1000}}}\n{"type":"assistant","timestamp":"%s","message":{"id":"m2","model":"claude-opus-5-5","usage":{"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0},"cache_creation_input_tokens":0,"cache_read_input_tokens":500000}}}\n' "$NOW" "$NOW" > "$TF_HIT"
TF_HIT_N=$(to_node_path "$TF_HIT")
run_env ctxhit "CCSL_ORDER=cache" "$(printf '{"transcript_path":"%s"}' "$TF_HIT_N")"
assert_exit0 ctxhit
assert_has   ctxhit "(1h)"
assert_lacks ctxhit "(5m)"
assert_lacks ctxhit "COLD"

# 28. cache transcript fallback: promptCacheRequested=1h used when cache_creation is 0 (e.g. gateway/DeepSeek)
echo "[case] cache-tx-prompt-cache-requested"
TF_PCR=$(mktemp)
printf '{"type":"assistant","timestamp":"%s","promptCacheRequested":"1h","message":{"id":"d1","model":"deepseek-flash","usage":{"input_tokens":300,"output_tokens":100,"cache_read_input_tokens":120000,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0}}}}\n' "$NOW" > "$TF_PCR"
TF_PCR_N=$(to_node_path "$TF_PCR")
run_env ctxpcr "CCSL_ORDER=cache" "$(printf '{"transcript_path":"%s"}' "$TF_PCR_N")"
assert_exit0 ctxpcr
assert_has   ctxpcr "(1h)"
assert_lacks ctxpcr "(5m)"

# 29. cache transcript fallback: explicit ephemeral_5m beats promptCacheRequested=1h (gateway downgrade)
echo "[case] cache-tx-e5m-beats-requested"
TF_DOWN=$(mktemp)
printf '{"type":"assistant","timestamp":"%s","promptCacheRequested":"1h","message":{"id":"g1","model":"claude-opus-5-5","usage":{"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":500}}}}\n' "$NOW" > "$TF_DOWN"
TF_DOWN_N=$(to_node_path "$TF_DOWN")
run_env ctxdown "CCSL_ORDER=cache" "$(printf '{"transcript_path":"%s"}' "$TF_DOWN_N")"
assert_exit0 ctxdown
assert_has   ctxdown "(5m)"
assert_lacks ctxdown "(1h)"

# 30. cache transcript fallback: ignores <synthetic>, isApiErrorMessage, and isSidechain rows
echo "[case] cache-tx-ignores-synthetic-error-sidechain"
TF_SYNTH=$(mktemp)
printf '{"type":"assistant","timestamp":"2000-01-01T00:00:00.000Z","message":{"id":"r1","model":"claude-opus-5-5","usage":{"cache_creation":{"ephemeral_1h_input_tokens":500}}}}\n{"type":"assistant","timestamp":"%s","message":{"id":"s1","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n{"type":"assistant","timestamp":"%s","isApiErrorMessage":true,"message":{"id":"e1","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":10}}}}\n{"type":"assistant","timestamp":"%s","isSidechain":true,"message":{"id":"sc1","model":"claude-haiku-5-5","usage":{"cache_creation":{"ephemeral_5m_input_tokens":200}}}}\n' "$NOW" "$NOW" "$NOW" > "$TF_SYNTH"
TF_SYNTH_N=$(to_node_path "$TF_SYNTH")
run_env ctxsynth "CCSL_ORDER=cache" "$(printf '{"transcript_path":"%s"}' "$TF_SYNTH_N")"
assert_exit0 ctxsynth
assert_has   ctxsynth "COLD"
assert_has   ctxsynth "(1h)"
assert_lacks ctxsynth "(5m)"

# 31. cache transcript fallback: timestamp prefers api-request start, then first block of message.id
echo "[case] cache-tx-timestamp-request-and-first-block"
TS_OLD=$("$NODE" -e 'process.stdout.write(new Date(Date.now() - 310000).toISOString())')
TS_NEW=$("$NODE" -e 'process.stdout.write(new Date(Date.now() - 10000).toISOString())')
TF_REQTS=$(mktemp)
printf '{"type":"api-request","id":"req1","timestamp":"%s"}\n{"type":"assistant","requestRef":"req1","timestamp":"%s","message":{"id":"m1","model":"claude-opus-5-5","usage":{"cache_creation":{"ephemeral_5m_input_tokens":500}}}}\n' "$TS_OLD" "$TS_NEW" > "$TF_REQTS"
TF_REQTS_N=$(to_node_path "$TF_REQTS")
run_env ctxreq "CCSL_ORDER=cache" "$(printf '{"transcript_path":"%s"}' "$TF_REQTS_N")"
assert_exit0 ctxreq
assert_has   ctxreq "COLD"
assert_has   ctxreq "(5m)"

TF_MULTI=$(mktemp)
printf '{"type":"assistant","timestamp":"%s","message":{"id":"mb1","model":"claude-opus-5-5","usage":{"cache_creation":{"ephemeral_5m_input_tokens":500}}}}\n{"type":"assistant","timestamp":"%s","message":{"id":"mb1","model":"claude-opus-5-5","usage":{"cache_creation":{"ephemeral_5m_input_tokens":500}}}}\n' "$TS_OLD" "$TS_NEW" > "$TF_MULTI"
TF_MULTI_N=$(to_node_path "$TF_MULTI")
run_env ctxmulti "CCSL_ORDER=cache" "$(printf '{"transcript_path":"%s"}' "$TF_MULTI_N")"
assert_exit0 ctxmulti
assert_has   ctxmulti "COLD"
assert_has   ctxmulti "(5m)"

# 32. cache transcript fallback: large trailing user row (>320KB) expands tail read and still finds assistant row
echo "[case] cache-tx-large-tail"
TF_BIG=$(mktemp)
TF_BIG_N=$(to_node_path "$TF_BIG")
"$NODE" -e '
const fs = require("fs");
const now = new Date().toISOString();
const asst = JSON.stringify({ type: "assistant", timestamp: now, message: { id: "big1", model: "claude-opus-5-5", usage: { cache_creation: { ephemeral_1h_input_tokens: 500 } } } });
const huge = JSON.stringify({ type: "user", timestamp: now, data: "x".repeat(450000) });
fs.writeFileSync(process.argv[1], asst + "\n" + huge + "\n");
' "$TF_BIG_N"
run_env ctxbig "CCSL_ORDER=cache" "$(printf '{"transcript_path":"%s"}' "$TF_BIG_N")"
assert_exit0 ctxbig
assert_has   ctxbig "cache"
assert_has   ctxbig "(1h)"
assert_lacks ctxbig "COLD"

# 33. cache transcript fallback: latest real API row with zero cache tokens hides cache segment
echo "[case] cache-tx-zero-cache-real"
TF_NOCACHE=$(mktemp)
printf '{"type":"assistant","timestamp":"%s","message":{"id":"nc1","model":"deepseek-flash","usage":{"input_tokens":30000,"output_tokens":50,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$NOW" > "$TF_NOCACHE"
TF_NOCACHE_N=$(to_node_path "$TF_NOCACHE")
run_env ctxnc "CCSL_ORDER=model,cache" "$(printf '{"model":{"display_name":"Opus"},"transcript_path":"%s"}' "$TF_NOCACHE_N")"
assert_exit0 ctxnc
assert_lacks ctxnc "cache"

# ---- cleanup ----
rm -rf "$GITDIR" "$CLEANDIR" "$TF_1H" "$TF_COLD" "$FAKE_HOME" "$PROJDIR" "$EMPTY_HOME" \
  "$TF_HIT" "$TF_PCR" "$TF_DOWN" "$TF_SYNTH" "$TF_REQTS" "$TF_MULTI" "$TF_BIG" "$TF_NOCACHE"

echo
printf 'pass=%d fail=%d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
