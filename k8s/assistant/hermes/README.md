# Hermes en Kubernetes — revisión previa al despliegue

Esta carpeta despliega el agente Hermes, con un manifiesto por tipo de recurso y sin
definiciones duplicadas. Aun así, **aplica en el orden de la sección 3**: con
`kubectl apply -f <carpeta>` los archivos se procesan alfabéticamente y
`deployment.yaml` iría antes que `serviceaccount.yaml`.

Estado verificado el **01-dic-2026** contra el clúster: este repo y lo desplegado
coinciden (`kubectl version` dentro del pod → cliente v1.36.2 / servidor v1.36.2+k3s1,
y `kubectl auth can-i --list` sin ningún verbo de escritura).

---

## 0. Cómo está organizada la carpeta

| Archivo | Contenido |
|---|---|
| `deployment.yaml` | Deployment `hermes` (ns `assistant`), con el initContainer que instala `kubectl` |
| `persistent-volume.yaml` | PersistentVolume `hermes-pv` (cluster-scoped, sin `namespace`) |
| `persistent-volume-claim.yaml` | PersistentVolumeClaim `hermes-pvc` (ns `assistant`) |
| `nodeport.yaml` | Service NodePort `hermes-dashboard` |
| `serviceaccount.yaml` | ServiceAccount `hermes` (ns `assistant`) |
| `clusterrolebinding.yaml` | ClusterRoleBinding `hermes-cluster-readonly` → ClusterRole `cluster-readonly` |
| `README.md` | Este archivo |

El ClusterRole vive fuera de esta carpeta, en **`k8s/rbac/cluster-readonly.yaml`**,
porque no es específico de Hermes: es el rol de solo lectura que puede reutilizar
cualquier agente del clúster.

---

## 1. Lo que tienes que crear (no existe todavía en el clúster)

| Archivo | Recurso | Notas |
|---|---|---|
| `k8s/assistant/hermes/serviceaccount.yaml` | ServiceAccount `hermes` (ns `assistant`) | El Deployment corre con esta SA en vez de `default` |
| `k8s/rbac/cluster-readonly.yaml` | ClusterRole `cluster-readonly` | Lectura cluster-wide. **No incluye `secrets`** a propósito |
| `k8s/assistant/hermes/clusterrolebinding.yaml` | ClusterRoleBinding `hermes-cluster-readonly` | Une el ClusterRole con la SA `hermes` |

Crea la SA y los RBAC **antes** del Deployment: si el pod arranca con una SA que
no existe, el ReplicaSet se queda reintentando.

> **Decisión (01-dic-2026): solo lectura por ahora.** El agente únicamente lee el
> clúster: no hay Role ni RoleBinding de escritura en la carpeta. Si algún día lo
> quieres, agrega un `Role` + `RoleBinding` en el namespace `assistant` — y ten claro
> que a partir de ahí el agente podrá crear y borrar workloads ahí dentro.

---

## 2. Lo que tienes que revisar antes de aplicar

1. **Versión de kubectl vs. el clúster.** El initContainer fija `VERSION="v1.36.2"` y
   la descarga de `dl.k8s.io`. Debe estar dentro de ±1 minor de la versión del
   servidor (`kubectl version`). Si actualizas el clúster, sube también la variable
   `VERSION` del script.
2. **Salida a internet del nodo.** El initContainer hace `wget` a `dl.k8s.io`; la
   descarga se verifica contra el `kubectl.sha256` publicado. Si el nodo no tiene
   egreso, cambia el script por un `cp` desde una imagen que traiga el binario
   (`registry.k8s.io/kubectl:<tag>`, `bitnami/kubectl`) o desde tu registry espejo.
3. **Credenciales que NO le estás dando al pod.** Sin `secrets` en el ClusterRole:
   - `kubectl get secret -A` → 403 (a propósito).
   - `kubectl apply` de cualquier manifiesto que contenga un `Secret` (p. ej.
     `k8s/budget/sure/secrets.yaml`, `k8s/sms-receiver/.../secrets.yaml`) → 403.
     Si lo necesitas, agrega `secrets` a la lista de resources del ClusterRole;
     piénsalo dos veces antes de hacerlo.
