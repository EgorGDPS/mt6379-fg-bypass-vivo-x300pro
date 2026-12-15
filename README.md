# MT6379 PMIC Fuel Gauge Bypass (vivo X300 Pro / PD2502)

Magisk module + kernel kprobe + root diagnostic app for vivo X300 Pro (`MT6993`, Android 16 GKI `6.12.23`) with a faulty motherboard SH366101 fuel gauge circuit (bogus ~5.4–5.8 V OVP / 0 mA / stuck 100% / 125 mAh capacity).

## How It Works
1. **Kernel kprobe module (`mt6379_vbat_hook.ko`):**
   - Polls real MT6379 PMIC ADC `VBAT` every 500 ms in kernel space (`primary_chg` `POWER_SUPPLY_PROP_CALIBRATE`).
   - Hooks `vfcs_sh366101` (`fg_read_volt`, `fg_read_current`, `fg_read_soc`, `fg_read_temperature`, `fg_read_fcc`, `fg_read_rmc`) so Android's native `vfcs-cms`, `vfcs-core`, `vfcs-battery`, and `BatteryService` receive real voltage, current, SOC, and BB20 capacity (`6510 mAh`) with zero `vendor_boot` changes.
   - Enables native 5 V USB, 9 V HV buck, and SC8550V 2:1 FlashCharge.
2. **Supervisor daemon (`fg_bypassd.sh`):**
   - Calibrated for the **vivo BB20** pack (`1ICP6/67/80`, `3.77 V` nominal, `4.52 V` limited charge voltage, `6375 mAh` rated / `6510 mAh` typical).
   - Feeds IR-compensated OCV SOC (`fg_common/fake_soc` and `ex_fg_soc`) and live `IBAT` (buck + 2:1 charge pump) into the kernel hook.
   - Secondary safety watchdog: OVP (`4530 mV` buck / `4580 mV` 2:1 FlashCharge FFC, 2-sample debounce), OCP (`18 A`), cell temp (`5.0–45.0°C`), PMIC die temp (`75°C`), warm throttle (`4000 mA` at `>= 41°C` cell or `>= 65°C` die), and **stale ADC guard** (if no fresh valid `VBAT` / `poll_seq` update for `>= 15 s`, spams reads for `5 s` to recover, then cuts charging).
3. **Bundled root app (`MT6379 Diag`, `com.egorf.mt6379diag`):**
   - Mounted into `/system/priv-app/MT6379Diag/MT6379Diag.apk`.
   - Displays live power (`VBUS × IBUS`, `VBAT × IBAT`), hooked vs ADC voltage delta, temperatures, module/kernel status, `pmic-votable` states, and `/data/adb/mt6379_fg_bypass.log`.
   - Posts high-priority Android **fault notifications** (`FaultReceiver`) whenever the watchdog trips or clears (`OVP`, `OCP`, `OTP`, `DIE_HOT`, `ADC_STALE`).

## Installation
1. Download `mt6379-fg-bypass-magisk.zip` from **Releases**.
2. Flash in **Magisk** → Modules → Install from storage, then reboot.
3. Open **MT6379 Diag** and grant root when prompted.

## Notes
- Built specifically for vivo X300 Pro (`PD2502F_EX`) running Android 16 GKI `6.12.23-android16-5` (`vfcs_sh366101` offsets verified against stock module).
- Fault simulation parameters under `/sys/module/mt6379_vbat_hook/parameters/` (`sim_vbat_mv`, `sim_ibat_ma`, `sim_tbat_deci`) allow testing OVP/OCP/OTP cutoffs safely.
