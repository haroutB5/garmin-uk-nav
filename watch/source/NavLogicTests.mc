import Toybox.Lang;
import Toybox.Math;
import Toybox.Test;

// Unit tests for the pure navigation logic (NavLogic, NavPath, NavSteps).
// Compiled only into test builds: monkeyc --unit-test, run with monkeydo -t.

// Helpers (a test-only class, so the runner doesn't treat them as tests).
(:test)
class NavTestUtil {
// A straight 300 m walk north then 200 m east, near Oxford Circus.
static function path() as NavPath {
    var lat0 = 51.5150d;
    var lon0 = -0.1420d;
    var dLat = 300.0d / 111320.0d;
    var kx = 111320.0d * Math.cos(lat0 * Math.PI / 180.0d);
    var dLon = 200.0d / kx;
    return new NavPath([
        [lat0, lon0] as Array<Double>,
        [lat0 + dLat, lon0] as Array<Double>,
        [lat0 + dLat, lon0 + dLon] as Array<Double>
    ] as Array<Array<Double>>);
}

static function near(a as Float, b as Float, tol as Float) as Boolean {
    var d = a - b;
    return d <= tol && d >= -tol;
}
}

(:test)
function testDecodePoly(logger as Test.Logger) as Boolean {
    var pts = NavLogic.decodePoly([5151500, -14200, 10, -5, -3, 7]);
    Test.assertEqual(pts.size(), 3);
    Test.assert(NavTestUtil.near(pts[0][0].toFloat(), 51.515f, 0.00001f));
    Test.assert(NavTestUtil.near(pts[1][1].toFloat(), -0.14205f, 0.00001f));
    Test.assert(NavTestUtil.near(pts[2][0].toFloat(), 51.51507f, 0.00001f));
    return true;
}

(:test)
function testArrowChoice(logger as Test.Logger) as Boolean {
    Test.assertEqual(NavLogic.arrowFor("turn", "l"), NavLogic.ARROW_LEFT);
    Test.assertEqual(NavLogic.arrowFor("turn", "r"), NavLogic.ARROW_RIGHT);
    Test.assertEqual(NavLogic.arrowFor("turn", "sl"), NavLogic.ARROW_SLIGHT_LEFT);
    Test.assertEqual(NavLogic.arrowFor("turn", "shr"), NavLogic.ARROW_SHARP_RIGHT);
    Test.assertEqual(NavLogic.arrowFor("turn", "u"), NavLogic.ARROW_UTURN);
    Test.assertEqual(NavLogic.arrowFor("rb", "r"), NavLogic.ARROW_ROUNDABOUT);
    Test.assertEqual(NavLogic.arrowFor("arr", ""), NavLogic.ARROW_ARRIVE);
    Test.assertEqual(NavLogic.arrowFor("dep", "l"), NavLogic.ARROW_DEPART);
    Test.assertEqual(NavLogic.arrowFor("cont", "s"), NavLogic.ARROW_STRAIGHT);
    Test.assertEqual(NavLogic.arrowFor(null, null), NavLogic.ARROW_STRAIGHT);
    Test.assertEqual(NavLogic.angleForMod("l"), -90);
    Test.assertEqual(NavLogic.angleForMod("sr"), 45);
    Test.assertEqual(NavLogic.angleForMod("u"), 180);
    Test.assertEqual(NavLogic.angleForMod(null), 0);
    return true;
}

(:test)
function testFormatTurnDist(logger as Test.Logger) as Boolean {
    Test.assertEqual(NavLogic.formatTurnDist(118.0f), "120 m");
    Test.assertEqual(NavLogic.formatTurnDist(23.0f), "25 m");
    Test.assertEqual(NavLogic.formatTurnDist(-4.0f), "0 m");
    Test.assertEqual(NavLogic.formatTurnDist(1240.0f), "1.2 km");
    return true;
}

(:test)
function testDistanceToPolyline(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    Test.assert(NavTestUtil.near(p.total, 500.0f, 1.0f));
    // 20 m east of the first segment, 100 m up it
    var perp = p.project(20.0f, 100.0f, 0);
    Test.assert(NavTestUtil.near(perp, 20.0f, 0.5f));
    Test.assert(NavTestUtil.near(p.lastAlong, 100.0f, 0.5f));
    Test.assertEqual(p.lastSeg, 0);
    // 15 m north of the second segment, 50 m along it
    perp = p.project(50.0f, 315.0f, 0);
    Test.assert(NavTestUtil.near(perp, 15.0f, 0.5f));
    Test.assert(NavTestUtil.near(p.lastAlong, 350.0f, 0.5f));
    Test.assertEqual(p.lastSeg, 1);
    // Beyond the end: distance to the end point
    perp = p.project(230.0f, 300.0f, 1);
    Test.assert(NavTestUtil.near(perp, 30.0f, 0.5f));
    Test.assert(NavTestUtil.near(p.lastAlong, 500.0f, 0.5f));
    // Bearings: north, then east
    Test.assert(NavTestUtil.near(p.bearingAt(0), 0.0f, 0.5f));
    Test.assert(NavTestUtil.near(p.bearingAt(1), 90.0f, 0.5f));
    return true;
}

