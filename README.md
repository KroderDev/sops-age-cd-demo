# Demo de Despliegue Continuo Multi-Entorno (Docker Compose + GHCR + SOPS + age)

Repositorio de referencia para despliegue continuo (**Build once, deploy everywhere**) hacia dos VMs independientes (`staging` y `prod`) usando GitHub Actions, GitHub Container Registry (`ghcr.io`), Docker Compose y cifrado de secretos en reposo con **SOPS + `age`**.

## Arquitectura

- **Aplicación (`src/server.js`)**: API HTTP mínima en Node.js sin dependencias externas, empaquetada con `Dockerfile` multi-stage y usuario no-root (`10001:10001`).
  - `GET /health`: responde `200 OK` (`{"status":"ok"}`) para el `HEALTHCHECK` de Docker y verificación post-despliegue.
  - `GET /info`: expone `APP_ENV`, `APP_VERSION` y confirma si `DEMO_SECRET` está cargado en memoria (`demo_secret_loaded` y `demo_secret_length`), sin exponer su valor.
- **Orquestación (`docker-compose.yml`)**: consume `ghcr.io/${GITHUB_REPOSITORY}:${IMAGE_TAG}`, publica `127.0.0.1:8080:8080`, aplica `restart: unless-stopped` y recibe `APP_ENV`, `APP_VERSION` y `DEMO_SECRET` exclusivamente desde el entorno en memoria (sin `.env`).
- **Pipeline CD ([`.github/workflows/deploy.yml`](.github/workflows/deploy.yml))**:
  1. `build`: compila y ejecuta tests dentro del `Dockerfile`, etiqueta la imagen con el SHA corto (`${GITHUB_SHA::7}`) y la publica en `ghcr.io`.
  2. `deploy-staging`: despliega en la VM de `staging` pasando `SOPS_AGE_KEY` solo por stdin de la sesión SSH (en memoria, sin tocar disco ni argumentos CLI) y ejecutando `sops exec-env secrets.staging.enc.yaml "docker compose up -d --remove-orphans"`.
  3. `deploy-prod`: depende de `build` y `deploy-staging`, usa `environment: prod` (con aprobación manual) y despliega **exactamente la misma imagen** con `secrets.prod.enc.yaml`.
- **Rollback ([`.github/workflows/rollback.yml`](.github/workflows/rollback.yml))**: workflow manual (`workflow_dispatch`) que recibe `environment` (`staging` o `prod`) e `image_tag` (SHA anterior) para restaurar una versión previa manteniendo los secretos vigentes.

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

Cualquier archivo `secrets.*.yaml` en texto plano, `.env` o `*.agekey` será ignorado automáticamente por [`.gitignore`](.gitignore).

---

## 3. Preparar VMs y configurar Environments en GitHub

### En cada VM (`staging` y `prod`)

Ejecuta el script de aprovisionamiento en una VM Ubuntu:

```bash
sudo bash scripts/setup-vm.sh
```

Si planeas colocar un reverse proxy (Nginx/Caddy/Traefik) delante, apunta al puerto local `127.0.0.1:8080`.

### En GitHub (`Settings -> Environments`)

Crea dos environments: `staging` y `prod`. En **cada uno**, configura los siguientes **Environment secrets**:

| Secreto | Descripción |
| :--- | :--- |
| `VM_HOST` | IP o dominio de la VM correspondiente al entorno |
| `VM_USER` | Usuario SSH con permisos en el grupo `docker` |
| `VM_SSH_KEY` | Clave privada SSH para conectarse a esa VM |
| `SOPS_AGE_KEY` | Contenido completo de `staging.agekey` (para `staging`) o `prod.agekey` (para `prod`) |

> [!IMPORTANT]
> Para habilitar aprobación manual antes de pasar a producción, ve a **Settings -> Environments -> `prod`**, marca **Required reviewers** y agrega uno o más revisores autorizados.

---

## 4. Probar el flujo localmente antes de subirlo a GitHub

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

3. **Probar el descifrado en memoria + Docker Compose (ejemplo con `staging`)**:

   ```bash
   export SOPS_AGE_KEY="$(cat staging.agekey)"
   export APP_VERSION="${IMAGE_TAG}"

   sops exec-env secrets.staging.enc.yaml "docker compose up -d --remove-orphans"
   ```

4. **Verificar endpoints locales**:

   ```bash
   curl -fsS http://127.0.0.1:8080/health
   curl -fsS http://127.0.0.1:8080/info
   ```

   Deberías ver `APP_ENV: "staging"`, `APP_VERSION` con el SHA corto y `demo_secret_loaded: true`.

5. **Limpiar el entorno local**:

   ```bash
   docker compose down
   unset SOPS_AGE_KEY
   ```

---

## Rollback rápido

Si necesitas volver a una versión anterior ya publicada en `ghcr.io`:

1. Ve a **Actions -> Rollback Deployment -> Run workflow**.
2. Selecciona `environment` (`staging` o `prod`).
3. Ingresa el `image_tag` (SHA corto de 7 caracteres del despliegue estable anterior).
4. Si elegiste `prod`, aprueba el despliegue en el gate de *Required reviewers*.
