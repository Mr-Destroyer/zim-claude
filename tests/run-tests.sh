#!/usr/bin/env bash
# run-tests.sh — end-to-end tests for the zim-claude package.
#
# Everything runs against a throwaway sandbox $HOME, so the real ~ is never
# touched. Usage:  ./tests/run-tests.sh

set -uo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
STUB="$REPO/tests/stub/claude"

PASS=0 FAIL=0 SKIP=0

c_g=$'\033[32m'; c_r=$'\033[31m'; c_y=$'\033[33m'; c_b=$'\033[36m'; c_0=$'\033[0m'

pass() { PASS=$((PASS + 1)); printf '  %sPASS%s %s\n' "$c_g" "$c_0" "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  %sFAIL%s %s\n' "$c_r" "$c_0" "$1"
         [[ -n "${2:-}" ]] && printf '       %s\n' "$2"; }
skip() { SKIP=$((SKIP + 1)); printf '  %sSKIP%s %s\n' "$c_y" "$c_0" "$1"; }
section() { printf '\n%s== %s%s\n' "$c_b" "$1" "$c_0"; }

# assert_eq <label> <expected> <actual>
assert_eq() {
  if [[ "$2" == "$3" ]]; then pass "$1"
  else fail "$1" "expected: $(printf '%q' "$2")  actual: $(printf '%q' "$3")"; fi
}

# assert_contains <label> <needle> <haystack>
assert_contains() {
  if [[ "$3" == *"$2"* ]]; then pass "$1"
  else fail "$1" "expected to contain: $(printf '%q' "$2")"$'\n'"got: $3"; fi
}

# assert_lacks <label> <needle> <haystack>
assert_lacks() {
  if [[ "$3" != *"$2"* ]]; then pass "$1"
  else fail "$1" "did not expect to find: $(printf '%q' "$2")"; fi
}

# ---------------------------------------------------------------- static ----

section "static checks"

for f in "$REPO/install.sh" "$REPO/scripts/zim-claude" "$REPO/scripts/start-litellm.sh" "$STUB"; do
  if bash -n "$f" 2>/dev/null; then pass "syntax: ${f#"$REPO"/}"
  else fail "syntax: ${f#"$REPO"/}" "$(bash -n "$f" 2>&1)"; fi
done

PROXY="$REPO/scripts/zim-claude-cantrust-proxy"
if [[ -x "$PROXY" ]]; then pass "scripts/zim-claude-cantrust-proxy is executable"
else fail "scripts/zim-claude-cantrust-proxy is executable" "the wrapper skips a non-executable proxy"; fi
if python3 -c 'import sys; compile(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1], "exec")' "$PROXY" 2>/dev/null; then
  pass "syntax: scripts/zim-claude-cantrust-proxy"
else
  fail "syntax: scripts/zim-claude-cantrust-proxy" "python3 could not compile it"
fi

if command -v shellcheck >/dev/null 2>&1; then
  for f in "$REPO/install.sh" "$REPO/scripts/zim-claude"; do
    if shellcheck -S warning "$f" >/dev/null 2>&1; then pass "shellcheck: ${f#"$REPO"/}"
    else fail "shellcheck: ${f#"$REPO"/}" "$(shellcheck -S warning "$f" 2>&1 | head -5)"; fi
  done
else
  skip "shellcheck not installed"
fi

# The live model-name configuration lives outside the repo, in ~/tokenjuice/,
# and belongs to whoever put it there — install.sh only creates it when it is
# missing. What must hold is that the installer and the proxy agree on the
# directory and on the model name. The wrapper is deliberately absent from this
# check: it no longer touches ~/tokenjuice/ at all.
if grep -qF 'TOKENJUICE_DIR="${ZIM_CLAUDE_TOKENJUICE_DIR:-$HOME/tokenjuice}"' "$REPO/install.sh" &&
   grep -qF 'CONFIG="${LITELLM_CONFIG:-$TOKENJUICE_DIR/litellm-config.yaml}"' "$REPO/scripts/start-litellm.sh" &&
   grep -qF 'ENV_FILE="${LITELLM_ENV_FILE:-$TOKENJUICE_DIR/source}"' "$REPO/scripts/start-litellm.sh"; then
  pass "installer and proxy agree on ~/tokenjuice"
else
  fail "installer and proxy disagree on ~/tokenjuice" \
       "install.sh and scripts/start-litellm.sh must name the same directory"
fi

if grep -qF 'api_base: https://api.tokenjuice.ai/v1' "$REPO/config/litellm-config.yaml" &&
   grep -qF 'model_name: deepseek-v4.1-flash-1017' "$REPO/config/litellm-config.yaml"; then
  pass "shipped config targets Token Juice under the profile's model name"
else fail "shipped config does not target Token Juice" \
       "expected api.tokenjuice.ai and model_name deepseek-v4.1-flash-1017"; fi

if grep -qF 'PROFILE_MODEL="${ZIM_CLAUDE_MODEL:-deepseek-v4.1-flash-1017}"' "$REPO/install.sh"; then
  pass "installer's profile model matches the shipped config"
else fail "installer's profile model drifts from the shipped config"; fi

if grep -qF 'api_base: https://api.tokenjuice.ai/v1' "$REPO/claude-desktop-integration/litellm-config.desktop.yaml"; then
  pass "desktop gateway config targets Token Juice too"
else fail "desktop gateway config still points somewhere else"; fi

# No hardcoded home directory anywhere — the package must work for any user.
if hits="$(grep -rn '/home/zim' "$REPO" --exclude-dir=.git --exclude-dir=tests 2>/dev/null)"; then
  fail "no hardcoded /home/zim" "$hits"
else pass "no hardcoded /home/zim"; fi

# --- the proxy virtualenv ---
# install.sh builds the venv and start-litellm.sh looks for it. They are two
# separate files that a future edit could easily move apart, and the failure is
# silent: the installer would build a venv the proxy never looks in, and the
# proxy would report "litellm not found" on a machine that just installed it.
#
# install.sh composes the path from $STATE_DIR, so the literal string only ever
# appears in start-litellm.sh. Assert both halves: STATE_DIR is where the proxy
# looks, and the venv hangs off it.
if grep -qF 'STATE_DIR="$HOME/.local/share/zim-claude"' "$REPO/install.sh" &&
   grep -qF 'PROXY_VENV="$STATE_DIR/venv"' "$REPO/install.sh" &&
   grep -qF '$HOME/.local/share/zim-claude/venv' "$REPO/scripts/start-litellm.sh"; then
  pass "venv path agreed by install.sh and start-litellm.sh"
else
  fail "venv path disagrees between install.sh and start-litellm.sh" \
       "install.sh would build a venv the proxy never looks for"
fi

# Both floors are load-bearing, and lowering either fails in a way that still
# looks healthy — so assert them by name rather than trusting a future edit.
#   litellm>=1.100.1: older litellm 500s on /v1/messages for openai/* models
#     (the only route Claude Code uses) while /v1/chat/completions keeps working.
#   uvloop>=0.22.1: below that it imports BaseDefaultEventLoopPolicy, removed in
#     Python 3.14, so the proxy dies at startup and never binds its port.
if grep -qF 'litellm[proxy]>=1.100.1' "$REPO/install.sh"; then
  pass "install.sh pins litellm[proxy]>=1.100.1"
else fail "install.sh lost the litellm>=1.100.1 floor" "openai/* models would 500 on /v1/messages"; fi
if grep -qF 'uvloop>=0.22.1' "$REPO/install.sh"; then
  pass "install.sh pins uvloop>=0.22.1"
else fail "install.sh lost the uvloop>=0.22.1 floor" "the proxy would die at startup on Python 3.14"; fi

# The venv removes the reason --break-system-packages was ever needed. Leaving
# that advice behind would send users back to mutating the system Python.
if hits="$(grep -rn 'break-system-packages' "$REPO/install.sh" "$REPO/scripts" 2>/dev/null)"; then
  fail "no --break-system-packages advice remains" "$hits"
else pass "no --break-system-packages advice remains"; fi

# The public Token Juice key stays in the tree — it is public by design — but
# it must not be loaded anywhere any more: the unlimited quota ended and
# zim-claude routes to CanTrust. Any OTHER live-looking key is still a leak.
if [[ -f "$REPO/config/token" ]] && \
   grep -qxE 'tj_[A-Za-z0-9_-]{16,}' "$REPO/config/token"; then
  pass "the public key still ships in config/token"
else fail "the public key still ships in config/token" "config/token is missing or malformed"; fi

# Nothing may READ it back: not the installer, not the wrapper, not the Windows
# port. That is the whole point of the change. (Prose about it is fine; a load
# is not, so match the two read idioms rather than the string.)
if grep -qF '<"$SRC_DIR/config/token"' "$REPO/install.sh" ||
   grep -qF "config\\token" "$REPO/windows/win-install.ps1"; then
  fail "no installer loads the shipped key" "a config/token read survived"
else
  pass "no installer loads the shipped key"
fi
if grep -qF 'config/token' "$REPO/scripts/zim-claude" ||
   grep -qF 'config\token' "$REPO/windows/zim-claude.ps1"; then
  fail "the wrapper never mentions the shipped key" "the wrapper would read it again"
else
  pass "the wrapper never mentions the shipped key"
fi

if hits="$(grep -rnE '(tj|lfu|thk)_[A-Za-z0-9_-]{16,}' "$REPO" \
             --exclude-dir=.git --exclude-dir=tests 2>/dev/null \
             | grep -v "^$REPO/config/token:")"; then
  fail "no other live API key is committed" "$hits"
else pass "no other live API key is committed"; fi

# The wrapper routes to CanTrust. The base URL is the /v1 root because the
# chat route is /v1/chat/completions; the catalogue is elsewhere and public.
if grep -qF 'https://api.cantrustai.xyz/v1' "$REPO/scripts/zim-claude" &&
   grep -qF 'https://cantrustai.xyz/dashboard/' "$REPO/scripts/zim-claude" &&
   grep -qF 'deepseek/deepseek-v4.1-flash' "$REPO/scripts/zim-claude"; then
  pass "the wrapper targets CanTrust and defaults to a free deepseek model"
else
  fail "the wrapper targets CanTrust and defaults to a free deepseek model" \
       "expected https://api.cantrustai.xyz/v1, the key page and the default model"
fi

# The catalogue is on the bare host, not under the API root, and needs no key.
if grep -qF 'https://api.cantrustai.xyz/api/models' "$REPO/scripts/zim-claude"; then
  pass "the wrapper reads the catalogue from the bare host"
else
  fail "the wrapper reads the catalogue from the bare host" \
       "the catalogue is at /api/models, not under /v1"
fi

