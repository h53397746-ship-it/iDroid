// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.ValueAnimator;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Outline;
import android.graphics.Paint;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.media.AudioManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewOutlineProvider;
import android.view.animation.DecelerateInterpolator;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * Hardware-accelerated, zero-lag Dynamic Island overlay for iPhone guests.
 * Runs exclusively on Android's UI RenderNode compositor (never locking SurfaceFlinger
 * or PanelView's drawLock). When collapsed, its View bounds fit the compact top pill so
 * 99%+ of screen touches bypass it completely and go straight to iOS.
 */
final class DynamicIslandView extends FrameLayout {
    static final String PREF = "dynamic_island";
    private static final long AUTO_COLLAPSE_MS = 4500L;
    private static final long EXPAND_REFRESH_MS = 1200L;

    private final PanelView panel;
    private final MainActivity activity;
    private final SharedPreferences prefs;
    private final float density;
    private final Handler uiHandler = new Handler(Looper.getMainLooper());

    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint accentPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint textPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint lensPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RectF drawRect = new RectF();

    private final Rect lastPanelBounds = new Rect();
    private boolean landscapeOrHidden;
    private boolean pipHidden;
    private boolean enabled = true;
    private boolean expanded;
    private float expandFraction; // 0 = compact pill, 1 = expanded card
    private ValueAnimator animator;

    private int batteryPct = -1;
    private boolean batteryCharging;
    private String callState = "idle";
    private boolean torchOn;

    // Compact UI badge text cached outside onDraw (zero allocations per frame).
    private String compactLabel = "";
    private int compactAccentColor = 0xFF30D158;

    private final LinearLayout expandedContent;
    private final TextView titleView;
    private final TextView statusView;
    private final Button callPrimaryBtn;
    private final Button torchBtn;

