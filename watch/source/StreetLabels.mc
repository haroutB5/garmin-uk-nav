import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;

// Street names on the Navigate map (0.3.2). At most four, chosen by NavigateView
// (the next turn's street, the street he is on, one or two crossing streets),
// anchored in the world so they turn and slide with the map. Placement (the
// expensive part: text widths, collisions) runs only when the view has moved
// or turned a meaningful amount; a label that is still valid keeps its place,
// so nothing jumps while walking.
//
// Text follows the road with Dc.drawAngledText where the watch has vector
// fonts (Venu 3: API 5.2), always upright; otherwise it is drawn level.
// Both get a dark halo.
class StreetLabels {
    const MAX = 4;
    const MOVE_PX = 34.0d;     // ~25 m at z17
    const TURN_DEG = 30.0f;
    const SHOW_AFTER_MS = 1200; // hidden by a chip: show again only once clear this long

    // Placed labels (parallel arrays)
    var txt as Array<String> = [] as Array<String>;
    private var _wx as Array<Double> = [] as Array<Double>;   // world px (z17) of the label centre
    private var _wy as Array<Double> = [] as Array<Double>;
    private var _ux as Array<Float> = [] as Array<Float>;     // road direction (world, unit)
    private var _uy as Array<Float> = [] as Array<Float>;
    private var _tw as Array<Number> = [] as Array<Number>;   // text width px
    private var _col as Array<Number> = [] as Array<Number>;
    private var _flip as Array<Boolean> = [] as Array<Boolean>;
    private var _hidden as Array<Boolean> = [] as Array<Boolean>;
    private var _clearSince as Array<Number> = [] as Array<Number>;

    // Where and how the last placement was made
    private var _pX as Double = 0.0d;
    private var _pY as Double = 0.0d;
    private var _pH as Float = 0.0f;
    private var _pKey as String = "";
    private var _placed as Boolean = false;
    // Text widths are measured in onUpdate (they need a Dc) and cached, so
    // placement can run from the timer, outside the frame's time budget.
    private var _wcache as Dictionary<String, Number> = {} as Dictionary<String, Number>;
    private var _needW as Array<String> = [] as Array<String>;

    var font as Graphics.FontType = Graphics.FONT_XTINY;
    var angled as Boolean = false;
    var textH as Number = 20;

    // Screen geometry the labels must stay clear of: [x0, y0, x1, y1] rects.
    var avoid as Array<Array<Number>> = [] as Array<Array<Number>>;
    var cx as Number = 227;
    var cy as Number = 227;
    var radius as Number = 227;
    var meX as Number = 227;
    var meY as Number = 290;

    function initialize() {
    }

    // Pick the font once the screen is known.
    function setup(dc as Graphics.Dc) as Void {
        cx = dc.getWidth() / 2;
        cy = dc.getHeight() / 2;
        radius = (dc.getWidth() < dc.getHeight() ? dc.getWidth() : dc.getHeight()) / 2;
        angled = false;
        if ((Graphics has :getVectorFont) && (dc has :drawAngledText)) {
            var size = (dc.getHeight() * 23) / 454;
            if (size < 14) { size = 14; }
            var vf = Graphics.getVectorFont({ :face => ["RobotoRegular", "RobotoCondensedRegular"], :size => size });
            if (vf != null) {
                font = vf;
                angled = true;
            }
        }
        textH = dc.getFontHeight(font);
        if (!angled) {
            font = Graphics.FONT_XTINY;
            textH = dc.getFontHeight(font);
        }
    }

    function size() as Number {
        return txt.size();
    }

    function clear() as Void {
        txt = [] as Array<String>;
        _wx = [] as Array<Double>;
        _wy = [] as Array<Double>;
        _ux = [] as Array<Float>;
        _uy = [] as Array<Float>;
        _tw = [] as Array<Number>;
        _col = [] as Array<Number>;
        _flip = [] as Array<Boolean>;
        _hidden = [] as Array<Boolean>;
        _clearSince = [] as Array<Number>;
        _placed = false;
    }

    // True when the view moved or turned enough (or the route/turn changed)
    // that the labels should be chosen again.
    function stale(wx as Double, wy as Double, hdg as Float, key as String) as Boolean {
        if (!_placed || !key.equals(_pKey)) {
            return true;
        }
        var dx = wx - _pX;
        var dy = wy - _pY;
        if (dx * dx + dy * dy > MOVE_PX * MOVE_PX) {
            return true;
        }
        return NavLogic.absF(NavLogic.headingDelta(hdg, _pH)) > TURN_DEG;
    }

