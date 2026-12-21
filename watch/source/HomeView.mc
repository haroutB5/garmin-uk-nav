import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Timer;
import Toybox.WatchUi;

class HomeView extends WatchUi.View {
    private var _gps as GpsTracker;
    private var _status as String = "Loading UK Nav...";
    private var _favs as Array<Dictionary> = [] as Array<Dictionary>;
    private var _queued as Dictionary? = null;
    private var _homePlace as Dictionary? = null;
    private var _workPlace as Dictionary? = null;
    private var _reopenTimer as Timer.Timer? = null;
    private var _loaded as Boolean = false;
    private var _menuOpened as Boolean = false;
    private var _visible as Boolean = false;
    private var _needsKey as Boolean = false;
    // The last answer is kept on the watch, so the menu opens at once (and Home
    // and Work are there without a phone) while the server is asked again.
    const CACHE_KEY = "home1";
    private var _known as Boolean = false; // Home/Work came from the server or that copy
    private var _menu as WatchUi.Menu2? = null;
    private var _menuSig as String = "";

    function initialize(gps as GpsTracker) {
        View.initialize();
        _gps = gps;
    }

    function onShow() as Void {
        _visible = true;
        _gps.refresh();
        if (!_loaded) {
            Config.reload();
            loadCache();
            refresh();
            if (_known) {
                openMenuSoon(50);
            }
        }
    }

    function onHide() as Void {
        _visible = false;
    }

    // Called by the app when the Access key / server URL settings change.
    function onSettingsChanged() as Void {
        _menuOpened = false;
        // Possibly another server or key: what we hold may not belong to it.
        _known = false;
        _homePlace = null;
        _workPlace = null;
        _queued = null;
        _favs = [] as Array<Dictionary>;
        loadCache();
        refresh();
    }

    // Re-fetch home data; the menu opens again at once if we hold anything.
    function refreshAndReopen() as Void {
        _menuOpened = false;
        refresh();
        if (_known) {
            openMenuSoon(200);
        }
    }

    // Which server and key the kept copy belongs to (a hash: the key itself is
    // never written to storage).
    private function cacheSource() as Number {
        return (Config.getBaseUrl() + "|" + Config.getApiToken()).hashCode();
    }

    private function loadCache() as Void {
        if (!Config.hasApiToken()) {
            return;
        }
        try {
            var raw = Storage.getValue(CACHE_KEY);
            if (!(raw instanceof Dictionary)) {
                return;
            }
            var d = raw as Dictionary;
            if (d["src"] != cacheSource()) {
                Storage.deleteValue(CACHE_KEY);
                return;
            }
            _homePlace = (d["home"] instanceof Dictionary) ? (d["home"] as Dictionary) : null;
            _workPlace = (d["work"] instanceof Dictionary) ? (d["work"] as Dictionary) : null;
            _favs = (d["favs"] instanceof Array) ? (d["favs"] as Array<Dictionary>) : ([] as Array<Dictionary>);
            _known = true;
        } catch (e) {
            // No copy: the menu waits for the server, as on a first start.
        }
    }

    private function saveCache() as Void {
        if (!_known) {
            return;
        }
        try {
            var d = {} as Dictionary;
            d["src"] = cacheSource();
            d["home"] = _homePlace;
            d["work"] = _workPlace;
            d["favs"] = _favs;
            Storage.setValue(CACHE_KEY, d as Application.Storage.ValueType);
        } catch (e) {
            // Storage full (offline maps): works without the copy.
        }
    }

    function placesKnown() as Boolean {
        return _known;
    }

    // What the menus show under Home and Work.
    function placeText(slot as String) as String {
        var place = getPlace(slot);
        if (place == null && !_known) {
            return Places.UNKNOWN;
        }
        return Places.subtitle(place, SearchFlow.available());
    }

    function refresh() as Void {
        _loaded = false;
        _needsKey = !Config.hasApiToken();
        if (_needsKey) {
            // No key baked in and none in settings: don't hit the API (it would only 401).
            _status = "Set Access key";
            _loaded = true;
            WatchUi.requestUpdate();
            return;
        }
        _status = "Syncing...";
        WatchUi.requestUpdate();
        var lat = _gps.hasFix ? _gps.lat : null;
        var lon = _gps.hasFix ? _gps.lon : null;
        ApiClient.fetchHome(lat, lon, method(:onHomeResponse));
    }

