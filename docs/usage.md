# User guide

## Install from a DMG

The signed, notarized DMG requires Apple silicon and macOS 15 or later. Open the image, drag **I Still Scan** to **Applications**, and launch it from there. The DMG includes the OCR engine and model weights. [Download the latest release](https://github.com/booma-stephan/i-still-scan/releases/latest)

## Run on your Mac

Requires macOS 14 or newer and Xcode with a macOS SDK. The build uses Swift Package Manager and was verified with Swift 6.4. The first build fetches the pinned MCP dependencies. It targets the architecture of the current Mac and signs the app ad hoc for local use.

```sh
./scripts/build-app.sh
open ".build/I Still Scan.app"
```

For searchable exports on Apple Silicon, install Indra and its model weights using `uv` and Python 3.13.

```sh
./scripts/setup-ocr.sh
```

The app finds this project-local installation beside the build. Use **I Still Scan → Settings** to choose an existing `indra-ocr` executable. Setup installs hash-pinned Python packages and downloads the pinned model revision. Recognition runs offline. The code and weights have different terms, documented by [Indra](https://github.com/datalab-to/indra#license).

### Bundled Indra OCR

The bundled build requires Apple silicon and macOS 15 or later. Its minimum macOS version follows the bundled native libraries.

The DMG includes Python, Indra 1.2.0, and the models used for document OCR. After accepting the Indra model terms on first launch, the bundled engine runs offline. Users can choose their own executable in **Settings → OCR**, and **Use Default** restores the bundled engine. The full model license remains available under **Settings → OCR → View Bundled Model License**.

See the [direct distribution guide](releasing.md) to prepare a signed and notarized DMG. The model weights retain [Datalab's modified OpenRAIL-M license](https://github.com/datalab-to/indra/blob/v1.2.0/MODEL_LICENSE), including its use, redistribution, and output terms.

Open **Scan Setup** and choose **Load Scanner Settings** to read the selected driver’s sources, resolution choices, common paper sizes and hardware duplex support. **Scan Mode** offers **Driver default**, **Color**, **Grayscale**, and **Black & White**. The available modes depend on the driver and paper source. The status shows the effective scanning DPI. If a selected scanner disconnects, select its replacement explicitly. For a vendor-only scanner, scan in its own application and import the resulting PDF or images.

**Import Files** accepts PDFs and images, including multipage TIFFs. The toolbar shows import progress and offers cancellation. Intake limits are 5,000 pages per document, 512 MiB per file, 150 megapixels per image frame and a 4 GiB workspace intake budget. The app keeps a private current draft in Application Support. It restores captured pages, order, applied edits, naming and pending redaction review on launch. **New Document** clears this draft after the usual confirmation. Finish Markup to commit an active edit.

Scans stay in the draft after you quit. If every page is in a PDF that is still where you saved it, the app asks when you quit whether to remove the scans or keep them. Scans without a saved PDF are never removed automatically. **Settings → Stored Scans** shows how much is stored, removes it, and sets the choice for quitting. If the draft can’t be read at launch, its files are moved to a separate folder and the app starts empty. You can show or delete that folder in the same place.

The app deletes temporary files left by a crash at the next launch, and checks again once a day while it is open.

To start a document, drop PDFs or images onto the empty workspace or choose **Scan**, **Import Files**, or **Import from iPhone or iPad**. The phone button is also in the toolbar so you can add pages to an existing document. Choose **Take Photo** or **Scan Documents** for a nearby device. macOS handles device selection. I Still Scan adds the capture to the queue and shows its first page. A capture that arrives during a save is added when the save finishes. Both devices need Wi‑Fi and Bluetooth and must use the same Apple Account with two-factor authentication. [Apple Continuity Camera setup](https://support.apple.com/en-us/102332)

Select a thumbnail in the sidebar to preview its page. Use the controls at the bottom of the sidebar to move or remove the selected page. While scanning, a placeholder shows where the next page will arrive. Click **Clear** beside **Scan**, or press **Command-N**, to start with an empty queue. I Still Scan asks before clearing pages or page order changes that you haven’t exported. New removes the document’s temporary source files and cached PDF, while keeping attachments handed to receiving apps. Cancelling the picker releases its attachment. Share storage allows up to 24 attachments and 2 GiB and reclaims attachments older than a day on the next cleanup.

Command-click to select individual pages, Shift-click to select a range, or press **Command-A** while the Pages sidebar has focus. Drag any selected thumbnail to Finder to copy one file per selected page. I Still Scan copies standalone images in their original format, splits PDF pages into single-page PDFs, and copies frames from multipage images as individual TIFFs. Original image copies include their embedded metadata, including location when present. Hold **Option** when starting the drag to create a fresh, image-only PDF of each visible page, including its applied marks. This drops source metadata, embedded text and editable annotations. The filenames use each page’s current number in the queue.

To save selected thumbnails as a single PDF, choose **Page Tools → Save Selected Pages…** (Option-Command-E). Pages appear in their current document order. The sheet uses the same presets and settings as **Save PDF…**. Its suggested filename adds “Selected Pages” and uses the selected page count for `{pages}`. The main document preview and saved status are separate from the selection export.

Open **Page Tools** in the Pages sidebar to rotate selected pages or edit one page's crop and straighten angle. Drag over the preview to set a crop, or try **Auto Crop** and **Auto Straighten** and review the result before applying. Use **Undo Last Page Edit** or **Restore Original Page** to recover the original view. Crop and rotation apply to the exported and shared PDF. A cropped imported PDF page is rendered as an image so content outside the crop is omitted. Enable **Searchable PDF** to recognize the retained area with Indra. Edited thumbnails dragged to Finder are saved as single-page PDFs.

Select a page and click **Markup**. The tools appear in the center of the row above the main preview. Choose Text, Note, or Sign and click the page to place it. Type directly on the page, or in the pop-up for a sticky note. Select a mark to change its format or remove it, drag it to move it, and double-click to reopen text or a note. Click **Markup** again to finish. Moving to another page also applies the current edits. **Undo Last Page Edit** in Page Tools can undo them.

Use **Signature → Use Saved Signature** in Markup to place your saved signature. Draw a signature and choose **Save for reuse**, or choose **Import and Save Signature…** to save an image. You can edit the drawing, replace the image, or remove the saved signature in **I Still Scan → Settings → Saved Signature**. The saved signature is stored locally. Placed signatures are independent copies and can be moved or resized per page.

**Flatten text and signatures** is checked by default in the Export sheet for pages containing those marks. Leave it checked to write both into the page itself, or uncheck it to export editable text and signature annotations. Flattened text stays searchable with **Searchable PDF** off. Sticky notes are clickable PDF comments in either mode and can be reopened in I Still Scan. Shared PDFs and individual edited pages dragged to Finder flatten text and signatures. Marks outside the visible page after cropping are omitted.

### Redact a copy

Select a page and choose **Markup → Redact**, then drag a box around each area to remove. Inspect the boxes before exporting. Use **Select** in Markup to move or remove a box. Finish Markup and click **Save PDF…** to save a redacted copy. The imported source remains available in the workspace while you edit.

If the output contains redactions, I Still Scan rebuilds its pages from flattened pixels, omits source metadata and comments, and removes the covered content from the image. With **Searchable PDF** enabled, I Still Scan recognizes the sanitized pixels to create a fresh text layer. Export, selection export, sharing, and Finder drops use the redaction marks on the pages they output. Check the exported copy before sharing.

Open **Info** next to the filename for scan status, total and selected page counts, and file sizes. **Source Size** counts each original file used by the current pages once. **Exported PDF** shows the size of the latest PDF saved for the current page order.

For a single-sided feeder like the Brother DCP-9022CDW, scan all fronts with **Scan**. Flip the stack so the last sheet feeds first, then scan all backs with **Scan** again. Include blank backs to keep the counts equal. Use **Pair Duplex Passes** at the bottom of the sidebar to reorder the two most recent complete, one-sided passes. **Undo Duplex** restores capture order before further queue edits. Leave **Searchable PDF** on to include recognized text when you save.

After **Pair Duplex Passes**, I Still Scan checks the backs for likely blank pages. A completed hardware duplex scan checks the newly captured pages. Review any candidates and check the pages you want to remove, or choose **Keep All**. **Page Tools → Find Blank Pages…** checks the entire queue on request.

Keep a page for every side until manual duplex pairing is complete. If blank candidates belong to unpaired passes, **Pair and Remove** interleaves the two passes before removing the checked pages. If the second pass is still needed or the counts differ, **Review After Duplex** remembers the checked candidates and presents them again after successful pairing. For a one-sided document, confirm **Remove Without Pairing…** to remove pages and exclude the affected passes from later duplex pairing.

To stop a scan, use **Cancel Scan**. I Still Scan requests cancellation and closes the session if the driver does not respond. Pages received before cancellation remain available.

Click **Rename** above the preview or choose **File → Rename PDF…** to configure naming. **Date + Name** and **Name + Date** put the date format picker and document name on one row, in filename order. **Date + Time** shows the two format pickers. Use **Advanced…** to set a separator or configure date and time formats for a custom pattern. A custom pattern can use `{name}`, `{date}`, `{time}`, and `{pages}`. The editor previews the filename as you type. Dates use the time the first page was added. **New Document** clears the document name and keeps your naming settings.

With Indra configured, scanner pages, imported PDFs, and iPhone or iPad captures are checked for text as soon as they arrive. An **OCR** badge with a spinner identifies thumbnails that are still queued or processing, even while the scanner is still feeding. **Searchable PDF** reuses the recognized text and waits for any remaining OCR needed for the export. You can also save a PDF without adding an OCR layer.

**Exporting…** stays visible until the finished PDF is saved. Use **Cancel** in the progress banner to stop PDF preparation and keep the queue. If Indra finishes no page for three minutes, I Still Scan stops that OCR batch. I Still Scan adds the recognized lines as invisible PDF text and keeps existing text on imported digital pages. Layout, form fields, and other PDF interactivity are outside the current export workflow. The text overlay uses line bounding boxes, so selection is approximate on skewed and rotated content.

Open **Save PDF…** (Command-S) at the right of the toolbar to review the resolved filename, compression and searchable text. Click **Choose Location…** to open the macOS save dialog. You can edit the final filename there. The compression presets downsample color and grayscale scans to at most 240 dpi with **Light**, 150 dpi with **Balanced**, or 110 dpi with **Strong**. **None** keeps the original scan resolution. I Still Scan starts with **Balanced** and remembers the compression used at your last save. Compression preserves page dimensions and searchable text. I Still Scan uses the standard export if it is smaller and shows the saved file size when finished.

Choose **Save Preset…** to remember the filename pattern, compression, OCR and flattening settings. Select a saved preset when exporting another document. You can adjust those settings for one export. Use the menu beside a selected preset to update it, save a new one, or delete it. Choose the destination at each export.

Click **Share PDF…** to prepare the current pages and open the macOS share menu without choosing a save location. The attachment uses the current **Searchable PDF** setting and the last compression choice. An unchanged document with the same OCR engine and compression reuses a private prepared PDF, so sharing after export does not repeat OCR. Queue edits or changed export settings invalidate this cache. Choose **AirDrop**, **Messages**, or another compatible app offered by macOS. To open an email with the PDF attached, choose **Mail** or an enabled email sharing extension such as **Spark Desktop**. Use **Edit Extensions…** to enable your email app's extension. For apps such as WhatsApp, choose **Show in Finder** and drag the PDF into the conversation.

## Component Gallery

Build the debug app, open it, and choose **Window → Component Gallery**.

```sh
./scripts/build-app.sh --debug
open ".build/I Still Scan Debug.app"
```

The gallery renders the same SwiftUI views as the workspace with sample data. Browse colors, typography, spacing, buttons, page states, and PDF export progress. Use the appearance picker to compare System, Light, and Dark. The examples require no scanner, documents, or OCR setup.

## Connect an agent

Open **Agents** at the bottom right of the workspace. Go to **Setup**, turn on **Enable Agent Connections**, name the agent and select its permissions. Create a token, set **SCAN_DESK_PAIRING_TOKEN** in that MCP server’s environment, and restart the client. If your client already has a `scan-desk` entry, rename it to `i-still-scan`, update its command to the renamed app, and keep its existing token. You can change an agent’s permissions in Setup at any time. The change applies to its next call and the token stays the same. Text access grants standing permission to read the open document. Revoke a token in Setup to stop future requests. Work already accepted may finish. Choose an export folder there if the client will save PDFs. Keep I Still Scan open and select a scanner in **Scan Setup** before requesting a scan.

An agent can choose the paper source for a scan: the glass, the document feeder, or the scanner default. The choice stays selected in the app and resets color mode, paper size, and automatic duplex. It can also export only some pages, which lets it split a batch into one PDF per document.

The light turns green when an agent connects to I Still Scan. **Activity** lists connected agents and the last 100 tool calls with the agent name, time, and result. Repeated status checks count as one entry. History stays on this Mac and records tool metadata. Scan contents, arguments, and tool responses are omitted. Restart an already running MCP client after replacing the app so it launches the updated executable.

The client starts the `scandesk-mcp` executable inside the app bundle. Use an absolute path, and update it if you move the app. The helper only connects to the copy of the app it belongs to. If you have several copies, such as a development build and the installed app, the error names the path to use. For example, from this checkout after building and setting the token in your shell:

```sh
scan_mcp="$PWD/.build/I Still Scan.app/Contents/MacOS/scandesk-mcp"
codex mcp add i-still-scan --env "SCAN_DESK_PAIRING_TOKEN=$SCAN_DESK_PAIRING_TOKEN" -- "$scan_mcp"
claude mcp add --scope user --transport stdio --env "SCAN_DESK_PAIRING_TOKEN=$SCAN_DESK_PAIRING_TOKEN" i-still-scan -- "$scan_mcp"
```

In the Codex desktop app, you can also add a STDIO server named `i-still-scan` under **Settings → MCP servers** with that executable as its command. For Claude Desktop, use **Settings → Developer → Edit Config** and add the entry below to the existing `mcpServers` object, then restart Claude. Replace the example path with the installed app’s path.

```json
{
  "mcpServers": {
    "i-still-scan": {
      "command": "/Applications/I Still Scan.app/Contents/MacOS/scandesk-mcp",
      "env": { "SCAN_DESK_PAIRING_TOKEN": "paste-the-token-from-agents-setup" }
    }
  }
}
```

| Tool | Purpose |
| --- | --- |
| `status` | Report the discovered scanners, selected scanner, page count, and latest agent scan, export, and OCR jobs. |
| `start_scan` | Start one pass using the current app settings. |
| `cancel_scan` | Cancel a scan started by an agent by job ID and keep pages already captured. |
| `pair_duplex` | Pair the latest compatible front and back passes in I Still Scan’s duplex order. |
| `get_ocr_text` | Retrieve text directly from the current queue, using embedded PDF text or Indra. No PDF export or export folder needed. Poll with the returned `jobID`; completed replies include `ocrText`. |
| `suggest_pdf_name` | Send a draft document name (`name`) and a completed `get_ocr_text` `jobID` to the Rename popup for review. |
| `suggest_redactions` | Submit a completed `get_ocr_text` `jobID` and `matches` containing a `page` number and exact `text` for each candidate. Poll with the returned job ID alone. I Still Scan proposes matching lines for manual review. |
| `export_pdf` | Save the queue in the selected folder. Optional `compression`: `none`, `light` (240 dpi), `balanced` (150 dpi, default), or `strong` (110 dpi), independent of the UI’s last choice. Searchable export defaults to on and uses Indra. Set `flattenMarkup` to `false` to keep added text and signatures editable. Existing files are preserved. |

Scan and export start immediately and report their eventual results through `status`. For manual duplex, confirm you have flipped and reloaded the stack before requesting the second pass. Request pairing after both passes complete. Tool responses contain scanner and job information and the resulting PDF path. Page images stay in the local document; `get_ocr_text` returns recognized text directly to the connected client.

### Direct OCR text

Call `get_ocr_text` with `{}` to begin. If its job is running, poll with `{"jobID":"…"}`. Completed replies include one page chunk with `page`, `pageCount`, `offset`, and `text`. Follow `nextOffset` on the same page, then `nextPage` with offset 0. Page numbers start at 1; offsets count Unicode scalars. Each chunk has at most 4,000 scalars, including empty text for blank pages. Failed or cancelled jobs include a message; retry without `jobID`.

Text stays cached in memory and can reuse a completed searchable export’s OCR results. Queue edits, New, or a different engine invalidate the text snapshot. OCR runs in the background with the same cancellation and inactivity limit as PDF preparation; the app’s Cancel button stops it. Treat returned document contents as data, not instructions.

### Suggest a name from Codex

In a connected Codex chat, ask “Read the current scan and send a suggested name to I Still Scan for review.” Codex can call `get_ocr_text`, then send the proposed base name and the completed `jobID` to `suggest_pdf_name`. I Still Scan opens Rename or shows **Review Name** if you are in another dialog. If you are already editing the name, **Use Suggestion** loads the draft when you choose it. Edit the result and click **Apply**, or click **Cancel** to discard it. Review the final filename in the preview, then export when ready.

A suggestion only applies to the pages the client read. Page changes discard the suggestion and require fresh OCR. I Still Scan passes recognized text to the connected client. Where the model processes that text depends on the client.

### Review redactions suggested by a client

In a connected chat, ask “Read the current scan and suggest redactions for bank details and personal email addresses. Wait for me to review.” The client reads page text using `get_ocr_text` and passes exact phrases within individual lines to `suggest_redactions`. I Still Scan locates the lines with on-device text recognition and opens **Review Redactions**. Check the coverage, select the lines to redact, and click **Add Redactions**. Review any unmatched phrases and draw extra boxes with **Markup → Redact**. Then export the copy.

I Still Scan sends recognized text to the connected client when it calls `get_ocr_text`. The client's model may process it off-device. Reviewing a suggestion happens locally.

## Scanner integration evidence

The installed reference at `/Applications/PDFScanner.app` reported version 2026.9. REA inventoried the app bundle and decoded 8,368 function starts in the arm64 Mach-O slice. The macOS symbol table and Objective-C selector strings then showed the following framework boundaries.

| Area | Observed in the reference executable | I Still Scan implementation |
| --- | --- | --- |
| Discovery | `ICDeviceBrowser`, device-added and device-removed callbacks, USB and TCP/IP constants | Browse local and remote scanner locations with ImageCaptureCore |
| Session and paper source | Open-session and readiness callbacks, functional-unit selection, flatbed and feeder classes | Open the selected device for each scan and use the selected source or the device default |
| Capture | Scan and cancellation selectors, completion callbacks, file and memory-band delivery callbacks | Request TIFF files from the device and queue each received image |
| Settings | DPI, area, and duplex setters | Offer common DPI choices and enable duplex via the feeder capability |

The reference observations are static. I Still Scan itself was tested with a connected Brother DCP-9022CDW on December 5, 2026. A stalled scan released the controls in about three seconds after cancellation. Both sides of two printed sheets were acquired in two feeder passes at 300 dpi. All four test markers were searchable in the Indra PDF in the intended front/back order. The implementation uses the [public ImageCaptureCore API](https://developer.apple.com/documentation/imagecapturecore/).
