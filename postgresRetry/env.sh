#!/usr/bin/env bash
# Retry Arc-enabled PostgreSQL on extension 1.39.0, the last release before the
# July 14, 2025 retirement. Source this before any step:
#   source postgresRetry/env.sh

export subscriptionId='fe89258d-f9e5-4099-91a0-27fb076ef6c4'
export resourceGroup='arc-rg'
export location='eastus'

export clusterName='arc-pg-cluster'
export extensionName='arc-data-services'
export extensionVersion='1.39.0'
export customLocationName='arc-pg-custom-location'
export dcName='arc-pg-dc'
export pgName='arc-postgres'
export namespace='arc-data-services'

export connectedClusterId="/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.Kubernetes/connectedClusters/$clusterName"
export extensionId="$connectedClusterId/providers/Microsoft.KubernetesConfiguration/extensions/$extensionName"
export customLocationId="/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.ExtendedLocation/customLocations/$customLocationName"
export dcId="/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.AzureArcData/dataControllers/$dcName"

echo "cluster   : $clusterName"
echo "extension : $extensionName @ $extensionVersion (auto-upgrade OFF)"
echo "customLoc : $customLocationName"
echo "dc        : $dcName"
