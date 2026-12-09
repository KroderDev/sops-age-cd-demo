# Demo de Despliegue Continuo Multi-Entorno (Docker Compose + GHCR + SOPS + age)

Repositorio de referencia para despliegue continuo (**Build once, deploy everywhere**) hacia `staging` y `prod` —ya sea **en una misma VM con aislamiento real entre entornos o en VMs separadas**— usando GitHub Actions, GitHub Container Registry (`ghcr.io`), Docker Compose (`secrets:`), Docker **rootless** por entorno y cifrado de secretos en reposo con **SOPS + `age`**.

## Arquitectura

- **Aplicación ([`src/server.js`](src/server.js) + [`src/secrets.js`](src/secrets.js))**: API HTTP mínima en Node.js sin dependencias externas, empaquetada con [`Dockerfile`](Dockerfile) multi-stage y usuario no-root (`10001:10001` por defecto).
  - Al arrancar, lee `/run/secrets/app_secrets` como un objeto JSON con valores de texto y mantiene los secretos en memoria. Los archivos cifrados pueden seguir usando YAML, incluso con valores multilínea: `sops --decrypt --output-type json` los convierte al formato de montaje. Si el archivo falta, no es legible o es inválido, la app falla al arrancar sin registrar su contenido.
  - `GET /health`: responde `200 OK` (`{"status":"ok"}`) para el `HEALTHCHECK` de Docker y verificación post-despliegue.
  - `GET /info`: expone `APP_ENV`, `APP_VERSION` y confirma si `DEMO_SECRET` está cargado en memoria (`demo_secret_loaded` y `demo_secret_length`), sin exponer su valor.
- **Orquestación ([`docker-compose.yml`](docker-compose.yml))**: cada entorno despliega su propio proyecto Compose (`sops-demo-<env>`), consume `${IMAGE_REF}` (promoción por digest `sha256`) o `${REGISTRY:-ghcr.io}/${GITHUB_REPOSITORY}:${IMAGE_TAG}`, publica `127.0.0.1:${APP_PORT:-8080}:8080` (por defecto `8081` para `staging`, `8080` para `prod`), aplica `restart: unless-stopped`, límites de recursos (`mem_limit`, `cpus`, `pids_limit`) y rotación de logs, pasa únicamente metadatos no sensibles (`APP_ENV`, `APP_VERSION`) en `environment:` y monta `${SECRETS_FILE_PATH:-/var/lib/sops-age-cd-demo/${APP_ENV:-local}/.secrets}` en `/run/secrets/app_secrets` en modo solo lectura mediante la directiva nativa `secrets:`.
- **Pipeline CD ([`.github/workflows/deploy.yml`](.github/workflows/deploy.yml) + [`.github/actions/deploy-vm/action.yml`](.github/actions/deploy-vm/action.yml))**:
  1. `build`: compila y ejecuta tests dentro del `Dockerfile`, etiqueta la imagen con el SHA corto (`${GITHUB_SHA::7}`), la publica en `ghcr.io` y resuelve su **manifest digest (`sha256:...`)**.
  2. `deploy-staging`: se conecta al usuario dedicado `deploy-staging` con su clave SSH, verifica que no pertenezca al grupo `docker` y que use un daemon **Docker rootless**, pasa `SOPS_AGE_KEY` por stdin de SSH y la entrega solo al proceso SOPS. Con un bloqueo por entorno (`/var/lib/sops-age-cd-demo/staging/.deploy.lock`), valida el JSON descifrado y comprueba que `APP_ENV` coincida con el entorno de destino. Publica el archivo de forma atómica en `/var/lib/sops-age-cd-demo/staging/.secrets.release.*/app_secrets`, recrea el contenedor y verifica `/info` en `127.0.0.1:${APP_PORT}`. Si el readiness falla, **revierte automáticamente** a la última release verificada. Opcionalmente ejecuta un smoke test externo contra `APP_URL`.
  3. `deploy-prod`: depende de `build` y `deploy-staging`, usa `environment: prod` (con aprobación manual) y despliega **exactamente el mismo digest** bajo `deploy-prod` con `secrets.prod.enc.yaml`.
