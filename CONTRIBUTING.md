# Contributing

Fork this repository and open a pull request against `main`. For a larger feature or a change to the scanning workflow, open an issue first so the implementation can be discussed.

## Build and test

Use a Mac with Xcode 27 and its command-line tools. The app builds with Swift Package Manager.

```sh
swift test
./scripts/build-app.sh --debug
open ".build/I Still Scan Debug.app"
```

The debug app has a **Window → Component Gallery** with sample pages for checking the interface. Indra OCR is optional for building and running the test suite. For OCR development, see the [local setup](docs/usage.md#run-on-your-mac).

Run the full suite on your Mac for changes to redaction. Hosted GitHub Actions skips the live Apple Vision text recognition check `RedactionTests/testMCPRedactionSearchRequiresReviewBeforeOutput`, which depends on the macOS OCR backend finding the text in the fixture.

When a change affects scanner capture, note the scanner model, connection type, macOS version, and what you tested. For PDF or OCR changes, use a small synthetic document that reproduces the issue. Generated files belong under `.build/`.

In the pull request, explain the user-visible change and how you tested it. If hardware or a connected MCP client is needed to reproduce the result, include that context. Follow the [code of conduct](CODE_OF_CONDUCT.md) in project discussions.
