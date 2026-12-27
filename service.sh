#!/system/bin/sh
MODDIR="${0%/*}"
LOG="/data/adb/mt6379_fg_bypass.log"
PREV_LOG="/data/adb/mt6379_fg_bypass.prev.log"
FAKE_SOC="/sys/class/power_supply/fg_common/fake_soc"

# Preserve previous boot's log for post-mortem debugging
[ -f "$LOG" ] && mv -f "$LOG" "$PREV_LOG" 2>/dev/null || true

# Immediately clamp fake_soc to >=1% on early boot before BatteryService can see 0%
i=0
while [ ! -w "$FAKE_SOC" ] && [ "$i" -lt 20 ]; do
    sleep 1
    i=$((i + 1))
done
[ -w "$FAKE_SOC" ] && echo 1 > "$FAKE_SOC" 2>/dev/null || true

# Kill any previous instance
if [ -f /data/adb/mt6379_fg_bypass.pid ]; then
    OLD_PID=$(cat /data/adb/mt6379_fg_bypass.pid 2>/dev/null)
    [ -n "$OLD_PID" ] && kill "$OLD_PID" 2>/dev/null
fi

nohup /system/bin/sh "$MODDIR/fg_bypassd.sh" </dev/null > "$LOG" 2>&1 &
echo $! > /data/adb/mt6379_fg_bypass.pid
