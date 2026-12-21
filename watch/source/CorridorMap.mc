import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;

// Street map for Navigate, held on the watch: the cells of the corridor around
// the trip's walking legs (server: /api/nav-corridor). Downloaded once at
// Start, so walking and turning never touch the network.
//
// A cell is a z17 slippy tile (~190 m in London). Points are z17 world pixels
// relative to the cell's corner (0..256), which is one screen pixel in
// Navigate's z17 frame. Each decoded cell is one flat Array<Number>:
//   [ (cls << 16) | n, bboxMin, bboxMax, p1 .. pn,  next line ... ]
// with points and bbox corners packed as x + (y << 10).
module Corridor {
    const CELL_Z = 17;
    const CELL_PX = 256;
    const WORLD_PX = 33554432.0d; // 256 * 2^17
    const PACK = 1024;
    // Math.PI is a Float (7 digits): ~1 px off at z17, so use a double.
    const PI_D = 3.141592653589793d;

    // ---- pure helpers (unit-tested) ----

    function worldX(lon as Double) as Double {
        return (lon + 180.0d) / 360.0d * WORLD_PX;
    }

    function worldY(lat as Double) as Double {
        var r = lat * PI_D / 180.0d;
        return (1.0d - Math.ln(Math.tan(r) + 1.0d / Math.cos(r)) / PI_D) / 2.0d * WORLD_PX;
    }

    function lonOfWorldX(x as Double) as Double {
        return x / WORLD_PX * 360.0d - 180.0d;
    }

    function latOfWorldY(y as Double) as Double {
        var n = PI_D * (1.0d - 2.0d * y / WORLD_PX);
        var en = Math.pow(2.718281828459045d, n);
        return Math.atan((en - 1.0d / en) / 2.0d) * 180.0d / PI_D;
    }

    const B36 = "0123456789abcdefghijklmnopqrstuvwxyz";

    function base36(n as Number) as String {
        if (n == 0) {
            return "0";
        }
        var s = "";
        var neg = n < 0;
        if (neg) {
            n = -n;
        }
        while (n > 0) {
            s = B36.substring(n % 36, n % 36 + 1) + s;
            n = n / 36;
        }
        return neg ? "-" + s : s;
    }

    function cellKey(cx as Number, cy as Number) as String {
        return base36(cx) + "." + base36(cy);
    }

    // Decode one cell string (zig-zag varints, 5 bits per char, chars 63..126).
    function decodeCell(s as String) as Array<Number> {
        var b = s.toUtf8Array();
        var out = [] as Array<Number>;
        decodeLines(b, 0, b.size(), out);
        return out;
    }

    // Whole lines of `b` from `i` until `stop` is reached, added to `out`. Returns
    // where to go on: a dense cell takes several calls, because one callback may only
    // run so many instructions (120 000 on the FR255 and FR255S) before the watch
    // ends the app. The number reader is written out here: a call that returns a
    // pair costs several times more.
    function decodeLines(b as Array<Number>, i as Number, stop as Number, out as Array<Number>) as Number {
        var n = b.size();
        var c = 0;
        var v = 0;
        var sh = 0;
        while (i < n && i < stop) {
            var hdrAt = out.size();
            var cls = 0;
            var x = 0;
            var y = 0;
            var minX = 100000;
            var minY = 100000;
            var maxX = -100000;
            var maxY = -100000;
            // Numbers of a line: class, point count, then x and y steps
            var left = 2;
            var cnt = 0;
            for (var f = 0; f < left && i < n; f++) {
                v = 0;
                sh = 0;
                c = 0x20;
                while (c >= 0x20 && i < n) {
                    c = b[i] - 63;
                    i++;
                    v |= (c & 0x1f) << sh;
                    sh += 5;
                }
                v = ((v & 1) != 0) ? ~(v >> 1) : (v >> 1);
                if (f > 1) {
                    if ((f & 1) == 0) {
                        x += v;
                    } else {
                        y += v;
                        // Clipped lines stay inside the cell: 0..256
                        var cxp = x < 0 ? 0 : (x > 1000 ? 1000 : x);
                        var cyp = y < 0 ? 0 : (y > 1000 ? 1000 : y);
                        out.add(cxp + (cyp << 10));
                        if (cxp < minX) { minX = cxp; }
                        if (cyp < minY) { minY = cyp; }
                        if (cxp > maxX) { maxX = cxp; }
                        if (cyp > maxY) { maxY = cyp; }
                    }
                } else if (f == 0) {
                    cls = v;
                } else {
                    cnt = v;
                    left = 2 + 2 * cnt;
                    out.add((cls << 16) | cnt);
                    out.add(0);
                    out.add(0);
                }
            }
            if (out.size() >= hdrAt + 3) {
                out[hdrAt + 1] = minX + (minY << 10);
                out[hdrAt + 2] = maxX + (maxY << 10);
            }
        }
        return i;
    }

