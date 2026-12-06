import Toybox.Application;
import Toybox.Attention;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.Timer;
import Toybox.WatchUi;

// Last 5 places searched for, newest first, as [label, query] pairs.
module Recents {
    const KEY = "recents";

    function load() as Array<Array<String>> {
        try {
            var v = Application.Storage.getValue(KEY);
            if (v instanceof Array) {
                // Re-validate through addRecent's filter (drops anything malformed).
                var arr = v as Array;
                if (arr.size() == 0) {
                    return [] as Array<Array<String>>;
                }
                var first = arr[0];
                if (first instanceof Array && (first as Array).size() >= 2 && first[0] instanceof String && first[1] instanceof String) {
                    return KeyLogic.addRecent(arr.slice(1, null), first[0] as String, first[1] as String);
                }
            }
        } catch (e) {
        }
        return [] as Array<Array<String>>;
    }

    function add(label as String, query as String) as Void {
        try {
            Application.Storage.setValue(KEY, KeyLogic.addRecent(load(), label, query) as Array<Application.PropertyValueType>);
        } catch (e) {
            // Storage full or unavailable: recents are a convenience only.
        }
    }
}

// Where "Search Place" goes: a short recents menu first (if any), then our own
// keyboard on round touch screens >= 360 px, or the native TextPicker elsewhere.
module SearchFlow {
    function useKeyboard() as Boolean {
        var ds = System.getDeviceSettings();
        return ds.isTouchScreen && ds.screenShape == System.SCREEN_SHAPE_ROUND && ds.screenWidth >= KeyLogic.MIN_TOUCH_W;
    }

    function available() as Boolean {
        return useKeyboard() || (WatchUi has :TextPicker);
    }

    // `pick` is set when the search is choosing Home or Work instead of planning a trip.
    function start(gps as GpsTracker, pick as PickCtx?) as Void {
        var recents = Recents.load();
        if (recents.size() == 0) {
            openTyping(gps, pick);
            return;
        }
        if (pick != null) {
            // The recents menu is one more view above Home.
            pick.depth += 1;
        }
        var menu = new WatchUi.Menu2({ :title => "Search" });
        menu.addItem(new WatchUi.MenuItem("Type a place", "Station, place, postcode", "new", {}));
        for (var i = 0; i < recents.size(); i++) {
            var r = recents[i];
            var sub = r[1].equals(r[0]) ? "Recent" : "Recent · tap to plan";
            menu.addItem(new WatchUi.MenuItem(r[0], sub, "r" + i.toString(), {}));
        }
        WatchUi.pushView(menu, new SearchMenuDelegate(gps, recents, pick), WatchUi.SLIDE_LEFT);
    }

    function openTyping(gps as GpsTracker, pick as PickCtx?) as Void {
        if (useKeyboard()) {
            var kv = new KeyboardView(gps, pick);
            WatchUi.pushView(kv, new KeyboardDelegate(kv), WatchUi.SLIDE_UP);
        } else if (WatchUi has :TextPicker) {
            // Push our own host view first; it opens the TextPicker and, once the
            // picker has closed, moves on to the route search (see SearchView).
            var sv = new SearchView(gps, pick);
            WatchUi.pushView(sv, new SearchViewDelegate(sv), WatchUi.SLIDE_LEFT);
        }
    }
}

class SearchMenuDelegate extends WatchUi.Menu2InputDelegate {
    private var _gps as GpsTracker;
    private var _recents as Array<Array<String>>;
    private var _pick as PickCtx?;

    function initialize(gps as GpsTracker, recents as Array<Array<String>>, pick as PickCtx?) {
        Menu2InputDelegate.initialize();
        _gps = gps;
        _recents = recents;
        _pick = pick;
    }

    function onSelect(item as WatchUi.MenuItem) as Void {
        var id = item.getId() as String;
        if (id.equals("new")) {
            SearchFlow.openTyping(_gps, _pick);
            return;
        }
        var i = (id.substring(1, id.length()) as String).toNumber();
        if (i == null || i < 0 || i >= _recents.size()) {
            return;
        }
        var r = _recents[i];
        Recents.add(r[0], r[1]);
        var pick = _pick;
        if (pick != null) {
            var sv = new PlaceSaveView(_gps, pick, r[0], r[1]);
            WatchUi.pushView(sv, new PlaceSaveDelegate(sv), WatchUi.SLIDE_LEFT);
            return;
        }
        var rv = new RoutePickerView(_gps, r[1], r[0], "transit");
        WatchUi.pushView(rv, new RoutePickerViewDelegate(rv), WatchUi.SLIDE_LEFT);
    }
}

