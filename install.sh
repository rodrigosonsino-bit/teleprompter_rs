#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SERVER_DIR="$ROOT_DIR/server"
PLIST_LABEL="com.sonsino.teleprompter-server"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"
LOG_OUT="/tmp/teleprompter-server.log"
LOG_ERR="/tmp/teleprompter-server.err.log"

BOLD="\033[1m"
GREEN="\033[0;32m"
YELLOW="\033[0;33m"
RED="\033[0;31m"
CYAN="\033[0;36m"
RESET="\033[0m"

info()  { echo -e "${CYAN}==>${RESET} ${BOLD}$1${RESET}"; }
ok()    { echo -e "${GREEN}✔${RESET} $1"; }
warn()  { echo -e "${YELLOW}⚠${RESET} $1"; }
err()   { echo -e "${RED}✖${RESET} $1"; }

AUTO_YES=false
SKIP_BUILD=false
for arg in "$@"; do
  case "$arg" in
    -y|--yes) AUTO_YES=true ;;
    --server-only) SKIP_BUILD=true ;;
  esac
done

ask_yn() {
  local prompt="$1"
  local default="${2:-S}"
  if $AUTO_YES; then return 0; fi
  local reply
  read -r -p "$prompt [S/n] " reply || reply="$default"
  reply="${reply:-$default}"
  [[ "$reply" =~ ^[SsYy]$ ]]
}

detect_mac_ip() {
  local ip=""
  for iface in en0 en1 en2 en3; do
    ip="$(ipconfig getifaddr "$iface" 2>/dev/null || true)"
    if [[ -n "$ip" ]]; then
      echo "$ip"
      return 0
    fi
  done
  ifconfig | awk '/inet / && $2 != "127.0.0.1" {print $2; exit}'
}

echo ""
echo -e "${BOLD}================================================${RESET}"
echo -e "${BOLD}   Teleprompter Studio — Instalador Inteligente ${RESET}"
echo -e "${BOLD}================================================${RESET}"
echo ""

if [[ "$(uname -s)" != "Darwin" ]]; then
  err "Este instalador é exclusivo para macOS."
  exit 1
fi

# 1. Homebrew & ferramentas CLI
info "1/6 Verificando dependências do sistema..."
if ! command -v brew >/dev/null 2>&1; then
  warn "Homebrew não encontrado."
  if ask_yn "Deseja instalar o Homebrew agora?"; then
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null || /usr/local/bin/brew shellenv 2>/dev/null || true)"
  else
    err "Instale o Homebrew (https://brew.sh) e rode novamente."
    exit 1
  fi
fi
ok "Homebrew disponível"

for pkg in node ffmpeg cocoapods; do
  cmd="$pkg"
  [[ "$pkg" == "cocoapods" ]] && cmd="pod"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    info "Instalando $pkg via Homebrew..."
    brew install "$pkg"
  fi
  ok "$pkg disponível ($(command -v "$cmd"))"
done

# Verificar Flutter
if ! command -v flutter >/dev/null 2>&1; then
  for candidate in "$HOME/Downloads/flutter/bin" "$HOME/Developer/flutter/bin" "/opt/homebrew/Caskroom/flutter/latest/flutter/bin"; do
    if [[ -x "$candidate/flutter" ]]; then
      export PATH="$candidate:$PATH"
      break
    fi
  done
fi

if ! command -v flutter >/dev/null 2>&1; then
  warn "Flutter SDK não encontrado no PATH."
  if ask_yn "Deseja instalar o Flutter via Homebrew (brew install --cask flutter)?"; then
    brew install --cask flutter
  else
    err "Instale o Flutter (https://docs.flutter.dev/get-started/install/macos) e rode novamente."
    exit 1
  fi
fi
ok "Flutter disponível ($(flutter --version | head -n 1))"

# Verificar Xcode
if ! xcode-select -p >/dev/null 2>&1; then
  warn "Xcode Command Line Tools não configurados."
  xcode-select --install || true
  err "Conclua a instalação do Xcode pela App Store / pop-up e rode novamente."
  exit 1
fi
ok "Xcode disponível ($(xcodebuild -version 2>/dev/null | head -n 1 || echo 'CLI tools'))"

# 2. Configurar servidor Node.js local
info "2/6 Configurando servidor local (WebSocket, Multicâmera & Corte de Silêncio)..."
mkdir -p "$SERVER_DIR/data" "$SERVER_DIR/recordings"

if [[ ! -f "$SERVER_DIR/data/secret.key" ]]; then
  openssl rand -hex 32 > "$SERVER_DIR/data/secret.key"
  chmod 600 "$SERVER_DIR/data/secret.key"
fi

if [[ ! -d "$SERVER_DIR/node_modules" ]]; then
  npm install --prefix "$SERVER_DIR"
else
  ok "Dependências Node já instaladas"
fi

