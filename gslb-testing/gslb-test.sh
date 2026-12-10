#!/usr/bin/env bash
#
# Step-by-step GSLB failover test for the APS gateway health check.
#
# Based on the Oct 2021 suite in 2021-10-gslb-test-suite.md. Differences:
#   - one scenario per command, so each can be run and inspected on its own
#   - queries both GSLB nameservers directly (no cache), plus your normal
#     resolver, and records the response code (NOERROR/NXDOMAIN/SERVFAIL/
#     timeout), TTL and answer order instead of `dig +short`
#   - refuses to scale a health-api down while either switchover agent has
#     AUTOMATION_ENABLED=true, because the agents would fail dev over
#   - writes every probe to a TSV log under ./runs
#
# What the GSLB answered for dev (times from the health check failing):
#                                   Oct 2021              Dec 2026
#   happy     (gold up,   dr up)    Gold only             Gold only
#   gold-down (gold down, dr up)    DR only, after 1-29s  DR only, after ~50s
#   dr-down   (gold up,   dr down)  Gold only             Gold only
#   both-down (gold down, dr down)  Oct 10: both IPs;     no answer (queries
#                                   Oct 27: no IPs, 42s   dropped), after ~55s
# both-down is also "DR in maintenance + Gold outage": DR maintenance scales
# DR's health-api to 0. No answer is deliberate: APS-739 changed the GSLB
# fallback from None (all IPs) to Drop Packet in Oct 2021. See README.md.
#
# Usage: gslb-test.sh [-y] <command> [args]
#
#   status                     agents, switchover state, health-apis, one probe
#   probe                      one probe of both sites' /health and all nameservers
#   watch [secs] [interval]    probe repeatedly (default 180s every 2s); prints changes
#   agents off|on              set AUTOMATION_ENABLED on both dev switchover agents
#   scenario <name> [secs]     scale the health-apis for a scenario, then watch
#                              names: happy | gold-down | dr-down | both-down
#                              default secs: 180, dr-down 120, both-down 240
#   restore [secs]             same as `scenario happy`
#   agent-dns [minutes]        what each agent's resolver (cluster DNS) saw
#
#   -y   do not ask for confirmation
#
# Log in first with `oc login https://api.gold.devops.gov.bc.ca:6443 --web`
# and `oc login https://api.golddr.devops.gov.bc.ca:6443 --web`. The script
# finds the contexts those logins wrote by API server URL.
#
# Environment (defaults in brackets):
#   ENV [dev]   dev or prod (test has no GSLB name). Only dev may be
#               changed; read-only commands work for prod too.
#   GOLD_CTX, GOLDDR_CTX
#               kubeconfig contexts to use instead of looking them up
#   SETTLE [45] restore and gold-down stop watching early once the expected
#               end state (all three resolvers agree) has held this many
#               seconds; 0 watches the full time. dr-down (no change
#               expected) and both-down (to see whether the answer changes
#               over time) always watch the full time.
#
# Order for a full run:
#   status -> agents off -> scenario gold-down -> restore -> scenario dr-down
#   -> restore -> scenario both-down -> restore -> agents on
#
# Do not push to dev while a test is running: the dev deploy resets the
# health-api replicas and the agents' AUTOMATION_ENABLED.

set -uo pipefail

ENV="${ENV:-dev}"
if [ "$ENV" = "prod" ]; then HOST="ggw.api.gov.bc.ca"; else HOST="ggw.$ENV.api.gov.bc.ca"; fi
GSLB_NAME="$HOST.glb.gov.bc.ca"
GOLD_IP="142.34.229.4"
GOLDDR_IP="142.34.64.4"
GOLD_SERVER="https://api.gold.devops.gov.bc.ca:6443"
GOLDDR_SERVER="https://api.golddr.devops.gov.bc.ca:6443"
# Found from the kubeconfig by API server URL unless set (see need_contexts).
GOLD_CTX="${GOLD_CTX:-}"
GOLDDR_CTX="${GOLDDR_CTX:-}"
TOOLS_NS="b8840c-tools"
HEALTH_DEPLOY="bcgov-health-api-$ENV-generic-api"
AGENT_DEPLOY="bcgov-switchover-$ENV-generic-api"
STATE_CM="switchover-state-$ENV"

# GSLB authoritative nameservers (NS for glb.gov.bc.ca), queried directly.
# k = 142.34.229.245 (Gold's /24), c = 142.34.94.245.
NAMESERVERS="k=142.34.229.245 c=142.34.94.245 sys=system"