    private final BroadcastReceiver batteryReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            refreshLiveState();
        }
    };
    private boolean receiverRegistered;

    private final SharedPreferences.OnSharedPreferenceChangeListener prefChanged = (p, key) -> {
        if (key == null || PREF.equals(key)) reloadPref();
    };

    private final Runnable collapseTask = this::collapse;
    private final Runnable expandedTick = new Runnable() {
        @Override
        public void run() {
            if (!expanded) return;
            refreshLiveState();
            uiHandler.postDelayed(this, EXPAND_REFRESH_MS);
        }
    };

    DynamicIslandView(MainActivity activity, PanelView panel) {
        super(activity);
        this.activity = activity;
        this.panel = panel;
        this.density = activity.getResources().getDisplayMetrics().density;
        this.prefs = activity.getSharedPreferences("panel", Context.MODE_PRIVATE);

        setWillNotDraw(false);
        setClipToOutline(true);
        setOutlineProvider(new ViewOutlineProvider() {
            @Override
            public void getOutline(View view, Outline outline) {
                int w = view.getWidth();
                int h = view.getHeight();
                if (w <= 0 || h <= 0) return;
                float r = expanded || expandFraction > 0.25f ? dp(26) : h / 2f;
                outline.setRoundRect(0, 0, w, h, Math.min(r, Math.min(w, h) / 2f));
            }
        });

        fillPaint.setColor(0xFF000000);
        fillPaint.setStyle(Paint.Style.FILL);
        strokePaint.setColor(0x30FFFFFF);
        strokePaint.setStyle(Paint.Style.STROKE);
        strokePaint.setStrokeWidth(Math.max(1f, density));
        accentPaint.setStyle(Paint.Style.FILL);
        textPaint.setColor(0xFFF2F2F7);
        textPaint.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        textPaint.setTextSize(11.5f * density);
        textPaint.setTextAlign(Paint.Align.LEFT);
        lensPaint.setColor(0xFF141824);
        lensPaint.setStyle(Paint.Style.FILL);

        expandedContent = new LinearLayout(activity);
        expandedContent.setOrientation(LinearLayout.VERTICAL);
        expandedContent.setPadding(dp(16), dp(12), dp(16), dp(12));
        expandedContent.setVisibility(GONE);
        expandedContent.setAlpha(0f);

        titleView = new TextView(activity);
        titleView.setText(R.string.island_model_badge);
        titleView.setTextColor(0xFFF2F2F7);
        titleView.setTextSize(13f);
        titleView.setTypeface(Typeface.DEFAULT_BOLD);
        expandedContent.addView(titleView);

        statusView = new TextView(activity);
        statusView.setTextColor(0xFFA1A1AA);
        statusView.setTextSize(11.5f);
        statusView.setPadding(0, dp(2), 0, dp(8));
        expandedContent.addView(statusView);

        LinearLayout row = new LinearLayout(activity);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        expandedContent.addView(row, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));

        torchBtn = pillButton(activity.getString(R.string.island_action_torch), v -> {
            if (!TorchLink.toggleHostTorch()) Installer.quickAction(activity, (byte) 'C');
            refreshLiveState();
            resetAutoCollapse();
        });
        row.addView(torchBtn, actionLp(true));

        Button homeBtn = pillButton(activity.getString(R.string.island_action_home), v -> {
            collapse();
            panel.home();
        });
        row.addView(homeBtn, actionLp(false));

        Button appsBtn = pillButton(activity.getString(R.string.island_action_switcher), v -> {
            collapse();
            panel.appSwitcher();
        });
        row.addView(appsBtn, actionLp(false));

        callPrimaryBtn = pillButton(activity.getString(R.string.island_action_controls), v -> {
            if ("ringing".equals(callState)) {
                TelephonyLink.quickControl(activity, "answer", false);
                refreshLiveState();
                resetAutoCollapse();
            } else if ("offhook".equals(callState)) {
                TelephonyLink.quickControl(activity, "end", false);
                refreshLiveState();
                resetAutoCollapse();
            } else {
                collapse();
                Installer.quickAction(activity, (byte) 'C');
            }
        });
        row.addView(callPrimaryBtn, actionLp(false));

        addView(expandedContent, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));

        setOnClickListener(v -> {
            performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK);
            if (expanded) collapse();
            else expand();
        });

        reloadPref();
        refreshLiveState();
    }

    private LinearLayout.LayoutParams actionLp(boolean first) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(34), 1f);
        if (!first) lp.leftMargin = dp(6);
        return lp;
    }

    private Button pillButton(String label, OnClickListener listener) {
        Button b = new Button(activity);
        b.setAllCaps(false);
        b.setText(label);
        b.setTextSize(11.5f);
        b.setTextColor(0xFFFFFFFF);
        b.setPadding(dp(4), 0, dp(4), 0);
        b.setBackgroundTintList(android.content.res.ColorStateList.valueOf(0xFF262629));
        b.setOnClickListener(listener);
        return b;
    }

    private int dp(int v) {
        return Math.round(v * density);
    }

    private void reloadPref() {
        enabled = prefs.getBoolean(PREF, true);
        if (!enabled) collapseImmediate();
        updateVisibility();
        applyGeometry();
    }

    void setPipHidden(boolean hidden) {
        if (pipHidden == hidden) return;
        pipHidden = hidden;
        if (hidden) collapseImmediate();
        updateVisibility();
    }

    boolean isExpanded() {
        return expanded;
    }

    void syncBounds(PanelView source) {
        RectF r = new RectF();
        source.screen(r);
        Rect next = new Rect();
        r.round(next);
        boolean landscape = next.width() > next.height();
        if (next.equals(lastPanelBounds) && landscape == landscapeOrHidden) return;
        lastPanelBounds.set(next);
        landscapeOrHidden = landscape;
        if (landscape) collapseImmediate();
        updateVisibility();
        applyGeometry();
    }

    private void updateVisibility() {
        boolean show = enabled && !pipHidden && !landscapeOrHidden && !lastPanelBounds.isEmpty();
        setVisibility(show ? VISIBLE : GONE);
    }

    void refreshLiveState() {
        int pct = BatteryLink.cachedPercent;
        boolean chg = BatteryLink.cachedCharging;
        String cs = TelephonyLink.quickCallState(activity);
        boolean torch = TorchLink.isTorchOn();

        boolean changed = (pct != batteryPct) || (chg != batteryCharging)
                || !cs.equals(callState) || (torch != torchOn);
        batteryPct = pct;
        batteryCharging = chg;
        callState = cs;
        torchOn = torch;

        if ("ringing".equals(cs)) {
            compactLabel = activity.getString(R.string.island_call_ringing);
            compactAccentColor = 0xFF30D158;
            callPrimaryBtn.setText(R.string.island_action_answer);
            callPrimaryBtn.setBackgroundTintList(android.content.res.ColorStateList.valueOf(0xFF248A3D));
        } else if ("offhook".equals(cs)) {
            compactLabel = activity.getString(R.string.island_call_active);
            compactAccentColor = 0xFF30D158;
            callPrimaryBtn.setText(R.string.island_action_end);
            callPrimaryBtn.setBackgroundTintList(android.content.res.ColorStateList.valueOf(0xFFD70015));
        } else if (chg && pct >= 0) {
            compactLabel = pct + "%";
            compactAccentColor = 0xFF30D158;
            callPrimaryBtn.setText(R.string.island_action_controls);
            callPrimaryBtn.setBackgroundTintList(android.content.res.ColorStateList.valueOf(0xFF262629));
        } else {
            compactLabel = "";
            compactAccentColor = 0xFF30D158;
            callPrimaryBtn.setText(R.string.island_action_controls);
            callPrimaryBtn.setBackgroundTintList(android.content.res.ColorStateList.valueOf(0xFF262629));
        }

        torchBtn.setBackgroundTintList(android.content.res.ColorStateList.valueOf(
                torchOn ? 0xFFFF9F0A : 0xFF262629));
        torchBtn.setTextColor(torchOn ? 0xFF000000 : 0xFFFFFFFF);

        AudioManager am = activity.getSystemService(AudioManager.class);
        String ringer = (am != null && am.getRingerMode() != AudioManager.RINGER_MODE_NORMAL) ? "Silent" : "Ring";
        String bat = pct >= 0
                ? activity.getString(chg ? R.string.island_charging : R.string.island_battery, pct)
                : "";
        if (!"idle".equals(cs)) {
            statusView.setText(compactLabel + (bat.isEmpty() ? "" : " · " + bat));
        } else {
            statusView.setText((bat.isEmpty() ? "Ready" : bat) + " · " + ringer);
        }

        if (changed) {
            applyGeometry();
            invalidate();
        }
    }

    private void expand() {
        if (expanded) return;
        expanded = true;
        refreshLiveState();
        expandedContent.setVisibility(VISIBLE);
        animateFraction(1f);
        resetAutoCollapse();
        uiHandler.removeCallbacks(expandedTick);
        uiHandler.postDelayed(expandedTick, EXPAND_REFRESH_MS);
    }

    void collapse() {
        uiHandler.removeCallbacks(collapseTask);
        uiHandler.removeCallbacks(expandedTick);
        if (!expanded && expandFraction == 0f) return;
        expanded = false;
        animateFraction(0f);
    }

    private void collapseImmediate() {
        uiHandler.removeCallbacks(collapseTask);
        uiHandler.removeCallbacks(expandedTick);
        if (animator != null) animator.cancel();
        expanded = false;
        expandFraction = 0f;
        expandedContent.setAlpha(0f);
        expandedContent.setVisibility(GONE);
        applyGeometry();
    }

    private void resetAutoCollapse() {
        uiHandler.removeCallbacks(collapseTask);
        uiHandler.postDelayed(collapseTask, AUTO_COLLAPSE_MS);
    }

    private void animateFraction(float target) {
        if (animator != null) animator.cancel();
        setLayerType(LAYER_TYPE_HARDWARE, null);
        animator = ValueAnimator.ofFloat(expandFraction, target);
        animator.setDuration(target > 0.5f ? 260L : 200L);
        animator.setInterpolator(new DecelerateInterpolator(1.6f));
        animator.addUpdateListener(anim -> {
            expandFraction = (float) anim.getAnimatedValue();
            expandedContent.setAlpha(Math.max(0f, (expandFraction - 0.35f) / 0.65f));
            applyGeometry();
            invalidateOutline();
            invalidate();
        });
        animator.addListener(new AnimatorListenerAdapter() {
            @Override
            public void onAnimationEnd(Animator animation) {
                setLayerType(LAYER_TYPE_NONE, null);
                if (!expanded) {
                    expandedContent.setVisibility(GONE);
                    expandedContent.setAlpha(0f);
                }
                invalidateOutline();
            }
        });
        animator.start();
    }

    private void applyGeometry() {
        if (lastPanelBounds.isEmpty() || landscapeOrHidden || !enabled) return;
        float panelW = lastPanelBounds.width();
        float baseCompactW = Math.min(dp(172), Math.max(dp(110), panelW * 0.31f));
        float wideCompactW = compactLabel.isEmpty() ? baseCompactW : Math.min(dp(208), baseCompactW + dp(46));
        float expandedW = Math.min(dp(336), Math.max(dp(260), panelW * 0.88f));

        float compactH = Math.max(dp(28), Math.min(dp(34), panelW * 0.082f));
        float expandedH = dp(104);

        float curW = wideCompactW + (expandedW - wideCompactW) * expandFraction;
        float curH = compactH + (expandedH - compactH) * expandFraction;

        int left = Math.round(lastPanelBounds.centerX() - curW / 2f);
        int top = lastPanelBounds.top + Math.max(dp(8), Math.round(panelW * 0.025f));

        FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) getLayoutParams();
        if (lp == null) {
            lp = new FrameLayout.LayoutParams(Math.round(curW), Math.round(curH));
            lp.gravity = Gravity.TOP | Gravity.LEFT;
        }
        int rw = Math.round(curW);
        int rh = Math.round(curH);
        if (lp.width != rw || lp.height != rh || lp.leftMargin != left || lp.topMargin != top) {
            lp.width = rw;
            lp.height = rh;
            lp.leftMargin = left;
            lp.topMargin = top;
            lp.gravity = Gravity.TOP | Gravity.LEFT;
            setLayoutParams(lp);
        }
    }

    @Override
    public boolean onInterceptTouchEvent(MotionEvent ev) {
        // When collapsed, capture the tap to expand instead of letting child views take it.
        return !expanded;
    }

    @Override
    protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        prefs.registerOnSharedPreferenceChangeListener(prefChanged);
        if (!receiverRegistered) {
            IntentFilter f = new IntentFilter(Intent.ACTION_BATTERY_CHANGED);
            if (Build.VERSION.SDK_INT >= 33) {
                activity.registerReceiver(batteryReceiver, f, Context.RECEIVER_NOT_EXPORTED);
            } else {
                activity.registerReceiver(batteryReceiver, f);
            }
            receiverRegistered = true;
        }
        refreshLiveState();
    }

    @Override
    protected void onDetachedFromWindow() {
        uiHandler.removeCallbacksAndMessages(null);
        prefs.unregisterOnSharedPreferenceChangeListener(prefChanged);
        if (receiverRegistered) {
            try {
                activity.unregisterReceiver(batteryReceiver);
            } catch (IllegalArgumentException ignored) { }
            receiverRegistered = false;
        }
        super.onDetachedFromWindow();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        float w = getWidth();
        float h = getHeight();
        if (w <= 0 || h <= 0) return;
        float radius = expanded || expandFraction > 0.25f ? dp(26) : h / 2f;
        float inset = Math.max(0.5f, density * 0.5f);
        drawRect.set(inset, inset, w - inset, h - inset);
        canvas.drawRoundRect(drawRect, radius, radius, fillPaint);
        canvas.drawRoundRect(drawRect, radius, radius, strokePaint);

        if (expandFraction < 0.3f) {
            float cy = h / 2f;
            float lensR = Math.max(dp(4), h * 0.16f);
            float lensX = compactLabel.isEmpty() ? w - dp(18) : dp(17);
            canvas.drawCircle(lensX, cy, lensR, lensPaint);

            if (!compactLabel.isEmpty()) {
                accentPaint.setColor(compactAccentColor);
                float dotR = dp(3);
                canvas.drawCircle(w - dp(15), cy, dotR, accentPaint);
                textPaint.setAlpha(Math.round(255 * (1f - expandFraction / 0.3f)));
                textPaint.setTextAlign(Paint.Align.RIGHT);
                float baseline = cy - (textPaint.descent() + textPaint.ascent()) / 2f;
                canvas.drawText(compactLabel, w - dp(23), baseline, textPaint);
                textPaint.setAlpha(255);
            }
        }
    }
}
