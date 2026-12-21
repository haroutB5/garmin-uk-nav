import Toybox.Communications;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Timer;
import Toybox.WatchUi;

// Home and Work: two saved places kept on the server as favourites with the
// fixed ids "home" and "work". They are the first items of the main menu.
module Places {
    const HOME = "home";
    const WORK = "work";

    function title(slot as String) as String {
        return slot.equals(WORK) ? "Work" : "Home";
    }

    // What the menu shows under the item: the saved place name, or a prompt.
    function subtitle(place as Dictionary?, canSearch as Boolean) as String {
        if (place != null && (place as Dictionary)["n"] instanceof String) {
            return (place as Dictionary)["n"] as String;
        }
        return canSearch ? "Tap to set" : "Set in the phone page";
    }

    // Shown until the server has said what is saved: never offer to set a place
    // that may already be there.
    const UNKNOWN = "Not loaded · Tap to retry";

    // "lat,lon" for the route planner, falling back to the saved query.
    function destination(place as Dictionary) as String {
        if (place["lat"] != null && place["lon"] != null) {
            return (place["lat"] as Numeric).toDouble().format("%.5f") + "," + (place["lon"] as Numeric).toDouble().format("%.5f");
        }
        return (place["q"] instanceof String) ? (place["q"] as String) : "";
    }

    // Plan a trip to a saved place, exactly like tapping a favourite.
    function planTo(gps as GpsTracker, place as Dictionary, slot as String) as Void {
        var label = (place["n"] instanceof String) ? (place["n"] as String) : title(slot);
        var rv = new RoutePickerView(gps, destination(place), label, "transit");
        WatchUi.pushView(rv, new RoutePickerViewDelegate(rv), WatchUi.SLIDE_LEFT);
    }
}

// Carried through the search flow when it is picking a Home or Work place
// instead of planning a trip. `depth` is how many views sit above the Home
// screen once the save view has taken the search view's place (so how many
// pops bring the user back to the main menu).
class PickCtx {
    var slot as String;
    var depth as Number;
    var home as HomeView;

    function initialize(slot as String, depth as Number, home as HomeView) {
        self.slot = slot;
        self.depth = depth;
        self.home = home;
    }
}

// Saves (or, with no query, clears) Home or Work on the server, then pops back
// to the Home screen and reopens the main menu with the new place in it.
class PlaceSaveView extends WatchUi.View {
    private var _ctx as PickCtx;
    private var _name as String;
    private var _query as String?;
    private var _gps as GpsTracker;
    private var _started as Boolean = false;
    private var _cancelled as Boolean = false;
    private var _error as String = "";
    private var _mq as Marquee = new Marquee();

    function initialize(gps as GpsTracker, ctx as PickCtx, name as String, query as String?) {
        View.initialize();
        _gps = gps;
        _ctx = ctx;
        _name = name;
        _query = query;
    }

    function onShow() as Void {
        _mq.start();
        if (!_started) {
            _started = true;
            send();
        }
    }

    function onHide() as Void {
        _mq.stop();
    }

    private function send() as Void {
        _error = "";
        var q = _query;
        if (q == null) {
            ApiClient.clearPlace(_ctx.slot, method(:onResult));
        } else {
            ApiClient.savePlace(_ctx.slot, _name, q, _gps.hasFix ? _gps.lat : null, _gps.hasFix ? _gps.lon : null, method(:onResult));
        }
        WatchUi.requestUpdate();
    }

    function onResult(code as Number, data as Dictionary or String or Null) as Void {
        if (code == 200) {
            var place = null;
            if (_query != null && data instanceof Dictionary) {
                place = data as Dictionary;
            }
            _ctx.home.placeChanged(_ctx.slot, place);
            if (_cancelled) {
                return;
            }
            // Back to the Home screen, then the menu again with the new place.
            for (var i = 0; i < _ctx.depth; i++) {
                WatchUi.popView(WatchUi.SLIDE_IMMEDIATE);
            }
            _ctx.home.reopenMenuSoon();
            return;
        }
        if (_cancelled) {
            return;
        }
        _error = (code == 400) ? "Place not found" : ((code == 404) ? "Update the server" : ApiClient.describeError(code));
        WatchUi.requestUpdate();
    }

    // Select retries after an error; Back (see delegate) always leaves.
    function onUserSelect() as Void {
        if (_error.length() > 0) {
            send();
        }
    }

