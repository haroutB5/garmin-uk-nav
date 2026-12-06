import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Timer;
import Toybox.WatchUi;

// Host view for on-watch search.
//
// Pushing a view from TextPickerDelegate.onTextEntered() is unreliable: the
// native picker closes itself *after* the callback returns, and on Venu 3 that
// close removes the view we just pushed, so "✓" appears to do nothing.
//
// Instead (the pattern Garmin's Keyboard sample uses): the picker sits on top
// of this view, onTextEntered only stores the text, and when the picker has
// gone this view's onShow() runs. From there a short one-shot Timer (so we are
// outside any view transition) replaces this view with RoutePickerView, or
// pops back to the menu if the search was cancelled.
class SearchView extends WatchUi.View {
    enum {
        ST_NEW,        // just pushed; picker not opened yet
        ST_PICKER,     // TextPicker is on top of us
        ST_GOT_TEXT,   // picker returned text; continue to route search
        ST_CANCELLED,  // picker cancelled or empty; go back to the menu
        ST_DONE        // we've moved on
    }

    const SETTLE_MS = 150;

    private var _gps as GpsTracker;
    private var _pick as PickCtx?;
    private var _state as Number = ST_NEW;
    private var _pending as String = "";
    private var _lastText as String = "";
    private var _timer as Timer.Timer? = null;
    private var _mq as Marquee = new Marquee();

    function initialize(gps as GpsTracker, pick as PickCtx?) {
        View.initialize();
        _gps = gps;
        _pick = pick;
    }

    function onShow() as Void {
        _mq.start();
        // Every time we become visible again (first push, or picker closed),
        // decide what to do once the transition has settled.
        schedule();
    }

    function onHide() as Void {
        _mq.stop();
        cancelTimer();
    }

    // --- called by SearchTextDelegate (while the picker is still on screen) ---

    function onTextEntered(text as String) as Void {
        var t = Config.trim(text);
        _lastText = t;
        if (t.length() > 0) {
            _pending = t;
            _state = ST_GOT_TEXT;
        } else {
            _state = ST_CANCELLED;
        }
    }

    function onPickerCancelled() as Void {
        _state = ST_CANCELLED;
    }

    // --- manual fallbacks from SearchViewDelegate ---

    // Tap / select: go now if we have text, otherwise reopen the keyboard.
    function onUserSelect() as Void {
        cancelTimer();
        if (_state == ST_GOT_TEXT) {
            goToRoutes();
        } else {
            openPicker();
        }
    }

    // --- internals ---

    private function schedule() as Void {
        cancelTimer();
        var t = new Timer.Timer();
        t.start(method(:onSettled), SETTLE_MS, false);
        _timer = t;
    }

    private function cancelTimer() as Void {
        var t = _timer;
        if (t != null) {
            t.stop();
        }
        _timer = null;
    }

    function onSettled() as Void {
        _timer = null;
        if (_state == ST_NEW) {
            openPicker();
        } else if (_state == ST_GOT_TEXT) {
            goToRoutes();
        } else if (_state == ST_CANCELLED || _state == ST_PICKER) {
            // ST_PICKER here means the picker closed without calling us back.
            _state = ST_DONE;
            WatchUi.popView(WatchUi.SLIDE_RIGHT);
        }
    }

    private function openPicker() as Void {
        _state = ST_PICKER;
        WatchUi.pushView(
            new WatchUi.TextPicker(_lastText),
            new SearchTextDelegate(self),
            WatchUi.SLIDE_UP
        );
    }

    private function goToRoutes() as Void {
        _state = ST_DONE;
        Recents.add(_pending, _pending);
        var pick = _pick;
        if (pick != null) {
            var sv = new PlaceSaveView(_gps, pick, _pending, _pending);
            WatchUi.switchToView(sv, new PlaceSaveDelegate(sv), WatchUi.SLIDE_LEFT);
            return;
        }
        var rv = new RoutePickerView(_gps, _pending, _pending, "transit");
        // Replace this host view so Back from the results returns to the menu.
        WatchUi.switchToView(rv, new RoutePickerViewDelegate(rv), WatchUi.SLIDE_LEFT);
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        dc.setColor(0x0098D4, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, (h * 30) / 100, Graphics.FONT_SMALL, "Search", Graphics.TEXT_JUSTIFY_CENTER);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        var line = (_state == ST_GOT_TEXT) ? ("Searching " + _pending + "...") : "Postcode or station";
        _mq.drawCentered(dc, 1, (h * 48) / 100, Graphics.FONT_TINY, line);
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, (h * 66) / 100, Graphics.FONT_XTINY, "Tap to type", Graphics.TEXT_JUSTIFY_CENTER);
    }
}

class SearchViewDelegate extends WatchUi.BehaviorDelegate {
    private var _view as SearchView;

    function initialize(view as SearchView) {
        BehaviorDelegate.initialize();
        _view = view;
    }

    function onSelect() as Boolean {
        _view.onUserSelect();
        return true;
    }
}

// Only records the result. Never pushes views (see SearchView).
class SearchTextDelegate extends WatchUi.TextPickerDelegate {
    private var _host as SearchView;

    function initialize(host as SearchView) {
        TextPickerDelegate.initialize();
        _host = host;
    }

    function onTextEntered(text as String, changed as Boolean) as Boolean {
        _host.onTextEntered(text);
        return true;
    }

    function onCancel() as Boolean {
        _host.onPickerCancelled();
        return true;
    }
}
