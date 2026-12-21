import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;
import Toybox.Timer;
import Toybox.WatchUi;

// Reusable marquee text for round screens.
//
// Text that fits its box is drawn still (centred, or with the requested
// justification). Text that is wider than the usable width (the screen chord at
// that height, optionally narrowed by a box) is clipped to that width and
// scrolled: hold START_HOLD_MS at the start, scroll at SPEED_PX_S, hold
// END_HOLD_MS at the end, then jump back and loop.
//
// Overflowing text is drawn as ONE clipped copy per frame (there is no wrap-around
// second copy), and every view clears the screen before drawing, so scrolled text
// cannot overlap itself. Prefer drawFit(), which only scrolls when nothing fits.
//
// Battery: one Timer per view, created only while the view is visible AND at
// least one text on screen overflows. Each tick only calls requestUpdate(); if
// a frame draws no overflowing text the timer stops itself. Offsets are
// computed from System.getTimer(), so a slow frame never speeds text up.
//
// Usage in a view:
//   private var _mq as Marquee = new Marquee();
//   function onShow() { _mq.start(); }
//   function onHide() { _mq.stop(); }
//   in onUpdate: _mq.drawCentered(dc, 1, y, Graphics.FONT_SMALL, text);
// Each piece of text uses its own slot id so it keeps its own scroll position.
class Marquee {
    const SPEED_PX_S = 36;
    const START_HOLD_MS = 1000;
    const END_HOLD_MS = 1200;
    const TICK_MS = 100;
    const EDGE_PAD = 6;

    private var _visible as Boolean = false;
    private var _round as Boolean? = null;
    private var _timer as Timer.Timer? = null;
    private var _overflowSinceTick as Boolean = false;
    // slot id -> [text, firstSeenMs]
    private var _slots as Dictionary<Number, Array> = {} as Dictionary<Number, Array>;

    function initialize() {
    }

    // Call from View.onShow(). Scrolling restarts from the beginning.
    function start() as Void {
        _visible = true;
        _slots = {} as Dictionary<Number, Array>;
    }

    // Call from View.onHide(). Always stops the timer.
    function stop() as Void {
        _visible = false;
        stopTimer();
    }

    // Draw text centred horizontally on the screen at top y, using the chord
    // width of a round screen at that height.
    function drawCentered(dc as Graphics.Dc, slot as Number, y as Number, font as Graphics.FontType, text as String) as Void {
        var w = dc.getWidth();
        var bounds = chordBounds(dc, y, dc.getFontHeight(font));
        drawInBox(dc, slot, bounds[0], y, bounds[1] - bounds[0], font, text, Graphics.TEXT_JUSTIFY_CENTER, w / 2);
    }

    // Static first, scroll last. Draws text centred at top y in the first font
    // whose width fits the screen chord there; else, if maxLines >= 2, wrapped on
    // two lines (split at the space that balances them) in the first font that
    // fits; only if nothing fits does it scroll (marquee) in the last font.
    // Returns the height used.
    function drawFit(
        dc as Graphics.Dc,
        slot as Number,
        y as Number,
        fonts as Array<Graphics.FontType>,
        text as String,
        maxLines as Number
    ) as Number {
        if (text.length() == 0) {
            return 0;
        }
        var w = dc.getWidth();
        for (var i = 0; i < fonts.size(); i++) {
            var f = fonts[i];
            var fh = dc.getFontHeight(f);
            if (fitsAt(dc, y, fh, f, text)) {
                forget(slot);
                dc.drawText(w / 2, y, f, text, Graphics.TEXT_JUSTIFY_CENTER);
                return fh;
            }
        }
        if (maxLines >= 2) {
            for (var i = 0; i < fonts.size(); i++) {
                var f = fonts[i];
                var fh = dc.getFontHeight(f);
                var step = fh - 4;
                var parts = splitTwo(dc, y, step, fh, f, text);
                if (parts != null) {
                    forget(slot);
                    dc.drawText(w / 2, y, f, parts[0], Graphics.TEXT_JUSTIFY_CENTER);
                    dc.drawText(w / 2, y + step, f, parts[1], Graphics.TEXT_JUSTIFY_CENTER);
                    return step + fh;
                }
            }
        }
        var last = fonts[fonts.size() - 1];
        drawCentered(dc, slot, y, last, text);
        return dc.getFontHeight(last);
    }

    // The first candidate text that fits on one line at y in font, or null.
    function firstFitting(dc as Graphics.Dc, y as Number, font as Graphics.FontType, texts as Array<String>) as String? {
        var fh = dc.getFontHeight(font);
        for (var i = 0; i < texts.size(); i++) {
            if (fitsAt(dc, y, fh, font, texts[i])) {
                return texts[i];
            }
        }
        return null;
    }

    // Draws the first of texts (longest wording first) that fits the chord at y
    // in this font, static; scrolls the last one only if none fits.
    function drawFirstFitting(dc as Graphics.Dc, slot as Number, y as Number, font as Graphics.FontType, texts as Array<String>) as Void {
        var t = firstFitting(dc, y, font, texts);
        if (t != null) {
            forget(slot);
            dc.drawText(dc.getWidth() / 2, y, font, t, Graphics.TEXT_JUSTIFY_CENTER);
        } else if (texts.size() > 0) {
            drawCentered(dc, slot, y, font, texts[texts.size() - 1]);
        }
    }

    function fitsAt(dc as Graphics.Dc, y as Number, fh as Number, font as Graphics.FontType, text as String) as Boolean {
        var b = chordBounds(dc, y, fh);
        return dc.getTextWidthInPixels(text, font) <= b[1] - b[0];
    }

