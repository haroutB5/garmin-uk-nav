import Toybox.Activity;
import Toybox.Attention;
import Toybox.Lang;
import Toybox.Math;
import Toybox.Position;
import Toybox.System;
import Toybox.Time;
import Toybox.WatchUi;

// Battery: outside Navigate (and the live map) the app only asks for one-shot
// fixes (on start and when a screen needs a fresh position). Screens that follow
// the walker call hold() in onShow and release() in onHide, which switches to
// continuous GPS only while at least one of them is visible.
class GpsTracker {
    // A position good enough to plan a trip from (live, or only minutes old).
    var hasFix as Boolean = false;
    // Any position at all, e.g. where the watch last had GPS yesterday.
    var hasApprox as Boolean = false;
    var lat as Double = 51.5074d;
    var lon as Double = -0.1278d;
    var headingRad as Float = 0.0f;
    var speed as Float = 0.0f;
    var lastFixMs as Number = -1000000;
    var accuracy as Position.Quality = Position.QUALITY_NOT_AVAILABLE;
    // When the position was taken (System.getTimer clock)
    private var _posMs as Number = -1000000;
    const PLAN_MAX_AGE_MS = 300000; // plan again from GPS after 5 min in the app
    const LAST_KNOWN_MAX_S = 600;   // a "last known" position this old may be another place

    private var _active as Boolean = false;
    private var _holds as Number = 0;
    private var _continuous as Boolean = false;
    private var _targetLat as Double? = null;
    private var _targetLon as Double? = null;
    private var _alertKey as String = "";
    private var _buzzedFar as Boolean = false;
    private var _buzzedNear as Boolean = false;
    private var _onUpdateCb as Method? = null;

    // App start / back in the foreground.
    function start() as Void {
        _active = true;
        var info = Position.getInfo();
        if (info != null) {
            applyInfo(info);
        }
        if (_holds > 0) {
            enableContinuous();
        } else {
            refresh();
        }
    }

    function stop() as Void {
        _active = false;
        disable();
    }

    // One fresh fix (no-op while a screen holds continuous GPS).
    function refresh() as Void {
        if (!_active || _holds > 0) {
            return;
        }
        _continuous = false;
        Position.enableLocationEvents(Position.LOCATION_ONE_SHOT, method(:onPosition));
    }

    function hold() as Void {
        _holds++;
        if (_active) {
            enableContinuous();
        }
    }

    function release() as Void {
        if (_holds > 0) {
            _holds--;
        }
        if (_holds == 0 && _continuous) {
            disable();
        }
    }

    function isContinuous() as Boolean {
        return _continuous;
    }

    private function enableContinuous() as Void {
        if (_continuous) {
            return;
        }
        _continuous = true;
        // Let the watch choose how many satellite systems the street needs (SatIQ),
        // else all of them: the default can be GPS alone, poor between buildings.
        if ((Position has :hasConfigurationSupport) && (Position has :CONFIGURATION_SAT_IQ)) {
            var modes = [Position.CONFIGURATION_SAT_IQ, Position.CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1] as Array<Position.Configuration>;
            for (var i = 0; i < modes.size(); i++) {
                try {
                    if (Position.hasConfigurationSupport(modes[i])) {
                        Position.enableLocationEvents({ :acquisitionType => Position.LOCATION_CONTINUOUS, :configuration => modes[i] }, method(:onPosition));
                        return;
                    }
                } catch (e) {
                    // Not on this watch after all: the next one, or the default.
                }
            }
        }
        Position.enableLocationEvents(Position.LOCATION_CONTINUOUS, method(:onPosition));
    }

    private function disable() as Void {
        _continuous = false;
        Position.enableLocationEvents(Position.LOCATION_DISABLE, method(:onPosition));
    }

    // Rough metres for the fix quality (Position.Info has no metre accuracy).
    function accuracyMeters() as Float {
        if (accuracy == Position.QUALITY_GOOD) {
            return 6.0f;
        } else if (accuracy == Position.QUALITY_USABLE) {
            return 15.0f;
        } else if (accuracy == Position.QUALITY_POOR) {
            return 40.0f;
        }
        return 100.0f;
    }

    // May a trip be planned from this position? `ageS`: seconds since it was taken,
    // or null when the watch doesn't say.
    function plannable(q as Position.Quality, ageS as Number?) as Boolean {
        if (q >= Position.QUALITY_POOR) {
            return true;
        }
        return q == Position.QUALITY_LAST_KNOWN && ageS != null && ageS >= 0 && ageS <= LAST_KNOWN_MAX_S;
    }

