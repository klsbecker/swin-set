// Phase 0 feasibility probe for the Forerunner 235 (Connect IQ API 1.4).
// Checks: (a) holding Back/Lap, (b) accel at 1 Hz, (c) lap-swimming recording
// with addLap and FIT developer fields, (e) free memory.
// Every event is printed; on the watch System.println goes to
// GARMIN/APPS/LOGS/<PRGNAME>.TXT when that file exists.

using Toybox.Application;
using Toybox.WatchUi;
using Toybox.Graphics;
using Toybox.System;
using Toybox.Sensor;
using Toybox.ActivityRecording;
using Toybox.FitContributor;
using Toybox.Timer;
using Toybox.Lang;
using Toybox.Activity;

const POOL_M = 25;
const HOLD_MS = 800;
// FIT sport/sub_sport values. Activity.SPORT_* needs API 3.2 and the
// ActivityRecording.* names are deprecated, so the raw FIT numbers are used.
const FIT_SPORT_SWIMMING = 5;
const FIT_SUB_SPORT_LAP_SWIMMING = 17;

class ProbeApp extends Application.AppBase {
    var probe;

    function initialize() {
        AppBase.initialize();
    }

    function onStart(state) {
        probe = new Probe();
        probe.start();
    }

    function onStop(state) {
        probe.shutdown();
    }

    function getInitialView() {
        var view = new ProbeView(probe);
        return [view, new ProbeDelegate(probe)];
    }
}

class Probe {
    // (a) keys
    var pressCount = 0;
    var releaseCount = 0;
    var onKeyCount = 0;
    var holdCount = 0;
    var lastHoldMs = 0;
    var maxHoldMs = 0;
    var pressAt = null;
    // (b) sensor
    var sensorEvents = 0;
    var accelNull = 0;
    var lastAccel = null;
    var lastHr = null;
    var lastSensorAt = 0;
    var maxGapMs = 0;
    // (c) recording
    var session = null;
    var laps = 0;
    var series = 1;
    var seriesLaps = 0;
    var fieldTotal = null;
    var fieldS1 = null;
    var fieldS2 = null;
    var fieldLapDist = null;
    var recError = "";
    var saved = false;
    var timer;
    var page = 0;

    function start() {
        log("start fw-mem free=" + System.getSystemStats().freeMemory + " total=" + System.getSystemStats().totalMemory);
        Sensor.setEnabledSensors([Sensor.SENSOR_HEARTRATE]);
        Sensor.enableSensorEvents(method(:onSensor));
        timer = new Timer.Timer();
        timer.start(method(:onTick), 1000, true);
    }

    function shutdown() {
        Sensor.enableSensorEvents(null);
        if (session != null && session.isRecording()) {
            session.stop();
            session.save();
            log("saved on stop");
        }
    }

    function log(msg) {
        var c = System.getClockTime();
        System.println(c.hour.format("%02d") + ":" + c.min.format("%02d") + ":" + c.sec.format("%02d") + " t=" + System.getTimer() + " " + msg);
    }

    function onTick() as Void {
        WatchUi.requestUpdate();
    }

    function onSensor(info as Sensor.Info) as Void {
        var now = System.getTimer();
        if (sensorEvents > 0) {
            var gap = now - lastSensorAt;
            if (gap > maxGapMs) { maxGapMs = gap; }
        }
        lastSensorAt = now;
        sensorEvents += 1;
        lastHr = info.heartRate;
        if (info has :accel && info.accel != null) {
            lastAccel = info.accel;
        } else {
            accelNull += 1;
        }
        if (sensorEvents % 10 == 1) {
            log("sensor n=" + sensorEvents + " accel=" + lastAccel + " nulls=" + accelNull + " hr=" + lastHr + " gapMax=" + maxGapMs);
        }
    }

    // (a) press/release timing for any key
    function keyPressed(key) {
        pressCount += 1;
        if (key == WatchUi.KEY_ESC) {
            pressAt = System.getTimer();
        }
        log("pressed key=" + key);
    }

    // Returns true when the release closed a hold of Back/Lap.
    function keyReleased(key) {
        releaseCount += 1;
        var held = false;
        if (key == WatchUi.KEY_ESC && pressAt != null) {
            lastHoldMs = System.getTimer() - pressAt;
            if (lastHoldMs > maxHoldMs) { maxHoldMs = lastHoldMs; }
            pressAt = null;
            held = lastHoldMs >= HOLD_MS;
            if (held) { holdCount += 1; }
        }
        log("released key=" + key + " ms=" + lastHoldMs + " hold=" + held);
        return held;
    }

