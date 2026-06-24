#!/usr/bin/env bash
#
# BibSummary helper — extract text from a PDF and summarize it with the
# configured LLM provider (Anthropic, OpenAI, or a local Ollama instance).
#
# Usage:   bibsummary.sh <pdf-path> <citekey> [title]
# Output:  prints the path of the written Markdown file on stdout.
#          With BIBSUMMARY_EMIT_STATS=1, also prints a trailing
#          "STATS chars_total=.. chars_sent=.." line (used by the AppleScript).
#          All progress/diagnostics go to stderr.
#
# Configuration (provider, model, keys, prompt) lives in a config file, NOT here.
# See bibsummary.conf.example.

set -euo pipefail

# Version — see CHANGELOG.md. Surfaced in the debug log for bug reports.
BIBSUMMARY_VERSION="0.2.0"

# Make Homebrew / Xcode tool locations reachable when launched from BibDesk/osascript,
# which starts with a minimal PATH.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

log() {
  printf '%s\n' "$*" >&2
  # When debugging, also append to a logfile — useful under BibDesk/osascript,
  # where stderr is only surfaced if the whole run fails.
  if [ "${BIBSUMMARY_DEBUG:-}" = 1 ]; then
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" \
      >> "${BIBSUMMARY_LOG:-${TMPDIR:-/tmp}/bibsummary.log}" 2>/dev/null || true
  fi
}
die() { log "ERROR: $*"; exit 1; }

# Turn an unexpected (unhandled) failure into a clear message rather than a silent
# `set -e` exit. Failures that are guarded by if / || / && do NOT trigger this, so
# the intentional error handling below is unaffected. Covers the top-level script
# body (not commands inside functions/subshells — errtrace is intentionally off to
# avoid double-reporting from command substitutions).
trap 'die "unexpected failure at line $LINENO (exit $?)"' ERR

# Portable timeout — macOS ships no `timeout`; perl's alarm is always available.
with_timeout() {  # with_timeout SECONDS cmd [args...]
  perl -e 'my $t=shift; alarm $t; exec @ARGV or exit 127' "$@"
}

# ---------------------------------------------------------------------------
# Load config
# ---------------------------------------------------------------------------
CONF="${BIBSUMMARY_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/bibsummary/config.conf}"
[ -f "$CONF" ] || die "Config not found at: $CONF
Copy bibsummary.conf.example there and edit it:
  mkdir -p \"$(dirname "$CONF")\"
  cp bibsummary.conf.example \"$CONF\""
# shellcheck disable=SC1090
source "$CONF"

command -v jq   >/dev/null 2>&1 || die "'jq' is required. Install with: brew install jq"
command -v curl >/dev/null 2>&1 || die "'curl' is required."

# ---------------------------------------------------------------------------
# Arguments & defaults
# ---------------------------------------------------------------------------
PDF="${1:-}"; CITEKEY="${2:-}"; TITLE="${3:-}"
[ -n "$PDF" ] || die "No PDF path given."
[ -f "$PDF" ] || die "PDF not found: $PDF"
[ -n "$CITEKEY" ] || CITEKEY="summary"

: "${PROVIDER:?Set PROVIDER in $CONF (anthropic | openai | ollama)}"
: "${PROMPT:=Summarize this academic paper concisely in Markdown.}"
: "${MAX_CHARS:=50000}"
: "${MAX_OUTPUT_TOKENS:=4096}"
: "${OUTPUT_DIR:=alongside}"

# When debugging, mark the start of this run in the logfile.
[ "${BIBSUMMARY_DEBUG:-}" = 1 ] && log "=== BibSummary $BIBSUMMARY_VERSION run: $(basename "$PDF") (PROVIDER=$PROVIDER) ==="

