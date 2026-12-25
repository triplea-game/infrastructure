#!/usr/bin/env bash
#
# pull-logs.sh — read-only production log fetcher for TripleA.
#
# This is the sanctioned way to read TripleA production logs. It builds every
# remote command itself; the caller supplies only the service, the host, and
# the constrained flags parsed below. It never mutates a server. Agents must
# not edit it as part of a debug session; the real safety gate, though, is the
# read-only server account it connects as (it can do nothing but read logs).
#
# Guarantees:
#   - Read-only: only `journalctl`, or `tail` of a fixed nginx access log path.
#   - Bounded: always line-capped; no --follow / streaming. --nginx-summary
#     also runs niced, under time and memory limits.
#   - No passthrough: unknown flags are rejected; --grep is fixed-string;
#     every caller value is passed as a distinct, %q-quoted argv element so
#     the remote shell cannot re-interpret it. The --nginx-summary awk program
#     is a constant in this file, and no caller value reaches it.
#
# Access: always SSHes as the low-privilege `read-only` account. The host
# is passed in (IPs are dynamic — resolve the current one from the Linode
# inventory; see SKILL.md). Every target reads the host journal, which the
# account can do via its adm/systemd-journal group membership — no sudo. The
# nginx access logs are plain files, readable through 'adm' as Ubuntu ships them. The
# docker-compose services (lobby/marti/support) log to journald under a stable
# syslog tag, so their history survives container recreation and reads the same
# way as the bots and forums.

set -euo pipefail

# The read-only SSH account. Overridable so any admin can point at their own
# (must be a read-only account — see infrastructure roles/system/read_only_account).
readonly SSH_USER="${TRIPLEA_RO_USER:-read-only}"

# Private key for that account. Pinned with IdentitiesOnly so a loaded agent
# with other keys can't trip the server's MaxAuthTries. Convention default;
# override with TRIPLEA_RO_KEY. If the file is absent, fall back to agent/config.
readonly SSH_KEY="${TRIPLEA_RO_KEY:-$HOME/.ssh/triplea-read-only}"

usage() {
  echo "usage: pull-logs.sh <lobby|marti|support|forums|botN> <host> [--since W] [--until W] [--lines N] [--grep P] [--priority P]" >&2
  echo "       pull-logs.sh <lobby|marti|support|forums> <host> --nginx [--rotated] [--lines N] [--grep P]" >&2
  echo "       pull-logs.sh <lobby|marti|support|forums> <host> --nginx-summary [--rotated]" >&2
  exit 2
}

# Resolve service -> journalctl selector (SELECTOR array). The docker-compose
# services log to journald under a stable tag set in their compose files; forums
# under its own tag; bots are systemd units.
resolve_service() {
  case "$1" in
    lobby)   SELECTOR=(-t lobby) ;;
    marti)   SELECTOR=(-t marti) ;;
    support) SELECTOR=(-t support) ;;
    forums)  SELECTOR=(-t forums-nodebb) ;;
    bot[0-9]|bot[0-9][0-9])
             SELECTOR=(-u "${1/bot/bot@}") ;;
    *) echo "pull-logs: unknown service '$1'" >&2; exit 2 ;;
  esac
}

SERVICE="${1:-}"; HOST="${2:-}"
[[ -n "$SERVICE" && -n "$HOST" ]] || usage
shift 2

# The host is an ssh destination, not shell input; still, keep it to a plain
# hostname/IP so nothing odd reaches ssh.
[[ "$HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || { echo "pull-logs: invalid host '$HOST'" >&2; exit 2; }

SINCE="" UNTIL="" LINES="" GREP="" PRIORITY="" NGINX="" ROTATED=""
readonly MAX_LINES=5000
# Bounds on the summary, which shares a 1-vCPU host with the live service: past
# the time (seconds) or memory (bytes) limit it dies without printing anything.
readonly SUMMARY_LINES=500000 SUMMARY_TIMEOUT=60 SUMMARY_MEMORY=268435456

while [[ $# -gt 0 ]]; do
  case "$1" in
    --since)    SINCE="${2:?}"; shift 2 ;;
    --until)    UNTIL="${2:?}"; shift 2 ;;
    --lines)    LINES="${2:?}"; shift 2 ;;
    --grep)     GREP="${2:?}";  shift 2 ;;
    --priority) PRIORITY="${2:?}"; shift 2 ;;
    --nginx|--nginx-summary)
      [[ -z "$NGINX" ]] || { echo "pull-logs: pass one of --nginx, --nginx-summary, once" >&2; exit 2; }
      NGINX="${1#--}"; shift ;;
    --rotated)  ROTATED=1; shift ;;
    *) echo "pull-logs: rejected argument '$1'" >&2; exit 2 ;;
  esac