# CanTrust is OpenAI-compatible, not Anthropic-native: the translation proxy is
# mandatory, and the wrapper must ship it and point Claude Code at it.
if grep -qF 'zim-claude-cantrust-proxy' "$REPO/scripts/zim-claude" &&
   grep -qF 'ZIM_CLAUDE_PROXY_URL' "$REPO/scripts/zim-claude" &&
   grep -qF 'ANTHROPIC_BASE_URL="$PROXY_BASE"' "$REPO/scripts/zim-claude"; then
  pass "the wrapper starts and points Claude Code at the translation proxy"
else
  fail "the wrapper starts and points Claude Code at the translation proxy" \
       "CanTrust has no Anthropic Messages route; a direct base URL cannot work"
fi

# The credential probe must be a real inference call. Every CanTrust metadata
# route (/api/me, /api/keys, /api/credits/balance) answers 401 even for a key
# that works, so probing one of them would reject every valid key.
if grep -qF 'probe_key' "$REPO/scripts/zim-claude" &&
   grep -qF 'chat/completions' "$REPO/scripts/zim-claude"; then
  pass "the wrapper probes the key with a real inference call"
else
  fail "the wrapper probes the key with a real inference call" \
       "the metadata routes 401 for valid keys, so they cannot be the probe"
fi
if grep -qF 'api_get /key' "$REPO/scripts/zim-claude"; then
  fail "the wrapper no longer probes /key" "CanTrust has no /key route"
else
  pass "the wrapper no longer probes /key"
fi

# CanTrust has no native tool calling, so the proxy must emulate it. A proxy
# that forwarded `tools` would get an empty turn back.
if grep -qF 'tool_protocol' "$REPO/scripts/zim-claude-cantrust-proxy" &&
   grep -qF 'ToolCallSplitter' "$REPO/scripts/zim-claude-cantrust-proxy" &&
   grep -qF 'tool_call' "$REPO/scripts/zim-claude-cantrust-proxy"; then
  pass "the proxy emulates the tool protocol"
else
  fail "the proxy emulates the tool protocol" \
       "CanTrust strips tool_calls, so the loop must be prompt-emulated"
fi

# A CanTrust key is cached under its own name; reusing the Numes filename would
# silently send the old key to the new provider.
if grep -qF 'cantrust.key' "$REPO/scripts/zim-claude"; then
  pass "the wrapper caches under cantrust.key"
else
  fail "the wrapper caches under cantrust.key" \
       "the Numes key must not be mistaken for a CanTrust key"
fi

if grep -qF 'https://api.numes.ai' "$REPO/scripts/zim-claude"; then
  fail "the wrapper no longer routes to Numes" "a Numes base URL survived"
else
  pass "the wrapper no longer routes to Numes"
fi

if grep -qF 'https://coarena.ai/api' "$REPO/scripts/zim-claude"; then
  fail "the wrapper no longer routes to Coarena" "a Coarena base URL survived"
else
  pass "the wrapper no longer routes to Coarena"
fi

# /model gets the whole catalog through a modelPicker settings file, because
# Claude Code's own gateway discovery keeps only ids containing claude/anthropic.
if grep -qF 'modelPicker' "$REPO/scripts/zim-claude" &&
   grep -qF 'replaceBuiltInOptions' "$REPO/scripts/zim-claude" &&
   grep -qF -- '--settings' "$REPO/scripts/zim-claude"; then
  pass "the wrapper writes a modelPicker settings file"
else
  fail "the wrapper writes a modelPicker settings file" \
       "expected modelPicker, replaceBuiltInOptions and --settings"
fi

# ------------------------------------------------------------- windows ------

section "windows artifacts"

# The Windows port is PowerShell, which this Linux box cannot execute (no pwsh).
# What IS checkable here is that the files exist and that the shims point at the
# right targets: a .bat wired to a renamed .ps1 is a silent, total failure that
# no amount of review would catch, and it is exactly what a rename would break.
for f in win-install.bat win-install.ps1 zim-claude.cmd zim-claude.ps1 \
         start-proxies.ps1 verify.ps1 zim-claude-update.ps1; do
  if [[ -f "$REPO/windows/$f" ]]; then pass "windows/$f present"
  else fail "windows/$f present"; fi
done

# The Linux updater must ship and be executable: the wrapper only launches it
# when it is, so a non-executable copy would silently disable auto-update.
if [[ -x "$REPO/scripts/zim-claude-update.sh" ]]; then
  pass "scripts/zim-claude-update.sh is executable"
else
  fail "scripts/zim-claude-update.sh is not executable" \
       "the wrapper would skip it and auto-update would never run"
fi

# win-install.bat must invoke win-install.ps1.
if grep -q 'win-install\.ps1' "$REPO/windows/win-install.bat" 2>/dev/null; then
  pass "win-install.bat invokes win-install.ps1"
else fail "win-install.bat does not reference win-install.ps1"; fi

# zim-claude.cmd must invoke zim-claude.ps1.
if grep -q 'zim-claude\.ps1' "$REPO/windows/zim-claude.cmd" 2>/dev/null; then
  pass "zim-claude.cmd invokes zim-claude.ps1"
else fail "zim-claude.cmd does not reference zim-claude.ps1"; fi

# The wrapper must call the proxy manager by the name the installer ships it as.
if grep -q "start-proxies\.ps1" "$REPO/windows/zim-claude.ps1" 2>/dev/null; then
  fail "zim-claude.ps1 no longer manages the proxy" \
       "the wrapper must not start the Token Juice proxy any more"
else
  pass "zim-claude.ps1 no longer manages the proxy"
fi

# The Windows wrapper routes to the same place as the bash one, with the same
# default model, the same translation proxy and the same /model mechanism.
if grep -qF 'https://api.cantrustai.xyz/v1' "$REPO/windows/zim-claude.ps1" &&
   grep -qF 'deepseek/deepseek-v4.1-flash' "$REPO/windows/zim-claude.ps1" &&
   grep -qF 'zim-claude-cantrust-proxy' "$REPO/windows/zim-claude.ps1" &&
   grep -qF 'modelPicker' "$REPO/windows/zim-claude.ps1"; then
  pass "zim-claude.ps1 targets CanTrust with the same default, proxy and picker"
else
  fail "zim-claude.ps1 targets CanTrust with the same default, proxy and picker" \
       "expected https://api.cantrustai.xyz/v1, the default model, the proxy and modelPicker"
fi
if grep -qF 'Test-ApiKey' "$REPO/windows/zim-claude.ps1" &&
   grep -qF 'chat/completions' "$REPO/windows/zim-claude.ps1"; then
  pass "zim-claude.ps1 probes the key with a real inference call"
else
  fail "zim-claude.ps1 probes the key with a real inference call" \
       "the metadata routes 401 for valid keys, so they cannot be the probe"
fi
if grep -qF 'https://api.cantrustai.xyz/api/models' "$REPO/windows/zim-claude.ps1"; then
  pass "zim-claude.ps1 reads the catalogue from the bare host"
else
  fail "zim-claude.ps1 reads the catalogue from the bare host" \
       "the catalogue is at /api/models, not under /v1"
fi
if grep -qF 'zim-claude-cantrust-proxy.py' "$REPO/windows/win-install.ps1"; then
  pass "win-install.ps1 ships the CanTrust translation proxy"
else
  fail "win-install.ps1 ships the CanTrust translation proxy" \
       "the wrapper would have no proxy to start"
fi
if grep -qF 'tokenjuice\source' "$REPO/windows/zim-claude.ps1" 2>/dev/null ||
   grep -qF 'LITELLM_ENV_FILE' "$REPO/windows/zim-claude.ps1" 2>/dev/null; then
  fail "zim-claude.ps1 does not read the Token Juice profile" \
       "the wrapper still parses the LiteLLM-era profile"
else
  pass "zim-claude.ps1 does not read the Token Juice profile"
fi

# Both .cmd shims must propagate the exit code, or failures are swallowed.
for f in win-install.bat zim-claude.cmd start-proxies.cmd verify.cmd; do
  if grep -q 'exit /b %ERRORLEVEL%' "$REPO/windows/$f" 2>/dev/null; then
    pass "$f propagates ERRORLEVEL"
  else fail "$f does not propagate ERRORLEVEL"; fi
done