# ---------------------------------------------------------------------------
# Extract text from the PDF (no Python needed)
#   1) pdftotext (poppler) if present  -> reliable, recommended
#   2) swift + PDFKit fallback         -> needs Xcode command line tools
# ---------------------------------------------------------------------------
extract_text() {
  local pdf="$1"
  if command -v pdftotext >/dev/null 2>&1; then
    with_timeout "${EXTRACT_TIMEOUT:-60}" pdftotext -q -enc UTF-8 "$pdf" - 2>/dev/null
  elif command -v swift >/dev/null 2>&1; then
    local d sw; d="$(mktemp -d)"; sw="$d/extract.swift"
    cat >"$sw" <<'SWIFT'
import Foundation
import PDFKit
guard CommandLine.arguments.count > 1,
      let doc = PDFDocument(url: URL(fileURLWithPath: CommandLine.arguments[1])),
      let text = doc.string else {
    FileHandle.standardError.write("pdf extraction failed\n".data(using: .utf8)!)
    exit(1)
}
print(text)
SWIFT
    with_timeout "${EXTRACT_TIMEOUT:-120}" swift "$sw" "$pdf"; rm -rf "$d"
  else
    die "No PDF text extractor found.
Easiest fix:  brew install poppler   (provides pdftotext)
Alternative:  install Xcode command line tools (provides swift): xcode-select --install"
  fi
}

log "Extracting text from $(basename "$PDF") ..."
# Capture the full extracted text first so we can report how much was sent vs.
# truncated, then cap it to MAX_CHARS for the request.
# iconv -c twice: sanitize bad bytes, then trim any character split by head -c.
if ! FULLTEXT="$(extract_text "$PDF" | iconv -c -f UTF-8 -t UTF-8)"; then
  die "Text extraction timed out or failed for $(basename "$PDF").
If you don't have pdftotext, install it:   brew install poppler
For a stubborn PDF, allow more time:       EXTRACT_TIMEOUT=180 bash bibsummary.sh ..."
fi
# Truncate to MAX_CHARS with a substring, NOT a pipe into `head -c`: piping makes
# the writer receive SIGPIPE once the cap is hit, which under `set -e -o pipefail`
# aborts the whole script silently on any PDF longer than MAX_CHARS. The substring
# is in-process and counts characters, matching CHARS_TOTAL below.
# (FULLTEXT is already UTF-8-sanitized above, so no further iconv is needed.)
TEXT="${FULLTEXT:0:$MAX_CHARS}"
CHARS_TOTAL=${#FULLTEXT}   # everything pdftotext returned
CHARS_SENT=${#TEXT}        # what actually goes to the model (capped at MAX_CHARS)
[ "${BIBSUMMARY_DEBUG:-}" = 1 ] && log "extracted $CHARS_TOTAL chars; sending $CHARS_SENT (MAX_CHARS=$MAX_CHARS)"
# Fast "does it contain any non-whitespace?" test.
# NOTE: do NOT use ${TEXT//[[:space:]]/} here — global pattern substitution is
# pathologically slow on large strings under macOS's stock bash 3.2.
case "$TEXT" in
  *[![:space:]]*) : ;;  # has real content
  *) die "Extracted no text. Is this a scanned PDF without a text layer? OCR it (e.g. ocrmypdf) and retry." ;;
esac

# ---------------------------------------------------------------------------
# Summarize via the selected provider
# ---------------------------------------------------------------------------
# POST a JSON body (read from stdin) and print "<response-body>\n<http-status>".
# Sending the body on stdin (--data @-) instead of as a "-d $body" argument
# avoids the OS command-line length limit (ARG_MAX), which a large extracted
# text would otherwise blow past — failing instantly, before any HTTP request.
http_post() {  # http_post URL TIMEOUT header...   (JSON body on stdin)
  local url="$1" timeout="$2"; shift 2
  local -a hargs=(); local h
  for h in "$@"; do hargs+=(-H "$h"); done
  curl -sS --connect-timeout 15 --max-time "$timeout" \
    -w '\n%{http_code}' --data @- "${hargs[@]}" "$url"
}

