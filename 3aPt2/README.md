# 3A Part 2 — Arc Data Services + Microsoft Entra ID auth on Kind

Rerun of the Phase 5 "3A" walkthrough with three changes:

1. **Extension and Data Controller pinned to 1.39.0**, so PostgreSQL *and*
   SQL MI both deploy. On 1.46.0 PostgreSQL fails permanently.
2. **Microsoft Entra ID (AAD) authentication + Azure RBAC authorization** on
   the connected cluster.
3. **Cluster connect proxy** demonstrated from both CLI and portal.

Every step below assumes:

```bash
source 3aPt2/env.sh
```

---

## Version pinning — why 1.39.0

Azure Arc-enabled PostgreSQL retired **July 14, 2025**. Later extension builds
still advertise the API and validate the CRD, but the reconciler is dead code
and fails with `PreCreationFailed: Object reference not set to an instance of
an object`. `v1.39.0_2025-05-13` is the last release before retirement and
serves both PostgreSQL and SQL MI.

| Component | Pinned value | Why |
| --- | --- | --- |
| Extension | `--version 1.39.0 --auto-upgrade false` | Gates which reconcilers exist |
| Data Controller | `imageTag: v1.39.0_2025-05-13` | What the controller pods actually run |

Both are required. Pinning one and not the other reintroduces the failure.

---

## Step 1 — Create the Kind cluster

Arc cluster extensions require `linux/amd64`. ARM64 is not supported, and
Azure RBAC additionally does not support Arm64.

```bash
sudo kind create cluster --name arc-aad-cluster --image kindest/node:v1.31.0

sudo kind get kubeconfig --name arc-aad-cluster > ~/.kube/config
chmod 600 ~/.kube/config

kubectl get nodes
kubectl config current-context
```

Context must be `kind-arc-aad-cluster` before continuing. Running later steps
against an older cluster will damage it.

## Step 2 — Connect to Azure Arc

```bash
az login
az group create --name $resourceGroup --location $location

az connectedk8s connect --name $clusterName --resource-group $resourceGroup --location $location
az connectedk8s show --name $clusterName --resource-group $resourceGroup --query provisioningState -o tsv
```

## Step 3 — Install the Arc Data Services extension, pinned

```bash
az k8s-extension create \
  --name $extensionName \
  --extension-type microsoft.arcdataservices \
  --cluster-type connectedClusters \
  --cluster-name $clusterName \
  --resource-group $resourceGroup \
  --auto-upgrade false \
  --scope cluster \
  --release-namespace $namespace \
  --version $extensionVersion \
  --config Microsoft.CustomLocation.ServiceAccount=sa-bootstrapper
```

```bash
kubectl wait pod --for=condition=Ready -l app.kubernetes.io/name=bootstrapper -n $namespace --timeout=300s

az k8s-extension show --name $extensionName --cluster-name $clusterName \
  --resource-group $resourceGroup --cluster-type connectedClusters \
  --query "{version:version, autoUpgrade:autoUpgradeMinorVersion, state:provisioningState}"
```

Confirm `version` is `1.39.0` and `autoUpgrade` is `false` before continuing.

## Step 4 — Custom location

```bash
CLUSTER_ID=$(az connectedk8s show --name $clusterName --resource-group $resourceGroup --query id -o tsv)
EXTENSION_ID=$(az k8s-extension show --name $extensionName --cluster-type connectedClusters \
  --cluster-name $clusterName --resource-group $resourceGroup --query id -o tsv)

echo "$CLUSTER_ID"
echo "$EXTENSION_ID"
```

Both must be non-empty.

```bash
az connectedk8s enable-features \
  --name $clusterName \
  --resource-group $resourceGroup \
  --features cluster-connect custom-locations \
  --custom-locations-oid "$CL_OID"
```