    // Street-name lines of a cell, in steps like decodeLines, but the first number
    // is an index into the page's name table, mapped through `remap` to the map's
    // own table. Output per line: [(name << 16) | n, p1 .. pn].
    function decodeLabels(b as Array<Number>, i as Number, stop as Number, remap as Array<Number>, out as Array<Number>) as Number {
        var n = b.size();
        var c = 0;
        var v = 0;
        var sh = 0;
        while (i < n && i < stop) {
            var idx = 0;
            var x = 0;
            var y = 0;
            var ok = false;
            var left = 2;
            for (var f = 0; f < left && i < n; f++) {
                v = 0;
                sh = 0;
                c = 0x20;
                while (c >= 0x20 && i < n) {
                    c = b[i] - 63;
                    i++;
                    v |= (c & 0x1f) << sh;
                    sh += 5;
                }
                v = ((v & 1) != 0) ? ~(v >> 1) : (v >> 1);
                if (f > 1) {
                    if ((f & 1) == 0) {
                        x += v;
                    } else {
                        y += v;
                        if (ok) {
                            var cxp = x < 0 ? 0 : (x > 1000 ? 1000 : x);
                            var cyp = y < 0 ? 0 : (y > 1000 ? 1000 : y);
                            out.add(cxp + (cyp << 10));
                        }
                    }
                } else if (f == 0) {
                    idx = v;
                } else {
                    left = 2 + 2 * v;
                    ok = idx >= 0 && idx < remap.size() && v >= 2;
                    if (ok) {
                        out.add((remap[idx] << 16) | v);
                    }
                }
            }
        }
        return i;
    }
}

// The cells held for one Navigate session, plus drawing.
class CorridorMap {
    var cx as Array<Number> = [] as Array<Number>;
    var cy as Array<Number> = [] as Array<Number>;
    private var _enc as Array<String?> = [] as Array<String?>;
    private var _data as Array<Array<Number>?> = [] as Array<Array<Number>?>;
    var keys as Array<String> = [] as Array<String>;
    var points as Number = 0;
    var decoded as Number = 0;
    // How far (world px, squared) the cell decoded last was: off screen needs no redraw.
    var lastDecodedD2 as Double = 0.0d;
    // Street names (one table for the session) and each cell's named lines.
    var names as Array<String> = [] as Array<String>;
    private var _nameIdx as Dictionary<String, Number> = {} as Dictionary<String, Number>;
    // Most line segments one frame draws before footpaths are left out
    // (dense central London needs about 650 at the 95th percentile).
    const MAX_SEGS = 600;
    private var _lab as Array<Array<Number>?> = [] as Array<Array<Number>?>;
    private var _labEnc as Array<String?> = [] as Array<String?>;
    private var _labRemap as Array<Array<Number>?> = [] as Array<Array<Number>?>;
    // 80 cells covers ~4.5 km of walking while keeping the URL `have=` query param
    // safely under ~1 KB (even after `%2C` comma encoding over BLE).
    static const MAX_CELLS = 80;
    // Encoded characters read per timer call (about 40 instructions each).
    static const DECODE_CHARS = 1000;
    // The cell being decoded: where it got to, and what it has so far.
    private var _jobKey as String? = null;
    private var _jobBytes as Array<Number>? = null;
    private var _jobOut as Array<Number> = [] as Array<Number>;
    private var _jobAt as Number = 0;
    private var _jobLabels as Boolean = false;

    function isFull() as Boolean {
        return cx.size() >= MAX_CELLS;
    }

    function size() as Number {
        return cx.size();
    }

    function holds(x as Number, y as Number) as Boolean {
        for (var i = 0; i < cx.size(); i++) {
            if (cx[i] == x && cy[i] == y) {
                return true;
            }
        }
        return false;
    }

