#!/bin/bash
set -e
cd "$(dirname "$0")/.."
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/fe89258d-f9e5-4099-91a0-27fb076ef6c4/resourceGroups/arc-rg/providers/Microsoft.AzureArcData/dataControllers/arc-dc?api-version=2023-01-15-preview" \
  --body @custom/dc-body.json
