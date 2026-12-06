<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/branding/logo-dark.png">
    <img alt="I Still Scan" src="docs/branding/logo-light.png" width="460">
  </picture>
</h1>

**For the paperwork that still shows up on paper.**

I Still Scan is a native Mac app for everyday paperwork. File a stack of official letters, fill in and sign a form, or get a month of receipts ready for your accountant.

## Features

- **Scan a stack or bring your own pages.** Use a compatible flatbed or document feeder, import images and PDFs, or scan with a nearby iPhone or iPad. Use automatic duplex on supported scanners or pair two passes from a single-sided feeder.
- **Sort and clean up batches.** Reorder pages, review likely blank pages, and crop, rotate, or straighten scans before export.
- **Fill in, sign, and redact.** Place text directly on the page, reuse a locally saved signature, add sticky notes, or redact sensitive details in the exported copy.
- **Make scans searchable.** Add a searchable text layer with optional on-device Indra OCR on Apple silicon.
- **Save just the pages you need.** Export a whole document or selected pages, reuse filename and compression presets, and send PDFs through the macOS share menu.

## Work with an AI assistant over MCP

Connect Codex, Claude Desktop, or another compatible local MCP client. An assistant can start a scan, read page text, send filename and redaction suggestions for review, and export the current batch to a folder you choose.

Try asking, “Read this batch and suggest a filename for each letter. Tell me which pages belong together.” Review the proposed groups and save each one using **Save Selected Pages**. For a single document, the assistant can send its suggested name directly to the **Rename** dialog for you to review and apply.

OCR runs on your Mac. When a connected client requests text, the app sends that text to the client, whose model may process it off-device. [Set up a local MCP client](docs/usage.md#connect-a-local-mcp-client).

## Build from source

The project is in active development and currently available as source. It targets macOS 14 or later and is developed with Xcode 27 and Swift Package Manager.

```sh
./scripts/build-app.sh
open ".build/Scan Desk.app"
```

This build appears as **Scan Desk** on your Mac. See the [user guide](docs/usage.md) for scanner, OCR, and export setup.

## Contribute

See [Contributing](CONTRIBUTING.md) to build, test, report an issue, or submit a pull request. Use the [security policy](SECURITY.md) for private vulnerability reports.

The app source is licensed under the [MIT License](LICENSE). Indra OCR and its model weights retain their [separate terms](THIRD_PARTY_NOTICES.md).
