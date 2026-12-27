#!/system/bin/sh
# MT6379 PMIC Fuel Gauge Bypass v3.1 (vivo X300 Pro, Android 16 GKI 6.12.23)
#
# Architecture:
#   - mt6379_vbat_hook.ko hooks vfcs_sh366101 in kernel space:
#       * fg_read_volt+0xa8        -> real MT6379 PMIC ADC VBAT (polled in-kernel every 500ms)
#       * fg_read_current+0xa8     -> live IBAT (MT6379 ibat + SC8550V fastchg_current_now)
#       * fg_read_soc+0xa8         -> OCV-computed SOC (replaces stuck ex_fg_soc=100)
#       * fg_read_temperature+0x7c -> pass-through (unless sim_tbat_deci != -9999 for testing)
#   - Native vfcs-cms, 9V PD/HV, and FlashCharge (DCHG) are enabled natively.
#   - Secondary software watchdog enforces OVP, OCP, and OTP cutoffs with hysteresis.

MODDIR="${0%/*}"
VOTABLE="/sys/kernel/debug/pmic-votable"
KMOD_PARAMS="/sys/module/mt6379_vbat_hook/parameters"
FAKE_SOC="/sys/class/power_supply/fg_common/fake_soc"
BAT_THERM="/sys/class/cms_class/bat_therm"
FG_TEMP="/sys/class/power_supply/fg_sh366101/temp"
CMS_IBUS="/sys/class/cms_class/ibus"
CMS_ENGINE="/sys/class/cms_class/engine"

# Secondary safety watchdog thresholds (native vfcs-cms + MT6379/SC8550V HW limits also active)
OVP_CUTOFF_BUCK=4555  # Buck/FFC mode OVP (10 mV above stock Vivo FFC vfloat=4545 mV)
OVP_CUTOFF_FCHG=4650  # 2:1 FlashCharge hard motherboard-pin OVP (allows BTB/trace IR drop at 10-15A)
OVP_CUTOFF_OCV=4530   # IR-compensated true cell voltage OVP ceiling during FlashCharge
OVP_RESUME_MV=4450
OCP_CUTOFF_MA=18000   # 18.0 A total cell charging current cutoff (above 15.6 A stock FCHG max)
OCP_RESUME_MA=12000
MAX_TBAT_DECI=450     # 45.0 C
RESUME_TBAT_HI=420    # 42.0 C
WARM_TBAT_DECI=410    # 41.0 C -> throttle USER_IBAT
MIN_TBAT_DECI=50      # 5.0 C
RESUME_TBAT_LO=80     # 8.0 C
MAX_DIE_C=75
RESUME_DIE_C=65
WARM_DIE_C=65
USER_IBAT_UNLIM=15600 # mA (matches stock DCHG_FCC FCHG_DEFAULT_EVENT=15600 mA for full 90W FlashCharge)
USER_IBAT_WARM=4000   # mA when warm
ADC_STALE_SEC=15      # If no valid/fresh VBAT read for >=15s -> spam 5s -> cut charging
ADC_RETRY_COUNT=20    # 20 x 0.25s = 5s spam retry
SIM_STALE_FILE="/data/adb/mt6379_sim_stale"
Q_STATE_FILE="/data/adb/mt6379_q_uah"
CYCLE_STATE_FILE="/data/adb/mt6379_cycles"
CYCLE_SEED_FILE="/data/adb/mt6379_cycles_seed"
CHG_ACCUM_FILE="/data/adb/mt6379_chg_uah"
CYCLE_CFG_FILE="$MODDIR/cycles.txt"
BL_FILE="/sys/class/leds/lcd-backlight/brightness"
BL_MAX_FILE="/sys/class/leds/lcd-backlight/max_brightness"
FCC_UAH=6510000       # 6510 mAh BB20 typical capacity in uAh
R_INT_MOHM=45         # Measured ~45 mOhm path+cell resistance at 9A FlashCharge

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') [fg_bypass] $*"
}

notify_fault() {
    am broadcast --receiver-foreground --include-stopped-packages \
        -n com.egorf.mt6379diag/.FaultReceiver \
        -a com.egorf.mt6379diag.ACTION_FAULT \
        --es fault "$1" --es detail "$2" >/dev/null 2>&1 &
}

notify_cleared() {
    am broadcast --receiver-foreground --include-stopped-packages \
        -n com.egorf.mt6379diag/.FaultReceiver \
        -a com.egorf.mt6379diag.ACTION_CLEARED \
        --es fault "OK" --es detail "$1" >/dev/null 2>&1 &
}

ensure_debugfs() {
    if [ ! -d "$VOTABLE" ]; then
        mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
    fi
    [ -d "$VOTABLE" ]
}

ensure_kmod() {
    if ! lsmod | grep -q "^mt6379_vbat_hook "; then
        if [ -f "$MODDIR/mt6379_vbat_hook.ko" ]; then
            insmod "$MODDIR/mt6379_vbat_hook.ko" 2>&1 && log "Loaded mt6379_vbat_hook.ko" || log "ERROR: insmod mt6379_vbat_hook.ko failed"
        else
            log "ERROR: Missing $MODDIR/mt6379_vbat_hook.ko"
        fi
    fi
}

