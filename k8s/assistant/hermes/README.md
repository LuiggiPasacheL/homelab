# Hermes en Kubernetes — revisión previa al despliegue

Esta carpeta despliega el agente Hermes, con un manifiesto por tipo de recurso y sin
definiciones duplicadas. Aun así, **aplica en el orden de la sección 3**: con
`kubectl apply -f <carpeta>` los archivos se procesan alfabéticamente y
`deployment.yaml` iría antes que `serviceaccount.yaml`.

---

## 0. Cómo está organizada la carpeta

| Archivo | Contenido |
|---|---|
| `deployment.yaml` | Deployment `hermes` (ns `assistant`), con el initContainer que instala `kubectl` |
| `persistent-volume.yaml` | PersistentVolume `hermes-pv` (cluster-scoped, sin `namespace`) |
| `persistent-volume-claim.yaml` | PersistentVolumeClaim `hermes-pvc` (ns `assistant`) |
| `nodeport.yaml` | Service NodePort `hermes-dashboard` |
| `serviceaccount.yaml` | ServiceAccount `hermes` (ns `assistant`) |
| `clusterrole.yaml` / `clusterrolebinding.yaml` | Lectura cluster-wide para la SA `hermes` |
| `role.yaml` / `rolebinding.yaml` | Escritura limitada al namespace `assistant` |
| `service.yaml.bak` | Respaldo de la copia vieja, ya fuera del camino — ver sección 5 |

---

## 1. Lo que tienes que crear (no existe todavía en el clúster)

| Archivo | Recurso | Notas |
|---|---|---|
| `serviceaccount.yaml` | ServiceAccount `hermes` (ns `assistant`) | El Deployment ahora corre con esta SA en vez de `default` |
| `clusterrole.yaml` | ClusterRole `hermes-cluster-readonly` | Lectura cluster-wide. **No incluye `secrets`** a propósito |
| `clusterrolebinding.yaml` | ClusterRoleBinding `hermes-cluster-readonly` | Une el ClusterRole con la SA `hermes` |
| `role.yaml` | Role `hermes-assistant-writer` (ns `assistant`) | Escritura limitada al namespace `assistant`. **No incluye `secrets`** |
| `rolebinding.yaml` | RoleBinding `hermes-assistant-writer` | Une el Role con la SA `hermes` |

Crea la SA y los RBAC **antes** del Deployment: si el pod arranca con una SA que
no existe, el ReplicaSet se queda reintentando.

> **Decisión (01-dic-2026): solo lectura por ahora.** `role.yaml` y `rolebinding.yaml`
> **no están aplicados** a propósito — el agente únicamente lee el clúster. Siguen en la
> carpeta como opción futura: si aplicas la carpeta completa
> (`kubectl apply -f k8s/assistant/hermes/`) le estarás dando **escritura** en el
> namespace `assistant`, así que aplícalos solo si realmente lo quieres.
>
> **Ojo con el drift:** lo desplegado usa un initContainer `alpine:3.22` que descarga
> kubectl **v1.36.2** (la versión exacta del clúster, con verificación sha256), mientras
> que `deployment.yaml` en este repo todavía declara `registry.k8s.io/kubectl:v1.32.0`.
> Reaplicar el archivo tal cual **revertiría** la versión que está funcionando.

---

## 2. Lo que tienes que revisar antes de aplicar

1. **Versión de kubectl vs. el clúster.** `deployment.yaml` usa
   `registry.k8s.io/kubectl:v1.32.0`. Debe estar dentro de ±1 minor de la versión
   del servidor (`kubectl version`). Si no, cambia el tag en
   `initContainers[install-kubectl].image`.
2. **Acceso al registry.** El initContainer necesita pull de `registry.k8s.io`.
   Si el nodo no lo alcanza, cambia la imagen por una copia local (`bitnami/kubectl`
   o una imagen espejo en tu registry) y ajusta el tag.
3. **Credenciales que NO le estás dando al pod.** Sin `secrets` en el Role/ClusterRole:
   - `kubectl get secret` → 403 (a propósito).
   - `kubectl apply` de cualquier manifiesto que contenga un `Secret` (p. ej.
     `k8s/budget/sure/secrets.yaml`, `k8s/sms-receiver/.../secrets.yaml`) → 403.
     Si lo necesitas, agrega `secrets` a la lista de resources en `role.yaml`;
     piénsalo dos veces antes de hacerlo en `clusterrole.yaml`.
4. **El PV es cluster-scoped.** `persistent-volume.yaml` define `hermes-pv` y
   `persistent-volume-claim.yaml` define `hermes-pvc`. El pod solo tiene escritura en
   el namespace `assistant`, así que **no puede aplicar el PV**: hazlo tú con tus
   credenciales (probablemente ya existe, el reclaim policy es `Retain`, así que
   aplicarlo sin cambios es un no-op).