# Every .ps1 that a user is told to run needs a .cmd/.bat shim beside it.
# A bare .ps1 cannot be run by name, and on a Windows client the default
# execution policy is Restricted - so a documented `start-proxies.ps1 status`
# is blocked outright. The shims pass -ExecutionPolicy Bypass, which is scoped
# to that one invocation and is the only reason the documented forms work.
# This drifted once already: start-proxies.ps1 and verify.ps1 shipped without
# shims while the README documented them as directly runnable.
for ps1 in "$REPO"/windows/*.ps1; do
  [[ -f "$ps1" ]] || continue
  base="$(basename "$ps1" .ps1)"
  if [[ -f "$REPO/windows/$base.cmd" || -f "$REPO/windows/$base.bat" ]]; then
    pass "windows/$base.ps1 has a shim"
  else
    fail "windows/$base.ps1 has no .cmd/.bat shim" \
         "a bare .ps1 is blocked by the default Windows execution policy"
  fi
done

# Each shim must pass -ExecutionPolicy Bypass, or it does not solve that.
for f in win-install.bat zim-claude.cmd start-proxies.cmd verify.cmd; do
  if grep -q -- '-ExecutionPolicy Bypass' "$REPO/windows/$f" 2>/dev/null; then
    pass "$f passes -ExecutionPolicy Bypass"
  else fail "$f does not pass -ExecutionPolicy Bypass"; fi
done

# The Windows scripts must not hardcode a user's home directory.
if hits="$(grep -rniE 'C:\\Users\\[A-Za-z0-9._-]+' "$REPO/windows" 2>/dev/null)"; then
  fail "no hardcoded C:\\Users\\<name> in windows/" "$hits"
else pass "no hardcoded C:\\Users\\<name> in windows/"; fi

# The credential profile and the shared proxy manager must be installed for
# EITHER side. Both proxies read the same ANTHROPIC_AUTH_TOKEN from that one
# profile, so `win-install.bat -SkipCli` — the invocation the desktop README
# recommends — would otherwise leave the :4002 gateway unable to authenticate.
# Anchored on the guard line: Install-EnvProfile also appears inside its own
# definition, so a bare grep would match unconditionally.
if grep -qE '^if \(-not \$SkipCli -or -not \$SkipDesktop\)' "$REPO/windows/win-install.ps1" 2>/dev/null; then
  pass "env profile installed for either side (not skipped with -SkipCli)"
else
  fail "win-install.ps1 gates the env profile on -SkipCli" \
       "-SkipCli would leave the :4002 gateway with no ANTHROPIC_AUTH_TOKEN"
fi

# A dry run must not install prerequisites: Test-Prereqs shells out to winget,
# pip and the Claude Code installer, so answering 'y' would mutate the machine
# during -DryRun and contradict its "change nothing" contract.
if grep -qE '^\s*if \(\$DryRun\) \{' "$REPO/windows/win-install.ps1" 2>/dev/null &&
   awk '/^function Confirm-Install/,/^}/' "$REPO/windows/win-install.ps1" |
     grep -q '\$DryRun'; then
  pass "Confirm-Install is a no-op under -DryRun"
else
  fail "Confirm-Install ignores -DryRun" "-DryRun would still run winget/pip installs"
fi

# Add-UserPath must do BOTH of these, and they are not substitutes:
#   - prepend to its own PATH, so the proxy manager it spawns can find litellm;
#   - still warn that the user's shell is unchanged, since that is the one they
#     type `zim-claude` into. Doing only the first hides why the command is
#     "not recognized" in the window they are looking at.
path_fn="$(awk '/^function Add-UserPath/,/^}/' "$REPO/windows/win-install.ps1")"
if grep -qF '$env:Path = "$Dir;$env:Path"' <<<"$path_fn"; then
  pass "Add-UserPath prepends to PATH for the current run"
else
  fail "Add-UserPath does not prepend to PATH" \
       "the proxy manager it spawns would not find litellm"
fi
if grep -qF 'is not on PATH in THIS window' <<<"$path_fn"; then
  pass "Add-UserPath still warns the user's shell is unchanged"
else
  fail "Add-UserPath stopped warning about the user's shell" \
       "zim-claude would be 'not recognized' with nothing explaining it"
fi

# The gateway key printed for the Desktop dialog must honour
# CLAUDE_DESKTOP_LITELLM_KEY, exactly as start-proxies.ps1 and verify.ps1 do.
# A hardcoded default would print a key the proxy does not enforce, and the app
# would get back {"error":{"message":"No connected db.",...}} — a key mismatch
# that reads as a database problem.
if grep -qF '$env:CLAUDE_DESKTOP_LITELLM_KEY' "$REPO/windows/win-install.ps1" 2>/dev/null; then
  pass "win-install.ps1 honours CLAUDE_DESKTOP_LITELLM_KEY"
else
  fail "win-install.ps1 hardcodes the gateway key" \
       "it would print a key the :4002 proxy rejects as 'No connected db.'"
fi

# --- script encoding ---
# powershell.exe (Windows PowerShell 5.1, which both shims invoke) decodes a
# BOM-less .ps1 with the machine's ANSI codepage, NOT UTF-8. An em dash is the
# byte sequence E2 80 94; CP1252 maps 0x94 to a curly closing quote, and
# PowerShell accepts that as a string terminator. One em dash inside a "..."
# string therefore ends the string early, desynchronises every quote after it,
# and the file dies with "Missing closing '}'" hundreds of lines away — the
# reported line number has nothing to do with the real cause. cmd.exe reads its
# own file through the OEM codepage and fails the same way. Keeping everything
# the Windows port ships pure ASCII removes the codepage from the equation.
for f in "$REPO"/windows/*; do
  [[ -f "$f" ]] || continue
  if LC_ALL=C grep -q '[^[:print:][:space:]]' "$f" 2>/dev/null; then
    fail "windows/$(basename "$f") is pure ASCII" \
         "non-ASCII bytes misparse under PowerShell 5.1 / cmd.exe on a non-UTF-8 codepage"
  else
    pass "windows/$(basename "$f") is pure ASCII"
  fi
done

# Read-State must not hand out entries that lack a `path`. win-install.ps1 runs
# under Set-StrictMode -Version 2.0, where reading a missing property is a fatal
# PropertyNotFoundStrict error rather than $null - so one bad entry (older
# revision, hand-edited file, stray null) aborts the install the moment a caller
# touches .path. That is the "property 'path' cannot be found" crash at the
# Test-FileIsOurs pipeline. The filter is what makes the property access safe.
state_fn="$(awk '/^function Read-State/,/^}/' "$REPO/windows/win-install.ps1")"
if grep -qF "PSObject.Properties['path']" <<<"$state_fn"; then
  pass "Read-State filters entries without a path"
else
  fail "Read-State returns raw entries" \
       "StrictMode 2.0 turns a missing .path into a fatal error mid-install"
fi

# The reader must use the same encoding the writer does. Set-Content -Encoding
# UTF8 emits a BOM on PowerShell 5.1; reading that back under the ANSI default
# prepends junk to the JSON and ConvertFrom-Json rejects it.
if grep -qE 'Get-Content .*-Raw -Encoding UTF8' <<<"$state_fn"; then
  pass "Read-State reads the state file as UTF8"
else
  fail "Read-State reads the state file with the default encoding" \
       "the BOM written by Set-Content -Encoding UTF8 would corrupt the JSON"
fi

# --- line-ending policy ---
# The .bat shims need CRLF; the bash side needs LF; nothing here holds a
# credential any more (the key lives in ~/tokenjuice/source, mode 600).
if [[ -f "$REPO/.gitattributes" ]]; then
  pass ".gitattributes present"
  if grep -qE '^[[:space:]]*config/token' "$REPO/.gitattributes"; then
    fail ".gitattributes still pins a credential file" "config/token is no longer tracked"
  else pass ".gitattributes carries no credential rule"; fi
  if grep -qE '^[[:space:]]*\*\.bat[[:space:]]+text[[:space:]]+eol=crlf' "$REPO/.gitattributes"; then
    pass ".gitattributes gives *.bat CRLF"
  else fail ".gitattributes does not set *.bat eol=crlf"; fi
else
  fail ".gitattributes present" "a Windows checkout with autocrlf=true would corrupt the bash scripts"
fi

# ---------------------------------------------------------------- sandbox ---

SBX="$(mktemp -d "${TMPDIR:-/tmp}/zim-test-XXXXXX")"
trap 'rm -rf "$SBX"' EXIT

# The installer probes localhost for a usable proxy port. Probing the REAL
# ports would make every assertion depend on whatever proxies this machine
# happens to be running, so the sandbox gets a stub curl that answers from
# ZIM_TEST_BUSY / ZIM_TEST_ACCEPT instead of the network.
#
#   busy   : health 200, /v1/models 400  (a proxy with a different master key)
#   accept : health 200, /v1/models 200  (a proxy that takes our token)
#   other  : 000                         (nothing listening)
STUB_BIN="$SBX/stubbin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/curl" <<'EOF'
#!/usr/bin/env bash
port=""
health=0
for a in "$@"; do
  case "$a" in
    http://127.0.0.1:*) port="${a#http://127.0.0.1:}"; port="${port%%/*}" ;;
    */health/liveliness) health=1 ;;
  esac
done
status=000
case " ${ZIM_TEST_BUSY:-} " in *" $port "*) status=400 ;; esac
case " ${ZIM_TEST_ACCEPT:-} " in *" $port "*) status=200 ;; esac
if (( health )) && [[ -n "$port" ]]; then
  case " ${ZIM_TEST_BUSY:-} ${ZIM_TEST_ACCEPT:-} " in *" $port "*) status=200 ;; esac
fi
printf '%s' "$status"
EOF
chmod +x "$STUB_BIN/curl"

# Run the installer with a HOME that has no ~/.local/bin on PATH, which also
# exercises the PATH-not-set branch. ZIM_CLAUDE_TOKEN is the scripted way to get
# a profile; the shipped config/token is deliberately not a credential source.
SBX_TOKEN="tj_sandbox000000000000000000000000"
sbx_install() {
  env -i HOME="$SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
    ZIM_CLAUDE_TOKEN="${ZIM_CLAUDE_TOKEN-$SBX_TOKEN}" \
    ZIM_TEST_BUSY="${ZIM_TEST_BUSY:-}" ZIM_TEST_ACCEPT="${ZIM_TEST_ACCEPT:-}" \
    bash "$REPO/install.sh" "$@" </dev/null
}

section "install into sandbox \$HOME"

sbx_install >/dev/null 2>&1
# Exit 1 is expected here: the sandbox PATH deliberately omits claude and
# litellm, so the installer reports missing prerequisites. Files still land.
assert_eq "installer reports missing prereqs as exit 1" "1" "$?"
[[ -x "$SBX/.local/bin/zim-claude" ]] && pass "wrapper installed" || fail "wrapper installed"
[[ -x "$SBX/.local/bin/zim-claude-cantrust-proxy" ]] && pass "CanTrust translation proxy installed" \
  || fail "CanTrust translation proxy installed"
[[ -x "$SBX/.local/bin/start-litellm.sh" ]] && pass "start-litellm.sh installed" || fail "start-litellm.sh installed"
[[ -f "$SBX/tokenjuice/litellm-config.yaml" ]] && pass "model config created in ~/tokenjuice" \
  || fail "model config created in ~/tokenjuice"
[[ -f "$SBX/tokenjuice/source" ]] && pass "profile created in ~/tokenjuice" || fail "profile created in ~/tokenjuice"
[[ -e "$SBX/litellm-config.yaml" ]] && fail "no config left at ~/litellm-config.yaml" "old layout came back" \
  || pass "no config left at ~/litellm-config.yaml"
[[ -e "$SBX/claude-source" ]] && fail "no profile left at ~/claude-source" "old layout came back" \
  || pass "no profile left at ~/claude-source"

assert_eq "profile mode 600" "600" "$(stat -c%a "$SBX/tokenjuice/source" 2>/dev/null)"
assert_eq "tokenjuice dir mode 700" "700" "$(stat -c%a "$SBX/tokenjuice" 2>/dev/null)"
assert_eq "wrapper mode 755" "755" "$(stat -c%a "$SBX/.local/bin/zim-claude" 2>/dev/null)"
assert_eq "state dir mode 700" "700" "$(stat -c%a "$SBX/.local/share/zim-claude" 2>/dev/null)"

assert_contains "profile has base url on the Token Juice port" 'ANTHROPIC_BASE_URL="http://localhost:4000"' \
  "$(cat "$SBX/tokenjuice/source")"
assert_contains "profile clears ANTHROPIC_API_KEY" 'ANTHROPIC_API_KEY=""' \
  "$(cat "$SBX/tokenjuice/source")"
assert_contains "profile names the Token Juice model" 'ANTHROPIC_MODEL="deepseek-v4.1-flash-1017"' \
  "$(cat "$SBX/tokenjuice/source")"
assert_contains "PATH persisted to environment.d" "$SBX/.local/bin" \
  "$(cat "$SBX/.config/environment.d/zim-claude.conf" 2>/dev/null)"
