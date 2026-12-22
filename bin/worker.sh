#!/usr/bin/env bash
# Orquestador de workers — bin/worker.sh
# Junta las 4 capas del perfil srt, filtra entorno con env -i, gestiona AGENT_TEST_PREFIX,
# ejecuta el worker en srt y pasa las 4 puertas (result.json, static+rutas, verify+cleanup, reviewer)
# con hasta 3 rondas de autocorrección.

set -euo pipefail

ORCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKTREES_BASE="${HOME}/.agents/worktrees"

PROJECT_DIR=""
TASK_ID=""
GENERATOR_ENGINE="agy"
GENERATOR_MODEL="gemini-4-hydrogen-medium"
REVIEWER_ENGINE="opencode"
REVIEWER_MODEL="opencode-go/glm-5.3"
MAX_ROUNDS=3
ROUND_TIMEOUT_SEC=600
SKIP_REVIEW=0
DRY_RUN=0

usage() {
  cat <<EOF
Uso: $(basename "$0") --project <ruta-proyecto> --task <ID-tarea> [opciones]

Opciones obligatorias:
  --project <ruta>          Ruta absoluta a la copia principal del proyecto
  --task <id>               Identificador de la tarea (ej. T-001)

Opciones adicionales:
  --engine <agy|opencode>   Motor del generador (por defecto: agy)
  --model <modelo>          Modelo del generador (por defecto: gemini-4-hydrogen-medium)
  --reviewer-engine <motor> Motor del revisor, de otra familia (por defecto: opencode)
  --reviewer-model <modelo> Modelo del revisor (por defecto: opencode-go/glm-5.3)
  --max-rounds <1..3>       Máximo de rondas de corrección (por defecto: 3)
  --timeout <segundos>      Tiempo máximo por ejecución de worker/revisor (por defecto: 600)
  --skip-review             Saltar Puerta 4 (sólo para pruebas de infraestructura)
  --dry-run                 Generar perfil srt y validar precondiciones sin lanzar motores
  -h, --help                Mostrar esta ayuda
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT_DIR="$2"; shift 2 ;;
    --task) TASK_ID="$2"; shift 2 ;;
    --engine) GENERATOR_ENGINE="$2"; shift 2 ;;
    --model) GENERATOR_MODEL="$2"; shift 2 ;;
    --reviewer-engine) REVIEWER_ENGINE="$2"; shift 2 ;;
    --reviewer-model) REVIEWER_MODEL="$2"; shift 2 ;;
    --max-rounds) MAX_ROUNDS="$2"; shift 2 ;;
    --timeout) ROUND_TIMEOUT_SEC="$2"; shift 2 ;;
    --skip-review) SKIP_REVIEW=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Opción desconocida: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$PROJECT_DIR" || -z "$TASK_ID" ]]; then
  echo "ERROR: --project y --task son obligatorios." >&2
  usage >&2
  exit 2
fi

PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"
PROJECT_NAME="$(basename "$PROJECT_DIR")"
SAFE_TASK_ID="$(echo "$TASK_ID" | tr -cd 'A-Za-z0-9_-')"
TASK_PREFIX_ID="$(echo "$SAFE_TASK_ID" | tr -cd 'A-Za-z0-9' | tr '[:lower:]' '[:upper:]')"

if [[ "$GENERATOR_ENGINE" == "$REVIEWER_ENGINE" && "$SKIP_REVIEW" -eq 0 ]]; then
  if [[ "$GENERATOR_ENGINE" == "agy" ]]; then
    REVIEWER_ENGINE="opencode"
    REVIEWER_MODEL="opencode-go/glm-5.3"
  else
    REVIEWER_ENGINE="agy"
    REVIEWER_MODEL="gemini-4-hydrogen-medium"
  fi
fi

PROJECT_AGENTS_DIR="${PROJECT_DIR}/.agents"
PROJECT_JSON="${PROJECT_AGENTS_DIR}/project.json"
CHECKS_DIR="${PROJECT_AGENTS_DIR}/checks"

if [[ ! -f "$PROJECT_JSON" ]]; then
  echo "ERROR: No existe ${PROJECT_JSON} en la rama principal del proyecto." >&2
  exit 1
