#!/usr/bin/env bash
#
# BibSummary installer.
#
# Copies the helper and the compiled AppleScript into BibDesk's Scripts folder
# and bootstraps the config file. Safe to re-run: it never overwrites an
# existing config (so your API keys are preserved).
#
# Usage:  ./install.sh        (run it from the project folder)

set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="$HOME/Library/Application Support/BibDesk/Scripts"
HELPER_DIR="$HOME/Library/Application Support/BibSummary"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/bibsummary"
CONF="$CONF_DIR/config.conf"

say()  { printf '%s\n' "$*"; }
ok()   { printf '  [ok] %s\n' "$*"; }
warn() { printf '  [!]  %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

say "Installing BibSummary..."

# --- sanity checks ---
for f in bibsummary.sh bibsummary.applescript bibsummary.conf.example; do
  [ -f "$SRC/$f" ] || die "Missing '$f' beside install.sh. Run this from the project folder."
done
[ "$(uname -s)" = "Darwin" ] || die "This installer is macOS-only (BibDesk is a Mac app)."
command -v osacompile >/dev/null 2>&1 || die "'osacompile' not found (it ships with macOS)."

# --- install helper (in a sibling folder, NOT the Scripts folder) ---
mkdir -p "$HELPER_DIR"
cp "$SRC/bibsummary.sh" "$HELPER_DIR/bibsummary.sh"
chmod +x "$HELPER_DIR/bibsummary.sh"
ok "Helper installed: $HELPER_DIR/bibsummary.sh"

# --- compile the AppleScript into the Scripts folder ---
mkdir -p "$DEST"
osacompile -o "$DEST/BibSummary.scpt" "$SRC/bibsummary.applescript"
ok "Script compiled: $DEST/BibSummary.scpt"

# Migrate older installs: anything but the .scpt in the Scripts folder shows up
# as an extra menu entry, so remove the helper/source if a past install left them.
for stray in bibsummary.sh bibsummary.applescript; do
  if [ -f "$DEST/$stray" ]; then
    rm -f "$DEST/$stray"
    ok "Removed stray '$stray' from the Scripts folder"
  fi
done

# --- config bootstrap (never clobber an existing config) ---
mkdir -p "$CONF_DIR"
if [ -f "$CONF" ]; then
  ok "Config already present (left untouched): $CONF"
else
  cp "$SRC/bibsummary.conf.example" "$CONF"
  chmod 600 "$CONF"
  ok "Config created: $CONF"
fi

# --- dependency checks (warn only; install can still complete) ---
say ""
say "Checking dependencies..."
missing=""
if command -v curl >/dev/null 2>&1; then ok "curl"; else warn "curl not found"; missing="$missing curl"; fi
if command -v jq   >/dev/null 2>&1; then ok "jq";   else warn "jq not found";   missing="$missing jq"; fi
if command -v pdftotext >/dev/null 2>&1; then
  ok "pdftotext (PDF text extractor)"
elif command -v swift >/dev/null 2>&1; then
  ok "swift (PDFKit fallback extractor)"
else
  warn "no PDF text extractor found"
  missing="$missing poppler"
fi

# --- summary / next steps ---
say ""
if [ -n "$missing" ]; then
  say "Some tools are missing:${missing}"
  say "Install them (Homebrew):  brew install jq poppler"
  say ""
fi
say "Done. Next steps:"
say "  1. Edit your config:   $CONF"
say "     Set PROVIDER, the matching model, and your API key."
say "  2. In BibDesk, select a publication that has a linked PDF."
say "  3. Run 'BibSummary' from BibDesk's Scripts menu (page-shaped icon)."
say "     (You can assign it a keyboard shortcut there too.)"