find_adc_dir() {
    for d in /sys/bus/iio/devices/iio:device*; do
        [ -r "$d/name" ] || continue
        case "$(cat "$d/name" 2>/dev/null)" in
            *mt6379*:adc)
                echo "$d"
                return 0
                ;;
        esac
    done
    return 1
}

read_int() {
    val=$(cat "$1" 2>/dev/null)
    case "$val" in
        ''|*[!0-9-]*) echo "$2" ;;
        *) echo "$val" ;;
    esac
}

read_cycle_cfg() {
    [ -r "$CYCLE_CFG_FILE" ] || return 0
    val=$(grep -v '^[[:space:]]*#' "$CYCLE_CFG_FILE" 2>/dev/null | tr -d '\r \t' | grep -m1 -v '^$')
    case "$val" in
        ''|*[!0-9]*) echo "" ;;
        *) echo "$val" ;;
    esac
}

sync_cycle_sysfs() {
    cyc="$1"
    [ -w /sys/class/power_supply/fg_sh366101/cycle_count ] && echo "$cyc" > /sys/class/power_supply/fg_sh366101/cycle_count 2>/dev/null
    [ -w /sys/class/cms_class/battery_health_cyclecount ] && echo "$cyc" > /sys/class/cms_class/battery_health_cyclecount 2>/dev/null
    # fuelsummary/fixed_cycle requires >0 to override cycle_show (-1 -> "Calibrating" in Settings)
    fcyc="$cyc"
    [ "$fcyc" -lt 1 ] && fcyc=1
    [ -w /sys/class/fuelsummary/fixed_cycle ] && echo "$fcyc" > /sys/class/fuelsummary/fixed_cycle 2>/dev/null
}

apply_emergency_throttle() {
    if [ "$THROTTLE_ACTIVE" -eq 0 ]; then
        THROTTLE_ACTIVE=1
        PREV_LOW_POWER=$(settings get global low_power 2>/dev/null)
        [ "$PREV_LOW_POWER" != "1" ] && settings put global low_power 1 >/dev/null 2>&1 &
        log "WARNING: Emergency limp-mode throttle ENABLED (CPU 300MHz + cpu4-7 offline + GPU 26MHz OPP56 + dim + battery saver)"
    fi
    # Offline big/prime cores (cpu4..cpu7)
    for c in 4 5 6 7; do
        [ -w "/sys/devices/system/cpu/cpu${c}/online" ] && echo 0 > "/sys/devices/system/cpu/cpu${c}/online" 2>/dev/null
    done
    # Clamp all CPU clusters to 300 MHz
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -w "$p/scaling_max_freq" ] || continue
        echo 300000 > "$p/scaling_max_freq" 2>/dev/null
    done
    # Lock GPU to lowest OPP (index 56 = 26 MHz on MT6993)
    [ -w /proc/gpufreqv2/fix_target_opp_index ] && echo 56 > /proc/gpufreqv2/fix_target_opp_index 2>/dev/null
    # Clamp screen backlight to very dim (~3%) while screen is on
    bl_now=$(read_int "$BL_FILE" 0)
    if [ "$bl_now" -gt 800 ] && [ -w "$BL_FILE" ]; then
        echo 500 > "$BL_FILE" 2>/dev/null
    fi
}

release_emergency_throttle() {
    # Bring big/prime cores back online first so their cpufreq policies exist
    for c in 4 5 6 7; do
        [ -w "/sys/devices/system/cpu/cpu${c}/online" ] && echo 1 > "/sys/devices/system/cpu/cpu${c}/online" 2>/dev/null
    done
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -w "$p/scaling_max_freq" ] && [ -r "$p/cpuinfo_max_freq" ] || continue
        cat "$p/cpuinfo_max_freq" > "$p/scaling_max_freq" 2>/dev/null
    done
    [ -w /proc/gpufreqv2/fix_target_opp_index ] && echo -1 > /proc/gpufreqv2/fix_target_opp_index 2>/dev/null
    if [ "$THROTTLE_ACTIVE" -eq 1 ]; then
        THROTTLE_ACTIVE=0
        if [ "$PREV_LOW_POWER" != "1" ]; then
            settings put global low_power 0 >/dev/null 2>&1 &
        fi
        log "Emergency limp-mode throttle RELEASED (full CPU/GPU/screen performance restored)"
    fi
}

vote_force() {
    name="$1"
    val="$2"
    if [ -w "$VOTABLE/$name/force_val" ] && [ -w "$VOTABLE/$name/force_active" ]; then
        echo "$val" > "$VOTABLE/$name/force_val" 2>/dev/null
        echo 1 > "$VOTABLE/$name/force_active" 2>/dev/null
    fi
}

vote_release() {
    name="$1"
    if [ -w "$VOTABLE/$name/force_active" ]; then
        echo 0 > "$VOTABLE/$name/force_active" 2>/dev/null
    fi
}

cut_charging() {
    vote_force DCHG_DISABLE 1
    vote_force HCHG_DISABLE 1
    vote_force CHG_DISABLE 1
    vote_force CHG_SUSPEND 1
    vote_release USER_IBAT
}