`--custom-locations-oid` takes the **service principal object ID**, which is
tenant specific. Passing the well-known *application* ID
`bc313c14-388c-4e7d-a58e-70017303ee3b` makes `enable-features` report success
while `az customlocation create` then fails with `UnauthorizedNamespaceError`.
Supplying the OID manually is also necessary when conditional access blocks the
Graph lookup (`AADSTS530084`).

```bash
az customlocation create \
  --name $customLocationName \
  --resource-group $resourceGroup \
  --namespace $namespace \
  --host-resource-id $CLUSTER_ID \
  --cluster-extension-ids $EXTENSION_ID

az customlocation show --resource-group $resourceGroup --name $customLocationName \
  --query provisioningState -o tsv
```

The CLI cannot validate a manually supplied OID, so this `Succeeded` check is
the real verification.

## Step 5 — Deploy the Data Controller

```bash
kubectl create secret generic controller-login-secret \
  --namespace $namespace \
  --from-literal=username=arcuser \
  --from-literal=password='ArcDemo!Pass123'

kubectl apply -f 3aPt2/dc-k8s.yaml
kubectl get datacontroller $dcName -n $namespace -w
```

Wait for `Ready`, then confirm the pinned image is what actually runs:

```bash
kubectl get pod -n $namespace -l app=controller \
  -o jsonpath='{.items[0].spec.containers[0].image}'; echo
```

Register the Data Controller in Azure. `kubectl apply` alone creates only the
Kubernetes resource — ARM needs the registration before it will accept SQL MI
or PostgreSQL requests:

```bash
az rest --method PUT \
  --url "https://management.azure.com$dcId?api-version=2023-01-15-preview" \
  --headers "Content-Type=application/json" \
  --body @3aPt2/dc-body.json
```

> `dc-body.json` is not included here. Generate it by wrapping the `spec` from
> `dc-k8s.yaml` inside `properties.k8sRaw`, adding `location`,
> `extendedLocation` (the custom location ID), and
> `properties.infrastructure: other`. See `custom/dc-body.json` for the shape.

## Step 6 — Deploy SQL Managed Instance

Check which CRD version 1.39.0 serves before the PUT — `sqlmi-body.json`
hardcodes `sql.arcdata.microsoft.com/v6`:

```bash
kubectl get crd sqlmanagedinstances.sql.arcdata.microsoft.com -o jsonpath='{.spec.versions[*].name}'; echo
```

Set a real password in `3aPt2/sqlmi-body.json` first. The value is read **only
at creation** and seeds the cluster secret, so a placeholder left in place
becomes the permanent credential.

```bash
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.AzureArcData/sqlManagedInstances/$sqlmiName?api-version=2023-01-15-preview" \
  --headers "Content-Type=application/json" \
  --body @3aPt2/sqlmi-body.json

kubectl get sqlmi -n $namespace -w
```

## Step 7 — Deploy PostgreSQL

```bash
kubectl get crd postgresqls.arcdata.microsoft.com -o jsonpath='{.spec.versions[*].name}'; echo
```

If `v1beta6` is not listed, update `k8sRaw.apiVersion` in
`3aPt2/postgres-body.json`. A mismatch causes Kubernetes to silently prune the
spec, producing an empty `storage: {}` and a confusing failure.

```bash
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.AzureArcData/postgresInstances/$pgName?api-version=2023-01-15-preview" \
  --headers "Content-Type=application/json" \
  --body @3aPt2/postgres-body.json

kubectl get postgresql -n $namespace -w
```

`--headers "Content-Type=application/json"` is required on both PUTs;
without it ARM returns `UnsupportedMediaType` with a null content type.

The PUT returns `provisioningState: Accepted` immediately and
`kubectl get postgresql` shows nothing for a short window. Neither means
success. Proof is a bound PVC and a running pod:

```bash
kubectl get pods,pvc,statefulset -n $namespace | grep -iE 'postgres|sqlmi'
```

## Step 8 — Verify all resources

