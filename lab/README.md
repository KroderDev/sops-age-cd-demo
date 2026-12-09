# Laboratorio Local con Contenedor Toolbox + `act`

Carpeta y `Makefile` locales para probar todo el flujo CD sin instalar `act`, `sops`, `age` ni `node` en tu sistema operativo. Soporta las dos topologías con el mismo pipeline:

- **`TOPOLOGY=separate`** *(por defecto)*: dos VMs simuladas (`vm-staging` y `vm-prod`), cada una con su usuario Linux y daemon Docker rootless.
- **`TOPOLOGY=single`**: una sola VM simulada (`vm-shared`) con `deploy-staging` y `deploy-prod`, cada uno con su clave SSH, directorio de secretos `0700` y daemon Docker rootless independiente.

## Único requisito en tu máquina
- **Docker** en ejecución (más `make` y `bash`).

## Uso rápido

```bash
make help
make test                            # Ejecuta las pruebas unitarias
make lab-up                          # Levanta registry + 2 VMs (TOPOLOGY=separate)
make lab-up TOPOLOGY=single          # Levanta registry + 1 VM compartida (TOPOLOGY=single)
make lab-demo                        # Ejecuta build (con digest) -> deploy-staging -> deploy-prod con act
make lab-test-isolation              # Verifica aislamiento entre staging y prod (requiere TOPOLOGY=single)
make lab-test-secrets                # Prueba entorno incorrecto, fallo de Compose y rollback automático
make lab-status                      # Muestra contenedores y consulta /info de staging (18081) y prod (18082)
make lab-rollback ENV=staging TAG=<sha>
make lab-down                        # Apaga las VMs y restaura .sops.yaml
make lab-clean                       # Limpia también las imágenes del laboratorio
```

`act` usa una copia temporal de los workflows sin `queue: max`, una opción del scheduler de GitHub Actions que no admite el simulador local.

Si quieres probar comandos manuales de `act`, `sops` o `age` dentro del entorno aislado:

```bash
make lab-shell
```
