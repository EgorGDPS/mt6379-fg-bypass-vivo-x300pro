package com.egorf.mt6379diag;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MainActivity extends Activity {

    private static final int BG_DARK = 0xFF0E1117;
    private static final int CARD_BG = 0xFF161B22;
    private static final int CARD_BORDER = 0xFF30363D;
    private static final int TEXT_MAIN = 0xFFE6EDF3;
    private static final int TEXT_MUTED = 0xFF8B949E;
    private static final int ACCENT_GREEN = 0xFF3FB950;
    private static final int ACCENT_AMBER = 0xFFD29922;
    private static final int ACCENT_RED = 0xFFF85149;
    private static final int ACCENT_BLUE = 0xFF58A6FF;

    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    private TextView tvStatusBadge;
    private TextView tvSubtitle;
    private TextView tvPowerSummary;
    private TextView tvVoltageSummary;
    private TextView tvTempSummary;
    private TextView tvModuleInfo;
    private TextView tvVotables;
    private TextView tvLog;
    private Button btnPause;

    private boolean autoRefresh = true;
    private String lastReport = "";

    private final Runnable refreshTick = new Runnable() {
        @Override
        public void run() {
            if (autoRefresh) {
                fetchDiagnostics();
                uiHandler.postDelayed(this, 2000);
            }
        }
    };

    private static final String DIAG_SCRIPT =
        "ADC=''; for d in /sys/bus/iio/devices/iio:device*; do " +
        "  case \"$(cat \"$d/name\" 2>/dev/null)\" in *mt6379*:adc) ADC=\"$d\"; break;; esac; " +
        "done; " +
        "echo \"KMOD=$(lsmod 2>/dev/null | grep -q '^mt6379_vbat_hook ' && echo 1 || echo 0)\"; " +
        "echo \"PID=$(pgrep -f fg_bypassd.sh 2>/dev/null | head -n 1)\"; " +
        "echo \"VER=$(sed -n 's/^version=//p' /data/adb/modules/mt6379_fg_bypass/module.prop 2>/dev/null)\"; " +
        "if [ -n \"$ADC\" ]; then " +
        "  echo \"VBUS=$(cat $ADC/in_voltage1_raw 2>/dev/null)\"; " +
        "  echo \"VBAT=$(cat $ADC/in_voltage4_raw 2>/dev/null)\"; " +
        "  echo \"IBUS=$(cat $ADC/in_current5_raw 2>/dev/null)\"; " +
        "  echo \"IBAT=$(cat $ADC/in_current6_raw 2>/dev/null)\"; " +
        "  RAW_T=$(cat $ADC/in_temp8_raw 2>/dev/null); OFF_T=$(cat $ADC/in_temp8_offset 2>/dev/null); " +
        "  [ -n \"$RAW_T\" ] && [ -n \"$OFF_T\" ] && echo \"DIE_C=$((RAW_T + OFF_T))\"; " +
        "fi; " +
        "echo \"FG_VBAT=$(cat /sys/class/power_supply/fg_sh366101/voltage_now 2>/dev/null)\"; " +
        "echo \"FG_IBAT=$(cat /sys/class/power_supply/fg_sh366101/current_now 2>/dev/null)\"; " +
        "echo \"FG_SOC=$(cat /sys/class/power_supply/fg_sh366101/capacity 2>/dev/null)\"; " +
        "echo \"BAT_UV=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)\"; " +
        "echo \"BAT_CAP=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)\"; " +
        "echo \"BAT_STAT=$(cat /sys/class/power_supply/battery/status 2>/dev/null)\"; " +
        "echo \"CHG_STAT=$(cat /sys/class/power_supply/primary_chg/status 2>/dev/null)\"; " +
        "echo \"AICR=$(cat /sys/class/power_supply/primary_chg/input_current_limit 2>/dev/null)\"; " +
        "echo \"FCC=$(cat /sys/class/power_supply/primary_chg/constant_charge_current 2>/dev/null)\"; " +
        "echo \"FV=$(cat /sys/class/power_supply/primary_chg/constant_charge_voltage 2>/dev/null)\"; " +
        "echo \"TBAT=$(cat /sys/class/cms_class/bat_therm 2>/dev/null)\"; " +
        "echo \"TCHG=$(cat /sys/class/cms_class/chg_ic_temp 2>/dev/null)\"; " +
        "echo \"CMS_EN=$(cat /sys/class/cms_class/cms_enable 2>/dev/null)\"; " +
        "echo \"CMS_HLTH=$(cat /sys/class/cms_class/health_status 2>/dev/null)\"; " +
        "echo \"ENGINE=$(cat /sys/class/cms_class/engine 2>/dev/null)\"; " +
        "echo \"CMS_IBUS=$(cat /sys/class/cms_class/ibus 2>/dev/null)\"; " +
        "echo \"---VOTABLES---\"; " +
        "for v in CHG_DISABLE CHG_SUSPEND DCHG_DISABLE HCHG_DISABLE USER_IBUS USER_IBAT USB_ICL FCC FV; do " +
        "  [ -r /sys/kernel/debug/pmic-votable/$v/status ] && echo \"$v: $(grep 'effective=' /sys/kernel/debug/pmic-votable/$v/status | sed 's/.*effective=//')\"; " +
        "done; " +
        "echo \"---LOG---\"; " +
        "tail -n 12 /data/adb/mt6379_fg_bypass.log 2>/dev/null || echo '(no log)'; ";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        Window w = getWindow();
        w.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS);
        w.setStatusBarColor(BG_DARK);
        w.setNavigationBarColor(BG_DARK);

        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(BG_DARK);
        scroll.setFillViewport(true);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(16);
        root.setPadding(pad, dp(42), pad, dp(24));

        // Header
        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);

        TextView title = new TextView(this);
        title.setText("MT6379 Charge Diag");
        title.setTextColor(TEXT_MAIN);
        title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 22);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        LinearLayout.LayoutParams titleLp = new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f);
        header.addView(title, titleLp);

        tvStatusBadge = new TextView(this);
        tvStatusBadge.setText("LOADING");
        tvStatusBadge.setTextColor(Color.WHITE);
        tvStatusBadge.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        tvStatusBadge.setTypeface(Typeface.DEFAULT_BOLD);
        tvStatusBadge.setPadding(dp(10), dp(4), dp(10), dp(4));
        tvStatusBadge.setBackground(makeRounded(ACCENT_AMBER, 0, dp(12)));
        header.addView(tvStatusBadge);
        root.addView(header);

        tvSubtitle = new TextView(this);
        tvSubtitle.setText("vivo X300 Pro • PMIC ADC Kernel Hook");
        tvSubtitle.setTextColor(TEXT_MUTED);
        tvSubtitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        tvSubtitle.setPadding(0, dp(4), 0, dp(14));
        root.addView(tvSubtitle);

        // Action buttons
        LinearLayout btnRow = new LinearLayout(this);
        btnRow.setOrientation(LinearLayout.HORIZONTAL);
        btnRow.setPadding(0, 0, 0, dp(14));

        Button btnRefresh = makeButton("Refresh", ACCENT_BLUE);
        btnRefresh.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { fetchDiagnostics(); }
        });

        btnPause = makeButton("Pause", 0xFF30363D);
        btnPause.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                autoRefresh = !autoRefresh;
                btnPause.setText(autoRefresh ? "Pause" : "Resume");
                uiHandler.removeCallbacks(refreshTick);
                if (autoRefresh) uiHandler.post(refreshTick);
            }
        });

        Button btnCopy = makeButton("Copy", 0xFF30363D);
        btnCopy.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
                if (cm != null) {
                    cm.setPrimaryClip(ClipData.newPlainText("MT6379 Diag", lastReport));
                    Toast.makeText(MainActivity.this, "Diagnostics copied", Toast.LENGTH_SHORT).show();
                }
            }
        });

        Button btnRestart = makeButton("Restart", 0xFF8B2E2E);
        btnRestart.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { restartDaemon(); }
        });

        addBtn(btnRow, btnRefresh, true);
        addBtn(btnRow, btnPause, true);
        addBtn(btnRow, btnCopy, true);
        addBtn(btnRow, btnRestart, false);
        root.addView(btnRow);

        // Cards
        tvPowerSummary = addCard(root, "POWER & CHARGING");
        tvVoltageSummary = addCard(root, "VOLTAGE & FUEL GAUGE HOOK");
        tvTempSummary = addCard(root, "TEMPERATURES");
        tvModuleInfo = addCard(root, "MODULE & KERNEL STATUS");
        tvVotables = addCard(root, "PMIC VOTABLES");
        tvLog = addCard(root, "DAEMON LOG (/data/adb/mt6379_fg_bypass.log)");

        scroll.addView(root);
        setContentView(scroll);
    }

    @Override
    protected void onResume() {
        super.onResume();
        uiHandler.removeCallbacks(refreshTick);
        if (autoRefresh) {
            uiHandler.post(refreshTick);
        } else {
            fetchDiagnostics();
        }
    }

    @Override
    protected void onPause() {
        super.onPause();
        uiHandler.removeCallbacks(refreshTick);
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        uiHandler.removeCallbacks(refreshTick);
        executor.shutdownNow();
    }

    private void fetchDiagnostics() {
        executor.execute(new Runnable() {
            @Override
            public void run() {
                final String out = runRootCommand(DIAG_SCRIPT);
                uiHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        renderOutput(out);
                    }
                });
            }
        });
    }

    private void restartDaemon() {
        Toast.makeText(this, "Restarting fg_bypassd...", Toast.LENGTH_SHORT).show();
        executor.execute(new Runnable() {
            @Override
            public void run() {
                runRootCommand(
                    "pkill -f fg_bypassd.sh 2>/dev/null; sleep 1; " +
                    "nohup /system/bin/sh /data/adb/modules/mt6379_fg_bypass/fg_bypassd.sh </dev/null > /data/adb/mt6379_fg_bypass.log 2>&1 & " +
                    "echo $! > /data/adb/mt6379_fg_bypass.pid"
                );
                uiHandler.postDelayed(new Runnable() {
                    @Override public void run() { fetchDiagnostics(); }
                }, 1500);
            }
        });
    }

    private String runRootCommand(String cmd) {
        StringBuilder sb = new StringBuilder();
        try {
            Process p = new ProcessBuilder("su", "-c", cmd).redirectErrorStream(true).start();
            BufferedReader br = new BufferedReader(new InputStreamReader(p.getInputStream()));
            String line;
            while ((line = br.readLine()) != null) {
                sb.append(line).append('\n');
            }
            p.waitFor();
        } catch (Exception e) {
            return "ERROR=" + e.getMessage();
        }
        return sb.toString();
    }

    private void renderOutput(String raw) {
        lastReport = raw;
        if (raw == null || raw.trim().isEmpty() || raw.startsWith("ERROR=")) {
            tvStatusBadge.setText("NO ROOT");
            tvStatusBadge.setBackground(makeRounded(ACCENT_RED, 0, dp(12)));
            tvPowerSummary.setText("Root (su) failed or denied.\n" + (raw == null ? "" : raw));
            return;
        }

        Map<String, String> kv = new HashMap<String, String>();
        StringBuilder votables = new StringBuilder();
        StringBuilder logs = new StringBuilder();
        int section = 0; // 0=kv, 1=votables, 2=log

        for (String line : raw.split("\n")) {
            if ("---VOTABLES---".equals(line)) { section = 1; continue; }
            if ("---LOG---".equals(line)) { section = 2; continue; }
            if (section == 0) {
                int eq = line.indexOf('=');
                if (eq > 0) kv.put(line.substring(0, eq), line.substring(eq + 1).trim());
            } else if (section == 1) {
                if (votables.length() > 0) votables.append('\n');
                votables.append(line);
            } else {
                if (logs.length() > 0) logs.append('\n');
                logs.append(line);
            }
        }

        int vbus = parseInt(kv.get("VBUS"), 0);
        int vbat = parseInt(kv.get("VBAT"), 0);
        int ibus = parseInt(kv.get("IBUS"), 0);
        int ibat = parseInt(kv.get("IBAT"), 0);
        int engine = parseInt(kv.get("ENGINE"), 0);
        int cmsIbus = parseInt(kv.get("CMS_IBUS"), 0);
        int totalIbat = ibat + (engine > 0 && cmsIbus > 0 ? (cmsIbus * 195 / 100) : 0);

        double pinW = (vbus * (double) (engine > 0 ? cmsIbus : ibus)) / 1000000.0;
        double pbatW = (vbat * (double) totalIbat) / 1000000.0;

        boolean kmodOk = "1".equals(kv.get("KMOD"));
        String pid = kv.get("PID");
        boolean daemonOk = pid != null && !pid.isEmpty();
        String cmsHlth = kv.get("CMS_HLTH");
        boolean healthOk = "0".equals(cmsHlth);

        if (kmodOk && daemonOk && healthOk) {
            tvStatusBadge.setText("HEALTHY");
            tvStatusBadge.setBackground(makeRounded(ACCENT_GREEN, 0, dp(12)));
        } else if (kmodOk && daemonOk) {
            tvStatusBadge.setText("CMS:" + cmsHlth);
            tvStatusBadge.setBackground(makeRounded(ACCENT_AMBER, 0, dp(12)));
        } else {
            tvStatusBadge.setText("CHECK");
            tvStatusBadge.setBackground(makeRounded(ACCENT_RED, 0, dp(12)));
        }

        String ver = kv.get("VER");
        tvSubtitle.setText("vivo X300 Pro • Module " + (ver == null || ver.isEmpty() ? "?" : ver)
            + " • " + (engine > 0 ? "FlashCharge (eng=" + engine + ")" : "Buck Mode"));

        int aicr = parseInt(kv.get("AICR"), 0) / 1000;
        int fcc = parseInt(kv.get("FCC"), 0) / 1000;
        int fv = parseInt(kv.get("FV"), 0) / 1000;

        tvPowerSummary.setText(String.format(Locale.US,
            "Status : %s  (PMIC: %s)\n" +
            "Input  : %d mV  ×  %d mA  =  %.2f W\n" +
            "Battery: %d mV  ×  %d mA  =  %.2f W\n" +
            "SOC    : %s%%  (FG: %s%%)\n" +
            "Limits : AICR=%d mA  FCC=%d mA  FV=%d mV",
            nz(kv.get("BAT_STAT")), nz(kv.get("CHG_STAT")),
            vbus, (engine > 0 ? cmsIbus : ibus), pinW,
            vbat, totalIbat, pbatW,
            nz(kv.get("BAT_CAP")), nz(kv.get("FG_SOC")),
            aicr, fcc, fv
        ));

        int batMv = parseInt(kv.get("BAT_UV"), 0) / 1000;
        int fgCurrMa = parseInt(kv.get("FG_IBAT"), 0) / 10;
        tvVoltageSummary.setText(String.format(Locale.US,
            "MT6379 ADC VBAT : %d mV\n" +
            "SH366101 Hooked : %s mV  (delta %+d mV)\n" +
            "Android Battery : %d mV\n" +
            "SH366101 IBAT   : %d mA  (Android convention)",
            vbat,
            nz(kv.get("FG_VBAT")), parseInt(kv.get("FG_VBAT"), 0) - vbat,
            batMv,
            fgCurrMa
        ));

        int tbat = parseInt(kv.get("TBAT"), 0);
        int tchg = parseInt(kv.get("TCHG"), 0);
        tvTempSummary.setText(String.format(Locale.US,
            "Battery Cell : %.1f °C   (cutoff 5.0–45.0 °C)\n" +
            "PMIC Die     : %s °C     (cutoff 75 °C)\n" +
            "Charger IC   : %.1f °C",
            tbat / 10.0,
            nz(kv.get("DIE_C")),
            tchg / 10.0
        ));

        tvModuleInfo.setText(String.format(Locale.US,
            "Kernel Hook (mt6379_vbat_hook) : %s\n" +
            "Daemon (fg_bypassd.sh)         : %s\n" +
            "vfcs-cms                       : enable=%s  health=0x%s",
            kmodOk ? "LOADED" : "NOT LOADED",
            daemonOk ? ("RUNNING (PID " + pid + ")") : "STOPPED",
            nz(kv.get("CMS_EN")), nz(cmsHlth)
        ));

        tvVotables.setText(votables.length() > 0 ? votables.toString() : "(debugfs pmic-votable unavailable)");
        tvLog.setText(logs.length() > 0 ? logs.toString() : "(no log)");
    }

    private TextView addCard(LinearLayout parent, String headerText) {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(makeRounded(CARD_BG, CARD_BORDER, dp(10)));
        int p = dp(12);
        card.setPadding(p, p, p, p);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(12);

        TextView hdr = new TextView(this);
        hdr.setText(headerText);
        hdr.setTextColor(ACCENT_BLUE);
        hdr.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11);
        hdr.setTypeface(Typeface.DEFAULT_BOLD);
        hdr.setPadding(0, 0, 0, dp(6));
        card.addView(hdr);

        TextView body = new TextView(this);
        body.setText("...");
        body.setTextColor(TEXT_MAIN);
        body.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        body.setTypeface(Typeface.MONOSPACE);
        body.setLineSpacing(dp(2), 1.0f);
        card.addView(body);

        parent.addView(card, lp);
        return body;
    }

    private Button makeButton(String label, int bgColor) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextColor(Color.WHITE);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setBackground(makeRounded(bgColor, 0, dp(8)));
        b.setPadding(dp(8), dp(8), dp(8), dp(8));
        b.setMinimumHeight(0);
        b.setMinHeight(dp(36));
        return b;
    }

    private void addBtn(LinearLayout row, Button b, boolean marginRight) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f);
        if (marginRight) lp.rightMargin = dp(8);
        row.addView(b, lp);
    }

    private GradientDrawable makeRounded(int fill, int stroke, int radiusPx) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(fill);
        d.setCornerRadius(radiusPx);
        if (stroke != 0) d.setStroke(dp(1), stroke);
        return d;
    }

    private int dp(int v) {
        return (int) TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics());
    }

    private static int parseInt(String s, int def) {
        if (s == null || s.isEmpty()) return def;
        try { return Integer.parseInt(s.trim()); } catch (Exception e) { return def; }
    }

    private static String nz(String s) {
        return (s == null || s.isEmpty()) ? "?" : s;
    }
}