```bash
az resource list --resource-group $resourceGroup \
  --query "[].{Name:name, Type:type, State:provisioningState}" -o table
kubectl get pods -n $namespace
```

Expect **five** ARM resources: connected cluster, custom location, data
controller, SQL MI, PostgreSQL. The extension is a child of the connected
cluster and does not appear in `az resource list`:

```bash
az k8s-extension show --name $extensionName --cluster-name $clusterName \
  --resource-group $resourceGroup --cluster-type connectedClusters \
  --query "{name:name, version:version, state:provisioningState}" -o table
```

## Step 9 — Connect to the databases

Kind's node IP is inside Docker Desktop's VM and is not routable from WSL, so
the tutorial's node-IP-plus-NodePort approach times out silently. Running the
client inside the pod avoids networking entirely:

```bash
# SQL MI
kubectl exec -it arc-aad-sqlmi-0 -n $namespace -c arc-sqlmi -- \
  /opt/mssql-tools18/bin/sqlcmd -S localhost -U arcuser -C

# PostgreSQL -- the role is arcuser; there is no "postgres" role
kubectl exec -it arc-aad-postgres-0 -n $namespace -c postgres -- \
  psql -U arcuser -d postgres
```

For an external client, port-forward instead:

```bash
kubectl port-forward -n $namespace svc/arc-aad-sqlmi-external-svc 1433:1433 --address 0.0.0.0
```

SQL Server uses `localhost,1433` (comma); PostgreSQL uses `localhost:5432`
(colon). Trust the self-signed certificate.

---

## Step 10 — Microsoft Entra ID authentication and Azure RBAC

Kubernetes RBAC authorizes *cluster-local* identities. Azure RBAC moves the
authorization decision to Azure, so access is granted with Azure role
assignments against Entra ID users and groups. The `guard` webhook running in
the cluster performs both the token review (authn) and the access check
(authz).

### 10.1 Grant the cluster identity CheckAccess permission

The cluster's managed identity must be able to call Azure to evaluate access:

```bash
CLUSTER_MSI=$(az connectedk8s show -g $resourceGroup -n $clusterName --query identity.principalId -o tsv)
echo "$CLUSTER_MSI"

az role assignment create \
  --role "Connected Cluster Managed Identity CheckAccess Reader" \
  --assignee-object-id "$CLUSTER_MSI" \
  --assignee-principal-type ServicePrincipal \
  --scope "$ARM_ID_CLUSTER"
```

`--assignee` resolves the value through Microsoft Graph, which fails under a
conditional access token protection policy:

```text
AADSTS530084: Access has been blocked by conditional access token protection policy
```

`--assignee-object-id` skips that lookup. `--assignee-principal-type` must be
supplied alongside it, otherwise the CLI still calls Graph to discover the
type. Every role assignment below uses the same form for this reason.

Verify. `az role assignment list` cannot be used here — it resolves every
`principalId` to a display name through Graph and hits the same block. Read the
assignments straight from ARM instead:

```bash
az rest --method GET \
  --url "https://management.azure.com$ARM_ID_CLUSTER/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&\$filter=atScope()" \
  --query "value[].{principal:properties.principalId, roleDefId:properties.roleDefinitionId}" -o table
```

`\$filter` must stay escaped, or bash expands it to nothing and every
subscription-inherited assignment is returned. To map a role name to the GUID
in `roleDefId`:

```bash
az role definition list --name "Connected Cluster Managed Identity CheckAccess Reader" \
  --query "[0].id" -o tsv
```

### 10.2 Enable the feature

Ensure the kubeconfig points at this cluster first.

```bash
kubectl config current-context   # kind-arc-aad-cluster

az connectedk8s enable-features -n $clusterName -g $resourceGroup --features azure-rbac
```

`--skip-azure-rbac-list` takes a comma-separated list of users who should keep
using native Kubernetes `RoleBinding`/`ClusterRoleBinding` instead.