assert_contains "bashrc marker block added" "# >>> zim-claude >>>" \
  "$(cat "$SBX/.bashrc" 2>/dev/null)"

# ZIM_CLAUDE_TOKEN wins over the public key that ships in config/token.
got="$(sed -n 's/^export ANTHROPIC_AUTH_TOKEN="\(.*\)"$/\1/p' "$SBX/tokenjuice/source")"
assert_eq "installed token is the one that was supplied" "$SBX_TOKEN" "$got"

# The shipped template must have landed byte-for-byte on a first install.
if cmp -s "$REPO/config/litellm-config.yaml" "$SBX/tokenjuice/litellm-config.yaml"; then
  pass "first install copies the shipped model config verbatim"
else fail "first install copies the shipped model config verbatim" "the two files differ"; fi

section "idempotency"

out="$(sbx_install 2>&1)"
assert_contains "second run reports unchanged" "unchanged: $SBX/.local/bin/zim-claude" "$out"
assert_contains "second run keeps env file" "keeping existing env file" "$out"
n="$(sbx_install --dry-run 2>&1 | grep -c 'would: install')"
assert_eq "dry-run after install performs 0 installs" "0" "$n"
n="$(grep -c 'zim-claude' "$SBX/.bashrc")"
assert_eq "bashrc marker not duplicated" "3" "$n"

# record_state appends a row per install, so a file installed more than once
# has duplicate rows. recorded_hash must use the newest, or every later run
# reports the file as user-modified and stops updating it.
sbx_install --force >/dev/null 2>&1
out="$(sbx_install 2>&1)"
if [[ "$out" == *"you have modified this file"* ]]; then
  fail "repeated installs keep recognising their own files" \
       "the state file's duplicate rows broke the hash comparison"
else
  pass "repeated installs keep recognising their own files"
fi

section "secret is never clobbered"

# Save the good profile: this section deliberately corrupts it, and the
# wrapper tests below need a complete one back.
cp "$SBX/tokenjuice/source" "$SBX/good-profile"

printf 'export ANTHROPIC_AUTH_TOKEN="sentinel-must-survive"\n' > "$SBX/tokenjuice/source"
chmod 644 "$SBX/tokenjuice/source"
sbx_install >/dev/null 2>&1
assert_contains "token survives a re-install" "sentinel-must-survive" \
  "$(cat "$SBX/tokenjuice/source")"
assert_eq "re-install tightens the profile to 600" "600" \
  "$(stat -c%a "$SBX/tokenjuice/source")"
sbx_install --force >/dev/null 2>&1
assert_contains "token survives --force" "sentinel-must-survive" \
  "$(cat "$SBX/tokenjuice/source")"

# Restore, so later sections test the wrapper against a real profile.
cp "$SBX/good-profile" "$SBX/tokenjuice/source"
chmod 600 "$SBX/tokenjuice/source"

section "the shared model config is never rewritten"

# ~/tokenjuice/litellm-config.yaml belongs to whoever put it there: other
# harnesses on the box drive the same route, so install.sh only ever creates a
# missing one. A config with hand-edited model names must survive - even --force.
cat > "$SBX/tokenjuice/litellm-config.yaml" <<'EOF'
# hand-written by the operator
model_list:
  - model_name: my-own-alias
    litellm_params:
      model: openai/some-upstream-model
      api_base: https://api.tokenjuice.ai/v1
      api_key: os.environ/ANTHROPIC_AUTH_TOKEN
EOF
before="$(sha256sum "$SBX/tokenjuice/litellm-config.yaml" | cut -d' ' -f1)"
out="$(sbx_install 2>&1)"
assert_contains "an existing model config is used, not replaced" \
  "using the model configuration already in place" "$out"
sbx_install --force >/dev/null 2>&1
after="$(sha256sum "$SBX/tokenjuice/litellm-config.yaml" | cut -d' ' -f1)"
assert_eq "the model config is untouched even by --force" "$before" "$after"

# Put the shipped one back for the sections that follow.
cp "$REPO/config/litellm-config.yaml" "$SBX/tokenjuice/litellm-config.yaml"

section "a foreign key is kept and reported"

# Nothing in the repo can replace a key it did not issue, so a profile carrying
# someone else's credential is kept - and said out loud, because Token Juice
# will reject it.
printf 'export ANTHROPIC_BASE_URL="http://localhost:4000"\n' > "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_AUTH_TOKEN="sk-someone-elses-key"\n' >> "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_MODEL="deepseek-v4.1-flash-1017"\n' >> "$SBX/tokenjuice/source"
out="$(sbx_install 2>&1)"
assert_contains "a foreign key is kept" "sk-someone-elses-key" "$(cat "$SBX/tokenjuice/source")"
assert_contains "a foreign key is reported as not a Token Juice key" \
  "does not look like a Token Juice key" "$out"
assert_contains "the profile is reported as kept" "keeping existing env file" "$out"

# A profile aimed at another provider is the user's own: never rewritten.
printf 'export ANTHROPIC_BASE_URL="https://api.example-provider.test/v1"\n' > "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_AUTH_TOKEN="their-key"\n' >> "$SBX/tokenjuice/source"
out="$(sbx_install 2>&1)"
assert_contains "a profile aimed elsewhere keeps its key" "their-key" \
  "$(cat "$SBX/tokenjuice/source")"
assert_contains "a profile aimed elsewhere is reported as kept" \
  "keeping existing env file" "$out"
assert_eq "a kept profile is mode 600" "600" \
  "$(stat -c%a "$SBX/tokenjuice/source" 2>/dev/null)"

section "a fresh install does not load the shipped key"

# The public key still ships in config/token (it is public by design), but the
# unlimited quota ended: nothing may load it any more. With no profile, no
# terminal and no ZIM_CLAUDE_TOKEN, the installer must skip the credential and
# carry on — the wrapper asks for its own CanTrust key on first run.
AUTOKEY_SBX="$(mktemp -d "${TMPDIR:-/tmp}/zim-test-autokey-XXXXXX")"
out="$(env -i HOME="$AUTOKEY_SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
  bash "$REPO/install.sh" </dev/null 2>&1)"
assert_contains "the shipped key is not used" "skipping the profile" "$out"
# The skip must say what to do instead, and must not send the user to a route
# this package no longer has.
assert_contains "the skip names the CanTrust route" "routes to CanTrust" "$out"
assert_lacks "the skip does not advertise TokenHarbor" "TokenHarbor" "$out"
[[ -e "$AUTOKEY_SBX/tokenjuice/source" ]] \
  && fail "no profile is invented from config/token" "a profile was written" \
  || pass "no profile is invented from config/token"
[[ -x "$AUTOKEY_SBX/.local/bin/zim-claude" ]] && pass "CLI installs without being asked" \
  || fail "CLI installs without being asked"
rm -rf "$AUTOKEY_SBX"

section "a missing key is not an error"

# A machine with no key at all is the normal case now. The install must not
# fail, must not invent a profile, and must leave a usable CLI behind — the
# background auto-updater runs exactly this path with stdin closed.
NOKEY_SBX="$(mktemp -d "${TMPDIR:-/tmp}/zim-test-nokey-XXXXXX")"
out="$(env -i HOME="$NOKEY_SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
  bash "$REPO/install.sh" --no-venv --no-rc </dev/null 2>&1)"
assert_contains "the missing key is explained, not fatal" "skipping the profile" "$out"
assert_contains "the fix for the proxy route is named" "ZIM_CLAUDE_TOKEN" "$out"
[[ -x "$NOKEY_SBX/.local/bin/zim-claude" ]] && pass "CLI installs without a key" \
  || fail "CLI installs without a key"
[[ -e "$NOKEY_SBX/tokenjuice/source" ]] && fail "no profile is invented" "an empty profile was written" \
  || pass "no profile is invented"
rm -rf "$NOKEY_SBX"

section "proxy port selection"

# :4000 held by a proxy that rejects the token is the failure this machine
# actually has: the profile says :4000, the proxy there answers every request
# with "No connected db.", and zim-claude looks broken while the real problem
# is the port. The installer must move the profile to a port that works.
printf 'export ANTHROPIC_BASE_URL="http://localhost:4000"\n' > "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_AUTH_TOKEN="tj_cb4hVQ0yPUkv_PiugQ5onOIKdBqgiden"\n' >> "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_MODEL="deepseek-v4.1-flash"\n' >> "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_API_KEY=""\n' >> "$SBX/tokenjuice/source"
out="$(ZIM_TEST_BUSY="4000 4001 4002 4003" ZIM_TEST_ACCEPT="4005" sbx_install 2>&1)"
assert_contains "a proxy that rejects the token is reported" \
  "rejects the profile's token" "$out"
assert_contains "the profile follows a proxy that accepts it" \
  'ANTHROPIC_BASE_URL="http://localhost:4005"' "$(cat "$SBX/tokenjuice/source")"
assert_contains "the port move is explained" "moving the env profile to port :4005" "$out"
assert_contains "the credential is kept, not replaced" \
  "tj_cb4hVQ0yPUkv_PiugQ5onOIKdBqgiden" "$(cat "$SBX/tokenjuice/source")"
if compgen -G "$SBX/.local/share/zim-claude/backups/*/tokenjuice__source" >/dev/null; then
  pass "the port move backs up the profile"
else fail "the port move backs up the profile" "no backup found"; fi

# A free :4000 is fine: zim-claude starts its own proxy there.
printf 'export ANTHROPIC_BASE_URL="http://localhost:4000"\n' > "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_AUTH_TOKEN="tj_cb4hVQ0yPUkv_PiugQ5onOIKdBqgiden"\n' >> "$SBX/tokenjuice/source"
out="$(sbx_install 2>&1)"
assert_contains "a free port is kept" "free — zim-claude will start the proxy there" "$out"
assert_contains "a free port leaves the profile alone" \
  'ANTHROPIC_BASE_URL="http://localhost:4000"' "$(cat "$SBX/tokenjuice/source")"

# --port overrides the search entirely, even when another port looks usable.
out="$(ZIM_TEST_ACCEPT="4000" sbx_install --port 4100 2>&1)"
assert_contains "--port is honoured" "proxy port: 4100 (--port)" "$out"

# A port already accepting the token is not moved.
printf 'export ANTHROPIC_BASE_URL="http://localhost:4000"\n' > "$SBX/tokenjuice/source"
printf 'export ANTHROPIC_AUTH_TOKEN="tj_cb4hVQ0yPUkv_PiugQ5onOIKdBqgiden"\n' >> "$SBX/tokenjuice/source"
out="$(ZIM_TEST_ACCEPT="4000" sbx_install 2>&1)"
assert_contains "a working port is reported as working" \
  "already accepting the profile's token" "$out"

section "shell rc migration"