// Full-screen QWERTY search keyboard with search-as-you-type suggestions.
class KeyboardView extends WatchUi.View {
    const C_KEY = 0x1E293B;
    const C_KEY_FN = 0x334155;
    const C_KEY_DOWN = 0x0098D4;
    const C_GO = 0x16A34A;
    const C_FIELD = 0x0F172A;
    const C_DIM = 0x94A3B8;
    const HL_MS = 140;

    private var _gps as GpsTracker;
    private var _pick as PickCtx?;
    private var _w as Number = 454;
    private var _page as Number = KeyLogic.PAGE_ABC;
    private var _keys as Array<Array> = [] as Array<Array>;
    private var _text as String = "";
    private var _visible as Boolean = false;
    private var _mq as Marquee = new Marquee();

    // Pressed-key highlight and the suggest debounce share one one-shot timer.
    private var _timer as Timer.Timer? = null;
    private var _hl as Number = -1;
    private var _hlUntil as Number = 0;
    private var _debAt as Number = 0;

    // Suggestions
    private var _sugs as Array<Array<String>> = [] as Array<Array<String>>;
    private var _sugFor as String = "";
    private var _sentQ as String = "";
    private var _inFlight as Boolean = false;
    private var _status as String = "";

    function initialize(gps as GpsTracker, pick as PickCtx?) {
        View.initialize();
        _gps = gps;
        _pick = pick;
    }

    function onLayout(dc as Graphics.Dc) as Void {
        _w = dc.getWidth();
        _keys = KeyLogic.layout(_page, _w);
    }

    function onShow() as Void {
        _visible = true;
        _mq.start();
        _gps.refresh();
    }

    function onHide() as Void {
        _visible = false;
        _mq.stop();
        stopTimer();
        _hl = -1;
        _debAt = 0;
    }

    // --- input ---

    function onTapAt(x as Number, y as Number) as Void {
        var si = KeyLogic.hitSuggestion(_w, _sugs.size(), x, y);
        if (si >= 0 && y < KeyLogic.scaled(KeyLogic.KB_TOP, _w)) {
            tick();
            var s = _sugs[si];
            choose(s[0], s[1]);
            return;
        }
        var ki = KeyLogic.hitKey(_keys, x, y);
        if (ki < 0) {
            return;
        }
        tick();
        _hl = ki;
        _hlUntil = System.getTimer() + HL_MS;
        pressKey(_keys[ki][4] as String);
        arm();
        WatchUi.requestUpdate();
    }

    // Long press on the delete key clears the line.
    function onHoldAt(x as Number, y as Number) as Boolean {
        var ki = KeyLogic.hitKey(_keys, x, y);
        if (ki >= 0 && (_keys[ki][4] as String).equals(KeyLogic.K_BACK)) {
            tick();
            setText("");
            return true;
        }
        return false;
    }

    function pressKey(code as String) as Void {
        if (code.equals(KeyLogic.K_NUM) || code.equals(KeyLogic.K_ABC)) {
            _page = code.equals(KeyLogic.K_NUM) ? KeyLogic.PAGE_NUM : KeyLogic.PAGE_ABC;
            _keys = KeyLogic.layout(_page, _w);
            _hl = -1;
            return;
        }
        if (code.equals(KeyLogic.K_GO)) {
            go();
            return;
        }
        setText(KeyLogic.applyKey(_text, code));
    }

    function go() as Void {
        var t = Config.trim(KeyLogic.pretty(_text));
        if (t.length() == 0) {
            return;
        }
        choose(t, t);
    }

    function isEmpty() as Boolean {
        return _text.length() == 0;
    }

    private function setText(t as String) as Void {
        if (t.equals(_text)) {
            return;
        }
        _text = t;
        var q = KeyLogic.suggestQuery(_text);
        if (q.length() == 0) {
            _sugs = [] as Array<Array<String>>;
            _sugFor = "";
            _status = "";
            _debAt = 0;
        } else if (!q.equals(_sugFor)) {
            _debAt = System.getTimer() + KeyLogic.DEBOUNCE_MS;
        }
        arm();
        WatchUi.requestUpdate();
    }

