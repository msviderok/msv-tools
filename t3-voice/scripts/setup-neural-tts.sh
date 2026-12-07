#!/bin/bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
data_dir="$HOME/.local/share/t3-voice"
venv="$data_dir/tts-venv"

if [[ ! -x "$venv/bin/python3" ]]; then
    python=/opt/homebrew/bin/python3.13
    [[ -x "$python" ]] || python=python3.13
    mkdir -p "$data_dir"
    "$python" -m venv "$venv"
fi

# Older pip releases cannot parse the dependency markers in mlx-audio.
"$venv/bin/python3" -m pip install --upgrade 'pip>=26.3'
"$venv/bin/python3" -m pip install 'mlx-audio==0.6.9' soundfile imageio-ffmpeg
"$venv/bin/python3" "$script_dir/tts-server.py" --check "$@"
