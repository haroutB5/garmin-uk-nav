import Toybox.Lang;
import Toybox.StringUtil;
import Toybox.Math;

// Pure navigation logic for the Navigate view: no UI, no sensors, no timers, so
// it can be unit tested (NavLogicTests.mc, built only with --unit-test).
//
// Geometry works in a local flat frame in metres (x east, y north) around the
// first point of the leg. Over a walking leg (a few km) the error is < 0.1%.
module NavLogic {
    const M_PER_DEG_LAT = 111320.0f;

    // --- Arrow kinds for the banner ---
    enum {
        ARROW_STRAIGHT = 0,
        ARROW_LEFT = 1,
        ARROW_RIGHT = 2,
        ARROW_SLIGHT_LEFT = 3,
        ARROW_SLIGHT_RIGHT = 4,
        ARROW_SHARP_LEFT = 5,
        ARROW_SHARP_RIGHT = 6,
        ARROW_UTURN = 7,
        ARROW_ROUNDABOUT = 8,
        ARROW_ARRIVE = 9,
        ARROW_DEPART = 10
    }

    // Thresholds
    const PASS_M = 8.0f;          // a turn counts as passed this far beyond it
    const OFF_ROUTE_M = 30.0f;    // further than this from the route (plus a margin for a poor fix)...
    const OFF_ROUTE_MS = 8000;    // ...for this long, and not keeping pace with it: off route
    const OFF_FAR_M = 30.0f;      // this much further still...
    const OFF_FAR_MS = 4000;      // ...needs only this long
    const OFF_PACE = 0.85f;       // this share of his way is progress along the route...
    const OFF_DRIFT = 0.35f;      // ...and he gets no further from it than this share: GPS drift or a parallel path
    const ARRIVE_M = 18.0f;       // leg end reached
    const TILE_MOVE_M = 55.0f;    // new map tile after moving this far
    const TILE_TURN_DEG = 35.0f;  // ...or turning this much
    const TILE_MIN_MS = 8000;     // ...but at most every 8 s
    const REROUTE_GAP_MS = 15000;  // at most one reroute per 15 s
    const ANSWER_LOST_MS = 30000;    // no answer at all by then: it is not coming
    const REROUTE_ANSWER_MS = 12000; // no answer by then: guide back to the route meanwhile
    const EDGE_PX = 100;           // fetch more streets this close (z17 px ~75 m) to the corridor's edge
    const EDGE_GAP_MS = 20000;     // ...at most every 20 s

    // Alert levels per step: 0 none, 1 at ~100 m, 2 at ~25 m, 3 at the turn
    const ALERT_FAR_M = 100.0f;
    const ALERT_NEAR_M = 25.0f;
    const ALERT_NOW_M = 10.0f;

    // --- Turn around (0.3.5) ---
    // He is walking away from the route ahead: the route point TA_LOOKAHEAD_M
    // ahead of him is more than TA_ON_DEG off his GPS course, for a sustained
    // stretch. It clears once that point is within TA_OFF_DEG of his course
    // (the gap between 120 and 60 is the hysteresis).
    const TA_LOOKAHEAD_M = 25.0f;  // aim at the route this far ahead of him
    const TA_MIN_AIM_M = 8.0f;     // aim point nearer than this: its bearing is noise, no decision
    const TA_END_M = 20.0f;        // no decision in the last 20 m of a leg (arrival takes over)
    const TA_ON_DEG = 120.0f;      // aim point more than this off his course: walking away
    const TA_OFF_DEG = 60.0f;      // ...less than this: heading along the route
    const TA_MOVING_MPS = 0.7f;    // GPS course is only used above this speed; standing still holds the state
    const TA_FIXES = 3;            // mid-route: at least this many wrong-way fixes in a row...
    const TA_DIST_M = 20.0f;       // ...covering at least this far
    const TA_EARLY_FIXES = 2;      // at Start / right after a reroute: sooner...
    const TA_EARLY_DIST_M = 5.0f;  // ...after a few metres
    const TA_EARLY_END_M = 30.0f;  // the early window ends after this far walked the right way
    const TA_PROGRESS_M = 6.0f;    // gaining this much along the route during a stretch cancels it (sharp turns)
    const TA_CLEAR_FIXES = 2;      // fixes heading along the route before the prompt clears
    const MISS_M = 20.0f;          // this far past a turn he did not take (plus a margin for a poor fix; a wide road is less)...
    const MISS_DEG = 120.0f;       // ...with the turn this far behind his course...
    const MISS_FIXES = 3;          // ...for this many fixes in a row: he missed it
    const TA_REROUTE_M = 50.0f;    // carries on this far despite the prompt: he means it, find a way from here

    // Results of TurnAround.onFix / DestHint.onFix
    const EV_NONE = 0;
    const EV_SHOW = 1;
    const EV_CLEAR = 2;

