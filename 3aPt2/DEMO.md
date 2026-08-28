# 3A Part 2 — Demo Walkthrough

What's new versus the first run:

| Capability | Part 1 | Part 2 |
| --- | --- | --- |
| SQL Managed Instance | Working | Working |
| PostgreSQL | Permanently failed | **Working** (extension pinned to 1.39.0) |
| Cluster authentication | Admin client certificate | **Microsoft Entra ID** |
| Cluster authorization | Kubernetes RBAC | **Azure RBAC** (guard webhook) |
| API server access | Local kubeconfig only | **Cluster connect** — CLI and portal |

Both databases now run on a single cluster, and access to that cluster is
governed by Azure role assignments rather than local Kubernetes objects.

---

## 1. Architecture

```mermaid
flowchart TB
    subgraph azure["Azure — resource group arc-rg"]
        ENTRA["Microsoft Entra ID<br/>users / groups"]
        RBAC["Azure RBAC<br/>role assignments"]
        CC["Connected Cluster<br/>arc-aad-cluster"]
        EXT["Extension<br/>arc-data-services 1.39.0"]
        CL["Custom Location<br/>arc-aad-custom-location"]
        DCARM["Data Controller<br/>arc-aad-dc"]
        MIARM["SQL MI — arc-aad-sqlmi"]
        PGARM["PostgreSQL — arc-aad-postgres"]
    end

    subgraph host["Windows host — Docker Desktop / WSL2"]
        subgraph kind["Kind: arc-aad-cluster-control-plane"]
            API["kube-apiserver<br/>authn + authz webhooks"]
            GUARD["guard<br/>(azure-arc namespace)"]
            AGENT["Arc agents"]
            subgraph ns["namespace: arc-data-services"]
                CTRL["control / controldb"]
                MI["arc-aad-sqlmi-0"]
                PG["arc-aad-postgres-0"]
            end
        end
    end

    USER(["kubectl / portal"]) -->|Entra ID token| PROXY["az connectedk8s proxy"]
    PROXY -->|outbound tunnel| CC
    CC --> AGENT --> API
    API -->|TokenReview / SubjectAccessReview| GUARD
    GUARD -->|CheckAccess| RBAC
    RBAC --- ENTRA
    CC --- EXT --- CL --- DCARM
    DCARM --- MIARM
    DCARM --- PGARM
    DCARM -.reconciles.-> CTRL
    MIARM -.reconciles.-> MI
    PGARM -.reconciles.-> PG
```

**The key flow.** `kubectl` sends an Entra ID token through the cluster connect
tunnel. The API server hands that token to `guard`, which calls Azure to
evaluate the caller's role assignments. Authorization is decided in Azure, not
by any local `ClusterRoleBinding`.

Note the tunnel direction: the Arc agent dials **out** to Azure. Nothing opens
an inbound port, which is why this works behind NAT and a firewall.

---

## 2. New thing #1 — PostgreSQL works, via version pinning

### The problem

Arc-enabled PostgreSQL retired **July 14, 2025**. On extension `1.46.0`, ARM
accepts the resource and reports `Succeeded`, but the in-cluster reconciler is
dead code:

```text
Normal   Creating            Preparing for PostgreSql arc-data-services/arc-postgres.
Warning  PreCreationFailed   Object reference not set to an instance of an object.
```

It retries forever on exponential backoff and never creates a pod, PVC, or
StatefulSet.

Schema, credentials, and infrastructure were all ruled out — SQL MI provisions
successfully over the identical ARM path. The variable was the controller
image.

### The fix

`v1.39.0_2025-05-13` is the last release before retirement. **Two** things must
be pinned, and pinning only one reintroduces the failure:

```bash
  --version 1.39.0 \
  --auto-upgrade false \
```

```yaml
  docker:
    imageTag: v1.39.0_2025-05-13
```

The extension gates which reconcilers exist; the `imageTag` controls what the
controller pods actually run.

### Show it

```bash
kubectl get postgresql -n arc-data-services
kubectl get sqlmi -n arc-data-services
```

```text
NAME           STATUS   READY-PODS   PRIMARY-ENDPOINT   RUNNING-VERSION      AGE
arc-aad-postgres   Ready    1/1      172.18.0.3:30194   v1.39.0_2025-05-13   119s
```

`RUNNING-VERSION` is the proof. Contrast with the 1.46.0 attempt, where this
table stayed blank indefinitely.

```bash
kubectl get pods,pvc -n arc-data-services | grep -iE 'postgres|sqlmi'
```

Bound PVCs and running pods are what "deployed" actually means — ARM reporting
`Succeeded` is not sufficient evidence, as the failed attempt demonstrated.

---

## 3. New thing #2 — Entra ID authentication

### What changed

Previously `kubectl` used the admin kubeconfig from `kind get kubeconfig`,
which authenticates with a **client certificate**. That identity is local to
the cluster, unauditable in Azure, and impossible to revoke centrally.

Now identity comes from Microsoft Entra ID.

### Show it

