# Runtime aislado de este producto

Workspace de instancia OpenCode para el flujo OpenHands → OpenCode → GitHub Copilot.

- Configuración: `opencode.jsonc` (allowlist `github-copilot`, herramientas denegadas).
- Secreto local: `.local-password` (no commitear, no imprimir).
- Arranque: `start-backend.ps1` (fuera de Antigravity, bind `127.0.0.1:4010`).
- Parada: `stop-backend.ps1` (solo este backend; no toca `4011`).