    // --- Trains and buses ---
    const STOP_NEAR_M = 120.0f;    // the stop to get off at counts as reached this close ahead
    const PASS_STOP_M = 30.0f;     // ...the ones before it here
    const THEN_M = 40.0f;          // two turns closer than this are told together
    const GET_READY_M = 1500.0f;   // no stop list: warn this far before the last stop
    const OFF_VEHICLE_MPS = 2.5f;  // slower than this: could be on foot
    const NEXT_LEG_M = 60.0f;      // this close to where the next part starts...
    const NEXT_LEG_MS = 10000;     // ...on foot for this long: he is off the train
    const MISSED_M = 350.0f;       // carried this far past the stop...
    const MISSED_MPS = 4.0f;       // ...and still riding
    const MISSED_FIXES = 4;
    const STATION_M = 80.0f;       // GPS lost this close to the station: he is probably inside

    // --- Destination close behind (0.3.5, information only) ---
    // The map may have no path that way (an OSM gap), so this never changes the
    // route or the guidance chip: it is a note, shown once per approach.
    const DB_NEAR_M = 150.0f;      // straight line to the destination under this...
    const DB_BEHIND_DEG = 120.0f;  // ...and it is more than this off his course...
    const DB_DETOUR = 2.0f;        // ...and the route left is more than this times the straight line
    const DB_HIDE_DEG = 90.0f;     // hide once it is less than this off his course
    const DB_HIDE_M = 170.0f;      // ...or he is further than this
    const DB_RESET_M = 250.0f;     // further than this: the next approach may show it again

    // Decode the server's delta-encoded polyline ([lat0e5, lon0e5, dLat, dLon, ...]).
    function decodePoly(flat as Array) as Array<Array<Double>> {
        var out = [] as Array<Array<Double>>;
        var lat = 0;
        var lon = 0;
        var n = flat.size();
        for (var i = 0; i + 1 < n; i += 2) {
            var a = flat[i];
            var b = flat[i + 1];
            if (!(a instanceof Lang.Number || a instanceof Lang.Long || a instanceof Lang.Float || a instanceof Lang.Double)) {
                break;
            }
            var ai = (a as Numeric).toNumber();
            var bi = (b as Numeric).toNumber();
            if (i == 0) {
                lat = ai;
                lon = bi;
            } else {
                lat += ai;
                lon += bi;
            }
            out.add([lat.toDouble() / 100000.0d, lon.toDouble() / 100000.0d] as Array<Double>);
        }
        return out;
    }

    // Arrow from the server's turn type and modifier.
    function arrowFor(typ as String?, mod as String?) as Number {
        var t = (typ != null) ? typ : "";
        var m = (mod != null) ? mod : "";
        if (t.equals("arr")) { return ARROW_ARRIVE; }
        if (t.equals("dep")) { return ARROW_DEPART; }
        if (t.equals("rb")) { return ARROW_ROUNDABOUT; }
        if (m.equals("l")) { return ARROW_LEFT; }
        if (m.equals("r")) { return ARROW_RIGHT; }
        if (m.equals("sl")) { return ARROW_SLIGHT_LEFT; }
        if (m.equals("sr")) { return ARROW_SLIGHT_RIGHT; }
        if (m.equals("shl")) { return ARROW_SHARP_LEFT; }
        if (m.equals("shr")) { return ARROW_SHARP_RIGHT; }
        if (m.equals("u")) { return ARROW_UTURN; }
        return ARROW_STRAIGHT;
    }

    // Arm angle for the banner arrow, clockwise from straight ahead.
    function angleForMod(mod as String?) as Number {
        var m = (mod != null) ? mod : "";
        if (m.equals("l")) { return -90; }
        if (m.equals("r")) { return 90; }
        if (m.equals("sl")) { return -45; }
        if (m.equals("sr")) { return 45; }
        if (m.equals("shl")) { return -135; }
        if (m.equals("shr")) { return 135; }
        if (m.equals("u")) { return 180; }
        return 0;
    }

    // "1 KING'S BOULEVARD, LONDON" -> "1 King's Boulevard, London" (TfL
    // returns some addresses in capitals). Mixed-case names are left alone.
    function niceName(s as String) as String {
        if (!s.toUpper().equals(s) || s.toLower().equals(s)) {
            return s;
        }
        var src = s.toCharArray();
        var out = [] as Array<Char>;
        var word = [] as Array<Char>;
        for (var i = 0; i <= src.size(); i++) {
            var c = (i < src.size()) ? src[i] : ' ';
            var sep = (c == ' ' || c == ',' || c == '-' || c == '(' || c == ')' || c == '/');
            if (!sep) {
                word.add(c);
                continue;
            }
            // Words with a digit (postcodes, "A40") stay in capitals.
            var hasDigit = false;
            for (var j = 0; j < word.size(); j++) {
                if (word[j] >= '0' && word[j] <= '9') { hasDigit = true; }
            }
            for (var j = 0; j < word.size(); j++) {
                out.add((hasDigit || j == 0) ? word[j] : word[j].toLower());
            }
            word = [] as Array<Char>;
            if (i < src.size()) {
                out.add(c);
            }
        }
        return StringUtil.charArrayToString(out);
    }