(:test)
function testStepAdvanceByPassing(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    var lat0 = 51.5150d;
    var dLat = 300.0d / 111320.0d;
    var kx = 111320.0d * Math.cos(lat0 * Math.PI / 180.0d);
    // Turns: depart, turn right at the corner, arrive
    var s = new NavSteps(p, [
        [lat0, -0.1420d] as Array<Double>,
        [lat0 + dLat, -0.1420d] as Array<Double>,
        [lat0 + dLat, -0.1420d + 200.0d / kx] as Array<Double>
    ] as Array<Array<Double>>);
    Test.assertEqual(s.count(), 3);
    Test.assertEqual(s.current, 1);
    Test.assert(NavTestUtil.near(s.distanceToCurrent(180.0f), 120.0f, 1.0f));
    // Not yet at the corner: no change
    Test.assert(!s.update(250.0f, 50.0f, 210.0f));
    Test.assertEqual(s.current, 1);
    // 10 m past the corner along the route: advance to arrive
    Test.assert(s.update(310.0f, 10.0f, 190.0f));
    Test.assertEqual(s.current, 2);
    Test.assertEqual(s.fired, 0);
    // Never past the last step
    Test.assert(!s.update(600.0f, 100.0f, -1.0f));
    Test.assertEqual(s.current, 2);
    return true;
}

(:test)
function testStepAdvanceCloserToNext(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    var lat0 = 51.5150d;
    var dLat = 300.0d / 111320.0d;
    var kx = 111320.0d * Math.cos(lat0 * Math.PI / 180.0d);
    var s = new NavSteps(p, [
        [lat0, -0.1420d] as Array<Double>,
        [lat0 + dLat, -0.1420d] as Array<Double>,
        [lat0 + dLat, -0.1420d + 200.0d / kx] as Array<Double>
    ] as Array<Array<Double>>);
    // Cut the corner: along says 285 m (just before the turn) but straight-line
    // the next turn is closer than this one -> advance.
    Test.assert(s.update(285.0f, 40.0f, 30.0f));
    Test.assertEqual(s.current, 2);
    // Far before the turn, being "closer to next" (route doubles back) does not skip.
    var s2 = new NavSteps(p, [
        [lat0, -0.1420d] as Array<Double>,
        [lat0 + dLat, -0.1420d] as Array<Double>,
        [lat0 + dLat, -0.1420d + 200.0d / kx] as Array<Double>
    ] as Array<Array<Double>>);
    Test.assert(!s2.update(100.0f, 200.0f, 150.0f));
    Test.assertEqual(s2.current, 1);
    return true;
}

(:test)
function testAlerts(logger as Test.Logger) as Boolean {
    // Long approach: 100 m, then 25 m, then at the turn, each once
    Test.assertEqual(NavLogic.alertFor(140.0f, 0, 300.0f), 0);
    Test.assertEqual(NavLogic.alertFor(95.0f, 0, 300.0f), 1);
    Test.assertEqual(NavLogic.alertFor(80.0f, 1, 300.0f), 0);
    Test.assertEqual(NavLogic.alertFor(24.0f, 1, 300.0f), 2);
    Test.assertEqual(NavLogic.alertFor(8.0f, 2, 300.0f), 3);
    Test.assertEqual(NavLogic.alertFor(2.0f, 3, 300.0f), 0);
    // Short approach (60 m): no 100 m alert
    Test.assertEqual(NavLogic.alertFor(55.0f, 0, 60.0f), 0);
    // Jumping straight to the turn fires the strongest one
    Test.assertEqual(NavLogic.alertFor(5.0f, 0, 300.0f), 3);
    return true;
}

// Walks for the off-route tests: a grid of streets (a corner every 150 m) with
// GPS error that drifts like the real thing: each second it keeps most of the
// last second's error and gets a small random push.
(:test)
class WalkSim {
    private var _seed as Number;
    private var _ex as Float = 0.0f;
    private var _ey as Float = 0.0f;
    var path as NavPath;
    var off as OffRoute = new OffRoute();
    var now as Number = 0;

