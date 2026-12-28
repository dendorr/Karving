import Toybox.Activity;
import Toybox.FitContributor;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;
import Toybox.WatchUi;

class SkiTelemetryView extends WatchUi.DataField {

    // Physics and filtering constants
    private const GRAVITY = 9.80665f;
    private const MIN_TURN_SPEED_MPS = 3.5f;      // ~12.6 km/h: ignore stationary or slow chairlift
    private const MIN_HEADING_STEP_RAD = 0.03f;   // ~1.7 deg noise deadband
    private const TURN_OMEGA_MIN_RAD_S = 0.12f;   // ~6.9 deg/s minimum carving rate
    private const MAX_OMEGA_RAD_S = 2.5f;         // reject GPS heading spikes
    private const TURN_THRESHOLD_RAD = 0.45f;     // ~25.8 deg cumulative sweep per turn reversal
    private const OMEGA_EMA_ALPHA = 0.45f;        // smooth GPS 1 Hz heading rate
    private const GFRONT_EMA_ALPHA = 0.45f;       // lightweight low-pass filter for longitudinal G
    private const MAX_LEAN_DEG = 85.0f;
    private const GAUGE_MAX_LEAN_DEG = 60.0f;
    private const TRAIL_SIZE = 24;                // continuous recent G-vector trail points
    private const ENVELOPE_SECTORS = 36;          // 10-degree polar bins for max G outline (360 / 10)

    // Note: Toybox.Sensor (registerSensorDataListener / getInfo) is blocked by Connect IQ
    // inside 'datafield' apps ("Permission Required: not available to 'Data Field'").
    // Longitudinal/frontal G is therefore derived from filtered GPS acceleration (dv/dt / g)
    // so this Data Field runs cleanly alongside the native Ski activity.

    // Telemetry state
    private var mLeanDeg as Float = 0.0f;
    private var mMaxLeanLeftDeg as Float = 0.0f;
    private var mMaxLeanRightDeg as Float = 0.0f;
    private var mGLat as Float = 0.0f;
    private var mGFront as Float = 0.0f;
    private var mSpeedKmh as Float = 0.0f;
    private var mTurnCount as Number = 0;

    // Peak G tracking (combined magnitude + coordinates on G-meter)
    private var mPeakG as Float = 0.0f;
    private var mPeakGLat as Float = 0.0f;
    private var mPeakGFront as Float = 0.0f;

    // Circular buffer for G-meter trail (oldest -> newest)
    private var mTrailLat as Array<Float>;
    private var mTrailFront as Array<Float>;
    private var mTrailCount as Number = 0;
    private var mTrailHead as Number = 0;

    // 36-sector polar G-envelope storing max G magnitude per 10-deg direction (G-metro outline)
    private var mEnvelopeMaxG as Array<Float>;

    // GPS curve differentiation state
    private var mPrevHeading as Float? = null;
    private var mPrevSpeedMps as Float? = null;
    private var mPrevTimeMs as Number? = null;
    private var mFilteredOmega as Float = 0.0f;

    // Turn reversal detection state
    private var mConfirmedTurnDir as Number = 0;  // -1 = left, +1 = right, 0 = none
    private var mPendingDir as Number = 0;
    private var mPendingHeadingRad as Float = 0.0f;

    // Cached localized UI strings (loaded once to avoid per-frame allocations)
    private var mStrLeanShort as String;
    private var mStrLatShort as String;
    private var mStrFrontShort as String;
    private var mStrTurnsShort as String;
    private var mStrLeft as String;
    private var mStrRight as String;

    // FIT Contributor fields
    private var mLeanField as FitContributor.Field?;
    private var mGLatField as FitContributor.Field?;
    private var mGFrontField as FitContributor.Field?;
    private var mTurnsField as FitContributor.Field?;