    // Banner distance: "850 m" -> rounded to 10 m above 100 m, 5 m below; "1.2 km" from 1 km.
    function formatTurnDist(m as Float) as String {
        if (m < 0.0f) {
            m = 0.0f;
        }
        if (m >= 1000.0f) {
            return (m / 1000.0f).format("%.1f") + " km";
        }
        var step = (m >= 100.0f) ? 10 : 5;
        var r = ((m.toNumber() + step / 2) / step) * step;
        return r.toString() + " m";
    }

    // "14:28" -> minutes since midnight, or -1.
    function parseHHMM(s as String?) as Number {
        if (s == null || s.length() < 4) {
            return -1;
        }
        var idx = s.find(":");
        if (idx == null) {
            return -1;
        }
        var hs = s.substring(0, idx);
        var ms = s.substring(idx + 1, s.length());
        var h = (hs != null) ? hs.toNumber() : null;
        var mi = (ms != null) ? ms.toNumber() : null;
        if (h == null || mi == null) {
            return -1;
        }
        return h * 60 + mi;
    }

    // Minutes from a to b on a 24 h clock, in (-720, 720].
    function minutesBetween(a as Number, b as Number) as Number {
        var d = b - a;
        while (d > 720) { d -= 1440; }
        while (d <= -720) { d += 1440; }
        return d;
    }

    // Stops still to ride when there is no GPS: spread the ride evenly between
    // departure and arrival. Uses seconds so the countdown moves inside a minute.
    function stopsLeftByTimetable(nStops as Number, depMin as Number, arrMin as Number, nowSec as Number) as Number {
        if (nStops <= 0) {
            return 0;
        }
        if (depMin < 0 || arrMin < 0) {
            return nStops;
        }
        var span = minutesBetween(depMin, arrMin) * 60;
        if (span <= 0) {
            span = 60;
        }
        var nowMin = nowSec / 60;
        var elapsed = minutesBetween(depMin, nowMin) * 60 + (nowSec % 60);
        if (elapsed <= 0) {
            return nStops;
        }
        if (elapsed >= span) {
            return 0;
        }
        var passed = (elapsed * nStops) / span;
        return nStops - passed;
    }

    // Stops still to ride from GPS: `stopAlong` holds the along-chain distance of
    // each stop (first stop is the one after boarding). The last stop counts as
    // reached `nearM` ahead, time to get up; the others only once the train is there
    // ("next stop" said on the way to the stop before would send him off too early).
    function stopsLeftByAlong(stopAlong as Array<Float>, along as Float, nearM as Float) as Number {
        var left = 0;
        for (var i = 0; i < stopAlong.size(); i++) {
            if (stopAlong[i] > along + ((i == stopAlong.size() - 1) ? nearM : PASS_STOP_M)) {
                left++;
            }
        }
        return left;
    }

    // "Aldwych / Drury Lane" -> "Aldwych"
    function beforeSlash(name as String) as String {
        var at = name.find(" / ");
        return (at != null && at > 0) ? name.substring(0, at) as String : name;
    }

    // Where the stops are when nobody knows: spread evenly, the last one (the only
    // one that is certain) at the end of the line.
    function evenStops(total as Float, n as Number) as Array<Float> {
        var out = [] as Array<Float>;
        for (var i = 1; i <= n; i++) {
            out.add(total * i / n);
        }
        return out;
    }

    // Stops left by the clock after GPS went: its error against the last GPS count
    // (`calib`) still holds, and it never goes back up.
    function carryStops(byClock as Number, calib as Number, lastGps as Number) as Number {
        var v = byClock + calib;
        if (v < 0) { v = 0; }
        return (v > lastGps) ? lastGps : v;
    }

    // "left" / "right" when the turn after the current one comes right behind it.
    function thenTurn(steps as NavSteps, typ as String?, mod as String?) as String {
        var i = steps.current;
        if (i + 1 >= steps.count() || steps.stepAlong[i + 1] - steps.stepAlong[i] > THEN_M || "arr".equals(typ) || mod == null) {
            return "";
        }
        var a = angleForMod(mod);
        return (a == 0 || a == 180) ? "" : ((a < 0) ? "left" : "right");
    }

    // Should we ask for a new following-map tile?
    function needNewTile(hasTile as Boolean, movedM as Float, headingDeltaDeg as Float, msSinceLast as Number, inFlight as Boolean) as Boolean {
        if (inFlight) {
            return false;
        }
        if (hasTile && msSinceLast < TILE_MIN_MS) {
            return false;
        }
        if (!hasTile) {
            return msSinceLast >= TILE_MIN_MS || msSinceLast < 0;
        }
        return movedM >= TILE_MOVE_M || absF(headingDeltaDeg) >= TILE_TURN_DEG;
    }

