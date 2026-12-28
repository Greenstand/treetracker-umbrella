#!/usr/bin/env bash
#
# up.sh — set up the whole Greenstand capture→verify backend on a k8s cluster. PURE / portable:
# no host-tool installs and no proxy fiddling (that's prepare.sh, run once on your local machine).
# Idempotent + readiness-gated: re-running repairs/continues rather than duplicating.
#
# Env (same script for local dev and cloud CI e2e):
#   ENV=local (default) — k3d on this machine; images via `k3d image import`
#   ENV=ci               — existing kube-context (KUBE_CONTEXT); stops at the Helmfile step for now
#
# Usage:
#   ./k3s/up.sh                 # all steps
#   ./k3s/up.sh services        # one step (cluster|platform|migrate|admin_client_image|services|consumer)
#
set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────
ENV="${ENV:-local}"
CLUSTER="${CLUSTER:-greenstand}"
CONTEXT="${KUBE_CONTEXT:-k3d-$CLUSTER}"
IMAGE_REGISTRY="${IMAGE_REGISTRY:-}"          # ci: registry to push to; empty ⇒ k3d image import
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
K3S_DIR="$ROOT/k3s"
NEXTGEN="$ROOT/treetracker-database-nextgen"
ADMIN_CLIENT="$ROOT/treetracker-admin-client"
ADMIN_CLIENT_PORT="${ADMIN_CLIENT_PORT:-3001}"   # host port-forward → admin-client pod (ADMIN_URL for the e2e)