    function initialize(seed as Number) {
        _seed = seed;
        var lat0 = 51.5150d;
        var lon0 = -0.1420d;
        var kx = 111320.0d * Math.cos(lat0 * Math.PI / 180.0d);
        var pts = [] as Array<Array<Double>>;
        for (var i = 0; i <= 8; i++) {
            var n = ((i + 1) / 2) * 150.0d;
            var e = (i / 2) * 150.0d;
            pts.add([lat0 + n / 111320.0d, lon0 + e / kx] as Array<Double>);
        }
        path = new NavPath(pts);
    }

    // About normal: sum of uniform numbers, -1.7 .. 1.7
    private function rnd() as Float {
        var sum = 0.0f;
        for (var i = 0; i < 4; i++) {
            _seed = (_seed * 1103515 + 12345) & 0x7FFFFFF;
            sum += ((_seed >> 8) & 0xFFFF) / 65536.0f - 0.5f;
        }
        return sum * 1.73f;
    }

    // One second at the true place (x, y), error of `sigma` metres.
    function fix(x as Float, y as Float, sigma as Float, accuracyM as Float) as Boolean {
        now += 1000;
        _ex = _ex * 0.93f + rnd() * sigma * 0.37f;
        _ey = _ey * 0.93f + rnd() * sigma * 0.37f;
        path.project(x + _ex, y + _ey, path.lastSeg);
        return off.onFix(x + _ex, y + _ey, path.lastAlong, path.lastPerp, accuracyM, now);
    }
}

(:test)
function testOffRouteJitterNeverReroutes(logger as Test.Logger) as Boolean {
    // The whole 1.2 km on the right streets, with good, usable and poor GPS.
    // [error in metres, what the watch says its accuracy is]
    var cases = [[8.0f, 6.0f], [14.0f, 15.0f], [24.0f, 40.0f]] as Array<Array<Float>>;
    var worst = 0.0f;
    for (var c = 0; c < cases.size(); c++) {
        for (var seed = 1; seed <= 4; seed++) {
            var w = new WalkSim(seed * 7919 + c);
            for (var a = 0.0f; a < w.path.total; a += 1.4f) {
                var xy = w.path.xyAt(a);
                Test.assert(!w.fix(xy[0], xy[1], cases[c][0], cases[c][1]));
                if (w.path.lastPerp > worst) { worst = w.path.lastPerp; }
            }
        }
    }
    logger.debug("worst sideways error " + worst.format("%.0f") + " m, no reroute");
    // The noise must be strong enough to mean something.
    Test.assert(worst > 30.0f);
    return true;
}

(:test)
function testOffRouteSidewaysDrift(logger as Test.Logger) as Boolean {
    // 40 m to the side for half a minute between tall buildings, still walking
    // north with the route: no reroute. (The watch calls such fixes good.)
    var p = NavTestUtil.path();
    var o = new OffRoute();
    for (var i = 0; i < 30; i++) {
        p.project(40.0f, 20.0f + i * 1.4f, 0);
        Test.assert(!o.onFix(40.0f, 20.0f + i * 1.4f, p.lastAlong, p.lastPerp, 6.0f, i * 1000));
    }
    Test.assert(o.straying());
    // Back on it: forgotten.
    p.project(5.0f, 70.0f, 0);
    o.onFix(5.0f, 70.0f, p.lastAlong, p.lastPerp, 6.0f, 31000);
    Test.assert(!o.straying());
    // Standing still 40 m away (a coffee): nothing to reroute.
    for (var i = 0; i < 60; i++) {
        Test.assert(!o.onFix(40.0f, 70.0f, 70.0f, 40.0f, 6.0f, 40000 + i * 1000));
    }
    return true;
}