    // Nav-tile failures in a row: after the first, retry soon; from the second the
    // map counts as offline (route and arrow drawn natively, "Map offline" chip)
    // and we only retry every 15 s. A good tile resets the count.
    const TILE_OFFLINE_FAILS = 2;

    function mapOffline(fails as Number) as Boolean {
        return fails >= TILE_OFFLINE_FAILS;
    }

    function tileRetryMs(fails as Number) as Number {
        if (fails <= 0) {
            return 0;
        }
        return mapOffline(fails) ? 15000 : 3000;
    }

    // Smallest signed difference b - a between two headings in degrees, in (-180, 180].
    // Initial bearing (degrees clockwise from north) from point 1 to point 2.
    function bearingDeg(lat1 as Double, lon1 as Double, lat2 as Double, lon2 as Double) as Float {
        var dy = (lat2 - lat1) * M_PER_DEG_LAT;
        var dx = (lon2 - lon1) * M_PER_DEG_LAT * Math.cos(lat1 * Math.PI / 180.0d);
        var deg = (Math.atan2(dx, dy) * 180.0d / Math.PI).toFloat();
        return (deg < 0.0f) ? deg + 360.0f : deg;
    }

    function headingDelta(a as Float, b as Float) as Float {
        var d = b - a;
        while (d > 180.0f) { d -= 360.0f; }
        while (d <= -180.0f) { d += 360.0f; }
        return d;
    }

    function absF(v as Float) as Float {
        return (v < 0.0f) ? -v : v;
    }

    // Which alert to fire for the current step, given the distance to the turn
    // and the level already fired for it. Returns the new level (0 = nothing new).
    // stepLen is the length of the approach; a 100 m alert on a 60 m step is skipped.
    function alertFor(distM as Float, firedLevel as Number, stepLen as Float) as Number {
        if (distM <= ALERT_NOW_M && firedLevel < 3) {
            return 3;
        }
        if (distM <= ALERT_NEAR_M && firedLevel < 2) {
            return 2;
        }
        if (distM <= ALERT_FAR_M && firedLevel < 1 && stepLen > ALERT_FAR_M + 30.0f) {
            return 1;
        }
        return 0;
    }

    // How far from the route still counts as on it, for a fix of this accuracy
    // (GpsTracker.accuracyMeters: good 6, usable 15, poor 40).
    function offRouteLimit(accuracyM as Float) as Float {
        return (accuracyM > 6.0f) ? OFF_ROUTE_M + accuracyM - 6.0f : OFF_ROUTE_M;
    }

    // Bluetooth can drop an answer without telling the app. Give up on a request sent
    // `ageMs` ago after a while, or at once when the phone has just come back:
    // waiting for ever would mean never asking again on this walk.
    function answerLost(ageMs as Number, phoneBack as Boolean) as Boolean {
        return phoneBack || ageMs >= ANSWER_LOST_MS;
    }

    // How long to wait before asking for a new route again, after `fails` failures
    // in a row (0: the last one worked).
    function rerouteWaitMs(fails as Number) as Number {
        if (fails <= 0) { return REROUTE_GAP_MS; }
        if (fails == 1) { return 10000; }
        if (fails == 2) { return 20000; }
        return 45000;
    }

    // Seconds from now to the end of the trip: `leftSec` on the part he is on, then
    // each later part. A train or bus he will be in time for leaves when it leaves,
    // so waiting on the platform counts too.
    function secondsToEnd(nowSec as Number, leftSec as Number, legs as Array<Dictionary>, from as Number) as Number {
        var t = nowSec + leftSec;
        for (var i = from; i < legs.size(); i++) {
            var l = legs[i];
            var ride = GeoMath.isNum(l["mins"] as Object?) ? (l["mins"] as Numeric).toNumber() * 60 : 0;
            var m = l["m"] as Object?;
            var walk = "walk".equals(m) || "cycle".equals(m);
            if (!walk && l["dep"] instanceof String && l["arr"] instanceof String) {
                var dep = parseHHMM(l["dep"] as String);
                var arr = parseHHMM(l["arr"] as String);
                if (dep >= 0 && arr >= 0) {
                    var wait = minutesBetween((t / 60) % 1440, dep) * 60 - t % 60;
                    var span = minutesBetween(dep, arr) * 60;
                    if (span > 0) { ride = span; }
                    if (wait > 0) { t += wait; }
                }
            }
            t += ride;
        }
        return t - nowSec;
    }

    // The walk ends at a station and GPS went quiet close to it.
    function enteredStation(leftM as Float, nextIsTransit as Boolean, hadFix as Boolean, fix as Boolean) as Boolean {
        return nextIsTransit && hadFix && !fix && leftM <= STATION_M;
    }