restore_native_charging() {
    for v in CHG_DISABLE CHG_SUSPEND FCC FV USB_ICL DCHG_DISABLE HCHG_DISABLE; do
        vote_release "$v"
    done
    # Re-apply USB_ICL effective value to primary_chg AICR in case CHG_SUSPEND left aicr_reg=100
    eff_icl=$(grep 'effective=' "$VOTABLE/USB_ICL/status" 2>/dev/null | sed -n 's/.*v=\([0-9]*\).*/\1/p')
    if [ -n "$eff_icl" ] && [ "$eff_icl" -ge 100 ] && [ -w /sys/class/power_supply/primary_chg/input_current_limit ]; then
        echo $((eff_icl * 1000)) > /sys/class/power_supply/primary_chg/input_current_limit 2>/dev/null
    fi
}

# BB20 (1ICP6/67/80, 3.77 V nominal, 4.52 V max, 6510 mAh Si-C) OCV -> SOC (%) curve
ocv_to_soc() {
    v="$1"
    if   [ "$v" -ge 4480 ]; then echo 100
    elif [ "$v" -ge 4415 ]; then echo $((95 + (v - 4415) * 5 / 65))
    elif [ "$v" -ge 4350 ]; then echo $((90 + (v - 4350) * 5 / 65))
    elif [ "$v" -ge 4290 ]; then echo $((85 + (v - 4290) * 5 / 60))
    elif [ "$v" -ge 4230 ]; then echo $((80 + (v - 4230) * 5 / 60))
    elif [ "$v" -ge 4170 ]; then echo $((75 + (v - 4170) * 5 / 60))
    elif [ "$v" -ge 4110 ]; then echo $((70 + (v - 4110) * 5 / 60))
    elif [ "$v" -ge 4050 ]; then echo $((65 + (v - 4050) * 5 / 60))
    elif [ "$v" -ge 3990 ]; then echo $((60 + (v - 3990) * 5 / 60))
    elif [ "$v" -ge 3930 ]; then echo $((55 + (v - 3930) * 5 / 60))
    elif [ "$v" -ge 3870 ]; then echo $((50 + (v - 3870) * 5 / 60))
    elif [ "$v" -ge 3825 ]; then echo $((45 + (v - 3825) * 5 / 45))
    elif [ "$v" -ge 3790 ]; then echo $((40 + (v - 3790) * 5 / 35))
    elif [ "$v" -ge 3760 ]; then echo $((35 + (v - 3760) * 5 / 30))
    elif [ "$v" -ge 3730 ]; then echo $((30 + (v - 3730) * 5 / 30))
    elif [ "$v" -ge 3700 ]; then echo $((25 + (v - 3700) * 5 / 30))
    elif [ "$v" -ge 3670 ]; then echo $((20 + (v - 3670) * 5 / 30))
    elif [ "$v" -ge 3620 ]; then echo $((15 + (v - 3620) * 5 / 50))
    elif [ "$v" -ge 3560 ]; then echo $((10 + (v - 3560) * 5 / 60))
    elif [ "$v" -ge 3440 ]; then echo $((5  + (v - 3440) * 5 / 120))
    elif [ "$v" -ge 3250 ]; then echo $((1  + (v - 3250) * 4 / 190))
    else echo 0
    fi
}

log "Starting MT6379 fuel gauge bypass daemon (v3.8 — hybrid coulomb counter + FlashCharge + stale ADC guard + >=3.0V 1% emergency limp-mode hold + battery health/cycle tracking)..."

# Auto-grant notifications (backgrounded until boot_completed so startup is never delayed)
# and silent Magisk root (policy=2, notification=0) to bundled MT6379 Diag app
(
    tries=0
    while [ "$(getprop sys.boot_completed)" != "1" ] && [ "$tries" -lt 60 ]; do
        sleep 2
        tries=$((tries + 1))
    done
    pm grant com.egorf.mt6379diag android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
    cmd deviceidle whitelist +com.egorf.mt6379diag >/dev/null 2>&1 || true
) &
APP_UID=$(awk '$1 == "com.egorf.mt6379diag" {print $2; exit}' /data/system/packages.list 2>/dev/null)
if [ -n "$APP_UID" ]; then
    magisk --sqlite "REPLACE INTO policies (uid, policy, until, logging, notification) VALUES ($APP_UID, 2, 0, 1, 0);" >/dev/null 2>&1 || true
    log "Auto-granted Magisk root to com.egorf.mt6379diag (uid=$APP_UID)"
fi

ADC_DIR=""
tries=0
while [ "$tries" -lt 30 ]; do
    ensure_debugfs
    ADC_DIR=$(find_adc_dir)
    if [ -d "$VOTABLE" ] && [ -n "$ADC_DIR" ] && [ -w "$FAKE_SOC" ]; then
        break
    fi
    sleep 2
    tries=$((tries + 1))
done

if [ -z "$ADC_DIR" ] || [ ! -d "$VOTABLE" ]; then
    log "ERROR: Missing MT6379 ADC ($ADC_DIR) or pmic-votable ($VOTABLE). Exiting."
    exit 1
fi

TEMP8_OFFSET=$(read_int "$ADC_DIR/in_temp8_offset" -64)
log "Using ADC=$ADC_DIR (temp8_offset=$TEMP8_OFFSET)"

ensure_kmod
[ -w "$KMOD_PARAMS/ir_comp_mohm" ] && echo 38 > "$KMOD_PARAMS/ir_comp_mohm" 2>/dev/null
restore_native_charging

