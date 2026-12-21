import Toybox.Lang;
import Toybox.Math;
import Toybox.Test;

// Unit tests for the corridor map and the 0.3.2 off-route helpers.

// Same bytes the server's encodeCellLines makes for
//   [{cls 0: (0,0) (256,13) (255,255)}, {cls 2: (10,20) (11,22)}]
(:test)
function testCorridorDecodeMatchesServer(logger as Test.Logger) as Boolean {
    var d = Corridor.decodeCell("?E??_OY@cNCCSg@AC");
    // line 1: header, bbox min, bbox max, 3 points; line 2: header, bbox, 2 points
    Test.assertEqual(d.size(), 3 + 3 + 3 + 2);
    Test.assertEqual(d[0], (0 << 16) | 3);
    Test.assertEqual(d[1], 0 + (0 << 10));
    Test.assertEqual(d[2], 256 + (255 << 10));
    Test.assertEqual(d[3], 0);
    Test.assertEqual(d[4], 256 + (13 << 10));
    Test.assertEqual(d[5], 255 + (255 << 10));
    Test.assertEqual(d[6], (2 << 16) | 2);
    Test.assertEqual(d[9], 10 + (20 << 10));
    Test.assertEqual(d[10], 11 + (22 << 10));
    return true;
}

(:test)
function testCorridorCellKeysMatchServer(logger as Test.Logger) as Boolean {
    Test.assertEqual(Corridor.base36(0), "0");
    Test.assertEqual(Corridor.base36(35), "z");
    Test.assertEqual(Corridor.base36(36), "10");
    Test.assertEqual(Corridor.base36(65536), "1ekg");
    Test.assertEqual(Corridor.cellKey(32750, 21800), "p9q.gtk");
    return true;
}

(:test)
function testCorridorWorldPixels(logger as Test.Logger) as Boolean {
    // Server (corridor.ts) gives 16763989.961, 11156536.883 for Oxford Circus at z17
    var ex = (Corridor.worldX(-0.1419d) - 16763989.961d).toFloat();
    var ey = (Corridor.worldY(51.5152d) - 11156536.883d).toFloat();
    logger.debug("world px error x=" + ex + " y=" + ey);
    // Well under a pixel (0.74 m)
    Test.assert(NavTestUtil.near(ex, 0.0f, 0.01f));
    Test.assert(NavTestUtil.near(ey, 0.0f, 0.1f));
    Test.assert(NavTestUtil.near((Corridor.lonOfWorldX(Corridor.worldX(-0.1419d)) + 0.1419d).toFloat(), 0.0f, 0.0000005f));
    Test.assert(NavTestUtil.near((Corridor.latOfWorldY(Corridor.worldY(51.5152d)) - 51.5152d).toFloat(), 0.0f, 0.0000005f));
    return true;
}

(:test)
function testCorridorMapHoldsAndCovers(logger as Test.Logger) as Boolean {
    var m = new CorridorMap();
    var added = m.addPage({ "z" => 17, "c" => [[100, 200, "?E??_OY@cNCCSg@AC"], [101, 200, "?E??_OY@cNCCSg@AC"], [100, 200, "dup"]], "more" => 0 });
    Test.assertEqual(added, 2);
    Test.assertEqual(m.size(), 2);
    Test.assert(m.holds(101, 200));
    Test.assert(!m.holds(102, 200));
    Test.assertEqual(m.haveParam(), "2s.5k,2t.5k");
    // Inside cell (100, 200), and its east neighbour
    Test.assert(m.covers(100 * 256.0d + 10.0d, 200 * 256.0d + 128.0d));
    Test.assert(m.covers(101 * 256.0d + 200.0d, 200 * 256.0d + 128.0d));
    Test.assert(!m.covers(99 * 256.0d + 250.0d, 200 * 256.0d + 128.0d));
    // Centre of the pair is not near an edge at 40 px, but is at 200 px (north and south are missing)
    Test.assert(!m.nearEdge(101 * 256.0d, 200 * 256.0d + 128.0d, 40));
    Test.assert(m.nearEdge(101 * 256.0d, 200 * 256.0d + 128.0d, 200));
    // Lazy decode: two waiting, one per call, nearest the given point first
    Test.assertEqual(m.decodePending(1, 101 * 256.0d + 100.0d, 200 * 256.0d), 1);
    Test.assert(m.points > 0);
    Test.assertEqual(m.decodePending(5, 0.0d, 0.0d), 1);
    Test.assertEqual(m.decodePending(5, 0.0d, 0.0d), 0);
    Test.assertEqual(m.points, 22);
    // Junk pages are ignored
    Test.assertEqual(m.addPage({ "c" => "x" }), 0);
    Test.assertEqual(m.addPage({ "c" => [[1, 2]] }), 0);
    return true;
}

