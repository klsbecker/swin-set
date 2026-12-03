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
using Toybox.Attention;

const POOL_M = 25;
// FIT sport/sub_sport values. Activity.SPORT_* needs API 3.2 and the
// ActivityRecording.* names are deprecated, so the raw FIT numbers are used.
const FIT_SPORT_SWIMMING = 5;
const FIT_SUB_SPORT_LAP_SWIMMING = 17;
const FIT_SPORT_GENERIC = 0;
const FIT_SUB_SPORT_GENERIC = 0;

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
    var backCount = 0;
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
    var lapTimer;
    var pendingLaps = 0;
    var pendingAlert = false;
    var elapsedMs = 0;
    // Phase 0 plan B: lap swimming produced no session message on the 235.
    var genericMode = false;
    var runningSince = null;
    var menuTimer;
    var holdFired = false;
    var page = 0;
    // Native-style alert: text, background color, expiry (System.getTimer ms).
    var bannerText = null;
    var bannerSub = null;
    var bannerColor = Graphics.COLOR_BLACK;
    var bannerUntil = 0;
    var lastLapTimerMs = 0;

    function start() {
        log("start fw-mem free=" + System.getSystemStats().freeMemory + " total=" + System.getSystemStats().totalMemory);
        Sensor.setEnabledSensors([Sensor.SENSOR_HEARTRATE]);
        Sensor.enableSensorEvents(method(:onSensor));
        timer = new Timer.Timer();
        timer.start(method(:onTick), 1000, true);
        lapTimer = new Timer.Timer();
        menuTimer = new Timer.Timer();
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
        if (bannerText != null && System.getTimer() > bannerUntil) {
            bannerText = null;
        }
        WatchUi.requestUpdate();
    }

    function showBanner(text, sub, color, ms) {
        bannerText = text;
        bannerSub = sub;
        bannerColor = color;
        bannerUntil = System.getTimer() + ms;
        WatchUi.requestUpdate();
    }

    function alert(tone) {
        if (Attention has :vibrate) {
            Attention.vibrate([new Attention.VibeProfile(100, 150)]);
        }
        if (Attention has :playTone) {
            Attention.playTone(tone);
        }
    }

    function isRecording() {
        return session != null && session.isRecording();
    }

    // Activity time kept by the app: Activity.Info.timerTime on the 235 ran
    // from app launch, not from Start.
    function timerMs() {
        if (runningSince != null) {
            return elapsedMs + (System.getTimer() - runningSince);
        }
        return elapsedMs;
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
            holdFired = false;
        }
        log("pressed key=" + key);
    }

    // Back/Lap released: a short press is one chegada.
    function keyReleased(key) {
        releaseCount += 1;
        if (key != WatchUi.KEY_ESC || pressAt == null) {
            return;
        }
        lastHoldMs = System.getTimer() - pressAt;
        if (lastHoldMs > maxHoldMs) { maxHoldMs = lastHoldMs; }
        pressAt = null;
        log("released key=" + key + " ms=" + lastHoldMs + " hold=" + holdFired);
        if (!holdFired) {
            shortBack();
        }
    }

    // Short Back/Lap: lap while an activity exists, exit before starting.
    function shortBack() {
        if (session == null) {
            log("back before start: exit");
            System.exit();
        }
        if (!isRecording()) {
            showBanner("PARADO", "Start p/ retomar", Graphics.COLOR_RED, 1500);
            return;
        }
        lap();
    }

    // (c)
    function toggleRecording() {
        if (session == null) {
            try {
                session = ActivityRecording.createSession({
                    :name => genericMode ? "Prova generico" : "Prova natacao",
                    :sport => (genericMode ? FIT_SPORT_GENERIC : FIT_SPORT_SWIMMING) as Activity.Sport,
                    :subSport => (genericMode ? FIT_SUB_SPORT_GENERIC : FIT_SUB_SPORT_LAP_SWIMMING) as Activity.SubSport
                });
                createFields();
                session.start();
                log("mode " + (genericMode ? "generic" : "swim"));
                runningSince = System.getTimer();
                lastLapTimerMs = 0;
                alert(Attention has :TONE_START ? Attention.TONE_START : 0);
                showBanner("IR", null, Graphics.COLOR_DK_GREEN, 1500);
                log("session started");
            } catch (e) {
                recError = "start: " + e.getErrorMessage();
                log(recError);
            }
        } else if (session.isRecording()) {
            pause();
        } else {
            resume();
        }
        WatchUi.requestUpdate();
    }

    function pause() {
        writeLaps();
        session.stop();
        if (runningSince != null) {
            elapsedMs += System.getTimer() - runningSince;
            runningSince = null;
        }
        alert(Attention has :TONE_STOP ? Attention.TONE_STOP : 0);
        showBanner("PARAR", null, Graphics.COLOR_RED, 1200);
        log("session paused");
        menuTimer.start(method(:showPauseMenu), 1200, false);
    }

    // Opened after the red PARAR banner has been seen.
    function showPauseMenu() as Void {
        if (isRecording()) {
            return;
        }
        var menu = new WatchUi.Menu();
        menu.setTitle("Parado");
        menu.addItem("Retomar", :resume);
        menu.addItem("Salvar", :save);
        menu.addItem("Descartar", :discard);
        WatchUi.pushView(menu, new PauseMenuDelegate(self), WatchUi.SLIDE_UP);
    }

    function resume() {
        session.start();
        runningSince = System.getTimer();
        alert(Attention has :TONE_START ? Attention.TONE_START : 0);
        showBanner("IR", null, Graphics.COLOR_DK_GREEN, 1500);
        log("session resumed");
    }

    function discardAndExit() {
        if (session != null) {
            if (session.isRecording()) { session.stop(); }
            session.discard();
            log("session discarded");
            session = null;
        }
        System.exit();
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
        var t0 = System.getTimer();
        laps += 1;
        seriesLaps += 1;
        if (fieldLapDist != null) { fieldLapDist.setData(2 * POOL_M); }
        if (fieldTotal != null) { fieldTotal.setData(laps); }
        if (series == 1 && fieldS1 != null) { fieldS1.setData(seriesLaps); }
        if (series == 2 && fieldS2 != null) { fieldS2.setData(seriesLaps); }
        // addLap writes to flash and took up to 1.3 s on the 235; write it
        // after this handler returns so the new count shows at once.
        pendingLaps += 1;
        lapTimer.stop();
        lapTimer.start(method(:writeLaps), 50, false);
        var now = timerMs();
        var lapMs = now - lastLapTimerMs;
        lastLapTimerMs = now;
        pendingAlert = true;
        showBanner("CH " + seriesLaps + "  " + formatTime(lapMs), null, Graphics.COLOR_BLACK, 1000);
        log("lap " + laps + " series " + series + " CH " + seriesLaps + " ms " + lapMs + " handlerMs " + (System.getTimer() - t0));
    }

    function writeLaps() as Void {
        var t0 = System.getTimer();
        if (pendingAlert) {
            pendingAlert = false;
            alert(Attention has :TONE_LAP ? Attention.TONE_LAP : 0);
        }
        var t1 = System.getTimer();
        while (pendingLaps > 0 && session != null) {
            session.addLap();
            pendingLaps -= 1;
        }
        log("laps written alertMs=" + (t1 - t0) + " addLapMs=" + (System.getTimer() - t1));
    }

    function newSeries() {
        series += 1;
        seriesLaps = 0;
        alert(Attention has :TONE_LAP ? Attention.TONE_LAP : 0);
        showBanner("SÉRIE " + series, null, Graphics.COLOR_BLUE, 1200);
        log("new series " + series);
    }

    function formatTime(ms) {
        var t = ms / 1000;
        var h = t / 3600;
        var m = (t % 3600) / 60;
        var sec = t % 60;
        if (h > 0) {
            return h + ":" + m.format("%02d") + ":" + sec.format("%02d");
        }
        return m.format("%02d") + ":" + sec.format("%02d");
    }

    function saveAndExit() {
        if (session != null) {
            writeLaps();
            if (session.isRecording()) { session.stop(); }
            var ok = session.save();
            saved = true;
            alert(Attention has :TONE_SUCCESS ? Attention.TONE_SUCCESS : 0);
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

    // Only Back is consumed here so the other keys keep their behaviors
    // (hold Up = onMenu). The 235 itself never sends these events.
    function onKeyPressed(evt) {
        probe.keyPressed(evt.getKey());
        return evt.getKey() == WatchUi.KEY_ESC;
    }

    function onKeyReleased(evt) {
        probe.keyReleased(evt.getKey());
        return evt.getKey() == WatchUi.KEY_ESC;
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
            // Fallback when the device sends no press/release events.
            if (probe.pressCount == 0) {
                probe.shortBack();
            }
            return true;
        }
        return BehaviorDelegate.onKey(evt);
    }

    function onNextPage() {
        probe.page = (probe.page + 1) % 3;
        WatchUi.requestUpdate();
        return true;
    }

    function onPreviousPage() {
        probe.page = (probe.page + 2) % 3;
        WatchUi.requestUpdate();
        return true;
    }

    // On the FR235 (fw 8.20) Back/Lap arrives only as this behavior: no
    // onKey, no press/release events. So a hold cannot be measured.
    function onBack() {
        probe.backCount += 1;
        probe.log("onBack");
        // The simulator also sends press/release for Back; those already counted it.
        if (probe.pressCount == 0) {
            probe.shortBack();
        }
        return true;
    }

    // Hold Up (onMenu on the 235): new series.
    function onMenu() {
        if (probe.isRecording()) {
            probe.newSeries();
        } else if (probe.session == null) {
            probe.genericMode = !probe.genericMode;
            probe.showBanner(probe.genericMode ? "GENÉRICO" : "NATAÇÃO", null, Graphics.COLOR_DK_BLUE, 1500);
        }
        return true;
    }
}