    function onLeave() as Void {
        _cancelled = true;
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        var t = Places.title(_ctx.slot);
        var failed = _error.length() > 0;
        dc.setColor(failed ? 0xF59E0B : 0x0098D4, Graphics.COLOR_TRANSPARENT);
        var head = failed ? "Couldn't save " + t : ((_query == null) ? ("Clearing " + t) : ("Saving " + t));
        dc.drawText(w / 2, (h * 28) / 100, Graphics.FONT_SMALL, head, Graphics.TEXT_JUSTIFY_CENTER);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        if (failed) {
            _mq.drawCentered(dc, 1, (h * 48) / 100, Graphics.FONT_TINY, _error);
            dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(w / 2, (h * 66) / 100, Graphics.FONT_XTINY, "Tap to retry · Back", Graphics.TEXT_JUSTIFY_CENTER);
        } else {
            _mq.drawCentered(dc, 1, (h * 48) / 100, Graphics.FONT_TINY, _name);
        }
    }
}

class PlaceSaveDelegate extends WatchUi.BehaviorDelegate {
    private var _view as PlaceSaveView;

    function initialize(view as PlaceSaveView) {
        BehaviorDelegate.initialize();
        _view = view;
    }

    function onSelect() as Boolean {
        _view.onUserSelect();
        return true;
    }

    function onBack() as Boolean {
        _view.onLeave();
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
        return true;
    }
}

// "Home & Work" in the main menu: Change or Clear each one. Plain Menu2s, so
// they work with touch and with buttons alike.
module PlacesMenu {
    function open(home as HomeView, gps as GpsTracker) as Void {
        var menu = new WatchUi.Menu2({ :title => "Home & Work" });
        menu.addItem(new WatchUi.MenuItem("Home", home.placeText(Places.HOME), Places.HOME, {}));
        menu.addItem(new WatchUi.MenuItem("Work", home.placeText(Places.WORK), Places.WORK, {}));
        WatchUi.pushView(menu, new PlacesMenuDelegate(home, gps), WatchUi.SLIDE_LEFT);
    }
}

class PlacesMenuDelegate extends WatchUi.Menu2InputDelegate {
    private var _home as HomeView;
    private var _gps as GpsTracker;

    function initialize(home as HomeView, gps as GpsTracker) {
        Menu2InputDelegate.initialize();
        _home = home;
        _gps = gps;
    }

    function onSelect(item as WatchUi.MenuItem) as Void {
        var slot = item.getId() as String;
        var place = _home.getPlace(slot);
        if (place == null && !_home.placesKnown()) {
            // Not loaded: back to the main menu's screen and try again.
            WatchUi.popView(WatchUi.SLIDE_IMMEDIATE);
            WatchUi.popView(WatchUi.SLIDE_DOWN);
            _home.refreshAndReopen();
            return;
        }
        var menu = new WatchUi.Menu2({ :title => Places.title(slot) });
        if (SearchFlow.available()) {
            menu.addItem(new WatchUi.MenuItem((place != null) ? "Change" : "Set", "Search for a new place", "change", {}));
        }
        if (place != null) {
            menu.addItem(new WatchUi.MenuItem("Clear", Places.subtitle(place, true), "clear", {}));
        }
        if (place == null && !SearchFlow.available()) {
            return;
        }
        WatchUi.pushView(menu, new PlaceSlotMenuDelegate(_home, _gps, slot), WatchUi.SLIDE_LEFT);
    }
}

class PlaceSlotMenuDelegate extends WatchUi.Menu2InputDelegate {
    private var _home as HomeView;
    private var _gps as GpsTracker;
    private var _slot as String;

    function initialize(home as HomeView, gps as GpsTracker, slot as String) {
        Menu2InputDelegate.initialize();
        _home = home;
        _gps = gps;
        _slot = slot;
    }

    function onSelect(item as WatchUi.MenuItem) as Void {
        var id = item.getId() as String;
        if (id.equals("change")) {
            // main menu, Home & Work, Change/Clear, then the search view
            SearchFlow.start(_gps, new PickCtx(_slot, 4, _home));
        } else if (id.equals("clear")) {
            var ctx = new PickCtx(_slot, 4, _home);
            var sv = new PlaceSaveView(_gps, ctx, Places.title(_slot), null);
            WatchUi.pushView(sv, new PlaceSaveDelegate(sv), WatchUi.SLIDE_LEFT);
        }
    }
}