    function onHomeResponse(code as Number, data as Dictionary or String or Null) as Void {
        _loaded = true;
        if (code == 200 && data instanceof Dictionary) {
            var d = data as Dictionary;
            if (d["favs"] instanceof Array) {
                _favs = d["favs"] as Array<Dictionary>;
            } else {
                _favs = [] as Array<Dictionary>;
            }
            _homePlace = (d["home"] instanceof Dictionary) ? (d["home"] as Dictionary) : null;
            _workPlace = (d["work"] instanceof Dictionary) ? (d["work"] as Dictionary) : null;
            if (d["queued"] instanceof Dictionary) {
                _queued = d["queued"] as Dictionary;
            } else {
                _queued = null;
            }
            _known = true;
            _status = "Up to date";
            saveCache();
        } else {
            _status = ApiClient.describeError(code);
        }
        WatchUi.requestUpdate();
        updateMenu();
        // Only open the menu if the home screen is still on top; otherwise the
        // late response would stack a second menu over whatever the user opened.
        if (!_menuOpened && _visible) {
            openMainMenu();
        }
    }

    function getPlace(slot as String) as Dictionary? {
        return slot.equals(Places.WORK) ? _workPlace : _homePlace;
    }

    // A place was saved or cleared (null): keep what the menu shows in step.
    function placeChanged(slot as String, place as Dictionary?) as Void {
        if (slot.equals(Places.WORK)) {
            _workPlace = place;
        } else {
            _homePlace = place;
        }
        saveCache();
        updateMenu();
    }

    // Fresh data while the menu is open: change the texts where they are. A new
    // phone trip or changed favourites need a new menu, which starts with Home
    // in focus again, so a tap already on its way still means Home.
    private function updateMenu() as Void {
        var m = _menu;
        if (m == null) {
            return;
        }
        if (!menuSignature().equals(_menuSig) && WatchUi.getCurrentView()[0] == m) {
            var next = buildMenu();
            var at = next.findItemById("place:home");
            if (at >= 0) {
                next.setFocus(at);
            }
            WatchUi.switchToView(next, new HomeMenuDelegate(self, _gps, _favs), WatchUi.SLIDE_IMMEDIATE);
            return;
        }
        setSubLabel(m, "place:home", placeText(Places.HOME));
        setSubLabel(m, "place:work", placeText(Places.WORK));
        setSubLabel(m, "refresh", _status);
        WatchUi.requestUpdate();
    }

    private function setSubLabel(m as WatchUi.Menu2, id as String, text as String) as Void {
        var at = m.findItemById(id);
        if (at < 0) {
            return;
        }
        var item = m.getItem(at);
        if (item != null) {
            item.setSubLabel(text);
        }
    }

    private function menuSignature() as String {
        var s = (_queued != null) ? ("" + (_queued as Dictionary)["id"]) : "";
        for (var i = 0; i < _favs.size(); i++) {
            s = s + "|" + _favs[i]["n"] + ">" + _favs[i]["q"];
        }
        return s as String;
    }

    // After the save view has popped back to this screen: open the menu again
    // once the transition has settled (never push from inside a pop).
    function reopenMenuSoon() as Void {
        openMenuSoon(200);
    }

    private function openMenuSoon(ms as Number) as Void {
        _menuOpened = false;
        var old = _reopenTimer;
        if (old != null) {
            old.stop();
        }
        var t = new Timer.Timer();
        t.start(method(:onReopenTimer), ms, false);
        _reopenTimer = t;
    }

    function onReopenTimer() as Void {
        _reopenTimer = null;
        if (!_menuOpened && _visible) {
            openMainMenu();
        }
    }

    function openMainMenu() as Void {
        _menuOpened = true;
        WatchUi.pushView(buildMenu(), new HomeMenuDelegate(self, _gps, _favs), WatchUi.SLIDE_UP);
    }

