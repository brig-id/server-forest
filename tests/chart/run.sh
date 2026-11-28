#!/usr/bin/env bash
# The chart, installed for real: a cluster on this machine (kind), a
# PostgreSQL in it, the image built from this repository.
#
#   tests/chart/run.sh [image]        default: brigid/forest:dev
#
# What it checks: the chart refuses what cannot work; an installation
# initialises the database and brings two nodes to ready; the server answers
# through the Service under its public name; an update runs the
# initialisation again and replaces the nodes; a node lost comes back; the
# optional objects are ones the cluster accepts.
#
# It needs kind, kubectl, helm and docker, as a GitHub runner has them.
set -euo pipefail

IMAGE="${1:-brigid/forest:dev}"
CLUSTER="${CLUSTER:-forest-chart}"
DOMAIN=forest.test
HERE="$(cd "$(dirname "$0")" && pwd)"
CHART="$HERE/../../chart"

step() { printf '\n── %s\n' "$*"; }
die() { echo "✗ $*" >&2; exit 1; }

cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then
    echo "── what the cluster says"
    kubectl get pods,jobs -o wide 2>/dev/null || true
    kubectl describe pods -l app.kubernetes.io/name=forest 2>/dev/null | tail -n 40 || true
    kubectl logs -l app.kubernetes.io/name=forest --all-containers --tail=40 2>/dev/null || true
  fi
  [ -n "${forward:-}" ] && kill "$forward" 2>/dev/null || true
  [ "${KEEP_CLUSTER:-}" = 1 ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  exit "$status"
}
trap cleanup EXIT

values=(
  --set "domain=$DOMAIN"
  --set "image.repository=${IMAGE%:*}" --set "image.tag=${IMAGE##*:}"
  --set secrets.masterKey.name=forest-key
  --set secrets.databaseUrlNode.name=forest-database
  --set secrets.databaseUrlOwner.name=forest-database
  # The test's database is in the cluster, without a certificate.
  --set database.allowUnverified=true
)

step "The chart is well formed, and refuses what cannot work"
helm lint "$CHART" "${values[@]}"
helm template forest "$CHART" "${values[@]}" > /dev/null
refuses() {
  local why="$1"; shift
  if helm template forest "$CHART" "${values[@]}" "$@" > /dev/null 2> refused.txt; then
    die "the chart accepted $*"
  fi
  grep -q "$why" refused.txt || { cat refused.txt; die "refused $* for another reason than \"$why\""; }
}
refuses "domain is required" --set domain=
refuses "replicas must be 2 or more" --set replicas=1
refuses "secrets.masterKey.name is required" --set secrets.masterKey.name=
refuses "secrets.databaseUrlOwner.name is required" --set secrets.databaseUrlOwner.name=
refuses "networkPolicy.databaseCidr is required" --set networkPolicy.enabled=true
rm -f refused.txt

step "Packaged as a release does it, its image is the release's"
package="$(mktemp -d)"
helm package "$CHART" --version 9.9.9 --app-version 9.9.9 --destination "$package" > /dev/null
helm template forest "$package/forest-9.9.9.tgz" --set domain="$DOMAIN" \
  --set secrets.masterKey.name=k --set secrets.databaseUrlNode.name=d --set secrets.databaseUrlOwner.name=d \
  | grep -q 'image: "ghcr.io/brig-id/forest:v9.9.9"' || die "the packaged chart does not name the release's image"
rm -rf "$package"

step "A cluster, the image, a database"
kind create cluster --name "$CLUSTER" --wait 120s
kind load docker-image "$IMAGE" --name "$CLUSTER"
kubectl apply -f "$HERE/postgres.yaml"
kubectl rollout status deployment/postgres --timeout=180s