RUN_DIR="$(cd "$(dirname "$0")" && pwd)/runs"
YES=0
SETTLE="${SETTLE:-45}"
case "$SETTLE" in ''|*[!0-9]*) echo "SETTLE must be a whole number of seconds" >&2; exit 1 ;; esac

ts() { date -u +%H:%M:%SZ; }
say() { printf '%s %s\n' "$(ts)" "$*"; }
die() { say "ERROR: $*" >&2; exit 1; }

confirm() {
  [ "$YES" = 1 ] && return 0
  local answer
  read -r -p "$* [y/N] " answer
  case "$answer" in y|Y|yes) return 0 ;; *) say "Cancelled."; exit 1 ;; esac
}

# The kubeconfig context for an API server URL, as `oc login <url>` writes it
# (e.g. b8840c-tools/api-gold-devops-gov-bc-ca:6443/<user>). Prefers a
# context whose namespace is $TOOLS_NS; any context on that cluster works,
# because every oc call passes -n.
context_for_server() {
  oc config view -o jsonpath='{range .clusters[*]}C	{.name}	{.cluster.server}{"\n"}{end}{range .contexts[*]}X	{.name}	{.context.cluster}	{.context.namespace}{"\n"}{end}' 2>/dev/null \
    | awk -F'\t' -v s="$1" -v ns="$TOOLS_NS" '
        $1 == "C" { sub(/\/$/, "", $3); if ($3 == s) c[$2] = 1 }
        $1 == "X" && ($3 in c) { if ($4 == ns && best == "") best = $2; if (any == "") any = $2 }
        END { print (best != "" ? best : any) }'
}

# Find (unless GOLD_CTX/GOLDDR_CTX are set) and check the Gold and Gold DR
# contexts. Needed by every command that uses oc.
need_contexts() {
  local site server var c
  command -v oc >/dev/null || die "oc not found"
  for site in gold golddr; do
    if [ "$site" = gold ]; then server="$GOLD_SERVER"; var=GOLD_CTX; else server="$GOLDDR_SERVER"; var=GOLDDR_CTX; fi
    c="${!var}"
    if [ -z "$c" ]; then
      c=$(context_for_server "$server")
      [ -n "$c" ] || die "no kubeconfig context for $server. Run: oc login $server --web"
      printf -v "$var" '%s' "$c"
    fi
    oc --context="$c" whoami >/dev/null 2>&1 \
      || die "not logged in to $site (context $c). Run: oc login $server --web"
  done
}

ctx_for() {
  case "$1" in
    gold) echo "$GOLD_CTX" ;;
    golddr|dr) echo "$GOLDDR_CTX" ;;
    *) die "unknown site '$1' (gold|golddr)" ;;
  esac
}

ip_name() {
  case "$1" in
    "$GOLD_IP") echo gold ;;
    "$GOLDDR_IP") echo dr ;;
    *) echo "$1" ;;
  esac
}

# --- probes -----------------------------------------------------------------

# /health on one site, through that cluster's router, with the right SNI/Host.
health() {
  local ip="$1" out code body
  out=$(curl -sk -m 2 --resolve "$HOST:443:$ip" "https://$HOST/health" -w $'\n%{http_code}' 2>/dev/null)
  code=$(printf '%s\n' "$out" | tail -1)
  body=$(printf '%s\n' "$out" | sed '$d')
  if [ "$body" = "<html><body>iamalive</body></html>" ]; then echo UP; else echo "DOWN($code)"; fi
}

