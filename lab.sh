#!/usr/bin/env bash
# NetBird failover lab. See README.md.
set -euo pipefail
cd "$(dirname "$0")"
C="docker compose"
URL=http://netbird.localhost:18080

rnd()   { openssl rand -base64 32; }
alnum() { openssl rand -hex 16; }
setenv(){ if grep -q "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi; }
api()   { local m=$1 p=$2; shift 2; curl -fsS -X "$m" -H "Authorization: Token $NB_PAT" -H 'Content-Type: application/json' "$URL/api$p" ${1:+--data "$1"}; }
wait_for() { local what=$1 n=$2; shift 2; for _ in $(seq 1 "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; echo "timeout: $what" >&2; return 1; }

init() {
  [[ -f .env ]] && return 0
  umask 077
  local pg relay; pg=$(alnum); relay=$(alnum)
  printf 'POSTGRES_PASSWORD=%s\nRELAY_SECRET=%s\nADMIN_EMAIL=admin@lab.local\nADMIN_PASSWORD=%sAa1!\nNB_PAT=\nROUTER_KEY=\nCLIENT_KEY=\n' "$pg" "$relay" "$(alnum)" > .env
  dsn() { echo "host=postgres port=5432 user=netbird password=$pg dbname=$1 sslmode=disable"; }
  # Both management servers use this same file: same database, same encryption keys.
  cat > config/server.yaml <<YAML
server:
  listenAddress: ":80"
  exposedAddress: "$URL"
  healthcheckAddress: ":9000"
  metricsPort: 9090
  logLevel: "info"
  logFile: "console"
  authSecret: "$(rnd)"
  dataDir: "/var/lib/netbird"
  disableAnonymousMetrics: true
  stuns:
    - { uri: "stun:relay-1:3478", proto: "udp" }
    - { uri: "stun:relay-2:3478", proto: "udp" }
  relays:
    addresses: ["rel://relay-1:33080", "rel://relay-2:33080"]
    secret: "$relay"
    credentialsTTL: "24h"
  auth:
    issuer: "$URL/oauth2"
    signKeyRefreshEnabled: true
    sessionCookieEncryptionKey: "$(rnd)"
    dashboardRedirectURIs: ["$URL/nb-auth", "$URL/nb-silent-auth"]
    cliRedirectURIs: ["http://localhost:53000/"]
  store:         { engine: "postgres", dsn: "$(dsn netbird)", encryptionKey: "$(rnd)" }
  activityStore: { engine: "postgres", dsn: "$(dsn netbird_events)" }
  authStore:     { engine: "postgres", dsn: "$(dsn netbird_idp)" }
YAML
}

bootstrap() {
  . ./.env
  if [[ -z "$NB_PAT" ]]; then
    NB_PAT=$(jq -n --arg e "$ADMIN_EMAIL" --arg p "$ADMIN_PASSWORD" '{email:$e,name:"Lab Admin",password:$p,create_pat:true,pat_expire_in:30}' \
      | curl -fsS -X POST -H 'Content-Type: application/json' --data @- "$URL/api/setup" | jq -r .personal_access_token)
    [[ "$NB_PAT" == nbp_* ]] || { echo "setup did not return a token" >&2; return 1; }
    setenv NB_PAT "$NB_PAT"
  fi
  if [[ -z "$ROUTER_KEY" ]]; then
    local routers users
    routers=$(api POST /groups '{"name":"routers"}' | jq -r .id)
    users=$(api POST /groups '{"name":"users"}' | jq -r .id)
    key() { api POST /setup-keys "{\"name\":\"$1\",\"type\":\"reusable\",\"expires_in\":86400,\"usage_limit\":0,\"auto_groups\":[\"$2\"]}" | jq -r .key; }
    setenv CLIENT_KEY "$(key users "$users")"
    setenv ROUTER_KEY "$(key routers "$routers")"
  fi
}

peer_id() { api GET /peers | jq -r --arg n "$1" '.[]|select(.name==$n)|.id' | head -1; }
peers_up() { [[ $(api GET /peers | jq '[.[]|select(.connected)]|length') -ge 5 ]]; }

routes() {
  . ./.env
  [[ $(api GET /networks | jq length) -gt 0 ]] && return 0
  local routers users res net n id metric
  routers=$(api GET /groups | jq -r '.[]|select(.name=="routers").id'); users=$(api GET /groups | jq -r '.[]|select(.name=="users").id')
  res=$(api POST /groups '{"name":"office"}' | jq -r .id)
  net=$(api POST /networks '{"name":"office"}' | jq -r .id)
  api POST "/networks/$net/resources" "{\"name\":\"office-lan\",\"address\":\"10.201.2.0/24\",\"enabled\":true,\"groups\":[\"$res\"]}" >/dev/null
  metric=0
  for n in router-1 router-2 router-3; do
    metric=$((metric+100)); id=$(peer_id $n)
    # by IP: the current "Networks" feature. One entry per router, lowest metric wins.
    api POST "/networks/$net/routers" "{\"peer\":\"$id\",\"metric\":$metric,\"masquerade\":true,\"enabled\":true}" >/dev/null
    # by name: a classic domain route, as production uses. Same network_id = one HA group.
    api POST /routes "{\"description\":\"via $n\",\"network_id\":\"office-app\",\"enabled\":true,\"peer\":\"$id\",\"domains\":[\"app.office.lab\"],\"metric\":$metric,\"masquerade\":true,\"groups\":[\"$users\"],\"keep_route\":true}" >/dev/null
  done
  pol() { api POST /policies "{\"name\":\"$1\",\"enabled\":true,\"rules\":[{\"name\":\"$1\",\"enabled\":true,\"action\":\"accept\",\"bidirectional\":$4,\"protocol\":\"$5\",\"sources\":[\"$2\"],\"destinations\":[\"$3\"]}]}" >/dev/null; }
  pol "users to office" "$users" "$res" false all
  pol "users reach routers" "$users" "$routers" true icmp
  for id in $(api GET /policies | jq -r '.[]|select(.name=="Default").id'); do api DELETE "/policies/$id" >/dev/null; done
}

up() {
  init
  $C up -d --quiet-pull lb dashboard postgres mgmt-1 relay-1 relay-2 target
  wait_for "management" 90 curl -fsS "$URL/api/instance"
  bootstrap
  $C up -d
  . ./.env
  wait_for "5 connected peers" 90 peers_up
  routes
  echo "Lab is up. Dashboard: $URL  (login is in .env: ADMIN_EMAIL / ADMIN_PASSWORD)"
}

status() {
  . ./.env
  $C ps -a --format 'table {{.Service}}\t{{.Status}}'
  echo; api GET /peers 2>/dev/null | jq -r '.[]|"\(.name)\tconnected=\(.connected)\t\(.ip)"' || echo "management is not answering"
  for p in direct relayed; do echo "client-$p goes via: $($C logs --no-log-prefix --tail 2 probe-$p | jq -r '"\(.kind)=\(.via)"' | tr '\n' ' ')"; done
}

BREAKABLE="router-1 router-2 router-3 relay-1 relay-2 mgmt-1"
cut() {  # pull the network cable: nothing is closed cleanly, like a power loss
  local n net
  for n in "$@"; do
    [[ " $BREAKABLE " == *" $n "* ]] || { echo "can break: $BREAKABLE, or server1" >&2; return 1; }
    for net in $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "nb-ha-lab-$n-1"); do
      docker network disconnect "$net" "nb-ha-lab-$n-1"
    done
    echo "$n is cut off"
  done
}
heal() {  # recreate whatever is stopped, paused or cut off; peer identities live in volumes
  local n bad=()
  for n in $BREAKABLE; do
    [[ $(docker inspect -f '{{.State.Status}} {{len .NetworkSettings.Networks}}' "nb-ha-lab-$n-1" 2>/dev/null) =~ ^running\ [1-9] ]] || bad+=("$n")
  done
  $C --profile standby stop mgmt-2 >/dev/null 2>&1 || true
  if ((${#bad[@]})); then
    # management first: routers and clients need it to log in
    if [[ " ${bad[*]} " == *" mgmt-1 "* ]]; then
      $C up -d --force-recreate --no-deps mgmt-1 >/dev/null 2>&1; sleep 3
    fi
    wait_for "management" 60 curl -fsS "$URL/api/instance"
    for n in "${bad[@]}"; do [[ $n == mgmt-1 ]] || $C up -d --force-recreate --no-deps "$n" >/dev/null 2>&1; done
    echo "healed: ${bad[*]}"
  else echo "nothing was broken"; fi
}
watch_route() {  # one line whenever a client's route changes
  echo "Watching both clients (Ctrl-C to stop)"
  for p in direct relayed; do
    docker logs -f --tail 8 "nb-ha-lab-probe-$p-1" 2>&1 | jq --unbuffered -rn --arg c "$p" '
      foreach (inputs|select(.kind=="ip")) as $r ({}; {prev:.now, now:(if ($r.via|startswith("FAIL")) then "NO ACCESS" else $r.via end), t:$r.t};
      select(.prev!=.now) | "\(.t|floor|localtime|strftime("%H:%M:%S"))  client-\($c)\t-> \(.now)")' &
  done
  trap 'kill 0' INT TERM; wait
}

case "${1:-}" in
  break) shift; if [[ "${1:-}" == server1 ]]; then cut mgmt-1 relay-1 router-1; else cut "${@:?which one? e.g. router-1}"; fi ;;
  heal) heal ;;
  standby) $C --profile standby up -d --no-deps mgmt-2 ;;
  watch) watch_route ;;
  up) up ;; status) status ;;
  test) shift; python3 failover.py "$@" ;;
  down) $C --profile standby down --remove-orphans ;;
  destroy) $C --profile standby down -v --remove-orphans; rm -f .env config/server.yaml ;;
  *) echo "usage: ./lab.sh up | status | watch | break <router-1|relay-1|mgmt-1|server1...> | heal | standby | test [scenario...] | down (keep data) | destroy (wipe the lab)"; exit 1 ;;
esac