    // Two lines that each fit their chord, split at a space; the most balanced
    // such split, or null if none fits.
    private function splitTwo(dc as Graphics.Dc, y as Number, step as Number, fh as Number, font as Graphics.FontType, text as String) as [String, String]? {
        var b1 = chordBounds(dc, y, fh);
        var b2 = chordBounds(dc, y + step, fh);
        var chars = text.toCharArray();
        var best = null as [String, String]?;
        var bestW = 100000;
        for (var i = 1; i < chars.size() - 1; i++) {
            if (chars[i] != ' ') {
                continue;
            }
            var a = text.substring(0, i) as String;
            var c = text.substring(i + 1, text.length()) as String;
            var wa = dc.getTextWidthInPixels(a, font);
            var wc = dc.getTextWidthInPixels(c, font);
            if (wa <= b1[1] - b1[0] && wc <= b2[1] - b2[0]) {
                var m = (wa > wc) ? wa : wc;
                if (m < bestW) {
                    bestW = m;
                    best = [a, c];
                }
            }
        }
        return best;
    }

    // Draw text inside [x, x + maxW] (also limited to the screen chord at y).
    // justify is TEXT_JUSTIFY_LEFT, _CENTER or _RIGHT and applies when it fits.
    function drawInBox(
        dc as Graphics.Dc,
        slot as Number,
        x as Number,
        y as Number,
        maxW as Number,
        font as Graphics.FontType,
        text as String,
        justify as Graphics.TextJustification,
        centerX as Number
    ) as Void {
        if (text.length() == 0) {
            return;
        }
        var fh = dc.getFontHeight(font);
        var chord = chordBounds(dc, y, fh);
        var left = (x > chord[0]) ? x : chord[0];
        var right = ((x + maxW) < chord[1]) ? (x + maxW) : chord[1];
        var boxW = right - left;
        if (boxW < 8) {
            return;
        }
        var tw = dc.getTextWidthInPixels(text, font);

        if (tw <= boxW) {
            forget(slot);
            var tx = left;
            if (justify == Graphics.TEXT_JUSTIFY_CENTER) {
                // Keep the requested centre if the text still fits around it.
                tx = centerX - tw / 2;
                if (tx < left) { tx = left; }
                if (tx + tw > right) { tx = right - tw; }
            } else if (justify == Graphics.TEXT_JUSTIFY_RIGHT) {
                tx = right - tw;
            }
            dc.drawText(tx, y, font, text, Graphics.TEXT_JUSTIFY_LEFT);
            return;
        }

        // Overflowing: clip and scroll.
        var overflow = tw - boxW;
        var offset = scrollOffset(slot, text, overflow);
        dc.setClip(left, y, boxW, fh);
        dc.drawText(left - offset, y, font, text, Graphics.TEXT_JUSTIFY_LEFT);
        dc.clearClip();

        _overflowSinceTick = true;
        ensureTimer();
    }

    // Horizontal [left, right] usable at a text row from y to y + h.
    // Round screens: the chord at the row edge farthest from the centre.
    function chordBounds(dc as Graphics.Dc, y as Number, h as Number) as [Number, Number] {
        var w = dc.getWidth();
        var sh = dc.getHeight();
        var round = _round;
        if (round == null) {
            // Asked once: reading the settings on every row of every frame is slow.
            round = System.getDeviceSettings().screenShape == System.SCREEN_SHAPE_ROUND;
            _round = round;
        }
        if (!round) {
            return [EDGE_PAD, w - EDGE_PAD];
        }
        var r = w / 2.0;
        var cy = sh / 2.0;
        var dTop = (y - cy).abs();
        var dBot = (y + h - cy).abs();
        var d = (dTop > dBot) ? dTop : dBot;
        if (d >= r) {
            return [w / 2, w / 2];
        }
        var half = Math.sqrt(r * r - d * d).toNumber() - EDGE_PAD;
        if (half < 0) {
            half = 0;
        }
        return [w / 2 - half, w / 2 + half];
    }

    private function scrollOffset(slot as Number, text as String, overflow as Number) as Number {
        var now = System.getTimer();
        var entry = _slots[slot];
        var since = now;
        if (entry != null && (entry[0] as String).equals(text)) {
            since = entry[1] as Number;
        } else {
            _slots[slot] = [text, now];
        }
        var scrollMs = (overflow * 1000) / SPEED_PX_S;
        var cycle = START_HOLD_MS + scrollMs + END_HOLD_MS;
        var t = (now - since) % cycle;
        if (t < START_HOLD_MS) {
            return 0;
        }
        t -= START_HOLD_MS;
        if (t < scrollMs) {
            return (t * SPEED_PX_S) / 1000;
        }
        return overflow;
    }

    private function forget(slot as Number) as Void {
        if (_slots.hasKey(slot)) {
            _slots.remove(slot);
        }
    }

    private function ensureTimer() as Void {
        if (!_visible || _timer != null) {
            return;
        }
        var t = new Timer.Timer();
        t.start(method(:onTick), TICK_MS, true);
        _timer = t;
    }

    private function stopTimer() as Void {
        var t = _timer;
        if (t != null) {
            t.stop();
        }
        _timer = null;
    }

    function onTick() as Void {
        if (!_visible || !_overflowSinceTick) {
            // Nothing overflowed since the last tick: go idle until a frame needs us.
            stopTimer();
            return;
        }
        _overflowSinceTick = false;
        WatchUi.requestUpdate();
    }
}