# One A query. Prints "<label> <ttl>", where label is GOLD, DR, BOTH[dr,gold]
# (answer order kept: the agent uses the first address), EMPTY (NOERROR, no
# answer), NXDOMAIN, SERVFAIL, REFUSED or TIMEOUT.
dns_query() {
  local server="$1" out rc status ips ttl names n
  if [ "$server" = "system" ]; then
    out=$(dig +time=2 +tries=1 +noall +comments +answer "$GSLB_NAME" A 2>&1); rc=$?
  else
    out=$(dig @"$server" +norecurse +time=2 +tries=1 +noall +comments +answer "$GSLB_NAME" A 2>&1); rc=$?
  fi
  if [ $rc -ne 0 ]; then echo "TIMEOUT -"; return; fi
  status=$(printf '%s\n' "$out" | sed -n 's/.*status: \([A-Z]*\).*/\1/p' | head -1)
  ips=$(printf '%s\n' "$out" | awk '$4=="A"{print $5}')
  ttl=$(printf '%s\n' "$out" | awk '$4=="A"{print $2; exit}')
  if [ "$status" != "NOERROR" ]; then echo "${status:-UNKNOWN} -"; return; fi
  if [ -z "$ips" ]; then echo "EMPTY -"; return; fi
  names=""; n=0
  for ip in $ips; do names="${names:+$names,}$(ip_name "$ip")"; n=$((n+1)); done
  if [ $n -eq 1 ]; then
    case "$names" in gold) echo "GOLD $ttl" ;; dr) echo "DR $ttl" ;; *) echo "OTHER[$names] $ttl" ;; esac
  else
    echo "BOTH[$names] $ttl"
  fi
}

# Sets PROBE_STATE (for change detection), PROBE_LINE (for display) and
# PROBE_TSV (for the log).
probe_once() {
  local hg hd entry key server r label ttl
  hg=$(health "$GOLD_IP"); hd=$(health "$GOLDDR_IP")
  PROBE_STATE="health gold=$hg dr=$hd |"
  PROBE_LINE="$PROBE_STATE"
  PROBE_TSV="$hg	$hd"
  for entry in $NAMESERVERS; do
    key="${entry%%=*}"; server="${entry#*=}"
    r=$(dns_query "$server"); label="${r% *}"; ttl="${r#* }"
    PROBE_STATE="$PROBE_STATE $key=$label"
    if [ "$ttl" = "-" ]; then PROBE_LINE="$PROBE_LINE $key=$label"; else PROBE_LINE="$PROBE_LINE $key=$label(${ttl}s)"; fi
    PROBE_TSV="$PROBE_TSV	$label	$ttl"
  done
}

LOG_FILE=""
start_log() {
  mkdir -p "$RUN_DIR"
  LOG_FILE="$RUN_DIR/$(date -u +%Y%m%dT%H%M%SZ)-$ENV-$1.tsv"
  printf 'time_utc\telapsed_s\tgold_health\tdr_health\tk\tk_ttl\tc\tc_ttl\tsys\tsys_ttl\n' > "$LOG_FILE"
}
log_event() { [ -n "$LOG_FILE" ] && printf '# %s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG_FILE"; }

cmd_probe() { probe_once; say "$PROBE_LINE"; }

# cmd_watch secs interval label [end_pattern settle_secs]
# With end_pattern (a glob over PROBE_STATE) and settle_secs > 0, stop early
# once every probe has matched end_pattern for settle_secs in a row.
cmd_watch() {
  local duration="${1:-180}" interval="${2:-2}" label="${3:-watch}" end_pattern="${4:-}" settle="${5:-0}"
  local start last="" n=0 changes=0 ok_since="" outcome="time up"
  [ -n "$LOG_FILE" ] || start_log "$label"
  say "Watching $GSLB_NAME for ${duration}s every ${interval}s (log: $LOG_FILE)"
  if [ -n "$end_pattern" ] && [ "$settle" -gt 0 ]; then
    say "Stopping early once '$end_pattern' has held for ${settle}s"
  fi
  start=$SECONDS
  while [ $((SECONDS - start)) -lt "$duration" ]; do
    probe_once; n=$((n+1))
    printf '%s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$((SECONDS - start))" "$PROBE_TSV" >> "$LOG_FILE"
    if [ "$PROBE_STATE" != "$last" ]; then
      printf '%s +%3ss %s\n' "$(ts)" "$((SECONDS - start))" "$PROBE_LINE"
      [ -n "$last" ] && changes=$((changes+1))
      last="$PROBE_STATE"
    elif [ $((n % 15)) -eq 0 ]; then
      printf '%s +%3ss   (unchanged)\n' "$(ts)" "$((SECONDS - start))"
    fi
    if [ -n "$end_pattern" ] && [ "$settle" -gt 0 ]; then
      # shellcheck disable=SC2254  # end_pattern is a glob on purpose
      case "$PROBE_STATE" in
        $end_pattern)
          [ -n "$ok_since" ] || ok_since=$SECONDS
          if [ $((SECONDS - ok_since)) -ge "$settle" ]; then
            outcome="settled: end state held ${settle}s (since +$((ok_since - start))s)"
            log_event "$outcome"
            break
          fi
          ;;
        *) ok_since="" ;;
      esac
    fi
    sleep "$interval"
  done
  say "Done ($outcome): $n probes, $changes changes. Log: $LOG_FILE"
}

