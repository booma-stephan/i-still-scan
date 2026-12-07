# Direct distribution on macOS

The bundled build targets Apple silicon on macOS 15 or later. It includes the pinned Python runtime, Indra OCR 1.2.0 and the model weights. On first launch, **Agree and Enable OCR** selects bundled Indra and enables it for offline recognition. **Not Now** lets the user continue without enabling it. An existing engine override is managed in **Settings → OCR**.

## Set up signing and notarization

1. Install a **Developer ID Application** certificate and its private key from the Apple Developer team that will publish I Still Scan. Check the full identity name with `security find-identity -v -p codesigning`. [Apple Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates)
2. Save an Apple notarization credential in the local Keychain. With an app-specific password, run the following command and enter the password at the prompt. Apple also supports a team App Store Connect API key. [Apple notarytool authentication](https://developer.apple.com/documentation/technotes/tn3147-migrating-to-the-latest-notarization-tool)

   ```sh
   xcrun notarytool store-credentials i-still-scan --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
   ```

3. Set the full signing identity and profile in the release shell. The preflight checks both credentials with a read-only notarization history request, then exits without building anything.

   ```sh
   export DEVELOPER_ID_APPLICATION='Developer ID Application: NAME (TEAM_ID)'
   export NOTARY_PROFILE='i-still-scan'
   ./scripts/package-release.sh --preflight
   ```

## Prepare the bundled app

Run `./scripts/setup-ocr.sh` on Apple silicon to provision the pinned runtime and model revision. For a local app-only check, run `./scripts/build-app.sh --bundled-indra-app`. The app bundle is staged separately and the command prints its path. Use a clean test account for first-launch checks so it has no existing draft, preferences, or OCR cache.

Review the model redistribution and downstream use terms before publishing the bundled build, including attribution and share-alike terms for OCR output in searchable PDFs. The app includes the full model license and asks for acceptance before using the bundled engine. [Indra 1.2.0 model license](https://github.com/datalab-to/indra/blob/v1.2.0/MODEL_LICENSE) · [Third-party notices](../THIRD_PARTY_NOTICES.md)

## Build and verify the release

Run `./scripts/package-release.sh --dmg` from the source revision you intend to tag. The script uses `uv` to run a pinned version of `dmgbuild` for the Finder installer layout. It signs the app, MCP helper, bundled OCR runtime, and DMG with the configured Developer ID. It submits the DMG to Apple and only places the DMG and SHA-256 checksum in `.build/distribution/` after Apple accepts it, the ticket is stapled and validated, and Gatekeeper accepts the disk image. The submission result and any available Apple log are kept in `.build/distribution/notary/`. [Apple’s direct distribution workflow](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

Before publishing on GitHub Releases, test the exact stapled DMG as a downloaded file on a clean Apple silicon Mac or VM running a supported macOS version. Copy the app to Applications and confirm it opens through Gatekeeper. Check that the **Not Now** path leaves bundled OCR disabled and that accepting the terms enables it without an external Python install or model download. Import the fictional sample with the network disconnected and verify searchable export. With an approved MCP client, confirm the shipped helper connects, returns recognized text, and sends a filename to the review dialog. Attach the verified DMG and checksum to a release tagged at the matching source revision.

Running `./scripts/package-release.sh` without arguments retains the unbundled ZIP workflow. `UNIVERSAL=1` applies to that ZIP workflow.