    function initialize() {
        DataField.initialize();

        // Pre-allocate G-meter trail and polar envelope buffers
        mTrailLat = new [TRAIL_SIZE] as Array<Float>;
        mTrailFront = new [TRAIL_SIZE] as Array<Float>;
        for (var i = 0; i < TRAIL_SIZE; i++) {
            mTrailLat[i] = 0.0f;
            mTrailFront[i] = 0.0f;
        }
        mEnvelopeMaxG = new [ENVELOPE_SECTORS] as Array<Float>;
        for (var s = 0; s < ENVELOPE_SECTORS; s++) {
            mEnvelopeMaxG[s] = 0.0f;
        }

        // Load localized labels (English default, automatic watch-language switching)
        var leanLabel = WatchUi.loadResource(Rez.Strings.lean_label) as String;
        var glatLabel = WatchUi.loadResource(Rez.Strings.glat_label) as String;
        var gfrontLabel = WatchUi.loadResource(Rez.Strings.gfront_label) as String;
        var turnsLabel = WatchUi.loadResource(Rez.Strings.turns_label) as String;

        mStrLeanShort = WatchUi.loadResource(Rez.Strings.lean_short) as String;
        mStrLatShort = WatchUi.loadResource(Rez.Strings.glat_short) as String;
        mStrFrontShort = WatchUi.loadResource(Rez.Strings.gfront_short) as String;
        mStrTurnsShort = WatchUi.loadResource(Rez.Strings.turns_short) as String;
        mStrLeft = WatchUi.loadResource(Rez.Strings.dir_left) as String;
        mStrRight = WatchUi.loadResource(Rez.Strings.dir_right) as String;

        mLeanField = createField(
            leanLabel,
            0,
            FitContributor.DATA_TYPE_FLOAT,
            { :mesgType => FitContributor.MESG_TYPE_RECORD, :units => "deg" }
        );

        mGLatField = createField(
            glatLabel,
            1,
            FitContributor.DATA_TYPE_FLOAT,
            { :mesgType => FitContributor.MESG_TYPE_RECORD, :units => "G" }
        );

        mGFrontField = createField(
            gfrontLabel,
            2,
            FitContributor.DATA_TYPE_FLOAT,
            { :mesgType => FitContributor.MESG_TYPE_RECORD, :units => "G" }
        );

        mTurnsField = createField(
            turnsLabel,
            3,
            FitContributor.DATA_TYPE_UINT16,
            { :mesgType => FitContributor.MESG_TYPE_SESSION, :units => "turns" }
        );
    }

    function onTimerReset() as Void {
        mLeanDeg = 0.0f;
        mMaxLeanLeftDeg = 0.0f;
        mMaxLeanRightDeg = 0.0f;
        mGLat = 0.0f;
        mGFront = 0.0f;
        mSpeedKmh = 0.0f;
        mTurnCount = 0;
        mPeakG = 0.0f;
        mPeakGLat = 0.0f;
        mPeakGFront = 0.0f;
        mTrailCount = 0;
        mTrailHead = 0;
        for (var s = 0; s < ENVELOPE_SECTORS; s++) {
            mEnvelopeMaxG[s] = 0.0f;
        }
        mPrevHeading = null;
        mPrevSpeedMps = null;
        mPrevTimeMs = null;
        mFilteredOmega = 0.0f;
        mConfirmedTurnDir = 0;
        mPendingDir = 0;
        mPendingHeadingRad = 0.0f;
        updateFitFields();
    }

    function onLayout(dc as Dc) as Void {
        // Custom vector UI adapts dynamically to any screen size in onUpdate()
    }

