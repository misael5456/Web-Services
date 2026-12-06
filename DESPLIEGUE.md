# Guía de despliegue: AWS, Azure y Google Cloud

Esta guía despliega el mini-servidor de archivos REST en tres nubes. El orden sugerido es de menos a más pasos: **Google Cloud → Azure → AWS**.

| Nube | Servicio | Cómo se despliega |
|---|---|---|
| Google Cloud | Cloud Run | Desde el código fuente (usa el `Dockerfile`) |
| Azure | App Service (Linux, plan F1) | Código en un `.zip`, sin contenedor |
| AWS | ECS Express Mode | Imagen en Amazon ECR |

> Los comandos están pensados para Bash (Codespaces, Cloud Shell de cada nube, Linux o macOS). Los valores en `MAYÚSCULAS` o entre `<>` son los que debes cambiar.

---

## 0. Preparación (una sola vez)

### 0.1 Subir los archivos nuevos al repositorio

```bash
git add Dockerfile .dockerignore DESPLIEGUE.md scripts/
git commit -m "Agrega archivos de despliegue"
git push
```

### 0.2 Generar una clave de API

Con el servidor expuesto a internet, activa siempre `API_KEY`. Genera una y guárdala:

```bash
export API_KEY=$(openssl rand -hex 16)
echo $API_KEY
```

### 0.3 Probar el contenedor localmente (opcional, recomendado)

Necesitas Docker. En Codespaces, agrega esta feature al `devcontainer.json` (al mismo nivel que `"image"`) y ejecuta **Rebuild Container**:

```json
"features": {
  "ghcr.io/devcontainers/features/docker-in-docker:2": {}
}
```

Después:

```bash
docker build -t file-server-rest .
docker run --rm -p 8080:8080 -e API_KEY=$API_KEY file-server-rest
# En otra terminal:
./scripts/smoke-test.sh http://localhost:8080 $API_KEY
```

### 0.4 Herramientas de línea de comandos

Puedes instalarlas o usar el **Cloud Shell** de cada consola web, que ya las trae:

| Nube | CLI | Inicio de sesión |
|---|---|---|
| Google Cloud | `gcloud` | `gcloud auth login` |
| Azure | `az` | `az login` (o `az login --use-device-code` en Codespaces) |
| AWS | `aws` (versión 2) | `aws configure` con las claves de un usuario IAM (no uses el usuario raíz) |

### 0.5 Control de costos (antes de crear nada)

- Crea una alerta de presupuesto en cada cuenta (Billing → Budgets).
- En AWS, activa MFA en el usuario raíz y no crees claves de acceso para él.
- Al terminar las capturas, ejecuta la sección **Limpieza**. Los créditos se gastan aunque nadie use el servicio.

---

## 1. Google Cloud: Cloud Run

Cloud Run construye la imagen por ti a partir del `Dockerfile` y la publica.

```bash
export PROJECT_ID=<id-de-tu-proyecto>
export REGION=us-central1

gcloud auth login
gcloud config set project $PROJECT_ID
```

El proyecto debe tener una cuenta de facturación vinculada (la del crédito gratuito). Si no la tiene, vincúlala en Billing → Account management.

Activa las APIs necesarias:

```bash
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com
```

Despliega desde la raíz del repositorio:

```bash
gcloud run deploy file-server-rest \
  --source . \
  --region $REGION \
  --allow-unauthenticated \
  --max-instances 1 \
  --set-env-vars API_KEY=$API_KEY
```

- La primera vez pregunta si crea un repositorio de Artifact Registry: responde `Y`.
- `--allow-unauthenticated` hace pública la URL. La protección real es la `API_KEY` de la aplicación.
- `--max-instances 1` evita que varias instancias tengan listas de archivos distintas.

Obtén la URL y prueba:

```bash
export URL_GCP=$(gcloud run services describe file-server-rest --region $REGION --format='value(status.url)')
echo $URL_GCP
./scripts/smoke-test.sh $URL_GCP $API_KEY
```

Registros: `gcloud run services logs read file-server-rest --region $REGION`

**Nota:** el disco de Cloud Run vive en memoria y se borra cuando la instancia se detiene o se reemplaza. Es normal que los archivos desaparezcan tras un tiempo sin uso.

