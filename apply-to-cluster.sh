#!/usr/bin/env bash
# Push the tag pinned in traefik-image.yaml into the running k3s cluster.
#
# Renovate keeps traefik-image.yaml current. Nothing applies it automatically: the
# cluster's HelmChartConfig lives in a repository with no remote, and no CI of this
# repository can reach the cluster. So this is the manual half, deliberately.
#
#   ./apply-to-cluster.sh            # show what would change
#   ./apply-to-cluster.sh --apply    # edit the file, apply it, wait for the rollout
#
# It edits ONE line of the HelmChartConfig and leaves the other ~250 alone.

set -euo pipefail

HCC="${HCC:-$HOME/code/upgrade_nodes/k3s/ingress/traefik-helmchartconfig-file-provider.yaml}"
NS=kube-system
APPLY=false
[ "${1:-}" = "--apply" ] && APPLY=true

command -v yq >/dev/null || { echo "yq is required"; exit 1; }
command -v kubectl >/dev/null || { echo "kubectl is required"; exit 1; }
[ -f "$HCC" ] || { echo "HelmChartConfig not found: $HCC"; echo "Set HCC=<path> if the repository lives elsewhere."; exit 1; }

want_image=$(yq -r '.image' traefik-image.yaml)
want_tag=${want_image##*:}

# What the file says, and what is actually running. These three can disagree in two
# different ways and each means something different, so report all of them.
file_tag=$(yq -r '.spec.valuesContent' "$HCC" | yq -r '.image.tag // "none"')
live_tag=$(kubectl -n "$NS" get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo "unreachable")
live_tag=${live_tag##*:}

printf 'pinned here : %s\n' "$want_tag"
printf 'in the file : %s   (%s)\n' "$file_tag" "$HCC"
printf 'running now : %s\n' "$live_tag"

if [ "$file_tag" = "$want_tag" ] && [ "$live_tag" = "$want_tag" ]; then
  echo "Nothing to do."
  exit 0
fi

if [ "$APPLY" != true ]; then
  echo
  echo "Dry run. Re-run with --apply to change the file and roll the cluster."
  exit 0
fi

# Only the tag inside the image block, never any other tag: key off the preceding
# `repository: traefik` line so an unrelated `tag:` elsewhere in 250 lines is untouched.
tmp=$(mktemp)
awk -v want="$want_tag" '
  /^      repository: traefik$/ { inimg = 1 }
  inimg && /^      tag: / { sub(/tag: .*/, "tag: \"" want "\""); inimg = 0 }
  { print }
' "$HCC" > "$tmp"

if ! diff -q "$HCC" "$tmp" >/dev/null; then
  diff -u "$HCC" "$tmp" | sed -n '1,20p' || true
  mv "$tmp" "$HCC"
else
  rm -f "$tmp"
  echo "File already carries $want_tag."
fi

new_file_tag=$(yq -r '.spec.valuesContent' "$HCC" | yq -r '.image.tag // "none"')
[ "$new_file_tag" = "$want_tag" ] || { echo "FAIL: the file still says $new_file_tag, not $want_tag. Not applying."; exit 1; }

# Refuse to roll a tag that does not exist, or that is missing an architecture. CI
# checks this on every Renovate PR, but a hand-edited traefik-image.yaml never passes
# through CI, and the failure mode is the ingress crash-looping on four of five nodes.
echo "Checking ${want_image} before applying..."
token=$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/traefik:pull" | jq -r .token)
arches=$(curl -fsS \
  -H "Authorization: Bearer ${token}" \
  -H 'Accept: application/vnd.oci.image.index.v1+json' \
  -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/library/traefik/manifests/${want_tag}" \
  | jq -r '[.manifests[]? | select(.platform.os=="linux")
            | .platform.architecture + (.platform.variant // "")] | unique | join(" ")') || {
  echo "FAIL: traefik:${want_tag} could not be fetched from Docker Hub. Not applying."
  exit 1
}
for need in amd64 arm64v8; do
  case " $arches " in
    *" $need "*) ;;
    *) echo "FAIL: traefik:${want_tag} has no linux/${need} (has: ${arches:-none}). Not applying."; exit 1 ;;
  esac
done
echo "ok: ${arches}"

kubectl apply -f "$HCC"

# The rollout is one replica at a time (maxUnavailable: 1, maxSurge: 0, one pod per
# node), so this takes a few minutes on the Pis. helm-controller has to re-run the
# chart first, so the Deployment does not change the instant apply returns.
echo "Waiting for helm-controller to re-render the chart..."
for _ in $(seq 60); do
  running=$(kubectl -n "$NS" get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  [ "${running##*:}" = "$want_tag" ] && break
  sleep 5
done

kubectl -n "$NS" rollout status deploy/traefik --timeout=10m
kubectl -n "$NS" get pods -l app.kubernetes.io/name=traefik \
  -o custom-columns='NODE:.spec.nodeName,READY:.status.containerStatuses[*].ready,IMAGE:.spec.containers[0].image' --no-headers | sort

echo
echo "Now check the things a version jump breaks quietly:"
echo "  - the vendored fail2ban plugin still loads:"
echo "      kubectl -n $NS logs deploy/traefik | grep -i 'Plugins loaded'"
echo "  - the dashboard still demands basicAuth (expect 401):"
echo "      curl -s -o /dev/null -w '%{http_code}\\n' https://traefik.vanhaarst.net/"
echo "  - MQTT entrypoints still listen on 1883 and 8883."