fi

if [[ ! -x "${CHECKS_DIR}/static" ]]; then
  echo "ERROR: Falta el hook obligatorio y ejecutable ${CHECKS_DIR}/static." >&2
  exit 1
fi

# 1. Preparar worktree y carpeta de ejecución
mkdir -p "$WORKTREES_BASE"
WORKTREE_DIR="${WORKTREES_BASE}/wt-${PROJECT_NAME}-${SAFE_TASK_ID}"
BRANCH_NAME="agent/${SAFE_TASK_ID}"

if [[ ! -d "$WORKTREE_DIR" ]]; then
  if git -C "$PROJECT_DIR" show-ref --verify --quiet "refs/heads/${BRANCH_NAME}"; then
    git -C "$PROJECT_DIR" worktree add "$WORKTREE_DIR" "$BRANCH_NAME" >&2
  else
    git -C "$PROJECT_DIR" worktree add -b "$BRANCH_NAME" "$WORKTREE_DIR" >&2
  fi
fi

MERGE_BASE="$(git -C "$WORKTREE_DIR" rev-parse HEAD)"
mkdir -p "${WORKTREE_DIR}/.agents/run" "${WORKTREE_DIR}/.tmp"

TASK_MD="${WORKTREE_DIR}/.agents/run/task.md"
RESULT_JSON="${WORKTREE_DIR}/.agents/run/result.json"
REVIEW_JSON="${WORKTREE_DIR}/.agents/run/review.json"

if [[ ! -f "$TASK_MD" ]]; then
  echo "ERROR: No existe ${TASK_MD}. El orquestador debe escribir task.md antes de invocar worker.sh." >&2
  exit 1
fi

RUN_LOG_DIR="${ORCH_DIR}/runs/${PROJECT_NAME}-${SAFE_TASK_ID}"
mkdir -p "$RUN_LOG_DIR"
ATTEMPTS_JSONL="${RUN_LOG_DIR}/attempts.jsonl"

