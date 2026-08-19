# Arc Data Services on Kind — Demo Walkthrough

A local Kubernetes cluster running in Docker, projected into Azure as an
Arc-enabled resource, hosting a SQL Managed Instance that we connect to and
query.

## 1. Architecture

Everything below the dotted line runs locally. Azure holds only resource
metadata — no database contents ever leave the cluster.

```mermaid
flowchart TB
    subgraph azure["Azure — subscription fe89258d, resource group arc-rg"]
        CC["Connected Cluster<br/>arc-kind-cluster"]
        EXT["Extension<br/>arc-data-services v1.46.0"]
        CL["Custom Location<br/>arc-kind-custom-location"]
        DCARM["Data Controller<br/>arc-dc"]
        MIARM["SQL Managed Instance<br/>arc-sqlmi"]
    end

    subgraph win["Windows host"]
        DD["Docker Desktop<br/>(WSL2 backend)"]
        subgraph wsl["WSL2 — Ubuntu"]
            KCTL["kubectl / az CLI"]
        end
        subgraph kind["Kind cluster: arc-kind-cluster-control-plane"]
            AGENT["Arc agents<br/>(azure-arc namespace)"]
            subgraph ns["namespace: arc-data-services"]
                CTRL["control / controldb"]
                MI["arc-sqlmi-0<br/>arc-sqlmi-ha-0"]
                DB[("arcdemo<br/>dbo.Widgets")]
            end
        end
    end

    CC --- EXT --- CL --- DCARM --- MIARM
    AGENT -.outbound HTTPS.-> CC
    CL -.targets namespace.-> ns
    DCARM -.reconciles.-> CTRL
    MIARM -.reconciles.-> MI
    MI --- DB
    KCTL -->|API server| kind
    DD --> kind
```

**How the connection actually works.** The Arc agents inside the cluster open
an *outbound* HTTPS connection to Azure — Azure never dials in, so no inbound
firewall rule or public IP is needed. The Custom Location binds the Azure
resource hierarchy to the `arc-data-services` namespace, which is what lets an
ARM `PUT` for `arc-sqlmi` turn into real pods on this laptop.

## 2. Resources deployed

```bash
az resource list --resource-group arc-rg \
  --query "[].{Name:name, Type:type, State:provisioningState}" -o table
```

```text
Name                      Type                                                State
------------------------  --------------------------------------------------  ---------
arc-kind-cluster          Microsoft.Kubernetes/connectedClusters               Succeeded
arc-kind-custom-location  Microsoft.ExtendedLocation/customLocations           Succeeded
arc-dc                    Microsoft.AzureArcData/dataControllers               Succeeded
arc-sqlmi                 Microsoft.AzureArcData/sqlManagedInstances           Succeeded
```

Four resources, not five. The Arc Data extension is a child of the connected
cluster and does not appear in `az resource list`:

```bash
az k8s-extension show --name arc-data-services --cluster-name arc-kind-cluster \
  --resource-group arc-rg --cluster-type connectedClusters \
  --query "{name:name, version:version, state:provisioningState}" -o table
```

### Proof it is running in Docker

```bash
docker ps --filter "name=arc-kind-cluster" --format "table {{.Names}}\t{{.Image}}\t{{.Status}}"
```

```text
NAMES                            IMAGE                  STATUS
arc-kind-cluster-control-plane   kindest/node:v1.31.0   Up 42 hours
```

> **Screenshot:** Docker Desktop → Containers → `arc-kind-cluster-control-plane`
> shown running. This single container *is* the Kubernetes node.

### Proof it is projected into Azure

Portal blade for the connected cluster:

<https://ms.portal.azure.com/#@microsoft.onmicrosoft.com/resource/subscriptions/fe89258d-f9e5-4099-91a0-27fb076ef6c4/resourceGroups/arc-rg/providers/Microsoft.Kubernetes/connectedClusters/arc-kind-cluster/overview>

> **Screenshot:** the overview blade showing **Status: Connected**,
> Kubernetes version `v1.31.0`, and the `arc-data-services` extension listed
> under Extensions.

Same check from the CLI:

```bash
az connectedk8s show --name arc-kind-cluster --resource-group arc-rg \
  --query "{name:name, status:connectivityStatus, version:kubernetesVersion}" -o table
```

### Workloads backing those resources

```bash
kubectl get pods -n arc-data-services
```

```text
NAME             READY   STATUS    RESTARTS   AGE
bootstrapper-*   1/1     Running   0          42h
control-2nnv4    1/1     Running   0          42h
controldb-0      1/1     Running   0          20h
arc-sqlmi-0      2/2     Running   0          42h
arc-sqlmi-ha-0   1/1     Running   0          42h
```