```bash
az connectedk8s proxy -n arc-aad-cluster -g arc-rg
```

In a second shell:

```bash
kubectl get nodes
```

```text
To sign in, use a web browser to open the page https://microsoft.com/devicelogin
and enter the code AAAAAAAAA to authenticate.
```

**That prompt is authentication.** The cluster no longer trusts a local
certificate; it trusts a token issued by Entra ID.

> **Demo trap:** the admin kubeconfig bypasses the webhook completely, so it
> shows no enforcement at all. Always demo through `az connectedk8s proxy`.

---

## 4. New thing #3 — Azure RBAC authorization

Authentication proves *who you are*. Authorization decides *what you may do*.
Azure RBAC moves that second decision out of the cluster and into Azure.

### Built-in roles

| Role | Grants |
| --- | --- |
| Azure Arc Kubernetes Viewer | Read-only, **excluding secrets** |
| Azure Arc Kubernetes Writer | Read/write, excluding roles and bindings |
| Azure Arc Kubernetes Admin | Admin within a namespace |
| Azure Arc Kubernetes Cluster Admin | Full control cluster-wide |

Viewer excludes secrets deliberately: reading a secret exposes ServiceAccount
credentials, which is a privilege-escalation path.

### Demo — deny, then allow

**Prerequisite: remove Cluster Admin first.** Its `dataActions` are
`Microsoft.Kubernetes/connectedClusters/*`, and role assignments are additive,
so every "denied" step below silently succeeds while it is present:

```bash
RA_ID=$(az rest --method get \
  --url "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01" \
  --query "value[?properties.principalId=='$AAD_OBJECT_ID' && contains(properties.roleDefinitionId,'8393591c')].id" -o tsv)

az role assignment delete --ids "$RA_ID"
```

`--ids` needs the full resource ID. Passing only the trailing GUID fails with
`MissingSubscription`, because that GUID is just the assignment's name within
its scope and is not routable on its own.

Restore it when the demo is over:

```bash
az role assignment create --role "Azure Arc Kubernetes Cluster Admin" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER"
```

Start as Viewer, scoped to a single namespace:

```bash
az role assignment create --role "Azure Arc Kubernetes Viewer" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER/namespaces/arc-data-services"
```

Through the proxy:

```bash
kubectl get pods -n arc-data-services       # allowed
kubectl get secrets -n arc-data-services    # denied
kubectl delete pod arc-aad-postgres-0 -n arc-data-services   # denied
kubectl exec -it arc-aad-postgres-0 -n arc-data-services -c postgres -- psql -U arcuser -d postgres   # denied
```

The `exec` denial is the clearest one to show live:

```text
error: unable to upgrade connection: pods "arc-aad-postgres-0" is forbidden:
User "kaimcfarlane@microsoft.com" cannot create resource "pods/exec" in API
group "" in the namespace "arc-data-services": User does not have access to
the resource in Azure. Update role assignment to allow access.
```

Viewer grants `pods/read` but nothing ending in `/action`, and `exec` needs
`Microsoft.Kubernetes/connectedClusters/pods/exec/action`.

The denial references the Azure role assignment rather than a Kubernetes
`ClusterRoleBinding` — that is the observable proof Azure RBAC is deciding.

Escalate and rerun the same command:

```bash
az role assignment create --role "Azure Arc Kubernetes Writer" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER/namespaces/arc-data-services"
```

```bash
kubectl delete pod arc-aad-postgres-0 -n arc-data-services   # now allowed
```

Deleting that pod doubles as a persistence demo — it returns with the data
intact, served from the bound PVC.

> Allow ~5 minutes between a role change and retesting. The webhook caches
> decisions for the configured `5m0s` TTL.

### Namespace scoping

Namespace-scoped assignments are **CLI-only** — the portal can only assign at
cluster scope:

```bash
az role assignment create --role "Azure Arc Kubernetes Viewer" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER/namespaces/arc-data-services"
```

---

## 5. What had to be added to make Azure RBAC work

Three things beyond the documented happy path, all specific to Kind.

### 5.1 Cluster identity needs CheckAccess permission

`guard` calls Azure to evaluate access, so the cluster's managed identity needs
its own role. Without this, every authorization check fails:

```bash
CLUSTER_MSI=$(az connectedk8s show -g arc-rg -n arc-aad-cluster --query identity.principalId -o tsv)

az role assignment create \
  --role "Connected Cluster Managed Identity CheckAccess Reader" \
  --assignee-object-id "$CLUSTER_MSI" \
  --assignee-principal-type ServicePrincipal \
  --scope "$ARM_ID_CLUSTER"
```

`--assignee-object-id` rather than `--assignee` because the latter resolves the
principal through Microsoft Graph, which this tenant's conditional access token
protection policy blocks (`AADSTS530084`). `--assignee-principal-type` is
mandatory with it, or the CLI falls back to Graph anyway.

### 5.2 The API server had to be patched by hand

Kind is a "generic cluster where no reconciler is running on the apiserver
specification." Managed offerings wire the webhook up automatically; Kind does
not.