### 10.3 Patch the Kind apiserver

Kind is a "generic cluster where no reconciler is running on the apiserver
specification", so the webhook wiring must be added by hand. The guard secret
does not exist until step 10.2 completes, which is why this cannot be baked
into the Kind config at creation time.

```bash
./3aPt2/enable-azure-rbac-apiserver.sh
```

That script copies `guard-authn-webhook.yaml` and `guard-authz-webhook.yaml`
out of the `azure-arc-guard-manifests` secret into `/etc/guard` on the node,
backs up the apiserver manifest, and prints the exact edits.

Confirm the directory really exists before touching the manifest. The patched
manifest mounts `/etc/guard` with `hostPath` `type: Directory`, and if the
directory is missing the kubelet refuses to start the pod at all:

```bash
docker exec arc-aad-cluster-control-plane ls -l /etc/guard
```

Both webhook files must be listed and non-empty. If the directory is absent,
rerun the script and read its output — a failure in the `kubectl` extraction
step leaves nothing to copy, and the rest of the run is a no-op.

The Kind node image ships no editor — `vi`, `vim`, and `nano` are all absent.
Copy the manifest out, edit it on the host, and copy it back:

```bash
docker cp arc-aad-cluster-control-plane:/etc/kubernetes/manifests/kube-apiserver.yaml /tmp/kube-apiserver.yaml
nano /tmp/kube-apiserver.yaml
```

Add these arguments:

```yaml
    - --authentication-token-webhook-config-file=/etc/guard/guard-authn-webhook.yaml
    - --authentication-token-webhook-cache-ttl=5m0s
    - --authentication-token-webhook-version=v1
    - --authorization-webhook-config-file=/etc/guard/guard-authz-webhook.yaml
    - --authorization-webhook-cache-authorized-ttl=5m0s
    - --authorization-webhook-version=v1
```

Change the existing authorization mode to include `Webhook`. Edit the existing
line — do not append a second one. A duplicate `--authorization-mode` is
resolved by last-value-wins in `pflag`, which happens to work but hides the
mistake:

```yaml
    - --authorization-mode=Node,RBAC,Webhook
```

Add the volume and mount. **Indentation is the thing that breaks this** — the
`- mountPath` entry must align with its siblings at four spaces. Three spaces
ends the block and the kubelet rejects the entire file:

```yaml
    volumeMounts:
    - mountPath: /etc/guard
      name: azure-rbac
      readOnly: true
```

```yaml
  volumes:
  - hostPath:
      path: /etc/guard
      type: Directory
    name: azure-rbac
```

Validate before copying it back, because a parse error takes the cluster down:

```bash
python3 -c "import yaml; yaml.safe_load(open('/tmp/kube-apiserver.yaml')); print('YAML OK')"
```

Copy it back through `/root`, then `mv` into place. `/tmp` inside a Kind node
is a tmpfs mounted by systemd after start, so `docker cp` writes underneath the
mount and the file is invisible to processes in the container:

```bash
docker cp /tmp/kube-apiserver.yaml arc-aad-cluster-control-plane:/root/kube-apiserver.yaml.new
docker exec arc-aad-cluster-control-plane \
  mv /root/kube-apiserver.yaml.new /etc/kubernetes/manifests/kube-apiserver.yaml
```

The `mv` is an atomic rename within one filesystem. Copying directly into
`/etc/kubernetes/manifests/` risks the kubelet reading a partially written file.

Saving restarts the apiserver, because it is a static pod. Confirm it recovers:

```bash
kubectl get pods -n kube-system | grep apiserver
kubectl get pods -n azure-arc | grep guard
```

`connection reset by peer` for a few seconds is normal. If it persists,
`kubectl` is useless — diagnose through Docker instead:

```bash
docker exec arc-aad-cluster-control-plane crictl ps -a --name kube-apiserver
docker exec arc-aad-cluster-control-plane journalctl -u kubelet -n 30 --no-pager | grep -i manifest
```