4. **El PV es cluster-scoped.** `persistent-volume.yaml` define `hermes-pv` y
   `persistent-volume-claim.yaml` define `hermes-pvc`. El pod no puede aplicar el PV
   (no tiene permisos de escritura en ningún namespace): hazlo tú con tus
   credenciales de admin. Probablemente ya existe, y como el reclaim policy es
   `Retain`, aplicarlo sin cambios es un no-op.
5. **hostPaths del nodo.** El Deployment monta `/home/luiggi/Workspace` (`hostPath`)
   y el PV apunta a `/var/lib/hermes-data`. Ambos deben existir en el nodo que
   reciba el pod, y `storageClassName: manual-ssd` debe estar definido.
6. **Qué hace el initContainer.** Descarga `kubectl` a un `emptyDir` compartido
   (`/opt/kubectl/bin/kubectl`) y escribe un kubeconfig in-cluster en
   `/opt/kubectl/kubeconfig` usando `tokenFile`, para que sobreviva a la rotación
   del token de la SA. El contenedor main recibe `KUBECONFIG` y monta el binario
   suelto en `/usr/local/bin/kubectl` vía `subPath`, así que queda en el `PATH` sin
   necesidad de symlink ni hooks.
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
kubectl apply -f k8s/rbac/cluster-readonly.yaml
kubectl apply -f k8s/assistant/hermes/serviceaccount.yaml
kubectl apply -f k8s/assistant/hermes/clusterrolebinding.yaml

# 2) Almacenamiento (cluster-scoped: con TUS credenciales de admin, no con las del
#    pod; si el PV/PVC ya existen sin cambios, es un no-op)
kubectl apply -f k8s/assistant/hermes/persistent-volume.yaml
kubectl apply -f k8s/assistant/hermes/persistent-volume-claim.yaml

# 3) Workload
kubectl apply -f k8s/assistant/hermes/deployment.yaml
kubectl -n assistant rollout status deploy/hermes

# 4) Verificación dentro del pod
kubectl -n assistant exec deploy/hermes -- kubectl version
kubectl -n assistant exec deploy/hermes -- kubectl get nodes
kubectl -n assistant exec deploy/hermes -- kubectl auth can-i --list
kubectl -n assistant exec deploy/hermes -- kubectl auth can-i delete pods -n assistant
```

Resultados esperados: `version` muestra cliente **v1.36.2** y servidor **v1.36.2+k3s1**;
`get nodes`, `get pods -A` y `top nodes` funcionan (ClusterRole de lectura);
`auth can-i --list` **solo lista lecturas, sin verbos de escritura**; y
`can-i delete pods -n assistant` responde **no** (a propósito, ver sección 1);
`kubectl get secret -A` responde **no**.

---

## 4. Lo que NO hace falta crear

- **Service ClusterIP `hermes-dashboard`**: no se usa. El acceso se hace con
  `kubectl port-forward`. Solo existe el Service NodePort en `nodeport.yaml`.
- **Imagen propia de Hermes con kubectl dentro**: por eso se usa el initContainer.

---

## 5. Historial de cambios

- **01-dic-2026 — `service.yaml.bak` eliminado.** Era una copia vieja de los mismos
  `hermes-pv`, `hermes-pvc` y `Deployment hermes`, sin el initContainer de kubectl
  (versión previa al 30-nov-2026). Se mantuvo como respaldo, luego quedó versionada
  en el commit inicial y finalmente se borró: el manifiesto dividido por recurso ya
  es la fuente de verdad. Si necesitas esa versión vieja, está en el historial de
  Git (`git show f2060c3:k8s/assistant/hermes/service.yaml.bak`).

---

## 6. Pendiente / ideas para después

- Si quieres que el agente **escriba** en el clúster, agrega un `Role` +
  `RoleBinding` en el namespace `assistant` (hoy es read-only a propósito).
- Si quieres que pueda aplicar `Secrets`, agrega `secrets` al ClusterRole y acepta
  que el agente podrá leer credenciales.
- Faltan en el ClusterRole `configmaps`, `serviceaccounts` y el API group
  `rbac.authorization.k8s.io`: sin ellos el agente no puede leer ConfigMaps ni
  inspeccionar sus propios permisos (le responde `Forbidden`).
- El patrón del initContainer sirve para cualquier binario extra: descargarlo
  verificado por checksum a un `emptyDir` compartido, sin reconstruir la imagen de
  la app.