// A dense cell (King's Cross: 1300 characters) crashed the FR255 and FR255S, whose
// watchdog allows half of what the others do: it has to come in over several calls.
(:test)
function testCorridorDenseCellInSteps(logger as Test.Logger) as Boolean {
    var line = "?E??_OY@cNCCSg@AC";
    var enc = "";
    for (var i = 0; i < 180; i++) {
        enc += line;
    }
    var lab = "";
    for (var j = 0; j < 100; j++) {
        lab += "?C?gEoK?";
    }
    var m = new CorridorMap();
    m.addPage({ "z" => 17, "c" => [[100, 200, enc, lab], [101, 200, line]], "nm" => ["Park Ln"], "more" => 0 });
    Test.assertEqual(m.decodePending(1, 100 * 256.0d, 200 * 256.0d), 0);
    Test.assert(m.decoding());
    var calls = 1;
    var got = 0;
    while (got == 0 && calls < 20) {
        got = m.decodePending(1, 100 * 256.0d, 200 * 256.0d);
        calls++;
    }
    logger.debug("calls " + calls);
    Test.assert(calls >= 4 && calls <= 6);
    Test.assert(!m.decoding());
    Test.assertEqual(m.points, 180 * Corridor.decodeCell(line).size());
    Test.assertEqual(m.names[m.nameNear(100 * 256.0d + 120.0d, 200 * 256.0d + 105.0d, 1.0d, 0.0d, 20.0d)], "Park Ln");
    Test.assertEqual(m.decodePending(5, 0.0d, 0.0d), 1);
    Test.assertEqual(m.decodePending(5, 0.0d, 0.0d), 0);
    return true;
}

(:test)
function testPointAtAndBearing(logger as Test.Logger) as Boolean {
    var p = NavTestUtil.path(); // 300 m north, then 200 m east
    var a = p.pointAt(150.0f);
    var b = p.pointAt(350.0f);
    var end = p.pointAt(9999.0f);
    Test.assert(NavTestUtil.near(GeoMath.haversineMeters(p.lat0, p.lon0, a[0], a[1]), 150.0f, 1.0f));
    Test.assert(NavTestUtil.near(NavLogic.bearingDeg(p.lat0, p.lon0, a[0], a[1]), 0.0f, 0.5f));
    var corner = p.pointAt(300.0f);
    Test.assert(NavTestUtil.near(GeoMath.haversineMeters(corner[0], corner[1], b[0], b[1]), 50.0f, 1.0f));
    Test.assert(NavTestUtil.near(NavLogic.bearingDeg(corner[0], corner[1], b[0], b[1]), 90.0f, 0.5f));
    Test.assert(NavTestUtil.near(GeoMath.haversineMeters(corner[0], corner[1], end[0], end[1]), 200.0f, 1.5f));
    return true;
}

// Street names: the page's name table is shared, label lines point into it,
// and the map finds a street by position and direction, or where the route crosses it.
// Label string (server encodeCellLines): name 0 from (0,100) to (200,100); name 1 from (50,0) to (50,256).
(:test)
function testCorridorStreetNames(logger as Test.Logger) as Boolean {
    var m = new CorridorMap();
    m.addPage({ "z" => 17, "c" => [[100, 200, "?E??_OY@cNCCSg@AC", "?C?gEoK?ACcB??_O"]], "nm" => ["Park Ln", "Station Rd"], "more" => 0 });
    m.addPage({ "z" => 17, "c" => [[101, 200, "?E??_OY@cNCCSg@AC", "?C?gEoK?"]], "nm" => ["Park Ln"], "more" => 0 });
    // Each name held once across pages; labels decode lazily alongside cells
    Test.assertEqual(m.names.size(), 2);
    var ox = 100 * 256.0d;
    var oy = 200 * 256.0d;
    Test.assertEqual(m.decodePending(4, ox, oy), 2);
    // On Park Ln heading east (or west): found; heading north there: no street that way nearby
    Test.assertEqual(m.names[m.nameNear(ox + 120.0d, oy + 105.0d, 1.0d, 0.0d, 20.0d)], "Park Ln");
    Test.assertEqual(m.names[m.nameNear(ox + 120.0d, oy + 105.0d, -1.0d, 0.0d, 20.0d)], "Park Ln");
    Test.assertEqual(m.nameNear(ox + 120.0d, oy + 105.0d, 0.0d, 1.0d, 20.0d), -1);
    // Near Station Rd heading north
    Test.assertEqual(m.names[m.nameNear(ox + 55.0d, oy + 30.0d, 0.0d, -1.0d, 20.0d)], "Station Rd");
    // Too far from any street
    Test.assertEqual(m.nameNear(ox + 150.0d, oy + 200.0d, 1.0d, 0.0d, 20.0d), -1);
    // A route going north at x=120 crosses Park Ln (and only that); skipped names are left out
    var hits = m.crossings([ox + 120.0d, ox + 120.0d], [oy + 250.0d, oy + 10.0d], [] as Array<String>, 2);
    Test.assertEqual(hits.size(), 1);
    Test.assertEqual(m.names[hits[0][0] as Number], "Park Ln");
    Test.assert(NavTestUtil.near((hits[0][2] as Double).toFloat(), (oy + 100.0d).toFloat(), 0.5f));
    Test.assertEqual(m.crossings([ox + 120.0d, ox + 120.0d], [oy + 250.0d, oy + 10.0d], ["Park Ln"], 2).size(), 0);
    return true;
}

(:test)
function testCorridorMaxCellsCap(logger as Test.Logger) as Boolean {
    var m = new CorridorMap();
    var cells = [] as Array;
    for (var i = 0; i < CorridorMap.MAX_CELLS + 10; i++) {
        cells.add([65500 + i, 43700, ""]);
    }
    m.addPage({ "z" => 17, "c" => cells, "more" => 0 });
    Test.assertEqual(m.size(), CorridorMap.MAX_CELLS);
    Test.assert(m.isFull());
    // Bounded have= query length for BLE/HTTPS safety (80 cells * ~9 chars + commas < 850 chars)
    Test.assert(m.haveParam().length() < 900);
    return true;
}
