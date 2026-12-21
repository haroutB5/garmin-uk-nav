import Toybox.Graphics;
import Toybox.Lang;
import Toybox.WatchUi;

class JourneyView extends WatchUi.View {
    var trip as Dictionary;
    var gps as GpsTracker;
    var legIndex as Number = 0;
    var _startTop as Number = 9999;
    var _startBot as Number = 9999;

    private var _legs as Array<Dictionary> = [] as Array<Dictionary>;
    private var _statusMsg as String = "";
    private var _mq as Marquee = new Marquee();
    private var _visible as Boolean = false;
    // Other routes one Back away
    private var _more as Number;
    // Streets for Navigate, downloaded while the plan is being read
    private var _streets as CorridorLoader;
    private var _nav as NavigateView? = null;

    function initialize(tripData as Dictionary, gpsTracker as GpsTracker, more as Number) {
        View.initialize();
        trip = tripData;
        gps = gpsTracker;
        _more = more;
        _streets = new CorridorLoader((tripData["id"] instanceof String) ? (tripData["id"] as String) : null);
        if (trip["legs"] instanceof Array) {
            _legs = trip["legs"] as Array<Dictionary>;
        }
        syncWaypointForCurrentLeg();
    }

    function onShow() as Void {
        _visible = true;
        _mq.start();
        // Back from Navigate: show the part of the trip it had reached.
        var nav = _nav;
        if (nav != null) {
            _nav = null;
            if (nav.legIndex < _legs.size()) {
                legIndex = nav.legIndex;
            }
        }
        _streets.open(legIndex, null);
        // A fresh position while the plan is read: Start then finds GPS warm.
        gps.refresh();
        syncWaypointForCurrentLeg();
        WatchUi.requestUpdate();
    }

    function onHide() as Void {
        _visible = false;
        _mq.stop();
        _streets.close();
    }

    function nextLeg() as Void {
        if (_legs.size() > 0 && legIndex < _legs.size() - 1) {
            legIndex += 1;
            syncWaypointForCurrentLeg();
            WatchUi.requestUpdate();
        }
    }

    function prevLeg() as Void {
        if (legIndex > 0) {
            legIndex -= 1;
            syncWaypointForCurrentLeg();
            WatchUi.requestUpdate();
        }
    }

    function openMap() as Void {
        var mv = new MapNavView(trip, gps, legIndex);
        WatchUi.pushView(mv, new MapNavDelegate(mv), WatchUi.SLIDE_LEFT);
    }

    function isStartHit(y as Number) as Boolean {
        return y >= _startTop - 10 && y <= _startBot + 10;
    }

    function startNavigate() as Void {
        var nv = new NavigateView(trip, gps, legIndex, _streets);
        _nav = nv;
        WatchUi.pushView(nv, new NavigateDelegate(nv), WatchUi.SLIDE_LEFT);
    }

    function openActionsMenu() as Void {
        var menu = new WatchUi.Menu2({ :title => "Trip Actions" });
        var tid = trip["id"] as String?;
        var saved = (tid != null) && OfflineStore.hasTrip(tid);
        if (_more > 0) {
            menu.addItem(new WatchUi.MenuItem("Other routes", _more + " more to choose from", "others", {}));
        }
        menu.addItem(new WatchUi.MenuItem(saved ? "Re-save Offline" : "Save for Offline", "Itinerary + map tiles", "save", {}));
        menu.addItem(new WatchUi.MenuItem("Start", "Turn-by-turn from this leg", "nav", {}));
        menu.addItem(new WatchUi.MenuItem("Overview", "Trip map pages", "map", {}));
        menu.addItem(new WatchUi.MenuItem("Refresh Live", "Update departures", "refresh", {}));
        if (saved) {
            menu.addItem(new WatchUi.MenuItem("Delete Offline Copy", "Free watch storage", "delete", {}));
        }
        WatchUi.pushView(menu, new JourneyActionsDelegate(self), WatchUi.SLIDE_UP);
    }