    private function choose(label as String, query as String) as Void {
        stopTimer();
        Recents.add(label, query);
        var pick = _pick;
        if (pick != null) {
            // Choosing Home or Work: save it instead of planning a trip.
            var sv = new PlaceSaveView(_gps, pick, label, query);
            WatchUi.switchToView(sv, new PlaceSaveDelegate(sv), WatchUi.SLIDE_LEFT);
            return;
        }
        var rv = new RoutePickerView(_gps, query, label, "transit");
        // Replace the keyboard so Back from the results returns to the menu.
        WatchUi.switchToView(rv, new RoutePickerViewDelegate(rv), WatchUi.SLIDE_LEFT);
    }

    private function tick() as Void {
        if ((Attention has :vibrate) && System.getDeviceSettings().vibrateOn) {
            Attention.vibrate([new Attention.VibeProfile(40, 20)]);
        }
    }

    // --- timer: highlight release + debounce ---

    private function arm() as Void {
        stopTimer();
        var now = System.getTimer();
        var next = 0;
        if (_hl >= 0) {
            next = _hlUntil;
        }
        if (_debAt > 0 && (next == 0 || _debAt < next)) {
            next = _debAt;
        }
        if (next == 0 || !_visible) {
            return;
        }
        var delay = next - now;
        if (delay < 20) {
            delay = 20;
        }
        var t = new Timer.Timer();
        t.start(method(:onTimer), delay, false);
        _timer = t;
    }

    private function stopTimer() as Void {
        var t = _timer;
        if (t != null) {
            t.stop();
        }
        _timer = null;
    }

    function onTimer() as Void {
        _timer = null;
        var now = System.getTimer();
        if (_hl >= 0 && now >= _hlUntil) {
            _hl = -1;
            WatchUi.requestUpdate();
        }
        if (_debAt > 0 && now >= _debAt) {
            _debAt = 0;
            fireSuggest();
        }
        arm();
    }

    // At most one request in flight; when it lands we send again if the text moved on.
    private function fireSuggest() as Void {
        var q = KeyLogic.suggestQuery(_text);
        if (q.length() == 0 || q.equals(_sugFor) || _inFlight) {
            return;
        }
        _inFlight = true;
        _sentQ = q;
        if (_sugs.size() == 0) {
            _status = "Searching...";
        }
        var fix = _gps.hasFix;
        ApiClient.suggest(q, fix ? _gps.lat : null, fix ? _gps.lon : null, method(:onSuggest));
        WatchUi.requestUpdate();
    }

    function onSuggest(code as Number, data as Dictionary or String or Null) as Void {
        _inFlight = false;
        var cur = KeyLogic.suggestQuery(_text);
        if (_sentQ.equals(cur)) {
            if (code == 200) {
                _sugs = KeyLogic.parseSuggestions(data);
                _sugFor = cur;
                _status = (_sugs.size() == 0) ? "No matches · press Go" : "";
            } else {
                _status = ApiClient.describeError(code);
                _sugFor = "";
            }
        } else if (cur.length() > 0 && _debAt == 0 && _visible) {
            // Typed on while we waited and the debounce already fired: catch up.
            fireSuggest();
        }
        WatchUi.requestUpdate();
    }

    // --- drawing ---

    function onUpdate(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        drawField(dc, w);
        drawSuggestions(dc, w);
        drawKeys(dc);
    }

    private function fitFont(dc as Graphics.Dc, h as Number) as Graphics.FontType {
        var fonts = [Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY] as Array<Graphics.FontType>;
        for (var i = 0; i < fonts.size(); i++) {
            if (dc.getFontHeight(fonts[i]) <= h) {
                return fonts[i];
            }
        }
        return Graphics.FONT_XTINY;
    }

    // Largest font whose label fits in w x h.
    private function fitWidth(dc as Graphics.Dc, text as String, w as Number, h as Number) as Graphics.FontType {
        var fonts = [Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY, Graphics.FONT_SYSTEM_XTINY] as Array<Graphics.FontType>;
        for (var i = 0; i < fonts.size(); i++) {
            if (dc.getFontHeight(fonts[i]) <= h && dc.getTextWidthInPixels(text, fonts[i]) <= w) {
                return fonts[i];
            }
        }
        return Graphics.FONT_SYSTEM_XTINY;
    }