    // Place labels from candidates in priority order. Each candidate is
    //   [text, wx, wy, ux, uy, color, mode]
    // mode 0: centred on (wx, wy), nudged sideways if that collides;
    // mode 1: (wx, wy) is where the street meets the route: slide the label
    //         along the street, away from the route, to whichever side fits;
    // mode 2: (wx, wy) is the next turn: along the new street past it, beside the route.
    // Labels already on screen with the same text keep their place if still valid.
    function place(cands as Array<Array>, wx as Double, wy as Double, hdg as Float, ax as Number, ay as Number, key as String) as Void {
        var r = hdg * Math.PI / 180.0f;
        var c = Math.cos(r).toFloat();
        var s = Math.sin(r).toFloat();
        // Old placements by text, to keep stable ones
        var oldTxt = txt;
        var oldWx = _wx;
        var oldWy = _wy;
        var oldUx = _ux;
        var oldUy = _uy;
        var oldFlip = _flip;
        var oldHidden = _hidden;
        var oldClear = _clearSince;
        clear();
        var segs = [] as Array<Array<Float>>; // accepted label segments on screen
        var missing = false;
        for (var i = 0; i < cands.size() && txt.size() < MAX; i++) {
            var cd = cands[i];
            var t = cd[0] as String;
            if (t.length() == 0 || txt.indexOf(t) >= 0) {
                continue;
            }
            var twc = _wcache[t];
            if (twc == null) {
                // Measured by the next frame; place again then.
                if (_needW.indexOf(t) < 0) {
                    _needW.add(t);
                }
                missing = true;
                continue;
            }
            var tw = twc as Number;
            var ux = (cd[3] as Numeric).toFloat();
            var uy = (cd[4] as Numeric).toFloat();
            var col = cd[5] as Number;
            var mode = cd[6] as Number;
            var bx = (cd[1] as Numeric).toDouble();
            var by = (cd[2] as Numeric).toDouble();
            // Try the old spot first (stability), then the new options.
            var tries = [] as Array<Array<Double>>;
            var oi = oldTxt.indexOf(t);
            if (oi >= 0) {
                tries.add([oldWx[oi], oldWy[oi], oldUx[oi].toDouble(), oldUy[oi].toDouble()] as Array<Double>);
            }
            var nx = -uy;
            var ny = ux;
            if (mode == 1) {
                var off = tw / 2 + 16;
                tries.add([bx + ux * off, by + uy * off, ux.toDouble(), uy.toDouble()] as Array<Double>);
                tries.add([bx - ux * off, by - uy * off, ux.toDouble(), uy.toDouble()] as Array<Double>);
            } else if (mode == 2) {
                // Along the street past (wx, wy), beside the route line that follows it
                var off2 = tw / 2 + 20;
                var side2 = textH * 0.9f;
                tries.add([bx + ux * off2 + nx * side2, by + uy * off2 + ny * side2, ux.toDouble(), uy.toDouble()] as Array<Double>);
                tries.add([bx + ux * off2 - nx * side2, by + uy * off2 - ny * side2, ux.toDouble(), uy.toDouble()] as Array<Double>);
            } else {
                var side = textH * 0.9f;
                tries.add([bx + nx * side, by + ny * side, ux.toDouble(), uy.toDouble()] as Array<Double>);
                tries.add([bx - nx * side, by - ny * side, ux.toDouble(), uy.toDouble()] as Array<Double>);
            }
            for (var k = 0; k < tries.size(); k++) {
                var tr = tries[k];
                var seg = screenSeg(tr[0], tr[1], tr[2].toFloat(), tr[3].toFloat(), tw, wx, wy, c, s, ax, ay, 1.0f);
                if (!fits(seg) || hitsLabels(seg, segs)) {
                    continue;
                }
                segs.add(seg);
                txt.add(t);
                _wx.add(tr[0]);
                _wy.add(tr[1]);
                _ux.add(tr[2].toFloat());
                _uy.add(tr[3].toFloat());
                _tw.add(tw);
                _col.add(col);
                var keepOld = (k == 0 && oi >= 0);
                _flip.add(keepOld ? oldFlip[oi] : false);
                _hidden.add(keepOld ? oldHidden[oi] : false);
                _clearSince.add(keepOld ? oldClear[oi] : 0);
                break;
            }
        }
        _pX = wx;
        _pY = wy;
        _pH = hdg;
        _pKey = missing ? "" : key;
        _placed = true;
    }

    // In onUpdate: measure a few waiting names (cheap) for the next placement.
    function measure(dc as Graphics.Dc) as Void {
        var n = 0;
        while (_needW.size() > 0 && n < 4) {
            var t = _needW[0];
            _needW = _needW.slice(1, null);
            _wcache[t] = dc.getTextWidthInPixels(t, font);
            n++;
        }
        if (_wcache.size() > 200) {
            _wcache = {} as Dictionary<String, Number>;
        }
    }

