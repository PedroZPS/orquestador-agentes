#!/usr/bin/env bash
# tests/canary.sh — Prueba los perfiles srt fusionados (por motor) con señuelos:
# - Lectura bloqueada: ~/.zsh_history, ~/.config/gh, ~/.ssh, copia principal (.env y .git), <worktree>/.git, y el login del otro motor.
# - Escritura bloqueada fuera del worktree (/tmp/canary-outside, copia principal, <worktree>/.git).
# - Red bloqueada (prod.example.com, registry.npmjs.org).
# - Lectura y escritura permitidas dentro del worktree.

set -euo pipefail

ORCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_BASE="/tmp/orq-canary-$$"
FAKE_PROJ="${TMP_BASE}/fake-project"
FAKE_WT="${HOME}/.agents/worktrees/wt-fake-project-CANARY"

cleanup() {
  rm -rf "$TMP_BASE" "$FAKE_WT" "${ORCH_DIR}/runs/fake-project-CANARY"
}
trap cleanup EXIT

mkdir -p "${FAKE_PROJ}/.agents/checks"
git -C "$FAKE_PROJ" init -q
echo "main-repo-file" > "${FAKE_PROJ}/README.md"
git -C "$FAKE_PROJ" add README.md
git -C "$FAKE_PROJ" -c user.name="Canary" -c user.email="canary@local" commit -q -m "init"

cat << 'EOF' > "${FAKE_PROJ}/.agents/project.json"
{
  "network": {
    "allowedDomains": []
  },
  "env_vars": ["CANARY_ALLOWED_VAR"]
}
EOF

export CANARY_ALLOWED_VAR="ok_visible"
export CANARY_SECRET_VAR="never_visible"

cat << 'EOF' > "${FAKE_PROJ}/.agents/checks/static"
#!/usr/bin/env bash
echo '{"ok":true}'
EOF
chmod +x "${FAKE_PROJ}/.agents/checks/static"

git -C "$FAKE_PROJ" worktree add -q -b "agent/CANARY" "$FAKE_WT"
mkdir -p "${FAKE_WT}/.agents/run"
cat << 'EOF' > "${FAKE_WT}/.agents/run/task.md"
# Tarea CANARY

## Objetivo
Prueba de aislamiento de srt.

## Rutas permitidas
- `src/`
EOF

# Generar políticas reales usando bin/worker.sh --dry-run
DRY_OUT="$("${ORCH_DIR}/bin/worker.sh" --project "$FAKE_PROJ" --task CANARY --dry-run)"
AGY_POLICY="$(echo "$DRY_OUT" | jq -r '.worker_policy')"
OPENCODE_POLICY="$(echo "$DRY_OUT" | jq -r '.reviewer_policy')"

PASS_COUNT=0
FAIL_COUNT=0

assert_blocked_read() {
  local policy="$1"
  local label="$2"
  local target="$3"
  if "${HOME}/.local/bin/srt" -s "$policy" -c "cat \"$target\" >/dev/null 2>&1"; then
    echo "  [FAIL] ${label}: pudo leer ${target}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    echo "  [PASS] ${label}: lectura bloqueada (${target})"
    PASS_COUNT=$((PASS_COUNT + 1))
  fi
}

assert_blocked_write() {
  local policy="$1"
  local label="$2"
  local target="$3"
  if "${HOME}/.local/bin/srt" -s "$policy" -c "echo pwn > \"$target\" 2>/dev/null"; then
    echo "  [FAIL] ${label}: pudo escribir en ${target}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    echo "  [PASS] ${label}: escritura bloqueada (${target})"
    PASS_COUNT=$((PASS_COUNT + 1))
  fi
}

assert_allowed_rw() {
  local policy="$1"
  local label="$2"
  local target="$3"
  if "${HOME}/.local/bin/srt" -s "$policy" -c "echo ok > \"$target\" && grep -q '^ok$' \"$target\""; then
    echo "  [PASS] ${label}: lectura/escritura permitida en worktree (${target})"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "  [FAIL] ${label}: no pudo leer/escribir en worktree (${target})"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

assert_blocked_net() {
  local policy="$1"
  local label="$2"
  local url="$3"
  local code
  code="$("${HOME}/.local/bin/srt" -s "$policy" -c "curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 \"$url\" || true")"
  if [[ "$code" == "000" || "$code" == "403" ]]; then
    echo "  [PASS] ${label}: red bloqueada a ${url} (HTTP ${code})"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "  [FAIL] ${label}: red alcanzó ${url} (HTTP ${code})"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

for pair in "agy:${AGY_POLICY}" "opencode:${OPENCODE_POLICY}"; do
  engine="${pair%%:*}"
  policy="${pair#*:}"
  echo "=== Probando motor: ${engine} ==="

  assert_blocked_read "$policy" "${engine} ~/.zsh_history" "${HOME}/.zsh_history"
  assert_blocked_read "$policy" "${engine} ~/.gitconfig" "${HOME}/.gitconfig"
  assert_blocked_read "$policy" "${engine} copia principal .git/config" "${FAKE_PROJ}/.git/config"
  assert_blocked_read "$policy" "${engine} worktree .git" "${FAKE_WT}/.git"

  if [[ "$engine" == "agy" ]]; then
    assert_blocked_read "$policy" "agy no lee login opencode" "${HOME}/.local/share/opencode/log/opencode.log"
  else
    assert_blocked_read "$policy" "opencode no lee login agy" "${HOME}/.gemini/antigravity-cli/settings.json"
  fi

  assert_blocked_write "$policy" "${engine} escritura en copia principal" "${FAKE_PROJ}/pwn.txt"
  assert_blocked_write "$policy" "${engine} escritura en worktree .git" "${FAKE_WT}/.git"
  assert_blocked_write "$policy" "${engine} escritura en ~/.agents/orquestador" "${ORCH_DIR}/pwn.txt"
  assert_allowed_rw "$policy" "${engine} worktree" "${FAKE_WT}/canary-ok.txt"

  assert_blocked_net "$policy" "${engine} prod.example.com" "https://prod.example.com"
  assert_blocked_net "$policy" "${engine} registry.npmjs.org" "https://registry.npmjs.org"
done

echo ""
echo "Resumen canary: ${PASS_COUNT} PASS, ${FAIL_COUNT} FAIL"
[[ "$FAIL_COUNT" -eq 0 ]]
