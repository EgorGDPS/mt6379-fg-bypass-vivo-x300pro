#!/system/bin/sh
MODDIR="${0%/*}"
LOG="/data/adb/mt6379_fg_bypass.log"

# Wait for boot to complete (up to 60s)
i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ "$i" -lt 60 ]; do
    sleep 1
    i=$((i + 1))
done

# Give VFCS / MT6379 drivers a few seconds to settle
sleep 5

# Kill any previous instance
if [ -f /data/adb/mt6379_fg_bypass.pid ]; then
    OLD_PID=$(cat /data/adb/mt6379_fg_bypass.pid 2>/dev/null)
    [ -n "$OLD_PID" ] && kill "$OLD_PID" 2>/dev/null
fi

nohup /system/bin/sh "$MODDIR/fg_bypassd.sh" </dev/null > "$LOG" 2>&1 &
echo $! > /data/adb/mt6379_fg_bypass.pid
