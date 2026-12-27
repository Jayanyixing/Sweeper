#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
for python in "$HOME/.local/bin/python3" /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
    if [[ -x "$python" ]] && "$python" -I -B -c 'import tomllib' 2>/dev/null; then
        exec "$python" -I -B Tools/接入助手.py "$@"
    fi
done
echo "接入助手需要 Python 3.11 或更新版本。登记服务本身使用系统 Python。"
exit 1