class PauseMenuDelegate extends WatchUi.MenuInputDelegate {
    var probe;

    function initialize(p) {
        MenuInputDelegate.initialize();
        probe = p;
    }

    function onMenuItem(item) {
        if (item == :resume) {
            probe.resume();
        } else if (item == :save) {
            probe.saveAndExit();
        } else if (item == :discard) {
            probe.discardAndExit();
        }
    }
}

class ProbeView extends WatchUi.View {
    var probe;
    var fontsLogged = false;

    function initialize(p) {
        View.initialize();
        probe = p;
    }

    function onUpdate(dc) {
        var t0 = System.getTimer();
        draw(dc);
        var ms = System.getTimer() - t0;
        if (ms > 100) {
            probe.log("slow draw " + ms + " ms page " + probe.page + " banner " + (probe.bannerText != null));
        }
    }

    function draw(dc) {
        if (probe.page == 0) {
            drawMain(dc);
        } else if (probe.page == 1) {
            drawPage2(dc);
        } else {
            drawDiag(dc);
        }
        if (!probe.isRecording()) {
            drawStopped(dc);
        }
        if (probe.bannerText != null) {
            drawBanner(dc);
        }
    }

    // Stopped timer: red strip at the top, like the native paused state.
    function drawStopped(dc) {
        var w = dc.getWidth();
        dc.setColor(Graphics.COLOR_RED, Graphics.COLOR_RED);
        dc.fillRectangle(0, 0, w, 21);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        var t = "PARADO";
        if (probe.session == null) {
            t = probe.genericMode ? "PARADO · GENÉRICO" : "PARADO · NATAÇÃO";
        }
        dc.drawText(w / 2, -1, Graphics.FONT_XTINY, t, Graphics.TEXT_JUSTIFY_CENTER);
    }