    // [x0, y0, x1, y1] of the label's centre line on screen.
    private function screenSeg(lx as Double, ly as Double, ux as Float, uy as Float, tw as Number,
            wx as Double, wy as Double, c as Float, s as Float, ax as Number, ay as Number, scale as Float) as Array<Float> {
        var dx = (lx - wx).toFloat();
        var dy = (ly - wy).toFloat();
        var sx = ax + (dx * c + dy * s) * scale;
        var sy = ay + (dy * c - dx * s) * scale;
        var vx = ux * c + uy * s;
        var vy = uy * c - ux * s;
        if (!angled) {
            vx = 1.0f;
            vy = 0.0f;
        }
        var h = tw / 2.0f;
        return [sx - vx * h, sy - vy * h, sx + vx * h, sy + vy * h] as Array<Float>;
    }

    // Inside the circle, clear of the chips, the strip and the walker arrow.
    private function fits(seg as Array<Float>) as Boolean {
        var m = textH / 2.0f + 4.0f;
        var lim = radius - m;
        for (var e = 0; e < 3; e++) {
            var px = (e == 2) ? (seg[0] + seg[2]) / 2.0f : seg[e * 2];
            var py = (e == 2) ? (seg[1] + seg[3]) / 2.0f : seg[e * 2 + 1];
            var ddx = px - cx;
            var ddy = py - cy;
            if (ddx * ddx + ddy * ddy > lim * lim) {
                return false;
            }
        }
        var sx0 = seg[0] < seg[2] ? seg[0] : seg[2];
        var sx1 = seg[0] < seg[2] ? seg[2] : seg[0];
        var sy0 = seg[1] < seg[3] ? seg[1] : seg[3];
        var sy1 = seg[1] < seg[3] ? seg[3] : seg[1];
        for (var i = 0; i < avoid.size(); i++) {
            var rc = avoid[i];
            // Bounding boxes apart by more than the margin: clear, no maths.
            if (sx1 + m < rc[0] || sx0 - m > rc[2] || sy1 + m < rc[1] || sy0 - m > rc[3]) {
                continue;
            }
            if (segRectDist(seg, rc) < m) {
                return false;
            }
        }
        // Behind the walker: he has passed it, so the label is no help.
        if ((seg[1] + seg[3]) / 2.0f > meY - 10) {
            return false;
        }
        var mr = m + 22.0f;
        if (sx1 + mr < meX || sx0 - mr > meX || sy1 + mr < meY || sy0 - mr > meY) {
            return true;
        }
        return segPointDist(seg, meX.toFloat(), meY.toFloat()) > mr;
    }

    private function hitsLabels(seg as Array<Float>, segs as Array<Array<Float>>) as Boolean {
        for (var i = 0; i < segs.size(); i++) {
            if (segSegDist(seg, segs[i]) < textH + 2.0f) {
                return true;
            }
        }
        return false;
    }

    // Draw the placed labels for this frame (same transform as the map).
    // Returns how many were drawn.
    function draw(dc as Graphics.Dc, wx as Double, wy as Double, hdg as Float, ax as Number, ay as Number, scale as Float) as Number {
        var n = txt.size();
        if (n == 0) {
            return 0;
        }
        var r = hdg * Math.PI / 180.0f;
        var c = Math.cos(r).toFloat();
        var s = Math.sin(r).toFloat();
        var now = System.getTimer();
        var drawn = 0;
        for (var i = 0; i < n; i++) {
            var seg = screenSeg(_wx[i], _wy[i], _ux[i], _uy[i], _tw[i], wx, wy, c, s, ax, ay, scale);
            // Hide behind a chip or past the edge at once; come back only once clear for a while.
            if (!fits(seg)) {
                _hidden[i] = true;
                _clearSince[i] = 0;
                continue;
            }
            if (_hidden[i]) {
                if (_clearSince[i] == 0) {
                    _clearSince[i] = now;
                }
                if (now - _clearSince[i] < SHOW_AFTER_MS) {
                    continue;
                }
                _hidden[i] = false;
            }
            var mx = ((seg[0] + seg[2]) / 2.0f).toNumber();
            var my = ((seg[1] + seg[3]) / 2.0f).toNumber();
            if (angled) {
                // Screen angle, counter-clockwise from 3 o'clock; kept upright
                // with 10 degrees of hysteresis so it never flips back and forth.
                var vx = _ux[i] * c + _uy[i] * s;
                var vy = _uy[i] * c - _ux[i] * s;
                var a = Math.toDegrees(Math.atan2(-vy, vx)).toFloat();
                if (_flip[i]) {
                    a += 180.0f;
                }
                while (a > 180.0f) { a -= 360.0f; }
                while (a <= -180.0f) { a += 360.0f; }
                if (a > 100.0f || a < -100.0f) {
                    _flip[i] = !_flip[i];
                    a += 180.0f;
                    while (a > 180.0f) { a -= 360.0f; }
                }
                drawAngled(dc, mx, my, txt[i], a, _col[i]);
            } else {
                drawLevel(dc, mx, my, txt[i], _col[i]);
            }
            drawn++;
        }
        return drawn;
    }

