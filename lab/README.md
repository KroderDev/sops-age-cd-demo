# Laboratorio Local con Contenedor Toolbox + `act`

Carpeta y `Makefile` locales (**no versionados**) para probar todo el flujo CD sin instalar `act`, `sops`, `age` ni `node` en tu sistema operativo.

## Único requisito en tu máquina
- **Docker** en ejecución (más `make` y `bash`).

## Uso rápido

```bash
make help
make test          # Ejecuta las pruebas unitarias
make lab-up        # Construye toolbox, levanta registry + 2 VMs y cifra secretos de demo
make lab-demo      # Ejecuta build -> deploy-staging -> deploy-prod con act
make lab-test-secrets # En staging, rechaza secretos de otro entorno y verifica el reinicio tras un fallo de Compose
make lab-status    # Muestra contenedores y responde /info de staging (18081) y prod (18082)
make lab-rollback ENV=staging TAG=<sha>
make lab-down      # Apaga las VMs y restaura .sops.yaml
make lab-clean     # Limpia también la imagen del toolbox
```

`act` usa una copia temporal de los workflows sin `queue: max`, una opción del scheduler de GitHub Actions que no admite el simulador local.

Si quieres probar comandos manuales de `act`, `sops` o `age` dentro del entorno aislado:

```bash
make lab-shell
```