- **Rollback ([`.github/workflows/rollback.yml`](.github/workflows/rollback.yml))**: workflow manual (`workflow_dispatch`) que recibe `environment` (`staging` o `prod`) e `image_tag` (SHA anterior) para restaurar una versión previa manteniendo el esquema de descifrado atómico y montaje en `/run/secrets/app_secrets`.
- Los despliegues y rollbacks comparten una cola por entorno en GitHub Actions; un despliegue nuevo no reemplaza un rollback pendiente.

---

## Seguridad en runtime

- **Aislamiento real por entorno (misma VM o VMs separadas)**: cada entorno usa su propio usuario Linux (`deploy-staging` / `deploy-prod`), su propia clave SSH restringida (`restrict`), su propio daemon **Docker rootless** (sin pertenecer al grupo `docker`), su propio directorio `/var/lib/sops-age-cd-demo/<env>` (`0700`), su propio bloqueo y su propio proyecto Compose (`sops-demo-<env>`). Ningún entorno puede ver los contenedores ni leer los secretos del otro, y los límites de cgroup v2 (`mem_limit`, `cpus`, `pids_limit`) evitan que `staging` consuma recursos de `prod`.
- **Secretos fuera de la configuración del contenedor**: los valores se leen del archivo montado; el entorno del proceso solo recibe metadatos no sensibles de la aplicación.
- **Permisos estrictos en host y contenedor**: `/var/lib/sops-age-cd-demo/<env>` y el directorio de cada despliegue tienen permisos `0700`. El archivo `app_secrets` tiene permisos `0400` y su propietario dentro del user namespace coincide con el UID/GID no-root del contenedor (`10001:10001`).
- **Texto plano en disco**: tanto el JSON temporal como el archivo montado se escriben sin cifrar en el sistema de archivos. Los permisos no habilitan el cifrado en reposo; configúralo en el almacenamiento de la VM y protege o excluye estas rutas en las copias de seguridad y snapshots.
- **Reinicios, despliegues fallidos y rollback automático**: `restart: unless-stopped` vuelve a montar el mismo archivo que usaba el contenedor. Un candidato fallido no sobrescribe el archivo anterior. Si Compose reemplaza el contenedor y falla la comprobación de readiness, el script restaura automáticamente la última release verificada (reutilizando su Compose y archivo de secretos). Después de un despliegue exitoso se eliminan los archivos de despliegues que ningún contenedor (activo o detenido) tenga montados.

---

## 1. Generar claves asimétricas con `age-keygen`

Instala `age` y `sops` en tu máquina local y genera un par de claves independiente por cada entorno:

```bash
age-keygen -o staging.agekey
age-keygen -o prod.agekey
```

> [!CAUTION]
> Los archivos `*.agekey` contienen las claves privadas y están bloqueados por `.gitignore`. Nunca los subas al repositorio.

Extrae las claves públicas (`# public key: age1...`):

```bash
grep "public key:" staging.agekey prod.agekey
```

Actualiza [`.sops.yaml`](.sops.yaml) reemplazando los placeholders con las claves públicas reales de `staging` y `prod`.

---

## 2. Cifrar los archivos de secretos con `sops`

Crea los archivos cifrados a partir de las plantillas de ejemplo, edita el valor real de `DEMO_SECRET` y cífralos en sitio:

```bash
cp secrets.staging.example.yaml secrets.staging.enc.yaml
cp secrets.prod.example.yaml secrets.prod.enc.yaml

# Edita DEMO_SECRET en ambos archivos antes de cifrarlos
sops -e -i secrets.staging.enc.yaml
sops -e -i secrets.prod.enc.yaml
```