---

## 2. Azure: App Service (Linux, plan gratuito F1)

Se despliega el código directamente. El plan F1 es de pruebas: núcleo compartido, 1 GB de RAM, sin SLA, y la aplicación puede tardar unos segundos en responder tras un periodo de inactividad.

```bash
export RG=rg-file-server
export LOCATION=eastus
export APP=file-server-rest-<tu-identificador>   # debe ser único en todo Azure

az login
az group create --name $RG --location $LOCATION
az appservice plan create --name plan-file-server --resource-group $RG --sku F1 --is-linux
```

Revisa el nombre exacto del runtime disponible y créalo:

```bash
az webapp list-runtimes --os linux | grep -i node
az webapp create --name $APP --resource-group $RG --plan plan-file-server --runtime "NODE:20-lts"
```

Configura las variables de entorno:

```bash
az webapp config appsettings set --name $APP --resource-group $RG --settings \
  API_KEY=$API_KEY \
  STORAGE_DIR=/home/storage \
  SCM_DO_BUILD_DURING_DEPLOYMENT=true
```

- `STORAGE_DIR=/home/storage` guarda los archivos en `/home`, que según la documentación de App Service es la parte persistente del sistema de archivos en Linux. Compruébalo: sube un archivo, reinicia la app (`az webapp restart --name $APP --resource-group $RG`) y verifica que sigue ahí. Es un buen dato para la comparación del reporte.
- `SCM_DO_BUILD_DURING_DEPLOYMENT=true` hace que Azure ejecute `npm install` al desplegar.

Empaqueta y despliega (solo el código necesario):

```bash
zip -r app.zip package.json package-lock.json src public
az webapp deploy --name $APP --resource-group $RG --src-path app.zip --type zip
```

Obtén la URL y prueba:

```bash
export URL_AZ=https://$(az webapp show --name $APP --resource-group $RG --query defaultHostName -o tsv)
echo $URL_AZ
./scripts/smoke-test.sh $URL_AZ $API_KEY
```

Registros en vivo: `az webapp log tail --name $APP --resource-group $RG`

**Alternativa desde el portal:** en el recurso App Service, **Deployment Center** → origen **GitHub** → selecciona tu repositorio y rama. Azure crea un flujo de GitHub Actions que despliega con cada `push`.

---

## 3. AWS: ECS Express Mode

App Runner ya no acepta clientes nuevos, por lo que se usa ECS Express Mode, que despliega una imagen de contenedor con balanceador de carga, escalado y registros ya configurados. Requiere subir primero la imagen a Amazon ECR.

> Express Mode crea un **Application Load Balancer**, que genera costo por hora mientras exista. Elimina el servicio al terminar.

### 3.1 Variables y repositorio de imágenes

```bash
export AWS_REGION=us-east-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export REPO=file-server-rest
export IMAGE=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$REPO:latest

aws ecr create-repository --repository-name $REPO --region $AWS_REGION
```

### 3.2 Construir y subir la imagen

```bash
aws ecr get-login-password --region $AWS_REGION | \
  docker login --username AWS --password-stdin $ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com

docker build --platform linux/amd64 -t $REPO .
docker tag $REPO:latest $IMAGE
docker push $IMAGE
```

`--platform linux/amd64` evita problemas si construyes desde un equipo con procesador ARM (por ejemplo, Mac con chip Apple).

### 3.3 Crear los dos roles de IAM (una sola vez)

```bash
aws iam create-role --role-name ecsTaskExecutionRole \
  --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Allow",
      "Principal": {"Service": "ecs-tasks.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }]
  }'

aws iam create-role --role-name ecsInfrastructureRoleForExpressServices \
  --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Sid": "AllowAccessInfrastructureForECSExpressServices",
      "Effect": "Allow",
      "Principal": {"Service": "ecs.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }]
  }'

aws iam attach-role-policy --role-name ecsTaskExecutionRole \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy

aws iam attach-role-policy --role-name ecsInfrastructureRoleForExpressServices \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSInfrastructureRoleforExpressGatewayServices
```

Si el siguiente comando falla con "Unable to assume the service linked role", espera aproximadamente un minuto y repítelo.

### 3.4 Crear el servicio

