#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
export UV_CACHE_DIR="$PWD/.build/uv-cache"
uv venv --allow-existing --python 3.13 .build/indra
uv pip install --python .build/indra/bin/python 'indra-ocr==1.2.0'
HF_HOME="$PWD/.build/indra-models" .build/indra/bin/python - <<'PY'
from indra_ocr.models import model_dir

print(model_dir(math=False))
PY