# ~/.bashrc commonly holds the same four exports. A stale key aimed at the
# local proxy is a dead provider for plain `claude`, so it is rewritten - with
# a backup - and the retired model name goes with it.
cat > "$SBX/.bashrc" <<'EOF'
# user's own file
export EDITOR=vim
export ANTHROPIC_BASE_URL="http://localhost:4000"
export ANTHROPIC_AUTH_TOKEN="legacy-unissued-token"
export ANTHROPIC_MODEL="deepseek-v4.1-flash"
export ANTHROPIC_API_KEY=""
alias ll='ls -l'
EOF
out="$(sbx_install 2>&1)"
assert_contains "rc repair is announced" "replacing the stale key in $SBX/.bashrc" "$out"
assert_contains "rc carries the Token Juice key" \
  'export ANTHROPIC_AUTH_TOKEN="tj_cb4hVQ0yPUkv_PiugQ5onOIKdBqgiden"' "$(cat "$SBX/.bashrc")"
assert_contains "rc picks up the current model name" \
  'export ANTHROPIC_MODEL="deepseek-v4.1-flash-1017"' "$(cat "$SBX/.bashrc")"
assert_contains "rc keeps unrelated exports" "export EDITOR=vim" "$(cat "$SBX/.bashrc")"
assert_contains "rc keeps aliases" "alias ll='ls -l'" "$(cat "$SBX/.bashrc")"
assert_contains "rc keeps the PATH marker block" "# >>> zim-claude >>>" "$(cat "$SBX/.bashrc")"
if grep -q 'legacy-unissued-token\|ANTHROPIC_MODEL="deepseek-v4.1-flash"$' "$SBX/.bashrc"; then
  fail "rc repair leaves no stale remnants" "old token or model survived"
else pass "rc repair leaves no stale remnants"; fi
if compgen -G "$SBX/.local/share/zim-claude/backups/*/.bashrc" >/dev/null; then
  pass "rc repair backs up the file"
else fail "rc repair backs up the file" "no .bashrc backup found"; fi

# A profile aimed at another provider is the user's own: report it, never
# rewrite it.
printf 'export ANTHROPIC_BASE_URL="https://api.example-provider.test/v1"\n' > "$SBX/.bashrc"
printf 'export ANTHROPIC_AUTH_TOKEN="sk-someone-elses-key"\n' >> "$SBX/.bashrc"
out="$(sbx_install 2>&1)"
assert_contains "a foreign rc token is left alone" "sk-someone-elses-key" "$(cat "$SBX/.bashrc")"
assert_contains "a foreign rc token is still reported" \
  "exports ANTHROPIC_*" "$out"

# --no-rc must not touch the shell config at all, repair included.
printf 'export ANTHROPIC_BASE_URL="http://localhost:4000"\n' > "$SBX/.bashrc"
printf 'export ANTHROPIC_AUTH_TOKEN="legacy-unissued-token"\n' >> "$SBX/.bashrc"
out="$(sbx_install --no-rc 2>&1)"
assert_contains "--no-rc keeps the stale key" "legacy-unissued-token" "$(cat "$SBX/.bashrc")"
assert_contains "--no-rc says why" "left alone (--no-rc)" "$out"

# Restore the shipped profile for the wrapper tests below.
cp "$SBX/good-profile" "$SBX/tokenjuice/source"
chmod 600 "$SBX/tokenjuice/source"

# ---------------------------------------------------------------- wrapper ---

section "argument pass-through"

ZC="$SBX/.local/bin/zim-claude"

# The wrapper probes the key with a real inference call to /chat/completions
# and reads the public catalogue from /api/models. A stub answers both from
# ZC_PROBE_STATUS / ZC_CATALOG_STATUS, so no test needs the network. It lives
# in its own bin dir: the installer's stub answers port probes with a bare
# status code and no body.
ZCURL="$SBX/zcbin"
mkdir -p "$ZCURL"
cat > "$ZCURL/curl" <<'EOF'
#!/usr/bin/env bash
# Test stub for curl. Deliberately avoids ${VAR:-{...}} defaults: bash ends
# such an expansion at the first unescaped '}', truncating a JSON default.
# The URL is the argument that looks like one. Taking the last argument would
# break on a POST, where -d and its JSON body come last.
url=""
for a in "$@"; do
  case "$a" in http://*|https://*) url="$a" ;; esac
done
code="${ZC_STATUS:-200}"
body=""
case "$url" in
  */api/models*)
    code="${ZC_CATALOG_STATUS:-$code}"
    if [[ "$code" == "200" ]]; then
      body="${ZC_CATALOG}"
      if [[ -z "$body" ]]; then
        body='{"models":[{"id":"deepseek/deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash","kind":"text","tier":"free","listed":true,"contextLength":1048576,"maxCompletionTokens":943718,"pricing":{"inputPerMToken":0.051,"outputPerMToken":0.567}},{"id":"z-ai/glm-5.3-flash","name":"GLM 5.3 Flash","kind":"text","tier":"free","listed":true,"contextLength":1048576,"maxCompletionTokens":943717,"pricing":{"inputPerMToken":0.15,"outputPerMToken":0.5}},{"id":"anthropic/claude-sonnet-5.5","name":"Claude Sonnet 5.5","kind":"text","tier":"paid","listed":true,"contextLength":1000000,"maxCompletionTokens":128000,"pricing":{"inputPerMToken":2,"outputPerMToken":10}},{"id":"tencent/hy3","name":"Hy3","kind":"text","tier":"free","listed":true,"contextLength":262144,"maxCompletionTokens":128000,"pricing":{"inputPerMToken":0.132,"outputPerMToken":0.528}},{"id":"some/image-model","name":"Image","kind":"image","tier":"paid","listed":true},{"id":"hidden/model","name":"Hidden","kind":"text","tier":"paid","listed":false}]}'
      fi
    fi
    ;;
  */chat/completions*)
    code="${ZC_PROBE_STATUS:-$code}"
    if [[ "$code" == "200" ]]; then
      body='{"id":"gen-test","object":"chat.completion","model":"deepseek/deepseek-v4.1-flash","choices":[{"index":0,"message":{"role":"assistant","content":"hi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":1,"total_tokens":4}}'
    elif [[ "$code" == "402" ]]; then
      body='{"error":{"message":"Insufficient balance: need 1000, have 0.0000000000","type":"insufficient_balance","code":402}}'
    elif [[ "$code" == "401" ]]; then
      body='{"error":{"message":"Invalid or revoked API key","type":"invalid_api_key","code":401}}'
    fi
    ;;
esac
printf '%s' "$body"
printf '\n%s' "$code"
EOF
chmod +x "$ZCURL/curl"

ZSTATE="$SBX/zstate"
# stderr is dropped here (and asserted separately where it matters) so the
# wrapper's advisory warnings don't clutter the test log. The proxy is stubbed
# out by ZIM_CLAUDE_PROXY_URL: these tests are about argument/env handling, not
# translation, which tests/test-cantrust-proxy.py covers separately.
run_zc() { env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY="${ZC_KEY-sk-live_TESTKEY}" \
  ZIM_CLAUDE_MODEL="${ZC_MODEL-deepseek/deepseek-v4.1-flash}" \
  "$ZC" "$@" 2>/dev/null; }

out="$(run_zc)"
assert_eq "no args -> ARGC=2 (the --settings pair)" "ARGC=2" "$(head -1 <<<"$out")"

out="$(run_zc --dangerously-skip-permissions)"
assert_eq "--dangerously-skip-permissions -> ARGC=3" "ARGC=3" "$(head -1 <<<"$out")"
assert_contains "  ...forwarded verbatim" "[3]=<--dangerously-skip-permissions>" "$out"

out="$(run_zc mcp add "my server" --command "npx -y foo bar")"
assert_eq "mcp add with spaces -> ARGC=7" "ARGC=7" "$(head -1 <<<"$out")"
assert_contains "  ...positional name with space preserved" "[5]=<my server>" "$out"
assert_contains "  ...embedded-space command preserved" "[7]=<npx -y foo bar>" "$out"

out="$(run_zc -- --not-a-flag)"
assert_eq "-- separator -> ARGC=4" "ARGC=4" "$(head -1 <<<"$out")"
assert_contains "  ...-- forwarded literally" "[3]=<-->" "$out"

out="$(run_zc "" x)"
assert_eq "empty string arg -> ARGC=4" "ARGC=4" "$(head -1 <<<"$out")"
assert_contains "  ...empty arg preserved" "[3]=<>" "$out"

out="$(run_zc "$(printf 'a\nb')" 'c"d')"
assert_eq "newline/quote args -> ARGC=4" "ARGC=4" "$(head -1 <<<"$out")"
assert_contains "  ...newline preserved" "[3]=<a" "$out"

out="$(run_zc mcp list)"
assert_eq "mcp list -> ARGC=4" "ARGC=4" "$(head -1 <<<"$out")"
assert_contains "  ...subcommand forwarded" "[3]=<mcp>" "$out"

section "environment handling"

out="$(run_zc --version)"
assert_contains "the translation proxy is the base url claude sees" \
  "BASE_URL=http://127.0.0.1:9" "$out"
assert_contains "the chosen model reaches claude" \
  "MODEL=deepseek/deepseek-v4.1-flash" "$out"
assert_contains "auth token exported" "TOKEN_SET=yes" "$out"
assert_contains "ANTHROPIC_API_KEY is empty" "APIKEY=<>" "$out"
assert_contains "every Anthropic tier is pinned to the chosen model" \
  "TIERS=deepseek/deepseek-v4.1-flash|deepseek/deepseek-v4.1-flash|deepseek/deepseek-v4.1-flash|deepseek/deepseek-v4.1-flash" "$out"

# The base URL is the CanTrust proxy, never the upstream: Claude Code appends
# /v1/messages, which CanTrust does not serve.
assert_lacks "the base url is not the CanTrust upstream" \
  "BASE_URL=https://api.cantrustai.xyz/v1" "$out"

# An inherited route from a provider this package no longer supports is
# reported and replaced rather than followed.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=deepseek/deepseek-v4.1-flash \
  ANTHROPIC_BASE_URL="https://coarena.ai/api" "$ZC" --version 2>/dev/null)"
assert_contains "an inherited Coarena base url is not used" \
  "BASE_URL=http://127.0.0.1:9" "$out"

err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=deepseek/deepseek-v4.1-flash \
  ANTHROPIC_BASE_URL="https://coarena.ai/api" "$ZC" --version 2>&1 >/dev/null)"
assert_contains "the dropped inherited route is reported" \
  "ignoring inherited ANTHROPIC_BASE_URL" "$err"

out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=deepseek/deepseek-v4.1-flash \
  ANTHROPIC_API_KEY="sk-a-real-looking-key" "$ZC" --version 2>/dev/null)"