done

# A flag the chosen source cannot honor is an error, never silently ignored.
reject_with() { echo "pull-logs: $1 does not work with $2" >&2; exit 2; }
if [[ -n "$NGINX" ]]; then
  [[ "$SERVICE" != bot* ]] || reject_with "--$NGINX" "bots (no nginx there)"
  [[ -z "$SINCE" ]]    || reject_with --since "--$NGINX"
  [[ -z "$UNTIL" ]]    || reject_with --until "--$NGINX"
  [[ -z "$PRIORITY" ]] || reject_with --priority "--$NGINX"
else
  [[ -z "$ROTATED" ]]  || reject_with --rotated "journald logs"
fi
if [[ "$NGINX" == nginx-summary ]]; then
  [[ -z "$LINES" ]] || reject_with --lines --nginx-summary
  [[ -z "$GREP" ]]  || reject_with --grep --nginx-summary
fi

# Nine digits at most, read as decimal: a leading zero or an overflowing value
# would otherwise make the comparison below fail and skip the cap.
LINES="${LINES:-500}"
[[ "$LINES" =~ ^[0-9]{1,9}$ ]] || { echo "pull-logs: --lines must be an integer" >&2; exit 2; }
LINES=$((10#$LINES))
(( LINES > MAX_LINES )) && LINES=$MAX_LINES
if [[ -n "$PRIORITY" ]]; then
  case "$PRIORITY" in emerg|alert|crit|err|warning|notice|info|debug) ;; *)
    echo "pull-logs: invalid --priority '$PRIORITY'" >&2; exit 2 ;; esac
fi

resolve_service "$SERVICE"

# Prints only fixed labels, counts, masked addresses and validated timestamps,
# so no text a client sent to nginx reaches the reader. Sticks to POSIX awk:
# Ubuntu's default is mawk.
# shellcheck disable=SC2016  # $1.. are awk fields, not shell expansions
readonly SUMMARY_AWK='
BEGIN {
  # nginx escapes a quote inside a value, so quotes are the only safe delimiter.
  FS = "\""
  TOP = 10
  # Follows the nginx locations that have, or could get, their own limit. First
  # match wins; "=" is an exact match, as in nginx.
  groups = split("=/login =/register =/api/v3/utilities/login /assets/uploads/ " \
    "/assets/ /socket.io/ =/sping =/lobby/health /lobby/game-connection/ws " \
    "/lobby/player-connection/ws /lobby =/support/health /support/admin/ " \
    "/support /oauth2/ =/health /api/register /api/unregister =/api/roll", G, " ")
  G[++groups] = "(other)"
  # 503 is here because the forums page limits reject with it, not 429.
  statuses = split("401 404 429 503", S, " ")
  for (i = 1; i <= statuses; i++) watched[S[i]] = 1
}

function group_of(request,   part, path, i) {
  split(request, part, " ")
  path = part[2]
  sub(/\?.*/, "", path)
  for (i = 1; i < groups; i++)
    if (substr(G[i], 1, 1) == "=" ? path == substr(G[i], 2) : index(path, G[i]) == 1)
      return i
  return groups
}

# IPv6 clients are counted per /64, like the nginx limit keys; an address
# compressed within its first four groups stays whole.
function client_of(addr,   h, i) {
  if (addr !~ /:/) return addr
  split(addr, h, ":")
  for (i = 1; i <= 4; i++) if (h[i] == "") return addr
  return h[1] ":" h[2] ":" h[3] ":" h[4]
}

function mask(client,   h) {
  if (client ~ /:/) { split(client, h, ":"); return h[1] ":" h[2] ":x" }
  sub(/[0-9]+$/, "x", client)
  return client
}

# Only the open window is held in memory; closing it folds it into the peaks.
function close_window(window, peak,   k) {
  for (k in window) if (window[k] > peak[k]) peak[k] = window[k]
  split("", window)
}

function count(key) { total[key]++; ten[key]++ }