There's an ordering constraint that makes this awkward: the
`azure-arc-guard-manifests` secret **does not exist** until after
`enable-features --features azure-rbac` runs. So it cannot be baked into
`kind-config.yaml` at cluster creation — if you try, the API server fails to
start because the webhook files are missing. It has to be a post-hoc patch.

```bash
./3aPt2/enable-azure-rbac-apiserver.sh
```

That extracts both webhook files into `/etc/guard` on the node and backs up the
manifest. Then the manual edit adds:

```yaml
    - --authentication-token-webhook-config-file=/etc/guard/guard-authn-webhook.yaml
    - --authentication-token-webhook-version=v1
    - --authorization-webhook-config-file=/etc/guard/guard-authz-webhook.yaml
    - --authorization-webhook-version=v1
    - --authorization-mode=Node,RBAC,Webhook
```

`--authorization-mode` keeps `Node,RBAC` and *appends* `Webhook`. Kubernetes
evaluates authorizers in order, so native RBAC still works and Azure RBAC layers
on top.

Because `kube-apiserver` is a static pod, saving the file restarts it:

```bash
kubectl get pods -n kube-system | grep apiserver
kubectl get pods -n azure-arc | grep guard
```

Rollback if it doesn't recover:

```bash
docker exec arc-aad-cluster-control-plane \
  cp /root/kube-apiserver.yaml.bak /etc/kubernetes/manifests/kube-apiserver.yaml
```

### 5.3 The Custom Locations OID is not the well-known application ID

`--custom-locations-oid` wants the **service principal object ID**, which is
tenant specific. Passing the documented application ID
`bc313c14-388c-4e7d-a58e-70017303ee3b` produces a misleading sequence:
`enable-features` reports success, then custom location creation fails:

```text
(UnauthorizedNamespaceError) "Microsoft.ExtendedLocation" resource provider does not
have the required permissions to create a namespace on the cluster.
```

Supplying the OID manually is also required when conditional access blocks the
Graph lookup:

```text
AADSTS530084: Access has been blocked by conditional access token protection policy
```

Because the CLI cannot validate a manually supplied OID, always verify after:

```bash
az customlocation show --resource-group arc-rg --name arc-aad-custom-location \
  --query provisioningState -o tsv
```

---

## 6. New thing #4 — Cluster connect

No inbound port, no public IP, no VPN. The Arc agent maintains an outbound
connection and the proxy rides it.

### CLI

```bash
az role assignment create --role "Azure Arc Enabled Kubernetes Cluster User Role" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER"

az connectedk8s proxy -n arc-aad-cluster -g arc-rg
```

Blocks the shell. From another shell:

```bash
kubectl get pods -n arc-data-services
```

### Portal

Open the connected cluster, then **Kubernetes resources** in the service menu.
Browse namespaces, workloads, and services.

<https://portal.azure.com/#view/Microsoft_Azure_HybridCompute/AzureArcCenterBlade/~/kubernetesCluster>

The portal uses cluster connect underneath and enforces the same Azure RBAC
roles. With only `Viewer`, secrets are hidden and write actions are greyed out
— a clean side-by-side against the CLI showing one policy governing both.

> **Screenshot:** the **Kubernetes resources** blade listing pods in
> `arc-data-services`, with the same identity used in the CLI demo.

---

## 7. Suggested demo order

1. **Resources in Azure** — `az resource list -g arc-rg -o table`, five resources
2. **Workloads running locally** — `kubectl get pods -n arc-data-services`, plus `docker ps` showing a single Kind container
3. **Both databases live** — `kubectl get sqlmi,postgresql -n arc-data-services`
4. **Query them** — `sqlcmd` and `psql` inside the pods
5. **Authentication** — `az connectedk8s proxy`, device login prompt
6. **Authorization denied** — Viewer blocked from secrets and deletes
7. **Authorization granted** — escalate to Writer, same command succeeds
8. **Portal parity** — Kubernetes resources blade under the same roles

Steps 5–7 are the core of the story: identity from Entra ID, policy from Azure,
enforcement inside the cluster.

---

## 8. Talking points

**Why Azure RBAC over Kubernetes RBAC.** Role assignments live in Azure, so
access is centrally auditable, revocable with the user's Entra ID account, and
usable with Conditional Access or PIM for just-in-time elevation. Kubernetes
`ClusterRoleBinding` objects are local to each cluster and invisible to Azure.

**Where the enforcement happens.** In-cluster, by the `guard` webhook. Azure
holds the *policy*; the cluster still makes the *decision*, so it keeps
functioning during transient connectivity loss thanks to the cache TTL.

**What Azure can and cannot see.** Azure sees resources, roles, and
telemetry — never database contents. `dbo.Widgets` and the PostgreSQL tables
never leave the cluster. There is no query editor for Arc SQL MI.

**Cost.** Connected cluster, extension, custom location, and data controller
are free. SQL MI is billable per vCore-hour, but `dev: true` marks these
instances development-only.
