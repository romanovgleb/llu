package ru.gleb.llushade;

import android.content.Context;
import android.content.res.Configuration;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.util.DisplayMetrics;

/**
 * Renders high-contrast monochrome notification cards for Pixel 4a grayscale shade:
 * - Collapsed (44dp): G5/Gw soft bars | M/R/C dual micro-bars + agents | DS + 7d + Sota pill.
 * - Expanded (156dp): G5/Gw + DS | unbroken 4-icon divider (monitor, T3 bot, CPU/RAM over numbers)
 *   | Mac/ROG/Corp rows | Sota ROG pill + ping-sorted AGY nodes (ms).
 */
public final class QuotaRenderer {

    private static final class Palette {
        final int primary;
        final int secondary;
        final int muted;
        final int dim;
        final int quotaFill;
        final int quotaFillAlert;
        final int cpuFill;
        final int ramFill;
        final int highFill;
        final int trackBg;
        final int trackStroke;
        final int divider;
        final int pillBg;
        final int pillStroke;
        final int pillBadBg;
        final int pillBadFg;

        Palette(boolean dark) {
            if (dark) {
                primary        = 0xFFECECEC;
                secondary      = 0xFFB0B0B0;
                muted          = 0xFF7C7C7C;
                dim            = 0xFF5A5A5A;
                quotaFill      = 0xFFC2C2C2; // softer & calmer than glaring white
                quotaFillAlert = 0xFFF2F2F2;
                cpuFill        = 0xFFD2D2D2;
                ramFill        = 0xFF949494;
                highFill       = 0xFFF4F4F4;
                trackBg        = 0x1DFFFFFF;
                trackStroke    = 0x36FFFFFF;
                divider        = 0x29FFFFFF;
                pillBg         = 0x16FFFFFF;
                pillStroke     = 0x30FFFFFF;
                pillBadBg      = 0xFFECECEC;
                pillBadFg      = 0xFF141416;
            } else {
                primary        = 0xFF141414;
                secondary      = 0xFF484848;
                muted          = 0xFF727272;
                dim            = 0xFF9A9A9A;
                quotaFill      = 0xFF444444;
                quotaFillAlert = 0xFF101010;
                cpuFill        = 0xFF303030;
                ramFill        = 0xFF6B6B6B;
                highFill       = 0xFF101010;
                trackBg        = 0x14000000;
                trackStroke    = 0x30000000;
                divider        = 0x24000000;
                pillBg         = 0x10000000;
                pillStroke     = 0x28000000;
                pillBadBg      = 0xFF141414;
                pillBadFg      = 0xFFF4F4F4;
            }
        }
    }

    private static boolean isDark(Context ctx) {
        int night = ctx.getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        return night == Configuration.UI_MODE_NIGHT_YES;
    }

    private static int shadeContentWidthPx(Context ctx) {
        DisplayMetrics dm = ctx.getResources().getDisplayMetrics();
        int w = Math.round(dm.widthPixels - 88f * dm.density);
        int minW = Math.round(280f * dm.density);
        int maxW = Math.round(420f * dm.density);
        return Math.max(minW, Math.min(maxW, w));
    }

