# MCP Metropolitano — despliegue

Manifiestos separados por tipo de recurso. No aplicar la carpeta completa: `deployment.yaml` se ordena antes que el PVC y el Pod puede arrancar inicialmente sin el volumen.

## Antes de aplicar

- Debe existir el namespace `assistant`.
- El PVC `mcp-metrolima-data` no fija `storageClassName`; confirma que el clúster tenga una StorageClass por defecto y que el PVC pueda quedar `Bound`.
- Confirma que los nodos puedan descargar `docker.io/luiggip/metrolima-mcp:main-0.1.5` y que la arquitectura del nodo coincida (`linux/amd64`).
- No se define ni aplica ningún Secret o RBAC en esta carpeta. El Deployment no fija un `serviceAccountName`, así que usa la ServiceAccount `default` del namespace; revisa sus permisos efectivos antes de desplegar.

## Aplicación ordenada

```bash
kubectl apply -f k8s/assistant/mcp-metropolitano/persistent-volume-claim.yaml
kubectl -n assistant get pvc mcp-metrolima-data

kubectl apply -f k8s/assistant/mcp-metropolitano/deployment.yaml
kubectl -n assistant rollout status deployment/mcp-metrolima

kubectl apply -f k8s/assistant/mcp-metropolitano/service.yaml
kubectl -n assistant get service mcp-metrolima
kubectl -n assistant get endpointslice -l kubernetes.io/service-name=mcp-metrolima
```

## Resultado esperado

- PVC `mcp-metrolima-data`: `Bound`.
- Deployment `mcp-metrolima`: rollout completado y Pod disponible.
- Service `mcp-metrolima`: `ClusterIP`, puerto 8080, con EndpointSlice asociado al Pod listo.

La validación de manifiestos no demuestra que la imagen exista, que el almacenamiento esté aprovisionado ni que el proceso MCP arranque correctamente; comprueba esos resultados en el clúster después de aplicar.