`arc-sqlmi-0` is `2/2` because it runs the SQL Server engine alongside the Arc
agent sidecar.

## 3. Connecting to SQL MI

The tutorial's node IP plus NodePort does not work here. The Kind container
lives inside Docker Desktop's `docker-desktop` VM, so `172.18.0.2` is not
routable from WSL and connections time out silently. `port-forward` tunnels
through the API server instead, which is already reachable.

```bash
kubectl port-forward -n arc-data-services svc/arc-sqlmi-external-svc 1433:1433 --address 0.0.0.0
```

Leave that running. Verify from a second terminal:

```bash
nc -zv -w 3 127.0.0.1 1433
```

```text
Connection to 127.0.0.1 1433 port [tcp/ms-sql-s] succeeded!
```

Credentials come from the cluster secret, which is the source of truth — not
from `custom/sqlmi-body.json`:

```bash
kubectl get secret arc-sqlmi-login-secret -n arc-data-services -o jsonpath='{.data.username}' | base64 -d; echo
```

| Field | Value |
| --- | --- |
| Server | `localhost,1433` |
| Username | `arcuser` |
| Database | `arcdemo` |
| Trust server certificate | Yes (self-signed) |

For a demo, connecting inside the pod avoids client setup altogether:

```bash
kubectl exec -it arc-sqlmi-0 -n arc-data-services -c arc-sqlmi -- /opt/mssql-tools18/bin/sqlcmd -S localhost -U arcuser -C
```

## 4. Database layout

```text
arcdemo
└── dbo.Widgets
    ├── Id         INT            IDENTITY, PRIMARY KEY
    ├── Name       NVARCHAR(50)
    └── CreatedAt  DATETIME2      DEFAULT SYSUTCDATETIME()
```

Created with:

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

## 5. Demo queries

```sql
USE arcdemo;
GO

-- confirm the instance and version
SELECT @@SERVERNAME AS ServerName, @@VERSION AS Version;
GO

-- databases on the instance
SELECT name FROM sys.databases;
GO

-- table schema
SELECT COLUMN_NAME, DATA_TYPE, IS_NULLABLE
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_NAME = 'Widgets';
GO

-- the data
SELECT * FROM dbo.Widgets;
GO

-- aggregate
SELECT COUNT(*) AS WidgetCount FROM dbo.Widgets;
GO

-- prove writes persist
INSERT INTO dbo.Widgets (Name) VALUES ('demo-widget');
GO
SELECT * FROM dbo.Widgets ORDER BY Id DESC;
GO
```

Expected result of `SELECT * FROM dbo.Widgets`:

```text
Id   Name             CreatedAt
---  ---------------  ---------------------------
1    first-widget     2026-08-14 ...
2    second-widget    2026-08-14 ...
```

Non-interactive equivalent, useful for scripting the demo:

```bash
kubectl exec -it arc-sqlmi-0 -n arc-data-services -c arc-sqlmi -- \
  /opt/mssql-tools18/bin/sqlcmd -S localhost -U arcuser -C -d arcdemo \
  -Q "SELECT * FROM dbo.Widgets;"
```

## 6. What Azure can and cannot see

Azure sees the **resource**: SKU, vCores, status, location, and RBAC. Azure
does **not** see `dbo.Widgets` or any row in it. There is no query editor for
Arc SQL MI, and the portal will never display table contents — data stays in
the cluster by design. Only metrics and logs reach Azure, and only when upload
is explicitly configured on the Data Controller:

```bash
kubectl get datacontroller arc-dc -n arc-data-services -o jsonpath='{.spec.settings.azure}'
```

## 7. PostgreSQL — resolved by pinning to extension 1.39.0

Azure Arc-enabled PostgreSQL retired on July 14, 2025. On extension `1.46.0`,
ARM accepts the resource and reports `Succeeded`, but the in-cluster reconciler
throws a null reference and the instance never leaves `Creating`:

```text
Warning  PreCreationFailed   Object reference not set to an instance of an object.
```

Schema, credentials, and infrastructure were all ruled out — SQL MI provisions
successfully over the identical path. The cause was the controller image.

`v1.39.0_2025-05-13` is the last release before retirement, and PostgreSQL
deploys cleanly on it:

```text
NAME           STATUS   READY-PODS   PRIMARY-ENDPOINT   RUNNING-VERSION      AGE
arc-postgres   Ready    1/1          172.18.0.3:30194   v1.39.0_2025-05-13   119s
```