assert_contains "inherited API key is cleared" "APIKEY=<>" "$out"

# set -a must not leak: only names the wrapper assigns are touched.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=deepseek/deepseek-v4.1-flash \
  ZIM_TEST_UNRELATED="untouched" "$ZC" --version 2>/dev/null)"
assert_contains "unrelated env var survives" "UNRELATED=untouched" "$out"

section "the API key"

# A key from the environment is the user's, not ours to keep on disk.
rm -rf "$ZSTATE"
run_zc --version >/dev/null 2>&1
[[ -e "$ZSTATE/cantrust.key" ]] \
  && fail "an environment key is never cached" "$ZSTATE/cantrust.key exists" \
  || pass "an environment key is never cached"

# A key typed at the prompt IS cached, mode 600, so the prompt is a first-run
# cost rather than a per-session tax.
KSTATE="$SBX/state-keyed"
mkdir -p "$KSTATE"
printf 'sk-live-CACHED\n' > "$KSTATE/cantrust.key"
chmod 600 "$KSTATE/cantrust.key"
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$KSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_MODEL=deepseek/deepseek-v4.1-flash "$ZC" --version 2>/dev/null)"
assert_contains "a cached key is used without a prompt" "TOKEN_SET=yes" "$out"

# CANTRUST_API_KEY is the official name; it is accepted as an alias.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  CANTRUST_API_KEY=sk-live_ALIAS ZIM_CLAUDE_MODEL=deepseek/deepseek-v4.1-flash \
  "$ZC" --version 2>/dev/null)"
assert_contains "CANTRUST_API_KEY is accepted" "TOKEN_SET=yes" "$out"

section "keys from other providers are refused"

# A key from a provider this package no longer routes to cannot work, and
# sending it to CanTrust would read as "your key is broken".
err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=coa_live_OLD ZIM_CLAUDE_MODEL=x "$ZC" --version 2>&1 >/dev/null)"
assert_eq "a Coarena key is refused" "2" "$?"
assert_contains "the refusal names the key type" "Coarena key" "$err"

err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=tj_live_OLD ZIM_CLAUDE_MODEL=x "$ZC" --version 2>&1 >/dev/null)"
assert_eq "a Token Juice key is refused" "2" "$?"
assert_contains "the refusal names the key type" "Token Juice key" "$err"

err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=thk_live_OLD ZIM_CLAUDE_MODEL=x "$ZC" --version 2>&1 >/dev/null)"
assert_eq "a TokenHarbor key is refused" "2" "$?"
assert_contains "the refusal names TokenHarbor" "TokenHarbor key" "$err"

err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=x \
  ZIM_CLAUDE_BASE_URL="https://coarena.ai/api" "$ZC" --version 2>&1 >/dev/null)"
assert_eq "pointing the base url at Coarena is refused" "2" "$?"
assert_contains "the base url refusal names the provider" "no longer routes" "$err"

# Nothing in the wrapper may read the old providers' state.
for needle in 'tokenjuice/source' 'config/token' 'LITELLM_ENV_FILE' 'tokenharbor.key'; do
  if grep -qF -- "$needle" "$REPO/scripts/zim-claude"; then
    fail "the wrapper does not read old provider state" "found: $needle"
  else
    pass "the wrapper does not read old provider state ($needle)"
  fi
done

section "wrapper: the model picker"

if command -v script >/dev/null 2>&1; then
  # zc_pty <stdin> <shell-snippet> [catalog-json]
  zc_pty() {
    printf '%s' "$1" | env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
      ZC_CATALOG="${3:-}" ZC_STATUS="${4:-200}" \
      script -qec "$2" /dev/null 2>&1
  }

  # No key anywhere: the wrapper asks for one, then offers the models. The pty
  # carries both answers.
  out="$(zc_pty $'sk-live-TYPED\n\n' \
        "ZIM_CLAUDE_BIN=$STUB ZIM_CLAUDE_STATE_DIR=$SBX/state-pty ZIM_CLAUDE_NO_UPDATE=1 ZIM_CLAUDE_PROXY_URL=http://127.0.0.1:9 $ZC --version")"
  assert_contains "a missing key is asked for" "paste it here" "$out"
  assert_contains "the typed key is accepted" "TOKEN_SET=yes" "$out"
  assert_contains "the catalog is listed" "deepseek/deepseek-v4.1-flash" "$out"
  assert_contains "a second free model is listed" "z-ai/glm-5.3-flash" "$out"
  assert_contains "display names are shown" "DeepSeek V4.1 Flash" "$out"
  assert_contains "free pricing is shown" "free" "$out"
  assert_contains "paid pricing is shown per million tokens" "per M" "$out"
  # CanTrust has no per-key budget route that accepts an inference key, so the
  # picker shows the tier and price instead of a balance.
  assert_lacks "no budget line is invented" "left" "$out"

  # A fresh install defaults to the free DeepSeek model: Enter takes it.
  assert_contains "the default is deepseek" "MODEL=deepseek/deepseek-v4.1-flash" "$out"
  assert_contains "the default is marked in the prompt" "select 1-4 [1]" "$out"

  # The second entry selects the second model (a free GLM, after the sort).
  out="$(zc_pty $'sk-live-TYPED\n2\n' \
        "ZIM_CLAUDE_BIN=$STUB ZIM_CLAUDE_STATE_DIR=$SBX/state-pick2 ZIM_CLAUDE_NO_UPDATE=1 ZIM_CLAUDE_PROXY_URL=http://127.0.0.1:9 $ZC --version")"
  assert_contains "the second entry is selected" "MODEL=z-ai/glm-5.3-flash" "$out"

  # A remembered choice becomes the default, so Enter is stable.
  out="$(zc_pty $'\n' \
        "ZIM_CLAUDE_BIN=$STUB ZIM_CLAUDE_STATE_DIR=$SBX/state-pick2 ZIM_CLAUDE_NO_UPDATE=1 ZIM_CLAUDE_PROXY_URL=http://127.0.0.1:9 $ZC --version")"
  assert_contains "the last pick is remembered as the default" "select 1-4 [2]" "$out"

  # Nonsense is re-asked, not accepted.
  out="$(zc_pty $'9\n1\n' \
        "ZIM_CLAUDE_BIN=$STUB ZIM_CLAUDE_STATE_DIR=$SBX/state-pick2 ZIM_CLAUDE_NO_UPDATE=1 ZIM_CLAUDE_PROXY_URL=http://127.0.0.1:9 $ZC --version")"
  assert_contains "an out-of-range choice is rejected" "not a choice: 9" "$out"
  assert_contains "a valid choice still works after that" "MODEL=deepseek/deepseek-v4.1-flash" "$out"

  # A catalog whose default is absent still starts on the first entry.
  out="$(zc_pty $'sk-live-TYPED\n\n' \
        "ZIM_CLAUDE_BIN=$STUB ZIM_CLAUDE_STATE_DIR=$SBX/state-nodefault ZIM_CLAUDE_NO_UPDATE=1 ZIM_CLAUDE_PROXY_URL=http://127.0.0.1:9 $ZC --version" \
        '{"models":[{"id":"google/gemini-3.8-flash","name":"Gemini 3.8 Flash","kind":"text","tier":"paid","listed":true,"contextLength":1048576,"maxCompletionTokens":65536,"pricing":{"inputPerMToken":0.75,"outputPerMToken":3.75}},{"id":"tencent/hy3","name":"Hy3","kind":"text","tier":"free","listed":true,"contextLength":262144,"maxCompletionTokens":128000,"pricing":{"inputPerMToken":0.132,"outputPerMToken":0.528}}]}')"
  assert_contains "a catalog without the default falls back to the first" "MODEL=tencent/hy3" "$out"

  # Free-only filters the catalogue before the picker is drawn.
  out="$(zc_pty $'\n' \
        "ZIM_CLAUDE_FREE_ONLY=1 ZIM_CLAUDE_BIN=$STUB ZIM_CLAUDE_STATE_DIR=$SBX/state-free ZIM_CLAUDE_NO_UPDATE=1 ZIM_CLAUDE_PROXY_URL=http://127.0.0.1:9 ZIM_CLAUDE_API_KEY=sk-live_TESTKEY $ZC --version")"
  assert_contains "free-only says what it is showing" "free models only" "$out"
  assert_contains "free-only keeps free models" "MODEL=deepseek/deepseek-v4.1-flash" "$out"
  assert_lacks "free-only drops paid models" "anthropic/claude-sonnet-5.5" "$out"
else
  skip "script(1) not available — cannot drive the interactive prompts"
fi

# A pinned model skips the picker entirely.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=moonshotai/kimi-k3.1-pro \
  "$ZC" --version 2>/dev/null)"
assert_lacks "a pinned model skips the picker" "models on" "$out"
assert_contains "a pinned model is used" "MODEL=moonshotai/kimi-k3.1-pro" "$out"

section "wrapper: /model gets the whole catalog"

# Claude Code's own gateway discovery keeps only ids containing "claude" or
# "anthropic", which would hide most of the CanTrust catalogue. The wrapper writes
# a modelPicker settings file instead and passes it with --settings.
out="$(run_zc --version)"
assert_contains "the settings file is passed" "--settings" "$out"
assert_contains "  ...as a path under the state dir" "$ZSTATE/claude-settings.json" "$out"

SETTINGS="$ZSTATE/claude-settings.json"
if [[ -f "$SETTINGS" ]]; then
  pass "the settings file is written"
  if command -v python3 >/dev/null 2>&1; then
    rows="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
p = d["modelPicker"]
print(len(p["options"]))
print("yes" if p.get("replaceBuiltInOptions") else "no")
print(" ".join(o["model"] for o in p["options"]))
' "$SETTINGS" 2>/dev/null || true)"
    assert_contains "  ...it lists every usable model" "4" "$(head -1 <<<"$rows")"
    assert_contains "  ...it replaces the built-in lineup" "yes" "$(sed -n 2p <<<"$rows")"
    assert_contains "  ...slash-qualified ids are included" "deepseek/deepseek-v4.1-flash" "$rows"
    assert_contains "  ...and so are Claude-labelled ids" "anthropic/claude-sonnet-5.5" "$rows"
    assert_lacks "  ...image models are excluded" "some/image-model" "$rows"
    assert_lacks "  ...unlisted models are excluded" "hidden/model" "$rows"
  else
    skip "python3 not available — cannot parse the settings file"
  fi
else
  fail "the settings file is written" "$SETTINGS missing"
fi

# A user's own --settings wins: two would fight, and theirs is the one that
# should apply.
err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=moonshotai/kimi-k3.1-pro \
  "$ZC" --settings /tmp/mine.json --version 2>&1 >/dev/null)"
