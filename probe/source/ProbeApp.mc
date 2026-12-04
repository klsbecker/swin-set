// Lean Forerunner 235 swim-lap recorder (Connect IQ API 1.4, 64 KB).
// Back/Lap arrives only as onBack, hold Up as onMenu, Start as onKey ENTER.

using Toybox.Application;
using Toybox.WatchUi;
using Toybox.Graphics;
using Toybox.System;
using Toybox.ActivityRecording;
using Toybox.FitContributor;
using Toybox.Timer;
using Toybox.Lang;
using Toybox.Activity;
using Toybox.Attention;
using Toybox.Sensor;

const DEBUG = false;
// FIT sport/sub_sport raw values (Activity.SPORT_* needs API 3.2).
const FIT_SPORT_SWIMMING = 5;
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

    function onSettingsChanged() as Void {
        if (probe != null) {
            probe.loadPool();
            WatchUi.requestUpdate();
        }
    }

    function onStop(state) {
        probe.shutdown();
    }

    function getInitialView() {
        return [new ProbeView(probe), new ProbeDelegate(probe)];
    }
}

class Probe {
    var session = null;
    var laps = 0;
    var series = 1;
    var seriesLaps = 0;
    var fieldTotal = null;
    var fieldS1 = null;
    var fieldS2 = null;
    var fieldLapDist = null;
    var fieldSessDist = null;
    var hr = null;
    var timer;
    var lapTimer;
    var menuTimer;
    var pendingLaps = 0;
    var pendingAlert = false;
    var elapsedMs = 0;
    var runningSince = null;
    // Pool length index: 0 = 25 m, 1 = 50 m, 2 = 25 yd, 3 = custom meters.
    var poolIdx = 0;
    var lapUnits = 50;      // one lap (2 lengths) in the displayed unit
    var lapMeters = 50.0;   // one lap in meters, for the FIT fields
    var yards = false;
    var customLen = 25;
    var page = 0;
    var vibe = null;
    var bannerText = null;
    var bannerSub = null;
    var bannerColor = Graphics.COLOR_BLACK;
    var bannerUntil = 0;
    var lastLapTimerMs = 0;
    var sSetWord; var sLapsWord; var setFirst; var sTotalLaps; var sMeters; var sTime; var sHeartRate; var sTimer;
    var sGo; var sStop; var sStopped; var sPressStart; var sLap; var sSet;
    var sYards; var sPoolTitle; var sPool25m; var sPool50m; var sPool25yd; var sPoolOther; var sConfirm;
    var sMenuStopped; var sResume; var sSave; var sDiscard;

    function loadStrings() {
        sSetWord = WatchUi.loadResource(Rez.Strings.SetWord);
        sLapsWord = WatchUi.loadResource(Rez.Strings.LapsWord);
        // "1": "SET n LAPS", "0": "CH SÉRIE n".
        setFirst = WatchUi.loadResource(Rez.Strings.SetFirst).equals("1");
        sTotalLaps = WatchUi.loadResource(Rez.Strings.TotalLaps);
        sMeters = WatchUi.loadResource(Rez.Strings.Meters);
        sTime = WatchUi.loadResource(Rez.Strings.Time);
        sHeartRate = WatchUi.loadResource(Rez.Strings.HeartRate);
        sTimer = WatchUi.loadResource(Rez.Strings.Timer);
        sGo = WatchUi.loadResource(Rez.Strings.Go);
        sStop = WatchUi.loadResource(Rez.Strings.Stop);
        sStopped = WatchUi.loadResource(Rez.Strings.Stopped);
        sPressStart = WatchUi.loadResource(Rez.Strings.PressStart);
        sLap = WatchUi.loadResource(Rez.Strings.Lap);
        sSet = WatchUi.loadResource(Rez.Strings.Set);
        sYards = WatchUi.loadResource(Rez.Strings.Yards);
        sPoolTitle = WatchUi.loadResource(Rez.Strings.PoolTitle);
        sPool25m = WatchUi.loadResource(Rez.Strings.Pool25m);
        sPool50m = WatchUi.loadResource(Rez.Strings.Pool50m);
        sPool25yd = WatchUi.loadResource(Rez.Strings.Pool25yd);
        sPoolOther = WatchUi.loadResource(Rez.Strings.PoolOther);
        sConfirm = WatchUi.loadResource(Rez.Strings.ConfirmSave);
        sMenuStopped = WatchUi.loadResource(Rez.Strings.MenuStopped);
        sResume = WatchUi.loadResource(Rez.Strings.Resume);
        sSave = WatchUi.loadResource(Rez.Strings.Save);
        sDiscard = WatchUi.loadResource(Rez.Strings.Discard);
    }

