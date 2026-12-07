# Third-party licenses

The [MIT license](LICENSE) covers the original I Still Scan source. Third-party components retain their own licenses.

| Component | Terms |
| --- | --- |
| Model Context Protocol Swift SDK | The pinned SDK release includes Apache-2.0 and MIT terms as described in its [license](https://github.com/modelcontextprotocol/swift-sdk/blob/0.12.0/LICENSE). SwiftPM resolves the SDK and its dependencies using `Package.resolved`. |
| Indra OCR code | Apache-2.0. The DMG bundles [Indra OCR 1.2.0](https://pypi.org/project/indra-ocr/1.2.0/) and includes the [Indra code license](https://github.com/datalab-to/indra/blob/v1.2.0/LICENSE). |
| Indra OCR model weights | The DMG bundles Datalab's unmodified [Indra OCR weights](https://huggingface.co/datalab-to/indra-ocr/tree/a04fa100e778192aa54d040a983983c6d3ee4ce5) and a copy of the [modified OpenRAIL-M license](https://github.com/datalab-to/indra/blob/v1.2.0/MODEL_LICENSE). The license sets terms for use, redistribution, and OCR output, including attribution and share-alike. |

Keep the applicable license and attribution files with any components you redistribute.