step "The secrets a company would bring"
kubectl create secret generic forest-key --from-literal=master_key="$(openssl rand -hex 32)"
kubectl create secret generic forest-database \
  --from-literal=database_url_owner="postgres://forest_owner:owner-password-of-the-test@postgres:5432/forest?sslmode=disable" \
  --from-literal=database_url_node="postgres://forest_node:node-password-of-the-test@postgres:5432/forest?sslmode=disable"

step "Install: the initialisation, then two nodes ready"
helm install forest "$CHART" "${values[@]}" --wait --timeout 5m
[ "$(kubectl get deployment forest -o jsonpath='{.status.readyReplicas}')" = 2 ] || die "two nodes are not ready"
# A node holds the nodes' address of the database and not the owner's.
node_files="$(kubectl get deployment forest -o jsonpath='{.spec.template.spec.volumes[0].projected.sources[*].secret.items[*].key}')"
[ "$node_files" = "master_key database_url_node" ] || die "a node mounts: $node_files"

step "The server answers through the Service, under its public name"
kubectl port-forward service/forest 18080:80 > /dev/null 2>&1 &
forward=$!
for _ in $(seq 1 30); do
  curl -fsS -o /dev/null http://127.0.0.1:18080/ready 2>/dev/null && break
  sleep 1
done
curl -fsS http://127.0.0.1:18080/ready > /dev/null
issuer="$(curl -fsS http://127.0.0.1:18080/.well-known/openid-configuration | jq -r .issuer)"
[ "$issuer" = "https://$DOMAIN" ] || die "the issuer is $issuer"
edition="$(curl -fsS -H "Origin: https://$DOMAIN" http://127.0.0.1:18080/auth/server | jq -r .edition)"
[ "$edition" = forest ] || die "the edition is $edition"
kill "$forward"; forward=

step "The command line, in a node: the link that creates the first account"
kubectl exec deployment/forest -- /forest admin link | grep -q "https://$DOMAIN/setup/#link=" \
  || die "no setup link"

step "Update: the initialisation runs again, the nodes are replaced one by one"
before="$(kubectl get pods -l app.kubernetes.io/name=forest,app.kubernetes.io/component!=init -o jsonpath='{.items[*].metadata.name}')"
helm upgrade forest "$CHART" "${values[@]}" --set podAnnotations.updated=once --wait --timeout 5m
[ "$(kubectl get deployment forest -o jsonpath='{.status.readyReplicas}')" = 2 ] || die "two nodes are not ready after the update"
# An old node finishes its requests before it goes (its grace period): it
# is replaced when it is gone, not when the update returns.
for pod in $before; do
  kubectl wait --for=delete "pod/$pod" --timeout=120s > /dev/null \
    || die "the node $pod was not replaced"
done
[ "$(kubectl get deployment forest -o jsonpath='{.status.readyReplicas}')" = 2 ] || die "two nodes are not ready once the old ones are gone"
[ "$(helm history forest -o json | jq 'length')" = 2 ] || die "the update is not the second revision"

step "A node lost comes back"
kubectl delete pod "$(kubectl get pods -l app.kubernetes.io/name=forest,app.kubernetes.io/component!=init -o jsonpath='{.items[0].metadata.name}')"
kubectl rollout status deployment/forest --timeout=180s
[ "$(kubectl get deployment forest -o jsonpath='{.status.readyReplicas}')" = 2 ] || die "the lost node did not come back"

step "The optional objects are ones the cluster accepts"
helm template forest "$CHART" "${values[@]}" \
  --set ingress.enabled=true --set ingress.className=nginx --set ingress.tlsSecretName=forest-tls \
  --set networkPolicy.enabled=true --set networkPolicy.databaseCidr=10.0.12.0/24 \
  | kubectl apply --dry-run=server -f - > /dev/null
# The ServiceMonitor is the Prometheus operator's: rendered, not applied here.
helm template forest "$CHART" "${values[@]}" --set metrics.serviceMonitor.enabled=true \
  | grep -q '^kind: ServiceMonitor$' || die "no ServiceMonitor rendered"

echo
echo "✓ the chart installs, updates and heals forest"