    // Untyped on purpose: AppBase.get/setProperty are flagged deprecated but
    // are the only property API on 1.4.
    function app() {
        return Application.getApp();
    }

    // Reads the saved pool length; ignored once the session has started.
    function loadPool() {
        if (session != null) {
            return;
        }
        var v = app().getProperty("poolLength");
        if (!(v instanceof Lang.Number) || v < 0 || v > 3) {
            v = 0;
        }
        var c = app().getProperty("customLength");
        if (!(c instanceof Lang.Number) || c < 1 || c > 99) {
            c = 25;
        }
        customLen = c;
        poolIdx = v;
        yards = (v == 2);
        if (v == 3) {
            lapUnits = 2 * c;
            lapMeters = 2.0 * c;
        } else {
            lapUnits = (v == 1) ? 100 : 50;
            lapMeters = (v == 1) ? 100.0 : ((v == 2) ? 45.72 : 50.0);
        }
    }

    function poolLabel() {
        if (poolIdx == 1) { return sPool50m; }
        if (poolIdx == 2) { return sPool25yd; }
        if (poolIdx == 3) { return customLen + " m"; }
        return sPool25m;
    }

    function setPool(idx) {
        app().setProperty("poolLength", idx);
        loadPool();
        WatchUi.requestUpdate();
    }

    function showEditor() as Void {
        var ed = new CustomEditor(self);
        WatchUi.pushView(ed, new CustomDelegate(ed), WatchUi.SLIDE_UP);
    }

    function saveCustom(len) {
        app().setProperty("customLength", len);
        setPool(3);
    }

    function showPoolMenu() {
        var menu = new WatchUi.Menu();
        menu.setTitle(sPoolTitle);
        menu.addItem(sPool25m, :pool25m);
        menu.addItem(sPool50m, :pool50m);
        menu.addItem(sPool25yd, :pool25yd);
        menu.addItem(poolIdx == 3 ? sPoolOther + " (" + customLen + " m)" : sPoolOther, :poolOther);
        WatchUi.pushView(menu, new PoolMenuDelegate(self), WatchUi.SLIDE_UP);
    }

    function setLapsLabel() {
        if (setFirst) {
            return sSetWord + " " + series + " " + sLapsWord;
        }
        return sLapsWord + " " + sSetWord + " " + series;
    }

    function start() {
        loadStrings();
        loadPool();
        // Turns the optical HR sensor on; Activity.Info.currentHeartRate reads it.
        // No sensor callback: that cost time on every second.
        Sensor.setEnabledSensors([Sensor.SENSOR_HEARTRATE]);
        // In swimming sessions on the 235 the query APIs return null while the
        // sensor event still carries the rate, so keep the last value from it.
        Sensor.enableSensorEvents(method(:onSensor));
        timer = new Timer.Timer();
        timer.start(method(:onTick), 1000, true);
        lapTimer = new Timer.Timer();
        menuTimer = new Timer.Timer();
        if (Attention has :vibrate) {
            vibe = [new Attention.VibeProfile(100, 120)];
        }
    }

    function shutdown() {
        if (session != null && session.isRecording()) {
            session.stop();
            session.save();
        }
    }