    // Full-width colored alert across the middle, like native Garmin alerts.
    function drawBanner(dc) {
        var w = dc.getWidth();
        var p = probe;
        var top = 66;
        var bh = 52;
        dc.setColor(p.bannerColor, p.bannerColor);
        dc.fillRectangle(0, top, w, bh);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        if (p.bannerSub == null) {
            dc.drawText(w / 2, top + bh / 2, Graphics.FONT_LARGE, p.bannerText, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        } else {
            dc.drawText(w / 2, top + bh / 2 - 16, Graphics.FONT_LARGE, p.bannerText, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
            dc.drawText(w / 2, top + bh / 2 + 22, Graphics.FONT_MEDIUM, p.bannerSub, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        }
    }

    // Native FR235 4-field layout: one field on top, two in the middle,
    // one at the bottom, black lines between them, label above the number.
    function drawMain(dc) {
        if (!fontsLogged) {
            fontsLogged = true;
            probe.log("fonts xtiny=" + dc.getFontHeight(Graphics.FONT_XTINY) + " mild=" + dc.getFontHeight(Graphics.FONT_NUMBER_MILD)
                + " medium=" + dc.getFontHeight(Graphics.FONT_NUMBER_MEDIUM) + " hot=" + dc.getFontHeight(Graphics.FONT_NUMBER_HOT)
                + " large=" + dc.getFontHeight(Graphics.FONT_LARGE));
        }
        var w = dc.getWidth();
        var p = probe;
        clearWithState(dc);
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(2);
        dc.drawLine(0, 62, w, 62);
        dc.drawLine(0, 122, w, 122);
        dc.drawLine(w / 2, 62, w / 2, 122);
        drawField(dc, w / 2, 0, 8, "CH SÉRIE " + p.series, p.seriesLaps.toString(), true);
        drawField(dc, w / 4, 61, 75, "CH TOTAL", p.laps.toString(), false);
        drawField(dc, 3 * w / 4, 61, 75, "METROS", (p.laps * 2 * POOL_M).toString(), false);
        var c = System.getClockTime();
        drawField(dc, w / 2, 120, 132, "HORA", c.hour.format("%02d") + ":" + c.min.format("%02d") + ":" + c.sec.format("%02d"), false);
    }

    // Native 2-field layout: heart rate and activity timer.
    function drawPage2(dc) {
        var w = dc.getWidth();
        var p = probe;
        clearWithState(dc);
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(2);
        dc.drawLine(0, 90, w, 90);
        drawField(dc, w / 2, 12, 27, "FREQ. CARDÍACA", p.lastHr == null ? "--" : p.lastHr.toString(), true);
        drawField(dc, w / 2, 92, 105, "TEMPO", p.formatTime(p.timerMs()), true);
    }

    // White background; while paused a red strip on top says so, as on native screens.
    function clearWithState(dc) {
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_WHITE);
        dc.clear();
    }

    // Label and number drawn top-justified at labelY / numY. Ink sits below
    // the y given (measured on the fr235 simulator): XTINY +10..+20,
    // NUMBER_MEDIUM +17..+42, NUMBER_HOT +21..+52.
    function drawField(dc, x, labelY, numY, label, value, big) {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x, labelY, Graphics.FONT_XTINY, label, Graphics.TEXT_JUSTIFY_CENTER);
        var nf = big ? Graphics.FONT_NUMBER_HOT : Graphics.FONT_NUMBER_MEDIUM;
        dc.drawText(x, numY, nf, value, Graphics.TEXT_JUSTIFY_CENTER);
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
            "Teclas P/S/K/B " + p.pressCount + "/" + p.releaseCount + "/" + p.onKeyCount + "/" + p.backCount,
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