# Ensure native vfcs-cms is enabled
if [ -w /sys/class/cms_class/cms_enable ]; then
    if [ "$(cat /sys/class/cms_class/cms_enable 2>/dev/null)" != "1" ]; then
        echo 12345678 > /sys/class/cms_class/cms_enable 2>/dev/null
        echo 1 > /sys/class/cms_class/cms_enable 2>/dev/null
    fi
fi

SMOOTH_SOC=-1
RAW_SOC=0
VOCV=0
Q_UAH=-1
BL_MAX=$(read_int "$BL_MAX_FILE" 15415)
[ "$BL_MAX" -le 0 ] && BL_MAX=15415
PREV_TS=$(date +%s)
PREV_CPU_TOT=0
PREV_CPU_IDLE=0
FULL_CNT=0
WATCHDOG_TRIP=0
WATCHDOG_REASON="OK"
OVP_CNT=0
LAST_GOOD_ADC_TS=$(date +%s)
LAST_POLL_SEQ=$(read_int "$KMOD_PARAMS/poll_seq" 0)
ADC_STALE_FAULT=0
LOW_VBAT_HOLD=0
LOW_VBAT_ALERT_TS=0
CRIT_UV_CNT=0
THROTTLE_ACTIVE=0
PREV_LOW_POWER="0"
TICK=0
# Ensure CPU frequencies are never left clamped from a prior crash/restart
release_emergency_throttle

# Persistent battery cycle tracking + optional cycles.txt seed override
SEED_CYCLES=$(read_cycle_cfg)
PREV_SEED=$(read_int "$CYCLE_SEED_FILE" -1)
CYCLE_CNT=$(read_int "$CYCLE_STATE_FILE" -1)
CHG_ACCUM_UAH=$(read_int "$CHG_ACCUM_FILE" 0)
[ "$CHG_ACCUM_UAH" -lt 0 ] && CHG_ACCUM_UAH=0
if [ -n "$SEED_CYCLES" ] && { [ "$CYCLE_CNT" -lt 0 ] || [ "$SEED_CYCLES" != "$PREV_SEED" ]; }; then
    CYCLE_CNT="$SEED_CYCLES"
    CHG_ACCUM_UAH=0
    echo "$CYCLE_CNT" > "$CYCLE_STATE_FILE" 2>/dev/null
    echo "$CHG_ACCUM_UAH" > "$CHG_ACCUM_FILE" 2>/dev/null
    echo "$SEED_CYCLES" > "$CYCLE_SEED_FILE" 2>/dev/null
    log "Applied cycle seed from cycles.txt: cycle=$CYCLE_CNT"
elif [ "$CYCLE_CNT" -lt 0 ]; then
    CYCLE_CNT=0
    echo "$CYCLE_CNT" > "$CYCLE_STATE_FILE" 2>/dev/null
fi
sync_cycle_sysfs "$CYCLE_CNT"
log "Battery cycle tracking active: cycle=$CYCLE_CNT accum=$((CHG_ACCUM_UAH / 1000))mAh"

read_cpu_stat() {
    awk '/^cpu / {
        tot = $2 + $3 + $4 + $5 + $6 + $7 + $8;
        idle = $5 + $6;
        print tot, idle;
        exit
    }' /proc/stat 2>/dev/null
}

# Seed initial CPU counters
set -- $(read_cpu_stat)
PREV_CPU_TOT=${1:-0}
PREV_CPU_IDLE=${2:-0}

