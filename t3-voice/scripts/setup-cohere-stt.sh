#!/bin/bash
set -euo pipefail

data_dir="$HOME/.local/share/t3-voice"
venv="$data_dir/cohere-stt-venv"

if [[ ! -x "$venv/bin/python3" ]]; then
    python=/opt/homebrew/bin/python3.13
    [[ -x "$python" ]] || python=python3.13
    mkdir -p "$data_dir"
    "$python" -m venv "$venv"
fi

"$venv/bin/python3" -m pip install --upgrade 'pip>=25'
"$venv/bin/python3" -m pip install \
    "transformers[torch,audio] @ git+https://github.com/huggingface/transformers" \
    soundfile
"$venv/bin/python3" -c "import torch, transformers; assert 'cohere_asr_v2' in transformers.models.auto.configuration_auto.CONFIG_MAPPING_NAMES; print('cohere-stt-venv ready (mps=' + str(torch.backends.mps.is_available()) + ')')"