    function log(msg) {
        if (DEBUG) {
            System.println("t=" + System.getTimer() + " " + msg);
        }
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

    function alert() {
        if (vibe != null) {
            Attention.vibrate(vibe);
        }
    }

    function isRecording() {
        return session != null && session.isRecording();
    }

    // Own activity timer: Activity.Info.timerTime ran from app launch on the 235.
    function onSensor(info as Sensor.Info) as Void {
        hr = info.heartRate;
    }

    function timerMs() {
        if (runningSince != null) {
            return elapsedMs + (System.getTimer() - runningSince);
        }
        return elapsedMs;
    }

    function shortBack() {
        if (session == null) {
            System.exit();
        }
        if (!isRecording()) {
            showBanner(sStopped, sPressStart, Graphics.COLOR_RED, 1500);
            return;
        }
        lap();
    }

    function toggleRecording() {
        if (session == null) {
            try {
                session = ActivityRecording.createSession({
                    :name => "SwimSet",
                    :sport => FIT_SPORT_SWIMMING as Activity.Sport,
                    :subSport => FIT_SUB_SPORT_GENERIC as Activity.SubSport
                });
                createFields();
                session.start();
                runningSince = System.getTimer();
                lastLapTimerMs = 0;
                alert();
                showBanner(sGo, null, Graphics.COLOR_DK_GREEN, 1500);
            } catch (e) {
                log("start: " + e.getErrorMessage());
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
        alert();
        showBanner(sStop, null, Graphics.COLOR_RED, 1200);
        menuTimer.start(method(:showPauseMenu), 1200, false);
    }

    // Opened after the red PARAR banner has been seen.
    function showPauseMenu() as Void {
        if (isRecording()) {
            return;
        }
        var menu = new WatchUi.Menu();
        menu.setTitle(sMenuStopped);
        menu.addItem(sResume, :resume);
        menu.addItem(sSave, :save);
        menu.addItem(sDiscard, :discard);
        WatchUi.pushView(menu, new PauseMenuDelegate(self), WatchUi.SLIDE_UP);
    }

    function resume() {
        session.start();
        runningSince = System.getTimer();
        alert();
        showBanner(sGo, null, Graphics.COLOR_DK_GREEN, 1500);
    }

    function discardAndExit() {
        if (session != null) {
            if (session.isRecording()) { session.stop(); }
            session.discard();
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
            // Lap distance in meters; Garmin Connect never lets app fields replace the native one.
            fieldLapDist = session.createField("dist", 3, FitContributor.DATA_TYPE_UINT32,
                { :mesgType => FitContributor.MESG_TYPE_LAP, :units => "m" });
            fieldSessDist = session.createField("distancia", 4, FitContributor.DATA_TYPE_UINT32,
                { :mesgType => FitContributor.MESG_TYPE_SESSION, :units => "m" });
            fieldSessDist.setData(0);
            fieldTotal.setData(0);
            fieldS1.setData(0);
            fieldS2.setData(0);
            fieldLapDist.setData(0);
        } catch (e) {
            log("fields: " + e.getErrorMessage());
        }
    }

    function lap() {
        if (session == null || !session.isRecording()) {
            return;
        }
        laps += 1;
        seriesLaps += 1;
        if (fieldTotal != null) { fieldTotal.setData(laps); }
        if (fieldSessDist != null) { fieldSessDist.setData((laps * lapMeters + 0.5).toNumber()); }
        if (series == 1 && fieldS1 != null) { fieldS1.setData(seriesLaps); }
        if (series == 2 && fieldS2 != null) { fieldS2.setData(seriesLaps); }
        // addLap can block up to 1.3 s on the 235: write it after the redraw.
        pendingLaps += 1;
        pendingAlert = true;
        lapTimer.stop();
        lapTimer.start(method(:writeLaps), 50, false);
        var now = timerMs();
        var lapMs = now - lastLapTimerMs;
        lastLapTimerMs = now;
        showBanner(sLap + " " + seriesLaps + "  " + formatTime(lapMs), null, Graphics.COLOR_BLACK, 1000);
    }

    function writeLaps() as Void {
        if (pendingAlert) {
            pendingAlert = false;
            alert();
        }
        while (pendingLaps > 0 && session != null) {
            // The lap field is read when addLap closes the lap; reset it after so
            // the interval left open at Stop (rest after the last lap) has 0 m.
            if (fieldLapDist != null) { fieldLapDist.setData((lapMeters + 0.5).toNumber()); }
            session.addLap();
            pendingLaps -= 1;
        }
        if (fieldLapDist != null) { fieldLapDist.setData(0); }
    }

    function newSeries() {
        series += 1;
        seriesLaps = 0;
        alert();
        showBanner(sSet + " " + series, null, Graphics.COLOR_BLUE, 1200);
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
            session.save();
            alert();
            session = null;
        }
        System.exit();
    }
}

class ProbeDelegate extends WatchUi.BehaviorDelegate {
    var probe;

    function initialize(p) {
        BehaviorDelegate.initialize();
        probe = p;
    }

    // Start. Handled here only (onSelect is not overridden), so no double handling.
    function onKey(evt) {
        if (evt.getKey() == WatchUi.KEY_ENTER) {
            probe.toggleRecording();
            return true;
        }
        return BehaviorDelegate.onKey(evt);
    }

    // Back/Lap on the 235 arrives only as onBack.
    function onBack() {
        probe.shortBack();
        return true;
    }

    function onPreviousPage() {
        return true;
    }

    function onNextPage() {
        probe.page = 1 - probe.page;
        WatchUi.requestUpdate();
        return true;
    }

    // Hold Up (onMenu on the 235).
    function onMenu() {
        if (probe.isRecording()) {
            probe.newSeries();
        } else if (probe.session == null) {
            probe.showPoolMenu();
        }
        return true;
    }
}

class PoolMenuDelegate extends WatchUi.MenuInputDelegate {
    var probe;

    function initialize(p) {
        MenuInputDelegate.initialize();
        probe = p;
    }

    function onMenuItem(item) {
        if (item == :pool25m) {
            probe.setPool(0);
        } else if (item == :pool50m) {
            probe.setPool(1);
        } else if (item == :pool25yd) {
            probe.setPool(2);
        } else if (item == :poolOther) {
            // Deferred so the menu has popped itself before the editor is pushed.
            probe.menuTimer.start(probe.method(:showEditor), 50, false);
        }
    }
}

// Two-digit custom pool length editor. step 0/1 = digit, 2 = confirm.
class CustomEditor extends WatchUi.View {
    var probe;
    var step = 0;
    var d0;
    var d1;

    function initialize(p) {
        View.initialize();
        probe = p;
        d0 = p.customLen / 10;
        d1 = p.customLen % 10;
    }

    function value() {
        return d0 * 10 + d1;
    }

    function change(dir) {
        if (step == 0) {
            d0 = (d0 + dir + 10) % 10;
        } else if (step == 1) {
            d1 = (d1 + dir + 10) % 10;
        }
        WatchUi.requestUpdate();
    }

    function next() {
        if (step < 2) {
            step += 1;
        } else if (value() > 0) {
            probe.saveCustom(value());
            WatchUi.popView(WatchUi.SLIDE_DOWN);
            return;
        }
        WatchUi.requestUpdate();
    }

    function back() {
        if (step == 0) {
            WatchUi.popView(WatchUi.SLIDE_DOWN);
            return;
        }
        step -= 1;
        WatchUi.requestUpdate();
    }

    function onUpdate(dc) {
        var w = dc.getWidth();
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_WHITE);
        dc.clear();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, 4, Graphics.FONT_SMALL, probe.sPoolTitle, Graphics.TEXT_JUSTIFY_CENTER);
        var f = Graphics.FONT_NUMBER_HOT;
        var dw = dc.getTextWidthInPixels("0", f) + 12;
        var fh = dc.getFontHeight(f);
        var top = 38;
        var x0 = w / 2 - dw - 6;
        var x1 = w / 2 + 6;
        for (var i = 0; i < 2; i += 1) {
            var x = (i == 0) ? x0 : x1;
            var d = (i == 0) ? d0 : d1;
            var on = (step == i);
            if (on) {
                dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
                dc.fillRectangle(x, top, dw, fh);
                dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            } else {
                dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
            }
            dc.drawText(x + dw / 2, top, f, d.toString(), Graphics.TEXT_JUSTIFY_CENTER);
        }
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x1 + dw + 4, top + fh - 34, Graphics.FONT_MEDIUM, "m", Graphics.TEXT_JUSTIFY_LEFT);
        if (step == 2 && value() > 0) {
            dc.drawText(w / 2, top + fh + 8, Graphics.FONT_SMALL, probe.sConfirm, Graphics.TEXT_JUSTIFY_CENTER);
        }
    }
}

