#!/usr/bin/env bash
# Orquestador — bin/browser.sh
# Lanza una instancia AISLADA de Chrome (chrome-devtools-mcp --isolated) controlada
# por OpenCode (por defecto opencode-go/claude-haiku-5-5; configurable a glm, deepseek, etc.).
#
# Diseñado para ejecutarse en PARALELO desde cualquier orquestador (Opus, Neon, etc.)
# sin compartir pestañas ni tocar el Chrome personal del usuario.

set -euo pipefail

ORCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENCODE_BIN="${HOME}/.opencode/bin/opencode"
if [[ ! -x "$OPENCODE_BIN" ]]; then
  OPENCODE_BIN="$(command -v opencode || true)"
fi

TASK_ID="adhoc"
TARGET_URL=""
PROMPT=""
PROMPT_FILE=""
MODEL="${BROWSER_MODEL:-opencode-go/claude-haiku-5-5}"
TIMEOUT_SEC=300
HEADED=0
PROFILE_BASE=""
VIEWPORT="1440x900"
DRY_RUN=0
NO_JS_EVAL=0

usage() {
  cat <<EOF
Uso: $(basename "$0") --prompt "<instrucciones>" [opciones]

Opciones:
  --task <id>              ID corto de la tarea (para logs y dir temporal; default: adhoc)
  --url <url>              URL inicial a abrir (ej. http://192.0.2.10:8080/view/app/proyecto_b_dev/...)
  --prompt <texto>         Instrucciones para el agente de navegador
  --prompt-file <ruta>     Alternativa a --prompt: leer instrucciones desde un archivo
  --model <modelo>         Modelo de OpenCode (default: opencode-go/claude-haiku-5-5; ej. opencode-go/glm-5.3)
  --profile <ruta>         Clonar un perfil Chrome base (ya logueado) a un dir temporal aislado
  --headed                 Abrir Chrome con ventana visible (default: headless)
  --viewport <WxH>         Tamaño inicial de viewport (default: 1440x900)
  --no-js-eval             Desactivar evaluate_script en chrome-devtools-mcp
  --timeout <segundos>     Tiempo máximo de ejecución (default: 300)
  --dry-run                Mostrar la configuración generada sin lanzar OpenCode ni Chrome
  -h, --help               Mostrar esta ayuda
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --task) TASK_ID="$2"; shift 2 ;;
    --url) TARGET_URL="$2"; shift 2 ;;
    --prompt) PROMPT="$2"; shift 2 ;;
    --prompt-file) PROMPT_FILE="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --profile) PROFILE_BASE="$2"; shift 2 ;;
    --headed) HEADED=1; shift ;;
    --viewport) VIEWPORT="$2"; shift 2 ;;
    --no-js-eval) NO_JS_EVAL=1; shift ;;
    --timeout) TIMEOUT_SEC="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Opción desconocida: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -n "$PROMPT_FILE" ]]; then
  if [[ ! -f "$PROMPT_FILE" ]]; then
    echo "ERROR: No existe --prompt-file: $PROMPT_FILE" >&2
    exit 1
  fi
  PROMPT="$(cat "$PROMPT_FILE")"
fi

if [[ -z "$PROMPT" && "$DRY_RUN" -eq 0 ]]; then
  echo "ERROR: Debes indicar --prompt o --prompt-file." >&2
  usage >&2
  exit 2
fi

if [[ -z "$OPENCODE_BIN" || ! -x "$OPENCODE_BIN" ]]; then
  echo "ERROR: No encuentro el binario de opencode." >&2
  exit 1
fi

SAFE_TASK="$(echo "$TASK_ID" | tr -cd 'A-Za-z0-9_-')"
[[ -n "$SAFE_TASK" ]] || SAFE_TASK="adhoc"
TS="$(date +"%Y%m%d-%H%M%S")"

RUN_DIR="$(mktemp -d "/tmp/orquestador-browser-${SAFE_TASK}-XXXXXX")"
LOG_DIR="${ORCH_DIR}/runs/browser"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/${SAFE_TASK}-${TS}-$$.log"

cleanup() {
  rm -rf "$RUN_DIR"
}
trap cleanup EXIT

# Construir argumentos de chrome-devtools-mcp
MCP_ARGS=(
  "npx" "-y" "chrome-devtools-mcp@latest"
  "--viewport" "$VIEWPORT"
  "--no-category-emulation"
  "--no-category-performance"
  "--no-category-memory"
  "--no-usage-statistics"
)

if [[ "$HEADED" -eq 0 ]]; then
  MCP_ARGS+=("--headless")
fi

if [[ "$NO_JS_EVAL" -eq 1 ]]; then
  MCP_ARGS+=("--no-javascript-evaluation")
fi