    function compute(info as Activity.Info) as Void {
        var speedMps = 0.0f;
        if (info.currentSpeed != null) {
            speedMps = (info.currentSpeed as Float).toFloat();
            if (speedMps < 0.0f) {
                speedMps = 0.0f;
            }
        }
        mSpeedKmh = speedMps * 3.6f;

        var timerRunning = true;
        if (info has :timerState && info.timerState != null) {
            timerRunning = (info.timerState == Activity.TIMER_STATE_ON);
        }

        var nowMs = null as Number?;
        if (info.timerTime != null) {
            nowMs = info.timerTime as Number;
        } else {
            nowMs = System.getTimer();
        }

        var heading = null as Float?;
        if (info.currentHeading != null) {
            heading = (info.currentHeading as Float).toFloat();
        }

        if (!timerRunning || heading == null || speedMps < MIN_TURN_SPEED_MPS) {
            // Smoothly decay lean and G values when paused, slow, or on a chairlift
            mFilteredOmega = mFilteredOmega * 0.5f;
            if (absFloat(mFilteredOmega) < 0.02f) {
                mFilteredOmega = 0.0f;
            }
            mGLat = mGLat * 0.5f;
            if (absFloat(mGLat) < 0.01f) {
                mGLat = 0.0f;
            }
            mGFront = mGFront * 0.5f;
            if (absFloat(mGFront) < 0.01f) {
                mGFront = 0.0f;
            }
            mLeanDeg = mLeanDeg * 0.5f;
            if (absFloat(mLeanDeg) < 0.5f) {
                mLeanDeg = 0.0f;
            }
            mPendingHeadingRad = 0.0f;
            mPendingDir = 0;

            pushTrailPoint(mGLat, mGFront);

            if (heading != null) {
                mPrevHeading = heading;
            }
            mPrevSpeedMps = speedMps;
            mPrevTimeMs = nowMs;
            updateFitFields();
            return;
        }

        if (mPrevHeading != null && mPrevTimeMs != null) {
            var dtMs = nowMs - (mPrevTimeMs as Number);
            if (dtMs > 0) {
                var dt = dtMs.toFloat() / 1000.0f;
                if (dt >= 0.2f && dt <= 3.0f) {
                    var dHeading = normalizeAngleRad(heading - (mPrevHeading as Float));
                    var absDHeading = absFloat(dHeading);

                    var omega = dHeading / dt;
                    if (omega > MAX_OMEGA_RAD_S) {
                        omega = MAX_OMEGA_RAD_S;
                    } else if (omega < -MAX_OMEGA_RAD_S) {
                        omega = -MAX_OMEGA_RAD_S;
                    }

                    // Smooth angular velocity (EMA)
                    mFilteredOmega = OMEGA_EMA_ALPHA * omega + (1.0f - OMEGA_EMA_ALPHA) * mFilteredOmega;

                    // Centripetal acceleration a_lat = v * omega -> lateral G
                    var aLat = speedMps * mFilteredOmega;
                    mGLat = clampFloat(aLat / GRAVITY, -4.0f, 4.0f);

                    // Longitudinal/frontal G from GPS speed derivative (low-pass filtered)
                    if (mPrevSpeedMps != null) {
                        var aLon = (speedMps - (mPrevSpeedMps as Float)) / dt;
                        var rawGFront = clampFloat(aLon / GRAVITY, -3.0f, 3.0f);
                        mGFront = GFRONT_EMA_ALPHA * rawGFront + (1.0f - GFRONT_EMA_ALPHA) * mGFront;
                    }

                    // Lean angle from balanced carving physics: tan(theta) = v * omega / g
                    var leanRad = Math.atan(mGLat).toFloat();
                    var leanDeg = Math.toDegrees(leanRad).toFloat();
                    mLeanDeg = clampFloat(leanDeg, -MAX_LEAN_DEG, MAX_LEAN_DEG);
                    if (mLeanDeg < 0.0f && -mLeanDeg > mMaxLeanLeftDeg) {
                        mMaxLeanLeftDeg = -mLeanDeg;
                    } else if (mLeanDeg > mMaxLeanRightDeg) {
                        mMaxLeanRightDeg = mLeanDeg;
                    }

                    // Update combined peak G and 36-sector polar G-envelope outline
                    var totalG = Math.sqrt(mGLat * mGLat + mGFront * mGFront).toFloat();
                    if (totalG > mPeakG) {
                        mPeakG = totalG;
                        mPeakGLat = mGLat;
                        mPeakGFront = mGFront;
                    }
                    if (totalG >= 0.04f) {
                        var angRad = Math.atan2(mGFront, mGLat).toFloat();
                        var angDeg = Math.toDegrees(angRad).toFloat();
                        if (angDeg < 0.0f) {
                            angDeg += 360.0f;
                        }
                        var sector = Math.floor(angDeg / 10.0f).toNumber() % ENVELOPE_SECTORS;
                        if (totalG > mEnvelopeMaxG[sector]) {
                            mEnvelopeMaxG[sector] = totalG;
                        }
                    }

                    // Turn reversal detection (ignores straight-line and low-speed chairlifts)
                    if (absDHeading >= MIN_HEADING_STEP_RAD && absFloat(mFilteredOmega) >= TURN_OMEGA_MIN_RAD_S) {
                        var dir = (dHeading > 0.0f) ? 1 : -1;
                        if (dir == mPendingDir) {
                            mPendingHeadingRad += absDHeading;
                        } else {
                            mPendingDir = dir;
                            mPendingHeadingRad = absDHeading;
                        }

                        if (mPendingHeadingRad >= TURN_THRESHOLD_RAD) {
                            if (mConfirmedTurnDir != mPendingDir) {
                                mConfirmedTurnDir = mPendingDir;
                                mTurnCount += 1;
                            }
                        }
                    }

                    pushTrailPoint(mGLat, mGFront);
                }
            }
        }

        mPrevHeading = heading;
        mPrevSpeedMps = speedMps;
        mPrevTimeMs = nowMs;
        updateFitFields();
    }