class CustomDelegate extends WatchUi.BehaviorDelegate {
    var ed;

    function initialize(e) {
        BehaviorDelegate.initialize();
        ed = e;
    }

    function onKey(evt) {
        if (evt.getKey() == WatchUi.KEY_ENTER) {
            ed.next();
            return true;
        }
        return BehaviorDelegate.onKey(evt);
    }

    function onBack() {
        ed.back();
        return true;
    }

    function onPreviousPage() {
        ed.change(1);
        return true;
    }

    function onNextPage() {
        ed.change(-1);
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

    function initialize(p) {
        View.initialize();
        probe = p;
    }

    function onUpdate(dc) {
        if (probe.page == 0) {
            drawMain(dc);
        } else {
            drawPage2(dc);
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
        var t = probe.sStopped;
        if (probe.session == null) {
            t = probe.sStopped + " · " + probe.poolLabel();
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

    // Native FR235 4-field layout: one field on top, two in the middle, one at the bottom.
    function drawMain(dc) {
        var w = dc.getWidth();
        var p = probe;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_WHITE);
        dc.clear();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(2);
        dc.drawLine(0, 62, w, 62);
        dc.drawLine(0, 122, w, 122);
        dc.drawLine(w / 2, 62, w / 2, 122);
        drawField(dc, w / 2, 0, 8, p.setLapsLabel(), p.seriesLaps.toString(), true);
        drawField(dc, w / 4, 61, 75, p.sTotalLaps, p.laps.toString(), false);
        drawField(dc, 3 * w / 4, 61, 75, p.yards ? p.sYards : p.sMeters, (p.laps * p.lapUnits).toString(), false);
        var c = System.getClockTime();
        drawField(dc, w / 2, 120, 132, p.sTime, c.hour.format("%02d") + ":" + c.min.format("%02d") + ":" + c.sec.format("%02d"), false);
    }

    // Heart rate and activity timer.
    function drawPage2(dc) {
        var w = dc.getWidth();
        var p = probe;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_WHITE);
        dc.clear();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(2);
        dc.drawLine(0, 90, w, 90);
        var info = Activity.getActivityInfo();
        var hr = p.hr;
        if (hr == null && info != null) {
            hr = info.currentHeartRate;
        }
        drawField(dc, w / 2, 12, 27, p.sHeartRate, hr == null ? "--" : hr.toString(), true);
        drawField(dc, w / 2, 92, 105, p.sTimer, p.formatTime(p.timerMs()), true);
    }

    // Label and number drawn top-justified at labelY / numY.
    function drawField(dc, x, labelY, numY, label, value, big) {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x, labelY, Graphics.FONT_XTINY, label, Graphics.TEXT_JUSTIFY_CENTER);
        dc.drawText(x, numY, big ? Graphics.FONT_NUMBER_HOT : Graphics.FONT_NUMBER_MEDIUM, value, Graphics.TEXT_JUSTIFY_CENTER);
    }
}
