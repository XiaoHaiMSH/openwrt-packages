#!/bin/sh
# Run the subscription update once at a time and record its exit code.

RUN_DIR="/var/run/homeproxy"
mkdir -p "$RUN_DIR"

exec 9>"$RUN_DIR/subscription.lock"
flock -n 9 || exit 0

rm -f "$RUN_DIR/subscription.rc"
# services restarted by the update must not inherit the lock
/etc/homeproxy/scripts/update_subscriptions.uc 9>&-
echo "$?" > "$RUN_DIR/subscription.rc"