    private function pushTrailPoint(gLat as Float, gFront as Float) as Void {
        mTrailLat[mTrailHead] = gLat;
        mTrailFront[mTrailHead] = gFront;
        mTrailHead = (mTrailHead + 1) % TRAIL_SIZE;
        if (mTrailCount < TRAIL_SIZE) {
            mTrailCount += 1;
        }
    }

    private function updateFitFields() as Void {
        if (mLeanField != null) {
            mLeanField.setData(mLeanDeg);
        }
        if (mGLatField != null) {
            mGLatField.setData(mGLat);
        }
        if (mGFrontField != null) {
            mGFrontField.setData(mGFront);
        }
        if (mTurnsField != null) {
            mTurnsField.setData(mTurnCount);
        }
    }

    function onUpdate(dc as Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var bgColor = getBackgroundColor();
        var isDark = (bgColor == Graphics.COLOR_BLACK);

        var fgColor = isDark ? Graphics.COLOR_WHITE : Graphics.COLOR_BLACK;
        var mutedColor = isDark ? Graphics.COLOR_LT_GRAY : Graphics.COLOR_DK_GRAY;
        var trackColor = isDark ? Graphics.COLOR_DK_GRAY : Graphics.COLOR_LT_GRAY;

        dc.setColor(fgColor, bgColor);
        dc.clear();

        if (h < 180 || h < (w * 0.65f)) {
            drawCompactLayout(dc, w, h, isDark, fgColor, mutedColor);
            return;
        }

        drawFullRoundLayout(dc, w, h, isDark, fgColor, mutedColor, trackColor);
    }