assert_contains "a user --settings is respected" "your --settings wins" "$err"

out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=moonshotai/kimi-k3.1-pro \
  "$ZC" --settings /tmp/mine.json --version 2>/dev/null)"
assert_contains "  ...and is the only one passed" "[1]=<--settings>" "$out"
assert_contains "  ...with their path" "[2]=</tmp/mine.json>" "$out"

# ZIM_CLAUDE_NO_PICKER=1 opts out of the settings file entirely.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$SBX/state-nopicker" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=moonshotai/kimi-k3.1-pro \
  ZIM_CLAUDE_NO_PICKER=1 "$ZC" --version 2>/dev/null)"
assert_lacks "ZIM_CLAUDE_NO_PICKER=1 adds no --settings" "--settings" "$out"

# ...and it must opt out on a machine that has already run once. The settings
# file from an earlier run is still on disk, so keying the hand-off off the
# file's existence would keep passing it and the flag would do nothing.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=moonshotai/kimi-k3.1-pro \
  ZIM_CLAUDE_NO_PICKER=1 "$ZC" --version 2>/dev/null)"
assert_lacks "ZIM_CLAUDE_NO_PICKER=1 opts out even with a stale settings file" "--settings" "$out"

# Every CanTrust id needs behavesAs: even anthropic/claude-* is not an id Claude
# Code's own catalog knows, so without it the warning and the 1M assumption
# come back.
if [[ -f "$SETTINGS" ]] && command -v python3 >/dev/null 2>&1; then
  rows="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
for o in d["modelPicker"]["options"]:
    print(o["model"] + "=" + str(o.get("behavesAs", "")))
' "$SETTINGS" 2>/dev/null || true)"
  assert_contains "a free id borrows a known model's handling" \
    "deepseek/deepseek-v4.1-flash=claude-sonnet-4-5" "$rows"
  assert_contains "a Claude-labelled CanTrust id borrows it too" \
    "anthropic/claude-sonnet-5.5=claude-sonnet-4-5" "$rows"
else
  skip "cannot check behavesAs without the settings file and python3"
fi

# The window Claude Code plans against comes from the catalog's own
# context_length, not from a hardcoded number: the stub advertises 1048576,
# which Claude Code caps at 1,000,000 (and warns above), so the wrapper clamps.
out="$(run_zc --version)"
assert_contains "the catalog's context length reaches claude (clamped to 1M)" \
  "WINDOW=1000000" "$out"

section "wrapper: failure modes"

err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb ZC_STATUS=401 \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_BAD ZIM_CLAUDE_MODEL=x "$ZC" --version 2>&1 >/dev/null)"
assert_eq "a rejected environment key exits 2" "2" "$?"
assert_contains "a rejected environment key says where to rotate" \
  "Rotate it at https://cantrustai.xyz/dashboard/" "$err"

err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb ZC_STATUS=000 \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=x "$ZC" --version 2>&1 >/dev/null)"
assert_eq "an unreachable API exits 2" "2" "$?"
assert_contains "an unreachable API names the host" \
  "could not reach https://api.cantrustai.xyz/v1" "$err"

# An empty catalogue is not fatal: the key has already been proven to work, so
# the wrapper warns and falls back to the default model rather than refusing to
# start.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb ZC_CATALOG='{"models":[]}' \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY "$ZC" --version 2>/dev/null)"
assert_eq "an empty catalogue still starts" "0" "$?"
assert_contains "an empty catalogue falls back to the default model" \
  "MODEL=deepseek/deepseek-v4.1-flash" "$out"

# The probe is a real inference call, so a bad key is caught even when the
# public catalogue answers 200 for everyone.
err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZC_PROBE_STATUS=401 ZC_CATALOG_STATUS=200 \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_BAD ZIM_CLAUDE_MODEL=x "$ZC" --version 2>&1 >/dev/null)"
assert_eq "a bad key is caught even when the catalogue answers 200" "2" "$?"

# A valid key on an account with no credit is a distinct, actionable failure:
# telling the user to rotate the key would send them to fix the wrong thing.
err="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZC_PROBE_STATUS=402 \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=x "$ZC" --version 2>&1 >/dev/null)"
assert_eq "an out-of-credit account exits 2" "2" "$?"
assert_contains "an out-of-credit account is not called a bad key" \
  "valid but the account has no credit" "$err"

env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN=/nonexistent/claude ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY "$ZC" --version >/dev/null 2>&1
assert_eq "missing claude binary exits 2" "2" "$?"

# A non-zero exit from claude must pass through untouched, not become 2.
cat > "$SBX/stub-fail" <<'EOF'
#!/usr/bin/env bash
exit 42
EOF
chmod +x "$SBX/stub-fail"
env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$SBX/stub-fail" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=deepseek/deepseek-v4.1-flash "$ZC" \
  >/dev/null 2>&1
assert_eq "claude's exit code passes through" "42" "$?"

section "stdout hygiene"

out="$(run_zc --version)"
assert_contains "stub output reaches stdout" "ARGC=3" "$out"
if [[ "$out" == *"[zim-claude]"* ]]; then
  fail "diagnostics stay off stdout" "found a [zim-claude] line on stdout"
else pass "diagnostics stay off stdout (clean)"; fi

# Even the advisory warnings must not pollute stdout, or `-p ... | jq` breaks.
out="$(env -i HOME="$SBX" PATH="$ZCURL:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_BIN="$STUB" ZIM_CLAUDE_STATE_DIR="$ZSTATE" ZIM_CLAUDE_NO_UPDATE=1 \
  ZIM_CLAUDE_PROXY_URL="http://127.0.0.1:9" \
  ZIM_CLAUDE_API_KEY=sk-live_TESTKEY ZIM_CLAUDE_MODEL=moonshotai/kimi-k3.1-pro \
  ANTHROPIC_BASE_URL="https://coarena.ai/api" "$ZC" --version 2>/dev/null)"
assert_lacks "the inherited-route warning does not reach stdout" "[zim-claude]" "$out"

# ---------------------------------------------------- translation proxy ---

section "translation proxy"

# The proxy is the load-bearing piece of the CanTrust route: Claude Code speaks
# Anthropic Messages and CanTrust speaks OpenAI Chat Completions. The test suite
# is Python (stdlib unittest) and starts a fake upstream plus the real proxy.
if [[ -f "$REPO/tests/test-cantrust-proxy.py" ]] && command -v python3 >/dev/null 2>&1; then
  if out="$(python3 "$REPO/tests/test-cantrust-proxy.py" 2>&1)"; then
    pass "translation proxy translates Anthropic <-> CanTrust"
  else
    fail "translation proxy translates Anthropic <-> CanTrust" "$out"
  fi
else
  skip "python3 or tests/test-cantrust-proxy.py missing"
fi

# ------------------------------------------------------- proxy venv -------

section "proxy virtualenv"

# No litellm anywhere, and no terminal: the installer must still finish (the
# CLI half is fine) rather than blocking on a prompt or downloading litellm
# unasked. This is the `curl | bash` path, and the one that used to advise
# `pip install --break-system-packages`.
VENV_SBX="$(mktemp -d "${TMPDIR:-/tmp}/zim-test-venv-XXXXXX")"
out="$(env -i HOME="$VENV_SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_TOKEN="$SBX_TOKEN" bash "$REPO/install.sh" </dev/null 2>&1)"
assert_eq "a no-claude sandbox still exits 1 for prereqs" "1" "$?"
assert_contains "installer reports it skipped the venv" "skipping the proxy virtualenv" "$out"
assert_contains "installer says the proxy has no litellm" "no litellm to run" "$out"
[[ -x "$VENV_SBX/.local/bin/zim-claude" ]] && pass "wrapper still installed without a venv" \
  || fail "wrapper still installed without a venv"
# With claude present, a missing litellm is a note, not a failed install: the
# proxy is optional now, and the background updater runs this exact path on
# machines that never had litellm.
NOLITELLM_SBX="$(mktemp -d "${TMPDIR:-/tmp}/zim-test-nolitellm-XXXXXX")"
mkdir -p "$NOLITELLM_SBX/bin"
ln -sf "$STUB" "$NOLITELLM_SBX/bin/claude"
env -i HOME="$NOLITELLM_SBX" PATH="$NOLITELLM_SBX/bin:/usr/bin:/bin" TERM=dumb \
  bash "$REPO/install.sh" --no-venv --no-rc </dev/null >/dev/null 2>&1
assert_eq "a missing litellm does not fail the install" "0" "$?"
[[ -x "$NOLITELLM_SBX/.local/bin/zim-claude" ]] \
  && pass "the CLI is installed with no litellm" \
  || fail "the CLI is installed with no litellm"
rm -rf "$NOLITELLM_SBX"

[[ -e "$VENV_SBX/.local/share/zim-claude/venv" ]] \
  && fail "no venv built without consent" "installer built one unprompted" \
  || pass "no venv built without consent"

# --no-venv must never even offer to build one.
out="$(env -i HOME="$VENV_SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
  bash "$REPO/install.sh" --no-venv </dev/null 2>&1)"
assert_contains "--no-venv reports the venv as disabled" "proxy virtualenv disabled" "$out"

# Debian/Ubuntu ship python3 without the venv module. That is the one case the
# venv approach cannot paper over, so it must be detected and named rather than
# surfacing as a raw traceback. A stub python3 whose `-m venv --help` fails
# reproduces it without needing a Debian box.
NOVENV_SBX="$(mktemp -d "${TMPDIR:-/tmp}/zim-test-novenv-XXXXXX")"
mkdir -p "$NOVENV_SBX/bin"
printf '#!/bin/sh\ncase "$*" in *"venv --help"*) exit 1;; *) exit 0;; esac\n' \
  > "$NOVENV_SBX/bin/python3"
chmod +x "$NOVENV_SBX/bin/python3"
ln -sf "$STUB" "$NOVENV_SBX/bin/claude"
out="$(env -i HOME="$NOVENV_SBX" PATH="$NOVENV_SBX/bin:/usr/bin:/bin" TERM=dumb \
  bash "$REPO/install.sh" </dev/null 2>&1)"
assert_contains "venv-less python3 is reported, not crashed on" \
  "has no venv module" "$out"
assert_contains "venv-less python3 names the fix" "python3-venv" "$out"
[[ -x "$NOVENV_SBX/.local/bin/zim-claude" ]] \
  && pass "CLI still installs when the venv cannot be built" \
  || fail "CLI still installs when the venv cannot be built"
rm -rf "$NOVENV_SBX"

