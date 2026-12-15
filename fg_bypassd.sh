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
OVP_CUTOFF_BUCK=4530  # Buck mode OVP (4.52 V BB20 ceiling + 10 mV ADC margin)
OVP_CUTOFF_FCHG=4580  # 2:1 FlashCharge FFC OVP (allows high-current path IR drop)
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
R_INT_MOHM=75

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') [fg_bypass] $*"
}

notify_fault() {
    am broadcast -n com.egorf.mt6379diag/.FaultReceiver \
        -a com.egorf.mt6379diag.ACTION_FAULT \
        --es fault "$1" --es detail "$2" >/dev/null 2>&1 &
}

notify_cleared() {
    am broadcast -n com.egorf.mt6379diag/.FaultReceiver \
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

log "Starting MT6379 fuel gauge bypass daemon (v3.3 — native VBAT/IBAT/SOC + FlashCharge + stale ADC guard)..."

# Auto-grant notifications and silent Magisk root (policy=2, notification=0) to bundled MT6379 Diag app
pm grant com.egorf.mt6379diag android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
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
FULL_CNT=0
WATCHDOG_TRIP=0
WATCHDOG_REASON="OK"
OVP_CNT=0
LAST_GOOD_ADC_TS=$(date +%s)
LAST_POLL_SEQ=$(read_int "$KMOD_PARAMS/poll_seq" 0)
ADC_STALE_FAULT=0
TICK=0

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
    if [ "$ENGINE" -ge 2 ] && [ "$IBUS" -lt 200 ]; then
        # Direct 2:1 charge-pump mode (MT6379 buck bypassed): estimate cell current from hardware IBUS (~1.95x)
        HW_IBUS=$(read_int "$CMS_IBUS" 0)
        [ "$HW_IBUS" -lt 0 ] && HW_IBUS=0
        IBAT_CP=$((HW_IBUS * 195 / 100))
    else
        IBAT_CP=0
    fi
    TOTAL_IBAT=$((IBAT_BUCK + IBAT_CP))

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

    # Feed live total IBAT into kernel kprobe (positive = charging)
    if [ -w "$KMOD_PARAMS/ext_ibat_ma" ]; then
        echo "$TOTAL_IBAT" > "$KMOD_PARAMS/ext_ibat_ma" 2>/dev/null
    fi

    # Secondary safety watchdog: OVP (2-sample debounce), OCP, OTP
    OVP_LIM="$OVP_CUTOFF_BUCK"
    [ "$ENGINE" -ge 2 ] && OVP_LIM="$OVP_CUTOFF_FCHG"

    if [ "$EFF_VBAT" -ge "$OVP_LIM" ]; then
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

    # OCV -> SOC for fg_common/fake_soc AND kernel ex_fg_soc
    if [ "$VBAT" -ge 2500 ] && [ "$VBAT" -le 4800 ]; then
        if [ "$VBUS" -ge 4300 ] && [ "$TOTAL_IBAT" -gt 0 ]; then
            VOCV=$((VBAT - (TOTAL_IBAT * R_INT_MOHM) / 1000))
        elif [ "$VBUS" -lt 4200 ]; then
            VOCV=$((VBAT + 40))
        else
            VOCV="$VBAT"
        fi

        RAW_SOC=$(ocv_to_soc "$VOCV")

        if [ "$VBUS" -ge 4300 ] && [ "$VBAT" -ge 4470 ] && [ "$TOTAL_IBAT" -lt 200 ]; then
            FULL_CNT=$((FULL_CNT + 1))
            [ "$FULL_CNT" -ge 6 ] && RAW_SOC=100
        else
            FULL_CNT=0
        fi

        if [ "$SMOOTH_SOC" -lt 0 ]; then
            SMOOTH_SOC="$RAW_SOC"
        else
            DIFF=$((RAW_SOC - SMOOTH_SOC))
            if [ "$DIFF" -gt 2 ]; then
                SMOOTH_SOC=$((SMOOTH_SOC + 1))
            elif [ "$DIFF" -lt -2 ]; then
                SMOOTH_SOC=$((SMOOTH_SOC - 1))
            elif [ "$RAW_SOC" -eq 100 ] && [ "$FULL_CNT" -ge 6 ]; then
                SMOOTH_SOC=100
            fi
        fi

        if [ "$SMOOTH_SOC" -lt 1 ] && [ "$VOCV" -ge 3350 ]; then
            SMOOTH_SOC=1
        elif [ "$SMOOTH_SOC" -gt 100 ]; then
            SMOOTH_SOC=100
        fi

        echo "$SMOOTH_SOC" > "$FAKE_SOC" 2>/dev/null
        [ -w "$KMOD_PARAMS/ext_soc" ] && echo "$SMOOTH_SOC" > "$KMOD_PARAMS/ext_soc" 2>/dev/null
    fi

    TICK=$((TICK + 1))
    if [ "$TICK" -eq 1 ] || [ $((TICK % 20)) -eq 0 ]; then
        BAT_UV=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)
        log "state=$WATCHDOG_REASON eng=$ENGINE vbus=${VBUS}mV vbat=${VBAT}mV bat_psy=${BAT_UV}uV ibus=${IBUS}mA ibat=${IBAT_BUCK}+${IBAT_CP}mA tbat=${TBAT} die=${DIE_C}C soc=${SMOOTH_SOC}%"
    fi

    if [ "$VBUS" -ge 4300 ] || [ "$WATCHDOG_TRIP" -eq 1 ]; then
        sleep 2
    else
        sleep 10
    fi
done