    // The held position is recent enough to plan from.
    function readyToPlan(nowMs as Number) as Boolean {
        return hasFix && (nowMs - _posMs) < PLAN_MAX_AGE_MS;
    }

    // A fix good and fresh enough to steer by.
    // A live fix (POOR or better: city streets often report POOR) from the last
    // 15 s. LAST_KNOWN and stale positions don't count: indoors they are where
    // the trip was planned, which produced a bogus "Next: 3m".
    function hasGoodFix(nowMs as Number) as Boolean {
        return hasFix && accuracy >= Position.QUALITY_POOR && (nowMs - lastFixMs) < 15000;
    }

    // The way the watch points (degrees), from the compass; null when it has none.
    // Only while standing still: moving, the arm swings and GPS knows better.
    function compassDeg() as Float? {
        var info = Activity.getActivityInfo();
        var h = (info != null) ? info.currentHeading : null;
        if (h == null) {
            return null;
        }
        var d = (h * 180.0f / Math.PI).toFloat();
        return (d < 0.0f) ? d + 360.0f : d;
    }

    function headingDeg() as Float {
        var d = (headingRad * 180.0f / Math.PI).toFloat();
        return (d < 0.0f) ? d + 360.0f : d;
    }

    function setListener(cb as Method?) as Void {
        _onUpdateCb = cb;
    }

    function setNextWaypoint(key as String, latVal as Double?, lonVal as Double?) as Void {
        if (!key.equals(_alertKey)) {
            _alertKey = key;
            _buzzedFar = false;
            _buzzedNear = false;
        }
        _targetLat = latVal;
        _targetLon = lonVal;
    }

    function getCoordString() as String? {
        if (!hasFix) {
            return null;
        }
        return lat.format("%.5f") + "," + lon.format("%.5f");
    }

    // Only from a fresh, usable fix: indoors the watch hands back the last
    // known position (often where the trip was planned), which made
    // "Next: 3m" appear next to the trip's start point.
    function getDistanceToTarget() as Float? {
        if (!hasGoodFix(System.getTimer()) || _targetLat == null || _targetLon == null) {
            return null;
        }
        return GeoMath.haversineMeters(lat, lon, _targetLat as Double, _targetLon as Double);
    }

    function onPosition(info as Position.Info) as Void {
        Perf.fix();
        applyInfo(info);
        checkProximityAlerts();
        if (_onUpdateCb != null) {
            // Navigate decides itself whether this fix changes what it shows.
            (_onUpdateCb as Method).invoke();
        } else {
            WatchUi.requestUpdate();
        }
    }

    private function applyInfo(info as Position.Info) as Void {
        var acc = info.accuracy;
        accuracy = (acc != null) ? acc : Position.QUALITY_NOT_AVAILABLE;
        var pos = info.position;
        if (pos != null && accuracy != Position.QUALITY_NOT_AVAILABLE) {
            var deg = pos.toDegrees();
            lat = deg[0];
            lon = deg[1];
            hasApprox = true;
            var when = info.when;
            var age = (when != null) ? (Time.now().value() - when.value()).toNumber() : null;
            if (plannable(accuracy, age)) {
                hasFix = true;
                var live = accuracy >= Position.QUALITY_POOR;
                _posMs = System.getTimer() - ((live || age == null) ? 0 : age * 1000);
                if (live) {
                    lastFixMs = System.getTimer();
                }
            }
        }
        // Without a live fix the last speed means nothing: "still walking" from
        // before a tunnel must not steer the arrow or the turn-around check.
        var sp = info.speed;
        if (accuracy < Position.QUALITY_POOR) {
            speed = 0.0f;
        } else if (sp != null) {
            speed = sp;
        }
        var hd = info.heading;
        // GPS course is noise when standing still.
        if (hd != null && speed > 0.6f) {
            headingRad = hd;
        }
    }

    private function checkProximityAlerts() as Void {
        if (!hasGoodFix(System.getTimer()) || _targetLat == null || _targetLon == null) {
            return;
        }
        var d = GeoMath.haversineMeters(lat, lon, _targetLat as Double, _targetLon as Double);
        if (d <= 25.0f && !_buzzedNear) {
            _buzzedNear = true;
            _buzzedFar = true;
            buzz([
                new Attention.VibeProfile(90, 220),
                new Attention.VibeProfile(0, 120),
                new Attention.VibeProfile(90, 220)
            ]);
        } else if (d <= 100.0f && !_buzzedFar) {
            _buzzedFar = true;
            buzz([new Attention.VibeProfile(65, 180)]);
        }
    }

    private function buzz(profiles as Array<Attention.VibeProfile>) as Void {
        if (Attention has :vibrate) {
            Attention.vibrate(profiles);
        }
    }
}