    // (c)
    function toggleRecording() {
        if (session == null) {
            try {
                session = ActivityRecording.createSession({
                    :name => "Prova natacao",
                    :sport => FIT_SPORT_SWIMMING as Activity.Sport,
                    :subSport => FIT_SUB_SPORT_LAP_SWIMMING as Activity.SubSport
                });
                createFields();
                session.start();
                log("session started");
            } catch (e) {
                recError = "start: " + e.getErrorMessage();
                log(recError);
            }
        } else if (session.isRecording()) {
            session.stop();
            log("session paused");
        } else {
            session.start();
            log("session resumed");
        }
        WatchUi.requestUpdate();
    }

    function createFields() {
        try {
            fieldTotal = session.createField("CH total", 0, FitContributor.DATA_TYPE_UINT16,
                { :mesgType => FitContributor.MESG_TYPE_SESSION, :units => "CH" });
            fieldS1 = session.createField("CH S1", 1, FitContributor.DATA_TYPE_UINT16,
                { :mesgType => FitContributor.MESG_TYPE_SESSION, :units => "CH" });
            fieldS2 = session.createField("CH S2", 2, FitContributor.DATA_TYPE_UINT16,
                { :mesgType => FitContributor.MESG_TYPE_SESSION, :units => "CH" });
            // Experiment: lap distance in meters overriding native lap total_distance (field 9).
            fieldLapDist = session.createField("dist", 3, FitContributor.DATA_TYPE_UINT32,
                { :mesgType => FitContributor.MESG_TYPE_LAP, :units => "m", :nativeNum => 9 });
            fieldTotal.setData(0);
            fieldS1.setData(0);
            fieldS2.setData(0);
            fieldLapDist.setData(0);
            log("fields ok");
        } catch (e) {
            recError = "fields: " + e.getErrorMessage();
            log(recError);
        }
    }

    function lap() {
        if (session == null || !session.isRecording()) {
            return;
        }
        laps += 1;
        seriesLaps += 1;
        if (fieldLapDist != null) { fieldLapDist.setData(2 * POOL_M); }
        if (fieldTotal != null) { fieldTotal.setData(laps); }
        if (series == 1 && fieldS1 != null) { fieldS1.setData(seriesLaps); }
        if (series == 2 && fieldS2 != null) { fieldS2.setData(seriesLaps); }
        session.addLap();
        log("lap " + laps + " series " + series + " CH " + seriesLaps);
        WatchUi.requestUpdate();
    }

    function newSeries() {
        series += 1;
        seriesLaps = 0;
        log("new series " + series);
        WatchUi.requestUpdate();
    }

    function saveAndExit() {
        if (session != null) {
            if (session.isRecording()) { session.stop(); }
            var ok = session.save();
            saved = true;
            log("session saved ok=" + ok + " laps=" + laps);
            session = null;
        }
        log("exit free=" + System.getSystemStats().freeMemory);
        System.exit();
    }
}

class ProbeDelegate extends WatchUi.BehaviorDelegate {
    var probe;

    function initialize(p) {
        BehaviorDelegate.initialize();
        probe = p;
    }

    function onKeyPressed(evt) {
        probe.keyPressed(evt.getKey());
        return false;
    }

    function onKeyReleased(evt) {
        var key = evt.getKey();
        var held = probe.keyReleased(key);
        if (key == WatchUi.KEY_ESC) {
            if (held) {
                probe.newSeries();
            } else {
                probe.lap();
            }
            return true;
        }
        return false;
    }

    function onKey(evt) {
        probe.onKeyCount += 1;
        var key = evt.getKey();
        probe.log("onKey key=" + key);
        if (key == WatchUi.KEY_ENTER) {
            probe.toggleRecording();
            return true;
        }
        if (key == WatchUi.KEY_ESC) {
            return true; // handled on release; never exit with Back
        }
        return BehaviorDelegate.onKey(evt);
    }

    function onNextPage() {
        probe.page = 1 - probe.page;
        WatchUi.requestUpdate();
        return true;
    }

    function onPreviousPage() {
        return onNextPage();
    }

    function onBack() {
        return true;
    }

    function onMenu() {
        probe.saveAndExit();
        return true;
    }
}

class ProbeView extends WatchUi.View {
    var probe;

    function initialize(p) {
        View.initialize();
        probe = p;
    }