No container listed at all means the kubelet never started the pod. Two causes
look identical from `kubectl`:

```text
Could not process manifest file err="/etc/kubernetes/manifests/kube-apiserver.yaml:
couldn't parse as pod(yaml: line 101: did not find expected key)"
```

is a YAML syntax error, while

```text
MountVolume.SetUp failed for volume "azure-rbac" ... hostPath type check failed:
/etc/guard is not a directory
```

means the YAML is fine but `/etc/guard` was never created on the node. Valid
YAML is not sufficient — the hostPath has to exist.

If the apiserver does not come back, restore the backup:

```bash
docker exec arc-aad-cluster-control-plane \
  cp /root/kube-apiserver.yaml.bak /etc/kubernetes/manifests/kube-apiserver.yaml
```

Recovering from the `/etc/guard` case is circular: the script needs `kubectl` to
read the secret, and `kubectl` needs the apiserver. Restore the unpatched
manifest first, wait for the apiserver, then rerun the script and reapply the
patch.

### 10.4 Assign roles to Entra ID identities

```bash
AAD_OBJECT_ID=$(az ad signed-in-user show --query id -o tsv)
echo "$AAD_OBJECT_ID"
```

If Graph is blocked (`AADSTS530084`), read the value from the portal instead:
**Microsoft Entra ID -> Users -> your account -> Object ID**, then
`export AAD_OBJECT_ID='<guid>'`.

Built-in roles, from least to most privilege:

| Role | Grants |
| --- | --- |
| Azure Arc Kubernetes Viewer | Read-only, excluding secrets |
| Azure Arc Kubernetes Writer | Read/write, excluding roles and bindings |
| Azure Arc Kubernetes Admin | Admin within a namespace |
| Azure Arc Kubernetes Cluster Admin | Full control cluster-wide |

Cluster-scoped assignment:

```bash
az role assignment create --role "Azure Arc Kubernetes Cluster Admin" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER"
```

Namespace-scoped assignment — only the CLI can do this, not the portal:

```bash
az role assignment create --role "Azure Arc Kubernetes Viewer" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER/namespaces/$namespace"
```

### 10.5 Demo authn vs authz

This is the part worth showing, because it separates the two concepts.

**Authentication** — proving who you are. Access the cluster through cluster
connect rather than the admin kubeconfig, so requests carry an Entra ID token
instead of the bootstrap client certificate:

```bash
az connectedk8s proxy -n $clusterName -g $resourceGroup
```

In a second shell:

```bash
kubectl get nodes
```

You are prompted for device login. That prompt is authentication.

**Authorization** — what you may do. With only `Azure Arc Kubernetes Viewer`,
reads succeed and writes are denied:

```bash
kubectl get pods -n $namespace                       # allowed
kubectl delete pod arc-aad-postgres-0 -n $namespace  # denied
kubectl get secrets -n $namespace                    # denied - Viewer excludes secrets
```

The denial message names the Azure role assignment, not a Kubernetes
`ClusterRoleBinding` — that is the observable proof Azure RBAC is in effect.

Escalate and show the same command now succeeding:

```bash
az role assignment create --role "Azure Arc Kubernetes Writer" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER/namespaces/$namespace"
```

Role assignment changes are cached for the webhook TTL configured above
(`5m0s`), so allow a few minutes before retrying.

> The admin kubeconfig from `kind get kubeconfig` uses a client certificate and
> **bypasses the webhook entirely**. Demoing with it will show no enforcement.
> Always demo through `az connectedk8s proxy`.

### 10.6 Custom role (optional)

```json
{
    "Name": "Arc Deployment Viewer",
    "Description": "Lets you view all deployments in cluster/namespace.",
    "Actions": [],
    "NotActions": [],
    "DataActions": [
        "Microsoft.Kubernetes/connectedClusters/apps/deployments/read"
    ],
    "NotDataActions": [],
    "assignableScopes": [
        "/subscriptions/fe89258d-f9e5-4099-91a0-27fb076ef6c4"
    ]
}
```

