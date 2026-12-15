# Plano de Distribuição e Auto-Conexão (Teleprompter Studio)

Registrado a pedido do Rodrigo em 09/12/2026.

## Objetivo
Permitir que qualquer pessoa instale o Teleprompter Studio no Mac e no iPhone sem precisar abrir terminal, rodar scripts manuais ou digitar IPs locais.

## Arquitetura Planejada para Distribuição
1. **Servidor local embarcado no app Mac**:
   - Embutir o servidor HTTP/WebSocket (ou porta nativa em Swift/Dart) dentro do próprio bundle do app macOS, iniciando automaticamente ao abrir o aplicativo.
   - Empacotar `ffmpeg` estático dentro de `Contents/Resources/` do `.app` para que a compilação multicâmera funcione fora da máquina de desenvolvimento.
2. **Descoberta automática na rede local (Zero-Config / Bonjour / mDNS)**:
   - O app no Mac anuncia o serviço `_teleprompter._tcp` via Bonjour (`NSNetService` / `NWListener`) na rede Wi-Fi local.
   - O app no iPhone descobre automaticamente o Mac na mesma rede (`NWBrowser`), preenche o host e conecta na sala `LIVE` sem digitar IP.
3. **Instalador & Permissões**:
   - **macOS**: `.dmg` assinado com *Developer ID Application* e notarizado pela Apple, já com `Info.plist` e `entitlements` finais (`camera`, `audio-input`, `network.client`, `network.server`) para que o usuário só precise aceitar os pop-ups padrão na primeira abertura.
   - **iOS**: Distribuição via **TestFlight / App Store** com App Group (`group.com.sonsino.teleprompter`) e ReplayKit `BroadcastUpload` já configurados no perfil de distribuição.