Verifica que únicamente los archivos cifrados (`*.enc.yaml`) y las plantillas (`*.example.yaml`) puedan ser rastreados por Git:

```bash
git status
```

Cualquier archivo `secrets.*.yaml` en texto plano, `.env`, `.secrets`, `.secrets.*`, `*.tmp` o `*.agekey` será ignorado automáticamente por [`.gitignore`](.gitignore).

---

## 3. Preparar VMs y configurar Environments en GitHub

### En la(s) VM(s)

El mismo script [`scripts/setup-vm.sh`](scripts/setup-vm.sh) aprovisiona una VM compartida o VMs independientes mediante la variable `ENVS`:

```bash
# Opción A: una sola VM para staging y prod (aislados por usuario + Docker rootless)
sudo ENVS="staging prod" bash scripts/setup-vm.sh

# Opción B: VMs separadas (ejecutar en cada VM con su entorno)
sudo ENVS="staging" bash scripts/setup-vm.sh
sudo ENVS="prod" bash scripts/setup-vm.sh
```

También puedes pasar `STAGING_SSH_PUBKEY` y/o `PROD_SSH_PUBKEY` para instalar automáticamente las claves públicas con la opción `restrict` en `authorized_keys`.

El script instala Docker Engine, Compose plugin, `docker-ce-rootless-extras`, SOPS, `jq`, `flock`, `uidmap` y `slirp4netns`; desactiva el daemon rootful por defecto; delega los controladores cgroup v2 (`cpu`, `cpuset`, `io`, `memory`, `pids`) a las sesiones de usuario; y crea por cada entorno el usuario `deploy-<env>`, su daemon Docker rootless persistente (`loginctl enable-linger`) y `/var/lib/sops-age-cd-demo/<env>` (`0700`).

Si colocas un reverse proxy (Nginx/Caddy/Traefik) gestionado aparte de los stacks, enruta cada host al puerto loopback del entorno correspondiente (por ejemplo `staging.example.com` -> `127.0.0.1:8081` y `app.example.com` -> `127.0.0.1:8080`).

### En GitHub (`Settings -> Environments`)

La topología (misma VM o VMs separadas) se decide únicamente en la configuración de los Environments `staging` y `prod`, sin cambiar el pipeline.

**Environment secrets** (en cada Environment):

| Secreto | Descripción |
| :--- | :--- |
| `VM_HOST` | IP o dominio de la VM (igual en ambos si comparten VM; distinta si son VMs separadas) |
| `VM_USER` | Usuario dedicado del entorno (`deploy-staging` o `deploy-prod`) |
| `VM_SSH_KEY` | Clave privada SSH exclusiva de ese entorno |
| `SOPS_AGE_KEY` | Contenido completo de `staging.agekey` (para `staging`) o `prod.agekey` (para `prod`) |

**Environment variables** (en cada Environment):

| Variable | Descripción |
| :--- | :--- |
| `APP_PORT` | Puerto loopback en la VM (por defecto `8081` en `staging`, `8080` en `prod`; deben ser distintos si comparten VM) |
| `APP_URL` | *(Opcional)* URL pública base (ej. `https://staging.example.com`) para ejecutar un smoke test desde el runner |
| `VM_PORT` | *(Opcional)* Puerto SSH de la VM (por defecto `22`) |

> [!IMPORTANT]
> Para habilitar aprobación manual antes de pasar a producción, ve a **Settings -> Environments -> `prod`**, marca **Required reviewers** y agrega uno o más revisores autorizados.

---

## 4. Probar el flujo localmente antes de subirlo a GitHub

Ejecuta los comandos con un usuario no-root que tenga acceso a Docker. Compose usará su UID/GID para leer el archivo local con permisos `0400`.

1. **Ejecutar pruebas unitarias de la API**:

   ```bash
   npm test
   ```