# 3. Registrar LaunchAgent para iniciar o servidor automaticamente
info "3/6 Configurando inicialização automática do servidor local (porta 3456)..."
NODE_BIN="$(command -v node)"
mkdir -p "$HOME/Library/LaunchAgents"

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${NODE_BIN}</string>
    <string>${SERVER_DIR}/server.mjs</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${SERVER_DIR}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_OUT}</string>
  <key>StandardErrorPath</key>
  <string>${LOG_ERR}</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/${PLIST_LABEL}" 2>/dev/null || true
# Se já houver servidor rodando manualmente na porta 3456, encerra para o LaunchAgent assumir limpo
lsof -ti :3456 | xargs kill -9 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
sleep 1.5

if curl -fsS "http://127.0.0.1:3456/api/info" >/dev/null 2>&1; then
  ok "Servidor local ativo em http://127.0.0.1:3456 (Bonjour _teleprompter._tcp habilitado)"
else
  warn "Servidor não respondeu na porta 3456; verifique $LOG_ERR"
fi

MAC_IP="$(detect_mac_ip || true)"
if [[ -n "$MAC_IP" ]]; then
  ok "IP local detectado neste Mac: ${MAC_IP}:3456"
else
  warn "Não foi possível detectar o IP Wi-Fi automaticamente; o iPhone usará descoberta Bonjour (_teleprompter._tcp)."
fi

if $SKIP_BUILD; then
  ok "Modo --server-only concluído."
  exit 0
fi

# 4. Dependências Flutter
info "4/6 Baixando pacotes Flutter..."
cd "$ROOT_DIR"
flutter pub get
ok "Pacotes Flutter prontos"

# 5. Build e instalação no macOS
info "5/6 App macOS..."
if ask_yn "Deseja compilar e instalar o 'Teleprompter Studio.app' em /Applications?"; then
  flutter build macos --release
  APP_BUILT="$ROOT_DIR/build/macos/Build/Products/Release/teleprompter_flutter.app"
  if [[ -d "$APP_BUILT" ]]; then
    rm -rf "/Applications/Teleprompter Studio.app"
    cp -R "$APP_BUILT" "/Applications/Teleprompter Studio.app"
    ok "Instalado em /Applications/Teleprompter Studio.app"
    open "/Applications/Teleprompter Studio.app"
  else
    warn "Bundle .app não encontrado em $APP_BUILT"
  fi
fi

# 6. Build e instalação no iPhone
info "6/6 App iPhone (iOS)..."
IOS_DEVICE_ID="$(flutter devices --machine 2>/dev/null | node -e "
  let d=''; process.stdin.on('data',c=>d+=c); process.stdin.on('end',()=>{
    try {
      const list = JSON.parse(d);
      const ios = list.find(x => x.targetPlatform === 'ios' && !x.emulator);
      if (ios) console.log(ios.id);
    } catch {}
  });
" 2>/dev/null || true)"

DART_DEFINE_ARGS=()
if [[ -n "$MAC_IP" ]]; then
  DART_DEFINE_ARGS=(--dart-define="TELEPROMPTER_HOST=${MAC_IP}:3456")
fi

if [[ -n "$IOS_DEVICE_ID" ]]; then
  ok "iPhone detectado: $IOS_DEVICE_ID"
  if ask_yn "Deseja compilar e instalar o app no seu iPhone agora?"; then
    if ! flutter run --release -d "$IOS_DEVICE_ID" "${DART_DEFINE_ARGS[@]}"; then
      warn "Falha na assinatura automática do Xcode (comum na primeira instalação com Apple ID novo)."
      info "Abrindo o projeto no Xcode: selecione seu 'Team' em Runner > Signing & Capabilities e clique em ▶ (Run)."
      open "$ROOT_DIR/ios/Runner.xcworkspace"
    else
      ok "App instalado no iPhone e conectado automaticamente ao Mac!"
    fi
  fi
else
  warn "Nenhum iPhone conectado via cabo/Wi-Fi foi detectado agora."
  echo "    Para instalar no iPhone depois:"
  echo "    1. Conecte o iPhone no Mac via cabo USB e confie neste computador."
  if [[ -n "$MAC_IP" ]]; then
    echo "    2. Rode: flutter run --release --dart-define=TELEPROMPTER_HOST=${MAC_IP}:3456"
  else
    echo "    2. Rode: flutter run --release"
  fi
  echo "    (O app no iPhone também encontra seu Mac automaticamente via Bonjour na mesma rede Wi-Fi.)"
fi

echo ""
echo -e "${GREEN}${BOLD}Instalação concluída!${RESET}"
echo "• Servidor local: http://127.0.0.1:3456 (inicia automaticamente com o Mac)"
[[ -n "$MAC_IP" ]] && echo "• Rede local (iPhone): ${MAC_IP}:3456 (ou automático via Bonjour)"
echo "• App Mac: /Applications/Teleprompter Studio.app"
echo ""
