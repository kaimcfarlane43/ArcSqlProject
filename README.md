# ArcSqlProject

## Doc Additions

Things we had to add/change beyond the standard tutorial steps, and the errors that occurred without them.

### 1. `custom/control.json` / `custom/dc-k8s.yaml` — explicit storage `className`

**Added:** Set `spec.storage.data.className` and `spec.storage.logs.className` to `"standard"` (the kind cluster's default StorageClass), instead of leaving them as `""`.

**Why:** An empty string for `className` explicitly tells Kubernetes "do not use any storage class," which is different from omitting the field (which would fall back to the cluster default). Kind's default StorageClass isn't picked up automatically when `className` is set to `""`.

**Error without it:**
```
Warning  FailedScheduling  pod/control-q4cc7    0/1 nodes are available: pod has unbound immediate PersistentVolumeClaims.
Normal   FailedBinding     persistentvolumeclaim/data-control   no persistent volumes available for this claim and no storage class is set
```
The `control` and `controldb` pods stayed `Pending` forever because their PVCs could never bind.

### 2. `settings.controller.displayName` — required field

**Added:** `spec.settings.controller.displayName` (set to `arc-dc`) in both `control.json` and `dc-k8s.yaml`. This field isn't mentioned in the basic `azure-arc-kubeadm` config-init output.

**Why:** The `arc-webhook-svc` admission webhook rejects the DataController's own status updates if this field is missing, even though the resource itself gets created successfully.

**Error without it:**
```
Warning  PreCreationFailed  datacontroller  Forbidden: admission webhook "arc-webhook-svc.arc-data-services.svc" denied the request:
Required field 'settings.controller.displayName' is missing in the specification.
```
The DataController pods ran fine, but the `DataController` resource stayed stuck in `DeployingController` state indefinitely because it could never report `Ready`.

### 3. `settings.azure.connectionMode: direct` — required for Azure/Custom Location registration

**Added:** `spec.settings.azure.connectionMode: "direct"`.

**Why:** Deploying the DataController via a plain `kubectl apply -f dc-k8s.yaml` only creates the local Kubernetes custom resource — it does **not** register a corresponding `Microsoft.AzureArcData/dataControllers` resource in Azure under the Custom Location. Creating a SQL Managed Instance through Azure Resource Manager requires that ARM-side registration to exist.

**Error without it:**
```
BadRequest: No Data Controller with the same subscription and resource group as this instance was found in the extendedLocation.
```
(seen when PUT-ing the `sqlManagedInstances` resource via `az rest`)

**Fix used:** Since `az arcdata dc create --connectivity-mode direct` hit an unrelated CLI bug (`InvalidTemplate: The template reference 'arc-data-services' is not valid`), we registered the DataController directly with an ARM REST call instead of the CLI:
```bash
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/<sub-id>/resourceGroups/<rg>/providers/Microsoft.AzureArcData/dataControllers/arc-dc?api-version=2023-01-15-preview" \
  --body @custom/dc-body.json
```
`dc-body.json` wraps the same `spec` as `dc-k8s.yaml` inside `properties.k8sRaw`, plus `location` and `extendedLocation` (the Custom Location resource ID) at the top level — this mirrors the internal shape Azure uses once a DataController is created the "normal" way.

### 4. `sqlmi-body.json` — top-level `properties.licenseType`

**Added:** `licenseType` directly under the top-level `properties` object, not just inside `properties.k8sRaw.spec`.

**Why:** ARM validates `licenseType` from `properties` before it ever looks at the embedded Kubernetes spec in `k8sRaw`. Having it only in `k8sRaw.spec` (which matches the Kubernetes CRD schema) isn't enough for the ARM-level request to pass validation.

**Error without it:**
```
BadRequest: Invalid license type specified. LicenseType must be either 'BasePrice', 'LicenseIncluded' or 'DisasterRecovery'
```

### 5. `custom/dc-k8s.yaml` — didn't exist, had to be generated

**Added:** Converted `custom/control.json` (the output of `az arcdata dc config init --source azure-arc-kubeadm --path ./custom`) into YAML, with `metadata.name` changed to `arc-dc` and `metadata.namespace: arc-data-services` added, since the docs reference applying a `dc-k8s.yaml` manifest by name but only describe generating `control.json`.

### 6. Docker Desktop must be running before `kind`/`docker` work in WSL

**Why:** Even with WSL integration enabled in Docker Desktop settings, the `docker` CLI is unavailable inside the WSL distro until the Docker Desktop app itself is actually running on Windows.

**Error without it:**
```
The command 'docker' could not be found in this WSL 2 distro.
```

### 7. Arc-enabled PostgreSQL is retired

The tutorial's PostgreSQL command contains placeholders. Passing `<sub-id>`
literally produces `InvalidSubscriptionId` before Azure reads the request body.
For this project, the expanded resource URL would be:

```text
https://management.azure.com/subscriptions/fe89258d-f9e5-4099-91a0-27fb076ef6c4/resourceGroups/arc-rg/providers/Microsoft.AzureArcData/postgresInstances/arc-postgres?api-version=2023-01-15-preview
```

The command also requires a separate `custom/postgres-body.json`; a Kubernetes
YAML file is not required for this ARM flow. Replace the password placeholder,
then run this command from the project root:

```bash
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/fe89258d-f9e5-4099-91a0-27fb076ef6c4/resourceGroups/arc-rg/providers/Microsoft.AzureArcData/postgresInstances/arc-postgres?api-version=2023-01-15-preview" \
  --headers "Content-Type=application/json" \
  --body @custom/postgres-body.json
```

`--headers "Content-Type=application/json"` prevents the API from returning
`UnsupportedMediaType` with a null content type.

Azure Arc-enabled PostgreSQL retired on July 14, 2025. This cluster runs Arc
Data extension `1.46.0` with image tag `v1.46.0_2026-05-12`, so the legacy ARM
request is useful only as a practice exercise and might not reconcile to a
Kubernetes PostgreSQL resource. The `Microsoft.AzureArcData/PostgresInstances`
API remains advertised by the resource provider for compatibility, but that
does not restore product or extension support.

### 8. Step 7 blocker — PostgreSQL never leaves `Creating`

> **Superseded by section 13.** This failure is specific to extension
> `1.46.0`. Pinning the extension to `1.39.0` resolves it and PostgreSQL
> deploys successfully. The diagnosis below is kept because it documents how
> the cause was narrowed down.

ARM accepts the PUT and reports `provisioningState: Succeeded`, but the
in-cluster custom resource stalls permanently:

```text
Normal   Creating            Preparing for PostgreSql arc-data-services/arc-postgres2.
Warning  PreCreationFailed   Object reference not set to an instance of an object.
```

This repeats on exponential backoff and never creates a pod, PVC, StatefulSet,
or Job. The null reference is thrown inside the controller's pre-creation step.

Four request-level errors were fixed before reaching this point:

| Error | Cause | Fix |
| --- | --- | --- |
| `InvalidSubscriptionId` | Literal `<sub-id>` placeholder | Substituted real subscription and resource group |
| `UnsupportedMediaType` | Missing content type | Added `--headers "Content-Type=application/json"` |
| `Could not find member 'dev' on ResourceSku` | Published Swagger example does not match the live deserializer | Removed `sku.dev` |
| `PreCreationFailed` with empty `storage: {}` | Wrong `k8sRaw` apiVersion and kind, so Kubernetes silently pruned unknown fields | Corrected to `arcdata.microsoft.com/v1beta6`, kind `PostgreSql`, `services.primary`, `storage.*.volumes[]` |

Because the docs for the retired CRD now return 404, the correct schema was
recovered directly from the cluster:

```bash
kubectl explain postgresql.spec --api-version=arcdata.microsoft.com/v1beta6 --recursive
```

Ruled out as causes:

- **Schema** — validated against the live CRD; the controller accepts the resource and defaults its own fields.
- **Credentials** — `arc-postgres2-login-secret` was created and confirmed present; the failure was identical.
- **Instance state** — a clean, freshly named instance failed the same way.
- **Infrastructure** — SQL MI provisions successfully over the same ARM to Custom Location to Data Controller to CRD path.

The reconciler behind the still-advertised API is dead code. Rebuilding the
cluster or Data Controller does not change the outcome, so Step 7 is not
achievable on this release. Steps 8 and 9 do not depend on PostgreSQL and were
completed against SQL MI.

### 9. Step 8 lists four resources, not five

`az resource list` returns the Connected Cluster, Custom Location, Data
Controller, and SQL MI. The Arc Data extension is a child resource of the
connected cluster and does not appear there. Verify it separately:

```bash
az k8s-extension show --name arc-data-services --cluster-name arc-kind-cluster \
  --resource-group arc-rg --cluster-type connectedClusters \
  --query "{name:name, version:version, state:provisioningState}" -o table
```

### 10. Step 9 — the NodePort is unreachable; use `port-forward`

The tutorial says to connect with the node IP plus NodePort. On Docker Desktop
with the WSL2 backend that does not work, and the failure is a silent timeout
rather than a clear error.

```bash
kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'
kubectl get svc -n arc-data-services | grep external-svc
```

This returns node IP `172.18.0.2` and the service mapping
`1433:30692/TCP,5022:32405/TCP`, so the NodePort is `30692`. The second
mapping, `5022:32405`, is the availability-group replication endpoint used by
`arc-sqlmi-ha-0`, not a client port.

Connecting to that address times out:

```text
$ nc -zv -w 3 172.18.0.2 30692
nc: connect to 172.18.0.2 port 30692 (tcp) timed out: Operation now in progress
```

**Why:** the Kind container runs inside Docker Desktop's own `docker-desktop`
VM, not inside the Ubuntu WSL distro. `172.18.0.2` is a Docker bridge address
in that separate VM, so Ubuntu has no route to it. The timeout (rather than
"connection refused") is the signature of packets being dropped instead of
rejected. `kubectl` keeps working because Docker Desktop publishes only the
API server port to the host.

**Fix:** `port-forward` tunnels through the API server, which is already
reachable, so the network topology stops mattering. Run it in a dedicated
terminal and leave it running — it is a live tunnel, and closing the terminal
drops the connection.

```bash
kubectl port-forward -n arc-data-services svc/arc-sqlmi-external-svc 1433:1433 --address 0.0.0.0
```

`--address 0.0.0.0` matters only if the client runs on Windows. The default
binds to `127.0.0.1` inside WSL, which Windows tools cannot reach.

Verify from a second terminal:

```bash
nc -zv -w 3 127.0.0.1 1433
```

```text
Connection to 127.0.0.1 1433 port [tcp/ms-sql-s] succeeded!
```

Connection settings:

| Field | Value |
| --- | --- |
| Server | `localhost,1433` (comma before the port, not a colon) |
| Username | `arcuser` |
| Password | from `custom/sqlmi-body.json` |
| Database | `master` |
| Trust server certificate | Yes — Arc SQL MI uses a self-signed certificate |

### 11. The cluster secret is the source of truth, not `sqlmi-body.json`

Logging in with the password from `custom/sqlmi-body.json` failed:

```text
Sqlcmd: Error: Microsoft ODBC Driver 18 for SQL Server : Login failed for user 'arcuser'..
```

`properties.basicLoginInformation` is read **only at creation time**, where it
seeds the `arc-sqlmi-login-secret` Kubernetes secret. Editing the JSON
afterward changes nothing unless the resource is re-PUT, so the file and the
live credential silently drift apart. The instance had been deployed while the
placeholder password was still in the file.

Read the real credential from the cluster:

```bash
kubectl get secret -n arc-data-services | grep -i sqlmi
kubectl get secret arc-sqlmi-login-secret -n arc-data-services -o jsonpath='{.data.username}' | base64 -d; echo
kubectl get secret arc-sqlmi-login-secret -n arc-data-services -o jsonpath='{.data.password}' | base64 -d; echo
```

To change the password afterward, alter the SQL login directly rather than
editing the JSON:

```sql
ALTER LOGIN arcuser WITH PASSWORD = 'ArcDemo!Pass123';
GO
```

### 12. Connecting and running SQL

The simplest connection skips the client and networking entirely by running
`sqlcmd` inside the pod. `-C` trusts the self-signed certificate.

```bash
kubectl exec -it arc-sqlmi-0 -n arc-data-services -c arc-sqlmi -- /opt/mssql-tools18/bin/sqlcmd -S localhost -U arcuser -C
```

Older images ship the tools at `/opt/mssql-tools/bin/sqlcmd` instead.

Seed data used for the demo. Each batch must be terminated by `GO`:

```sql
CREATE DATABASE arcdemo;
GO
USE arcdemo;
GO
CREATE TABLE dbo.Widgets (
    Id INT IDENTITY PRIMARY KEY,
    Name NVARCHAR(50),
    CreatedAt DATETIME2 DEFAULT SYSUTCDATETIME()
);
GO
INSERT INTO dbo.Widgets (Name) VALUES ('first-widget'), ('second-widget');
GO
```

This creates a database `arcdemo` holding one table, `dbo.Widgets`, with two
rows. `Id` auto-increments and `CreatedAt` defaults to the current UTC time, so
neither is supplied by the insert.

Queries to read it back:

```sql
USE arcdemo;
GO

-- all rows
SELECT * FROM dbo.Widgets;
GO

-- row count
SELECT COUNT(*) AS WidgetCount FROM dbo.Widgets;
GO

-- filter
SELECT Id, Name FROM dbo.Widgets WHERE Name LIKE 'first%';
GO

-- column definitions
SELECT COLUMN_NAME, DATA_TYPE, IS_NULLABLE
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_NAME = 'Widgets';
GO

-- databases on the instance
SELECT name FROM sys.databases;
GO
```

Exit with `QUIT`.

A one-shot query without an interactive session, using `-d` for the database
and `-Q` for the statement:

```bash
kubectl exec -it arc-sqlmi-0 -n arc-data-services -c arc-sqlmi -- \
  /opt/mssql-tools18/bin/sqlcmd -S localhost -U arcuser -C -d arcdemo \
  -Q "SELECT * FROM dbo.Widgets;"
```

### 13. PostgreSQL — SOLVED by pinning the extension to 1.39.0

Section 8 concluded Step 7 was impossible. That was wrong. PostgreSQL
deploys successfully on **extension version 1.39.0**, the last release before
the July 14, 2025 retirement. The blocker was never the schema, the
credentials, or the infrastructure — it was the controller image.

| Version | Date | PostgreSQL |
| --- | --- | --- |
| `v1.39.0_2025-05-13` | May 13, 2025 | **Works** |
| — | July 14, 2025 | Retired |
| `v1.46.0_2026-05-12` | May 2026 | `PreCreationFailed` — dead reconciler |

Verified result on the pinned cluster:

```text
NAME           STATUS   READY-PODS   PRIMARY-ENDPOINT   RUNNING-VERSION      AGE
arc-postgres   Ready    1/1          172.18.0.3:30194   v1.39.0_2025-05-13   119s

pod/arc-postgres-0   4/4   Running
statefulset.apps/arc-postgres   1/1
persistentvolumeclaim/data-...-arc-postgres-0   Bound   5Gi
persistentvolumeclaim/logs-...-arc-postgres-0   Bound   5Gi
```

The working files are in `postgresRetry/`.

#### Why a second cluster is required

Data Controller upgrades are **one-way**. `1.46.0` cannot be downgraded to
`1.39.0` in place, and uninstalling the extension would destroy `arc-dc`,
`arc-sqlmi`, and the `arcdemo` database. Build the pinned stack on a separate
Kind cluster and leave the working SQL MI demo intact.

#### Confirm 1.39.0 is still published

```bash
az k8s-extension extension-types list-versions \
  --extension-type microsoft.arcdataservices \
  --resource-group arc-rg \
  --cluster-name arc-kind-cluster \
  --cluster-type connectedClusters \
  --query "[].version" -o tsv | sort -V
```

Newer CLI builds reject `--location` here and require the cluster arguments.

#### Pin the extension

`--auto-upgrade false` is the critical flag. Without it the extension
immediately upgrades to the latest version and reintroduces the failure.

```bash
az k8s-extension create \
  --name arc-data-services \
  --extension-type microsoft.arcdataservices \
  --cluster-name arc-pg-cluster \
  --resource-group arc-rg \
  --cluster-type connectedClusters \
  --scope cluster \
  --release-namespace arc-data-services \
  --version 1.39.0 \
  --auto-upgrade false \
  --config Microsoft.CustomLocation.ServiceAccount=sa-arc-bootstrapper
```

The Data Controller `imageTag` must match the pinned extension, or the
controller pulls a newer image and the failure returns. See
`postgresRetry/dc-k8s.yaml`:

```yaml
  docker:
    registry: mcr.microsoft.com
    repository: arcdata
    imageTag: v1.39.0_2025-05-13
```

Verify the pin held before going any further:

```bash
kubectl get pod -n arc-data-services -l app=controller \
  -o jsonpath='{.items[0].spec.containers[0].image}'; echo
```

#### `--custom-locations-oid` must be the object ID, not the application ID

`az connectedk8s enable-features` failed to look up the Custom Locations OID
because a conditional access policy blocked the Microsoft Graph call:

```text
AADSTS530084: Access has been blocked by conditional access token protection policy
Important! Custom Location feature wasn't enabled due to insufficient privileges
```

Supplying the OID manually skips the Graph call. Passing the well-known
*application* ID `bc313c14-388c-4e7d-a58e-70017303ee3b` is **wrong** — the flag
wants the tenant-specific service principal *object* ID. With the application
ID, `enable-features` reports success but `az customlocation create` fails:

```text
(UnauthorizedNamespaceError) "Microsoft.ExtendedLocation" resource provider does not
have the required permissions to create a namespace on the cluster.
```

Recover the correct value from a cluster where custom locations already work:

```bash
kubectl --context kind-arc-kind-cluster get clusterrolebinding \
  -o custom-columns='NAME:.metadata.name,SUBJECT:.subjects[*].name' \
  | grep -Ei '[0-9a-f]{8}-[0-9a-f]{4}-'
```

Then re-run with it:

```bash
az connectedk8s enable-features \
  --name arc-pg-cluster \
  --resource-group arc-rg \
  --features cluster-connect custom-locations \
  --custom-locations-oid "$CL_OID"
```

Because the CLI cannot validate a manually supplied OID, always confirm
afterward:

```bash
az customlocation show --resource-group arc-rg --name arc-pg-custom-location \
  --query provisioningState -o tsv
```

#### `Accepted` does not mean deployed

The ARM `PUT` returns `provisioningState: Accepted` immediately, and
`kubectl get postgresql` reports `No resources found` for a short window
afterward. Neither indicates success. Wait for the CR, then confirm real
workloads exist:

```bash
kubectl get postgresql -n arc-data-services
kubectl get pods,pvc,statefulset -n arc-data-services | grep -i postgres
```

`STATUS: Ready` with a bound PVC and a running pod is the only proof. In the
1.46.0 attempt, ARM also reported success while the cluster created nothing.

#### Connecting to PostgreSQL — the role is `arcuser`, not `postgres`

```bash
kubectl exec -it arc-postgres-0 -n arc-data-services -c postgres -- psql -U arcuser -d postgres
```

An Arc-deployed instance has no `postgres` role. The admin role comes from
`basicLoginInformation` in the ARM body, so `-U postgres` fails:

```text
psql: error: connection to server on socket "/tmp/.s.PGSQL.5432" failed:
FATAL:  role "postgres" does not exist
```

`-d postgres` is still correct — that is the default *database*, which does
exist. No port-forward is needed here because `kubectl exec` runs `psql`
inside the pod, connecting over the local Unix socket rather than TCP.
Port-forward is only required for external clients.