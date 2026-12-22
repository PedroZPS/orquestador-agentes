# Orquestador de agentes

Un agente principal (Claude Code) planifica y decide; agentes más baratos ejecutan dentro de un sandbox
([`srt`](https://github.com/anthropic-experimental/sandbox-runtime)) y el resultado pasa controles antes de integrarse.
Versión pública: los nombres de proyectos, dominios e IP son de ejemplo.

## Recorrido de una tarea
1. El agente principal escribe `.agents/run/task.md`: objetivo, rutas permitidas y criterios de aceptación.
2. `bin/worker.sh` arma el perfil del sandbox, limpia el entorno (`env -i`) y lanza el agente en un worktree aislado.
3. **Control 1:** `git diff` y `result.json`. Manda lo que cambió de verdad, no lo que diga el agente.
4. **Control 2:** reglas estáticas y rutas permitidas, sin gastar tokens.
5. **Control 3:** pruebas del proyecto y limpieza de datos de prueba.
6. **Control 4:** revisión por un modelo de otra familia, con salida validada por esquema.
7. Hasta 3 rondas de corrección. La persona revisa la evidencia antes de integrar.

## Estructura
| Ruta | Contenido |
|---|---|
| `bin/` | `worker.sh` (motor) y `browser.sh` (pruebas en Chrome aislado) |
| `policies/` | Permisos del sandbox: base, por motor y por sistema operativo |
| `prompts/`, `schemas/` | Instrucciones y formato de salida del agente y del revisor |
| `skill/SKILL.md` | Cómo lo usa el agente principal |
| `tests/canary.sh` | Comprueba con señuelos que el aislamiento bloquea lectura, escritura y red |
| `ARCHITECTURE.html` | Simulador visual del flujo |

Cada proyecto declara lo suyo en `.agents/` (`project.json` y `checks/`); el motor es el mismo para todos.