(:test)
function testOffRouteRealWrongTurn(logger as Test.Logger) as Boolean {
    // Straight on past the first corner (the route turns right), and a wrong turn
    // left halfway up a street: both found within 50 m with good GPS.
    var worst = 0.0f;
    for (var seed = 1; seed <= 4; seed++) {
        for (var turn = 0; turn < 2; turn++) {
            var w = new WalkSim(seed * 104729 + turn);
            var foundAt = -1.0f;
            for (var a = 0.0f; a < 150.0f; a += 1.4f) {
                w.fix(0.0f, a, 5.0f, 6.0f);
                if (turn == 1 && a > 80.0f) { break; }
            }
            for (var d = 0.0f; d < 150.0f && foundAt < 0.0f; d += 1.4f) {
                var hit = (turn == 0) ? w.fix(0.0f, 150.0f + d, 5.0f, 6.0f) : w.fix(-d, 80.0f, 5.0f, 6.0f);
                if (hit) { foundAt = d; }
            }
            Test.assert(foundAt > 0.0f);
            if (foundAt > worst) { worst = foundAt; }
        }
    }
    logger.debug("wrong turn found after at most " + worst.format("%.0f") + " m");
    Test.assert(worst <= 58.0f);
    // A usable fix needs a bit more, a poor one more still, but it is found.
    var w2 = new WalkSim(99);
    var at = -1.0f;
    for (var d = 0.0f; d < 200.0f && at < 0.0f; d += 1.4f) {
        if (w2.fix(-d, 80.0f, 12.0f, 15.0f)) { at = d; }
    }
    logger.debug("usable GPS: after " + at.format("%.0f") + " m");
    Test.assert(at > 0.0f && at < 90.0f);
    return true;
}

(:test)
function testRerouteWait(logger as Test.Logger) as Boolean {
    Test.assertEqual(NavLogic.rerouteWaitMs(0), 15000);
    Test.assertEqual(NavLogic.rerouteWaitMs(1), 10000);
    Test.assertEqual(NavLogic.rerouteWaitMs(2), 20000);
    Test.assertEqual(NavLogic.rerouteWaitMs(9), 45000);
    return true;
}

(:test)
function testRoughStops(logger as Test.Logger) as Boolean {
    var s = NavLogic.evenStops(900.0f, 3);
    Test.assertEqual(s.size(), 3);
    Test.assert(NavLogic.absF(s[0] - 300.0f) < 0.1f && NavLogic.absF(s[2] - 900.0f) < 0.1f);
    // The last stop is reached where the line ends, however wrong the others are.
    Test.assertEqual(NavLogic.stopsLeftByAlong(s, 700.0f, NavLogic.STOP_NEAR_M), 1);
    Test.assertEqual(NavLogic.stopsLeftByAlong(s, 850.0f, NavLogic.STOP_NEAR_M), 0);
    Test.assertEqual(NavLogic.beforeSlash("Aldwych / Drury Lane"), "Aldwych");
    Test.assertEqual(NavLogic.beforeSlash("Victoria"), "Victoria");
    return true;
}

(:test)
function testMissedTurn(logger as Test.Logger) as Boolean {
    // Walks north past a turn at y = 0, one fix every 1.3 m.
    var ta = new TurnAround();
    var at = -1.0f;
    for (var y = -20.0f; y < 60.0f && at < 0.0f; y += 1.3f) {
        var off = (y > 0.0f) ? 180.0f : 0.0f;
        if (ta.onTurn(NavLogic.absF(y), off, true, true, 6.0f) == NavLogic.EV_SHOW) {
            at = y;
        }
    }
    logger.debug("told " + at + " m past the turn");
    Test.assert(ta.active && at >= 20.0f && at <= 25.0f);
    // Across a wide road first, then into the street: nothing.
    ta = new TurnAround();
    for (var y = 0.0f; y < 18.0f; y += 1.3f) {
        Test.assertEqual(ta.onTurn(y, 180.0f, true, true, 6.0f), NavLogic.EV_NONE);
    }
    Test.assertEqual(ta.onTurn(25.0f, 90.0f, true, true, 6.0f), NavLogic.EV_NONE);
    // A weak fix needs more; standing still or a route point that moves on never counts.
    for (var i = 0; i < 6; i++) {
        Test.assertEqual(ta.onTurn(28.0f, 180.0f, true, true, 15.0f), NavLogic.EV_NONE);
        Test.assertEqual(ta.onTurn(40.0f, 180.0f, true, false, 6.0f), NavLogic.EV_NONE);
        Test.assertEqual(ta.onTurn(40.0f, 180.0f, false, true, 6.0f), NavLogic.EV_NONE);
    }
    Test.assert(!ta.active);
    return true;
}

(:test)
function testTurnAroundWantsReroute(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    var ta = new TurnAround();
    var y = 200.0f;
    while (!ta.active) {
        y -= 1.4f;
        TaFeed.fix(ta, p, 0.0f, y, 180.0f, 1.4f);
    }
    Test.assert(!ta.wantsReroute());
    var shown = y;
    while (!ta.wantsReroute() && y > 20.0f) {
        y -= 1.4f;
        TaFeed.fix(ta, p, 0.0f, y, 180.0f, 1.4f);
    }
    Test.assert(NavTestUtil.near(shown - y, 50.0f, 3.0f));
    ta.rerouteAsked();
    Test.assert(!ta.wantsReroute());
    return true;
}