Because Data Controller upgrades are one-way, this runs on a second Kind
cluster (`arc-pg-cluster`) with `--version 1.39.0 --auto-upgrade false`, leaving
the SQL MI demo above untouched. See `README.md` section 13 and the
`postgresRetry/` folder.

## 8. Connecting to PostgreSQL and querying it

Switch context first — these commands target the pinned cluster, not the SQL MI
one:

```bash
kubectl config use-context kind-arc-pg-cluster
kubectl get postgresql -n arc-data-services
```

```text
NAME           STATUS   READY-PODS   PRIMARY-ENDPOINT   RUNNING-VERSION      AGE
arc-postgres   Ready    1/1          172.18.0.3:30194   v1.39.0_2025-05-13   119s
```

### Connect

The `PRIMARY-ENDPOINT` NodePort is not reachable from WSL under Docker
Desktop, for the same routing reason described in section 3. Running `psql`
inside the pod avoids the problem entirely — it connects over the local Unix
socket, so no port-forward is needed:

```bash
kubectl exec -it arc-postgres-0 -n arc-data-services -c postgres -- psql -U arcuser -d postgres
```

The role is `arcuser`, taken from `basicLoginInformation` in the ARM body.
There is no `postgres` role on an Arc-deployed instance:

```text
psql: error: connection to server on socket "/tmp/.s.PGSQL.5432" failed:
FATAL:  role "postgres" does not exist
```

`-d postgres` selects the default *database*, which does exist. Confirm the
username from the cluster secret if needed:

```bash
kubectl get secret arc-postgres-login-secret -n arc-data-services -o jsonpath='{.data.username}' | base64 -d; echo
```

If the container name is rejected, list them:

```bash
kubectl get pod arc-postgres-0 -n arc-data-services -o jsonpath='{.spec.containers[*].name}'; echo
```

A port-forward is only required for an **external** client, such as pgAdmin or
a VS Code extension running on Windows:

```bash
kubectl get svc -n arc-data-services | grep -i postgres
kubectl port-forward -n arc-data-services svc/arc-postgres-svc 5432:5432 --address 0.0.0.0
```

Then connect to `localhost:5432` — PostgreSQL uses a colon before the port,
unlike SQL Server's comma. The admin password is in the cluster secret, which
is the source of truth rather than `postgres-body.json`:

```bash
kubectl get secret arc-postgres-login-secret -n arc-data-services -o jsonpath='{.data.password}' | base64 -d; echo
```

### Create a table and insert rows

`psql` executes on the semicolon — there is no `GO` batch terminator:

```sql
CREATE DATABASE arcdemo;
\c arcdemo

CREATE TABLE widgets (
    id SERIAL PRIMARY KEY,
    name VARCHAR(50),
    created_at TIMESTAMPTZ DEFAULT NOW()
);

INSERT INTO widgets (name) VALUES ('first-widget'), ('second-widget');

SELECT * FROM widgets;
```

`\c arcdemo` switches databases. Without it the table lands in `postgres`.

### Database layout

```text
arcdemo
└── public.widgets
    ├── id          SERIAL       PRIMARY KEY
    ├── name        VARCHAR(50)
    └── created_at  TIMESTAMPTZ  DEFAULT NOW()
```

### Demo queries

```sql
-- server version
SELECT version();

-- list databases
\l

-- list tables in the current database
\dt

-- describe the table
\d widgets

-- all rows
SELECT * FROM widgets;

-- aggregate
SELECT COUNT(*) AS widget_count FROM widgets;

-- filter
SELECT id, name FROM widgets WHERE name LIKE 'first%';

-- column definitions from the catalog
SELECT column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_name = 'widgets';

-- prove writes persist
INSERT INTO widgets (name) VALUES ('demo-widget');
SELECT * FROM widgets ORDER BY id DESC;
```

Exit with `\q`.

### Non-interactive equivalent

Useful for scripting the demo. `-d` selects the database and `-c` runs a single
statement:

```bash
kubectl exec -it arc-postgres-0 -n arc-data-services -c postgres -- \
  psql -U arcuser -d arcdemo -c "SELECT * FROM widgets;"
```

### Verify persistence survives a restart

This demonstrates that the data lives on the bound PVC, not in the pod:

```bash
kubectl delete pod arc-postgres-0 -n arc-data-services
kubectl get pod arc-postgres-0 -n arc-data-services -w
```

Once it returns to `Running`, re-run the query above — the rows are still
there, served from `data-...-arc-postgres-0`.

As with SQL MI, none of this data is visible in the Azure portal. Azure holds
only the resource metadata; the rows never leave the cluster.
