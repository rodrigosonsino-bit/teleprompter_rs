#!/bin/zsh
cd "$(dirname "$0")" || exit 1
bash ./install.sh
echo ""
read -k 1 "?Pressione qualquer tecla para fechar..."
