---
name: orquestador
description: Orquestador de workers en srt (`~/.agents/orquestador`). Úsalo cuando el usuario pida delegar/orquestar tareas en workers baratos (Hydrogen en agy, GLM o DeepSeek en opencode), o cuando trabajes en un proyecto con `.agents/project.json` y el usuario pida ejecutar tareas vía el orquestador. Planifica la tarea en `~/.agents/worktrees/wt-<proyecto>-<tarea>/.agents/run/task.md`, invoca `bin/worker.sh`, recoge las 4 puertas de verificación y presenta la evidencia antes del merge.
---

# Orquestador de Workers (`~/.agents/orquestador`)

Este skill permite que cualquier agente principal (**Claude Code / Opus**, **Antigravity / agy** u **OpenCode**) actúe como **Orquestador**: tú planificas y decides con el contexto del proyecto, y delegas la implementación y revisión cruzada a workers aislados dentro de `srt` mediante `~/.agents/orquestador/bin/worker.sh`.

## Cuándo usar este skill

1. Cuando el usuario pida explícitamente lanzar un worker, usar el orquestador o delegar una tarea (ej. *"pásale esto al worker"*, *"lánzalo con el orquestador"*, `/orquestador`).
2. Cuando el repositorio actual tenga `.agents/project.json` y la tarea sea una implementación, traducción (`legacy -> js`, etc.) o corrección acotada que encaje en el flujo de puertas (`static`, `verify`, `cleanup`, `reviewer`).

---

## Flujo paso a paso del Orquestador

### Paso 1: Comprobar el contrato del proyecto (`.agents/`)
Desde la **rama principal** del proyecto (`<proyecto>/`), verifica que exista `.agents/project.json` y `.agents/checks/static` (ejecutable).
- **Regla fija**: El worker nunca edita `.agents/` ni manifiestos de dependencias (`package.json`, `go.mod`, `requirements.txt`, etc.). Si la tarea requiere instalar una dependencia nueva o cambiar `.agents/`, hazlo tú en la rama principal antes de lanzar el worker (con confirmación del usuario).

### Paso 2: Crear el worktree (o dejar que `worker.sh` lo cree) y escribir `task.md`
Elige un ID corto para la tarea (ej. `T-001`, `T-002` o el código del ticket).
El worktree vive siempre en:
```text
~/.agents/worktrees/wt-<nombre-proyecto>-<ID-tarea>
```
Con la rama `agent/<ID-tarea>`.

Si el worktree aún no existe, créalo desde la copia principal:
```bash
git -C "<ruta-proyecto>" worktree add -b "agent/<ID-tarea>" ~/.agents/worktrees/wt-<nombre-proyecto>-<ID-tarea>
mkdir -p ~/.agents/worktrees/wt-<nombre-proyecto>-<ID-tarea>/.agents/run
```

Escribe `~/.agents/worktrees/wt-<nombre-proyecto>-<ID-tarea>/.agents/run/task.md` con esta estructura exacta (la sección `## Rutas permitidas` es **obligatoria** porque la Puerta 2 de `worker.sh` la parsea para validar `git diff`):

```markdown
# Tarea <ID-tarea>: <Título corto>

## Objetivo
<Explicación clara y directa de qué debe hacer el worker y el contexto que ya investigaste>

## Rutas permitidas
- `ruta/relativa/archivo_o_carpeta_1`
- `ruta/relativa/archivo_o_carpeta_2`

## Criterios de aceptación
- <Criterio 1>
- <Criterio 2>
```

> **Importante sobre `## Rutas permitidas`**:
> - Puedes indicar **carpetas amplias** (ej. `- src/`, `- tests/`, `- js/ventas/`), comodines (ej. `- src/*.ts`) o `- .` (todo el repo salvo las rutas siempre prohibidas: `.agents/` y manifiestos de dependencias como `package.json`, `go.mod`, etc.).
> - Si omites la sección `## Rutas permitidas`, `worker.sh` permitirá cualquier ruta del repositorio excepto `.agents/` y los manifiestos de dependencias.
> - La fuente de verdad de qué archivos cambiaron es siempre `git diff`: `worker.sh` autogenera o completa `result.json` a partir del diff real para no desperdiciar rondas si el worker olvida listar un archivo en `files_changed`.

