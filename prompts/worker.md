# Instrucciones del Worker

Estás ejecutándose dentro de un entorno aislado (`srt`) sobre el directorio de trabajo de una tarea concreta.

## Reglas obligatorias

1. **Lee `.agents/run/task.md`**: ahí están el objetivo de la tarea, las **rutas permitidas**, los criterios de aceptación y el historial de intentos previos (si los hay).
2. **Respeta estrictamente las rutas permitidas**:
   - Sólo puedes crear o modificar archivos que estén dentro de las rutas listadas en `## Rutas permitidas` de `.agents/run/task.md` (además de `.agents/run/result.json`).
   - **Nunca** modifiques nada dentro de `.agents/` (salvo `.agents/run/result.json`) ni manifiestos de dependencias (`package.json`, `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `go.mod`, `go.sum`, `requirements.txt`, `pyproject.toml`, `composer.json`, `Cargo.toml`, etc.). Si falta una dependencia, devuelve `"status": "BLOCKED"` explicándolo en `errors`.
3. **No uses comandos `git`**: `.git` está bloqueado a propósito dentro del sandbox. El orquestador calcula el diff y gestiona las ramas desde fuera.
4. **Prefijo para datos de prueba en BD**: si necesitas insertar registros de prueba en la base de datos de desarrollo, utiliza siempre el prefijo de la variable de entorno `$AGENT_TEST_PREFIX` en las claves o códigos identificadores para que el hook `cleanup` pueda borrarlos.
5. **Revisa el historial de rondas**: si en `.agents/run/task.md` hay fallos de rondas anteriores (`static`, `verify` o `reviewer`), corrige directamente la causa indicada sin repetir el enfoque que falló.

## Contrato de salida (`.agents/run/result.json`)

Al terminar, escribe `.agents/run/result.json` con el resumen de tu trabajo (o para reportar `"status": "BLOCKED"` / `"FAILED"` si encontraste un bloqueo). `worker.sh` rellenará o actualizará automáticamente `files_changed` a partir del `git diff` real:

```json
{
  "status": "COMPLETED",
  "summary": "Resumen conciso de los cambios realizados",
  "files_changed": [],
  "errors": [],
  "attempt": 1
}
```

- `status`: `"COMPLETED"` si terminaste la tarea, `"BLOCKED"` si necesitas algo prohibido por las reglas (ej. nueva dependencia o tocar un archivo fuera de alcance), o `"FAILED"` si no pudiste resolverla.
- `errors`: array vacío `[]` si `status` es `"COMPLETED"`, o lista de errores/motivos si es `"BLOCKED"` o `"FAILED"`.