    // Comma list of held cells for the server's `have`.
    function haveParam() as String {
        var s = "";
        for (var i = 0; i < keys.size(); i++) {
            s += (i > 0 ? "," : "") + keys[i];
        }
        return s;
    }

    // Add the cells of a /api/nav-corridor page ({z, c:[[x, y, enc]], more}).
    // Returns the number of new cells. Decoding is lazy (see decodePending).
    function addPage(page as Dictionary) as Number {
        var c = page["c"];
        if (!(c instanceof Array)) {
            return 0;
        }
        var added = 0;
        var arr = c as Array;
        // The page's name table -> indices in ours
        var remap = [] as Array<Number>;
        var nm = page["nm"];
        if (nm instanceof Array) {
            for (var q = 0; q < (nm as Array).size(); q++) {
                var name = (nm as Array)[q];
                if (!(name instanceof String)) {
                    name = "";
                }
                var gi = _nameIdx[name as String];
                if (gi == null) {
                    gi = names.size();
                    names.add(name as String);
                    _nameIdx[name as String] = gi;
                }
                remap.add(gi as Number);
            }
        }
        for (var i = 0; i < arr.size(); i++) {
            var e = arr[i];
            if (!(e instanceof Array) || (e as Array).size() < 3) {
                continue;
            }
            var ea = e as Array;
            var x = ea[0];
            var y = ea[1];
            var s = ea[2];
            if (!(x instanceof Number) || !(y instanceof Number) || !(s instanceof String)) {
                continue;
            }
            if (holds(x as Number, y as Number)) {
                continue;
            }
            if (cx.size() >= MAX_CELLS) {
                dropOldest();
            }
            cx.add(x as Number);
            cy.add(y as Number);
            _enc.add(s as String);
            _data.add(null);
            // Defer label decoding to decodePending() alongside road geometry so
            // dense pages (30-40 cells) never trip the Connect IQ watchdog inside onCorridor.
            var hasLab = ea.size() > 3 && ea[3] instanceof String && (ea[3] as String).length() > 0;
            _labEnc.add(hasLab ? (ea[3] as String) : null);
            _labRemap.add(hasLab ? remap : null);
            _lab.add(null);
            keys.add(Corridor.cellKey(x as Number, y as Number));
            added++;
        }
        return added;
    }

    private function dropOldest() as Void {
        var d = _data[0];
        if (d != null) {
            points -= d.size();
        }
        cx = cx.slice(1, null);
        cy = cy.slice(1, null);
        _enc = _enc.slice(1, null);
        _data = _data.slice(1, null);
        _lab = _lab.slice(1, null);
        _labEnc = _labEnc.slice(1, null);
        _labRemap = _labRemap.slice(1, null);
        keys = keys.slice(1, null);
    }

    // Decode up to `max` waiting cells, nearest (wx, wy) first, so the cells
    // on screen come in first. Runs from the timer, never in a frame, and reads at
    // most DECODE_CHARS per call: the watchdog limits how much one callback may do,
    // so a dense cell is carried on in the next call. Returns how many it finished.
    function decodePending(max as Number, wx as Double, wy as Double) as Number {
        var done = 0;
        var room = DECODE_CHARS;
        while (done < max && room > 0) {
            if (_jobKey == null && !startNext(wx, wy)) {
                break;
            }
            var i = keys.indexOf(_jobKey as String);
            if (i < 0) {
                endJob(); // dropped while it was being read
                continue;
            }
            var b = _jobBytes as Array<Number>;
            var from = _jobAt;
            var rm = _labRemap[i];
            if (!_jobLabels) {
                _jobAt = Corridor.decodeLines(b, from, from + room, _jobOut);
            } else if (rm != null) {
                _jobAt = Corridor.decodeLabels(b, from, from + room, rm, _jobOut);
            } else {
                _jobAt = b.size();
            }
            room -= _jobAt - from;
            if (_jobAt < b.size()) {
                break;
            }
            if (!_jobLabels) {
                // The streets are ready to draw; their names follow.
                _data[i] = _jobOut;
                _enc[i] = null;
                points += _jobOut.size();
                var ls = _labEnc[i];
                if (ls != null) {
                    _jobLabels = true;
                    _jobBytes = ls.toUtf8Array();
                    _jobAt = 0;
                    _jobOut = [] as Array<Number>;
                    continue;
                }
            } else {
                _lab[i] = (_jobOut.size() > 0) ? _jobOut : null;
            }
            _labEnc[i] = null;
            _labRemap[i] = null;
            decoded++;
            done++;
            endJob();
        }
        return done;
    }

