#!/system/bin/sh
ui_print "- Installing MT6379 PMIC Fuel Gauge Bypass v3.6..."
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/fg_bypassd.sh" 0 0 0755
set_perm "$MODPATH/mt6379_vbat_hook.ko" 0 0 0644
set_perm "$MODPATH/cycles.txt" 0 0 0644
set_perm_recursive "$MODPATH/system/priv-app/MT6379Diag" 0 0 0755 0644
ui_print "- Bundled MT6379 Diag app into /system/priv-app/MT6379Diag"

PREV_CYC=""
for f in /data/adb/mt6379_cycles \
         /sys/class/power_supply/battery/cycle_count \
         /sys/class/cms_class/battery_health_cyclecount \
         /sys/class/fuelsummary/cycle; do
    if [ -r "$f" ]; then
        v=$(cat "$f" 2>/dev/null | tr -d '\r \t\n')
        case "$v" in
            ''|*[!0-9]*) ;;
            *) PREV_CYC="$v"; break ;;
        esac
    fi
done

CFG_CYC=""
if [ -r "$MODPATH/cycles.txt" ]; then
    v=$(grep -v '^[[:space:]]*#' "$MODPATH/cycles.txt" 2>/dev/null | tr -d '\r \t' | grep -m1 -v '^$')
    case "$v" in
        ''|*[!0-9]*) ;;
        *) CFG_CYC="$v" ;;
    esac
fi

ui_print "------------------------------------------"
ui_print "- Battery Cycle Count Notice:"
if [ -n "$CFG_CYC" ]; then
    ui_print "  cycles.txt in this zip is set to: $CFG_CYC"
else
    ui_print "  Default cycle count is 0 (cycles.txt = auto)."
fi
if [ -n "$PREV_CYC" ]; then
    ui_print "  Your previous cycle count was: $PREV_CYC"
else
    ui_print "  Your previous cycle count was: unknown"
fi
ui_print "  To set/change it, edit cycles.txt in the zip"
ui_print "  and reflash (or edit /data/adb/modules/"
ui_print "  mt6379_fg_bypass/cycles.txt and reboot)."
ui_print "------------------------------------------"
ui_print "- Done. Reboot to activate."
