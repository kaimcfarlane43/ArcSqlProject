#!/usr/bin/env bash
# Source this before running any step: source customLocationpt2/env.sh

export subscriptionId='fe89258d-f9e5-4099-91a0-27fb076ef6c4'
export resourceGroup='arc-rg'
export location='eastus'

export clusterName='contoso-kind-cluster'
export extensionName='cassandra-ext'
export customLocationName='contoso-custom-location'

# Cassandra operator ServiceAccount, referenced by Microsoft.CustomLocation.ServiceAccount
export serviceAccountName='cassandra-operator'

export connectedClusterId="/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.Kubernetes/connectedClusters/$clusterName"
export extensionId="$connectedClusterId/providers/Microsoft.KubernetesConfiguration/extensions/$extensionName"
export customLocationId="/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.ExtendedLocation/customLocations/$customLocationName"

echo "subscription : $subscriptionId"
echo "resourceGroup: $resourceGroup"
echo "cluster      : $clusterName"
echo "extension    : $extensionName"
echo "customLoc    : $customLocationName"