2. **Construir la imagen Docker localmente**:

   ```bash
   export GITHUB_REPOSITORY="tu-usuario/tu-repo"
   export IMAGE_TAG="$(git rev-parse --short=7 HEAD)"
   docker build -t "ghcr.io/${GITHUB_REPOSITORY}:${IMAGE_TAG}" .
   ```

3. **Descifrar a un archivo temporal gitignored y montar con Docker Compose (ejemplo con `staging`)**:

   ```bash
   export APP_ENV="staging"
   export APP_VERSION="${IMAGE_TAG}"
   export APP_UID="$(id -u)"
   export APP_GID="$(id -g)"
   export SECRETS_FILE_PATH="${PWD}/.secrets.local"

   (
     umask 077
     tmp="$(mktemp "${SECRETS_FILE_PATH}.tmp.XXXXXXXX")" || exit 1
     trap 'rm -f "$tmp"' EXIT
     SOPS_AGE_KEY="$(cat staging.agekey)" sops --decrypt --output-type json secrets.staging.enc.yaml > "$tmp" &&
       chmod 0400 "$tmp" &&
       mv -f "$tmp" "$SECRETS_FILE_PATH"
   ) && docker compose up -d --remove-orphans --force-recreate
   ```

4. **Verificar endpoints locales**:

   ```bash
   curl -fsS http://127.0.0.1:8080/health
   curl -fsS http://127.0.0.1:8080/info
   ```

   Deberías ver `environment: "staging"`, `version` con el SHA corto y `demo_secret_loaded: true`.

5. **Limpiar el entorno local**:

   ```bash
   docker compose down
   rm -f .secrets.local
   ```

---

## Evolución futura: esquema híbrido con Cloud KMS + RAM (`/dev/shm`)

La parametrización mediante `SECRETS_FILE_PATH` permite pasar del almacenamiento persistente en `/var/lib/sops-age-cd-demo` a un archivo descifrado en RAM (`tmpfs`) al arrancar la VM con Cloud KMS **sin modificar la aplicación ni el `Dockerfile`**:

1. **Añadir KMS en [`.sops.yaml`](.sops.yaml)**: agrega el identificador de `gcp_kms` o `aws_kms` junto a las claves `age` (para conservar acceso híbrido o respaldo) y re-cifra los archivos existentes con:

   ```bash
   sops updatekeys secrets.staging.enc.yaml
   sops updatekeys secrets.prod.enc.yaml
   ```

2. **Descifrar en RAM al arrancar mediante `systemd`**: configura una unidad `systemd` (`Type=oneshot`, `Before=docker.service` o previa al arranque de la app) en la VM. La unidad debe crear `/dev/shm/sops-age-cd-demo` con permisos `0700` y usar la identidad IAM de la instancia para ejecutar `sops --decrypt --output-type json` hacia `/dev/shm/sops-age-cd-demo/app_secrets` con permisos `0400` y propietario alineado al contenedor.
3. **Cambiar la ruta en Compose**: adapta la acción de despliegue para que Compose reciba `SECRETS_FILE_PATH` del flujo que prepara los archivos por despliegue en `/dev/shm` en lugar del directorio persistente. La app seguirá leyendo `/run/secrets/app_secrets` sin cambios.

---

## Rollback rápido

Si necesitas volver a una versión anterior ya publicada en `ghcr.io`:

1. Ve a **Actions -> Rollback Deployment -> Run workflow**.
2. Selecciona `environment` (`staging` o `prod`).
3. Ingresa el `image_tag` (SHA corto de 7 caracteres de un despliegue estable con la etiqueta de imagen `io.petrel.secrets-contract=file-json-v1`). Las imágenes previas a esta migración se rechazan antes de cambiar el archivo de secretos o el contenedor en ejecución.
4. Si elegiste `prod`, aprueba el despliegue en el gate de *Required reviewers*.

Para el primer despliegue de la migración, conserva la configuración anterior y un procedimiento de recuperación para esa versión: el workflow de rollback no puede restaurar imágenes previas a `file-json-v1`.