    // Part of a cell read, the rest still to come.
    function decoding() as Boolean {
        return _jobKey != null;
    }

    private function endJob() as Void {
        _jobKey = null;
        _jobBytes = null;
        _jobOut = [] as Array<Number>;
        _jobAt = 0;
        _jobLabels = false;
    }

    private function startNext(wx as Double, wy as Double) as Boolean {
        var best = -1;
        var bestD = 0.0d;
        for (var i = 0; i < _enc.size(); i++) {
            if (_enc[i] == null) {
                continue;
            }
            var dx = (cx[i] * Corridor.CELL_PX + Corridor.CELL_PX / 2).toDouble() - wx;
            var dy = (cy[i] * Corridor.CELL_PX + Corridor.CELL_PX / 2).toDouble() - wy;
            var d = dx * dx + dy * dy;
            if (best < 0 || d < bestD) {
                best = i;
                bestD = d;
            }
        }
        if (best < 0) {
            return false;
        }
        endJob();
        _jobKey = keys[best];
        _jobBytes = (_enc[best] as String).toUtf8Array();
        lastDecodedD2 = bestD;
        return true;
    }

    // Whether the cell under world pixel (wx, wy) is held.
    function covers(wx as Double, wy as Double) as Boolean {
        return holds((wx / Corridor.CELL_PX).toNumber(), (wy / Corridor.CELL_PX).toNumber());
    }

    // Distance (px) from (wx, wy) to the nearest edge of the held area, sampled
    // on a ring: true when a cell within `r` px is missing (walker near the edge).
    function nearEdge(wx as Double, wy as Double, r as Number) as Boolean {
        for (var a = 0; a < 8; a++) {
            var ang = a * Math.PI / 4.0d;
            if (!covers(wx + r * Math.cos(ang), wy + r * Math.sin(ang))) {
                return true;
            }
        }
        return false;
    }

    // Named streets crossing the route polyline `rx`/`ry` (world px). Skips the
    // names in `skip`. Returns up to `max` hits, nearest along the route first:
    // [nameIdx, ix, iy, ux, uy, routeIndex] with (ux, uy) the street's unit direction.
    function crossings(rx as Array<Double>, ry as Array<Double>, skip as Array<String>, max as Number) as Array<Array> {
        var hits = [] as Array<Array>;
        var n = rx.size();
        if (n < 2) {
            return hits;
        }
        var minX = rx[0];
        var maxX = rx[0];
        var minY = ry[0];
        var maxY = ry[0];
        for (var k = 1; k < n; k++) {
            if (rx[k] < minX) { minX = rx[k]; }
            if (rx[k] > maxX) { maxX = rx[k]; }
            if (ry[k] < minY) { minY = ry[k]; }
            if (ry[k] > maxY) { maxY = ry[k]; }
        }
        var seen = [] as Array<Number>;
        for (var r = 0; r + 1 < n; r++) {
            var ax = rx[r];
            var ay = ry[r];
            var bx = rx[r + 1];
            var by = ry[r + 1];
            for (var i = 0; i < cx.size(); i++) {
                var lab = _lab[i];
                if (lab == null) {
                    continue;
                }
                var ox = (cx[i] * Corridor.CELL_PX).toDouble();
                var oy = (cy[i] * Corridor.CELL_PX).toDouble();
                if (ox > maxX || oy > maxY || ox + Corridor.CELL_PX < minX || oy + Corridor.CELL_PX < minY) {
                    continue;
                }
                // This route segment's box against the cell
                if ((ax < ox && bx < ox) || (ay < oy && by < oy) || (ax > ox + Corridor.CELL_PX && bx > ox + Corridor.CELL_PX) ||
                        (ay > oy + Corridor.CELL_PX && by > oy + Corridor.CELL_PX)) {
                    continue;
                }
                var k2 = 0;
                var m = lab.size();
                while (k2 < m) {
                    var hdr = lab[k2];
                    var g = hdr >> 16;
                    var cnt = hdr & 0xFFFF;
                    var p0 = k2 + 1;
                    k2 = p0 + cnt;
                    if (seen.indexOf(g) >= 0 || skip.indexOf(names[g]) >= 0) {
                        continue;
                    }
                    for (var j = 1; j < cnt && p0 + j < m; j++) {
                        var pa = lab[p0 + j - 1];
                        var pb = lab[p0 + j];
                        var cxa = ox + (pa & 1023);
                        var cya = oy + (pa >> 10);
                        var cxb = ox + (pb & 1023);
                        var cyb = oy + (pb >> 10);
                        // Bounding boxes apart: no crossing (most segments stop here)
                        if ((cxa < ax && cxa < bx && cxb < ax && cxb < bx) || (cxa > ax && cxa > bx && cxb > ax && cxb > bx) ||
                                (cya < ay && cya < by && cyb < ay && cyb < by) || (cya > ay && cya > by && cyb > ay && cyb > by)) {
                            continue;
                        }
                        // Segment intersection (route a-b with street c-d)
                        var rdx = bx - ax;
                        var rdy = by - ay;
                        var sdx = cxb - cxa;
                        var sdy = cyb - cya;
                        var den = rdx * sdy - rdy * sdx;
                        if (den > -0.001d && den < 0.001d) {
                            continue;
                        }
                        var t = ((cxa - ax) * sdy - (cya - ay) * sdx) / den;
                        var u = ((cxa - ax) * rdy - (cya - ay) * rdx) / den;
                        if (t < 0.0d || t > 1.0d || u < 0.0d || u > 1.0d) {
                            continue;
                        }
                        var len = Math.sqrt(sdx * sdx + sdy * sdy);
                        hits.add([g, ax + t * rdx, ay + t * rdy, sdx / len, sdy / len, r + t]);
                        seen.add(g);
                        break;
                    }
                }
            }
            if (hits.size() >= max) {
                break;
            }
        }
        return hits;
    }