    // The destination is close in a straight line, behind him, and the route
    // goes a long way round to reach it (0.3.5).
    function destBehind(straightM as Float, offDeg as Float, routeLeftM as Float) as Boolean {
        return straightM < DB_NEAR_M && offDeg > DB_BEHIND_DEG && routeLeftM > DB_DETOUR * straightM;
    }

    // Absolute angle (0..180) between a course and a bearing.
    function offDeg(courseDeg as Float, bearingDeg as Float) as Float {
        return absF(headingDelta(courseDeg, bearingDeg));
    }
}

// Off route or not, one GPS fix at a time. A wrong turn takes him away from the
// route; GPS drift between tall buildings moves the dot sideways while he still
// makes his way along it. So a distance that a drifting fix can reach only
// counts when he is not keeping pace with the route, and only a distance well
// beyond that counts by itself.
class OffRoute {
    var off as Boolean = false;
    private var _since as Number = -1;
    private var _farSince as Number = -1;
    private var _x0 as Float = 0.0f;
    private var _y0 as Float = 0.0f;
    private var _along0 as Float = 0.0f;
    private var _perp0 as Float = 0.0f;

    function initialize() {
    }

    function reset() as Void {
        off = false;
        _since = -1;
        _farSince = -1;
    }

    // Not on the route right now (the dwell may still be running).
    function straying() as Boolean {
        return _since >= 0;
    }

    function onFix(x as Float, y as Float, along as Float, perp as Float, accuracyM as Float, now as Number) as Boolean {
        var limit = NavLogic.offRouteLimit(accuracyM);
        if (perp <= limit) {
            reset();
            return false;
        }
        if (_since < 0) {
            _since = now;
            _x0 = x;
            _y0 = y;
            _along0 = along;
            _perp0 = perp;
        }
        if (perp > limit + NavLogic.OFF_FAR_M) {
            if (_farSince < 0) { _farSince = now; }
        } else {
            _farSince = -1;
        }
        if (_farSince >= 0 && now - _farSince >= NavLogic.OFF_FAR_MS) {
            off = true;
        } else if (now - _since >= NavLogic.OFF_ROUTE_MS) {
            var net = NavPath.dist(_x0, _y0, x, y);
            var pace = net >= 5.0f && (along - _along0) >= NavLogic.OFF_PACE * net && (perp - _perp0) <= NavLogic.OFF_DRIFT * net;
            // Standing still 30 m away says nothing either: wait for a move.
            if (!pace && net >= 5.0f) {
                off = true;
            }
        }
        return off;
    }
}

// Is he off the train? GPS near the start of the next part, at walking speed, for
// a while. One quick fix (a bus at a red light short of the stop) is not enough.
class OffVehicle {
    private var _since as Number = -1;

    function initialize() {
    }

    function reset() as Void {
        _since = -1;
    }

    function onFix(distM as Float, speed as Float, now as Number) as Boolean {
        if (distM > NavLogic.NEXT_LEG_M || speed > NavLogic.OFF_VEHICLE_MPS) {
            _since = -1;
            return false;
        }
        if (_since < 0) { _since = now; }
        return now - _since >= NavLogic.NEXT_LEG_MS;
    }
}

// A leg's route in local metres, with projection of positions onto it.
class NavPath {
    var lat0 as Double = 0.0d;
    var lon0 as Double = 0.0d;
    var kx as Float = 1.0f; // metres per degree of longitude here
    var xs as Array<Float> = [] as Array<Float>;
    var ys as Array<Float> = [] as Array<Float>;
    var cum as Array<Float> = [] as Array<Float>; // along-route distance at each vertex
    var total as Float = 0.0f;

    // Result of the last project(): segment index, along distance, perpendicular distance
    var lastSeg as Number = 0;
    var lastAlong as Float = 0.0f;
    var lastPerp as Float = 0.0f;

    function initialize(pts as Array<Array<Double>>) {
        var n = pts.size();
        if (n == 0) {
            return;
        }
        lat0 = pts[0][0];
        lon0 = pts[0][1];
        kx = (NavLogic.M_PER_DEG_LAT * Math.cos(lat0 * Math.PI / 180.0d)).toFloat();
        var acc = 0.0f;
        for (var i = 0; i < n; i++) {
            var xy = toXY(pts[i][0], pts[i][1]);
            if (i > 0) {
                var dx = xy[0] - xs[i - 1];
                var dy = xy[1] - ys[i - 1];
                acc += Math.sqrt(dx * dx + dy * dy).toFloat();
            }
            xs.add(xy[0]);
            ys.add(xy[1]);
            cum.add(acc);
        }
        total = acc;
    }

    function size() as Number {
        return xs.size();
    }

    function toXY(lat as Double, lon as Double) as Array<Float> {
        return [((lon - lon0) * kx).toFloat(), ((lat - lat0) * NavLogic.M_PER_DEG_LAT).toFloat()] as Array<Float>;
    }

