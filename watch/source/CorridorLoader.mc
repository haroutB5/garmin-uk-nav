import Toybox.Lang;
import Toybox.Math;
import Toybox.System;

// Downloads the street map around a trip's walking legs into a CorridorMap.
// Shared by the journey screen, which starts it while the plan is being read,
// and Navigate, which carries on with whatever is already there: the streets
// are usually on the watch before Start is pressed.
class CorridorLoader {
    enum {
        NONE = 0,     // not asked for, or stopped part way
        LOADING = 1,
        READY = 2,
        FAILED = 3
    }
    const MAX_PAGES = 16;
    const MAX_FAILS = 6;

    var map as CorridorMap = new CorridorMap();
    var state as Number = NONE;
    // Past the streets we hold
    var offMap as Boolean = false;

    private var _tripId as String?;
    private var _leg as Number = 0;
    private var _users as Number = 0;
    private var _listener as Method? = null;
    private var _inFlight as Boolean = false;
    private var _askedMs as Number = 0;
    private var _pages as Number = 0;
    private var _fails as Number = 0;
    private var _retryAt as Number = 0;
    private var _edgeAt as String? = null;
    private var _edgeReqMs as Number = -100000;

    function initialize(tripId as String?) {
        _tripId = tripId;
    }

    // A screen that uses the map is showing. The listener runs after each answer.
    function open(leg as Number, listener as Method?) as Void {
        _users++;
        _listener = listener;
        start(leg);
    }

    function close() as Void {
        if (_users > 0) {
            _users--;
        }
        if (_users == 0) {
            _listener = null;
        }
    }

    private function start(leg as Number) as Void {
        if (_tripId == null || _inFlight || (state == READY && leg >= _leg)) {
            return;
        }
        _leg = leg;
        state = LOADING;
        _pages = 0;
        fetchPage(null);
    }

    // One page of the trip's streets (at == null) or of the streets around `at`.
    private function fetchPage(at as String?) as Void {
        if (_inFlight) {
            return;
        }
        if (!ApiClient.isPhoneConnected()) {
            if (state == LOADING) {
                state = (map.size() > 0) ? NONE : FAILED;
            }
            return;
        }
        _inFlight = true;
        _askedMs = System.getTimer();
        _edgeAt = at;
        Perf.ev(at != null ? "req nav-corridor at" : "req nav-corridor");
        ApiClient.fetchCorridor(_tripId, _leg, at, map.haveParam(), method(:onPage));
    }

    function onPage(code as Number, data as Dictionary or String or Null) as Void {
        Perf.ev("resp nav-corridor " + code);
        _inFlight = false;
        var at = _edgeAt;
        _edgeAt = null;
        if (code == 200 && data instanceof Dictionary) {
            _fails = 0;
            var d = data as Dictionary;
            var added = map.addPage(d);
            _pages++;
            // Stop when nothing new came or the watch is full (else very long
            // walks would drop and refetch the same streets for ever).
            var more = d["more"] == 1 && _pages < MAX_PAGES && added > 0 && !map.isFull();
            if (more && _users > 0) {
                fetchPage(at);
            } else if (more) {
                state = NONE; // nobody is looking: the next screen carries on
            } else if (map.size() > 0) {
                state = READY;
            } else if (at == null) {
                state = FAILED;
            }
        } else {
            // 404: the trip is gone from the server, asking again is no use.
            _fails = (code == 404 && at == null) ? MAX_FAILS : _fails + 1;
            _retryAt = System.getTimer() + (_fails < 3 ? 5000 : 30000);
            if (at == null || map.size() == 0) {
                state = FAILED;
            }
        }
        var cb = _listener;
        if (cb != null) {
            cb.invoke();
        }
    }

    // Streets that came with a new route.
    function adopt(page as Dictionary) as Void {
        var added = map.addPage(page);
        if (map.size() > 0) {
            state = READY;
        }
        if (page["more"] == 1 && added > 0 && !map.isFull()) {
            _pages = 0;
            fetchPage(null);
        }
    }

    // Once a second while walking: retry a failed download, and fetch the streets
    // around the walker when he is past, or about to pass, the edge of the map.
    function follow(now as Number, lat as Double, lon as Double, leg as Number, hold as Boolean) as Void {
        if (_inFlight && NavLogic.answerLost(now - _askedMs, false)) {
            _inFlight = false;
            _edgeAt = null;
            _fails++;
            if (state == LOADING) {
                state = FAILED;
            }
        }
        if ((state == FAILED || state == NONE) && !_inFlight && now >= _retryAt && _fails < MAX_FAILS) {
            _leg = leg;
            state = LOADING;
            _pages = 0;
            fetchPage(null);
            return;
        }
        if (map.size() == 0) {
            offMap = false;
            return;
        }
        var wx = Corridor.worldX(lon);
        var wy = Corridor.worldY(lat);
        offMap = !map.covers(wx, wy);
        var near = offMap || map.nearEdge(wx, wy, NavLogic.EDGE_PX);
        if (near && !_inFlight && !hold && (now - _edgeReqMs) >= NavLogic.EDGE_GAP_MS) {
            _edgeReqMs = now;
            _pages = 0;
            fetchPage(lat.format("%.5f") + "," + lon.format("%.5f"));
        }
    }

    function isLoading() as Boolean {
        return state == LOADING;
    }

    // Fetching the streets around the walker, or standing outside the ones we hold.
    function isUpdating() as Boolean {
        return (_edgeAt != null && _inFlight) || (offMap && map.size() > 0);
    }
}
