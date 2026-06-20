# BibSummary

Summarize the linked PDF of the selected publication(s) in [BibDesk](https://bibdesk.sourceforge.io/) and attach the summary back to the entry as a linked Markdown file. Works with **Anthropic**, **OpenAI**, or a **local Ollama** model — chosen in a small config file.

The AppleScript is a thin wrapper: it grabs the selected entry's cite key, title, and linked PDF, hands them to a shell helper that does the text extraction and LLM call, then links the resulting `.md` back onto the entry.

## Requirements

- macOS with BibDesk
- `curl` and [`jq`](https://jqlang.github.io/jq/) — install jq with `brew install jq`
- A PDF text extractor, either:
  - `pdftotext` (recommended): `brew install poppler`, **or**
  - Xcode command line tools (provides `swift`): `xcode-select --install`
- For Anthropic/OpenAI: an API key. For Ollama: a running local instance.

## Install

### Quick install (recommended)

From the project folder:

```bash
chmod +x install.sh   # only needed once (downloads don't preserve the execute bit)
./install.sh
```

This compiles the AppleScript into BibDesk's Scripts folder, places the helper in a sibling support folder, creates your config (without overwriting an existing one), and checks dependencies. Then edit the config it prints and you're set.

### Manual install

The helper and the compiled script go in **two different places** — this matters, because BibDesk lists every file in its Scripts folder as a menu entry, so only the compiled `.scpt` belongs there.

1. Compile the AppleScript into BibDesk's Scripts folder:

   ```bash
   mkdir -p ~/Library/Application\ Support/BibDesk/Scripts
   osacompile -o ~/Library/Application\ Support/BibDesk/Scripts/BibSummary.scpt bibsummary.applescript
   ```

   (Or open `bibsummary.applescript` in **Script Editor** and save it as a Script into that folder.)

2. Put the helper in the sibling support folder (NOT the Scripts folder):

   ```bash
   mkdir -p ~/Library/Application\ Support/BibSummary
   cp bibsummary.sh ~/Library/Application\ Support/BibSummary/
   chmod +x ~/Library/Application\ Support/BibSummary/bibsummary.sh
   ```

3. Create your config:

   ```bash
   mkdir -p ~/.config/bibsummary
   cp bibsummary.conf.example ~/.config/bibsummary/config.conf
   chmod 600 ~/.config/bibsummary/config.conf
   ```

   Then edit `~/.config/bibsummary/config.conf` — set `PROVIDER`, the matching model, and your API key.


## Usage

1. Select one or more publications in BibDesk (each must have a linked PDF).
2. Run **BibSummary** from BibDesk's **Scripts menu** (the page-shaped icon). You can assign it a keyboard shortcut there too.
3. A notification reports progress. Each summary is written next to its PDF as `<citekey>-summary.md` and linked onto the entry, so it shows up in the entry's file list.

## Choosing a provider

Set `PROVIDER` in the config to one of:

| Provider    | Needs            | Notes                                                            |
|-------------|------------------|-----------------------------------------------------------------|
| `anthropic` | `ANTHROPIC_API_KEY` | Cloud. Set `ANTHROPIC_MODEL` (e.g. `claude-opus-4-8`).        |
| `openai`    | `OPENAI_API_KEY`    | Cloud. Set `OPENAI_MODEL` to a model your key can access.     |
| `ollama`    | Ollama running locally | Fully local & private — no key, no data leaves your machine. |

For Ollama: install from [ollama.com](https://ollama.com), pull a model (`ollama pull llama3.1`), and make sure it's running. Point `OLLAMA_HOST` at it if it's not on the default `http://localhost:11434`.

## Customizing the output

- **Summary style/length** — edit `PROMPT` in the config. The sections, tone, and length are all driven from there.
- **How much text is sent** — `MAX_CHARS` (default 50000). Lower it to cut cost; raise it for long papers.
- **Summary length** — `MAX_OUTPUT_TOKENS` (default 4096). Raise it if summaries come out cut off mid-sentence. Applies to `anthropic` and `ollama`; OpenAI uses its model default.
- **Where files land** — `OUTPUT_DIR` (`alongside` the PDF, or a fixed folder path).

## How linking and auto-filing work

The summary `.md` is always written **next to the PDF** and linked to the entry explicitly (`add … to linked files`). This step does not depend on any BibDesk auto-file setting — the file is created in a permanent, valid location and linked there regardless.

After linking, the script calls BibDesk's `auto file` on the entry (controlled by the `autoFileAfterLinking` property at the top of the AppleScript, default `true`). That's what renames the summary to match your library's local-file format — which is why the `.md` ends up named like the PDF.

What happens in different setups:

- **You use auto-file (papers folder configured):** the summary is renamed/placed per your format, alongside the PDF. This is the typical experience.
- **You don't use auto-file, or no papers folder is set:** the `auto file` call is wrapped in a `try`, so it's harmlessly skipped. The summary just stays as `<citekey>-summary.md` next to the PDF, still linked. Nothing fails.
- **Heads-up:** `auto file` files *all* of an entry's linked files, not only the new summary. So if your PDFs are **not** already auto-filed, leaving this on can move the original PDF into your papers folder too. If you don't want anything moved (and prefer the explicit `-summary` filename), set `autoFileAfterLinking` to `false` in `bibsummary.applescript` and re-run `./install.sh`.

## Troubleshooting

- **"No PDF text extractor found"** — install poppler (`brew install poppler`) or the Xcode command line tools.
- **"Extracted no text"** — the PDF is likely a scan with no text layer. OCR it first (e.g. with `ocrmypdf`) and retry.
- **"Provider returned: …"** — the API rejected the request; the message comes straight from the provider (bad key, unknown model, rate limit, etc.).
- **Summary is cut off mid-sentence** — the model hit its output limit. Raise `MAX_OUTPUT_TOKENS` in the config (default 4096). The helper also prints a truncation warning to stderr when this happens.
- **Nothing happens / wrong tool path** — BibDesk launches scripts with a minimal `PATH`; the helper adds `/opt/homebrew/bin` and `/usr/local/bin`. If your tools live elsewhere, adjust the `export PATH=` line near the top of `bibsummary.sh`.
- **Long PDFs feel slow** — the run blocks BibDesk's UI until the model responds. That's expected for v1; the notification fires when done.

## Privacy

API keys live only in your local config file (keep it `chmod 600`). With the `ollama` provider, the PDF text and summary never leave your machine.

## Notes

- Tested against the request/response shapes of the Anthropic Messages API, OpenAI Chat Completions, and the Ollama `/api/chat` endpoint. Provider APIs change; if a call starts failing, check the provider's current docs and the model name in your config.
- This uses extracted **text** for all providers (uniform behavior, and required for local models). If you only ever use Anthropic, you could adapt the helper to send the PDF natively for better handling of figures and tables.

## License

MIT — see [LICENSE](LICENSE). Use it, fork it, ship it.