(:test)
function testSecondsToEnd(logger as Test.Logger) as Boolean {
    var legs = [
        { "m" => "walk", "mins" => 5 },
        { "m" => "tube", "mins" => 10, "dep" => "14:20", "arr" => "14:30" },
        { "m" => "walk", "mins" => 4 }
    ] as Array<Dictionary>;
    var at = 14 * 3600 + 5 * 60;
    // 14:05, 3 min of walking left: on the platform at 14:08, train 14:20-14:30,
    // then 4 min. In at 14:34, not 14:22.
    Test.assertEqual(NavLogic.secondsToEnd(at, 180, legs, 1), 29 * 60);
    // Too late for it: the ride still takes its 10 min.
    Test.assertEqual(NavLogic.secondsToEnd(at + 30 * 60, 60, legs, 1), 15 * 60);
    // Over midnight
    var late = [{ "m" => "bus", "mins" => 15, "dep" => "00:05", "arr" => "00:20" }] as Array<Dictionary>;
    Test.assertEqual(NavLogic.secondsToEnd(23 * 3600 + 58 * 60, 120, late, 0), 22 * 60);
    // Last part
    Test.assertEqual(NavLogic.secondsToEnd(at, 95, legs, 3), 95);
    return true;
}

(:test)
function testOffVehicle(logger as Test.Logger) as Boolean {
    var v = new OffVehicle();
    // A bus at a red light 100 m short of the stop: never.
    for (var i = 0; i < 40; i++) {
        Test.assert(!v.onFix(100.0f, 0.0f, i * 1000));
    }
    // Rolling through close by: never.
    for (var i = 0; i < 40; i++) {
        Test.assert(!v.onFix(30.0f, 8.0f, 40000 + i * 1000));
    }
    // Standing at the stop: after 10 s, and one fast fix starts it again.
    Test.assert(!v.onFix(30.0f, 1.0f, 100000));
    Test.assert(!v.onFix(30.0f, 1.0f, 109000));
    Test.assert(!v.onFix(30.0f, 6.0f, 110000));
    Test.assert(!v.onFix(30.0f, 1.0f, 111000));
    Test.assert(v.onFix(30.0f, 1.0f, 121000));
    return true;
}

(:test)
function testEnteredStation(logger as Test.Logger) as Boolean {
    Test.assert(NavLogic.enteredStation(40.0f, true, true, false));
    Test.assert(!NavLogic.enteredStation(40.0f, true, true, true));   // GPS still there
    Test.assert(!NavLogic.enteredStation(200.0f, true, true, false)); // too far away
    Test.assert(!NavLogic.enteredStation(40.0f, false, true, false)); // not a station
    Test.assert(!NavLogic.enteredStation(40.0f, true, false, false)); // never had GPS here
    return true;
}

(:test)
function testTileRule(logger as Test.Logger) as Boolean {
    // First tile: as soon as allowed
    Test.assert(NavLogic.needNewTile(false, 0.0f, 0.0f, 100000, false));
    // Never while a request is running
    Test.assert(!NavLogic.needNewTile(false, 0.0f, 0.0f, 100000, true));
    Test.assert(!NavLogic.needNewTile(true, 200.0f, 90.0f, 100000, true));
    // Not more than once every 8 s
    Test.assert(!NavLogic.needNewTile(true, 200.0f, 90.0f, 5000, false));
    // Moved 55 m or turned 35 degrees
    Test.assert(!NavLogic.needNewTile(true, 30.0f, 10.0f, 20000, false));
    Test.assert(NavLogic.needNewTile(true, 56.0f, 0.0f, 9000, false));
    Test.assert(NavLogic.needNewTile(true, 5.0f, -40.0f, 9000, false));
    // Heading wrap-around
    Test.assert(NavTestUtil.near(NavLogic.headingDelta(350.0f, 10.0f), 20.0f, 0.01f));
    Test.assert(NavTestUtil.near(NavLogic.headingDelta(10.0f, 350.0f), -20.0f, 0.01f));
    return true;
}