    function refreshLive() as Void {
        var tid = trip["id"] as String?;
        if (tid == null) {
            return;
        }
        _statusMsg = "Refreshing...";
        WatchUi.requestUpdate();
        ApiClient.fetchTrip(tid, true, method(:onRefreshResponse));
    }

    function onRefreshResponse(code as Number, data as Dictionary or String or Null) as Void {
        if (!_visible) {
            return; // already navigating with the plan as it was
        }
        if (code == 200 && data instanceof Dictionary) {
            var oldId = trip["id"] as Object?;
            trip = data as Dictionary;
            var id = trip["id"];
            if (id instanceof String && !(id as String).equals(oldId)) {
                // Planned again: another trip, so other streets.
                _streets.close();
                _streets = new CorridorLoader(id as String);
                _streets.open(legIndex, null);
            }
            if (trip["legs"] instanceof Array) {
                _legs = trip["legs"] as Array<Dictionary>;
            }
            if (legIndex >= _legs.size()) {
                legIndex = (_legs.size() > 0) ? (_legs.size() - 1) : 0;
            }
            _statusMsg = "Updated";
            syncWaypointForCurrentLeg();
        } else {
            _statusMsg = ApiClient.describeError(code);
        }
        WatchUi.requestUpdate();
    }

    private function syncWaypointForCurrentLeg() as Void {
        if (_legs.size() == 0) {
            gps.setNextWaypoint("", null, null);
            return;
        }
        var leg = _legs[legIndex] as Dictionary;
        var turns = leg["turns"];
        var ti = nextTurnIndex(leg);
        if (ti >= 0) {
            var first = (turns as Array)[ti] as Array;
            if (first.size() >= 2) {
                gps.setNextWaypoint(
                    "leg_" + legIndex.toString() + "_t" + ti.toString(),
                    (first[0] as Numeric).toDouble(),
                    (first[1] as Numeric).toDouble()
                );
                return;
            }
        }
        gps.setNextWaypoint("", null, null);
    }