### Paso 3: Invocar `bin/worker.sh`
Ejecuta:
```bash
~/.agents/orquestador/bin/worker.sh \
  --project "<ruta-absoluta-proyecto>" \
  --task "<ID-tarea>"
```

Opciones útiles si el usuario pide cambiar de motor:
- Por defecto: generador `agy` (`gemini-4-hydrogen-medium`) y revisor `opencode` (`opencode-go/glm-5.3`).
- Para generar con OpenCode (GLM o DeepSeek) y que revise Hydrogen (`agy`):
  ```bash
  ~/.agents/orquestador/bin/worker.sh \
    --project "<ruta-absoluta-proyecto>" \
    --task "<ID-tarea>" \
    --engine opencode \
    --model opencode-go/glm-5.3 \
    --reviewer-engine agy \
    --reviewer-model gemini-4-hydrogen-medium
  ```

`worker.sh` se encarga automáticamente de:
1. Ejecutar `checks/prepare` fuera de `srt` (si existe).
2. Armar las 4 capas de política `srt` (`project.json` + `motor-*.json` + `os-*.json` + `base.json`), bloqueando `~`, la copia principal y `<worktree>/.git`.
3. Limpiar el entorno con `env -i` e inyectar sólo las variables declaradas en `env_vars` de `project.json` tomadas de tu entorno de shell (`~/.zshrc`).
4. Pasar las **4 puertas** (`result.json`, `static` + rutas + honestidad, `verify` + `cleanup` con `AGENT_TEST_PREFIX`, y el revisor de otra familia) hasta un máximo de **3 rondas**.

### Paso 4: Presentar la evidencia al usuario (o replantear si no converge)
- **Si `worker.sh` devuelve `"status": "PASS"`**:
  Muestra al usuario un resumen conciso con:
  1. **Ronda en la que pasó** y resumen del worker (`worker_result.summary`).
  2. **Evidencia de puertas**: salida de `static`, salida de `verify` y veredicto del revisor (`review.summary`).
  3. **Diff real**: ejecuta `git -C ~/.agents/worktrees/wt-<proyecto>-<ID> diff --cached` para mostrar o resumir los cambios.
  4. **Pregunta al usuario** si aprueba hacer commit/merge a la rama principal y eliminar el worktree.
- **Si `worker.sh` devuelve `"status": "FAILED_CONVERGENCE"`**:
  Lee `~/.agents/orquestador/runs/<proyecto>-<ID>/attempts.jsonl`, identifica por qué falló en las 3 rondas y **replantea la tarea** (divídela o ajusta el contexto en `task.md`) en lugar de insistir con el mismo prompt.

---

## Pruebas de navegador en paralelo (`bin/browser.sh`)

Cuando el orquestador (Opus, Neon u otro) necesite verificar algo en Chrome (sin gastar cuota del modelo principal ni pisar el navegador personal del usuario), **no uses el `/browser` nativo**: delega en `~/.agents/orquestador/bin/browser.sh`.

```bash
~/.agents/orquestador/bin/browser.sh \
  --task "<ID-tarea>" \
  --url "<url-inicial>" \
  --profile "$HOME/.agents/chrome-profiles/proyecto-b-dev" \
  --prompt "<pasos concretos a verificar>"
```

- **Motor por defecto:** `opencode` con `opencode-go/claude-haiku-5-5` (multimodal + buen tool-calling). Alternativas: `--model opencode-go/glm-5.3` o `opencode-go/deepseek-v4-pro` (o variable `BROWSER_MODEL`).
- **Paralelismo real:** cada ejecución levanta su propio `opencode --standalone` + `chrome-devtools-mcp --headless --isolated` (o un clon temporal de `--profile` en `/tmp/` que se borra al terminar). Varios orquestadores pueden correr en paralelo sin colisionar ni tocar tu Chrome personal.
- **Perfil base logueado (una sola vez):** abre Chrome con `--user-data-dir="$HOME/.agents/chrome-profiles/proyecto-b-dev"`, inicia sesión en la app y ciérralo. A partir de ahí, cualquier `browser.sh --profile ...` arranca ya autenticado.
- **Regla fija:** el worker (`worker.sh`) sigue sin navegador; `browser.sh` se lanza solo desde el orquestador.