    private function drawAngled(dc as Graphics.Dc, x as Number, y as Number, t as String, a as Float, col as Number) as Void {
        var j = Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER;
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawAngledText(x - 2, y, font as Graphics.VectorFont, t, j, a);
        dc.drawAngledText(x + 2, y, font as Graphics.VectorFont, t, j, a);
        dc.drawAngledText(x, y - 2, font as Graphics.VectorFont, t, j, a);
        dc.drawAngledText(x, y + 2, font as Graphics.VectorFont, t, j, a);
        dc.setColor(col, Graphics.COLOR_TRANSPARENT);
        dc.drawAngledText(x, y, font as Graphics.VectorFont, t, j, a);
    }

    private function drawLevel(dc as Graphics.Dc, x as Number, y as Number, t as String, col as Number) as Void {
        var j = Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER;
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x - 2, y, font, t, j);
        dc.drawText(x + 2, y, font, t, j);
        dc.drawText(x, y - 2, font, t, j);
        dc.drawText(x, y + 2, font, t, j);
        dc.setColor(col, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x, y, font, t, j);
    }

    // ---- geometry ----

    static function segPointDist(seg as Array<Float>, px as Float, py as Float) as Float {
        var dx = seg[2] - seg[0];
        var dy = seg[3] - seg[1];
        var l2 = dx * dx + dy * dy;
        var t = (l2 > 0.0f) ? ((px - seg[0]) * dx + (py - seg[1]) * dy) / l2 : 0.0f;
        if (t < 0.0f) { t = 0.0f; }
        if (t > 1.0f) { t = 1.0f; }
        var qx = seg[0] + t * dx - px;
        var qy = seg[1] + t * dy - py;
        return Math.sqrt(qx * qx + qy * qy).toFloat();
    }

    static function segSegDist(a as Array<Float>, b as Array<Float>) as Float {
        // Crossing segments touch
        var d1 = cross(a, b[0], b[1]);
        var d2 = cross(a, b[2], b[3]);
        var d3 = cross(b, a[0], a[1]);
        var d4 = cross(b, a[2], a[3]);
        if (((d1 > 0.0f) != (d2 > 0.0f)) && ((d3 > 0.0f) != (d4 > 0.0f))) {
            return 0.0f;
        }
        var m = segPointDist(a, b[0], b[1]);
        var v = segPointDist(a, b[2], b[3]);
        if (v < m) { m = v; }
        v = segPointDist(b, a[0], a[1]);
        if (v < m) { m = v; }
        v = segPointDist(b, a[2], a[3]);
        if (v < m) { m = v; }
        return m;
    }

    private static function cross(s as Array<Float>, px as Float, py as Float) as Float {
        return (s[2] - s[0]) * (py - s[1]) - (s[3] - s[1]) * (px - s[0]);
    }

    // Distance from a segment to a rectangle [x0, y0, x1, y1] (0 when they touch).
    static function segRectDist(seg as Array<Float>, rc as Array<Number>) as Float {
        var x0 = rc[0].toFloat();
        var y0 = rc[1].toFloat();
        var x1 = rc[2].toFloat();
        var y1 = rc[3].toFloat();
        // An end or the middle inside the rect
        for (var e = 0; e < 3; e++) {
            var px = (e == 2) ? (seg[0] + seg[2]) / 2.0f : seg[e * 2];
            var py = (e == 2) ? (seg[1] + seg[3]) / 2.0f : seg[e * 2 + 1];
            if (px >= x0 && px <= x1 && py >= y0 && py <= y1) {
                return 0.0f;
            }
        }
        var edges = [[x0, y0, x1, y0], [x1, y0, x1, y1], [x1, y1, x0, y1], [x0, y1, x0, y0]] as Array<Array<Float>>;
        var m = 100000.0f;
        for (var i = 0; i < 4; i++) {
            var d = segSegDist(seg, edges[i]);
            if (d < m) { m = d; }
        }
        return m;
    }
}