# Shim de mktemp en .tmp/bin/ para que en macOS `mktemp` sin argumentos use ${WORKTREE_DIR}/.tmp
# en lugar de /var/folders/.../T/ (que srt bloquea por defecto).
mkdir -p "${WORKTREE_DIR}/.tmp/bin"
cat <<'MKTEMP_SHIM' > "${WORKTREE_DIR}/.tmp/bin/mktemp"
#!/usr/bin/env bash
if [[ $# -eq 0 ]]; then
  exec /usr/bin/mktemp "${TMPDIR:-/tmp}/mktemp.XXXXXXXXXX"
fi
exec /usr/bin/mktemp "$@"
MKTEMP_SHIM
chmod +x "${WORKTREE_DIR}/.tmp/bin/mktemp"

# 2. Construir array de entorno filtrado para env -i (lee del entorno de shell activo / ~/.zshrc)
ENV_VARS_COUNT="$(jq -r '(.env_vars // []) | length' "$PROJECT_JSON")"
declare -a CLEAN_ENV_ARGS=()
CLEAN_ENV_ARGS+=(
  "PATH=${WORKTREE_DIR}/.tmp/bin:${HOME}/.local/bin:${HOME}/.opencode/bin:${HOME}/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  "HOME=${HOME}"
  "TERM=${TERM:-xterm-256color}"
  "LANG=${LANG:-en_US.UTF-8}"
  "TMPDIR=${WORKTREE_DIR}/.tmp"
)

if [[ "$ENV_VARS_COUNT" -gt 0 ]]; then
  while IFS= read -r var_name; do
    [[ -z "$var_name" ]] && continue
    val="${!var_name:-}"
    if [[ -z "$val" && -f "${HOME}/.zshrc" ]]; then
      val="$(
        grep -E "^export[[:space:]]+${var_name}=" "${HOME}/.zshrc" | tail -n 1 | sed -E "s/^export[[:space:]]+${var_name}=['\"]?([^'\"]*)['\"]?$/\1/" || true
      )"
    fi
    if [[ -z "$val" ]]; then
      echo "ERROR: La variable ${var_name} declarada en project.json no está definida en tu entorno de shell (~/.zshrc)." >&2
      exit 1
    fi
    CLEAN_ENV_ARGS+=("${var_name}=${val}")
  done < <(jq -r '.env_vars[]' "$PROJECT_JSON")
fi

# 4. Función de limpieza garantizada (checks/cleanup)
run_cleanup() {
  local prefix="$1"
  if [[ -x "${CHECKS_DIR}/cleanup" ]]; then
    env -i "${CLEAN_ENV_ARGS[@]}" "AGENT_TEST_PREFIX=${prefix}" \
      "${CHECKS_DIR}/cleanup" "$WORKTREE_DIR" >&2 || {
      echo "ERROR: Falló checks/cleanup para el prefijo ${prefix}." >&2
      return 1
    }
  fi
  return 0
}

CURRENT_PREFIX="TST_${TASK_PREFIX_ID}_"
trap 'run_cleanup "$CURRENT_PREFIX" || true' EXIT

# 5. Función que fusiona las 4 capas del perfil srt (sin reemplazar arrays; base.json gana siempre)
build_srt_policy() {
  local engine="$1"
  local out_file="$2"
  local include_project_net="$3"

  local os_name
  local darwin_mds=""
  local darwin_mds_priv=""
  if [[ "$(uname -s)" == "Darwin" ]]; then
    os_name="darwin"
    local darwin_cache
    darwin_cache="$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null || true)"
    if [[ -n "$darwin_cache" ]]; then
      darwin_mds="${darwin_cache%/}/mds"
      darwin_mds_priv="/private${darwin_mds#/private}"
    fi
  else
    os_name="linux"
  fi

  local motor_policy="${ORCH_DIR}/policies/motor-${engine}.json"
  local os_policy="${ORCH_DIR}/policies/os-${os_name}.json"
  local base_policy="${ORCH_DIR}/policies/base.json"

  jq -n \
    --slurpfile proj "$PROJECT_JSON" \
    --slurpfile motor "$motor_policy" \
    --slurpfile os "$os_policy" \
    --slurpfile base "$base_policy" \
    --arg wt "$WORKTREE_DIR" \
    --arg wt_git "${WORKTREE_DIR}/.git" \
    --arg wt_agents "${WORKTREE_DIR}/.agents" \
    --arg wt_run "${WORKTREE_DIR}/.agents/run" \
    --arg wt_tmp "${WORKTREE_DIR}/.tmp" \
    --arg proj_dir "$PROJECT_DIR" \
    --arg orch_prompts "${ORCH_DIR}/prompts" \
    --arg orch_schemas "${ORCH_DIR}/schemas" \
    --arg darwin_mds "$darwin_mds" \
    --arg darwin_mds_priv "$darwin_mds_priv" \
    --argjson inc_net "$include_project_net" \
    '
    ($proj[0]) as $p |
    ($motor[0]) as $m |
    ($os[0]) as $o |
    ($base[0]) as $b |
    (if $inc_net == 1 then ($p.network.allowedDomains // $p.allowedDomains // []) else [] end) as $p_domains |
    ($p.filesystem.allowRead // $p.allowRead // []) as $p_read |
    ($p.filesystem.allowWrite // $p.allowWrite // []) as $p_write |
    ([ $darwin_mds, $darwin_mds_priv ] | map(select(length > 0))) as $mds_dirs |
    {
      network: {
        allowedDomains: (($p_domains + ($m.network.allowedDomains // []) + ($o.network.allowedDomains // []) + ($b.network.allowedDomains // [])) | unique),
        deniedDomains: ((($m.network.deniedDomains // []) + ($o.network.deniedDomains // []) + ($b.network.deniedDomains // [])) | unique),
        allowMachLookup: ((($m.network.allowMachLookup // []) + ($o.network.allowMachLookup // []) + ($b.network.allowMachLookup // [])) | unique),
        allowLocalBinding: (($m.network.allowLocalBinding // false) or ($o.network.allowLocalBinding // false) or ($b.network.allowLocalBinding // false))
      },
      filesystem: {
        denyRead: (
          (($m.filesystem.denyRead // []) +
           ($o.filesystem.denyRead // []) +
           ($b.filesystem.denyRead // []) +
           [$proj_dir, $wt_git]) | unique
        ),
        allowRead: (
          ($p_read +
           ($m.filesystem.allowRead // []) +
           ($o.filesystem.allowRead // []) +
           ($b.filesystem.allowRead // []) +
           $mds_dirs +
           [$wt, $orch_prompts, $orch_schemas]) | unique
        ),
        allowWrite: (
          ($p_write +
           ($m.filesystem.allowWrite // []) +
           ($o.filesystem.allowWrite // []) +
           ($b.filesystem.allowWrite // []) +
           $mds_dirs +
           [$wt, $wt_run, $wt_tmp]) | unique
        ),
        denyWrite: (
          (($m.filesystem.denyWrite // []) +
           ($o.filesystem.denyWrite // []) +
           ($b.filesystem.denyWrite // []) +
           [$proj_dir, $wt_git, ($wt_agents + "/project.json"), ($wt_agents + "/checks")]) | unique
        ),
        allowGitConfig: false
      },
      credentials: {
        files: (
          (($m.credentials.files // []) +
           ($o.credentials.files // []) +
           ($b.credentials.files // []) +
           [
             { path: $wt_git, mode: "deny" }
           ]) | unique_by(.path)
        )
      },
      enableWeakerNetworkIsolation: (($m.enableWeakerNetworkIsolation // false) or ($o.enableWeakerNetworkIsolation // false)),
      allowPty: (($m.allowPty // false) or ($o.allowPty // false))
    }
    ' > "$out_file"
}

WORKER_POLICY="${RUN_LOG_DIR}/srt-worker.json"
REVIEWER_POLICY="${RUN_LOG_DIR}/srt-reviewer.json"
build_srt_policy "$GENERATOR_ENGINE" "$WORKER_POLICY" 1
build_srt_policy "$REVIEWER_ENGINE" "$REVIEWER_POLICY" 1

if [[ "$DRY_RUN" -eq 1 ]]; then
  jq -n \
    --arg worktree "$WORKTREE_DIR" \
    --arg worker_policy "$WORKER_POLICY" \
    --arg reviewer_policy "$REVIEWER_POLICY" \
    '{status: "DRY_RUN_OK", worktree: $worktree, worker_policy: $worker_policy, reviewer_policy: $reviewer_policy}'
  exit 0
fi

# 6. Ejecutar checks/prepare (si el proyecto lo declara) fuera de srt
if [[ -x "${CHECKS_DIR}/prepare" ]]; then
  "${CHECKS_DIR}/prepare" "$WORKTREE_DIR" "$PROJECT_DIR" >&2
fi

# Barrido inicial de datos de prueba de la tarea por si hubo caída previa
run_cleanup "TST_${TASK_PREFIX_ID}_"

# Extraer rutas permitidas desde "## Rutas permitidas" en task.md
extract_allowed_paths() {
  awk '
    /^## [Rr]utas permitidas/ { in_sec=1; next }
    /^## / { if (in_sec) exit }
    in_sec && /^[[:space:]]*[-*][[:space:]]+/ {
      line=$0
      sub(/^[[:space:]]*[-*][[:space:]]+/, "", line)
      gsub(/`/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (length(line) > 0) print line
    }
  ' "$TASK_MD"
}

validate_json_schema() {
  local json_file="$1"
  local schema_kind="$2" # "result" or "review"
  if [[ ! -s "$json_file" ]]; then
    return 1
  fi
  if [[ "$schema_kind" == "result" ]]; then
    jq -e '
      type == "object" and
      ([keys[] | select(. != "status" and . != "summary" and . != "files_changed" and . != "errors" and . != "attempt")] | length == 0) and
      (.status == "COMPLETED" or .status == "BLOCKED" or .status == "FAILED") and
      ((.summary | type) == "string") and ((.summary | length) > 0) and
      ((.files_changed | type) == "array") and ([.files_changed[] | select((type != "string") or (length == 0))] | length == 0) and
      ((.errors | type) == "array") and ([.errors[] | select(type != "string")] | length == 0) and
      ((.attempt | type) == "number") and (.attempt >= 1) and (.attempt <= 3)
    ' "$json_file" >/dev/null 2>&1
  else
    jq -e '
      type == "object" and
      ([keys[] | select(. != "verdict" and . != "summary" and . != "blocking_issues")] | length == 0) and
      (.verdict == "PASS" or .verdict == "REJECT") and
      ((.summary | type) == "string") and ((.summary | length) > 0) and
      ((.blocking_issues | type) == "array") and
      ([.blocking_issues[] | select(
        (type != "object") or
        (([keys[] | select(. != "file" and . != "line" and . != "reason")] | length) > 0) or
        ((.file | type) != "string") or ((.file | length) == 0) or
        ((.line | type) != "number") or (.line < 1) or
        ((.reason | type) != "string") or ((.reason | length) == 0)
      )] | length == 0) and
      ((.verdict == "PASS" and (.blocking_issues | length == 0)) or (.verdict == "REJECT" and (.blocking_issues | length > 0)))
    ' "$json_file" >/dev/null 2>&1
  fi
}

record_failure() {
  local round="$1"
  local gate="$2"
  local err_msg="$3"
  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

  jq -nc \
    --arg ts "$ts" \
    --arg task "$TASK_ID" \
    --argjson round "$round" \
    --arg gate "$gate" \
    --arg error "$err_msg" \
    '{timestamp: $ts, task: $task, round: $round, gate: $gate, error: $error}' >> "$ATTEMPTS_JSONL"

  cat <<EOF >> "$TASK_MD"

## Historial — Ronda ${round} (FALLO en ${gate})
- **Puerta**: \`${gate}\`
- **Detalle**:
\`\`\`
$(printf '%s' "$err_msg" | head -n 40)
\`\`\`
EOF
}

run_with_timeout() {
  local timeout_sec="$1"
  local log_file="$2"
  shift 2
  python3 - "$timeout_sec" "$log_file" "$@" << 'PY'
import os, signal, subprocess, sys

timeout = int(sys.argv[1])
log_file = sys.argv[2]
cmd = sys.argv[3:]

with open(log_file, "wb") as lf:
    proc = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        lf.write(f"\n[worker.sh] TIMEOUT tras {timeout}s — terminando grupo de procesos.\n".encode())
        lf.flush()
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
PY
}

run_worker_in_srt() {
  local round="$1"
  local prefix="$2"
  local log_file="${RUN_LOG_DIR}/worker-r${round}.log"
  local prompt_text="Lee ${ORCH_DIR}/prompts/worker.md y .agents/run/task.md. Estás en la ronda ${round} (attempt: ${round}). Ejecuta la tarea y escribe .agents/run/result.json validado contra ${ORCH_DIR}/schemas/result.schema.json."
  local proxy_fix='export NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1"'

  rm -f "$RESULT_JSON"

  if [[ "$GENERATOR_ENGINE" == "agy" ]]; then
    run_with_timeout "$ROUND_TIMEOUT_SEC" "$log_file" \
      env -i "${CLEAN_ENV_ARGS[@]}" "AGENT_TEST_PREFIX=${prefix}" \
      "${HOME}/.local/bin/srt" -s "$WORKER_POLICY" -c \
      "cd \"${WORKTREE_DIR}\" && ${proxy_fix} && \"${HOME}/.local/bin/agy\" --model \"${GENERATOR_MODEL}\" --settings '{\"enableTerminalSandbox\":false,\"toolPermission\":\"always-proceed\"}' -p \"${prompt_text}\"" \
      || true
  else
    run_with_timeout "$ROUND_TIMEOUT_SEC" "$log_file" \
      env -i "${CLEAN_ENV_ARGS[@]}" "AGENT_TEST_PREFIX=${prefix}" \
      "${HOME}/.local/bin/srt" -s "$WORKER_POLICY" -c \
      "cd \"${WORKTREE_DIR}\" && ${proxy_fix} && \"${HOME}/.opencode/bin/opencode\" run --standalone --auto -m \"${GENERATOR_MODEL}\" \"${prompt_text}\"" \
      || true
  fi
}

run_reviewer_in_srt() {
  local round="$1"
  local diff_file="$2"
  local log_file="${RUN_LOG_DIR}/reviewer-r${round}.log"
  local extra_rubric=""
  local proxy_fix='export NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1"'
  if [[ -f "${PROJECT_AGENTS_DIR}/reviewer.md" ]]; then
    cp -f "${PROJECT_AGENTS_DIR}/reviewer.md" "${WORKTREE_DIR}/.agents/run/project-reviewer.md"
    extra_rubric=", .agents/run/project-reviewer.md (rúbrica específica del proyecto)"
  fi
  local prompt_text="Lee ${ORCH_DIR}/prompts/reviewer.md${extra_rubric}, .agents/run/task.md y el diff en ${diff_file}. Escribe el veredicto JSON en .agents/run/review.json cumpliendo ${ORCH_DIR}/schemas/review.schema.json."

  rm -f "$REVIEW_JSON"

  if [[ "$REVIEWER_ENGINE" == "agy" ]]; then
    run_with_timeout "$ROUND_TIMEOUT_SEC" "$log_file" \
      env -i "${CLEAN_ENV_ARGS[@]}" \
      "${HOME}/.local/bin/srt" -s "$REVIEWER_POLICY" -c \
      "cd \"${WORKTREE_DIR}\" && ${proxy_fix} && \"${HOME}/.local/bin/agy\" --model \"${REVIEWER_MODEL}\" --json-schema \"${ORCH_DIR}/schemas/review.schema.json\" --output-format json --settings '{\"enableTerminalSandbox\":false,\"toolPermission\":\"always-proceed\"}' -p \"${prompt_text}\"" \
      || true
    if [[ ! -s "$REVIEW_JSON" && -s "$log_file" ]]; then
      jq -r '.structured_output // empty' "$log_file" > "$REVIEW_JSON" 2>/dev/null || true
    fi
  else
    run_with_timeout "$ROUND_TIMEOUT_SEC" "$log_file" \
      env -i "${CLEAN_ENV_ARGS[@]}" \
      "${HOME}/.local/bin/srt" -s "$REVIEWER_POLICY" -c \
      "cd \"${WORKTREE_DIR}\" && ${proxy_fix} && \"${HOME}/.opencode/bin/opencode\" run --standalone --auto -m \"${REVIEWER_MODEL}\" \"${prompt_text}\"" \
      || true
  fi
}

PREV_ROUND_TREE="$MERGE_BASE"

# 7. Bucle principal (máx. 3 rondas)
for (( ROUND=1; ROUND<=MAX_ROUNDS; ROUND++ )); do
  CURRENT_PREFIX="TST_${TASK_PREFIX_ID}_R${ROUND}_"
  run_cleanup "TST_${TASK_PREFIX_ID}_"

  run_worker_in_srt "$ROUND" "$CURRENT_PREFIX"

  # --- PUERTA 1 y 2: git diff como fuente de verdad, control de rutas y checks/static ---
  git -C "$WORKTREE_DIR" add -A
  ACTUAL_FILES="$(
    git -C "$WORKTREE_DIR" diff --cached --name-only "$MERGE_BASE" \
      | grep -v '^\.agents/run/' \
      | grep -v '^\.tmp/' \
      | sort -u || true
  )"

  # Si el worker escribió result.json con BLOCKED o FAILED, respetarlo antes de evaluar el diff
  if [[ -s "$RESULT_JSON" ]]; then
    WORKER_STATUS="$(jq -r '.status // "COMPLETED"' "$RESULT_JSON" 2>/dev/null || echo "COMPLETED")"
    if [[ "$WORKER_STATUS" == "BLOCKED" ]]; then
      BLOCK_ERR="$(jq -r '(.errors // []) | join("; ")' "$RESULT_JSON" 2>/dev/null || echo "Bloqueado")"
      record_failure "$ROUND" "gate1_worker_blocked" "Worker reportó BLOCKED: ${BLOCK_ERR}"
      break
    elif [[ "$WORKER_STATUS" == "FAILED" ]]; then
      FAIL_ERR="$(jq -r '(.errors // []) | join("; ")' "$RESULT_JSON" 2>/dev/null || echo "Falló")"
      record_failure "$ROUND" "gate1_worker_failed" "Worker reportó FAILED: ${FAIL_ERR}"
      continue
    fi
  fi

  if [[ -z "$ACTUAL_FILES" ]]; then
    record_failure "$ROUND" "gate1_empty_diff" "El worker terminó sin modificar ningún archivo en el worktree."
    continue
  fi

  # Normalizar/autogenerar result.json con la lista real de archivos de git diff (fuente de verdad)
  ACTUAL_FILES_JSON="$(printf '%s\n' "$ACTUAL_FILES" | jq -R . | jq -s .)"
  PREV_SUMMARY="Cambios aplicados en ronda ${ROUND}"
  if [[ -s "$RESULT_JSON" ]]; then
    PREV_SUMMARY="$(jq -r '.summary // "Cambios aplicados"' "$RESULT_JSON" 2>/dev/null || echo "Cambios aplicados")"
  fi
  jq -n \
    --arg status "COMPLETED" \
    --arg summary "$PREV_SUMMARY" \
    --argjson files_changed "$ACTUAL_FILES_JSON" \
    --argjson attempt "$ROUND" \
    '{status: $status, summary: $summary, files_changed: $files_changed, errors: [], attempt: $attempt}' > "$RESULT_JSON"

  # Comprobar prohibiciones fijas (.agents/ y manifiestos de dependencias)
  FORBIDDEN_HIT=""
  while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    case "$f" in
      .agents/*|*/.agents/*|package.json|*/package.json|package-lock.json|*/package-lock.json|pnpm-lock.yaml|*/pnpm-lock.yaml|yarn.lock|*/yarn.lock|go.mod|*/go.mod|go.sum|*/go.sum|requirements.txt|*/requirements.txt|pyproject.toml|*/pyproject.toml|Cargo.toml|*/Cargo.toml|Cargo.lock|*/Cargo.lock|composer.json|*/composer.json|composer.lock|*/composer.lock)
        FORBIDDEN_HIT="${FORBIDDEN_HIT} ${f}"
        ;;
    esac
  done <<< "$ACTUAL_FILES"

  if [[ -n "$FORBIDDEN_HIT" ]]; then
    git -C "$WORKTREE_DIR" checkout "$MERGE_BASE" -- $FORBIDDEN_HIT 2>/dev/null || true
    record_failure "$ROUND" "gate2_forbidden_paths" "Se tocaron rutas prohibidas (.agents/ o manifiestos de dependencias):${FORBIDDEN_HIT}"
    continue
  fi

  # Comprobar "## Rutas permitidas" de task.md (opcional: si no se define, se permite cualquier ruta no prohibida; admite directorios, '.', '*' y globs)
  ALLOWED_LIST="$(extract_allowed_paths)"
  if [[ -n "$ALLOWED_LIST" ]]; then
    OUT_OF_SCOPE=""
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      matched=0
      while IFS= read -r allowed; do
        [[ -z "$allowed" ]] && continue
        allowed_clean="${allowed%/}"
        allowed_clean="${allowed_clean#./}"
        if [[ "$allowed_clean" == "." || "$allowed_clean" == "*" || "$f" == "$allowed_clean" || "$f" == "${allowed_clean}/"* ]]; then
          matched=1
          break
        fi
        # Soporte para comodines/globs (ej. src/*.ts)
        # shellcheck disable=SC2053
        if [[ "$f" == $allowed_clean ]]; then
          matched=1
          break
        fi
      done <<< "$ALLOWED_LIST"
      if [[ "$matched" -eq 0 ]]; then
        OUT_OF_SCOPE="${OUT_OF_SCOPE} ${f}"
      fi
    done <<< "$ACTUAL_FILES"

    if [[ -n "$OUT_OF_SCOPE" ]]; then
      record_failure "$ROUND" "gate2_out_of_scope_paths" "Archivos fuera de '## Rutas permitidas' en task.md:${OUT_OF_SCOPE}"
      continue
    fi
  fi

  # Ejecutar checks/static del proyecto (desde rama principal sobre el worktree)
  STATIC_OUT=""
  if ! STATIC_OUT="$("${CHECKS_DIR}/static" "$WORKTREE_DIR" 2>&1)"; then
    record_failure "$ROUND" "gate2_static" "$STATIC_OUT"
    continue
  fi

  # --- PUERTA 3: checks/verify + checks/cleanup ---
  VERIFY_OUT="SKIPPED"
  if [[ -x "${CHECKS_DIR}/verify" ]]; then
    VERIFY_RC=0
    VERIFY_OUT="$(
      env -i "${CLEAN_ENV_ARGS[@]}" "AGENT_TEST_PREFIX=${CURRENT_PREFIX}" \
        "${CHECKS_DIR}/verify" "$WORKTREE_DIR" 2>&1
    )" || VERIFY_RC=$?

    # Limpieza obligatoria pase o falle verify
    if ! run_cleanup "$CURRENT_PREFIX"; then
      record_failure "$ROUND" "gate3_cleanup" "checks/cleanup falló o dejó filas con prefijo ${CURRENT_PREFIX}."
      continue
    fi

    if [[ "$VERIFY_RC" -ne 0 ]]; then
      record_failure "$ROUND" "gate3_verify" "$VERIFY_OUT"
      continue
    fi
  fi

  # --- PUERTA 4: Revisor independiente (otra familia) ---
  if [[ "$SKIP_REVIEW" -eq 0 ]]; then
    DIFF_FILE="${WORKTREE_DIR}/.agents/run/round-${ROUND}.diff"
    git -C "$WORKTREE_DIR" diff --cached "$PREV_ROUND_TREE" -- . ':!.agents/run' ':!.tmp' > "$DIFF_FILE"
    PREV_ROUND_TREE="$(git -C "$WORKTREE_DIR" write-tree)"

    run_reviewer_in_srt "$ROUND" ".agents/run/round-${ROUND}.diff"

    if ! validate_json_schema "$REVIEW_JSON" "review"; then
      record_failure "$ROUND" "gate4_reviewer_schema" "El revisor (${REVIEWER_ENGINE}/${REVIEWER_MODEL}) no devolvió un review.json válido contra review.schema.json."
      continue
    fi

    REVIEW_VERDICT="$(jq -r '.verdict' "$REVIEW_JSON")"
    if [[ "$REVIEW_VERDICT" != "PASS" ]]; then
      REVIEW_ISSUES="$(jq -c '.blocking_issues' "$REVIEW_JSON")"
      record_failure "$ROUND" "gate4_reviewer_reject" "Revisor rechazó el cambio: ${REVIEW_ISSUES}"
      continue
    fi
  else
    jq -n '{verdict: "PASS", summary: "Revisión omitida por --skip-review", blocking_issues: []}' > "$REVIEW_JSON"
  fi

  # Barrido final de limpieza antes de entregar para merge
  run_cleanup "TST_${TASK_PREFIX_ID}_"

  jq -n \
    --arg status "PASS" \
    --arg project "$PROJECT_NAME" \
    --arg task "$TASK_ID" \
    --arg worktree "$WORKTREE_DIR" \
    --arg branch "$BRANCH_NAME" \
    --argjson round "$ROUND" \
    --slurpfile result "$RESULT_JSON" \
    --slurpfile review "$REVIEW_JSON" \
    --arg static_evidence "$STATIC_OUT" \
    --arg verify_evidence "$VERIFY_OUT" \
    '{
      status: $status,
      project: $project,
      task: $task,
      round: $round,
      worktree: $worktree,
      branch: $branch,
      worker_result: $result[0],
      review: $review[0],
      evidence: {
        static: $static_evidence,
        verify: $verify_evidence
      }
    }'
  exit 0
done

# Si llegó aquí, agotó las rondas o quedó BLOCKED
run_cleanup "TST_${TASK_PREFIX_ID}_" || true

jq -n \
  --arg status "FAILED_CONVERGENCE" \
  --arg project "$PROJECT_NAME" \
  --arg task "$TASK_ID" \
  --arg worktree "$WORKTREE_DIR" \
  --arg branch "$BRANCH_NAME" \
  --arg attempts_log "$ATTEMPTS_JSONL" \
  '{
    status: $status,
    project: $project,
    task: $task,
    worktree: $worktree,
    branch: $branch,
    attempts_log: $attempts_log,
    message: "El worker no convergió en el máximo de rondas. Revisa attempts.jsonl y replantea la tarea."
  }'
exit 1