```bash
aws ecs create-express-gateway-service \
  --service-name file-server-rest \
  --execution-role-arn arn:aws:iam::$ACCOUNT_ID:role/ecsTaskExecutionRole \
  --infrastructure-role-arn arn:aws:iam::$ACCOUNT_ID:role/ecsInfrastructureRoleForExpressServices \
  --primary-container "{\"image\":\"$IMAGE\",\"containerPort\":8080,\"environment\":[{\"name\":\"API_KEY\",\"value\":\"$API_KEY\"}]}" \
  --health-check-path /api/health \
  --scaling-target '{"minTaskCount":1,"maxTaskCount":1}' \
  --monitor-resources
```

Con `--monitor-resources` el comando muestra el avance. Cuando el estado sea `ACTIVE`, la aplicación está lista. La URL tiene el formato `https://<nombre-del-servicio>.ecs.<región>.on.aws/` y también aparece en la salida o en:

```bash
aws ecs describe-express-gateway-service --service-arn <ARN-DEL-SERVICIO>
```

(El ARN se imprime al crear el servicio.)

```bash
export URL_AWS=https://<url-del-servicio>
./scripts/smoke-test.sh $URL_AWS $API_KEY
```

Si la prueba da 502 o 503 al principio, espera uno o dos minutos: el balanceador tarda en marcar el contenedor como saludable.

Para actualizar tras cambios en el código: vuelve a ejecutar el paso 3.2 y luego `aws ecs update-express-gateway-service --service-arn <ARN> --primary-container ...` (o crea una nueva revisión desde la consola de ECS).

---

## 4. Capturas sugeridas para el reporte

Para cada nube:

1. Consola web con el servicio creado y en estado activo.
2. Terminal con el comando de despliegue y su resultado.
3. Salida de `./scripts/smoke-test.sh` con las 13 pruebas correctas.
4. El cliente web abierto desde la URL pública de esa nube.
5. Panel de variables de entorno (oculta el valor de `API_KEY` en la captura).

---

## 5. Limpieza (al terminar las capturas)

**Google Cloud**

```bash
gcloud run services delete file-server-rest --region $REGION
gcloud artifacts repositories delete cloud-run-source-deploy --location $REGION
```

**Azure** (elimina todo el grupo de recursos)

```bash
az group delete --name $RG --yes
```

**AWS**

```bash
aws ecs delete-express-gateway-service --service-arn <ARN-DEL-SERVICIO>
aws ecr delete-repository --repository-name $REPO --region $AWS_REGION --force
```

Eliminar el servicio de Express Mode borra también el balanceador de carga, siempre que ningún otro servicio lo use. Verifica en EC2 → Load Balancers que no quede ninguno. Los roles de IAM no cuestan y puedes conservarlos.

---

## 6. Problemas frecuentes

| Síntoma | Causa probable | Qué hacer |
|---|---|---|
| Cloud Run: el despliegue falla pidiendo facturación | El proyecto no tiene cuenta de facturación | Vincúlala en Billing |
| Azure: `az webapp create` falla por cuota o el plan Linux aparece bloqueado | Algunas suscripciones de prueba restringen App Service Linux | Pide cuota de F1 en Quotas, prueba otra región o usa otro plan |
| Azure: error 503 o la app tarda mucho en abrir | Arranque en frío del plan F1 | Espera y reintenta; revisa `az webapp log tail` |
| Azure: `Cannot find module` | No se ejecutó `npm install` en el despliegue | Confirma `SCM_DO_BUILD_DURING_DEPLOYMENT=true` y redespliega |
| AWS: 502 o 503 tras crear el servicio | El balanceador aún no marca el contenedor como saludable | Espera unos minutos; confirma que `--health-check-path` sea `/api/health` y `containerPort` 8080 |
| AWS: `exec format error` en los registros | La imagen se construyó para ARM | Reconstruye con `--platform linux/amd64` |
| Todas: 401 en todas las rutas | Falta el header `x-api-key` | Envíalo o el campo de API key del cliente web |
| Todas: los archivos desaparecen | Disco efímero del servicio | Es esperado; ver la sección de almacenamiento del reporte |
| Todas: el cliente web falla con CORS | Se abrió desde otro origen | Ábrelo desde la propia URL del servicio, que lo sirve en `/` |
