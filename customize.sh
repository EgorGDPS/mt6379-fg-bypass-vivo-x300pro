#!/system/bin/sh
ui_print "- Installing MT6379 PMIC Fuel Gauge Bypass v3.1..."
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/fg_bypassd.sh" 0 0 0755
set_perm "$MODPATH/mt6379_vbat_hook.ko" 0 0 0644
set_perm_recursive "$MODPATH/system/priv-app/MT6379Diag" 0 0 0755 0644
ui_print "- Bundled MT6379 Diag app into /system/priv-app/MT6379Diag"
ui_print "- Done. Reboot to activate."