(:test)
function testStopsCountdown(logger as Test.Logger) as Boolean {
    // Timetable: 3 stops, 14:20 -> 14:26
    var dep = NavLogic.parseHHMM("14:20");
    var arr = NavLogic.parseHHMM("14:26");
    Test.assertEqual(dep, 860);
    Test.assertEqual(NavLogic.parseHHMM("bad"), -1);
    Test.assertEqual(NavLogic.stopsLeftByTimetable(3, dep, arr, 14 * 3600 + 19 * 60), 3);
    Test.assertEqual(NavLogic.stopsLeftByTimetable(3, dep, arr, 14 * 3600 + 22 * 60 + 30), 2);
    Test.assertEqual(NavLogic.stopsLeftByTimetable(3, dep, arr, 14 * 3600 + 24 * 60 + 30), 1);
    Test.assertEqual(NavLogic.stopsLeftByTimetable(3, dep, arr, 14 * 3600 + 27 * 60), 0);
    // Across midnight
    Test.assertEqual(NavLogic.minutesBetween(1435, 5), 10);
    // By GPS: stops at 800, 1600, 2500 m along the chain
    var along = [800.0f, 1600.0f, 2500.0f] as Array<Float>;
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 100.0f, 120.0f), 3);
    // Still short of the first stop: it is not behind him yet, so "1 stop" too early never shows
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 700.0f, 120.0f), 3);
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 780.0f, 120.0f), 2);
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 1500.0f, 120.0f), 2);
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 1610.0f, 120.0f), 1);
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 2390.0f, 120.0f), 0);
    return true;
}

// GPS lost in the tunnel: the clock carries on from the last GPS count.
(:test)
function testCarryStops(logger as Test.Logger) as Boolean {
    Test.assertEqual(NavLogic.carryStops(3, 2, 5), 5);  // two stops late
    Test.assertEqual(NavLogic.carryStops(1, 2, 5), 3);
    Test.assertEqual(NavLogic.carryStops(6, 0, 4), 4);  // never back up
    Test.assertEqual(NavLogic.carryStops(1, -2, 4), 0); // early
    return true;
}

// Two turns close together are told together.
(:test)
function testThenTurn(logger as Test.Logger) as Boolean {
    var steps = new NavSteps(new NavPath([[51.5d, -0.1d], [51.51d, -0.1d]] as Array<Array<Double>>), [[51.5d, -0.1d]] as Array<Array<Double>>);
    steps.stepAlong = [0.0f, 200.0f, 230.0f, 600.0f] as Array<Float>;
    steps.current = 1;
    Test.assertEqual(NavLogic.thenTurn(steps, "turn", "l"), "left");
    Test.assertEqual(NavLogic.thenTurn(steps, "turn", "sr"), "right");
    Test.assertEqual(NavLogic.thenTurn(steps, "turn", "s"), "");
    Test.assertEqual(NavLogic.thenTurn(steps, "arr", "l"), "");
    steps.current = 2;
    Test.assertEqual(NavLogic.thenTurn(steps, "turn", "l"), ""); // 370 m apart
    steps.current = 3;
    Test.assertEqual(NavLogic.thenTurn(steps, null, null), "");
    return true;
}

(:test)
function testNiceName(logger as Test.Logger) as Boolean {
    Test.assertEqual(NavLogic.niceName("1 KING'S BOULEVARD, LONDON"), "1 King's Boulevard, London");
    Test.assertEqual(NavLogic.niceName("Oxford Circus"), "Oxford Circus");
    Test.assertEqual(NavLogic.niceName("EC2A 4EG"), "EC2A 4EG");
    Test.assertEqual(NavLogic.niceName("FLAT 2, 10 HIGH STREET"), "Flat 2, 10 High Street");
    return true;
}

(:test)
function testMapOfflineRule(logger as Test.Logger) as Boolean {
    // One failed nav-tile: retry in 3 s, map not offline yet.
    Test.assert(!NavLogic.mapOffline(0));
    Test.assert(!NavLogic.mapOffline(1));
    Test.assertEqual(NavLogic.tileRetryMs(0), 0);
    Test.assertEqual(NavLogic.tileRetryMs(1), 3000);
    // Second failure in a row: "Map offline", back off to 15 s.
    Test.assert(NavLogic.mapOffline(2));
    Test.assert(NavLogic.mapOffline(5));
    Test.assertEqual(NavLogic.tileRetryMs(2), 15000);
    Test.assertEqual(NavLogic.tileRetryMs(7), 15000);
    return true;
}

// --- Turn around and destination behind (0.3.5) ---

// Feed one fix at (x, y) on the test path with course `course`, like the view does.
(:test)
class TaFeed {
static function fix(ta as TurnAround, path as NavPath, x as Float, y as Float, course as Float, speed as Float) as Number {
    path.project(x, y, path.lastSeg);
    var along = path.lastAlong;
    var aim = path.aimFrom(x, y, along, NavLogic.TA_LOOKAHEAD_M);
    var decidable = aim[1] >= NavLogic.TA_MIN_AIM_M && (path.total - along) > NavLogic.TA_END_M;
    return ta.onFix(x, y, along, NavLogic.offDeg(course, aim[0]), speed > NavLogic.TA_MOVING_MPS, decidable);
}
}