export PATH="/opt/homebrew/bin:$PATH"
export NO_PROXY="0.0.0.0,127.0.0.1,localhost,::1,.svc,.cluster.local"
export no_proxy="$NO_PROXY"
command -v psql >/dev/null 2>&1 || PATH="$(brew --prefix libpq 2>/dev/null)/bin:$PATH"
if ! command -v node >/dev/null 2>&1; then
  for d in "$HOME"/.nvm/versions/node/*/bin; do [ -x "$d/node" ] && PATH="$d:$PATH" && break; done
fi

# ── Helpers ─────────────────────────────────────────────────────────────────
c_grn=$'\033[32m'; c_red=$'\033[31m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
log()  { echo "${c_grn}▶${c_off} $*"; }
info() { echo "${c_dim}  $*${c_off}"; }
die()  { echo "${c_red}✖ $*${c_off}" >&2; exit 1; }

k()      { kubectl --context "$CONTEXT" "$@"; }
pg_pod() { k -n data get pod -l app=postgres -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }

ensure_image() {   # pull on host (retry transient EOF) if absent, then load into cluster
  local img="$1" i
  if ! docker image inspect "$img" >/dev/null 2>&1; then
    for i in $(seq 1 10); do
      docker pull "$img" >/dev/null 2>&1 && break
      [ "$i" = 10 ] && die "docker pull $img failed — run ./k3s/prepare.sh (proxy)"
      info "pull $img: retry $i"; sleep 5
    done
  fi
  load_image "$img"
}
load_image() {
  local img="$1"
  if [ -n "$IMAGE_REGISTRY" ]; then
    docker tag "$img" "$IMAGE_REGISTRY/$img"; docker push "$IMAGE_REGISTRY/$img" >/dev/null
  else
    k3d image import "$img" -c "$CLUSTER" >/dev/null 2>&1 || die "k3d image import $img failed"
  fi
}
wait_pg_ready() {
  local pod i; pod="$(pg_pod)"; [ -n "$pod" ] || die "no postgres pod"
  for i in $(seq 1 60); do
    k -n data exec "$pod" -- pg_isready -U postgres -d treetracker >/dev/null 2>&1 && return 0; sleep 2
  done; die "postgres never ready"
}
psql_admin() { k -n data exec -i "$(pg_pod)" -- psql -U postgres "$@"; }

PF_PID=""
start_pf() {
  pkill -f "port-forward svc/postgres" 2>/dev/null || true; sleep 1
  k -n data port-forward svc/postgres 5432:5432 >/tmp/up-pf.log 2>&1 & PF_PID=$!
  local i; for i in $(seq 1 30); do
    PGPASSWORD=postgres psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc 'select 1' >/dev/null 2>&1 && return 0; sleep 1
  done; die "port-forward to postgres never came up"
}
stop_pf() { [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null || true; PF_PID=""; }

npm_migrate() {   # $1 = db-migrate project dir with npm "migrate:up"
  ( cd "$1" && { [ -d node_modules ] || npm install --no-audit --no-fund >/dev/null 2>&1; } \
    && npm run migrate:up >/dev/null ) || die "migrate failed in $1"
}

ensure_db_json() {   # $1 = path, $2 = optional schema
  [ -f "$1" ] && return 0
  local schema=""; [ -n "${2:-}" ] && schema=",\"schema\":\"$2\""
  cat > "$1" <<EOF
{"local":{"driver":"pg","host":"127.0.0.1","port":5432,"database":"treetracker","user":"postgres","password":"postgres"$schema}}
EOF
  info "generated $1"
}

# ── Steps ─────────────────────────────────────────────────────────────────
step_preflight() {   # CHECK only — never install/fix (that's prepare.sh)
  command -v docker >/dev/null 2>&1 || die "docker missing — run ./k3s/prepare.sh"
  docker info >/dev/null 2>&1 || die "Docker not running — run ./k3s/prepare.sh"
  command -v kubectl >/dev/null 2>&1 || die "kubectl missing — run ./k3s/prepare.sh"
  command -v node >/dev/null 2>&1 || die "node missing — run ./k3s/prepare.sh"
  command -v psql >/dev/null 2>&1 || die "psql missing — run ./k3s/prepare.sh"
  [ "$ENV" = local ] && { command -v k3d >/dev/null 2>&1 || die "k3d missing — run ./k3s/prepare.sh"; }
  for t in helm helmfile kustomize; do command -v "$t" >/dev/null 2>&1 || die "$t missing"; done
  return 0
}

step_cluster() {
  if [ "$ENV" != local ]; then
    k get nodes >/dev/null 2>&1 || die "context $CONTEXT unreachable"; log "using cluster $CONTEXT"; return 0
  fi
  log "k3d cluster '$CLUSTER'"
  if k3d cluster list 2>/dev/null | grep -q "^$CLUSTER "; then
    k3d cluster start "$CLUSTER" >/dev/null 2>&1 || true
  else
    k3d cluster create "$CLUSTER" --k3s-arg "--disable=traefik@server:*" \
      -p "8088:30080@loadbalancer" -p "8443:30443@loadbalancer" --agents 0   # gateway node ports, see helmfile.yaml.gotmpl
  fi
  kubectl config use-context "$CONTEXT" >/dev/null
  [ "$(kubectl config current-context)" = "$CONTEXT" ] || die "context is not $CONTEXT"
  # k3d writes the kubeconfig server as host.docker.internal, which this machine's
  # fake-IP DNS resolves to a bogus 198.18.x.x address → API unreachable (EOF). The
  # serverlb publishes 6443 on 0.0.0.0, so pin the server to 127.0.0.1 (in the cert SANs).
  if [ "$ENV" = local ]; then
    local srv port
    srv=$(kubectl config view -o jsonpath="{.clusters[?(@.name=='$CONTEXT')].cluster.server}")
    port=${srv##*:}
    case "$srv" in *host.docker.internal*|*0.0.0.0*)
      kubectl config set-cluster "$CONTEXT" --server="https://127.0.0.1:$port" >/dev/null ;;
    esac
  fi
  # A freshly-created cluster's API server (and its OpenAPI aggregation, used by
  # `kubectl apply` client-side validation) lags a few seconds → "failed to download
  # openapi … EOF". Gate on readiness before anything applies.
  local i
  for i in $(seq 1 60); do
    [ "$(k get --raw=/readyz 2>/dev/null)" = "ok" ] && k get --raw=/openapi/v2 >/dev/null 2>&1 \
      && k get nodes 2>/dev/null | grep -q ' Ready' && break
    sleep 2
  done
  k get nodes 2>/dev/null | grep -q ' Ready' || die "cluster API/node never became ready"
}

step_migrate() {
  log "db-migrate (treetracker, data_pipeline, field_data, treetracker-api)"
  start_pf
  # git-ignored local DB config of the two service repos (field-data: schema field_data)
  ensure_db_json "$ROOT/treetracker-field-data/database/database.json" field_data
  ensure_db_json "$ROOT/treetracker-api/database.json"
  local DBM="$NEXTGEN/treetracker/node_modules/.bin/db-migrate"
  npm_migrate "$NEXTGEN/treetracker"       # public schema (+ field_data/data_pipeline/keycloak schemas)
  npm_migrate "$NEXTGEN/data_pipeline"     # bulk_tree_upload
  ( cd "$ROOT/treetracker-field-data/database" && "$DBM" up -e local >/dev/null ) \
    || die "field_data migrate failed"
  # treetracker-api owns grower_account/capture/tree/... in a `treetracker` schema.
  # DB default search_path=treetracker,public so uuid_generate_v4/PostGIS stay reachable.
  PGPASSWORD=postgres psql -h 127.0.0.1 -p 5432 -U postgres -d treetracker -v ON_ERROR_STOP=1 >/dev/null <<'SQL' || die "treetracker schema setup failed"
CREATE SCHEMA IF NOT EXISTS treetracker;
ALTER DATABASE treetracker SET search_path TO treetracker, public;
SQL
  ( cd "$ROOT/treetracker-api" && "$DBM" up -e local --migrations-dir database/migrations/ >/dev/null ) \
    || die "treetracker-api migrate failed"
  stop_pf
  info "public.trees + field_data.* + data_pipeline.bulk_tree_upload + treetracker.grower_account/capture/tree ready"
}

step_consumer() {
  log "bulk-pack-consumer (SQS → data_pipeline.bulk_tree_upload)"
  docker build -t bulk-pack-consumer:local "$ROOT/bulk-pack-consumer" >/tmp/up-bpc-build.log 2>&1 \
    || die "consumer image build failed (see /tmp/up-bpc-build.log)"
  load_image "bulk-pack-consumer:local"
  # Secrets created imperatively (real AWS creds never land in git): DB + SQS URL literals,
  # AWS creds from the local `greenstand` CLI profile.
  local akid asec
  akid=$(aws configure get aws_access_key_id --profile "${AWS_PROFILE:-greenstand}" 2>/dev/null)
  asec=$(aws configure get aws_secret_access_key --profile "${AWS_PROFILE:-greenstand}" 2>/dev/null)
  [ -n "$akid" ] && [ -n "$asec" ] || die "no AWS creds for profile '${AWS_PROFILE:-greenstand}' (aws configure --profile greenstand)"
  k -n bulk-pack-services create secret generic bulk-pack-database-connection \
    --from-literal=db='postgresql://postgres:postgres@postgres.data.svc.cluster.local:5432/data_pipeline' \
    --dry-run=client -o yaml | k apply -f - >/dev/null
  k -n bulk-pack-services create secret generic sqs-url \
    --from-literal=sqsUrl="${SQS_QUEUE_URL:-https://sqs.eu-central-1.amazonaws.com/053061259712/treetracker-local-queue}" \
    --dry-run=client -o yaml | k apply -f - >/dev/null
  k -n bulk-pack-services create secret generic aws-key-id --from-literal=accessKeyId="$akid" \
    --dry-run=client -o yaml | k apply -f - >/dev/null
  k -n bulk-pack-services create secret generic aws-key --from-literal=secretAccessKey="$asec" \
    --dry-run=client -o yaml | k apply -f - >/dev/null
  k apply -k "$ROOT/bulk-pack-consumer/deployment/overlays/local" >/dev/null
  k -n bulk-pack-services rollout status deploy/bulk-pack-consumer --timeout=180s
}
step_keycloak()       { info "SKIPPED: admin stack uses the legacy user system — no Keycloak needed"; }

step_admin_client_image() {   # the only service without a public image
  log "treetracker-admin-client image"
  docker build -t treetracker-admin-client:local -f "$ADMIN_CLIENT/deployment/local/Dockerfile" "$ADMIN_CLIENT" \
    >/tmp/up-adminclient-build.log 2>&1 || die "admin-client image build failed (see /tmp/up-adminclient-build.log)"
  load_image "treetracker-admin-client:local"
}

step_helmfile() {   # $1 = tier label in helmfile.yaml.gotmpl: platform | service
  [ "$ENV" = local ] || die "helmfile deploys to the local cluster only (ENV=$ENV)"
  log "helmfile: $1 releases"
  ( cd "$ROOT" && helmfile -e local apply -l "tier=$1" --skip-diff-on-install ) || die "helmfile apply failed (tier=$1)"
}

# The gateway (Emissary via the k3d loadbalancer) is the single entry: http://localhost:8088.
# No port-forward — routing is by the shipped Mappings (/api/admin/, /images/, …) + admin-client `/`.
GATEWAY_URL="${GATEWAY_URL:-http://localhost:8088}"
check_gateway() {
  local i code
  for i in $(seq 1 30); do
    code=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "$GATEWAY_URL/" 2>/dev/null || true)
    [ "$code" = 200 ] && break; sleep 2
  done
  [ "$code" = 200 ] || die "gateway not serving admin-client at $GATEWAY_URL (code=$code)"
  code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' -X POST "$GATEWAY_URL/api/admin/auth/login" \
    -H 'Content-Type: application/json' -d "{\"userName\":\"${ADMIN_USER:-test}\",\"password\":\"${ADMIN_PASSWORD:-ieVyaGqyMX}\"}" 2>/dev/null || true)
  [ "$code" = 200 ] || die "gateway → admin-api login route not working ($GATEWAY_URL/api/admin/auth/login = $code)"
  info "ADMIN_URL=$GATEWAY_URL  (login: ${ADMIN_USER:-test} / ${ADMIN_PASSWORD:-ieVyaGqyMX}) — via Ambassador"
}

# Seed the legacy admin_user for the /verify login (username/password + HMAC-SHA512(pw,salt)).
seed_admin_user() {
  local user="${ADMIN_USER:-test}" pass="${ADMIN_PASSWORD:-ieVyaGqyMX}" salt hash POD
  salt=$(node -e "console.log(require('crypto').randomBytes(16).toString('hex'))")
  hash=$(node -e "console.log(require('crypto').createHmac('sha512','$salt').update('$pass').digest('hex'))")
  POD=$(k -n data get pod -l app=postgres -o jsonpath='{.items[0].metadata.name}')
  k -n data exec -i "$POD" -- psql -U postgres -d treetracker >/dev/null <<SQL || die "admin user seed failed"
BEGIN;
DELETE FROM admin_user_role WHERE admin_user_id IN (SELECT id FROM admin_user WHERE user_name='$user');
DELETE FROM admin_user WHERE user_name='$user';
DELETE FROM admin_role WHERE role_name='Local Super';
WITH r AS (
  INSERT INTO admin_role (role_name,description,policy,active,created_at)
  VALUES ('Local Super','local e2e super admin',
    '{"policies":[{"name":"super_permission"},{"name":"list_tree"},{"name":"approve_tree"},{"name":"list_user"},{"name":"manager_user"}]}'::json,
    true, now()) RETURNING id
), u AS (
  INSERT INTO admin_user (user_name,password_hash,salt,email,active,enabled,created_at)
  VALUES ('$user','$hash','$salt','$user@greenstand.org', true, true, now()) RETURNING id
)
INSERT INTO admin_user_role (role_id, admin_user_id, active) SELECT r.id, u.id, true FROM r, u;
COMMIT;
SQL
  info "seeded admin user '$user' (super role)"
}

run_all() {
  step_cluster
  step_helmfile platform           # gateway, PostgreSQL, RabbitMQ
  step_migrate; seed_admin_user    # on the host, between the database and the services
  step_admin_client_image
  step_helmfile service            # the 7 services, versions from versions/dev.yaml
  if [ "$ENV" = local ]; then check_gateway; fi
  log "done — full capture→verify backend up on $CONTEXT (gateway: $GATEWAY_URL)"
}

trap stop_pf EXIT
step_preflight
case "${1:-all}" in
  all) run_all ;;
  platform) step_helmfile platform ;;
  services) step_helmfile service ;;
  cluster|migrate|consumer|keycloak|admin_client_image) "step_${1}" ;;
  *)   die "unknown step '${1}'. steps: cluster platform migrate admin_client_image services consumer keycloak (or 'all')" ;;
esac