while true; do
    NOW_TS=$(date +%s)
    VBUS=$(read_int "$ADC_DIR/in_voltage1_raw" 0)
    VBAT=$(read_int "$ADC_DIR/in_voltage4_raw" 0)
    CUR_POLL_SEQ=$(read_int "$KMOD_PARAMS/poll_seq" -1)

    # Check ADC freshness (only armed while plugged in so Android deep sleep never false-trips)
    ADC_FRESH=0
    if [ "$VBUS" -lt 4300 ] && [ ! -f "$SIM_STALE_FILE" ]; then
        ADC_FRESH=1
        LAST_GOOD_ADC_TS="$NOW_TS"
        [ "$CUR_POLL_SEQ" -ge 0 ] && LAST_POLL_SEQ="$CUR_POLL_SEQ"
        ADC_STALE_FAULT=0
    elif [ ! -f "$SIM_STALE_FILE" ] && [ "$VBAT" -ge 2500 ] && [ "$VBAT" -le 4800 ]; then
        if [ "$CUR_POLL_SEQ" -lt 0 ] || [ "$CUR_POLL_SEQ" != "$LAST_POLL_SEQ" ]; then
            ADC_FRESH=1
            LAST_GOOD_ADC_TS="$NOW_TS"
            [ "$CUR_POLL_SEQ" -ge 0 ] && LAST_POLL_SEQ="$CUR_POLL_SEQ"
            ADC_STALE_FAULT=0
        fi
    fi

    if [ "$ADC_FRESH" -eq 0 ]; then
        STALE_AGE=$((NOW_TS - LAST_GOOD_ADC_TS))
        if [ "$STALE_AGE" -ge "$ADC_STALE_SEC" ] && [ "$ADC_STALE_FAULT" -eq 0 ]; then
            log "ADC STALE (${STALE_AGE}s >= ${ADC_STALE_SEC}s): spamming VBAT reads for 5s to recover..."
            RECOVERED=0
            r=0
            while [ "$r" -lt "$ADC_RETRY_COUNT" ]; do
                if [ ! -f "$SIM_STALE_FILE" ]; then
                    rv=$(read_int "$ADC_DIR/in_voltage4_raw" 0)
                    cv=$(read_int /sys/class/power_supply/primary_chg/calibrate 0)
                    ns=$(read_int "$KMOD_PARAMS/poll_seq" -1)
                    if [ "$rv" -ge 2500 ] && [ "$rv" -le 4800 ] && [ "$cv" -ge 2500 ] && [ "$cv" -le 4800 ]; then
                        if [ "$ns" -lt 0 ] || [ "$ns" != "$LAST_POLL_SEQ" ]; then
                            VBAT="$rv"
                            LAST_GOOD_ADC_TS=$(date +%s)
                            [ "$ns" -ge 0 ] && LAST_POLL_SEQ="$ns"
                            RECOVERED=1
                            log "ADC RECOVERED during 5s spam retry (attempt $((r + 1)): vbat=${rv}mV cal=${cv}mV)"
                            break
                        fi
                    fi
                fi
                r=$((r + 1))
                sleep 0.25 2>/dev/null || sleep 1
            done
            if [ "$RECOVERED" -eq 0 ]; then
                ADC_STALE_FAULT=1
                log "ADC STALE PERSISTED after 5s spam retry -> cutting charging"
            fi
        fi
    fi
    IBUS=$(read_int "$ADC_DIR/in_current5_raw" 0)
    IBAT_BUCK=$(read_int "$ADC_DIR/in_current6_raw" 0)
    ENGINE=$(read_int "$CMS_ENGINE" 0)
    FCHG_ACTIVE=0
    if { [ "$ENGINE" -ge 2 ] || [ "$VBUS" -ge 6500 ]; } && [ "$IBUS" -lt 200 ]; then
        # Direct 2:1 charge-pump mode (MT6379 buck bypassed): estimate cell current from hardware IBUS (~1.95x)
        HW_IBUS=$(read_int "$CMS_IBUS" 0)
        [ "$HW_IBUS" -lt 0 ] && HW_IBUS=0
        if [ "$HW_IBUS" -ge 100 ] || [ "$ENGINE" -ge 2 ]; then
            FCHG_ACTIVE=1
            IBAT_CP=$((HW_IBUS * 195 / 100))
        else
            IBAT_CP=0
        fi
    else
        IBAT_CP=0
    fi
    TOTAL_IBAT=$((IBAT_BUCK + IBAT_CP))

    # Measure elapsed wall-clock time & CPU utilization for discharge current estimation
    DT=$((NOW_TS - PREV_TS))
    [ "$DT" -lt 1 ] && DT=1
    [ "$DT" -gt 86400 ] && DT=86400
    PREV_TS="$NOW_TS"

    set -- $(read_cpu_stat)
    CUR_CPU_TOT=${1:-0}
    CUR_CPU_IDLE=${2:-0}
    D_TOT=$((CUR_CPU_TOT - PREV_CPU_TOT))
    D_IDLE=$((CUR_CPU_IDLE - PREV_CPU_IDLE))
    PREV_CPU_TOT="$CUR_CPU_TOT"
    PREV_CPU_IDLE="$CUR_CPU_IDLE"
    if [ "$D_TOT" -gt 0 ]; then
        CPU_BUSY_PCT=$(( (D_TOT - D_IDLE) * 100 / D_TOT ))
        [ "$CPU_BUSY_PCT" -lt 0 ] && CPU_BUSY_PCT=0
        [ "$CPU_BUSY_PCT" -gt 100 ] && CPU_BUSY_PCT=100
    else
        CPU_BUSY_PCT=5
    fi

    # Estimate live discharge current when discharging (no hardware discharge shunt on PD2502)
    BL_CUR=$(read_int "$BL_FILE" 0)
    if [ "$VBUS" -lt 4300 ] || [ "$WATCHDOG_TRIP" -eq 1 ]; then
        if [ "$BL_CUR" -gt 0 ]; then
            BL_MA=$((120 + (BL_CUR * 420) / BL_MAX))
            BASE_MA=140
        else
            BL_MA=0
            BASE_MA=60
        fi
        CPU_MA=$((CPU_BUSY_PCT * 12))
        EST_DISCH_MA=$((BASE_MA + BL_MA + CPU_MA))
        [ "$EST_DISCH_MA" -lt 30 ] && EST_DISCH_MA=30
        [ "$EST_DISCH_MA" -gt 2500 ] && EST_DISCH_MA=2500
        REPORT_IBAT=$((0 - EST_DISCH_MA))
    else
        EST_DISCH_MA=0
        REPORT_IBAT="$TOTAL_IBAT"
    fi

    DIE_RAW=$(read_int "$ADC_DIR/in_temp8_raw" 90)
    DIE_C=$((DIE_RAW + TEMP8_OFFSET))
    TBAT=$(read_int "$BAT_THERM" 250)
    [ "$TBAT" -lt -200 ] && TBAT=$(read_int "$FG_TEMP" 250)

    # Check if fault simulation is active in kmod
    SIM_V=$(read_int "$KMOD_PARAMS/sim_vbat_mv" 0)
    SIM_I=$(read_int "$KMOD_PARAMS/sim_ibat_ma" 0)
    SIM_T=$(read_int "$KMOD_PARAMS/sim_tbat_deci" -9999)

    EFF_VBAT="$VBAT"
    [ "$SIM_V" -gt 0 ] && EFF_VBAT="$SIM_V"
    EFF_IBAT="$TOTAL_IBAT"
    [ "$SIM_I" -ne 0 ] && EFF_IBAT="$SIM_I"
    EFF_TBAT="$TBAT"
    [ "$SIM_T" -ne -9999 ] && EFF_TBAT="$SIM_T"

    # Feed live signed IBAT into kernel kprobe (positive = charging, negative = discharging)
    if [ -w "$KMOD_PARAMS/ext_ibat_ma" ]; then
        echo "$REPORT_IBAT" > "$KMOD_PARAMS/ext_ibat_ma" 2>/dev/null
    fi

    # Secondary safety watchdog: OVP (2-sample debounce), OCP, OTP
    OVP_LIM="$OVP_CUTOFF_BUCK"
    [ "$FCHG_ACTIVE" -eq 1 ] && OVP_LIM="$OVP_CUTOFF_FCHG"
    EST_CELL_MV="$EFF_VBAT"
    if [ "$FCHG_ACTIVE" -eq 1 ] && [ "$TOTAL_IBAT" -gt 3000 ]; then
        EST_CELL_MV=$((EFF_VBAT - (TOTAL_IBAT * 38) / 1000))
    fi

    if [ "$EFF_VBAT" -ge "$OVP_LIM" ] || { [ "$FCHG_ACTIVE" -eq 1 ] && [ "$EST_CELL_MV" -ge "$OVP_CUTOFF_OCV" ]; }; then
        OVP_CNT=$((OVP_CNT + 1))
    else
        OVP_CNT=0
    fi

    FAULT=""
    if [ "$ADC_STALE_FAULT" -eq 1 ]; then
        FAULT="ADC_STALE"
    elif [ "$OVP_CNT" -ge 2 ] || [ "$SIM_V" -ge "$OVP_LIM" ]; then
        FAULT="OVP(${EFF_VBAT}mV)"
    elif [ "$EFF_IBAT" -ge "$OCP_CUTOFF_MA" ]; then
        FAULT="OCP(${EFF_IBAT}mA)"
    elif [ "$EFF_TBAT" -ge "$MAX_TBAT_DECI" ]; then
        FAULT="OTP_HOT(${EFF_TBAT})"
    elif [ "$EFF_TBAT" -le "$MIN_TBAT_DECI" ]; then
        FAULT="OTP_COLD(${EFF_TBAT})"
    elif [ "$DIE_C" -ge "$MAX_DIE_C" ]; then
        FAULT="DIE_HOT(${DIE_C}C)"
    fi

    if [ -n "$FAULT" ]; then
        if [ "$WATCHDOG_TRIP" -eq 0 ] || [ "$WATCHDOG_REASON" != "$FAULT" ]; then
            log "WATCHDOG TRIP [$FAULT]: cutting charging (CHG_DISABLE=1 CHG_SUSPEND=1 DCHG_DISABLE=1)"
            notify_fault "$FAULT" "Charging stopped for safety (vbat=${EFF_VBAT}mV ibat=${EFF_IBAT}mA tbat=${EFF_TBAT} die=${DIE_C}C)"
        fi
        WATCHDOG_TRIP=1
        WATCHDOG_REASON="$FAULT"
        cut_charging
    elif [ "$WATCHDOG_TRIP" -eq 1 ]; then
        if [ "$ADC_STALE_FAULT" -eq 0 ] && \
           [ "$EFF_VBAT" -le "$OVP_RESUME_MV" ] && \
           [ "$EFF_IBAT" -le "$OCP_RESUME_MA" ] && \
           [ "$EFF_TBAT" -ge "$RESUME_TBAT_LO" ] && [ "$EFF_TBAT" -le "$RESUME_TBAT_HI" ] && \
           [ "$DIE_C" -le "$RESUME_DIE_C" ]; then
            WATCHDOG_TRIP=0
            WATCHDOG_REASON="OK"
            restore_native_charging
            log "WATCHDOG CLEARED: vbat=${EFF_VBAT}mV ibat=${EFF_IBAT}mA tbat=${EFF_TBAT} die=${DIE_C}C -> native charging restored"
            notify_cleared "Fault cleared (vbat=${EFF_VBAT}mV tbat=${EFF_TBAT} die=${DIE_C}C). Charging resumed."
        else
            cut_charging
        fi
    fi

    # Unlimit INTELL_CHG_EVENT's 2700 mA cap on USER_IBAT (with thermal throttle when warm)
    if [ "$WATCHDOG_TRIP" -eq 0 ]; then
        if [ "$EFF_TBAT" -ge "$WARM_TBAT_DECI" ] || [ "$DIE_C" -ge "$WARM_DIE_C" ]; then
            vote_force USER_IBAT "$USER_IBAT_WARM"
        else
            vote_force USER_IBAT "$USER_IBAT_UNLIM"
        fi
    fi

    # Hybrid Coulomb Counter + OCV-anchored SOC for fg_common/fake_soc AND kernel ex_fg_soc
    if [ "$VBAT" -ge 2500 ] && [ "$VBAT" -le 4800 ]; then
        # IR-compensated OCV (positive REPORT_IBAT subtracts IR rise; negative adds IR sag)
        VOCV=$((VBAT - (REPORT_IBAT * R_INT_MOHM) / 1000))
        RAW_SOC=$(ocv_to_soc "$VOCV")
        OCV_UAH=$((RAW_SOC * (FCC_UAH / 100)))

        if [ "$VBUS" -ge 4300 ] && [ "$VBAT" -ge 4470 ] && [ "$TOTAL_IBAT" -lt 200 ]; then
            FULL_CNT=$((FULL_CNT + 1))
            [ "$FULL_CNT" -ge 6 ] && RAW_SOC=100 && OCV_UAH="$FCC_UAH"
        else
            FULL_CNT=0
        fi

        # Initialize Q_UAH from persisted state (if within +-15% of OCV) or OCV
        if [ "$Q_UAH" -lt 0 ]; then
            SAVED_Q=$(read_int "$Q_STATE_FILE" -1)
            if [ "$SAVED_Q" -ge 0 ] && [ "$SAVED_Q" -le "$FCC_UAH" ]; then
                SAVED_SOC=$(( (SAVED_Q + 32550) / 65100 ))
                Q_DIFF=$((SAVED_SOC - RAW_SOC))
                if [ "$Q_DIFF" -ge -15 ] && [ "$Q_DIFF" -le 15 ]; then
                    Q_UAH="$SAVED_Q"
                else
                    Q_UAH="$OCV_UAH"
                fi
            else
                Q_UAH="$OCV_UAH"
            fi
            SMOOTH_SOC=$(( (Q_UAH + 32550) / 65100 ))
        else
            # Integrate coulomb count over real elapsed DT
            if [ "$REPORT_IBAT" -lt 0 ] && [ "$DT" -gt 25 ]; then
                # Phone was in deep sleep for (DT - 10)s (~28 mA sleep drain)
                SLEEP_UAH=$(( -28 * (DT - 10) * 1000 / 3600 ))
                AWAKE_UAH=$(( REPORT_IBAT * 10 * 1000 / 3600 ))
                DELTA_UAH=$((SLEEP_UAH + AWAKE_UAH))
            else
                DELTA_UAH=$(( REPORT_IBAT * DT * 1000 / 3600 ))
            fi
            Q_UAH=$((Q_UAH + DELTA_UAH))

            # Accumulate positive charge toward battery cycle count (1 cycle = FCC_UAH)
            if [ "$DELTA_UAH" -gt 0 ]; then
                CHG_ACCUM_UAH=$((CHG_ACCUM_UAH + DELTA_UAH))
                while [ "$CHG_ACCUM_UAH" -ge "$FCC_UAH" ]; do
                    CHG_ACCUM_UAH=$((CHG_ACCUM_UAH - FCC_UAH))
                    CYCLE_CNT=$((CYCLE_CNT + 1))
                    echo "$CYCLE_CNT" > "$CYCLE_STATE_FILE" 2>/dev/null
                    echo "$CHG_ACCUM_UAH" > "$CHG_ACCUM_FILE" 2>/dev/null
                    sync_cycle_sysfs "$CYCLE_CNT"
                    log "Battery cycle incremented -> $CYCLE_CNT"
                done
            fi

            # OCV complementary correction: skip fast pull during high-current FlashCharge
            ERR_UAH=$((OCV_UAH - Q_UAH))
            CC_SOC_NOW=$(( (Q_UAH + 32550) / 65100 ))
            SOC_ERR=$((RAW_SOC - CC_SOC_NOW))
            if [ "$FCHG_ACTIVE" -eq 1 ] || [ "$TOTAL_IBAT" -gt 2000 ]; then
                # High-current FlashCharge: trust hardware coulomb integration, no OCV jump
                :
            elif [ "$RAW_SOC" -le 20 ] || [ "$RAW_SOC" -ge 85 ]; then
                Q_UAH=$((Q_UAH + ERR_UAH / 10))
            elif [ "$SOC_ERR" -ge 5 ] || [ "$SOC_ERR" -le -5 ]; then
                Q_UAH=$((Q_UAH + ERR_UAH / 50))
            fi

            [ "$Q_UAH" -lt 0 ] && Q_UAH=0
            [ "$Q_UAH" -gt "$FCC_UAH" ] && Q_UAH="$FCC_UAH"

            CC_SOC=$(( (Q_UAH + 32550) / 65100 ))
            if [ "$RAW_SOC" -eq 100 ] && [ "$FULL_CNT" -ge 6 ]; then
                SMOOTH_SOC=100
                Q_UAH="$FCC_UAH"
            elif [ "$VBUS" -lt 4300 ]; then
                # Discharging: monotonic downward (never bounce up on load drop)
                [ "$CC_SOC" -lt "$SMOOTH_SOC" ] && SMOOTH_SOC=$((SMOOTH_SOC - 1))
            elif [ "$TOTAL_IBAT" -gt 100 ]; then
                # Charging: monotonic upward
                [ "$CC_SOC" -gt "$SMOOTH_SOC" ] && SMOOTH_SOC=$((SMOOTH_SOC + 1))
            else
                SMOOTH_SOC="$CC_SOC"
            fi
        fi

        if [ "$VOCV" -lt 3350 ] && { [ "$SMOOTH_SOC" -lt 1 ] || [ "$LOW_VBAT_HOLD" -eq 1 ]; }; then
            if [ "$VBAT" -ge 3000 ] || [ "$VBUS" -ge 4300 ]; then
                # Above 3.0V (plugged or unplugged) OR plugged in below 3.0V:
                # Hold at 1%, enforce severe limp-mode throttle, and spam emergency alerts every 10s.
                CRIT_UV_CNT=0
                SMOOTH_SOC=1
                apply_emergency_throttle
                if [ "$LOW_VBAT_HOLD" -eq 0 ] || [ $((NOW_TS - LOW_VBAT_ALERT_TS)) -ge 20 ]; then
                    LOW_VBAT_HOLD=1
                    LOW_VBAT_ALERT_TS="$NOW_TS"
                    log "WARNING: EMERGENCY LOW BATTERY hold active (true soc=0%, reporting 1% + limp-mode throttle: vbat=${VBAT}mV vocv=${VOCV}mV vbus=${VBUS}mV ibat=${REPORT_IBAT}mA)"
                    if [ "$WATCHDOG_TRIP" -eq 0 ]; then
                        notify_fault "EMERGENCY LOW BATTERY" "EMERGENCY LOW BATTERY (below 0%: vbat=${VBAT}mV vocv=${VOCV}mV ibat=${REPORT_IBAT}mA)! Performance severely limited — please plug into a fast wall charger!"
                        (cmd vibrator_manager synced oneshot 500 >/dev/null 2>&1 || true) &
                    fi
                fi
            else
                # Below 3.0V AND unplugged (VBUS < 4300mV): debounce 3 ticks before allowing 0% shutdown
                CRIT_UV_CNT=$((CRIT_UV_CNT + 1))
                if [ "$CRIT_UV_CNT" -ge 3 ]; then
                    LOW_VBAT_HOLD=0
                    SMOOTH_SOC=0
                    release_emergency_throttle
                    log "CRITICAL UNDERVOLTAGE (<3.0V unplugged x${CRIT_UV_CNT}): releasing 1% hold -> 0% shutdown (vbat=${VBAT}mV vocv=${VOCV}mV vbus=${VBUS}mV)"
                else
                    SMOOTH_SOC=1
                    apply_emergency_throttle
                fi
            fi
        else
            CRIT_UV_CNT=0
            if [ "$SMOOTH_SOC" -lt 1 ] && [ "$VOCV" -ge 3350 ]; then
                SMOOTH_SOC=1
            elif [ "$SMOOTH_SOC" -gt 100 ]; then
                SMOOTH_SOC=100
            fi
            if [ "$LOW_VBAT_HOLD" -eq 1 ] && [ "$VOCV" -ge 3350 ]; then
                LOW_VBAT_HOLD=0
                release_emergency_throttle
                log "LOW_VBAT_HOLD cleared: vbat=${VBAT}mV vocv=${VOCV}mV soc=${SMOOTH_SOC}%"
                [ "$WATCHDOG_TRIP" -eq 0 ] && notify_cleared "Battery recovered above 0% floor (vbat=${VBAT}mV vocv=${VOCV}mV soc=${SMOOTH_SOC}%). Performance restored."
            fi
        fi

        echo "$SMOOTH_SOC" > "$FAKE_SOC" 2>/dev/null
        [ -w "$KMOD_PARAMS/ext_soc" ] && echo "$SMOOTH_SOC" > "$KMOD_PARAMS/ext_soc" 2>/dev/null
        if [ $((TICK % 6)) -eq 0 ]; then
            echo "$Q_UAH" > "$Q_STATE_FILE" 2>/dev/null
            echo "$CHG_ACCUM_UAH" > "$CHG_ACCUM_FILE" 2>/dev/null
            sync_cycle_sysfs "$CYCLE_CNT"
        fi
    fi

    TICK=$((TICK + 1))
    if [ "$TICK" -eq 1 ] || [ $((TICK % 20)) -eq 0 ]; then
        BAT_UV=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)
        log "state=$WATCHDOG_REASON eng=$ENGINE vbus=${VBUS}mV vbat=${VBAT}mV vocv=${VOCV}mV bat_psy=${BAT_UV}uV ibus=${IBUS}mA ibat=${REPORT_IBAT}mA(chg=${IBAT_BUCK}+${IBAT_CP} disch=${EST_DISCH_MA} bl=${BL_CUR} cpu=${CPU_BUSY_PCT}%) tbat=${TBAT} die=${DIE_C}C q=$((Q_UAH / 1000))mAh soc=${SMOOTH_SOC}%(ocv=${RAW_SOC}%) cyc=${CYCLE_CNT}"
    fi

    if [ "$VBUS" -ge 4300 ] || [ "$WATCHDOG_TRIP" -eq 1 ] || [ "$LOW_VBAT_HOLD" -eq 1 ]; then
        sleep 2
    else
        sleep 10
    fi
done