(:test)
function testAimFrom(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    // On the northbound part at 100 m: the point 25 m ahead is due north, 25 m away.
    var a = p.aimFrom(0.0f, 100.0f, 100.0f, 25.0f);
    Test.assert(NavTestUtil.near(a[0], 0.0f, 0.5f) || NavTestUtil.near(a[0], 360.0f, 0.5f));
    Test.assert(NavTestUtil.near(a[1], 25.0f, 0.5f));
    // Just before the corner (290 m): the point ahead is round the corner, north-east.
    var b = p.aimFrom(0.0f, 290.0f, 290.0f, 25.0f);
    Test.assert(b[0] > 45.0f && b[0] < 90.0f);
    // Clamped at the end of the route.
    var c = p.aimFrom(190.0f, 300.0f, 490.0f, 25.0f);
    Test.assert(NavTestUtil.near(c[1], 10.0f, 0.5f));
    Test.assert(NavTestUtil.near(NavLogic.offDeg(10.0f, 190.0f), 180.0f, 0.01f));
    Test.assert(NavTestUtil.near(NavLogic.offDeg(350.0f, 20.0f), 30.0f, 0.01f));
    return true;
}

(:test)
function testTurnAroundRightWayNeverShows(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    var ta = new TurnAround();
    // North up the first street, round the corner, east to near the end; 1.4 m/s fixes.
    for (var y = 0.0f; y <= 300.0f; y += 1.4f) {
        Test.assertEqual(TaFeed.fix(ta, p, 0.0f, y, 0.0f, 1.4f), NavLogic.EV_NONE);
    }
    for (var x = 0.0f; x <= 175.0f; x += 1.4f) {
        Test.assertEqual(TaFeed.fix(ta, p, x, 300.0f, 90.0f, 1.4f), NavLogic.EV_NONE);
    }
    Test.assert(!ta.active);
    return true;
}

(:test)
function testTurnAroundSustainedWrongWay(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    var ta = new TurnAround();
    // 40 m the right way ends the early window.
    for (var y = 60.0f; y <= 100.0f; y += 1.4f) {
        TaFeed.fix(ta, p, 0.0f, y, 0.0f, 1.4f);
    }
    Test.assert(!ta.early);
    // Then back south: the prompt needs >= 3 fixes covering >= 20 m.
    var shownAt = -1.0f;
    var y2 = 100.0f;
    for (var i = 0; i < 30 && shownAt < 0.0f; i++) {
        y2 -= 1.4f;
        if (TaFeed.fix(ta, p, 0.0f, y2, 180.0f, 1.4f) == NavLogic.EV_SHOW) {
            shownAt = y2;
        }
    }
    Test.assert(ta.active);
    var walked = 100.0f - shownAt;
    Test.assert(walked >= 20.0f && walked <= 24.0f);
    // Standing still: holds the prompt, whatever the (stale) course says.
    Test.assertEqual(TaFeed.fix(ta, p, 0.0f, shownAt, 0.0f, 0.1f), NavLogic.EV_NONE);
    Test.assert(ta.active);
    // Turns back north: one fix is not enough (hysteresis), the second clears it.
    Test.assertEqual(TaFeed.fix(ta, p, 0.0f, shownAt + 1.4f, 0.0f, 1.4f), NavLogic.EV_NONE);
    Test.assertEqual(TaFeed.fix(ta, p, 0.0f, shownAt + 2.8f, 0.0f, 1.4f), NavLogic.EV_CLEAR);
    Test.assert(!ta.active);
    return true;
}

(:test)
function testTurnAroundEarly(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    var ta = new TurnAround();
    ta.reset(true);
    // At Start (or after a reroute) walking straight off the wrong way: after ~5 m.
    Test.assertEqual(TaFeed.fix(ta, p, 0.0f, 40.0f, 180.0f, 1.4f), NavLogic.EV_NONE);
    Test.assertEqual(TaFeed.fix(ta, p, 0.0f, 37.0f, 180.0f, 1.4f), NavLogic.EV_NONE);
    Test.assertEqual(TaFeed.fix(ta, p, 0.0f, 34.0f, 180.0f, 1.4f), NavLogic.EV_SHOW);
    // Standing still at Start never decides anything.
    var ta2 = new TurnAround();
    for (var i = 0; i < 10; i++) {
        Test.assertEqual(TaFeed.fix(ta2, p, 0.0f, 40.0f, 180.0f, 0.2f), NavLogic.EV_NONE);
    }
    Test.assert(!ta2.active);
    return true;
}