    // The named street running through (px, py) in direction (ux, uy): the
    // nearest label segment within `maxD` world px whose direction is within
    // about 25 degrees of it (either way). Returns the name index, or -1.
    // Used when the route data has no street name for a turn.
    function nameNear(px as Double, py as Double, ux as Double, uy as Double, maxD as Double) as Number {
        var best = -1;
        var bestD = maxD;
        for (var i = 0; i < cx.size(); i++) {
            var lab = _lab[i];
            if (lab == null) {
                continue;
            }
            var ox = (cx[i] * Corridor.CELL_PX).toDouble();
            var oy = (cy[i] * Corridor.CELL_PX).toDouble();
            if (px < ox - maxD || py < oy - maxD || px > ox + Corridor.CELL_PX + maxD || py > oy + Corridor.CELL_PX + maxD) {
                continue;
            }
            var k = 0;
            var m = lab.size();
            while (k < m) {
                var hdr = lab[k];
                var g = hdr >> 16;
                var cnt = hdr & 0xFFFF;
                var p0 = k + 1;
                k = p0 + cnt;
                for (var j = 1; j < cnt && p0 + j < m; j++) {
                    var pa = lab[p0 + j - 1];
                    var pb = lab[p0 + j];
                    var ax = ox + (pa & 1023);
                    var ay = oy + (pa >> 10);
                    var sdx = ox + (pb & 1023) - ax;
                    var sdy = oy + (pb >> 10) - ay;
                    var l2 = sdx * sdx + sdy * sdy;
                    if (l2 < 1.0d) {
                        continue;
                    }
                    var t = ((px - ax) * sdx + (py - ay) * sdy) / l2;
                    if (t < 0.0d) { t = 0.0d; }
                    if (t > 1.0d) { t = 1.0d; }
                    var qx = ax + t * sdx - px;
                    var qy = ay + t * sdy - py;
                    var d = Math.sqrt(qx * qx + qy * qy);
                    if (d >= bestD) {
                        continue;
                    }
                    var dot = (sdx * ux + sdy * uy) / Math.sqrt(l2);
                    if (dot > 0.9d || dot < -0.9d) {
                        bestD = d;
                        best = g;
                    }
                }
            }
        }
        return best;
    }

