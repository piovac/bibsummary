#!/usr/bin/env bash
#
# BibSummary helper — extract text from a PDF and summarize it with the
# configured LLM provider (Anthropic, OpenAI, or a local Ollama instance).
#
# Usage:   bibsummary.sh <pdf-path> <citekey> [title]
# Output:  prints the path of the written Markdown file on stdout.
#          All progress/diagnostics go to stderr.
#
# Configuration (provider, model, keys, prompt) lives in a config file, NOT here.
# See bibsummary.conf.example.

set -euo pipefail

# Make Homebrew / Xcode tool locations reachable when launched from BibDesk/osascript,
# which starts with a minimal PATH.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

log() { printf '%s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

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
# iconv -c twice: sanitize bad bytes, then trim any character split by head -c.
if ! TEXT="$(extract_text "$PDF" | iconv -c -f UTF-8 -t UTF-8 | head -c "$MAX_CHARS" | iconv -c -f UTF-8 -t UTF-8)"; then
  die "Text extraction timed out or failed for $(basename "$PDF").
If you don't have pdftotext, install it:   brew install poppler
For a stubborn PDF, allow more time:       EXTRACT_TIMEOUT=180 bash bibsummary.sh ..."
fi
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
summarize() {
  local body resp err text stop
  case "$PROVIDER" in
    anthropic)
      : "${ANTHROPIC_API_KEY:?Set ANTHROPIC_API_KEY in $CONF}"
      : "${ANTHROPIC_MODEL:=claude-opus-4-8}"
      body="$(jq -n --arg m "$ANTHROPIC_MODEL" --argjson mt "$MAX_OUTPUT_TOKENS" --arg s "$PROMPT" --arg t "$TEXT" \
        '{model:$m, max_tokens:$mt, system:$s, messages:[{role:"user", content:$t}]}')"
      resp="$(curl -sS --connect-timeout 15 --max-time 180 https://api.anthropic.com/v1/messages \
        -H "x-api-key: $ANTHROPIC_API_KEY" \
        -H "anthropic-version: 2023-06-01" \
        -H "content-type: application/json" \
        -d "$body" || true)"
      err="$(jq -r 'if .error then (.error.message // (.error|tostring)) else empty end' <<<"$resp" 2>/dev/null || true)"
      [ -n "$err" ] && { printf 'API_ERROR: %s\n' "$err"; return; }
      stop="$(jq -r '.stop_reason // empty' <<<"$resp" 2>/dev/null || true)"
      [ "$stop" = "max_tokens" ] && log "WARNING: response hit the output limit (MAX_OUTPUT_TOKENS=$MAX_OUTPUT_TOKENS); the summary may be cut off. Raise MAX_OUTPUT_TOKENS in $CONF."
      text="$(jq -r '.content[0].text // empty' <<<"$resp" 2>/dev/null || true)"
      ;;
    openai)
      : "${OPENAI_API_KEY:?Set OPENAI_API_KEY in $CONF}"
      : "${OPENAI_MODEL:=gpt-4o}"
      # No explicit token cap is sent (keeps compatibility across OpenAI models);
      # the model's default output budget is ample for a summary.
      body="$(jq -n --arg m "$OPENAI_MODEL" --arg s "$PROMPT" --arg t "$TEXT" \
        '{model:$m, messages:[{role:"system",content:$s},{role:"user",content:$t}]}')"
      resp="$(curl -sS --connect-timeout 15 --max-time 180 https://api.openai.com/v1/chat/completions \
        -H "Authorization: Bearer $OPENAI_API_KEY" \
        -H "content-type: application/json" \
        -d "$body" || true)"
      err="$(jq -r 'if .error then (.error.message // (.error|tostring)) else empty end' <<<"$resp" 2>/dev/null || true)"
      [ -n "$err" ] && { printf 'API_ERROR: %s\n' "$err"; return; }
      stop="$(jq -r '.choices[0].finish_reason // empty' <<<"$resp" 2>/dev/null || true)"
      [ "$stop" = "length" ] && log "WARNING: response hit the model's output limit; the summary may be cut off."
      text="$(jq -r '.choices[0].message.content // empty' <<<"$resp" 2>/dev/null || true)"
      ;;
    ollama)
      : "${OLLAMA_MODEL:=llama3.1}"
      : "${OLLAMA_HOST:=http://localhost:11434}"
      body="$(jq -n --arg m "$OLLAMA_MODEL" --argjson np "$MAX_OUTPUT_TOKENS" --arg s "$PROMPT" --arg t "$TEXT" \
        '{model:$m, stream:false, options:{num_predict:$np}, messages:[{role:"system",content:$s},{role:"user",content:$t}]}')"
      resp="$(curl -sS --connect-timeout 15 --max-time 300 "$OLLAMA_HOST/api/chat" \
        -H "content-type: application/json" \
        -d "$body" || true)"
      err="$(jq -r 'if .error then (.error|tostring) else empty end' <<<"$resp" 2>/dev/null || true)"
      [ -n "$err" ] && { printf 'API_ERROR: %s\n' "$err"; return; }
      stop="$(jq -r '.done_reason // empty' <<<"$resp" 2>/dev/null || true)"
      [ "$stop" = "length" ] && log "WARNING: response hit num_predict (MAX_OUTPUT_TOKENS=$MAX_OUTPUT_TOKENS); the summary may be cut off. Raise MAX_OUTPUT_TOKENS in $CONF."
      text="$(jq -r '.message.content // empty' <<<"$resp" 2>/dev/null || true)"
      ;;
    *)
      die "Unknown PROVIDER '$PROVIDER' (use: anthropic | openai | ollama)"
      ;;
  esac

  if [ -z "$text" ]; then
    printf 'API_ERROR: could not parse a reply from %s: %s\n' "$PROVIDER" "$(printf '%s' "$resp" | head -c 200)"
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
  printf '> Generated %s · %s / %s · source: `%s`\n\n' \
         "$(date '+%Y-%m-%d')" "$PROVIDER" "$MODEL_USED" "$(basename "$PDF")"
  printf '%s\n' "$SUMMARY"
} > "$OUT"

log "Wrote $OUT"
printf '%s\n' "$OUT"
