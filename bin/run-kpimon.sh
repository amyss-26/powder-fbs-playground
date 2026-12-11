#!/bin/bash
#
# Run the example E2SM-KPM monitor xApp (kpm_mon_xapp.py from the oran-sc-ric
# repo) inside the RIC's python_xapp_runner container.
#
# Usage: run-kpimon.sh          wait for an E2 node, then run the xApp
#        run-kpimon.sh stop     end a running xApp
#
# This is what kpimon-xapp.service runs. The gNB is started by hand, so the
# script first waits until the E2 manager reports a connected E2 node, and it
# ends the xApp again when that node disconnects; the service then restarts
# it and it goes back to waiting.
#
# Settings (environment, or /var/tmp/kpimon-xapp.env for the service):
#   E2_NODE_ID        E2 node to subscribe to (default: the connected node
#                     found on the E2 manager, preferring a DU, "gnbd_*")
#   KPM_REPORT_STYLE  E2SM-KPM report style 1-5 (default 1: cell level, needs
#                     no UE)
#   KPM_METRICS       comma-separated metric names
#   KPM_UE_IDS        comma-separated UE IDs, for report styles 2 and 5

if [ $UID -ne 0 ]; then
    exec sudo -E "$0" "$@"
fi

RUNNER=python_xapp_runner
XAPP=kpm_mon_xapp.py
E2MGR_URL=${E2MGR_URL:-http://10.0.2.11:3800/v1/nodeb/states}
KPM_REPORT_STYLE=${KPM_REPORT_STYLE:-1}
KPM_METRICS=${KPM_METRICS:-DRB.UEThpDl,DRB.UEThpUl}
KPM_UE_IDS=${KPM_UE_IDS:-0}
POLL_SECS=10

# Query the E2 manager. With no argument, print the name of a connected E2
# node (a DU if there is one); with a node name, print its connection status.
# Prints nothing if the E2 manager cannot be reached.
e2mgr_query() {
    curl -s --max-time 5 "$E2MGR_URL" | python3 -c '
import json, sys
want = sys.argv[1] if len(sys.argv) > 1 else ""
try:
    nodes = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if want:
    for n in nodes:
        if n.get("inventoryName") == want:
            print(n.get("connectionStatus", ""))
    sys.exit(0)
names = [n.get("inventoryName", "") for n in nodes
         if n.get("connectionStatus") == "CONNECTED"]
names = [n for n in names if n]
picked = [n for n in names if n.startswith("gnbd_")] or names
if picked:
    print(picked[0])
' "$@"
}

# The runner image has no pkill, and "docker exec" does not forward signals,
# so find and signal the xApp from inside the container. SIGINT lets it
# delete its subscriptions before exiting.
stop_xapp() {
    docker exec $RUNNER python3 -c '
import os, signal, sys, time
name = sys.argv[1]
def find():
    pids = []
    for p in os.listdir("/proc"):
        if not p.isdigit() or int(p) == os.getpid():
            continue
        try:
            cmd = open("/proc/%s/cmdline" % p, "rb").read()
        except Exception:
            continue
        if name.encode() in cmd:
            pids.append(int(p))
    return pids
for pid in find():
    os.kill(pid, signal.SIGINT)
for _ in range(20):
    if not find():
        break
    time.sleep(0.5)
for pid in find():
    os.kill(pid, signal.SIGKILL)
' "$XAPP" 2>/dev/null || true
}

if [ "$1" = "stop" ]; then
    stop_xapp
    exit 0
fi

# A previous instance may still be running in the container.
stop_xapp

node="$E2_NODE_ID"
waited=0
while [ -z "$node" ]; do
    node=$(e2mgr_query)
    if [ -z "$node" ]; then
        if [ $((waited % 60)) -eq 0 ]; then
            echo "$(date '+%F %T') waiting for a connected E2 node ($E2MGR_URL)"
        fi
        sleep $POLL_SECS
        waited=$((waited + POLL_SECS))
    fi
done

echo "$(date '+%F %T') starting $XAPP: E2 node $node, report style $KPM_REPORT_STYLE, metrics $KPM_METRICS"
# Unbuffered, or python holds the indications back in 8 KB chunks when its
# output is not a terminal and the log lags by half a minute.
docker exec -e PYTHONUNBUFFERED=1 $RUNNER ./$XAPP \
    --e2_node_id "$node" \
    --kpm_report_style "$KPM_REPORT_STYLE" \
    --metrics "$KPM_METRICS" \
    --ue_ids "$KPM_UE_IDS" &
xapp_pid=$!

while kill -0 $xapp_pid 2>/dev/null; do
    sleep $POLL_SECS
    status=$(e2mgr_query "$node")
    if [ -n "$status" ] && [ "$status" != "CONNECTED" ]; then
        echo "$(date '+%F %T') E2 node $node is $status; stopping $XAPP"
        stop_xapp
        break
    fi
done
wait $xapp_pid
exit $?