    // The first real turn of a walking leg: turn 0 is the departure point
    // (where the walk starts), so "Next" points at turn 1 when there is one.
    private function nextTurnIndex(leg as Dictionary) as Number {
        var turns = leg["turns"];
        if (!(turns instanceof Array) || (turns as Array).size() == 0) {
            return -1;
        }
        return ((turns as Array).size() > 1) ? 1 : 0;
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        if (_legs.size() == 0) {
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(w / 2, h / 2, Graphics.FONT_SMALL, "No legs in trip", Graphics.TEXT_JUSTIFY_CENTER);
            return;
        }

        var leg = _legs[legIndex] as Dictionary;
        var col = GeoMath.parseHexColor(leg["c"] as String?, 0x0098D4);
        var lineName = (leg["ln"] instanceof String) ? (leg["ln"] as String) : "Leg";
        var mins = GeoMath.isNum(leg["mins"] as Object?) ? (leg["mins"] as Numeric).toNumber().toString() + "m" : "";
        var eta = (trip["eta"] instanceof String) ? (trip["eta"] as String) : "";
        var isOffline = (trip["offline"] == true) || !ApiClient.isPhoneConnected();

        // Top step counter & ETA: the longest wording that fits inside the circle
        // at this height (the bezel used to cut "Leg" to "eg").
        var legNo = (legIndex + 1).toString() + "/" + _legs.size().toString();
        var topY = (h * 11) / 100;
        var tops = [("Leg " + legNo) as String] as Array<String>;
        if (eta.length() > 0) {
            tops = ["Leg " + legNo + " · ETA " + eta, "Leg " + legNo + " · " + eta, legNo + " · " + eta] as Array<String>;
        }
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        _mq.drawFirstFitting(dc, 1, topY, Graphics.FONT_XTINY, tops);

        // Coloured line badge pill
        var pillW = (w * 68) / 100;
        var pillH = (h * 13) / 100;
        var pillX = (w - pillW) / 2;
        var pillY = (h * 19) / 100;
        dc.setColor(col, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(pillX, pillY, pillW, pillH, pillH / 2);

        dc.setColor(GeoMath.textOn(col), Graphics.COLOR_TRANSPARENT);
        var badgeText = lineName;
        if (mins.length() > 0) {
            badgeText = badgeText + " · " + mins;
        }
        var badgeFont = Graphics.FONT_SMALL;
        if (dc.getTextWidthInPixels(badgeText, badgeFont) > pillW - pillH) {
            badgeFont = Graphics.FONT_TINY;
        }
        var badgeH = dc.getFontHeight(badgeFont);
        var badgePad = pillH / 2;
        _mq.drawInBox(dc, 2, pillX + badgePad, pillY + (pillH - badgeH) / 2, pillW - 2 * badgePad, badgeFont, badgeText, Graphics.TEXT_JUSTIFY_CENTER, w / 2);

        // Primary instruction / destination stop
        var toStop = (leg["to"] instanceof String) ? (leg["to"] as String) : "";
        var dir = (leg["dir"] instanceof String) ? (leg["dir"] as String) : "";
        var dep = (leg["dep"] instanceof String) ? (leg["dep"] as String) : "";
        var plat = (leg["plat"] instanceof String) ? (leg["plat"] as String) : "";
        var mode = (leg["m"] instanceof String) ? (leg["m"] as String) : "";

        // The middle block flows down from the pill to the Start button. Each line
        // is drawn static in the largest font that fits the circle, wrapping to two
        // lines before it would ever scroll.
        var startTop = (h * 70) / 100;
        var y = pillY + pillH + 6;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        var mainTitle = mode.equals("walk") ? (dir.length() > 0 ? dir : ("Walk to " + toStop)) : ("To: " + toStop);
        y += _mq.drawFit(dc, 3, y, [Graphics.FONT_SMALL, Graphics.FONT_TINY, Graphics.FONT_XTINY] as Array<Graphics.FontType>, mainTitle, 2) + 2;

        // Departure / platform / stops count
        var detail1 = "";
        if (dep.length() > 0) {
            detail1 = "Dep " + dep;
        }
        if (plat.length() > 0) {
            detail1 = (detail1.length() > 0) ? (detail1 + " · " + plat) : plat;
        } else if (GeoMath.isNum(leg["dist"] as Object?)) {
            var dStr = GeoMath.formatDist(leg["dist"] as Numeric);
            detail1 = (detail1.length() > 0) ? (detail1 + " · " + dStr) : dStr;
        }
        dc.setColor(0x22C55E, Graphics.COLOR_TRANSPARENT);
        y += _mq.drawFit(dc, 4, y, [Graphics.FONT_TINY, Graphics.FONT_XTINY] as Array<Graphics.FontType>, detail1, 1);

        // Stops list summary OR next walking turn
        var detail2 = "";
        var stops = leg["stops"];
        var turns = leg["turns"];
        if (stops instanceof Array && (stops as Array).size() > 0) {
            var sArr = stops as Array;
            detail2 = sArr.size().toString() + " stops · get off " + (sArr[sArr.size() - 1] as String);
        } else if (turns instanceof Array && (turns as Array).size() > 0) {
            var tArr = turns as Array;
            var ti = nextTurnIndex(leg);
            var t0 = tArr[ti] as Array;
            if (t0.size() >= 4) {
                var liveDist = gps.getDistanceToTarget();
                // turn[3] is the distance *after* that turn; without live GPS use the
                // preceding turn's distance (which is the leg distance *to* turn `ti`).
                var fallbackM = (ti > 0 && (tArr[ti - 1] as Array).size() >= 4)
                    ? ((tArr[ti - 1] as Array)[3] as Numeric)
                    : (t0[3] as Numeric);
                var dm = (liveDist != null) ? GeoMath.formatDist(liveDist) : GeoMath.formatDist(fallbackM);
                detail2 = dm + " · " + (t0[2] as String);
            }
        } else if (dir.length() > 0) {
            detail2 = dir;
        }
        // What the "!" in the route list is about: he should know before he sets off.
        var warn = trip["disr"];
        var hasWarn = (warn instanceof String) && (warn as String).length() > 0;
        if (hasWarn) {
            detail2 = warn as String;
        }
        dc.setColor(hasWarn ? 0xF59E0B : Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        var xh = dc.getFontHeight(Graphics.FONT_XTINY);
        var lines2 = (y + 2 * xh - 4 <= startTop - 2) ? 2 : 1;
        // A two-line title leaves no room on the smallest screens: never under Start.
        if (y + xh - 4 <= startTop || hasWarn) {
            _mq.drawFit(dc, 5, y, [Graphics.FONT_XTINY] as Array<Graphics.FontType>, detail2, lines2);
        }

        // Main action: Start (tap it or press Select)
        var sW = (w * 46) / 100;
        var sH = (h * 12) / 100;
        _startTop = startTop;
        _startBot = _startTop + sH;
        dc.setColor(0x22C55E, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle((w - sW) / 2, _startTop, sW, sH, sH / 2);
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, _startTop + sH / 2, Graphics.FONT_SMALL, "Start", Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        // Bottom status / hint: the longest wording that fits this low on the circle.
        var footers = _statusMsg.length() > 0
            ? [_statusMsg] as Array<String>
            : (isOffline
                ? ["Offline · Menu: Overview", "Offline · Menu", "Offline"] as Array<String>
                : ((_more > 0)
                    ? [_more + (_more == 1 ? " other route: Back" : " other routes: Back"), "Back: " + _more + " more " + (_more == 1 ? "route" : "routes"), "Back: all routes", "Back: routes"] as Array<String>
                    : ["Menu: Overview · Save", "Menu: Overview", "Menu"] as Array<String>));
        dc.setColor(isOffline ? 0xF59E0B : ((_more > 0) ? 0x22D3EE : 0x94A3B8), Graphics.COLOR_TRANSPARENT);
        _mq.drawFirstFitting(dc, 6, (h * 84) / 100, Graphics.FONT_XTINY, footers);
    }
}

class JourneyDelegate extends WatchUi.BehaviorDelegate {
    private var _view as JourneyView;

    function initialize(view as JourneyView) {
        BehaviorDelegate.initialize();
        _view = view;
    }

    function onNextPage() as Boolean {
        _view.nextLeg();
        return true;
    }

    function onPreviousPage() as Boolean {
        _view.prevLeg();
        return true;
    }

    function onSelect() as Boolean {
        _view.startNavigate();
        return true;
    }

    // A tap on the Start button starts navigating.
    function onTap(evt as WatchUi.ClickEvent) as Boolean {
        var xy = evt.getCoordinates();
        if (_view.isStartHit(xy[1])) {
            _view.startNavigate();
            return true;
        }
        return false;
    }

    function onMenu() as Boolean {
        _view.openActionsMenu();
        return true;
    }
}

class JourneyActionsDelegate extends WatchUi.Menu2InputDelegate {
    private var _journey as JourneyView;

    function initialize(journey as JourneyView) {
        Menu2InputDelegate.initialize();
        _journey = journey;
    }

    function onSelect(item as WatchUi.MenuItem) as Void {
        var id = item.getId() as String;
        WatchUi.popView(WatchUi.SLIDE_DOWN);
        if (id.equals("save")) {
            var dl = new OfflineDownloaderView(_journey.trip);
            WatchUi.pushView(dl, new WatchUi.BehaviorDelegate(), WatchUi.SLIDE_UP);
        } else if (id.equals("others")) {
            WatchUi.popView(WatchUi.SLIDE_RIGHT); // the list opens underneath
        } else if (id.equals("nav")) {
            _journey.startNavigate();
        } else if (id.equals("map")) {
            _journey.openMap();
        } else if (id.equals("refresh")) {
            _journey.refreshLive();
        } else if (id.equals("delete")) {
            var tid = _journey.trip["id"] as String;
            if (tid != null) {
                OfflineStore.deleteTrip(tid);
            }
        }
    }
}