    private function drawFullRoundLayout(
        dc as Dc,
        w as Number,
        h as Number,
        isDark as Boolean,
        fgColor as ColorType,
        mutedColor as ColorType,
        trackColor as ColorType
    ) as Void {
        var cx = w / 2;
        var cy = h / 2;
        var minDim = (w < h) ? w : h;
        var halfMin = minDim / 2;

        var leanAbs = absFloat(mLeanDeg);
        var leanColor = getLeanColor(leanAbs, isDark);
        var glatColor = getGColor(absFloat(mGLat), isDark);
        var gfrontColor = getGColor(absFloat(mGFront), isDark);
        var turnsColor = isDark ? Graphics.COLOR_BLUE : Graphics.COLOR_DK_BLUE;

        // 1. Top lean-angle outer arc gauge (155 deg left -> 90 deg top -> 25 deg right)
        var penW = (minDim / 28).toNumber();
        if (penW < 6) {
            penW = 6;
        } else if (penW > 13) {
            penW = 13;
        }
        var arcRadius = halfMin - penW - 3;

        dc.setPenWidth(penW);
        dc.setColor(trackColor, Graphics.COLOR_TRANSPARENT);
        dc.drawArc(cx, cy, arcRadius, Graphics.ARC_CLOCKWISE, 155, 25);

        var frac = leanAbs / GAUGE_MAX_LEAN_DEG;
        if (frac > 1.0f) {
            frac = 1.0f;
        }
        var sweepDeg = (frac * 65.0f).toNumber();
        if (sweepDeg >= 2) {
            dc.setColor(leanColor, Graphics.COLOR_TRANSPARENT);
            if (mLeanDeg < 0.0f) {
                dc.drawArc(cx, cy, arcRadius, Graphics.ARC_COUNTER_CLOCKWISE, 90, 90 + sweepDeg);
            } else {
                dc.drawArc(cx, cy, arcRadius, Graphics.ARC_CLOCKWISE, 90, 90 - sweepDeg);
            }
        }

        // Zero-lean center tick at 12 o'clock
        dc.setPenWidth(2);
        dc.setColor(fgColor, Graphics.COLOR_TRANSPARENT);
        var tickInner = arcRadius - (penW / 2) - 3;
        var tickOuter = arcRadius + (penW / 2) + 2;
        dc.drawLine(cx, cy - tickOuter, cx, cy - tickInner);
        dc.setPenWidth(1);

        // Font selection scaled for 260x260 (MIP) and 390x390 / 416x416 (AMOLED)
        var isLarge = (h >= 340);
        var microFont = Graphics.FONT_XTINY;
        var heroFont = isLarge ? Graphics.FONT_NUMBER_MEDIUM : Graphics.FONT_NUMBER_MILD;
        var sideValFont = isLarge ? Graphics.FONT_SMALL : Graphics.FONT_TINY;
        var turnsFont = isLarge ? Graphics.FONT_MEDIUM : Graphics.FONT_SMALL;

        // 2. Centerpiece motorsport G-Meter geometry (computed first so hero sits cleanly above it)
        var gmY = (h * 0.545f).toNumber();
        var gmR = (minDim * 0.20f).toNumber();
        var gmTop = gmY - gmR;

        // 3. Top-center lean angle hero + vector degree ring + direction arrows
        var microH = dc.getFontHeight(microFont);
        var arcInnerTop = cy - arcRadius + (penW / 2);
        var leanLabelY = arcInnerTop + (microH / 2) + 4;
        dc.setColor(mutedColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, leanLabelY, microFont, mStrLeanShort, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        // Center hero digits neatly between bottom of LEAN label and top of G-Meter
        var labelBottom = leanLabelY + (microH / 2);
        var heroY = ((labelBottom + gmTop) / 2).toNumber() + 1;
        var leanInt = Math.round(leanAbs).toNumber();
        var leanStr = leanInt.toString();
        var numWidth = dc.getTextWidthInPixels(leanStr, heroFont);
        dc.setColor(leanColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, heroY, heroFont, leanStr, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        // Vector degree ring anchored tightly at upper-right shoulder of the digits (never touches LEAN)
        var degR = isLarge ? 4 : 3;
        var degX = cx + (numWidth / 2) + degR + 3;
        var degY = heroY - (isLarge ? 12 : 8);
        dc.setPenWidth(2);
        dc.drawCircle(degX, degY, degR);
        dc.setPenWidth(1);

        // Crisp left/right carving direction triangle
        var arrowSize = (minDim * 0.036f).toNumber();
        if (arrowSize < 6) {
            arrowSize = 6;
        }
        var arrowOffset = (numWidth / 2) + (degR * 2) + 13;
        if (mLeanDeg < -3.0f) {
            var lx = cx - (numWidth / 2) - 12;
            dc.fillPolygon([
                [lx - arrowSize, heroY],
                [lx + arrowSize / 2, heroY - arrowSize],
                [lx + arrowSize / 2, heroY + arrowSize]
            ]);
        } else if (mLeanDeg > 3.0f) {
            var rx = cx + arrowOffset;
            dc.fillPolygon([
                [rx + arrowSize, heroY],
                [rx - arrowSize / 2, heroY - arrowSize],
                [rx - arrowSize / 2, heroY + arrowSize]
            ]);
        }

        // Draw G-Meter (G-G friction circle)
        drawGMeter(dc, cx, gmY, gmR, isDark, fgColor, trackColor);

        // 4. Side readouts flanking the G-Meter (LAT + max L lean | FRT + max R lean)
        var leftX = (w * 0.16f).toNumber();
        var rightX = (w * 0.84f).toNumber();
        var sideValH = dc.getFontHeight(sideValFont);
        var sideLabelY = gmY - sideValH - 1;
        var sideValY = gmY - 1;
        var sideMaxY = gmY + (sideValH / 2) + (microH / 2) + 4;

        dc.setColor(mutedColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(leftX, sideLabelY, microFont, mStrLatShort, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        dc.drawText(rightX, sideLabelY, microFont, mStrFrontShort, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        dc.setColor(glatColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(leftX, sideValY, sideValFont, formatSignedGShort(mGLat), Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        dc.setColor(gfrontColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(rightX, sideValY, sideValFont, formatSignedGShort(mGFront), Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        // Max left / right lean angles directly underneath
        dc.setColor(getLeanColor(mMaxLeanLeftDeg, isDark), Graphics.COLOR_TRANSPARENT);
        dc.drawText(leftX, sideMaxY, microFont, mStrLeft + " " + Math.round(mMaxLeanLeftDeg).toNumber().toString() + "°", Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        dc.setColor(getLeanColor(mMaxLeanRightDeg, isDark), Graphics.COLOR_TRANSPARENT);
        dc.drawText(rightX, sideMaxY, microFont, mStrRight + " " + Math.round(mMaxLeanRightDeg).toNumber().toString() + "°", Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        // 5. Bottom telemetry: turn counter + speed & peak G
        var turnsY = (h * 0.815f).toNumber();
        var turnsStr = mTurnCount.toString();
        var turnsLabelW = dc.getTextWidthInPixels(mStrTurnsShort, microFont);
        var turnsValW = dc.getTextWidthInPixels(turnsStr, turnsFont);
        var gap = 7;
        var totalW = turnsLabelW + gap + turnsValW;
        var startX = cx - (totalW / 2);

        dc.setColor(mutedColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(startX + (turnsLabelW / 2), turnsY, microFont, mStrTurnsShort, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        dc.setColor(turnsColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(startX + turnsLabelW + gap + (turnsValW / 2), turnsY, turnsFont, turnsStr, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        var bottomY = (h * 0.898f).toNumber();
        var speedStr = Math.round(mSpeedKmh).toNumber().toString() + " km/h";
        var bottomStr = speedStr + " | MAX " + mPeakG.format("%.1f") + "G";
        dc.setColor(mutedColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, bottomY, microFont, bottomStr, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    private function drawGMeter(
        dc as Dc,
        cx as Number,
        cy as Number,
        r as Number,
        isDark as Boolean,
        fgColor as ColorType,
        trackColor as ColorType
    ) as Void {
        var maxScaleG = 1.0f;
        if (mPeakG > 1.85f) {
            maxScaleG = 2.5f;
        } else if (mPeakG > 1.35f) {
            maxScaleG = 2.0f;
        } else if (mPeakG > 0.90f) {
            maxScaleG = 1.5f;
        }
        var rf = r.toFloat();

        // Disk background
        dc.setColor(isDark ? Graphics.COLOR_BLACK : Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx, cy, r);

        // Crosshair axes (horizontal = lateral G, vertical = frontal/longitudinal G)
        dc.setPenWidth(1);
        dc.setColor(trackColor, Graphics.COLOR_TRANSPARENT);
        dc.drawLine(cx - r, cy, cx + r, cy);
        dc.drawLine(cx, cy - r, cx, cy + r);

        // Concentric target rings (1/3, 2/3, full auto-scale G)
        dc.drawCircle(cx, cy, (r / 3).toNumber());
        dc.drawCircle(cx, cy, ((r * 2) / 3).toNumber());
        dc.setPenWidth(2);
        dc.setColor(isDark ? Graphics.COLOR_LT_GRAY : Graphics.COLOR_DK_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        dc.setPenWidth(1);

        // 1. Polar G-Envelope Outline (yellow on dark, orange on light — G-metro style)
        if (mPeakG >= 0.08f) {
            dc.setPenWidth(2);
            dc.setColor(isDark ? Graphics.COLOR_YELLOW : Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            var prevEx = 0;
            var prevEy = 0;
            var firstEx = 0;
            var firstEy = 0;
            var degToRad = 0.017453292f;
            var px = 0;
            var py = 0;
            var norm = 0.0f;
            var rad = 0.0f;

            for (var s = 0; s < ENVELOPE_SECTORS; s++) {
                norm = mEnvelopeMaxG[s] / maxScaleG;
                if (norm > 0.96f) {
                    norm = 0.96f;
                }
                rad = (s * 10.0f + 5.0f) * degToRad;
                px = cx + (Math.cos(rad).toFloat() * norm * rf).toNumber();
                py = cy - (Math.sin(rad).toFloat() * norm * rf).toNumber();

                if (s == 0) {
                    firstEx = px;
                    firstEy = py;
                } else {
                    dc.drawLine(prevEx, prevEy, px, py);
                }
                prevEx = px;
                prevEy = py;
            }
            dc.drawLine(prevEx, prevEy, firstEx, firstEy);
            dc.setPenWidth(1);
        }

        // 2. Continuous live G-vector trail (inlined mapping: zero extra stack frames or allocations)
        var nx = 0.0f;
        var ny = 0.0f;
        var mag = 0.0f;
        var scale = 1.0f;
        var lx = 0;
        var ly = 0;
        if (mTrailCount > 1) {
            var prevTx = 0;
            var prevTy = 0;
            var startIdx = (mTrailHead - mTrailCount + TRAIL_SIZE) % TRAIL_SIZE;
            var trailMain = isDark ? Graphics.COLOR_RED : Graphics.COLOR_DK_RED;
            var trailOld = isDark ? Graphics.COLOR_DK_RED : Graphics.COLOR_ORANGE;
            var idx = 0;

            for (var i = 0; i < mTrailCount; i++) {
                idx = (startIdx + i) % TRAIL_SIZE;
                nx = mTrailLat[idx] / maxScaleG;
                ny = -mTrailFront[idx] / maxScaleG;
                mag = Math.sqrt(nx * nx + ny * ny).toFloat();
                if (mag > 0.94f) {
                    scale = 0.94f / mag;
                    nx = nx * scale;
                    ny = ny * scale;
                }
                lx = cx + (nx * rf).toNumber();
                ly = cy + (ny * rf).toNumber();

                if (i > 0) {
                    if (i >= (mTrailCount - 8)) {
                        dc.setPenWidth(2);
                        dc.setColor(trailMain, Graphics.COLOR_TRANSPARENT);
                    } else {
                        dc.setPenWidth(1);
                        dc.setColor(trailOld, Graphics.COLOR_TRANSPARENT);
                    }
                    dc.drawLine(prevTx, prevTy, lx, ly);
                }
                prevTx = lx;
                prevTy = ly;
            }
            dc.setPenWidth(1);
        }

        // 3. Peak G hollow dot marker
        if (mPeakG >= 0.12f) {
            nx = mPeakGLat / maxScaleG;
            ny = -mPeakGFront / maxScaleG;
            mag = Math.sqrt(nx * nx + ny * ny).toFloat();
            if (mag > 0.94f) {
                scale = 0.94f / mag;
                nx = nx * scale;
                ny = ny * scale;
            }
            dc.setPenWidth(2);
            dc.setColor(isDark ? Graphics.COLOR_YELLOW : Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.drawCircle(cx + (nx * rf).toNumber(), cy + (ny * rf).toNumber(), 3);
            dc.setPenWidth(1);
        }

        // 4. Live G-ball indicator (clamped inside the outer ring)
        nx = mGLat / maxScaleG;
        ny = -mGFront / maxScaleG;
        mag = Math.sqrt(nx * nx + ny * ny).toFloat();
        if (mag > 0.94f) {
            scale = 0.94f / mag;
            nx = nx * scale;
            ny = ny * scale;
        }
        lx = cx + (nx * rf).toNumber();
        ly = cy + (ny * rf).toNumber();
        var ballR = (r / 8).toNumber();
        if (ballR < 4) {
            ballR = 4;
        } else if (ballR > 8) {
            ballR = 8;
        }

        dc.setColor(Graphics.COLOR_RED, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(lx, ly, ballR);
        dc.setPenWidth(1);
        dc.setColor(fgColor, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(lx, ly, ballR);
    }

    private function drawCompactLayout(
        dc as Dc,
        w as Number,
        h as Number,
        isDark as Boolean,
        fgColor as ColorType,
        mutedColor as ColorType
    ) as Void {
        var cx = w / 2;
        var leanAbs = absFloat(mLeanDeg);
        var leanColor = getLeanColor(leanAbs, isDark);

        var side = "";
        if (mLeanDeg < -3.0f) {
            side = " " + mStrLeft;
        } else if (mLeanDeg > 3.0f) {
            side = " " + mStrRight;
        }

        var topStr = Math.round(leanAbs).toNumber().toString() + "°" + side;
        var botStr = mStrLatShort + " " + mGLat.format("%.1f") + " " + mStrFrontShort + " " + mGFront.format("%.1f") + " " + mStrTurnsShort.substring(0, 1) + ":" + mTurnCount.toString();

        var topFont = (h >= 110) ? Graphics.FONT_LARGE : Graphics.FONT_MEDIUM;
        var botFont = Graphics.FONT_XTINY;

        dc.setColor(leanColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, (h * 0.36f).toNumber(), topFont, topStr, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        dc.setColor(mutedColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, (h * 0.74f).toNumber(), botFont, botStr, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    private function getLeanColor(leanAbs as Float, isDark as Boolean) as ColorType {
        if (leanAbs >= 50.0f) {
            return Graphics.COLOR_RED;
        } else if (leanAbs >= 35.0f) {
            return Graphics.COLOR_ORANGE;
        } else if (leanAbs >= 18.0f) {
            return isDark ? Graphics.COLOR_GREEN : Graphics.COLOR_DK_GREEN;
        }
        return isDark ? Graphics.COLOR_BLUE : Graphics.COLOR_DK_BLUE;
    }

    private function getGColor(gAbs as Float, isDark as Boolean) as ColorType {
        if (gAbs >= 1.3f) {
            return Graphics.COLOR_RED;
        } else if (gAbs >= 0.85f) {
            return Graphics.COLOR_ORANGE;
        } else if (gAbs >= 0.35f) {
            return isDark ? Graphics.COLOR_GREEN : Graphics.COLOR_DK_GREEN;
        }
        return isDark ? Graphics.COLOR_WHITE : Graphics.COLOR_BLACK;
    }

    private function formatSignedGShort(val as Float) as String {
        if (val > 0.05f) {
            return "+" + val.format("%.1f");
        } else if (val < -0.05f) {
            return val.format("%.1f");
        }
        return "0.0";
    }

    private function normalizeAngleRad(angle as Float) as Float {
        var pi = Math.PI.toFloat();
        var twoPi = 2.0f * pi;
        var a = angle;
        while (a > pi) {
            a -= twoPi;
        }
        while (a < -pi) {
            a += twoPi;
        }
        return a;
    }

    private function absFloat(v as Float) as Float {
        return (v < 0.0f) ? -v : v;
    }

    private function clampFloat(v as Float, minVal as Float, maxVal as Float) as Float {
        if (v < minVal) {
            return minVal;
        }
        if (v > maxVal) {
            return maxVal;
        }
        return v;
    }

}