    private function buildMenu() as WatchUi.Menu2 {
        var menu = new WatchUi.Menu2({ :title => new MenuTitle("UK Transit Nav", "v" + Config.appVersion()) });

        if (_needsKey) {
            menu.addItem(new WatchUi.MenuItem("Set Access key", "In Connect IQ phone app", "needkey", {}));
        }

        if (_queued != null) {
            var q = _queued as Dictionary;
            var qTo = (q["to"] != null) ? (q["to"] as String) : "Queued Trip";
            var qSub = "";
            if (q["mins"] != null) {
                qSub = (q["mins"] as Number).toString() + "m";
            }
            if (q["sum"] instanceof String && (q["sum"] as String).length() > 0) {
                qSub = (qSub.length() > 0) ? (qSub + " · " + (q["sum"] as String)) : (q["sum"] as String);
            }
            menu.addItem(new WatchUi.MenuItem("Phone: " + qTo, qSub, "queued:" + (q["id"] as String), {}));
        }

        // Home and Work: always the first two places, just under a queued phone trip.
        if (!_needsKey) {
            menu.addItem(new WatchUi.MenuItem("Home", placeText(Places.HOME), "place:home", {}));
            menu.addItem(new WatchUi.MenuItem("Work", placeText(Places.WORK), "place:work", {}));
        }

        var offTrips = OfflineStore.listTrips();
        if (offTrips.size() > 0) {
            menu.addItem(new WatchUi.MenuItem("Offline Trips", offTrips.size().toString() + " downloaded", "offline", {}));
        }

        for (var i = 0; i < (_needsKey ? 0 : _favs.size()); i++) {
            var f = _favs[i] as Dictionary;
            var name = (f["n"] instanceof String) ? (f["n"] as String) : "Place";
            var sub = (f["q"] instanceof String) ? (f["q"] as String) : "";
            menu.addItem(new WatchUi.MenuItem(name, sub, "fav:" + i.toString(), {}));
        }

        if (!_needsKey) {
            menu.addItem(new WatchUi.MenuItem("Nearby Departures", "Live UK/London stops", "nearby", {}));

            if (SearchFlow.available()) {
                menu.addItem(new WatchUi.MenuItem("Search Place", "Postcode or station", "search", {}));
            }
        }

        if (!_needsKey) {
            menu.addItem(new WatchUi.MenuItem("Home & Work", "Change or clear", "places", {}));
        }

        menu.addItem(new WatchUi.MenuItem("Refresh", _status, "refresh", {}));

        _menu = menu;
        _menuSig = menuSignature();
        return menu;
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        if (_needsKey) {
            drawNeedsKey(dc, w, h);
            return;
        }

        var titleY = (h * 30) / 100;
        dc.setColor(0x0098D4, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, titleY, Graphics.FONT_MEDIUM, "UK Transit Nav", Graphics.TEXT_JUSTIFY_CENTER);
        // Small, dim version just under the title, so it is clear which build is installed.
        dc.setColor(Graphics.COLOR_DK_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, titleY + dc.getFontHeight(Graphics.FONT_MEDIUM) - 4, Graphics.FONT_XTINY, "v" + Config.appVersion(), Graphics.TEXT_JUSTIFY_CENTER);

        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, (h * 50) / 100, Graphics.FONT_SMALL, _status, Graphics.TEXT_JUSTIFY_CENTER);

        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        var hint = (_gps.hasFix ? "GPS ready" : "Waiting for GPS") + (System.getDeviceSettings().isTouchScreen ? " · Tap" : " · Start");
        dc.drawText(w / 2, (h * 70) / 100, Graphics.FONT_XTINY, hint, Graphics.TEXT_JUSTIFY_CENTER);
    }

    private function drawNeedsKey(dc as Graphics.Dc, w as Number, h as Number) as Void {
        dc.setColor(0xF59E0B, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, (h * 18) / 100, Graphics.FONT_SMALL, "Access key needed", Graphics.TEXT_JUSTIFY_CENTER);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(
            w / 2,
            (h * 34) / 100,
            Graphics.FONT_XTINY,
            "Set Access key in\nConnect IQ app:\nUK Transit Nav >\nSettings",
            Graphics.TEXT_JUSTIFY_CENTER
        );
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, (h * 80) / 100, Graphics.FONT_XTINY, "v" + Config.appVersion(), Graphics.TEXT_JUSTIFY_CENTER);
    }
}

class HomeDelegate extends WatchUi.BehaviorDelegate {
    private var _view as HomeView;
    private var _gps as GpsTracker;

    function initialize(view as HomeView, gps as GpsTracker) {
        BehaviorDelegate.initialize();
        _view = view;
        _gps = gps;
    }

    function onSelect() as Boolean {
        _view.openMainMenu();
        return true;
    }

    function onMenu() as Boolean {
        _view.openMainMenu();
        return true;
    }
}

class HomeMenuDelegate extends WatchUi.Menu2InputDelegate {
    private var _home as HomeView;
    private var _gps as GpsTracker;
    private var _favs as Array<Dictionary>;

    function initialize(home as HomeView, gps as GpsTracker, favs as Array<Dictionary>) {
        Menu2InputDelegate.initialize();
        _home = home;
        _gps = gps;
        _favs = favs;
    }

