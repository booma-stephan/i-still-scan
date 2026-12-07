<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/branding/logo-dark.png">
    <img alt="I Still Scan" src="docs/branding/logo-light.png" width="460">
  </picture>
</h1>

**For the paperwork that still shows up on paper.**

I Still Scan is a native Mac app for everyday paperwork. File a stack of official letters, fill in and sign a form, or get a month of receipts ready for your accountant.

[Download for Mac](https://github.com/booma-stephan/i-still-scan/releases/latest) · [Build from source](#build-from-source) · [User guide](docs/usage.md) · [MCP setup](docs/usage.md#connect-an-agent) · [Try a sample](#try-a-sample-batch)

Signed download for Apple silicon and macOS 15+ · MIT-licensed app source

![I Still Scan development build showing five fictional pages, with a fee notice selected](docs/media/workspace.png)

## Features

- **Scan a stack or bring your own pages.** Use a compatible flatbed or document feeder, import images and PDFs, or scan with a nearby iPhone or iPad. Use automatic duplex on supported scanners or pair two passes from a single-sided feeder.
- **Sort and clean up batches.** Reorder pages, review likely blank pages, and crop, rotate, or straighten scans before export.
- **Fill in, sign, and redact.** Place text directly on the page, reuse a locally saved signature, add sticky notes, or redact sensitive details in the exported copy.
- **Make scans searchable.** Add a searchable text layer with optional on-device Indra OCR on Apple silicon.
- **Save just the pages you need.** Export a whole document or selected pages, reuse filename and compression presets, and send PDFs through the macOS share menu.

## Work with an AI assistant over MCP

Connect Codex, Claude Desktop, or another compatible local MCP client. An assistant can start a scan, read page text, send filename and redaction suggestions for review, and export the current batch to a folder you choose.

For a single document, the assistant can send its suggested name directly to the **Rename** dialog for you to review and apply. For a mixed batch, ask it to propose page groups and filenames, then save the groups you select.

OCR runs on your Mac. When a connected client requests text, the app sends that text to the client, whose model may process it off-device. [Set up a local MCP client](docs/usage.md#connect-an-agent).

In this 33-second demo, Codex reads the sample batch, groups the pages, and sends a filename to I Still Scan for review.

https://github.com/user-attachments/assets/c6d1b3ce-14d2-4f78-ba63-25f988981758

[Demo video (MP4)](docs/media/i-still-scan-mcp-demo.mp4)

![Rename dialog showing the filename suggested by Codex and the Apply button](docs/media/filename-review.png)

## Try a sample batch

The [sample PDF](docs/samples/everyday-paperwork.pdf) contains five pages of fictional paperwork in German. Download it and choose **Import Files** in the app. You can try the workflow without a scanner.

1. Select the two pages of the fee notice, then choose **Page Tools → Save Selected Pages…** to make a PDF for filing.
2. Open **Markup** on the form to add text and a practice signature. Select the two receipts to export them together for an accountant.
3. To try OCR or MCP text retrieval with this image-based sample, enable bundled Indra OCR. In a connected client, ask “Read this batch. Suggest which pages belong together and a filename for each group.” Review the suggestions, then choose which pages to save. [OCR setup](docs/usage.md#bundled-indra-ocr)

<img src="docs/media/markup.png" width="480" alt="A fictional room-use form open in I Still Scan with the Text, Note, Sign, and Redact tools visible">

## Will it work with my scanner?

I Still Scan uses macOS Image Capture to discover scanners. Check that your scanner appears in Apple's **Image Capture** app, then look for it under **Scan Setup** in I Still Scan. Feeder and duplex options depend on what the scanner reports.

We tested a **Brother DCP-9022CDW** at 300 dpi, paired two single-sided feeder passes, and verified the page order and searchable text in the exported PDF. [Read the test notes](docs/usage.md#scanner-integration-evidence). If you run into trouble with your scanner, [report the model and connection type](https://github.com/booma-stephan/i-still-scan/issues/new/choose).

## Install on your Mac

Download the signed DMG for Apple silicon and macOS 15 or later. Open it and drag **I Still Scan** to **Applications**. On first launch, **Agree and Enable OCR** activates the bundled Indra 1.2.0 engine for offline recognition. **Not Now** lets you continue with OCR disabled. [Download the DMG](https://github.com/booma-stephan/i-still-scan/releases/latest)

## Build from source

The source build requires macOS 14 or later and uses Xcode 27 and Swift Package Manager.

```sh
./scripts/build-app.sh
open ".build/I Still Scan.app"
```

See the [user guide](docs/usage.md) for scanner, OCR, and export setup.

## Contribute

See [Contributing](CONTRIBUTING.md) to build, test, report an issue, or submit a pull request. Use the [security policy](SECURITY.md) for private vulnerability reports.

The app source is licensed under the [MIT License](LICENSE). Indra OCR and its model weights retain their [separate terms](THIRD_PARTY_NOTICES.md).
