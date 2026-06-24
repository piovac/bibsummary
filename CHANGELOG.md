# Changelog

All notable changes to BibSummary are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-06-24

### Added
- **Truncation visibility.** Each summary's header now records how much source text
  was used (e.g. "sent 50,000 of 402,342 characters — truncated") and the BibDesk
  dialog warns when the model only saw part of a paper, so silently summarizing a
  long PDF from its opening pages no longer goes unnoticed. The helper exposes the
  counts via an opt-in `BIBSUMMARY_EMIT_STATS=1` stdout line (plain CLI use is
  unchanged).
- **Config profiles.** The BibDesk run now opens a start dialog: **Run** uses the
  default `config.conf`, while **Config…** lists the `*.conf` profiles in
  `~/.config/bibsummary/` and runs the chosen one for that run only (via the
  `BIBSUMMARY_CONF` environment variable). A new `promptForProfile` property in
  `bibsummary.applescript` disables the dialog.
- **Configurable network timeout** via `HTTP_TIMEOUT` (seconds). When unset, the
  built-in per-provider defaults apply (180 for anthropic/openai, 300 for ollama).
- **Diagnostics logging.** Setting `BIBSUMMARY_DEBUG=1` appends progress,
  request/response sizes, and the HTTP status to a logfile (`/tmp/bibsummary.log`
  by default, or `BIBSUMMARY_LOG`) — useful under BibDesk, where stderr is hidden
  unless the whole run fails.
- `bibsummary.conf.example` now documents `HTTP_TIMEOUT`, `BIBSUMMARY_DEBUG`, and
  `BIBSUMMARY_LOG`.
- README sections on long papers, config profiles, and debugging.

### Changed
- **Request body is sent over stdin** (`curl --data @-`) instead of as a
  command-line argument. Large extracted text no longer risks exceeding the OS
  argument-length limit (`ARG_MAX`), which previously failed instantly on big
  inputs before any request was made.
- **Clearer API error reporting.** The helper now captures the HTTP status code
  and distinguishes transport failures ("could not reach …"), HTTP 4xx/5xx errors
  (shown with the provider's actual error body), and unparseable responses —
  replacing the single vague "could not parse a reply" message. Error bodies are
  shown up to 500 characters (was 200).
- **No more silent exits.** An `ERR` trap reports an unexpected failure as
  "ERROR: unexpected failure at line N (exit C)" instead of aborting with no
  message under `set -e`. Guarded failures (`if` / `||` / `&&`) are unaffected.

## [0.1.0] - 2026-06-20

### Added
- Initial release. BibDesk script that extracts text from the selected
  publication's linked PDF and summarizes it as a linked Markdown file, with
  support for the Anthropic, OpenAI, and Ollama providers configured via a shell
  config file.
