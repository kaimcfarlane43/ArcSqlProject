# Custom Location in Production (CLI-Based) — Part 2

Working notes for creating a Custom Location backed by the Cassandra cluster
extension, then projecting a `Microsoft.Contoso/clusters` resource into it.

This is the same Custom Location mechanism used in Part 1 (Arc Data Services),
but with a *sample* RP instead of a shipping one, which makes the extended
location plumbing easier to see in isolation.

## Before starting — two blockers to plan around

**1. Kubernetes version.** The Cassandra CRDs are written against
`apiextensions.k8s.io/v1beta1`, which was **removed in Kubernetes 1.22**. The
existing `arc-kind-cluster` runs `v1.31.0`, so `kubectl apply` of those CRDs
will fail there. A second, older cluster is required — see `kind-config.yaml`,
pinned to `v1.21.14`.

**2. Repo access.** Step 3 clones an internal Microsoft repo over SSH. That
requires an SSH key registered with Azure DevOps.

## Setup

```bash
source customLocationpt2/env.sh
```

Edit `env.sh` first if you want different names. Every step below reads those
variables.

---

## Step 1 — Verify `Microsoft.Contoso/clusters`

```bash
az account set --subscription $subscriptionId
az provider register --namespace Microsoft.Contoso --wait
az provider show -n Microsoft.Contoso --query "resourceTypes[?resourceType=='clusters']"
```

`Microsoft.Contoso` is an internal sample resource provider. If registration
fails with `MissingSubscriptionRegistration` or the query returns `[]`, the
subscription is not allow-listed for it and the rest of the walkthrough cannot
complete. Confirm this before building anything else.

Note the `locations` array in the output — the resource must be created in one
of those regions.

## Step 2 — Create a connected cluster

```bash
kind create cluster --config customLocationpt2/kind-config.yaml
kubectl config use-context kind-contoso-kind-cluster
kubectl get nodes
```

Connect it to Azure:

```bash
az provider register --namespace Microsoft.Kubernetes --wait
az provider register --namespace Microsoft.KubernetesConfiguration --wait
az provider register --namespace Microsoft.ExtendedLocation --wait

az connectedk8s connect --name $clusterName --resource-group $resourceGroup --location $location
```

Verify:

```bash
az connectedk8s show --name $clusterName --resource-group $resourceGroup \
  --query "{name:name, status:connectivityStatus, version:kubernetesVersion}" -o table
kubectl get pods -n azure-arc
```

If this fails with an error about fetching the OID, the account lacks
permission to read the custom locations service principal. Fix per the Arc
troubleshooting guide, then pass the OID explicitly at Step 5.

Re-login as a user afterward if a service principal was used:

```bash
az login
```

## Step 3 — Install the Cassandra CRDs

```bash
mkdir -p ~/go/src/goarc.io
cd ~/go/src/goarc.io
git clone msazure@vs-ssh.visualstudio.com:v3/msazure/AzureArcPlatform/clusterextensions
```

```bash
kubectl apply -f ~/go/src/goarc.io/clusterextensions/cassandra/charts/templates/cassandraoperator.instaclustr.com_cassandrabackups_crd.yaml
kubectl apply -f ~/go/src/goarc.io/clusterextensions/cassandra/charts/templates/cassandraoperator.instaclustr.com_cassandraclusters_crd.yaml
kubectl apply -f ~/go/src/goarc.io/clusterextensions/cassandra/charts/templates/cassandraoperator.instaclustr.com_cassandradatacenters_crd.yaml
```

Verify:

```bash
kubectl get crds | grep cassandra
```

Expect three CRDs. If this errors with `no matches for kind "CustomResourceDefinition" in version "apiextensions.k8s.io/v1beta1"`, the cluster is newer than 1.21 — go back to Step 2.

## Step 4 — Create the extension instance

```bash
az extension add --name k8s-extension

az k8s-extension create \
  --name $extensionName \
  --extension-type cassandradatacentersoperator \
  --cluster-name $clusterName \
  --resource-group $resourceGroup \
  --cluster-type connectedClusters \
  --config Microsoft.CustomLocation.ServiceAccount=$serviceAccountName
```

`Microsoft.CustomLocation.ServiceAccount` is the important flag. It tells the
Custom Location which in-cluster ServiceAccount to impersonate when the RP
projects resources into the namespace. Without it, the Custom Location has no
identity to act as and resource creation in Step 6 fails.

Check status:

```bash
az k8s-extension show \
  --resource-group $resourceGroup \
  --cluster-name $clusterName \
  --cluster-type connectedClusters \
  --name $extensionName \
  --query installState
```

Verify the operator is running. The extension installs into a namespace named
after the extension:

```bash
kubectl -n $extensionName get pods
```

## Step 5 — Create the Custom Location

```bash
az provider register --namespace Microsoft.ExtendedLocation --wait
az extension add --name connectedk8s
az extension add --name customlocation

az connectedk8s enable-features \
  --name $clusterName \
  --resource-group $resourceGroup \
  --features cluster-connect custom-locations
```

```bash
az customlocation create \
  --name $customLocationName \
  --namespace $extensionName \
  --resource-group $resourceGroup \
  --host-resource-id "$connectedClusterId" \
  --cluster-extension-ids "$extensionId"
```

Verify:

```bash
az customlocation show --resource-group $resourceGroup --name $customLocationName
```

`--namespace` is the Kubernetes namespace the Custom Location maps to. It must
match where the extension actually installed.

If `enable-features` fails on the OID lookup, retry with it supplied directly:

```bash
az connectedk8s enable-features \
  --name $clusterName \
  --resource-group $resourceGroup \
  --features cluster-connect custom-locations \
  --custom-locations-oid <oid>
```

## Step 6 — Create a resource in the Custom Location

The CLI has no command for `Microsoft.Contoso/clusters`, so this is a raw ARM
call. `az rest` handles the bearer token automatically — no need to fetch one
from `az account get-access-token` and paste it.

The body lives in `contoso-body.json`. `az rest --body @file` does **not**
expand shell variables, so the subscription, resource group, and custom
location name are written out literally in that file. Update them there if
`env.sh` changes.

```bash
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.Contoso/clusters/contosoCluster?api-version=2020-01-01-preview" \
  --headers "Content-Type=application/json" \
  --body @customLocationpt2/contoso-body.json
```

`--headers "Content-Type=application/json"` is required; without it ARM returns
`UnsupportedMediaType` with a null content type. This was hit repeatedly in
Part 1.

Verify:

```bash
az resource show -g $resourceGroup -n 'contosoCluster' --resource-type Microsoft.Contoso/clusters
```

Then confirm it actually landed in the cluster:

```bash
kubectl get cassandradatacenters -n $extensionName
kubectl get pods -n $extensionName
```

That last check is the real proof. An ARM resource reporting `Succeeded` only
means ARM accepted it — Part 1 showed a resource can report `Succeeded` while
the in-cluster reconciler never creates anything.

## Files

| File | Purpose |
| --- | --- |
| `env.sh` | Shared variables, sourced by every step |
| `kind-config.yaml` | Kind cluster pinned to v1.21.14 for the v1beta1 CRDs |
| `contoso-body.json` | ARM request body for `Microsoft.Contoso/clusters` |