    // Draw the streets around (wx, wy) rotated heading-up (hdg, degrees) with
    // that world point at screen (ax, ay). Only what can show is drawn: cells
    // and lines outside the square around the visible circle (centre (vcx, vcy)
    // on screen, radius vr) are culled. On a round screen with the walker low
    // that square is under half the area of one centred on the walker.
    // Returns the number of line segments drawn.
    function draw(dc as Graphics.Dc, wx as Double, wy as Double, hdg as Float, ax as Number, ay as Number,
            vcx as Number, vcy as Number, vr as Number, scale as Float) as Number {
        var r = hdg * Math.PI / 180.0f;
        var c = Math.cos(r).toFloat();
        var s = Math.sin(r).toFloat();
        var inv = (scale > 0.05f) ? (1.0f / scale) : 1.0f;
        // Screen offset of the circle's centre from the walker, back into world pixels
        var ex = (vcx - ax).toFloat() * inv;
        var ey = (vcy - ay).toFloat() * inv;
        var vwx = wx + (ex * c - ey * s);
        var vwy = wy + (ex * s + ey * c);
        var wr = vr.toFloat() * inv;
        var minX = vwx - wr;
        var maxX = vwx + wr;
        var minY = vwy - wr;
        var maxY = vwy + wr;
        var cs = c * scale;
        var ss = s * scale;
        var segs = 0;
        // Two passes: roads and rail, then paths on top. Colours/widths per class.
        // When zoomed far out (<0.5x), skip tiny footpaths and cap road segments for speed.
        var widths = (scale < 0.45f)
            ? ([2, 1, 1, 1] as Array<Number>)
            : ((scale < 0.75f) ? ([4, 3, 1, 1] as Array<Number>) : ([6, 4, 2, 2] as Array<Number>));
        var colors = [0x9AA8BD, 0x5E6C82, 0x4F6A70, 0x6B5BA6] as Array<Number>;
        var maxPass = (scale < 0.5f) ? 1 : 2;
        for (var pass = 0; pass < maxPass; pass++) {
            for (var i = 0; i < cx.size(); i++) {
                // Frame budget (watchdog): roads always at 1x; cap footpaths and wide zoom-outs
                if (segs >= MAX_SEGS && (pass == 1 || scale < 0.5f)) {
                    break;
                }
                var ox = (cx[i] * Corridor.CELL_PX).toDouble();
                var oy = (cy[i] * Corridor.CELL_PX).toDouble();
                if (ox > maxX || oy > maxY || ox + Corridor.CELL_PX < minX || oy + Corridor.CELL_PX < minY) {
                    continue;
                }
                var d = _data[i];
                if (d == null) {
                    // Not decoded yet: the timer is on it (never decode in a frame)
                    continue;
                }
                // Cell-local view box
                var lx0 = (minX - ox).toNumber();
                var ly0 = (minY - oy).toNumber();
                var lx1 = (maxX - ox).toNumber();
                var ly1 = (maxY - oy).toNumber();
                // Walker in cell-local float coords
                var bx = (wx - ox).toFloat();
                var by = (wy - oy).toFloat();
                var k = 0;
                var n = d.size();
                var curCls = -1;
                while (k + 2 < n) {
                    var hdr = d[k];
                    var cls = hdr >> 16;
                    var cnt = hdr & 0xFFFF;
                    var bmin = d[k + 1];
                    var bmax = d[k + 2];
                    var p0 = k + 3;
                    k = p0 + cnt;
                    if ((pass == 0) == (cls == 2)) {
                        continue;
                    }
                    if ((bmin & 1023) > lx1 || (bmin >> 10) > ly1 || (bmax & 1023) < lx0 || (bmax >> 10) < ly0) {
                        continue;
                    }
                    if (cls != curCls) {
                        curCls = cls;
                        dc.setPenWidth(widths[cls & 3]);
                        dc.setColor(colors[cls & 3], Graphics.COLOR_TRANSPARENT);
                    }
                    var px = 0;
                    var py = 0;
                    for (var j = 0; j < cnt && p0 + j < n; j++) {
                        var p = d[p0 + j];
                        var dx = (p & 1023) - bx;
                        var dy = (p >> 10) - by;
                        var sx = ax + (dx * cs + dy * ss).toNumber();
                        var sy = ay + (dy * cs - dx * ss).toNumber();
                        if (j > 0) {
                            dc.drawLine(px, py, sx, sy);
                            segs++;
                        }
                        px = sx;
                        py = sy;
                    }
                }
            }
        }
        dc.setPenWidth(1);
        return segs;
    }
}
