package com.egorf.mt6379diag;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.media.AudioManager;
import android.media.ToneGenerator;
import android.os.Build;

import java.lang.reflect.Constructor;
import java.lang.reflect.Method;

public class FaultReceiver extends BroadcastReceiver {

    private static final String CHANNEL_ID = "mt6379_faults";
    private static final String CHANNEL_NAME = "MT6379 Charging Safety Alerts";
    private static final int NOTIF_ID = 6379;

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null) return;
        String action = intent.getAction();
        String fault = intent.getStringExtra("fault");
        String detail = intent.getStringExtra("detail");
        if (fault == null) fault = "UNKNOWN";
        if (detail == null) detail = "";

        boolean cleared = "com.egorf.mt6379diag.ACTION_CLEARED".equals(action);
        String title = cleared
            ? "MT6379 Charging Restored"
            : ("MT6379 Fault: " + fault);
        String body = detail.isEmpty()
            ? (cleared ? "Charging safety fault cleared; native charging resumed." : "Charging was cut for safety.")
            : detail;

        NotificationManager nm = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm == null) return;

        Intent openIntent = new Intent(context, MainActivity.class);
        openIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        int piFlags = PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= 23 ? 0x04000000 /* FLAG_IMMUTABLE */ : 0);
        PendingIntent pi = PendingIntent.getActivity(context, 0, openIntent, piFlags);

        Notification notif = buildNotification(context, nm, title, body, pi, !cleared);
        if (notif != null) {
            nm.notify(NOTIF_ID, notif);
        }

        if (!cleared) {
            playAlarmBeep(context);
        }
    }

    private void playAlarmBeep(final Context ctx) {
        final PendingResult pr = goAsync();
        new Thread(new Runnable() {
            @Override
            public void run() {
                AudioManager am = (AudioManager) ctx.getSystemService(Context.AUDIO_SERVICE);
                int origVol = -1;
                boolean bumped = false;
                ToneGenerator tg = null;
                try {
                    if (am != null) {
                        int maxVol = am.getStreamMaxVolume(AudioManager.STREAM_ALARM);
                        origVol = am.getStreamVolume(AudioManager.STREAM_ALARM);
                        int minAudible = Math.max(1, maxVol / 3);
                        if (origVol < minAudible) {
                            try {
                                am.setStreamVolume(AudioManager.STREAM_ALARM, minAudible, 0);
                                bumped = true;
                            } catch (Throwable ignored) {}
                        }
                    }
                    tg = new ToneGenerator(AudioManager.STREAM_ALARM, 90);
                    Thread.sleep(120);
                    for (int i = 0; i < 3; i++) {
                        tg.startTone(ToneGenerator.TONE_SUP_ERROR, 220);
                        Thread.sleep(250);
                        tg.stopTone();
                        if (i < 2) Thread.sleep(220);
                    }
                } catch (Throwable ignored) {
                } finally {
                    if (tg != null) {
                        try { tg.release(); } catch (Throwable ignored) {}
                    }
                    if (bumped && am != null && origVol >= 0) {
                        try { am.setStreamVolume(AudioManager.STREAM_ALARM, origVol, 0); } catch (Throwable ignored) {}
                    }
                    try { pr.finish(); } catch (Throwable ignored) {}
                }
            }
        }).start();
    }

    private Notification buildNotification(Context ctx, NotificationManager nm,
                                           String title, String body,
                                           PendingIntent pi, boolean ongoing) {
        try {
            Notification.Builder b;
            if (Build.VERSION.SDK_INT >= 26) {
                // Create NotificationChannel via reflection (compiled against API 23 jar)
                Class<?> chCls = Class.forName("android.app.NotificationChannel");
                Constructor<?> chCtor = chCls.getConstructor(String.class, CharSequence.class, int.class);
                Object ch = chCtor.newInstance(CHANNEL_ID, CHANNEL_NAME, 4 /* IMPORTANCE_HIGH */);
                Method createCh = NotificationManager.class.getMethod("createNotificationChannel", chCls);
                createCh.invoke(nm, ch);

                Constructor<Notification.Builder> bCtor =
                    Notification.Builder.class.getConstructor(Context.class, String.class);
                b = bCtor.newInstance(ctx, CHANNEL_ID);
            } else {
                b = new Notification.Builder(ctx);
            }

            b.setSmallIcon(android.R.drawable.ic_dialog_alert)
             .setContentTitle(title)
             .setContentText(body)
             .setStyle(new Notification.BigTextStyle().bigText(body))
             .setContentIntent(pi)
             .setAutoCancel(!ongoing)
             .setOngoing(ongoing)
             .setPriority(Notification.PRIORITY_HIGH);
            return b.build();
        } catch (Throwable t) {
            return null;
        }
    }
}