summarize() {
  local url body text stop timeout
  local -a headers
  case "$PROVIDER" in
    anthropic)
      : "${ANTHROPIC_API_KEY:?Set ANTHROPIC_API_KEY in $CONF}"
      : "${ANTHROPIC_MODEL:=claude-opus-4-8}"
      url="https://api.anthropic.com/v1/messages"
      timeout="${HTTP_TIMEOUT:-180}"
      headers=(
        "x-api-key: $ANTHROPIC_API_KEY"
        "anthropic-version: 2023-06-01"
        "content-type: application/json"
      )
      body="$(jq -n --arg m "$ANTHROPIC_MODEL" --argjson mt "$MAX_OUTPUT_TOKENS" --arg s "$PROMPT" --arg t "$TEXT" \
        '{model:$m, max_tokens:$mt, system:$s, messages:[{role:"user", content:$t}]}')"
      ;;
    openai)
      : "${OPENAI_API_KEY:?Set OPENAI_API_KEY in $CONF}"
      : "${OPENAI_MODEL:=gpt-4o}"
      url="https://api.openai.com/v1/chat/completions"
      timeout="${HTTP_TIMEOUT:-180}"
      headers=(
        "Authorization: Bearer $OPENAI_API_KEY"
        "content-type: application/json"
      )
      # No explicit token cap is sent (keeps compatibility across OpenAI models);
      # the model's default output budget is ample for a summary.
      body="$(jq -n --arg m "$OPENAI_MODEL" --arg s "$PROMPT" --arg t "$TEXT" \
        '{model:$m, messages:[{role:"system",content:$s},{role:"user",content:$t}]}')"
      ;;
    ollama)
      : "${OLLAMA_MODEL:=llama3.1}"
      : "${OLLAMA_HOST:=http://localhost:11434}"
      url="$OLLAMA_HOST/api/chat"
      timeout="${HTTP_TIMEOUT:-300}"
      headers=("content-type: application/json")
      body="$(jq -n --arg m "$OLLAMA_MODEL" --argjson np "$MAX_OUTPUT_TOKENS" --arg s "$PROMPT" --arg t "$TEXT" \
        '{model:$m, stream:false, options:{num_predict:$np}, messages:[{role:"system",content:$s},{role:"user",content:$t}]}')"
      ;;
    *)
      die "Unknown PROVIDER '$PROVIDER' (use: anthropic | openai | ollama)"
      ;;
  esac

  # Send. curl exits non-zero only on transport failures (DNS, TLS, connection
  # refused, --max-time exceeded) — an HTTP 4xx/5xx still returns 0 with a body.
  local raw code resp
  if ! raw="$(printf '%s' "$body" | http_post "$url" "$timeout" "${headers[@]}")"; then
    printf 'API_ERROR: could not reach %s — network/DNS/TLS failure or timed out after %ss.\n' "$PROVIDER" "$timeout"
    return
  fi
  code="${raw##*$'\n'}"   # the trailing "%{http_code}" line
  resp="${raw%$'\n'*}"    # everything before it = response body

  if [ "${BIBSUMMARY_DEBUG:-}" = 1 ]; then
    log "DEBUG: request body ${#body} bytes -> HTTP $code, response ${#resp} bytes"
  fi

  # Non-2xx: surface the provider's structured error, falling back to the raw body.
  case "$code" in
    2*) : ;;
    *)
      local emsg
      emsg="$(jq -r '.error.message? // (.error? | strings) // .error? // empty' <<<"$resp" 2>/dev/null || true)"
      [ -n "$emsg" ] || emsg="$(printf '%s' "$resp" | head -c 500)"
      [ -n "$emsg" ] || emsg="(empty response body)"
      printf 'API_ERROR: HTTP %s from %s: %s\n' "$code" "$PROVIDER" "$emsg"
      return
      ;;
  esac

  # Some providers (e.g. Ollama) can report errors with a 200 status.
  local err
  err="$(jq -r '.error.message? // (.error? | strings) // .error? // empty' <<<"$resp" 2>/dev/null || true)"
  [ -n "$err" ] && { printf 'API_ERROR: %s\n' "$err"; return; }

  case "$PROVIDER" in
    anthropic)
      stop="$(jq -r '.stop_reason // empty' <<<"$resp" 2>/dev/null || true)"
      [ "$stop" = "max_tokens" ] && log "WARNING: response hit the output limit (MAX_OUTPUT_TOKENS=$MAX_OUTPUT_TOKENS); the summary may be cut off. Raise MAX_OUTPUT_TOKENS in $CONF."
      text="$(jq -r '.content[0].text // empty' <<<"$resp" 2>/dev/null || true)"
      ;;
    openai)
      stop="$(jq -r '.choices[0].finish_reason // empty' <<<"$resp" 2>/dev/null || true)"
      [ "$stop" = "length" ] && log "WARNING: response hit the model's output limit; the summary may be cut off."
      text="$(jq -r '.choices[0].message.content // empty' <<<"$resp" 2>/dev/null || true)"
      ;;
    ollama)
      stop="$(jq -r '.done_reason // empty' <<<"$resp" 2>/dev/null || true)"
      [ "$stop" = "length" ] && log "WARNING: response hit num_predict (MAX_OUTPUT_TOKENS=$MAX_OUTPUT_TOKENS); the summary may be cut off. Raise MAX_OUTPUT_TOKENS in $CONF."
      text="$(jq -r '.message.content // empty' <<<"$resp" 2>/dev/null || true)"
      ;;
  esac

  if [ -z "$text" ]; then
    printf 'API_ERROR: HTTP %s from %s but could not parse a reply: %s\n' "$code" "$PROVIDER" "$(printf '%s' "$resp" | head -c 500)"
    return
  fi
  printf '%s' "$text"
}