if [[ -n "$PROFILE_BASE" ]]; then
  if [[ ! -d "$PROFILE_BASE" ]]; then
    echo "ERROR: No existe el perfil base --profile: $PROFILE_BASE" >&2
    exit 1
  fi
  CLONED_PROFILE="${RUN_DIR}/chrome-profile"
  cp -R "$PROFILE_BASE" "$CLONED_PROFILE"
  # Limpiar locks de Chrome por si el perfil base estaba abierto
  rm -f "${CLONED_PROFILE}/SingletonLock" "${CLONED_PROFILE}/SingletonCookie" "${CLONED_PROFILE}/SingletonSocket"
  MCP_ARGS+=("--userDataDir" "$CLONED_PROFILE")
else
  MCP_ARGS+=("--isolated")
fi

# Generar opencode.json aislado en RUN_DIR
MCP_CMD_JSON="$(printf '%s\n' "${MCP_ARGS[@]}" | jq -R . | jq -s .)"
cat > "${RUN_DIR}/opencode.json" <<EOF
{
  "\$schema": "https://opencode.ai/config.json",
  "mcp": {
    "chrome_devtools": {
      "type": "local",
      "command": ${MCP_CMD_JSON},
      "enabled": true
    }
  }
}
EOF

# Construir prompt final con reglas de higiene y ahorro de tokens
FULL_PROMPT="Eres un agente de pruebas de navegador ejecutando en una instancia AISLADA de Chrome vía MCP chrome_devtools.
Reglas obligatorias:
- Las herramientas del navegador NO son herramientas directas: se llaman desde la herramienta execute como tools.chrome_devtools.<nombre> (por ejemplo new_page, take_snapshot, evaluate_script, list_console_messages, list_network_requests, take_screenshot). Para descubrirlas usa dentro de execute: await search({ query: 'page navigate', namespace: 'chrome_devtools', limit: 30 }). Si al principio no aparecen, reintenta: el catálogo del MCP puede tardar unos segundos en cargarse. Usa solo chrome_devtools, sin fetch ni webfetch.
- Trabaja de forma directa y concisa: minimiza pasos y snapshots innecesarios.
- Si te encuentras con una pantalla de login y no se te han dado credenciales, detente inmediatamente y repórtalo.
- Al terminar, devuelve un resumen estructurado y factual: qué se comprobó, mensajes exactos de error/éxito y cualquier anomalía de red o consola."

if [[ -n "$TARGET_URL" ]]; then
  FULL_PROMPT="${FULL_PROMPT}

URL inicial: ${TARGET_URL}"
fi

FULL_PROMPT="${FULL_PROMPT}

Tarea:
${PROMPT}"

if [[ "$DRY_RUN" -eq 1 ]]; then
  jq -n \
    --arg model "$MODEL" \
    --arg run_dir "$RUN_DIR" \
    --arg log_file "$LOG_FILE" \
    --argjson mcp_config "$(cat "${RUN_DIR}/opencode.json")" \
    '{status: "DRY_RUN_OK", model: $model, run_dir: $run_dir, log_file: $log_file, opencode_config: $mcp_config}'
  exit 0
fi

# Ejecutar opencode con timeout y limpieza de grupo de procesos (evita Chromes huérfanos)
EXIT_CODE=0
python3 - "$TIMEOUT_SEC" "$LOG_FILE" "$RUN_DIR" "$OPENCODE_BIN" "$MODEL" "$FULL_PROMPT" << 'PY' || EXIT_CODE=$?
import os, signal, subprocess, sys

timeout = int(sys.argv[1])
log_file = sys.argv[2]
run_dir = sys.argv[3]
opencode_bin = sys.argv[4]
model = sys.argv[5]
prompt = sys.argv[6]

cmd = [opencode_bin, "run", "--standalone", "--auto", "--archived", "-m", model, prompt]
env = os.environ.copy()
env["NO_PROXY"] = "localhost,127.0.0.1,::1"
env["no_proxy"] = "localhost,127.0.0.1,::1"
# opencode --standalone no lee OPENCODE_CONFIG ni el opencode.json de un cwd sin git:
# la config con el MCP chrome_devtools se inyecta por OPENCODE_CONFIG_CONTENT (verificado).
with open(os.path.join(run_dir, "opencode.json")) as cf:
    env["OPENCODE_CONFIG_CONTENT"] = cf.read()

with open(log_file, "wb") as lf:
    proc = subprocess.Popen(cmd, cwd=run_dir, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        out, _ = proc.communicate(timeout=timeout)
        lf.write(out)
        sys.stdout.buffer.write(out)
        sys.exit(proc.returncode)
    except subprocess.TimeoutExpired as exc:
        if exc.output:
            lf.write(exc.output)
            sys.stdout.buffer.write(exc.output)
        msg = f"\n[browser.sh] TIMEOUT tras {timeout}s — terminando grupo de procesos.\n".encode()
        lf.write(msg)
        sys.stderr.buffer.write(msg)
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
        sys.exit(124)
PY

echo "[browser.sh] Log completo: ${LOG_FILE}" >&2
exit "$EXIT_CODE"