    function onUpdate(dc) {
        if (probe.page == 0) {
            drawMain(dc);
        } else {
            drawDiag(dc);
        }
    }

    // Garmin-style activity page: white background, black lines, small
    // label above a large number, like the native data screens.
    function drawMain(dc) {
        var w = dc.getWidth();
        var hgt = dc.getHeight();
        var p = probe;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_WHITE);
        dc.clear();

        // Top strip: time of day, or the state when not recording.
        var c = System.getClockTime();
        var top = c.hour.format("%02d") + ":" + c.min.format("%02d");
        var topColor = Graphics.COLOR_BLACK;
        if (p.session == null) {
            top = "START p/ iniciar";
            topColor = Graphics.COLOR_DK_GRAY;
        } else if (!p.session.isRecording()) {
            top = "PAUSADO";
            topColor = Graphics.COLOR_RED;
        }
        dc.setColor(topColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, 2, Graphics.FONT_XTINY, top, Graphics.TEXT_JUSTIFY_CENTER);

        // Field 1: chegadas da série atual, o maior número.
        dc.setColor(Graphics.COLOR_DK_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, 22, Graphics.FONT_XTINY, "SÉRIE " + p.series + " · CH", Graphics.TEXT_JUSTIFY_CENTER);
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, 60, Graphics.FONT_NUMBER_HOT, p.seriesLaps.toString(), Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        // Lines between fields.
        dc.setPenWidth(2);
        dc.drawLine(0, 92, w, 92);
        dc.drawLine(0, 138, w, 138);
        dc.drawLine(w / 2, 92, w / 2, hgt);

        // Fields 2 and 3: CH total | metros.
        drawField(dc, w / 4, 94, "CH TOTAL", p.laps.toString(), Graphics.FONT_NUMBER_MEDIUM);
        drawField(dc, 3 * w / 4, 94, "METROS", (p.laps * 2 * POOL_M).toString(), Graphics.FONT_NUMBER_MEDIUM);

        // Fields 4 and 5: tempo | FC.
        drawField(dc, w / 2 - 44, 140, "TEMPO", formatTime(timerMs()), Graphics.FONT_NUMBER_MILD);
        drawField(dc, w / 2 + 40, 140, "FC", p.lastHr == null ? "--" : p.lastHr.toString(), Graphics.FONT_NUMBER_MILD);
    }

    function drawField(dc, x, y, label, value, font) {
        dc.setColor(Graphics.COLOR_DK_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x, y, Graphics.FONT_XTINY, label, Graphics.TEXT_JUSTIFY_CENTER);
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x, y + dc.getFontHeight(Graphics.FONT_XTINY) - 2, font, value, Graphics.TEXT_JUSTIFY_CENTER);
    }

    function timerMs() {
        var info = Activity.getActivityInfo();
        if (info == null || info.timerTime == null) {
            return 0;
        }
        return info.timerTime;
    }

    function formatTime(ms) {
        var s = ms / 1000;
        var h = s / 3600;
        var m = (s % 3600) / 60;
        s = s % 60;
        if (h > 0) {
            return h + ":" + m.format("%02d") + ":" + s.format("%02d");
        }
        return m.format("%02d") + ":" + s.format("%02d");
    }

    // Page 2: raw probe numbers for Phase 0.
    function drawDiag(dc) {
        var p = probe;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_WHITE);
        dc.clear();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        var x = dc.getWidth() / 2;
        var f = Graphics.FONT_XTINY;
        var h = dc.getFontHeight(f);
        var y = 6;
        var accel = "--";
        if (p.lastAccel != null) {
            var a = p.lastAccel as Lang.Array<Lang.Number>;
            accel = a[0] + " " + a[1] + " " + a[2];
        }
        var lines = [
            "DIAGNÓSTICO",
            "Segurar: " + p.lastHoldMs + " ms (" + p.holdCount + ")",
            "Teclas P/S/K " + p.pressCount + "/" + p.releaseCount + "/" + p.onKeyCount,
            "Acel " + accel,
            "Eventos " + p.sensorEvents + " nulos " + p.accelNull,
            "Maior intervalo " + p.maxGapMs + " ms",
            "Memória livre " + System.getSystemStats().freeMemory,
            p.recError
        ];
        for (var i = 0; i < lines.size(); i += 1) {
            dc.drawText(x, y, f, lines[i], Graphics.TEXT_JUSTIFY_CENTER);
            y += h;
        }
    }
}