5. **hostPaths del nodo.** El Deployment monta `/home/luiggi/Workspace` (`hostPath`)
   y el PV apunta a `/var/lib/hermes-data`. Ambos deben existir en el nodo que
   reciba el pod, y `storageClassName: manual-ssd` debe estar definido.
6. **Qué hace el initContainer.** Copia el binario `kubectl` de la imagen oficial a
   un `emptyDir` compartido (`/opt/kubectl/bin/kubectl`) y escribe un kubeconfig
   in-cluster en `/opt/kubectl/kubeconfig` usando `tokenFile`, para que sobreviva a
   la rotación del token de la SA. El contenedor main recibe
   `KUBECONFIG=/opt/kubectl/kubeconfig` y un `postStart` crea el symlink
   `/usr/local/bin/kubectl` (protegido con `|| true`, no puede tumbar el contenedor).
7. **Usuario del contenedor.** El kubeconfig y el binario quedan legibles por todos
   (`0644` / `0755`), pero si el proceso corre con un UID que no puede leer
   `/var/run/secrets/kubernetes.io/serviceaccount/token`, kubectl fallará con
   permiso denegado. Verifícalo después del rollout (sección 3).
8. **`serviceAccountName` nuevo.** El Deployment antes usaba la SA `default`. Si algo
   del pod dependía de permisos de `default`, se pierde. La SA `default` casi no tiene
   permisos, así que en la práctica solo suma.

---

## 3. Orden de aplicación

```bash
# 1) Identidad y permisos
kubectl apply -f k8s/assistant/hermes/serviceaccount.yaml
kubectl apply -f k8s/assistant/hermes/clusterrole.yaml
kubectl apply -f k8s/assistant/hermes/clusterrolebinding.yaml
kubectl apply -f k8s/assistant/hermes/role.yaml
kubectl apply -f k8s/assistant/hermes/rolebinding.yaml

# 2) Almacenamiento (cluster-scoped: con TUS credenciales de admin, no con las del
#    pod; si el PV/PVC ya existen sin cambios, es un no-op)
kubectl apply -f k8s/assistant/hermes/persistent-volume.yaml
kubectl apply -f k8s/assistant/hermes/persistent-volume-claim.yaml

# 3) Workload
kubectl apply -f k8s/assistant/hermes/deployment.yaml
kubectl -n assistant rollout status deploy/hermes

# 4) Verificación dentro del pod
kubectl -n assistant exec deploy/hermes -- kubectl version --client
kubectl -n assistant exec deploy/hermes -- kubectl get nodes
kubectl -n assistant exec deploy/hermes -- kubectl auth can-i list pods -A
kubectl -n assistant exec deploy/hermes -- kubectl auth can-i delete pods -n assistant
```

Resultados esperados: `version --client` muestra el binario instalado; `get nodes`
y `can-i list pods -A` funcionan (ClusterRole de lectura); `can-i delete pods -n assistant`
responde **yes** (Role de escritura); `kubectl get secret -A` responde **no**.

---

## 4. Lo que NO hace falta crear

- **Service ClusterIP `hermes-dashboard`**: no se usa. El acceso se hace con
  `kubectl port-forward`. Solo existe el Service NodePort en `nodeport.yaml`.
- **Imagen propia de Hermes con kubectl dentro**: por eso se usa el initContainer.

---

## 5. Copia vieja, respaldada y fuera del camino

`service.yaml` **no** era un Service: contenía una copia vieja de los mismos
`hermes-pv`, `hermes-pvc` y `Deployment hermes` **sin** el initContainer de kubectl
(versión previa al 30-nov-2026, antes de dividir el manifiesto).

Se renombró a **`service.yaml.bak`**: kubectl solo lee `.json`, `.yaml` y `.yml`, así que
`kubectl apply -f k8s/assistant/hermes/` **ya ignora ese archivo** y no hay
definiciones duplicadas en la carpeta (verificado).

- Si algún día lo necesitas: `mv service.yaml.bak service.yaml` (y ojo, vuelve a pisar
  el Deployment si aplicas la carpeta completa).
- Si estás seguro de que no lo quieres: bórralo sin más.

---

## 6. Pendiente / ideas para después

- Si en algún momento quieres que el agente cree Deployments en otros namespaces,
  hay que ampliar `role.yaml` (hoy la escritura está solo en `assistant`).
- Si quieres que pueda aplicar Secrets, agrega `secrets` a `role.yaml` y acepta que
  el agente podrá leer credenciales de ese namespace.
- El patrón del initContainer sirve para cualquier binario extra: copiar de una imagen
  oficial a un `emptyDir` compartido, sin reconstruir la imagen de la app.