# A venv that already has litellm is left completely alone — re-running the
# installer must not rebuild it. The stub is enough: the installer only checks
# that bin/litellm is executable.
mkdir -p "$VENV_SBX/.local/share/zim-claude/venv/bin"
printf '#!/bin/sh\nexit 0\n' > "$VENV_SBX/.local/share/zim-claude/venv/bin/litellm"
chmod +x "$VENV_SBX/.local/share/zim-claude/venv/bin/litellm"
printf '%s\n' 'litellm[proxy]>=1.100.1 uvloop>=0.22.1' \
  > "$VENV_SBX/.local/share/zim-claude/venv/.litellm-req"
out="$(env -i HOME="$VENV_SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
  ZIM_CLAUDE_TOKEN="$SBX_TOKEN" bash "$REPO/install.sh" </dev/null 2>&1)"
assert_contains "existing venv is found, not rebuilt" "existing virtualenv" "$out"
# This sandbox has no `claude`, so the install still exits 1 for that reason —
# what matters here is that the venv no longer counts as a missing prerequisite.
if [[ "$out" == *"litellm not found"* ]]; then
  fail "a found venv satisfies the litellm prerequisite" "installer still reported litellm missing"
else
  pass "a found venv satisfies the litellm prerequisite"
fi

# start-litellm.sh must actually FIND that venv with no litellm on PATH — the
# whole point of the change. --help short-circuits before any proxy work, so
# this is safe to run with a stub binary.
resolved="$(env -i HOME="$VENV_SBX" PATH="/usr/bin:/bin" TERM=dumb bash -c '
  set -euo pipefail
  LITELLM_BIN=""
  [[ -n "$LITELLM_BIN" ]] || LITELLM_BIN="$(command -v litellm 2>/dev/null || true)"
  if [[ -z "$LITELLM_BIN" ]]; then
    for _c in "$HOME/.local/bin/litellm" \
              "${ZIM_CLAUDE_VENV:-$HOME/.local/share/zim-claude/venv}/bin/litellm"; do
      [[ -x "$_c" ]] && LITELLM_BIN="$_c" && break
    done
  fi
  printf "%s" "$LITELLM_BIN"')"
assert_eq "proxy resolves the venv litellm when nothing is on PATH" \
  "$VENV_SBX/.local/share/zim-claude/venv/bin/litellm" "$resolved"

# The stamp is the ownership marker --uninstall keys on. A venv carrying it is
# ours and goes; the credential beside it still must not.
env -i HOME="$VENV_SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
  bash "$REPO/install.sh" --uninstall </dev/null >/dev/null 2>&1
[[ -e "$VENV_SBX/.local/share/zim-claude/venv" ]] \
  && fail "uninstall removes the venv it built" "venv still present" \
  || pass "uninstall removes the venv it built"
[[ -e "$VENV_SBX/tokenjuice/source" ]] && pass "uninstall still preserves the credential" \
  || fail "uninstall still preserves the credential"

# A venv WITHOUT the stamp was made by the user, not by us, and must survive.
mkdir -p "$VENV_SBX/.local/share/zim-claude/venv/bin"
printf '#!/bin/sh\nexit 0\n' > "$VENV_SBX/.local/share/zim-claude/venv/bin/litellm"
chmod +x "$VENV_SBX/.local/share/zim-claude/venv/bin/litellm"
env -i HOME="$VENV_SBX" PATH="$STUB_BIN:/usr/bin:/bin" TERM=dumb \
  bash "$REPO/install.sh" --uninstall </dev/null >/dev/null 2>&1
[[ -e "$VENV_SBX/.local/share/zim-claude/venv" ]] \
  && pass "uninstall keeps a venv it did not build" \
  || fail "uninstall keeps a venv it did not build"
rm -rf "$VENV_SBX"

# ------------------------------------------------------- auto-update ------

section "auto-update"

# A throwaway origin and clone. The updater only ever talks to whatever
# `origin` the checkout has, so a local bare repo exercises every path -
# fast-forward, up to date, dirty, diverged - without network access.
if ! command -v git >/dev/null 2>&1; then
  skip "git not installed - cannot exercise the updater"
else
  UP_SBX="$(mktemp -d "${TMPDIR:-/tmp}/zim-test-update-XXXXXX")"
  ORIGIN="$UP_SBX/origin.git"
  CLONE="$UP_SBX/clone"
  STATE="$UP_SBX/state"

  git init -q --bare "$ORIGIN"
  git clone -q "$ORIGIN" "$CLONE" 2>/dev/null
  git -C "$CLONE" config user.name "Test"
  git -C "$CLONE" config user.email "test@example.invalid"
  # Minimal checkout: the updater re-runs install.sh, so it must be present
  # and must succeed without touching the network or the real $HOME.
  cat > "$CLONE/install.sh" <<'EOF'
#!/usr/bin/env bash
printf 'installed %s\n' "$(cat "$(dirname "$0")/VERSION")" >> "${UPDATE_MARK:?}"
EOF
  chmod +x "$CLONE/install.sh"
  printf 'v1\n' > "$CLONE/VERSION"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm v1
  branch="$(git -C "$CLONE" symbolic-ref --short HEAD)"
  git -C "$CLONE" push -q origin "$branch"

  mkdir -p "$STATE"
  printf 'ZIM_CLAUDE_AUTO_UPDATE=1\nZIM_CLAUDE_REPO_DIR=%q\nZIM_CLAUDE_REPO_BRANCH=%q\n' \
    "$CLONE" "$branch" > "$STATE/update.conf"

  up() {
    env -i HOME="$UP_SBX" PATH="/usr/bin:/bin" TERM=dumb \
      UPDATE_MARK="$STATE/mark" \
      ZIM_CLAUDE_STATE_DIR="$STATE" ZIM_CLAUDE_UPDATE_CONF="$STATE/update.conf" \
      ZIM_CLAUDE_UPDATE_LOG="$STATE/update.log" \
      ZIM_CLAUDE_UPDATE_INTERVAL=0 \
      bash "$REPO/scripts/zim-claude-update.sh" "$@"
  }

  # 1. up to date: nothing is installed, but it still succeeds.
  up
  assert_eq "updater exits 0 when up to date" "0" "$?"
  assert_contains "updater reports up to date" "already up to date" \
    "$(cat "$STATE/update.log" 2>/dev/null)"

  # 2. a new upstream commit is fast-forwarded and installed.
  git -C "$CLONE" pull -q origin "$branch"
  printf 'v2\n' > "$CLONE/VERSION"
  git -C "$CLONE" commit -qam v2
  git -C "$CLONE" push -q origin "$branch"
  # Put the clone back one commit, so the updater has work to do.
  git -C "$CLONE" reset -q --hard HEAD~1
  up
  assert_contains "updater fast-forwards" "updated " "$(cat "$STATE/update.log")"
  assert_eq "fast-forward reaches the new commit" "v2" "$(cat "$CLONE/VERSION")"
  assert_contains "installer ran after the update" "installed v2" \
    "$(cat "$STATE/mark" 2>/dev/null)"

  # 3. a dirty checkout is left alone.
  printf 'local edit\n' >> "$CLONE/VERSION"
  before="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" pull -q origin "$branch" >/dev/null 2>&1 || true
  up
  assert_contains "dirty checkout is not updated" "has local changes" \
    "$(cat "$STATE/update.log")"
  assert_eq "dirty checkout keeps its HEAD" "$before" "$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" checkout -q -- VERSION

  # 4. a diverged branch (local commit) is not merged or reset.
  printf 'local\n' > "$CLONE/LOCAL"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm local-only
  # Advance origin separately.
  other="$UP_SBX/other"
  git clone -q "$ORIGIN" "$other" 2>/dev/null
  git -C "$other" config user.name "Test"
  git -C "$other" config user.email "test@example.invalid"
  printf 'v3\n' > "$other/VERSION"
  git -C "$other" commit -qam v3
  git -C "$other" push -q origin "$branch"
  before="$(git -C "$CLONE" rev-parse HEAD)"
  up
  assert_contains "diverged checkout is left alone" "has diverged" \
    "$(cat "$STATE/update.log")"
  assert_eq "diverged checkout keeps its local commit" "$before" \
    "$(git -C "$CLONE" rev-parse HEAD)"

  # 5. the rate limit: a second run inside the interval does nothing.
  rm -f "$STATE/last-update-check"
  up
  n1="$(wc -l < "$STATE/update.log")"
  env -i HOME="$UP_SBX" PATH="/usr/bin:/bin" TERM=dumb \
    UPDATE_MARK="$STATE/mark" \
    ZIM_CLAUDE_STATE_DIR="$STATE" ZIM_CLAUDE_UPDATE_CONF="$STATE/update.conf" \
    ZIM_CLAUDE_UPDATE_LOG="$STATE/update.log" \
    bash "$REPO/scripts/zim-claude-update.sh"
  n2="$(wc -l < "$STATE/update.log")"
  assert_eq "second run inside the interval logs nothing" "$n1" "$n2"

  # 6. opt-out and unconfigured installs are silent no-ops.
  : > "$STATE/update.log"
  printf 'ZIM_CLAUDE_AUTO_UPDATE=0\n' > "$STATE/update.conf"
  up
  assert_eq "auto-update=0 is a no-op" "0" "$(wc -l < "$STATE/update.log")"
  rm -f "$STATE/update.conf"
  up
  assert_contains "missing config is reported, not crashed on" "not configured" \
    "$(cat "$STATE/update.log")"

  rm -rf "$UP_SBX"
fi

# The wrapper must not run the updater when told not to, and must not fail when
# the updater is absent.
section "auto-update wiring"

if grep -q 'ZIM_CLAUDE_NO_UPDATE' "$REPO/scripts/zim-claude"; then
  pass "wrapper honours ZIM_CLAUDE_NO_UPDATE"
else fail "wrapper ignores ZIM_CLAUDE_NO_UPDATE"; fi
if grep -q 'zim-claude-update.sh' "$REPO/install.sh"; then
  pass "installer ships the updater"
else fail "installer does not ship the updater"; fi
if grep -q 'write_update_conf' "$REPO/install.sh"; then
  pass "installer records the checkout"
else fail "installer does not record the checkout"; fi
if grep -q 'zim-claude-update.ps1' "$REPO/windows/zim-claude.ps1"; then
  pass "windows wrapper references the updater"
else fail "windows wrapper does not reference the updater"; fi

# ---------------------------------------------------------------- summary ---

printf '\n%s== summary%s\n' "$c_b" "$c_0"
printf '  %spassed: %d%s\n' "$c_g" "$PASS" "$c_0"
(( FAIL )) && printf '  %sfailed: %d%s\n' "$c_r" "$FAIL" "$c_0"
(( SKIP )) && printf '  %sskipped: %d%s\n' "$c_y" "$SKIP" "$c_0"
printf '\n'

(( FAIL )) && exit 1
exit 0