    private function drawField(dc as Graphics.Dc, w as Number) as Void {
        var cy = KeyLogic.scaled(KeyLogic.TEXT_Y, w);
        var fh = KeyLogic.scaled(40, w);
        var half = (KeyLogic.halfChord(w, cy - fh / 2) - 10).toNumber();
        dc.setColor(C_FIELD, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(w / 2 - half, cy - fh / 2, 2 * half, fh, fh / 2);
        dc.setColor(C_KEY_DOWN, Graphics.COLOR_TRANSPARENT);
        dc.drawRoundedRectangle(w / 2 - half, cy - fh / 2, 2 * half, fh, fh / 2);
        var font = fitFont(dc, fh - 4);
        var th = dc.getFontHeight(font);
        if (_text.length() == 0) {
            dc.setColor(C_DIM, Graphics.COLOR_TRANSPARENT);
            _mq.drawInBox(dc, 1, w / 2 - half + 14, cy - th / 2, 2 * half - 28, font, "Search", Graphics.TEXT_JUSTIFY_CENTER, w / 2);
        } else {
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            _mq.drawInBox(dc, 1, w / 2 - half + 14, cy - th / 2, 2 * half - 28, font, KeyLogic.pretty(_text) + "_", Graphics.TEXT_JUSTIFY_CENTER, w / 2);
        }
    }

    private function drawSuggestions(dc as Graphics.Dc, w as Number) as Void {
        var top = KeyLogic.scaled(KeyLogic.SUG_TOP, w);
        var rh = KeyLogic.scaled(KeyLogic.SUG_H, w);
        var n = (_sugs.size() < KeyLogic.SUG_ROWS) ? _sugs.size() : KeyLogic.SUG_ROWS;
        var font = fitFont(dc, rh - 10);
        var fh = dc.getFontHeight(font);
        if (n == 0) {
            var msg = _status;
            if (msg.length() == 0) {
                msg = (_text.length() == 0) ? "Station, place or postcode" : ((KeyLogic.suggestQuery(_text).length() == 0) ? "Keep typing..." : "");
            }
            if (msg.length() > 0) {
                dc.setColor(C_DIM, Graphics.COLOR_TRANSPARENT);
                _mq.drawCentered(dc, 2, top + rh - fh / 2, Graphics.FONT_XTINY, msg);
            }
            return;
        }
        for (var i = 0; i < n; i++) {
            var y0 = top + i * rh + 2;
            var bh = rh - 4;
            var worst = (y0 < w / 2) ? y0 : (y0 + bh);
            var half = (KeyLogic.halfChord(w, worst) - 8).toNumber();
            if (half > (w * 42) / 100) {
                half = (w * 42) / 100;
            }
            var x0 = w / 2 - half;
            dc.setColor(C_KEY, Graphics.COLOR_TRANSPARENT);
            dc.fillRoundedRectangle(x0, y0, 2 * half, bh, bh / 2);
            // Kind badge: station (TfL red), postcode (blue), place (grey)
            var s = _sugs[i];
            var k = s[2];
            var badge = k.equals("t") ? 0xDC241F : (k.equals("p") ? 0x0098D4 : 0x64748B);
            var r = bh / 2 - 6;
            var bx = x0 + bh / 2 + 2;
            var by = y0 + bh / 2;
            dc.setColor(badge, Graphics.COLOR_TRANSPARENT);
            if (k.equals("t")) {
                dc.setPenWidth(r / 2 > 2 ? r / 2 : 2);
                dc.drawCircle(bx, by, r - r / 4);
                dc.setPenWidth(1);
                dc.setColor(0x1E40AF, Graphics.COLOR_TRANSPARENT);
                dc.fillRectangle(bx - r, by - r / 4, 2 * r, r / 2);
            } else {
                dc.fillCircle(bx, by, r);
            }
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            var tx = bx + r + 8;
            _mq.drawInBox(dc, 10 + i, tx, y0 + (bh - fh) / 2, x0 + 2 * half - tx - bh / 3, font, s[0], Graphics.TEXT_JUSTIFY_LEFT, w / 2);
        }
    }

    private function drawKeys(dc as Graphics.Dc) as Void {
        if (_keys.size() == 0) {
            return;
        }
        var kh = _keys[0][3] as Number;
        var fontKey = fitFont(dc, kh - 8);
        for (var i = 0; i < _keys.size(); i++) {
            var k = _keys[i];
            var x = k[0] as Number;
            var y = k[1] as Number;
            var kw = k[2] as Number;
            var code = k[4] as String;
            var special = KeyLogic.isSpecial(code);
            var bg = special ? C_KEY_FN : C_KEY;
            if (code.equals(KeyLogic.K_GO)) {
                bg = (_text.length() > 0) ? C_GO : C_KEY_FN;
            }
            if (i == _hl) {
                bg = C_KEY_DOWN;
            }
            dc.setColor(bg, Graphics.COLOR_TRANSPARENT);
            dc.fillRoundedRectangle(x + 2, y + 2, kw - 4, kh - 4, 8);
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            var cx = x + kw / 2;
            var cy = y + kh / 2;
            if (code.equals(KeyLogic.K_BACK)) {
                drawBackspace(dc, cx, cy, kh / 3);
            } else if (code.equals(KeyLogic.K_SPACE)) {
                // A space bar glyph: a shallow open box.
                var sw = kw / 2;
                dc.setPenWidth(2);
                dc.drawLine(cx - sw / 2, cy - 4, cx - sw / 2, cy + 5);
                dc.drawLine(cx - sw / 2, cy + 5, cx + sw / 2, cy + 5);
                dc.drawLine(cx + sw / 2, cy + 5, cx + sw / 2, cy - 4);
                dc.setPenWidth(1);
            } else {
                var f = fontKey;
                if (special) {
                    f = fitWidth(dc, KeyLogic.keyLabel(code), kw - 10, kh - 12);
                }
                dc.drawText(cx, cy, f, KeyLogic.keyLabel(code), Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
            }
        }
    }

    // A small "delete left" glyph: an arrow-headed tag with an x.
    private function drawBackspace(dc as Graphics.Dc, cx as Number, cy as Number, s as Number) as Void {
        var l = cx - s;
        var r = cx + s;
        var t = cy - s / 2 - 2;
        var b = cy + s / 2 + 2;
        dc.setPenWidth(2);
        dc.drawLine(l, cy, l + s / 2, t);
        dc.drawLine(l + s / 2, t, r, t);
        dc.drawLine(r, t, r, b);
        dc.drawLine(r, b, l + s / 2, b);
        dc.drawLine(l + s / 2, b, l, cy);
        var mx = cx + s / 4;
        var d = s / 4 + 1;
        dc.drawLine(mx - d, cy - d, mx + d, cy + d);
        dc.drawLine(mx - d, cy + d, mx + d, cy - d);
        dc.setPenWidth(1);
    }
}

// A plain InputDelegate, not a BehaviorDelegate: there a tap is first offered as
// the Select behaviour, so onTap would never see key presses.
class KeyboardDelegate extends WatchUi.InputDelegate {
    private var _view as KeyboardView;

    function initialize(view as KeyboardView) {
        InputDelegate.initialize();
        _view = view;
    }

    function onTap(evt as WatchUi.ClickEvent) as Boolean {
        var c = evt.getCoordinates();
        _view.onTapAt(c[0], c[1]);
        return true;
    }

    // Long press on the delete key clears the line.
    function onHold(evt as WatchUi.ClickEvent) as Boolean {
        var c = evt.getCoordinates();
        return _view.onHoldAt(c[0], c[1]);
    }

    // A sloppy tap can register as a swipe; never lose typed text to one.
    // Swipe right still goes back while the line is empty.
    function onSwipe(evt as WatchUi.SwipeEvent) as Boolean {
        if (evt.getDirection() == WatchUi.SWIPE_RIGHT && _view.isEmpty()) {
            WatchUi.popView(WatchUi.SLIDE_RIGHT);
        }
        return true;
    }

    // Start/Enter button searches for what is typed; Back leaves.
    function onKey(evt as WatchUi.KeyEvent) as Boolean {
        var k = evt.getKey();
        if (k == WatchUi.KEY_ENTER || k == WatchUi.KEY_START) {
            _view.go();
            return true;
        }
        if (k == WatchUi.KEY_ESC) {
            WatchUi.popView(WatchUi.SLIDE_RIGHT);
            return true;
        }
        return false;
    }
}