    private static Paint textPaint(float textSizePx, int color, Typeface tf, Paint.Align align) {
        Paint p = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.SUBPIXEL_TEXT_FLAG);
        p.setTextSize(textSizePx);
        p.setColor(color);
        p.setTypeface(tf);
        p.setTextAlign(align);
        p.setFontFeatureSettings("tnum");
        return p;
    }

    private static Paint strokePaint(float widthPx, int color) {
        Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        p.setColor(color);
        p.setStyle(Paint.Style.STROKE);
        p.setStrokeWidth(widthPx);
        p.setStrokeCap(Paint.Cap.ROUND);
        p.setStrokeJoin(Paint.Join.ROUND);
        return p;
    }

    private static String fmtPctNum(QuotaModel.Bucket b) {
        if (b == null) return "-";
        int r = (int) Math.round(b.rem);
        return (r <= 15 ? "!" : "") + r;
    }

    private static void drawCapsuleBar(
            Canvas c, float x0, float y0, float x1, float y1,
            double pct, int fillColor, Palette pal, boolean bordered) {
        float h = y1 - y0;
        float r = h / 2f;
        RectF track = new RectF(x0, y0, x1, y1);

        Paint trP = new Paint(Paint.ANTI_ALIAS_FLAG);
        trP.setColor(pal.trackBg);
        trP.setStyle(Paint.Style.FILL);
        c.drawRoundRect(track, r, r, trP);

        if (bordered) {
            Paint stP = strokePaint(Math.max(0.8f, h * 0.14f), pal.trackStroke);
            c.drawRoundRect(track, r, r, stP);
        }

        if (pct > 0) {
            float fw = (float) ((x1 - x0) * Math.min(100.0, Math.max(0.0, pct)) / 100.0);
            fw = Math.max(h, Math.min(x1 - x0, fw));
            Paint flP = new Paint(Paint.ANTI_ALIAS_FLAG);
            flP.setColor(fillColor);
            flP.setStyle(Paint.Style.FILL);
            c.drawRoundRect(new RectF(x0, y0, x0 + fw, y1), r, r, flP);
        }
    }

    private static void drawDot(Canvas c, float cx, float cy, float radius, int color) {
        Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        p.setColor(color);
        p.setStyle(Paint.Style.FILL);
        c.drawCircle(cx, cy, radius, p);
    }

    private static void drawCross(Canvas c, float cx, float cy, float half, float strokeW, int color) {
        Paint p = strokePaint(strokeW, color);
        c.drawLine(cx - half, cy - half, cx + half, cy + half, p);
        c.drawLine(cx + half, cy - half, cx - half, cy + half, p);
    }

    private static float drawSotaPill(
            Canvas c, float dp, float x0, float cy, String text, boolean isBad, Palette pal, Typeface bold) {
        float fs = 8.4f * dp;
        Paint tp = textPaint(fs, isBad ? pal.pillBadFg : pal.primary, bold, Paint.Align.LEFT);
        float tw = tp.measureText(text);
        float padX = 4.5f * dp;
        float h = 14.5f * dp;
        float y0 = cy - h / 2f;
        RectF box = new RectF(x0, y0, x0 + tw + padX * 2f, y0 + h);
        float rad = 4f * dp;

        Paint bg = new Paint(Paint.ANTI_ALIAS_FLAG);
        bg.setStyle(Paint.Style.FILL);
        bg.setColor(isBad ? pal.pillBadBg : pal.pillBg);
        c.drawRoundRect(box, rad, rad, bg);

        Paint bd = strokePaint(Math.max(1f, 0.8f * dp), isBad ? pal.pillBadBg : pal.pillStroke);
        c.drawRoundRect(box, rad, rad, bd);

        Paint.FontMetrics fm = tp.getFontMetrics();
        float textY = cy - (fm.ascent + fm.descent) / 2f;
        c.drawText(text, x0 + padX, textY, tp);
        return box.right;
    }

    // ---- Crisp vector icons drawn natively onto transparent Canvas ----

    private static void drawMonitorIcon(Canvas c, float left, float cy, float size, Paint p) {
        float top = cy - size / 2f;
        float s = size / 16f;
        c.drawRoundRect(new RectF(left + 2f * s, top + 2.5f * s, left + 14f * s, top + 11f * s), 1.4f * s, 1.4f * s, p);
        c.drawLine(left + 8f * s, top + 11f * s, left + 8f * s, top + 13.5f * s, p);
        c.drawLine(left + 5.5f * s, top + 13.5f * s, left + 10.5f * s, top + 13.5f * s, p);
    }

    private static void drawT3BotIcon(Canvas c, float cx, float cy, float size, Paint p) {
        float left = cx - size / 2f;
        float top = cy - size / 2f;
        float s = size / 24f;
        // Antenna
        c.drawLine(left + 12f * s, top + 8f * s, left + 12f * s, top + 4f * s, p);
        c.drawLine(left + 12f * s, top + 4f * s, left + 8f * s, top + 4f * s, p);
        // Head
        c.drawRoundRect(new RectF(left + 4f * s, top + 8f * s, left + 20f * s, top + 20f * s), 2.5f * s, 2.5f * s, p);
        // Side ears
        c.drawLine(left + 2f * s, top + 14f * s, left + 4f * s, top + 14f * s, p);
        c.drawLine(left + 20f * s, top + 14f * s, left + 22f * s, top + 14f * s, p);
        // Eyes
        c.drawLine(left + 9f * s, top + 13f * s, left + 9f * s, top + 15.5f * s, p);
        c.drawLine(left + 15f * s, top + 13f * s, left + 15f * s, top + 15.5f * s, p);
    }

    private static void drawCpuIcon(Canvas c, float cx, float cy, float size, Paint p) {
        float left = cx - size / 2f;
        float top = cy - size / 2f;
        float s = size / 16f;
        c.drawRoundRect(new RectF(left + 4f * s, top + 4f * s, left + 12f * s, top + 12f * s), 1.4f * s, 1.4f * s, p);
        float[] pts = {6.5f, 9.5f};
        for (float v : pts) {
            c.drawLine(left + v * s, top + 1.5f * s, left + v * s, top + 4f * s, p);
            c.drawLine(left + v * s, top + 12f * s, left + v * s, top + 14.5f * s, p);
            c.drawLine(left + 1.5f * s, top + v * s, left + 4f * s, top + v * s, p);
            c.drawLine(left + 12f * s, top + v * s, left + 14.5f * s, top + v * s, p);
        }
    }

    private static void drawRamIcon(Canvas c, float cx, float cy, float size, Paint p) {
        float left = cx - size / 2f;
        float top = cy - size / 2f;
        float s = size / 16f;
        c.drawRoundRect(new RectF(left + 1.8f * s, top + 4.2f * s, left + 14.2f * s, top + 11f * s), 1.2f * s, 1.2f * s, p);
        float[] inner = {5f, 8f, 11f};
        for (float x : inner) {
            c.drawLine(left + x * s, top + 6.6f * s, left + x * s, top + 8.6f * s, p);
        }
        float[] pins = {4f, 6.7f, 9.3f, 12f};
        for (float x : pins) {
            c.drawLine(left + x * s, top + 11f * s, left + x * s, top + 13.3f * s, p);
        }
    }

    /**
     * Collapsed shade strip (44dp tall):
     * Left: G5 & Gw (thinner/softer capsule bars, no 3p).
     * Middle: M / R / C dual micro-bars (CPU/RAM) + online dot/cross + active agents (number or cross).
     * Right: DeepSeek balance + 7d spend + Sota pill (+ stale badge only when stale).
     */
    public static Bitmap renderCollapsed(Context ctx, QuotaModel m, boolean refreshing) {
        DisplayMetrics dm = ctx.getResources().getDisplayMetrics();
        float dp = dm.density;
        int w = shadeContentWidthPx(ctx);
        int h = Math.round(44f * dp);

        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        Canvas c = new Canvas(bmp);
        c.drawColor(Color.TRANSPARENT);
        Palette pal = new Palette(isDark(ctx));

        Typeface bold = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD);
        Typeface med = Typeface.create(Typeface.SANS_SERIF, Typeface.NORMAL);

        if (m == null) {
            Paint p = textPaint(11.5f * dp, pal.secondary, med, Paint.Align.LEFT);
            c.drawText("Loading\u2026", 2f * dp, 26f * dp, p);
            return bmp;
        }

        float padL = 1f * dp;
        float padR = 2f * dp;
        float div1X = w * 0.33f;
        float div2X = w * 0.69f;

        Paint divP = strokePaint(Math.max(1f, 0.85f * dp), pal.divider);
        c.drawLine(div1X, 4f * dp, div1X, h - 4f * dp, divP);
        c.drawLine(div2X, 4f * dp, div2X, h - 4f * dp, divP);

        // ---- Left: G5 & Gw ----
        String[] qLabels = {"G5", "Gw"};
        QuotaModel.Bucket[] buckets = {m.gem5h, m.gemWk};
        boolean[] weekly = {false, true};

        float leftW = div1X - padL - 6f * dp;
        float colGap = 6f * dp;
        float colW = (leftW - colGap) / 2f;

        Paint qLblP = textPaint(8.8f * dp, pal.muted, bold, Paint.Align.LEFT);
        Paint qValP = textPaint(10f * dp, pal.primary, bold, Paint.Align.RIGHT);
        Paint qRstP = textPaint(8.2f * dp, pal.muted, med, Paint.Align.CENTER);

        if (!m.hasAnyAgy() && m.agyError != null && !m.agyError.isEmpty()) {
            Paint errP = textPaint(9.5f * dp, pal.secondary, bold, Paint.Align.LEFT);
            c.drawText("AGY: " + m.agyError, padL, 25f * dp, errP);
        } else {
            for (int i = 0; i < 2; i++) {
                float x0 = padL + i * (colW + colGap);
                float x1 = x0 + colW;
                QuotaModel.Bucket b = buckets[i];
                boolean low = b != null && b.rem <= 15.0;

                c.drawText(qLabels[i], x0, 12.5f * dp, qLblP);
                qValP.setColor(b == null ? pal.muted : (low ? pal.highFill : pal.primary));
                c.drawText(fmtPctNum(b), x1, 12.5f * dp, qValP);

                float barTop = 19.5f * dp;
                float barH = 4.2f * dp;
                drawCapsuleBar(c, x0, barTop, x1, barTop + barH,
                        b != null ? b.rem : 0.0,
                        low ? pal.quotaFillAlert : pal.quotaFill, pal, true);

                String rst = b != null ? b.formatLocalReset(weekly[i]) : "-";
                c.drawText(rst, (x0 + x1) / 2f, 38.5f * dp, qRstP);
            }
        }

        // ---- Middle: M / R / C dual micro-bars + agents ----
        float mx0 = div1X + 7f * dp;
        float mx1 = div2X - 7f * dp;
        String[] hLetters = {"M", "R", "C"};
        QuotaModel.HostStat[] hStats = {m.hostMac, m.hostRog, m.hostCorp};

        Paint hLblP = textPaint(8.8f * dp, pal.secondary, bold, Paint.Align.LEFT);
        Paint hAgP = textPaint(8.8f * dp, pal.primary, bold, Paint.Align.CENTER);
        Paint hOffP = textPaint(8.0f * dp, pal.muted, med, Paint.Align.RIGHT);

        float[] rowYs = {9.5f * dp, 22f * dp, 34.5f * dp};
        float dotX = mx0 + 2.2f * dp;
        float letterX = mx0 + 8.5f * dp;
        float barX0 = mx0 + 20f * dp;
        float agCx = mx1 - 5.5f * dp;
        float barX1 = agCx - 8.5f * dp;

        for (int i = 0; i < 3; i++) {
            float cy = rowYs[i];
            QuotaModel.HostStat st = hStats[i];
            boolean on = st != null && st.isOnline();

            if (on) {
                drawDot(c, dotX, cy, 2.0f * dp, pal.primary);
            } else {
                drawCross(c, dotX, cy, 2.5f * dp, Math.max(1f, 0.9f * dp), pal.dim);
            }

            hLblP.setColor(on ? pal.secondary : pal.muted);
            Paint.FontMetrics fm = hLblP.getFontMetrics();
            float ty = cy - (fm.ascent + fm.descent) / 2f;
            c.drawText(hLetters[i], letterX, ty, hLblP);

            if (on) {
                float bh = 2.1f * dp;
                float gap = 1.6f * dp;
                float topY = cy - bh - gap / 2f;
                float botY = cy + gap / 2f;
                drawCapsuleBar(c, barX0, topY, barX1, topY + bh, st.cpu,
                        st.cpu >= 88 ? pal.highFill : pal.cpuFill, pal, false);
                drawCapsuleBar(c, barX0, botY, barX1, botY + bh, st.ram,
                        st.ram >= 88 ? pal.highFill : pal.ramFill, pal, false);

                if (st.agents > 0) {
                    Paint.FontMetrics afm = hAgP.getFontMetrics();
                    c.drawText(String.valueOf(st.agents), agCx, cy - (afm.ascent + afm.descent) / 2f, hAgP);
                } else {
                    drawCross(c, agCx, cy, 2.1f * dp, Math.max(0.9f, 0.85f * dp), pal.dim);
                }
            } else {
                String offTxt = st != null ? st.offlineLabel() : "off";
                Paint.FontMetrics ofm = hOffP.getFontMetrics();
                c.drawText(offTxt, mx1, cy - (ofm.ascent + ofm.descent) / 2f, hOffP);
            }
        }

        // ---- Right: DS + 7d spend + Sota pill (+ stale only if stale) ----
        float rx0 = div2X + 7f * dp;
        float rx1 = w - padR;

        Paint dsLblP = textPaint(8.8f * dp, pal.muted, bold, Paint.Align.LEFT);
        Paint dsBalP = textPaint(11.2f * dp, pal.primary, bold, Paint.Align.RIGHT);
        Paint dsSubP = textPaint(8.5f * dp, pal.secondary, med, Paint.Align.LEFT);
        Paint staleP = textPaint(8.2f * dp, pal.muted, bold, Paint.Align.RIGHT);

        c.drawText("DS", rx0, 12.5f * dp, dsLblP);
        String bal = (m.dsOk && !m.dsBalance.isEmpty()) ? m.dsBalance : "-";
        c.drawText(bal, rx1, 13f * dp, dsBalP);

        if (m.dsOk && !m.dsSpend7d.isEmpty()) {
            c.drawText("7d -" + m.dsSpend7d, rx0, 24.5f * dp, dsSubP);
        } else if (!m.dsError.isEmpty()) {
            c.drawText(m.dsError, rx0, 24.5f * dp, dsSubP);
        }

        if (m.sota != null) {
            boolean bad = Boolean.FALSE.equals(m.sota.activeOk);
            String pillText = m.sota.active + (bad ? "!" : "");
            drawSotaPill(c, dp, rx0, 35.5f * dp, pillText, bad, pal, bold);
        }

        String staleTag = m.formatStaleTag(refreshing);
        if (!staleTag.isEmpty()) {
            c.drawText(staleTag, rx1, 38.5f * dp, staleP);
        }

        return bmp;
    }

    /**
     * Expanded shade card (156dp tall) - Variant S3 horizontal layout:
     * Top: G5/Gw soft bars (left) | DS + 7d spend (right, no 3p, no clock unless stale).
     * Continuous unbroken divider with 4 icons: [monitor] [T3 bot] [CPU over numbers] [RAM over numbers].
     * Middle: Mac / ROG / Corp rows with dot/cross, agents (digit or cross), CPU/RAM bars + %.
     * Bottom: ROG active Sota pill + ping-sorted AGY nodes with ms.
     */
    public static Bitmap renderExpanded(Context ctx, QuotaModel m, boolean refreshing) {
        DisplayMetrics dm = ctx.getResources().getDisplayMetrics();
        return renderExpandedSized(ctx, m, refreshing, shadeContentWidthPx(ctx), Math.round(156f * dm.density));
    }

    public static Bitmap renderExpandedSized(Context ctx, QuotaModel m, boolean refreshing, int w, int h) {
        DisplayMetrics dm = ctx.getResources().getDisplayMetrics();
        float dp = dm.density;

        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        Canvas c = new Canvas(bmp);
        c.drawColor(Color.TRANSPARENT);
        Palette pal = new Palette(isDark(ctx));

        Typeface bold = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD);
        Typeface med = Typeface.create(Typeface.SANS_SERIF, Typeface.NORMAL);

        if (m == null) {
            Paint p = textPaint(12.5f * dp, pal.secondary, med, Paint.Align.CENTER);
            c.drawText("Loading\u2026", w / 2f, h / 2f, p);
            return bmp;
        }

        float padX = 3f * dp;
        float innerW = w - padX * 2f;
        Paint divP = strokePaint(Math.max(1f, 0.85f * dp), pal.divider);

        // ======== Band 1: Top Quotas (left) | DeepSeek (right) ========
        float topSplitX = padX + innerW * 0.65f;
        c.drawLine(topSplitX, 4f * dp, topSplitX, 38f * dp, divP);

        Paint qLblP = textPaint(9.4f * dp, pal.muted, bold, Paint.Align.LEFT);
        Paint qValP = textPaint(10.2f * dp, pal.primary, bold, Paint.Align.RIGHT);
        Paint qRstP = textPaint(8.8f * dp, pal.muted, med, Paint.Align.RIGHT);

        float qRstX = topSplitX - 8f * dp;
        float qValX = qRstX - 31f * dp;
        float qBarX0 = padX + 21f * dp;
        float qBarX1 = qValX - 24f * dp;

        String[] qNames = {"G5", "Gw"};
        QuotaModel.Bucket[] qBuckets = {m.gem5h, m.gemWk};
        boolean[] qWeekly = {false, true};
        float[] qCys = {12.5f * dp, 29.5f * dp};

        if (!m.hasAnyAgy() && m.agyError != null && !m.agyError.isEmpty()) {
            Paint errP = textPaint(10f * dp, pal.secondary, bold, Paint.Align.LEFT);
            c.drawText("AGY: " + m.agyError, padX, 24f * dp, errP);
        } else {
            for (int i = 0; i < 2; i++) {
                float cy = qCys[i];
                QuotaModel.Bucket b = qBuckets[i];
                boolean low = b != null && b.rem <= 15.0;

                Paint.FontMetrics lfm = qLblP.getFontMetrics();
                c.drawText(qNames[i], padX, cy - (lfm.ascent + lfm.descent) / 2f, qLblP);

                float bh = 4.4f * dp;
                drawCapsuleBar(c, qBarX0, cy - bh / 2f, qBarX1, cy + bh / 2f,
                        b != null ? b.rem : 0.0,
                        low ? pal.quotaFillAlert : pal.quotaFill, pal, true);

                qValP.setColor(b == null ? pal.muted : (low ? pal.highFill : pal.primary));
                Paint.FontMetrics vfm = qValP.getFontMetrics();
                c.drawText(fmtPctNum(b), qValX, cy - (vfm.ascent + vfm.descent) / 2f, qValP);

                String rst = b != null ? b.formatLocalReset(qWeekly[i]) : "-";
                Paint.FontMetrics rfm = qRstP.getFontMetrics();
                c.drawText(rst, qRstX, cy - (rfm.ascent + rfm.descent) / 2f, qRstP);
            }
        }

        // Right: DeepSeek (balance + 7d spend, stale tag ONLY if stale)
        float dsX0 = topSplitX + 9f * dp;
        float dsX1 = w - padX;
        Paint dsLblP = textPaint(9.4f * dp, pal.muted, bold, Paint.Align.LEFT);
        Paint dsBalP = textPaint(12.2f * dp, pal.primary, bold, Paint.Align.RIGHT);
        Paint dsSubP = textPaint(9.0f * dp, pal.secondary, med, Paint.Align.LEFT);
        Paint staleP = textPaint(8.5f * dp, pal.muted, bold, Paint.Align.RIGHT);

        Paint.FontMetrics dbfm = dsBalP.getFontMetrics();
        c.drawText("DS", dsX0, qCys[0] - (dbfm.ascent + dbfm.descent) / 2f, dsLblP);
        String bal = (m.dsOk && !m.dsBalance.isEmpty()) ? m.dsBalance : "-";
        c.drawText(bal, dsX1, qCys[0] - (dbfm.ascent + dbfm.descent) / 2f, dsBalP);

        Paint.FontMetrics dsfm = dsSubP.getFontMetrics();
        float dsRow2Y = qCys[1] - (dsfm.ascent + dsfm.descent) / 2f;
        if (m.dsOk && !m.dsSpend7d.isEmpty()) {
            c.drawText("7d -" + m.dsSpend7d, dsX0, dsRow2Y, dsSubP);
        } else if (!m.dsError.isEmpty()) {
            c.drawText(m.dsError, dsX0, dsRow2Y, dsSubP);
        }
        String staleTag = m.formatStaleTag(refreshing);
        if (!staleTag.isEmpty()) {
            c.drawText(staleTag, dsX1, dsRow2Y, staleP);
        }

        // ======== Shared Host Column X Coordinates ========
        float dotCx = padX + 3.5f * dp;
        float nameX = padX + 11f * dp;
        float agCx = padX + 51f * dp;

        float metricsX0 = padX + 64f * dp;
        float metricsX1 = w - padX;
        float colGap = 11f * dp;
        float halfM = (metricsX1 - metricsX0 - colGap) / 2f;
        float valColW = 26f * dp;

        float cpuBarX0 = metricsX0;
        float cpuBarX1 = metricsX0 + halfM - valColW - 4f * dp;
        float cpuValRight = metricsX0 + halfM;
        float cpuIconCx = cpuValRight - valColW * 0.42f; // directly above CPU numbers

        float ramBarX0 = metricsX0 + halfM + colGap;
        float ramBarX1 = metricsX1 - valColW - 4f * dp;
        float ramValRight = metricsX1;
        float ramIconCx = ramValRight - valColW * 0.42f; // directly above RAM numbers

        // ======== Continuous 4-Icon Divider Line ========
        float iconDivY = 51f * dp;
        float icoSz = 9.5f * dp;
        float icoPad = 3.5f * dp;
        Paint icoP = strokePaint(Math.max(1f, 0.95f * dp), pal.muted);

        float monLeft = padX;
        float monRight = monLeft + icoSz;

        // Draw unbroken hairline segments around the 4 icons (transparent-safe!)
        c.drawLine(monRight + icoPad, iconDivY, agCx - icoSz / 2f - icoPad, iconDivY, divP);
        c.drawLine(agCx + icoSz / 2f + icoPad, iconDivY, cpuIconCx - icoSz / 2f - icoPad, iconDivY, divP);
        c.drawLine(cpuIconCx + icoSz / 2f + icoPad, iconDivY, ramIconCx - icoSz / 2f - icoPad, iconDivY, divP);
        if (ramIconCx + icoSz / 2f + icoPad < w - padX) {
            c.drawLine(ramIconCx + icoSz / 2f + icoPad, iconDivY, w - padX, iconDivY, divP);
        }

        drawMonitorIcon(c, monLeft, iconDivY, icoSz, icoP);
        drawT3BotIcon(c, agCx, iconDivY, icoSz + 0.8f * dp, icoP);
        drawCpuIcon(c, cpuIconCx, iconDivY, icoSz, icoP);
        drawRamIcon(c, ramIconCx, iconDivY, icoSz, icoP);

        // ======== Band 2: Hosts (Mac / ROG / Corp) ========
        String[] hNames = {"Mac", "ROG", "Corp"};
        QuotaModel.HostStat[] hStats = {m.hostMac, m.hostRog, m.hostCorp};
        float[] hCys = {70f * dp, 91f * dp, 112f * dp};

        Paint hNameP = textPaint(9.6f * dp, pal.secondary, bold, Paint.Align.LEFT);
        Paint hAgP = textPaint(9.6f * dp, pal.primary, bold, Paint.Align.CENTER);
        Paint hValP = textPaint(9.4f * dp, pal.secondary, bold, Paint.Align.RIGHT);
        Paint hOffP = textPaint(9.0f * dp, pal.muted, med, Paint.Align.RIGHT);

        for (int i = 0; i < 3; i++) {
            float cy = hCys[i];
            QuotaModel.HostStat st = hStats[i];
            boolean on = st != null && st.isOnline();

            if (on) {
                drawDot(c, dotCx, cy, 2.3f * dp, pal.primary);
            } else {
                drawCross(c, dotCx, cy, 2.9f * dp, Math.max(1f, 0.95f * dp), pal.dim);
            }

            hNameP.setColor(on ? pal.secondary : pal.muted);
            Paint.FontMetrics nfm = hNameP.getFontMetrics();
            float ny = cy - (nfm.ascent + nfm.descent) / 2f;
            c.drawText(hNames[i], nameX, ny, hNameP);

            if (on) {
                if (st.agents > 0) {
                    Paint.FontMetrics afm = hAgP.getFontMetrics();
                    c.drawText(String.valueOf(st.agents), agCx, cy - (afm.ascent + afm.descent) / 2f, hAgP);
                } else {
                    drawCross(c, agCx, cy, 2.4f * dp, Math.max(0.95f, 0.9f * dp), pal.dim);
                }

                float bh = 3.6f * dp;
                boolean cpuHi = st.cpu >= 88;
                drawCapsuleBar(c, cpuBarX0, cy - bh / 2f, cpuBarX1, cy + bh / 2f, st.cpu,
                        cpuHi ? pal.highFill : pal.cpuFill, pal, false);
                hValP.setColor(cpuHi ? pal.highFill : pal.secondary);
                Paint.FontMetrics vfm = hValP.getFontMetrics();
                float vy = cy - (vfm.ascent + vfm.descent) / 2f;
                c.drawText(st.cpu + "%", cpuValRight, vy, hValP);

                boolean ramHi = st.ram >= 88;
                drawCapsuleBar(c, ramBarX0, cy - bh / 2f, ramBarX1, cy + bh / 2f, st.ram,
                        ramHi ? pal.highFill : pal.ramFill, pal, false);
                hValP.setColor(ramHi ? pal.highFill : pal.secondary);
                c.drawText(st.ram + "%", ramValRight, vy, hValP);
            } else {
                String offTxt = st != null ? st.offlineLabel() : "off";
                Paint.FontMetrics ofm = hOffP.getFontMetrics();
                c.drawText(offTxt, ramValRight, cy - (ofm.ascent + ofm.descent) / 2f, hOffP);
            }
        }

        // ======== Band 3: Bottom Hairline + Sota Active & Ping-Sorted AGY Nodes ========
        float botDivY = 128f * dp;
        c.drawLine(padX, botDivY, w - padX, botDivY, divP);

        float sotaCy = 143f * dp;
        String activeCode = m.sota != null ? m.sota.active : "?";
        boolean activeBad = m.sota != null && Boolean.FALSE.equals(m.sota.activeOk);
        drawSotaPill(c, dp, padX, sotaCy, "ROG " + activeCode + (activeBad ? "!" : ""), activeBad, pal, bold);

        if (m.sota != null && !m.sota.agyNodes.isEmpty()) {
            Paint codeP = textPaint(9.0f * dp, pal.muted, bold, Paint.Align.RIGHT);
            Paint msP = textPaint(7.6f * dp, pal.dim, med, Paint.Align.RIGHT);
            Paint.FontMetrics cfm = codeP.getFontMetrics();
            float sy = sotaCy - (cfm.ascent + cfm.descent) / 2f;

            int count = Math.min(4, m.sota.agyNodes.size());
            float curRight = w - padX;
            for (int i = count - 1; i >= 0; i--) {
                QuotaModel.SotaNode node = m.sota.agyNodes.get(i);
                boolean isCur = !activeBad && node.code.equalsIgnoreCase(activeCode);
                String msTxt = String.valueOf(node.ms);
                c.drawText(msTxt, curRight, sy, msP);
                curRight -= msP.measureText(msTxt) + 1.5f * dp;

                codeP.setColor(isCur ? pal.primary : pal.muted);
                c.drawText(node.code, curRight, sy, codeP);
                curRight -= codeP.measureText(node.code) + 8.5f * dp;
            }
        }

        return bmp;
    }
}
