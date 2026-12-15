# Teleprompter Studio (Mac + iPhone)

Teleprompter nativo em **Flutter** (macOS e iOS) com gravação **9:16 (Reels)** e **16:9 (YouTube)**, controle remoto em tempo real via WebSocket, gravação multicâmera (Mac + iPhone), corte automático de silêncio (`ffmpeg`) e compartilhamento de tela via ReplayKit.

## Instalação rápida (1 comando)

1. Baixe ou clone este repositório no seu Mac:
   ```bash
   git clone https://github.com/rodrigosonsino-bit/teleprompter_rs.git
   cd teleprompter_rs
   ```
2. Rode o instalador inteligente (ou dê um duplo clique em **`Instalar Teleprompter.command`** no Finder):
   ```bash
   chmod +x install.sh
   ./install.sh
   ```

### O que o `install.sh` faz automaticamente
- Verifica e instala dependências via Homebrew (`node`, `ffmpeg`, `cocoapods`, `flutter`).
- Instala as dependências do servidor local em `server/` e registra um `LaunchAgent` para manter a API/WebSocket local rodando na porta `3456` automaticamente ao ligar o Mac.
- Anuncia o servidor na rede Wi-Fi via **Bonjour / mDNS (`_teleprompter._tcp`)** e detecta o IP local do Mac.
- Compila e instala o **`Teleprompter Studio.app`** em `/Applications/`.
- Se o iPhone estiver conectado ao Mac, compila e instala o app iOS já configurado com o IP do seu Mac (além de contar com descoberta automática via Bonjour caso o IP mude).

## Como conectar Mac e iPhone
1. Deixe o **Mac** e o **iPhone** na mesma rede Wi-Fi.
2. Abra o **Teleprompter Studio** no Mac e no iPhone.
3. O iPhone descobre o servidor do Mac automaticamente via Bonjour (`_teleprompter._tcp`) e entra na sala **`LIVE`**.
4. Se precisar conectar manualmente, informe `<IP-do-Mac>:3456` no campo **Servidor (IP:Porta)** dentro do app.

## Estrutura do projeto
- `lib/` — Interface e sincronização WebSocket do app Flutter (macOS e iOS).
- `ios/` — Integração nativa AVFoundation, ReplayKit (`BroadcastUpload`) e descoberta Bonjour (`NWBrowser`/`NetService`).
- `macos/` — Janela nativa macOS (`MainFlutterWindow.swift`) e captura de câmera/tela.
- `server/` — Servidor Node.js (`server.mjs`) para WebSocket, upload/compilação multicâmera e corte de silêncio.
- `install.sh` / `Instalar Teleprompter.command` — Instalador inteligente tudo-em-um.
