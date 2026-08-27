#!/usr/bin/env bash
# Idempotent re-patch of the Kind kube-apiserver for Azure RBAC (guard webhook).
#
# Safe to run repeatedly. If the manifest already has every flag, mount and
# volume, nothing is written and the apiserver is not restarted.
#
# Run AFTER `az connectedk8s enable-features ... --features azure-rbac`.
#
#   source 3aPt2/env.sh && ./3aPt2/repatch-apiserver.sh

set -euo pipefail

NODE="${nodeName:-arc-aad-cluster-control-plane}"
MANIFEST=/etc/kubernetes/manifests/kube-apiserver.yaml
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The admin client certificate bypasses the guard webhook, so this keeps working
# even while your Entra ID identity is being denied through the proxy.
kc() { kubectl --context "${kubeContext:-kind-arc-aad-cluster}" "$@"; }

echo "==> Node: $NODE"

if ! kc get --raw /healthz >/dev/null 2>&1; then
  echo "kubectl cannot reach the apiserver."
  echo "Restore the unpatched manifest first, then rerun:"
  echo "  docker exec $NODE cp /root/kube-apiserver.yaml.bak $MANIFEST"
  exit 1
fi

echo "==> Extracting guard webhook manifests"
kc get secret azure-arc-guard-manifests -n kube-system \
  -o jsonpath='{.data.guard-authn-webhook\.yaml}' | base64 -d > "$WORK/guard-authn-webhook.yaml"
kc get secret azure-arc-guard-manifests -n kube-system \
  -o jsonpath='{.data.guard-authz-webhook\.yaml}' | base64 -d > "$WORK/guard-authz-webhook.yaml"

test -s "$WORK/guard-authn-webhook.yaml" || { echo "authn webhook empty - is azure-rbac enabled?"; exit 1; }
test -s "$WORK/guard-authz-webhook.yaml" || { echo "authz webhook empty - is azure-rbac enabled?"; exit 1; }

echo "==> Writing /etc/guard on $NODE"
docker exec "$NODE" mkdir -p /etc/guard
docker cp "$WORK/guard-authn-webhook.yaml" "$NODE":/etc/guard/guard-authn-webhook.yaml
docker cp "$WORK/guard-authz-webhook.yaml" "$NODE":/etc/guard/guard-authz-webhook.yaml

# The apiserver mounts /etc/guard with hostPath type: Directory. If it is absent
# the kubelet never starts the static pod and the cluster becomes unreachable.
docker exec "$NODE" test -s /etc/guard/guard-authn-webhook.yaml
docker exec "$NODE" test -s /etc/guard/guard-authz-webhook.yaml
docker exec "$NODE" ls -l /etc/guard

echo "==> Reading current manifest"
docker cp "$NODE":"$MANIFEST" "$WORK/kube-apiserver.yaml"

RESULT=$(python3 - "$WORK/kube-apiserver.yaml" "$WORK/kube-apiserver.patched.yaml" <<'PY'
import sys, yaml

src, dst = sys.argv[1], sys.argv[2]

FLAGS = {
    "--authentication-token-webhook-config-file": "/etc/guard/guard-authn-webhook.yaml",
    "--authentication-token-webhook-cache-ttl": "5m0s",
    "--authentication-token-webhook-version": "v1",
    "--authorization-webhook-config-file": "/etc/guard/guard-authz-webhook.yaml",
    "--authorization-webhook-cache-authorized-ttl": "5m0s",
    "--authorization-webhook-version": "v1",
}

with open(src) as f:
    pod = yaml.safe_load(f)

c = pod["spec"]["containers"][0]
cmd = c.setdefault("command", [])
changed = False

existing = {}
for i, arg in enumerate(cmd):
    if arg.startswith("--") and "=" in arg:
        existing.setdefault(arg.split("=", 1)[0], i)

for flag, value in FLAGS.items():
    want = f"{flag}={value}"
    if flag in existing:
        if cmd[existing[flag]] != want:
            cmd[existing[flag]] = want
            changed = True
    else:
        cmd.append(want)
        changed = True

# Edit the existing --authorization-mode in place; a duplicate flag is resolved
# by last-value-wins in pflag, which works but hides the mistake.
i = existing.get("--authorization-mode")
if i is None:
    cmd.append("--authorization-mode=Node,RBAC,Webhook")
    changed = True
else:
    modes = cmd[i].split("=", 1)[1].split(",")
    if "Webhook" not in modes:
        modes.append("Webhook")
        cmd[i] = "--authorization-mode=" + ",".join(modes)
        changed = True

mounts = c.setdefault("volumeMounts", [])
if not any(m.get("name") == "azure-rbac" for m in mounts):
    mounts.append({"mountPath": "/etc/guard", "name": "azure-rbac", "readOnly": True})
    changed = True

volumes = pod["spec"].setdefault("volumes", [])
if not any(v.get("name") == "azure-rbac" for v in volumes):
    volumes.append({
        "hostPath": {"path": "/etc/guard", "type": "Directory"},
        "name": "azure-rbac",
    })
    changed = True

with open(dst, "w") as f:
    yaml.safe_dump(pod, f, sort_keys=False, default_flow_style=False)

# Re-parse what we are about to install; a parse error takes the cluster down.
with open(dst) as f:
    yaml.safe_load(f)

print("CHANGED" if changed else "UNCHANGED")
PY
)

if ! grep -q -- '--authorization-webhook-config-file' "$WORK/kube-apiserver.patched.yaml"; then
  echo "patched manifest is missing the authz webhook flag - refusing to install"
  exit 1
fi

if [ "$RESULT" = "UNCHANGED" ]; then
  echo "==> Manifest already patched, nothing to do"
else
  echo "==> Backing up"
  docker exec "$NODE" sh -c "test -f /root/kube-apiserver.yaml.bak || cp $MANIFEST /root/kube-apiserver.yaml.bak"
  docker exec "$NODE" cp "$MANIFEST" /root/kube-apiserver.yaml.bak.last

  echo "==> Installing patched manifest"
  # /tmp inside a Kind node is a tmpfs mounted after start, so docker cp there
  # writes underneath the mount. Stage in /root and rename instead.
  docker cp "$WORK/kube-apiserver.patched.yaml" "$NODE":/root/kube-apiserver.yaml.new
  docker exec "$NODE" mv /root/kube-apiserver.yaml.new "$MANIFEST"

  echo "==> Waiting for the apiserver to come back"
  # The kubelet needs a moment to notice the new manifest; polling immediately
  # would succeed against the old apiserver that is about to be torn down.
  sleep 15
  for _ in $(seq 1 60); do
    if kc get --raw /healthz >/dev/null 2>&1; then
      break
    fi
    sleep 5
  done

  if ! kc get --raw /healthz >/dev/null 2>&1; then
    echo "apiserver did not recover. Diagnose with:"
    echo "  docker exec $NODE crictl ps -a --name kube-apiserver"
    echo "  docker exec $NODE journalctl -u kubelet -n 30 --no-pager | grep -i manifest"
    echo "Roll back with:"
    echo "  docker exec $NODE cp /root/kube-apiserver.yaml.bak.last $MANIFEST"
    exit 1
  fi
fi

echo "==> Effective flags"
kc get pod "kube-apiserver-$NODE" -n kube-system \
  -o jsonpath='{range .spec.containers[0].command[*]}{@}{"\n"}{end}' \
  | grep -E 'authorization-mode|webhook'