# --- cluster state ----------------------------------------------------------

automation_of() {
  oc --context="$1" -n "$TOOLS_NS" get deploy "$AGENT_DEPLOY" \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="AUTOMATION_ENABLED")].value}' 2>/dev/null
}

require_automation_off() {
  local c a
  for c in "$GOLD_CTX" "$GOLDDR_CTX"; do
    # A failed read (no access, no such deployment) must not count as "off".
    a=$(automation_of "$c") || die "cannot read $AGENT_DEPLOY in $TOOLS_NS on $c"
    [ "$a" = "false" ] || [ "$a" = "true" ] || die "AUTOMATION_ENABLED on $c's $AGENT_DEPLOY is '$a', expected true or false"
    [ "$a" = "true" ] && die "AUTOMATION_ENABLED=true on $c's $AGENT_DEPLOY. Run 'agents off' first."
    oc --context="$c" -n "$TOOLS_NS" rollout status deploy/"$AGENT_DEPLOY" --timeout=5s >/dev/null 2>&1 \
      || die "$c's $AGENT_DEPLOY is still rolling out; wait for it before scaling."
  done
}

require_dev() {
  [ "$ENV" = "dev" ] || die "only ENV=dev can be changed by this script (ENV=$ENV)"
}

cmd_status() {
  local c site
  say "ENV=$ENV  name=$GSLB_NAME"
  say "contexts: gold=$GOLD_CTX golddr=$GOLDDR_CTX"
  for site in gold golddr; do
    c=$(ctx_for "$site")
    printf '  %-6s agent automation=%-5s ready=%s  state=%s  health-api replicas=%s ready=%s\n' "$site" \
      "$(automation_of "$c")" \
      "$(oc --context="$c" -n "$TOOLS_NS" get deploy "$AGENT_DEPLOY" -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)" \
      "$(oc --context="$c" -n "$TOOLS_NS" get configmap "$STATE_CM" -o jsonpath='{.data.last_stable_state}/{.data.transition}' 2>/dev/null)" \
      "$(oc --context="$c" -n "$TOOLS_NS" get deploy "$HEALTH_DEPLOY" -o jsonpath='{.spec.replicas}' 2>/dev/null)" \
      "$(oc --context="$c" -n "$TOOLS_NS" get deploy "$HEALTH_DEPLOY" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  done
  cmd_probe
}

scale_site() {
  local site="$1" replicas="$2" c
  c=$(ctx_for "$site")
  oc --context="$c" -n "$TOOLS_NS" scale deploy/"$HEALTH_DEPLOY" --replicas="$replicas" >/dev/null \
    || die "scaling $site's $HEALTH_DEPLOY failed"
  say "Scaled $site $HEALTH_DEPLOY to $replicas"
  log_event "scaled $site $HEALTH_DEPLOY to $replicas"
}

cmd_scenario() {
  # end: the settled state to stop early on (empty = always watch the full time).
  local name="${1:-}" duration="${2:-}" gold dr expect end="" default
  case "$name" in
    happy)     gold=2; dr=2; default=180; expect="Gold only"
               end="health gold=UP dr=UP | k=GOLD c=GOLD sys=GOLD" ;;
    gold-down) gold=0; dr=2; default=180; expect="DR only (Oct 2021: after 1-29s; Dec 2026: after ~50s)"
               end="health gold=DOWN* dr=UP | k=DR c=DR sys=DR" ;;
    dr-down)   gold=2; dr=0; default=120; expect="Gold only" ;;
    both-down) gold=0; dr=0; default=240; expect="no answer, by design since APS-739 (Oct 27 2021: after 42s; Dec 2026: after ~55s)" ;;
    *) die "unknown scenario '$name' (happy|gold-down|dr-down|both-down)" ;;
  esac
  duration="${duration:-$default}"
  require_dev
  [ "$gold" = 0 ] || [ "$dr" = 0 ] && require_automation_off
  say "Scenario $name: gold health-api=$gold, golddr health-api=$dr. Earlier runs: $expect."
  [ "$name" = "both-down" ] && say "WARNING: no healthy member, so dev gateway DNS may stop answering for clients."
  confirm "Scale $ENV health-apis to gold=$gold golddr=$dr?"
  start_log "$name"
  log_event "scenario $name (gold=$gold golddr=$dr)"
  cmd_probe
  scale_site gold "$gold"
  scale_site golddr "$dr"
  cmd_watch "$duration" 2 "$name" "$end" "$SETTLE"
}

