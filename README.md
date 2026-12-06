# I Still Scan

A Mac app for everyday paperwork. Scan official letters you need to file, fill in and sign documents, and prepare receipts to send to your accountant.

- **Scan a stack.** Capture pages from a compatible scanner and pair front and back passes when the feeder scans one side at a time.
- **Get the document ready.** Add existing images or PDFs, put pages in order, and add text or a signature.
- **Save or send it.** Export a PDF, add searchable text with optional local OCR, or share it from macOS.

## Build from source

The app is in active development. It targets macOS 14 or later and is developed with Xcode 27 and Swift Package Manager.

```sh
./scripts/build-app.sh
open ".build/Scan Desk.app"
```

The current development build appears as **Scan Desk** on your Mac. See the [user guide](docs/usage.md) for OCR setup, scanner workflows, and PDF export.

## Connect an assistant

The optional local MCP server lets compatible clients such as Codex and Claude Desktop start a scan, read page text, suggest a filename for review, or export the current document to your chosen folder. See the [MCP setup](docs/usage.md#connect-a-local-mcp-client). OCR runs locally, and a connected client receives recognized text when it requests it.

## Contribute

See [Contributing](CONTRIBUTING.md) to build, test, report an issue, or submit a pull request. Use the [security policy](SECURITY.md) for private vulnerability reports.

The app source is licensed under the [MIT License](LICENSE). Indra OCR and its model weights retain their [separate terms](THIRD_PARTY_NOTICES.md).