    // Project (x, y) onto the route. Searches near `hintSeg` first (so a route that
    // doubles back does not jump to the other side), then the whole route if that
    // window is far off. Sets lastSeg / lastAlong / lastPerp and returns lastPerp.
    function project(x as Float, y as Float, hintSeg as Number) as Float {
        var nSeg = xs.size() - 1;
        if (nSeg < 1) {
            lastSeg = 0;
            lastAlong = 0.0f;
            lastPerp = (xs.size() == 1) ? dist(x, y, xs[0], ys[0]) : 0.0f;
            return lastPerp;
        }
        var lo = hintSeg - 2;
        var hi = hintSeg + 8;
        if (lo < 0) { lo = 0; }
        if (hi > nSeg - 1) { hi = nSeg - 1; }
        projectRange(x, y, lo, hi);
        if (lastPerp > NavLogic.OFF_ROUTE_M && (lo > 0 || hi < nSeg - 1)) {
            var seg = lastSeg;
            var along = lastAlong;
            var perp = lastPerp;
            projectRange(x, y, 0, nSeg - 1);
            if (lastPerp >= perp - 1.0f) {
                lastSeg = seg;
                lastAlong = along;
                lastPerp = perp;
            }
        }
        return lastPerp;
    }

    private function projectRange(x as Float, y as Float, lo as Number, hi as Number) as Void {
        var best = 1.0e9f;
        var bestSeg = lo;
        var bestAlong = 0.0f;
        for (var i = lo; i <= hi; i++) {
            var ax = xs[i];
            var ay = ys[i];
            var dx = xs[i + 1] - ax;
            var dy = ys[i + 1] - ay;
            var len2 = dx * dx + dy * dy;
            var t = 0.0f;
            if (len2 > 0.0001f) {
                t = ((x - ax) * dx + (y - ay) * dy) / len2;
                if (t < 0.0f) { t = 0.0f; }
                if (t > 1.0f) { t = 1.0f; }
            }
            var px = ax + t * dx;
            var py = ay + t * dy;
            var d = dist(x, y, px, py);
            if (d < best) {
                best = d;
                bestSeg = i;
                bestAlong = cum[i] + t * (cum[i + 1] - cum[i]);
            }
        }
        lastSeg = bestSeg;
        lastAlong = bestAlong;
        lastPerp = best;
    }

    // Along-route distance of a point (for placing turns and stops on the route).
    function alongOf(lat as Double, lon as Double, hintSeg as Number) as Float {
        var xy = toXY(lat, lon);
        project(xy[0], xy[1], hintSeg);
        return lastAlong;
    }

    // [lat, lon] of the point `along` metres along the route.
    function pointAt(along as Float) as Array<Double> {
        if (xs.size() == 0) {
            return [lat0, lon0] as Array<Double>;
        }
        var xy = xyAt(along);
        return [lat0 + (xy[1] / NavLogic.M_PER_DEG_LAT).toDouble(), lon0 + (xy[0] / kx).toDouble()] as Array<Double>;
    }

    // [x, y] (local metres) of the point `along` metres along the route.
    function xyAt(along as Float) as Array<Float> {
        var n = xs.size();
        if (n == 0) {
            return [0.0f, 0.0f] as Array<Float>;
        }
        var i = 1;
        while (i < n - 1 && cum[i] < along) {
            i++;
        }
        var x = xs[n - 1];
        var y = ys[n - 1];
        if (n > 1) {
            var seg = cum[i] - cum[i - 1];
            var t = (seg > 0.001f) ? (along - cum[i - 1]) / seg : 0.0f;
            if (t < 0.0f) { t = 0.0f; }
            if (t > 1.0f) { t = 1.0f; }
            x = xs[i - 1] + t * (xs[i] - xs[i - 1]);
            y = ys[i - 1] + t * (ys[i] - ys[i - 1]);
        }
        return [x, y] as Array<Float>;
    }

    // Turn around (0.3.5): [bearing (deg from north), distance (m)] from (x, y)
    // to the route point `ahead` metres past `along` (clamped to the route's end).
    function aimFrom(x as Float, y as Float, along as Float, ahead as Float) as Array<Float> {
        var a = along + ahead;
        if (a > total) { a = total; }
        var p = xyAt(a);
        var dx = p[0] - x;
        var dy = p[1] - y;
        var deg = (Math.atan2(dx, dy) * 180.0d / Math.PI).toFloat();
        if (deg < 0.0f) { deg += 360.0f; }
        return [deg, Math.sqrt(dx * dx + dy * dy).toFloat()] as Array<Float>;
    }