cmd_agents() {
  local mode="${1:-}" c ok_since now
  require_dev
  case "$mode" in
    off)
      confirm "Set AUTOMATION_ENABLED=false on both $ENV switchover agents (restarts them)?"
      for c in "$GOLD_CTX" "$GOLDDR_CTX"; do
        oc --context="$c" -n "$TOOLS_NS" set env deploy/"$AGENT_DEPLOY" AUTOMATION_ENABLED=false >/dev/null || die "set env on $c failed"
      done
      for c in "$GOLD_CTX" "$GOLDDR_CTX"; do
        oc --context="$c" -n "$TOOLS_NS" rollout status deploy/"$AGENT_DEPLOY" --timeout=180s || die "rollout on $c did not finish"
      done
      say "Automation is off on both agents."
      ;;
    on)
      # The v1.0.16 agent acts on its first lookup after a restart, so only
      # turn automation back on once both sites are healthy and every
      # nameserver has answered Gold only for longer than the record TTL
      # (30s) and the negative-cache TTL (60s).
      for c in "$GOLD_CTX" "$GOLDDR_CTX"; do
        [ "$(oc --context="$c" -n "$TOOLS_NS" get configmap "$STATE_CM" -o jsonpath='{.data.last_stable_state}/{.data.transition}')" = "active-passive/" ] \
          || die "$c's $STATE_CM is not active-passive with no transition"
      done
      say "Checking for 90s that both sites are UP and every nameserver answers Gold only..."
      ok_since=$SECONDS
      while [ $((SECONDS - ok_since)) -lt 90 ]; do
        probe_once
        case "$PROBE_STATE" in
          "health gold=UP dr=UP | k=GOLD c=GOLD sys=GOLD") ;;
          *) die "not safe yet: $PROBE_LINE" ;;
        esac
        sleep 5
      done
      say "OK: $PROBE_LINE"
      confirm "Set AUTOMATION_ENABLED=true on both $ENV switchover agents (restarts them)?"
      for c in "$GOLD_CTX" "$GOLDDR_CTX"; do
        oc --context="$c" -n "$TOOLS_NS" set env deploy/"$AGENT_DEPLOY" AUTOMATION_ENABLED=true >/dev/null || die "set env on $c failed"
      done
      for c in "$GOLD_CTX" "$GOLDDR_CTX"; do
        oc --context="$c" -n "$TOOLS_NS" rollout status deploy/"$AGENT_DEPLOY" --timeout=180s || die "rollout on $c did not finish"
      done
      say "Automation is on again. Check 'agent-dns 5' shows Gold on both agents."
      ;;
    *) die "usage: agents off|on" ;;
  esac
}

cmd_agent_dns() {
  local minutes="${1:-10}" site c
  for site in gold golddr; do
    c=$(ctx_for "$site")
    say "== $site agent, last ${minutes}m"
    oc --context="$c" -n "$TOOLS_NS" logs deploy/"$AGENT_DEPLOY" --since="${minutes}m" 2>&1 \
      | grep -E 'DNS resolution|No DNS|IP CHANGE|DNS changed|did not persist|confirmed|Transitioning' \
      | grep -v 'peers.client_fwd' | cut -c1-160 | tail -30
  done
}

# --- main -------------------------------------------------------------------

[ "${1:-}" = "-y" ] && { YES=1; shift; }
command -v dig >/dev/null || die "dig not found"
case "$ENV" in dev|prod) ;; *) die "ENV must be dev or prod (only they have a GSLB name), not '$ENV'" ;; esac
case "${1:-}" in status|agents|scenario|restore|agent-dns) need_contexts ;; esac

case "${1:-}" in
  status)    cmd_status ;;
  probe)     cmd_probe ;;
  watch)     shift; cmd_watch "${1:-180}" "${2:-2}" watch ;;
  agents)    shift; cmd_agents "${1:-}" ;;
  scenario)  shift; cmd_scenario "${1:-}" "${2:-}" ;;
  restore)   shift; cmd_scenario happy "${1:-}" ;;
  agent-dns) shift; cmd_agent_dns "${1:-10}" ;;
  *) awk 'NR < 3 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 1 ;;
esac
