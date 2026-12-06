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

(:test)
function testOffRoute(logger as Test.Logger) as Boolean {
    // On route: timer cleared
    Test.assertEqual(NavLogic.offRouteSince(12.0f, 6.0f, -1, 1000), -1);
    // 50 m off with a good fix starts the timer
    var since = NavLogic.offRouteSince(50.0f, 6.0f, -1, 1000);
    Test.assertEqual(since, 1000);
    Test.assert(!NavLogic.isOffRoute(since, 6000));
    since = NavLogic.offRouteSince(55.0f, 6.0f, since, 11000);
    Test.assertEqual(since, 1000);
    Test.assert(NavLogic.isOffRoute(since, 11000));
    // Back on route resets
    Test.assertEqual(NavLogic.offRouteSince(10.0f, 6.0f, since, 12000), -1);
    Test.assert(!NavLogic.isOffRoute(-1, 12000));
    // Poor fix (40 m accuracy): 50 m off is still within the margin
    Test.assertEqual(NavLogic.offRouteSince(50.0f, 40.0f, -1, 1000), -1);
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
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 700.0f, 120.0f), 2);
    Test.assertEqual(NavLogic.stopsLeftByAlong(along, 2390.0f, 120.0f), 0);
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