    // Direction of travel (degrees clockwise from north) on segment `seg`.
    function bearingAt(seg as Number) as Float {
        if (xs.size() < 2) {
            return 0.0f;
        }
        if (seg > xs.size() - 2) { seg = xs.size() - 2; }
        if (seg < 0) { seg = 0; }
        var dx = xs[seg + 1] - xs[seg];
        var dy = ys[seg + 1] - ys[seg];
        var deg = (Math.atan2(dx, dy) * 180.0d / Math.PI).toFloat();
        return (deg < 0.0f) ? deg + 360.0f : deg;
    }

    static function dist(x1 as Float, y1 as Float, x2 as Float, y2 as Float) as Float {
        var dx = x2 - x1;
        var dy = y2 - y1;
        return Math.sqrt(dx * dx + dy * dy).toFloat();
    }
}

// Turn-by-turn step tracking on one walking leg.
class NavSteps {
    var stepAlong as Array<Float> = [] as Array<Float>;
    var current as Number = 0;          // index of the turn we are heading for
    var fired as Number = 0;            // alert level already fired for `current`

    // turnsXY: [[x, y], ...] in the path's frame; path: the leg's NavPath.
    function initialize(path as NavPath, turnLatLon as Array<Array<Double>>) {
        var hint = 0;
        for (var i = 0; i < turnLatLon.size(); i++) {
            var a = path.alongOf(turnLatLon[i][0], turnLatLon[i][1], hint);
            hint = path.lastSeg;
            // Keep the list monotonic even if a turn projects slightly backwards.
            if (i > 0 && a < stepAlong[i - 1]) {
                a = stepAlong[i - 1];
            }
            stepAlong.add(a);
        }
        current = (turnLatLon.size() > 1) ? 1 : 0;
    }

    function count() as Number {
        return stepAlong.size();
    }

    // Advance from the walker's along-route distance and straight-line distances
    // to the current and next turn. Returns true when the step changed.
    function update(along as Float, distCur as Float, distNext as Float) as Boolean {
        var n = stepAlong.size();
        var changed = false;
        while (current < n - 1) {
            var passed = along > stepAlong[current] + NavLogic.PASS_M;
            // Closer to the next turn than to this one, and already near or past this one.
            var skipped = distNext >= 0.0f && distNext < distCur && along >= stepAlong[current] - 20.0f;
            if (passed || skipped) {
                current++;
                fired = 0;
                changed = true;
                // After moving on, straight-line distances no longer apply to the new pair.
                distNext = -1.0f;
            } else {
                break;
            }
        }
        return changed;
    }

    function distanceToCurrent(along as Float) as Float {
        if (stepAlong.size() == 0) {
            return 0.0f;
        }
        var d = stepAlong[current] - along;
        return (d < 0.0f) ? 0.0f : d;
    }

    // Length of the approach to the current turn (from the previous turn).
    function approachLength() as Float {
        if (current == 0 || stepAlong.size() == 0) {
            return 0.0f;
        }
        return stepAlong[current] - stepAlong[current - 1];
    }
}

// Turn around (0.3.5): decides, one GPS fix at a time, when the walker is
// heading away from the route ahead. Pure state machine: the view feeds it the
// position, the along-route distance, and how far the route point ahead is off
// his GPS course; it answers EV_SHOW (prompt + alert), EV_CLEAR or EV_NONE.
//
// - Standing still (or no decision possible) holds the current state: the
//   compass is not used, because on a wrist the watch top points across the
//   body (often 45-90 deg from where he faces), which a 120 deg test can't absorb.
// - "Early" (at the start of a leg and right after a reroute) needs only
//   TA_EARLY_FIXES / TA_EARLY_DIST_M; mid-route it needs TA_FIXES / TA_DIST_M.
// - A stretch is cancelled when he gains TA_PROGRESS_M along the route (passing
//   a sharp turn briefly puts the point ahead behind him).
class TurnAround {
    var active as Boolean = false;
    var early as Boolean = true;
    private var _n as Number = 0;        // wrong-way fixes in a row
    private var _m as Float = 0.0f;      // distance covered over them
    private var _along0 as Float = 0.0f; // along-route distance when the stretch began
    private var _ok as Number = 0;       // right-way fixes in a row while active
    private var _miss as Number = 0;     // fixes in a row past a turn he did not take
    private var _awayM as Float = 0.0f;  // walked the wrong way since the prompt
    private var _goodM as Float = 0.0f;  // distance walked the right way (ends the early window)
    private var _hasLast as Boolean = false;
    private var _lx as Float = 0.0f;
    private var _ly as Float = 0.0f;

    function initialize() {
    }

    function reset(isEarly as Boolean) as Void {
        active = false;
        early = isEarly;
        _miss = 0;
        _n = 0;
        _m = 0.0f;
        _ok = 0;
        _goodM = 0.0f;
        _awayM = 0.0f;
        _hasLast = false;
    }

    // He has carried on well past the prompt.
    function wantsReroute() as Boolean {
        return active && _awayM >= NavLogic.TA_REROUTE_M;
    }