(:test)
function testTurnAroundJitterDoesNotFlicker(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path();
    var ta = new TurnAround();
    ta.reset(false);
    // Course flipping between "away" and "along" every fix: a stretch never builds.
    var y = 100.0f;
    for (var i = 0; i < 40; i++) {
        var away = (i % 2) == 0;
        y += away ? -1.4f : 1.4f;
        Test.assertEqual(TaFeed.fix(ta, p, 0.0f, y, away ? 180.0f : 0.0f, 1.4f), NavLogic.EV_NONE);
    }
    Test.assert(!ta.active);
    // Course 90 deg off (crossing, between the thresholds) neither shows nor builds.
    // (a few metres only: further out the route ahead really is behind him)
    for (var j = 0; j < 6; j++) {
        Test.assertEqual(TaFeed.fix(ta, p, 2.0f * j, 100.0f, 90.0f, 1.4f), NavLogic.EV_NONE);
    }
    Test.assert(!ta.active);
    return true;
}

(:test)
function testTurnAroundSharpTurnApproach(logger as Test.Logger) as Boolean {
    // A route that turns back sharply (160 deg) at 100 m: just before the turn the
    // point ahead is behind him, but he is making progress, so no prompt.
    var lat0 = 51.5150d;
    var lon0 = -0.1420d;
    var kx = 111320.0d * Math.cos(lat0 * Math.PI / 180.0d);
    var p = new NavPath([
        [lat0, lon0] as Array<Double>,
        [lat0 + 100.0d / 111320.0d, lon0] as Array<Double>,
        [lat0 + 100.0d / 111320.0d - 94.0d / 111320.0d, lon0 + 34.0d / kx] as Array<Double>
    ] as Array<Array<Double>>);
    var ta = new TurnAround();
    ta.reset(false);
    for (var y = 60.0f; y <= 100.0f; y += 1.4f) {
        Test.assertEqual(TaFeed.fix(ta, p, 0.0f, y, 0.0f, 1.4f), NavLogic.EV_NONE);
    }
    Test.assert(!ta.active);
    return true;
}

(:test)
function testDestBehind(logger as Test.Logger) as Boolean {
    // 120 m straight, behind, 480 m by the route: yes.
    Test.assert(NavLogic.destBehind(120.0f, 170.0f, 480.0f));
    // Ahead, too far, or the route is about as short as the straight line: no.
    Test.assert(!NavLogic.destBehind(120.0f, 100.0f, 480.0f));
    Test.assert(!NavLogic.destBehind(160.0f, 170.0f, 480.0f));
    Test.assert(!NavLogic.destBehind(120.0f, 170.0f, 230.0f));

    var dh = new DestHint();
    // Standing still: nothing.
    Test.assertEqual(dh.onFix(120.0f, 170.0f, 480.0f, false), NavLogic.EV_NONE);
    // Walking away along the loop: shows once.
    Test.assertEqual(dh.onFix(120.0f, 170.0f, 480.0f, true), NavLogic.EV_SHOW);
    Test.assert(dh.shown);
    Test.assertEqual(dh.onFix(125.0f, 175.0f, 470.0f, true), NavLogic.EV_NONE);
    // Turns towards it: hidden...
    Test.assertEqual(dh.onFix(125.0f, 40.0f, 468.0f, true), NavLogic.EV_CLEAR);
    // ...and not shown again on this approach.
    Test.assertEqual(dh.onFix(126.0f, 170.0f, 466.0f, true), NavLogic.EV_NONE);
    Test.assert(!dh.shown);
    // After going well away (> 250 m) a new approach may show it again.
    Test.assertEqual(dh.onFix(260.0f, 170.0f, 300.0f, true), NavLogic.EV_NONE);
    Test.assertEqual(dh.onFix(140.0f, 170.0f, 300.0f, true), NavLogic.EV_SHOW);
    // Following the route round, the detour shrinks: hidden.
    Test.assertEqual(dh.onFix(100.0f, 170.0f, 150.0f, true), NavLogic.EV_CLEAR);
    return true;
}

// An answer Bluetooth dropped must not stop rerouting for the rest of the walk.
(:test)
function testAnswerLost(logger as Test.Logger) as Boolean {
    Test.assert(!NavLogic.answerLost(0, false));
    Test.assert(!NavLogic.answerLost(NavLogic.REROUTE_ANSWER_MS, false)); // slow, still waited for
    Test.assert(NavLogic.answerLost(NavLogic.ANSWER_LOST_MS, false));
    Test.assert(NavLogic.answerLost(1000, true));                         // the phone was away meanwhile
    return true;
}