{
  if (!match($1, /\[[0-9][0-9]\/[A-Z][a-z][a-z]\/[0-9][0-9][0-9][0-9]:[0-9][0-9]:[0-9][0-9]:[0-9][0-9] [-+][0-9][0-9][0-9][0-9]\] $/) ||
      $3 !~ /^ [0-9][0-9][0-9] /) { skipped++; next }
  stamp = substr($1, RSTART + 1, 26)
  addr = substr($1, 1, index($1, " ") - 1)
  if (addr !~ /^[0-9a-f.:]+$/) { skipped++; next }

  minute = substr(stamp, 1, 17)
  if (minute != open_minute) {
    now = substr(stamp, 13, 2) * 60 + substr(stamp, 16, 2)
    # Workers log slightly out of order: a line one minute late joins the open
    # window instead of splitting it.
    if (open_minute == "" || (open_now - now + 1440) % 1440 != 1) {
      close_window(one, peak1)
      if (substr(minute, 1, 16) != substr(open_minute, 1, 16)) close_window(ten, peak10)
      open_minute = minute; open_now = now
    }
  }
  if (first == "") first = stamp
  last = stamp

  g = group_of($2)
  key = g " " client_of(addr)
  status = substr($3, 2, 3)
  if (!(key in total)) clients[g]++
  requests[g]++
  one[key]++
  count(key)
  if (status in watched) count(key " " status)
  if (status ~ /^4(01|04|29)$/) count(key " err")
}

function offer(list, key, score,   i) {
  if (score + 0 <= best[list, TOP] + 0) return
  for (i = TOP; i > 1 && score > best[list, i - 1] + 0; i--) {
    best[list, i] = best[list, i - 1]
    who[list, i] = who[list, i - 1]
  }
  best[list, i] = score
  who[list, i] = key
}

function print_top(list, title,   i, j, key, part) {
  if (best[list, 1] + 0 == 0) return
  printf "  %-20s %8s %8s %8s", title, "total", "peak/1m", "peak/10m"
  for (j = 1; j <= statuses; j++) printf " %12s", S[j]
  printf "\n"
  for (i = 1; i <= TOP && best[list, i] + 0 > 0; i++) {
    key = who[list, i]
    split(key, part, " ")
    printf "  %-20s %8d %8d %8d", mask(part[2]), total[key], peak1[key], peak10[key]
    for (j = 1; j <= statuses; j++)
      printf " %12s", (total[key " " S[j]] + 0) "/" (peak10[key " " S[j]] + 0)
    printf "\n"
  }
}

END {
  if (first == "") { print "nginx-summary: no access log lines read"; exit 1 }
  close_window(one, peak1)
  close_window(ten, peak10)
  printf "%s to %s: %d requests, %d lines skipped as unparseable\n", first, last, NR - skipped, skipped
  print "Peaks are per clock-aligned window; a sliding window can see up to twice as much."
  print "Status columns are total/peak-per-10m."
  for (key in peak1) {
    split(key, part, " ")
    offer("rate" part[1], key, peak1[key])
    offer("err" part[1], key, peak10[key " err"])
  }
  for (g = 1; g <= groups; g++) if (requests[g]) {
    printf "\n%s: %d requests, %d clients\n", G[g], requests[g], clients[g]
    print_top("rate" g, "busiest by peak/1m")
    print_top("err" g, "most 401+404+429")
  }
}'

build_nginx() {
  local log=/var/log/nginx/access.log${ROTATED:+.1}
  if [[ "$NGINX" == nginx-summary ]]; then
    printf '%q ' nice -n 19 tail -n "$SUMMARY_LINES" "$log"
    printf '| '
    printf '%q ' nice -n 19 timeout "$SUMMARY_TIMEOUT" \
      prlimit --as="$SUMMARY_MEMORY" env LC_ALL=C awk "$SUMMARY_AWK"
  else
    printf '%q ' tail -n "$LINES" "$log"
  fi
}

build_journal() {
  # read-only reads journald via the adm/systemd-journal group (no sudo).
  local cmd=(journalctl --no-pager -n "$LINES" "${SELECTOR[@]}")
  [[ -n "$SINCE" ]]    && cmd+=(--since "$SINCE")
  [[ -n "$UNTIL" ]]    && cmd+=(--until "$UNTIL")
  [[ -n "$PRIORITY" ]] && cmd+=(-p "$PRIORITY")
  printf '%q ' "${cmd[@]}"
}

# Build the remote command as a single quoted string; %q makes each value inert.
build_remote() {
  if [[ -n "$NGINX" ]]; then build_nginx; else build_journal; fi
  [[ -n "$GREP" ]] && { printf '| grep -F -- '; printf '%q' "$GREP"; }
}

ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new)
[[ -f "$SSH_KEY" ]] && ssh_opts+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)

exec ssh "${ssh_opts[@]}" "${SSH_USER}@${HOST}" "$(build_remote)"
