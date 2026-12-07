#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
export UV_CACHE_DIR="$PWD/.build/uv-cache"
uv venv --allow-existing --python 3.13 .build/indra
uv pip install --require-hashes --only-binary :all: --python .build/indra/bin/python -r scripts/ocr-requirements.txt
env -u INDRA_OCR_MODEL_DIR HF_HOME="$PWD/.build/indra-models" .build/indra/bin/python - <<'PY'
from indra_ocr.models import model_dir

revision = "a04fa100e778192aa54d040a983983c6d3ee4ce5"
snapshot = model_dir(revision=revision, math=False)
if snapshot.name != revision:
    raise SystemExit("Unexpected Indra model snapshot")
print(snapshot)
PY
