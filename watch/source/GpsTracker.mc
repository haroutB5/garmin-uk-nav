import Toybox.Attention;
import Toybox.Lang;
import Toybox.Math;
import Toybox.Position;
import Toybox.System;
import Toybox.WatchUi;

// Battery: outside Navigate (and the live map) the app only asks for one-shot
// fixes (on start and when a screen needs a fresh position). Screens that follow
// the walker call hold() in onShow and release() in onHide, which switches to
// continuous GPS only while at least one of them is visible.
class GpsTracker {
    var hasFix as Boolean = false;
    var lat as Double = 51.5074d;
    var lon as Double = -0.1278d;
    var headingRad as Float = 0.0f;
    var speed as Float = 0.0f;
    var lastFixMs as Number = -1000000;
    var accuracy as Position.Quality = Position.QUALITY_NOT_AVAILABLE;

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

    // A fix good and fresh enough to steer by.
    // A live fix (POOR or better: city streets often report POOR) from the last
    // 15 s. LAST_KNOWN and stale positions don't count: indoors they are where
    // the trip was planned, which produced a bogus "Next: 3m".
    function hasGoodFix(nowMs as Number) as Boolean {
        return hasFix && accuracy >= Position.QUALITY_POOR && (nowMs - lastFixMs) < 15000;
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
            (_onUpdateCb as Method).invoke();
        }
        WatchUi.requestUpdate();
    }

    private function applyInfo(info as Position.Info) as Void {
        var acc = info.accuracy;
        accuracy = (acc != null) ? acc : Position.QUALITY_NOT_AVAILABLE;
        var pos = info.position;
        if (pos != null && accuracy != Position.QUALITY_NOT_AVAILABLE) {
            var deg = pos.toDegrees();
            lat = deg[0];
            lon = deg[1];
            hasFix = true;
            if (accuracy >= Position.QUALITY_POOR) {
                lastFixMs = System.getTimer();
            }
        }
        var sp = info.speed;
        if (sp != null) {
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