    // A new route was asked for: he gets another TA_REROUTE_M before the next one.
    function rerouteAsked() as Void {
        _awayM = 0.0f;
    }

    // He walked straight past the turn: say so at once. The rule above needs far
    // longer there, because the street he should have taken is beside him, not behind.
    // turnM: distance to the turn; turnOffDeg: angle between his course and the turn;
    // atTurn: the nearest point of the route is still the turn itself.
    function onTurn(turnM as Float, turnOffDeg as Float, atTurn as Boolean, moving as Boolean, accuracyM as Float) as Number {
        if (active || !moving) {
            return NavLogic.EV_NONE;
        }
        var margin = (accuracyM > 6.0f) ? accuracyM - 6.0f : 0.0f;
        if (!atTurn || turnM < NavLogic.MISS_M + margin || turnOffDeg < NavLogic.MISS_DEG) {
            _miss = 0;
            return NavLogic.EV_NONE;
        }
        _miss++;
        if (_miss < NavLogic.MISS_FIXES) {
            return NavLogic.EV_NONE;
        }
        _miss = 0;
        _ok = 0;
        _awayM = 0.0f;
        early = false;
        active = true;
        return NavLogic.EV_SHOW;
    }

    // x, y: position (local metres); along: along-route distance; offDeg: absolute
    // angle between his course and the bearing to the route point ahead;
    // moving: speed above TA_MOVING_MPS; decidable: the point ahead is far enough
    // to have a bearing and he is not at the end of the leg.
    function onFix(x as Float, y as Float, along as Float, offDeg as Float, moving as Boolean, decidable as Boolean) as Number {
        var step = _hasLast ? NavPath.dist(_lx, _ly, x, y) : 0.0f;
        _lx = x;
        _ly = y;
        _hasLast = true;
        if (!moving || !decidable) {
            return NavLogic.EV_NONE;
        }
        if (active) {
            if (offDeg < NavLogic.TA_OFF_DEG) {
                _ok++;
                if (_ok >= NavLogic.TA_CLEAR_FIXES) {
                    active = false;
                    _ok = 0;
                    _n = 0;
                    _m = 0.0f;
                    return NavLogic.EV_CLEAR;
                }
            } else {
                _ok = 0;
                _awayM += step;
            }
            return NavLogic.EV_NONE;
        }
        if (offDeg > NavLogic.TA_ON_DEG) {
            if (_n == 0) {
                _along0 = along;
                _m = 0.0f;
            } else {
                _m += step;
            }
            _n++;
            if (along > _along0 + NavLogic.TA_PROGRESS_M) {
                // Still getting along the route (e.g. through a sharp turn).
                _n = 0;
                _m = 0.0f;
                return NavLogic.EV_NONE;
            }
            var needN = early ? NavLogic.TA_EARLY_FIXES : NavLogic.TA_FIXES;
            var needM = early ? NavLogic.TA_EARLY_DIST_M : NavLogic.TA_DIST_M;
            if (_n >= needN && _m >= needM) {
                active = true;
                _awayM = 0.0f;
                early = false;
                _ok = 0;
                return NavLogic.EV_SHOW;
            }
            return NavLogic.EV_NONE;
        }
        // Not walking away: any stretch is broken.
        _n = 0;
        _m = 0.0f;
        if (offDeg < NavLogic.TA_OFF_DEG) {
            _goodM += step;
            if (_goodM >= NavLogic.TA_EARLY_END_M) {
                early = false;
            }
        }
        return NavLogic.EV_NONE;
    }
}

// Destination close behind (0.3.5): information only, at most once per approach.
class DestHint {
    var shown as Boolean = false;
    private var _used as Boolean = false;

    function initialize() {
    }

    // straightM: straight line to the destination; offDeg: absolute angle between
    // his course and the destination's bearing; routeLeftM: route distance left.
    function onFix(straightM as Float, offDeg as Float, routeLeftM as Float, moving as Boolean) as Number {
        if (straightM > NavLogic.DB_RESET_M) {
            // Well away: a later approach may show it again.
            _used = false;
            if (shown) {
                shown = false;
                return NavLogic.EV_CLEAR;
            }
            return NavLogic.EV_NONE;
        }
        if (shown) {
            var detour = routeLeftM > NavLogic.DB_DETOUR * straightM;
            if (straightM > NavLogic.DB_HIDE_M || !detour || (moving && offDeg < NavLogic.DB_HIDE_DEG)) {
                shown = false;
                return NavLogic.EV_CLEAR;
            }
            return NavLogic.EV_NONE;
        }
        if (_used || !moving) {
            return NavLogic.EV_NONE;
        }
        if (NavLogic.destBehind(straightM, offDeg, routeLeftM)) {
            shown = true;
            _used = true;
            return NavLogic.EV_SHOW;
        }
        return NavLogic.EV_NONE;
    }
}
