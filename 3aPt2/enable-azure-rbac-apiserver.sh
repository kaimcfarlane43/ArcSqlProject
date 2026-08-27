#!/usr/bin/env bash
# Patches the Kind kube-apiserver for Azure RBAC (guard webhook).
#
# Run this AFTER `az connectedk8s enable-features ... --features azure-rbac`,
# because the azure-arc-guard-manifests secret does not exist until then.
#
# Kind runs kube-apiserver as a static pod and has no reconciler on the
# apiserver spec, so the manifest must be edited on the node directly.
#
#   source 3aPt2/env.sh && ./3aPt2/enable-azure-rbac-apiserver.sh

set -euo pipefail

NODE="${nodeName:-arc-aad-cluster-control-plane}"

echo "==> Extracting guard webhook manifests from the cluster"
kubectl get secret azure-arc-guard-manifests -n kube-system \
  -o jsonpath='{.data.guard-authn-webhook\.yaml}' | base64 -d > /tmp/guard-authn-webhook.yaml
kubectl get secret azure-arc-guard-manifests -n kube-system \
  -o jsonpath='{.data.guard-authz-webhook\.yaml}' | base64 -d > /tmp/guard-authz-webhook.yaml

test -s /tmp/guard-authn-webhook.yaml || { echo "authn webhook empty - is azure-rbac enabled?"; exit 1; }
test -s /tmp/guard-authz-webhook.yaml || { echo "authz webhook empty - is azure-rbac enabled?"; exit 1; }

echo "==> Copying them into $NODE:/etc/guard"
docker exec "$NODE" mkdir -p /etc/guard
docker cp /tmp/guard-authn-webhook.yaml "$NODE":/etc/guard/guard-authn-webhook.yaml
docker cp /tmp/guard-authz-webhook.yaml "$NODE":/etc/guard/guard-authz-webhook.yaml

# The apiserver mounts /etc/guard with hostPath type: Directory. If it is absent
# the kubelet never starts the static pod and the cluster becomes unreachable.
echo "==> Verifying /etc/guard on the node"
docker exec "$NODE" test -d /etc/guard || { echo "/etc/guard missing on $NODE - do not patch the manifest"; exit 1; }
docker exec "$NODE" test -s /etc/guard/guard-authn-webhook.yaml || { echo "guard-authn-webhook.yaml missing on $NODE"; exit 1; }
docker exec "$NODE" test -s /etc/guard/guard-authz-webhook.yaml || { echo "guard-authz-webhook.yaml missing on $NODE"; exit 1; }
docker exec "$NODE" ls -l /etc/guard

echo "==> Backing up the apiserver manifest"
docker exec "$NODE" cp /etc/kubernetes/manifests/kube-apiserver.yaml /root/kube-apiserver.yaml.bak

cat <<'EOF'

==> Manual edit required.

Open the manifest:

  docker exec -it NODE_NAME vi /etc/kubernetes/manifests/kube-apiserver.yaml

Add under spec.containers[0].command:

    - --authentication-token-webhook-config-file=/etc/guard/guard-authn-webhook.yaml
    - --authentication-token-webhook-cache-ttl=5m0s
    - --authentication-token-webhook-version=v1
    - --authorization-webhook-config-file=/etc/guard/guard-authz-webhook.yaml
    - --authorization-webhook-cache-authorized-ttl=5m0s
    - --authorization-webhook-version=v1

Change the existing --authorization-mode line to:

    - --authorization-mode=Node,RBAC,Webhook

Add under spec.volumes:

  - hostPath:
      path: /etc/guard
      type: Directory
    name: azure-rbac

Add under spec.containers[0].volumeMounts:

  - mountPath: /etc/guard
    name: azure-rbac
    readOnly: true

Saving the file restarts the apiserver automatically (static pod).

Rollback if the apiserver fails to come back:

  docker exec NODE_NAME cp /root/kube-apiserver.yaml.bak /etc/kubernetes/manifests/kube-apiserver.yaml

EOF

echo "NODE_NAME = $NODE"