```bash
az role definition create --role-definition @custom-role.json
az role assignment create --role "Arc Deployment Viewer" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER/namespaces/$namespace"
```

---

## Step 11 — Cluster connect proxy

Cluster connect reaches the API server from anywhere with **no inbound port**
open. The agent holds an outbound connection to Azure and the proxy rides it,
which is what makes this work behind NAT and firewalls.

Yes — this is correctly done last, since it depends on `cluster-connect` being
enabled (step 4) and is the transport used to demo Azure RBAC (step 10.5).

### CLI

```bash
export CLUSTER_NAME=$clusterName
export RESOURCE_GROUP=$resourceGroup
export ARM_ID_CLUSTER=$(az connectedk8s show -n $CLUSTER_NAME -g $RESOURCE_GROUP --query id -o tsv)

az connectedk8s proxy -n $CLUSTER_NAME -g $RESOURCE_GROUP
```

This blocks the shell. Use a second shell for `kubectl`:

```bash
kubectl get pods -n arc-data-services
```

Grant the caller permission to use cluster connect:

```bash
az role assignment create --role "Azure Arc Enabled Kubernetes Cluster User Role" \
  --assignee-object-id "$AAD_OBJECT_ID" --assignee-principal-type User \
  --scope "$ARM_ID_CLUSTER"
```

Service account token authentication is the alternative when Entra ID is not
in play:

```bash
kubectl create serviceaccount demo-user -n default
kubectl create clusterrolebinding demo-user-binding --clusterrole cluster-admin --serviceaccount default:demo-user

kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: demo-user-secret
  annotations:
    kubernetes.io/service-account.name: demo-user
type: kubernetes.io/service-account-token
EOF

TOKEN=$(kubectl get secret demo-user-secret -o jsonpath='{$.data.token}' | base64 -d)
az connectedk8s proxy -n $CLUSTER_NAME -g $RESOURCE_GROUP --token $TOKEN
```

### Portal

1. Open the connected cluster in the portal.
2. Select **Kubernetes resources** in the service menu.
3. Browse namespaces, workloads, and services.

The portal uses cluster connect under the covers, so it exercises the same
path. It also enforces Azure RBAC — with only `Viewer`, secrets are hidden and
write actions are unavailable, which makes a clean side-by-side demo against
the CLI.

Portal link for the connected cluster:

```text
https://portal.azure.com/#view/Microsoft_Azure_HybridCompute/AzureArcCenterBlade/~/kubernetesCluster
```

---

## Demo order

1. Resources exist in Azure — `az resource list`, portal resource group
2. Workloads exist locally — `kubectl get pods -n arc-data-services`, `docker ps`
3. Databases work — `sqlcmd` and `psql` inside the pods
4. **Authentication** — `az connectedk8s proxy` triggers Entra ID device login
5. **Authorization** — Viewer allows reads, denies secrets and writes
6. Escalate to Writer, show the same command succeed
7. Portal **Kubernetes resources** blade enforcing the same roles

## Files

| File | Purpose |
| --- | --- |
| `env.sh` | Shared variables |
| `RESTART.md` | Bringing the cluster and proxy back after a reboot |
| `dc-k8s.yaml` | Data Controller pinned to `v1.39.0_2025-05-13` |
| `sqlmi-body.json` | ARM body for SQL MI |
| `postgres-body.json` | ARM body for PostgreSQL |
| `enable-azure-rbac-apiserver.sh` | Extracts guard webhooks and prints apiserver edits |

## Security

`sqlmi-body.json` and `postgres-body.json` contain plaintext passwords and ship
with the placeholder `ReplaceBeforeRunning123!`. Replace it before running, and
keep both files out of git.
