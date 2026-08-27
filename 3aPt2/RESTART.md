# Restart guide — 3aPt2

What to do after a reboot, a Docker Desktop restart, or a fresh terminal.
Nothing here recreates the cluster. It only brings back what is not persistent.

## What survives a restart, and what does not

| Thing | Survives? | Why |
| --- | --- | --- |
| Kind cluster + all pods | Yes | Docker container, restarts with Docker |
| Azure resources (Arc cluster, DC, SQL MI, PostgreSQL) | Yes | Live in ARM |
| Role assignments, apiserver webhook patch | Yes | On the node / in Azure |
| `source env.sh` variables | **No** | Per shell |
| `kubectl` context selection | **No** | Reset when a proxy exits |
| `az connectedk8s proxy` | **No** | Foreground process, must be rerun |
| `kubectl port-forward` | **No** | Foreground process, must be rerun |

`source 3aPt2/env.sh` only sets variables. It does not start Docker, the
cluster, or the proxy.

---

## Terminal 1 — cluster

### 1. Start Docker Desktop first

The Kind control plane is a Docker container. If Docker is down, the API server
is unreachable and every `kubectl` call fails with:

```text
couldn't get current server API group list: client rate limiter Wait returned an error: context deadline exceeded
```

From PowerShell on Windows:

```powershell
Start-Process "$env:LOCALAPPDATA\Programs\DockerDesktop\Docker Desktop.exe"
```

Wait until the engine answers:

```powershell
docker version --format '{{.Server.Version}}'
wsl --list --verbose    # docker-desktop must be Running
```

> Launch `Docker Desktop.exe` from the install root. The `Docker desktop.exe`
> under `resources\` is the URL handler and exits with `no argument received`.

### 2. Load variables and select the context

```bash
cd ~/go/src/goarc.io/ArcSqlProject
source 3aPt2/env.sh

kubectl config use-context kind-arc-aad-cluster
kubectl config current-context
```

### 3. Verify the cluster is back

```bash
kubectl get --raw=/readyz; echo
kubectl get pods -A
```

`ok` plus a pod list means the cluster is healthy. Arc Data pods take a few
minutes to settle and may show restarts — that is normal after a cold start.

```bash
kubectl get pods -n $namespace
kubectl get pods -n azure-arc
```

---

## Terminal 2 — cluster connect proxy

The proxy is **not** running after a restart. `ss` shows nothing:

```bash
ss -ltnp | grep -i arcproxy || echo "no proxy running"
```

Start it in its own terminal. It blocks, so leave it open:

```bash
source 3aPt2/env.sh
az login                      # only if the token expired
az connectedk8s proxy -n $clusterName -g $resourceGroup
```

This rewrites `~/.kube/config`, adds an `arc-aad-cluster` context, and makes it
current. It points at `https://127.0.0.1:<random-port>/proxies/...`.

Service account token instead of Entra ID login:

```bash
TOKEN=$(kubectl --context kind-arc-aad-cluster create token demo-user -n default --duration=1h)
az connectedk8s proxy -n $clusterName -g $resourceGroup --token "$TOKEN"
```

---

## Terminal 3 — kubectl through the proxy

```bash
source 3aPt2/env.sh
kubectl config use-context arc-aad-cluster
kubectl get pods -n $namespace
```

Use this terminal for the Azure RBAC demo. The `kind-arc-aad-cluster` context
uses a client certificate and bypasses the guard webhook entirely, so it shows
no enforcement.

### When you are done with the proxy

Press `Ctrl+C` in terminal 2, then go back to direct access:

```bash
kubectl config use-context kind-arc-aad-cluster
```

The `arc-aad-cluster` context is left behind pointing at a dead port. Any
`kubectl` call against it hangs until it times out. That is the usual cause of
"my cluster is broken" after closing the proxy.

---

## Optional — database access

Port-forwards are also foreground processes and need restarting:

```bash
kubectl port-forward -n $namespace svc/arc-aad-sqlmi-external-svc 1433:1433 --address 0.0.0.0
```

Or skip networking and use the client inside the pod:

```bash
kubectl exec -it arc-aad-sqlmi-0 -n $namespace -c arc-sqlmi -- \
  /opt/mssql-tools18/bin/sqlcmd -S localhost -U arcuser -C

kubectl exec -it arc-aad-postgres-0 -n $namespace -c postgres -- \
  psql -U arcuser -d postgres
```

---

## Troubleshooting

**`context deadline exceeded` on every command**

Check what the current context points at:

```bash
kubectl config current-context
kubectl config view --minify --output 'jsonpath={.clusters[0].cluster.server}'; echo
```

A `/proxies/` URL means you are on a dead proxy context — switch back to
`kind-arc-aad-cluster`. A `127.0.0.1:<port>` URL that refuses connections means
Docker or the Kind container is down.

**`connection refused` on the direct context**

```powershell
docker ps -a --filter name=arc-aad-cluster-control-plane
docker start arc-aad-cluster-control-plane
```

**`kind get clusters` says "No kind clusters found"**

Docker is not reachable from WSL. Start Docker Desktop and confirm WSL
integration for the Ubuntu distro is enabled. The cluster is not gone.

**`wsl` not recognized in PowerShell**

Call it by full path:

```powershell
& "$env:WINDIR\System32\wsl.exe" -d Ubuntu -- kubectl get pods -A
```

**guard in `CrashLoopBackOff`**

```bash
kubectl logs -n azure-arc -l app=guard --all-containers --tail=100
kubectl describe pod -n azure-arc -l app=guard
```

Expected briefly during startup. If it persists, the apiserver webhook config
in Step 10.3 of `README.md` is the place to look.

---

## Quick reference

```bash
# every new terminal
cd ~/go/src/goarc.io/ArcSqlProject && source 3aPt2/env.sh

# direct access
kubectl config use-context kind-arc-aad-cluster

# proxy access (needs the proxy running in another terminal)
kubectl config use-context arc-aad-cluster
```