    function onSelect(item as WatchUi.MenuItem) as Void {
        var id = item.getId() as String;
        if (id.equals("refresh") || id.equals("needkey")) {
            WatchUi.popView(WatchUi.SLIDE_DOWN);
            Config.reload();
            _home.refreshAndReopen();
            return;
        }
        if (id.equals("offline")) {
            openOfflineMenu();
            return;
        }
        if (id.equals("nearby")) {
            var nv = new NearbyView(_gps);
            WatchUi.pushView(nv, new NearbyDelegate(nv), WatchUi.SLIDE_LEFT);
            return;
        }
        if (id.equals("search")) {
            // Recents first (if any), then our keyboard or the native TextPicker.
            SearchFlow.start(_gps, null);
            return;
        }
        if (id.equals("places")) {
            PlacesMenu.open(_home, _gps);
            return;
        }
        if (id.find("place:") == 0) {
            var slot = id.substring(6, id.length()) as String;
            var place = _home.getPlace(slot);
            if (place != null) {
                Places.planTo(_gps, place, slot);
            } else if (!_home.placesKnown()) {
                WatchUi.popView(WatchUi.SLIDE_DOWN);
                _home.refreshAndReopen();
            } else if (SearchFlow.available()) {
                // main menu + the search view on top of it
                SearchFlow.start(_gps, new PickCtx(slot, 2, _home));
            }
            return;
        }
        if (id.find("queued:") == 0) {
            var tripId = id.substring(7, id.length());
            // It may have been sent hours ago: ask for today's times.
            var loader = new TripLoaderView(tripId, _gps, true, 0);
            WatchUi.pushView(loader, new TripLoaderDelegate(loader), WatchUi.SLIDE_LEFT);
            return;
        }
        if (id.find("fav:") == 0) {
            var idxStr = id.substring(4, id.length());
            var fi = (idxStr != null) ? idxStr.toNumber() : null;
            if (fi == null || fi < 0 || fi >= _favs.size()) {
                return;
            }
            var f = _favs[fi] as Dictionary;
            var label = (f["n"] instanceof String) ? (f["n"] as String) : "Place";
            var dest = (f["q"] instanceof String) ? (f["q"] as String) : label;
            if (f["lat"] != null && f["lon"] != null) {
                dest = (f["lat"] as Numeric).toDouble().format("%.5f") + "," + (f["lon"] as Numeric).toDouble().format("%.5f");
            }
            var rv = new RoutePickerView(_gps, dest, label, "transit");
            WatchUi.pushView(rv, new RoutePickerViewDelegate(rv), WatchUi.SLIDE_LEFT);
            return;
        }
    }

    private function openOfflineMenu() as Void {
        var trips = OfflineStore.listTrips();
        var menu = new WatchUi.Menu2({ :title => "Offline Trips" });
        for (var i = 0; i < trips.size(); i++) {
            var t = trips[i] as Dictionary;
            var tid = t["id"] as String;
            var title = (t["to"] instanceof String) ? (t["to"] as String) : "Saved Trip";
            var sub = "";
            if (t["mins"] != null) {
                sub = (t["mins"] as Number).toString() + "m";
            }
            if (t["eta"] instanceof String && (t["eta"] as String).length() > 0) {
                sub = sub + " · ETA " + (t["eta"] as String);
            }
            menu.addItem(new WatchUi.MenuItem(title, sub, tid, {}));
        }
        WatchUi.pushView(menu, new OfflineTripsMenuDelegate(_gps), WatchUi.SLIDE_LEFT);
    }
}

class OfflineTripsMenuDelegate extends WatchUi.Menu2InputDelegate {
    private var _gps as GpsTracker;

    function initialize(gps as GpsTracker) {
        Menu2InputDelegate.initialize();
        _gps = gps;
    }

    function onSelect(item as WatchUi.MenuItem) as Void {
        var tid = item.getId() as String;
        var trip = OfflineStore.loadTrip(tid);
        if (trip != null) {
            var jv = new JourneyView(trip, _gps, 0);
            WatchUi.pushView(jv, new JourneyDelegate(jv), WatchUi.SLIDE_LEFT);
        }
    }
}

// Main menu title: the app name with its version small and dim underneath.
class MenuTitle extends WatchUi.Drawable {
    private var _title as String;
    private var _sub as String;

    function initialize(title as String, sub as String) {
        Drawable.initialize({});
        _title = title;
        _sub = sub;
    }

    function draw(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var tf = Graphics.FONT_XTINY;
        var sf = Graphics.FONT_SYSTEM_XTINY;
        var th = dc.getFontHeight(tf);
        var sh = dc.getFontHeight(sf) - 4;
        // The title area (454x151 on Venu 3) runs on under the list, which covers
        // its lower quarter: end the pair at about 74 % of its height.
        var y = (h * 74) / 100 - th - sh;
        if (y < 0) {
            y = 0;
        }
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, y, tf, _title, Graphics.TEXT_JUSTIFY_CENTER);
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, y + th - 4, sf, _sub, Graphics.TEXT_JUSTIFY_CENTER);
    }
}