log "Summarizing with $PROVIDER ..."
SUMMARY="$(summarize)"
case "$SUMMARY" in
  API_ERROR:*) die "Provider returned: ${SUMMARY#API_ERROR: }" ;;
  "")          die "Empty response from provider." ;;
esac

# ---------------------------------------------------------------------------
# Write the Markdown file
# ---------------------------------------------------------------------------
if [ "$OUTPUT_DIR" = "alongside" ]; then
  OUT_DIR="$(dirname "$PDF")"
else
  OUT_DIR="$OUTPUT_DIR"; mkdir -p "$OUT_DIR"
fi
OUT="$OUT_DIR/${CITEKEY}-summary.md"

case "$PROVIDER" in
  anthropic) MODEL_USED="${ANTHROPIC_MODEL:-}";;
  openai)    MODEL_USED="${OPENAI_MODEL:-}";;
  ollama)    MODEL_USED="${OLLAMA_MODEL:-}";;
  *)         MODEL_USED="";;
esac

{
  printf '# Summary: %s\n\n' "${TITLE:-$CITEKEY}"
  printf '> Generated %s · %s / %s · source: `%s`\n' \
         "$(date '+%Y-%m-%d')" "$PROVIDER" "$MODEL_USED" "$(basename "$PDF")"
  if [ "$CHARS_TOTAL" -gt "$CHARS_SENT" ]; then
    printf '> Source text: sent %s of %s characters — **truncated**; raise MAX_CHARS to include the full paper.\n\n' "$CHARS_SENT" "$CHARS_TOTAL"
  else
    printf '> Source text: %s characters (full text).\n\n' "$CHARS_TOTAL"
  fi
  printf '%s\n' "$SUMMARY"
} > "$OUT"

log "Wrote $OUT"
printf '%s\n' "$OUT"
# Optional machine-readable stats line for callers (the AppleScript sets this).
# Off by default, so plain CLI use still gets the path and nothing else.
[ "${BIBSUMMARY_EMIT_STATS:-}" = 1 ] && printf 'STATS chars_total=%s chars_sent=%s\n' "$CHARS_TOTAL" "$CHARS_SENT"
