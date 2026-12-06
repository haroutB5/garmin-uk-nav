import Toybox.Attention;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;
import Toybox.Timer;
import Toybox.WatchUi;

// Full-screen turn-by-turn guidance for a whole trip: walking legs with a
// banner + following map, transit legs with a stop countdown, then arrival.
//
// Battery: continuous GPS (gps.hold) and the 1 s timer exist only while this
// view is visible; both stop in onHide.
class NavigateView extends WatchUi.View {
    // Colours (our own palette: navy banner, cyan route, amber warnings)
    const C_BANNER = 0x0B1324;
    const C_STRIP = 0x0B1324;
    const C_ROUTE = 0x22D3EE;
    const C_ROUTE_CASE = 0x001018;
    const C_ME = 0x3B82F6;
    const C_WARN = 0xF59E0B;
    const C_OK = 0x22C55E;
    const C_DIM = 0x94A3B8;

    const NAV_Z = 17;
    const WALK_MPS = 1.3f;
    const CYCLE_MPS = 4.2f;

    var trip as Dictionary;
    var legIndex as Number = 0;
    private var _gps as GpsTracker;
    private var _legs as Array<Dictionary> = [] as Array<Dictionary>;
    private var _tripId as String? = null;
    private var _navSig as String? = null;

    // Current leg
    private var _isWalk as Boolean = true;
    private var _path as NavPath? = null;
    private var _steps as NavSteps? = null;
    private var _turns as Array = [] as Array;
    private var _legEnd as Array<Double>? = null;
    private var _seg as Number = 0;
    private var _along as Float = 0.0f;
    private var _perp as Float = 0.0f;
    private var _distToTurn as Float = -1.0f;
    private var _offSince as Number = -1;
    private var _frameHdg as Float = 0.0f;
    private var _userHdg as Float = 0.0f;
    // Turn around prompt and "destination close behind" note (0.3.5)
    private var _ta as TurnAround = new TurnAround();
    private var _dh as DestHint = new DestHint();
    private var _sampleFixMs as Number = -1;
    private var _dhDist as Float = 0.0f;
    private var _dhLat as Double = 0.0d;
    private var _dhLon as Double = 0.0d;

    // Transit leg
    private var _stops as Array = [] as Array;
    private var _stopPath as NavPath? = null;
    private var _stopAlong as Array<Float> = [] as Array<Float>;
    private var _stopsLeft as Number = 0;
    private var _stopsByGps as Boolean = false;
    private var _transitAlerted as Number = 0;
    private var _depMin as Number = -1;
    private var _legStartMs as Number = 0;
    private var _arrMin as Number = -1;
    private var _transitArrivedMs as Number = -1;

    // Flow
    private var _arrived as Boolean = false;
    private var _arrivedAt as String = "";
    private var _rerouting as Boolean = false;
    private var _rerouteLeg as Number = -1;
    private var _lastRerouteMs as Number = -100000;
    private var _offMsg as String = "";
    private var _showPreview as Boolean = false;
    private var _flash as String = "";
    private var _flashUntil as Number = 0;

    // Following map tile
    private var _tile as WatchUi.BitmapResource or Graphics.BitmapReference or Null = null;
    private var _tileStatic as Boolean = false;
    private var _tileBbox as Array<Numeric>? = null;
    private var _tileLat as Double = 0.0d;
    private var _tileLon as Double = 0.0d;
    private var _tileHdg as Float = 0.0f;
    private var _pendLat as Double = 0.0d;
    private var _pendLon as Double = 0.0d;
    private var _pendHdg as Float = 0.0f;
    private var _pendLeg as Number = -1;
    private var _tileInFlight as Boolean = false;
    private var _lastTileReqMs as Number = -100000;
    private var _tileRetryAt as Number = 0;
    private var _tileFails as Number = 0;
    private var _forceTile as Boolean = false;
    var tilesLoaded as Number = 0;

    // Corridor street map (vector, held on the watch: no requests while on route)
    var corridor as CorridorMap = new CorridorMap();
    // Street names on the map (0.3.2)
    var labels as StreetLabels = new StreetLabels();
    private var _pathVer as Number = 0;
    private var _labDrawn as Number = 0;
    // The view of the last frame, for placing labels from the timer
    private var _labKey as String = "";
    private var _labX as Double = 0.0d;
    private var _labY as Double = 0.0d;
    private var _labH as Float = 0.0f;
    private var _labView as Boolean = false;
    // Walking layout (0.3.2): full-screen map, guidance chip at the top, a note
    // chip under it, a slim translucent strip at the bottom.
    private var _stripTop as Number = 363;
    private var _chipCy as Number = 60;
    private var _chipH as Number = 50;
    private var _noteCy as Number = 106;
    const COR_NONE = 0;
    const COR_LOADING = 1;
    const COR_READY = 2;
    const COR_FAILED = 3;
    var corState as Number = 0;
    private var _corInFlight as Boolean = false;
    private var _corPages as Number = 0;
    private var _corFails as Number = 0;
    private var _corRetryAt as Number = 0;
    private var _edgeReqMs as Number = -100000;
    private var _edgeFetch as Boolean = false;
    private var _edgeAt as String? = null;
    private var _offCorridor as Boolean = false;

    // Off route without a connection: guide back to the nearest point of the route
    private var _backLat as Double = 0.0d;
    private var _backLon as Double = 0.0d;
    private var _backDist as Float = -1.0f;
    private var _rerouteOffline as Boolean = false;
    private var _wasConnected as Boolean = true;

    // Smooth position: displayed position/heading, animated between 1 Hz fixes
    private var _dispLat as Double = 0.0d;
    private var _dispLon as Double = 0.0d;
    private var _dispHdg as Float = 0.0f;
    private var _dispInit as Boolean = false;
    private var _animating as Boolean = false;
    private var _tick as Number = 0;
    const TICK_MS = 250;
    private var _drawHdg as Float = 0.0f;

    private var _visible as Boolean = false;
    private var _timer as Timer.Timer? = null;
    private var _mq as Marquee = new Marquee();

    // Layout
    private var _w as Number = 454;
    private var _h as Number = 454;
    private var _bannerH as Number = 130;
    private var _bandTop as Number = 130;
    private var _bandBot as Number = 364;
    private var _ax as Number = 227;
    private var _ay as Number = 316;

    // Touch map panning, zoom & full-remaining-journey overview (0.3.6 - 0.3.10):
    // screen-space offset from (_ax, _ay), vector scale, and full-journey fit mode.
    const PAN_TIMEOUT_MS = 15000;
    const BTN_NONE = 0;
    const BTN_FIT = 1;
    const BTN_PLUS = 2;
    const BTN_MINUS = 3;
    private var _panX as Number = 0;
    private var _panY as Number = 0;
    private var _panHdg as Float = 0.0f;
    private var _panLastMs as Number = 0;
    private var _overview as Boolean = false;
    private var _remLegs as Array<Array> = [] as Array<Array>;
    private var _zoomLevels as Array<Float> = [0.35f, 0.6f, 1.0f, 1.5f, 2.0f] as Array<Float>;
    private var _zoomIdx as Number = 2;
    private var _zoomBtnX as Number = 350;
    private var _fitBtnY as Number = 148;
    private var _zoomPlusY as Number = 200;
    private var _zoomMinusY as Number = 252;
    private var _zoomBtnR as Number = 20;

    function initialize(tripData as Dictionary, gps as GpsTracker, startLeg as Number) {
        View.initialize();
        trip = tripData;
        _gps = gps;
        if (trip["legs"] instanceof Array) {
            _legs = trip["legs"] as Array<Dictionary>;
        }
        _tripId = (trip["id"] instanceof String) ? (trip["id"] as String) : null;
        _navSig = (trip["nt"] instanceof String) ? (trip["nt"] as String) : null;
        legIndex = (startLeg >= 0 && startLeg < _legs.size()) ? startLeg : 0;
        enterLeg();
    }

    function onLayout(dc as Graphics.Dc) as Void {
        _w = dc.getWidth();
        _h = dc.getHeight();
        _bannerH = (_h * 36) / 100;
        // The map fills the screen; the chips and the strip float over it.
        _bandTop = 0;
        _bandBot = _h;
        _stripTop = (_h * 77) / 100;
        _chipH = (_h * 11) / 100;
        _chipCy = (_h * 13) / 100 + _chipH / 2 - 4;
        _noteCy = _chipCy + _chipH / 2 + 8 + dc.getFontHeight(Graphics.FONT_XTINY) / 2 + 4;
        _ax = _w / 2;
        _ay = (_h * 65) / 100;
        _zoomBtnR = (_w * 51) / 1000;
        if (_zoomBtnR < 18) { _zoomBtnR = 18; }
        _zoomBtnX = _w - _zoomBtnR - 18;
        _fitBtnY = (_h * 38) / 100;
        _zoomPlusY = _fitBtnY + _zoomBtnR * 2 + 10;
        _zoomMinusY = _zoomPlusY + _zoomBtnR * 2 + 10;
        labels.setup(dc);
        // Labels stay clear of the guidance chip, the note slot, map buttons and the strip.
        var fx = dc.getFontHeight(Graphics.FONT_XTINY) + 8;
        labels.avoid = [
            [_w / 2 - 110, _chipCy - _chipH / 2, _w / 2 + 110, _chipCy + _chipH / 2],
            [_w / 2 - 120, _noteCy - fx / 2, _w / 2 + 120, _noteCy + fx / 2],
            [_zoomBtnX - _zoomBtnR - 6, _fitBtnY - _zoomBtnR - 4, _w, _zoomMinusY + _zoomBtnR + 4],
            [0, _stripTop, _w, _h]
        ] as Array<Array<Number>>;
        labels.meX = _ax;
        labels.meY = _ay;
    }

    function onShow() as Void {
        _visible = true;
        _mq.start();
        // Navigate does its own alerts; silence the journey screen's waypoint buzz.
        _gps.setNextWaypoint("", null, null);
        _gps.setListener(method(:onGps));
        _gps.hold();
        var t = new Timer.Timer();
        t.start(method(:onTick), TICK_MS, true);
        _timer = t;
        _forceTile = true;
        _wasConnected = ApiClient.isPhoneConnected();
        startCorridor();
        update();
        WatchUi.requestUpdate();
    }

    function onHide() as Void {
        _visible = false;
        _mq.stop();
        var t = _timer;
        if (t != null) {
            t.stop();
        }
        _timer = null;
        _gps.setListener(null);
        _gps.release();
        // Free the bitmap while hidden.
        _tile = null;
        _tileStatic = false;
        _panX = 0;
        _panY = 0;
        _panLastMs = 0;
        _overview = false;
        _zoomIdx = 2;
    }

    function onGps() as Void {
        if (_visible) {
            update();
        }
    }

    // 4 Hz: animate the map between fixes while moving; the guidance logic and
    // a plain redraw run once a second. Nothing is redrawn at 4 Hz when still.
    function onTick() as Void {
        if (!_visible) {
            return;
        }
        _tick++;
        var moved = animate();
        var decoding = corridor.decodePending(1, _labX, _labY) > 0;
        if (decoding) {
            moved = true;
        } else if (_tick % 4 == 2 && _isWalk && _labView && !isPanned() && !_overview && labels.stale(_labX, _labY, _labH, _labKey)) {
            // Street names: chosen here, in their own callback, never in a frame.
            var pt0 = System.getTimer();
            labels.place(labelCandidates(), _labX, _labY, _labH, _ax, _ay, _labKey);
            if (Perf.ON) {
                Perf.ev("place ms=" + (System.getTimer() - pt0) + " n=" + labels.size() + " " + labels.txt.toString());
            }
            moved = true;
        }
        if (_tick % 4 == 0) {
            if (isPanned() && System.getTimer() - _panLastMs >= PAN_TIMEOUT_MS) {
                _panX = 0;
                _panY = 0;
                _panLastMs = 0;
            }
            update();
            WatchUi.requestUpdate();
        } else if (moved) {
            WatchUi.requestUpdate();
        }
    }

    // Move the displayed position toward where the walker is now (last fix
    // dead-reckoned by speed and heading, at most 2 s ahead). Returns true if
    // the frame changed enough to redraw.
    private function animate() as Boolean {
        var now = System.getTimer();
        if (!_gps.hasGoodFix(now)) {
            return false;
        }
        var tLat = _gps.lat;
        var tLon = _gps.lon;
        var sp = _gps.speed;
        if (sp > 0.5f && sp < 4.0f) {
            var dt = (now - _gps.lastFixMs) / 1000.0f;
            if (dt > 2.0f) { dt = 2.0f; }
            var dir = _frameHdg * Math.PI / 180.0f;
            var d = sp * dt;
            tLat += (d * Math.cos(dir) / NavLogic.M_PER_DEG_LAT).toDouble();
            tLon += (d * Math.sin(dir) / (NavLogic.M_PER_DEG_LAT * Math.cos(_gps.lat * Math.PI / 180.0d))).toDouble();
        }
        if (!_dispInit) {
            _dispLat = tLat;
            _dispLon = tLon;
            _dispHdg = _frameHdg;
            _dispInit = true;
            return true;
        }
        var nLat = _dispLat + (tLat - _dispLat) * 0.6d;
        var nLon = _dispLon + (tLon - _dispLon) * 0.6d;
        var dh = NavLogic.headingDelta(_dispHdg, _frameHdg);
        var nHdg = _dispHdg + dh * 0.5f;
        if (nHdg < 0.0f) { nHdg += 360.0f; }
        if (nHdg >= 360.0f) { nHdg -= 360.0f; }
        var stepM = GeoMath.haversineMeters(_dispLat, _dispLon, nLat, nLon);
        var changed = stepM > 0.25f || NavLogic.absF(dh) > 1.0f;
        if (stepM > 60.0f) {
            // A jump (new leg, reroute, first fix after a gap): no slide across town.
            nLat = tLat;
            nLon = tLon;
        }
        _dispLat = nLat;
        _dispLon = nLon;
        _dispHdg = nHdg;
        _animating = changed;
        return changed;
    }

    // ------------------------------------------------------------------
    // Leg setup
    // ------------------------------------------------------------------

    private function currentLeg() as Dictionary? {
        if (legIndex < 0 || legIndex >= _legs.size()) {
            return null;
        }
        return _legs[legIndex];
    }

    private function enterLeg() as Void {
        _path = null;
        _steps = null;
        _turns = [] as Array;
        _legEnd = null;
        _seg = 0;
        _along = 0.0f;
        _perp = 0.0f;
        _distToTurn = -1.0f;
        _offSince = -1;
        _offMsg = "";
        // A new leg or a rerouted one: the route ahead may start behind him.
        _ta.reset(true);
        _stopPath = null;
        _stopAlong = [] as Array<Float>;
        _stops = [] as Array;
        _transitAlerted = 0;
        _transitArrivedMs = -1;
        _stopsByGps = false;
        _forceTile = true;
        _tile = null;
        _tileStatic = false;
        _panX = 0;
        _panY = 0;
        _panLastMs = 0;
        _overview = false;
        _zoomIdx = 2;
        _remLegs = buildRemainingLegs();
        _legStartMs = System.getTimer();
        _pathVer++;
        labels.clear();

        var leg = currentLeg();
        if (leg == null) {
            return;
        }
        var m = (leg["m"] instanceof String) ? (leg["m"] as String) : "walk";
        _isWalk = m.equals("walk") || m.equals("cycle");

        var pts = [] as Array<Array<Double>>;
        if (leg["p"] instanceof Array) {
            pts = NavLogic.decodePoly(leg["p"] as Array);
        }
        if (leg["turns"] instanceof Array) {
            _turns = leg["turns"] as Array;
        }

        if (_isWalk) {
            if (pts.size() < 2) {
                pts = turnPoints();
            }
            if (pts.size() == 0) {
                var fallbackPt = adjacentLegPoint();
                if (fallbackPt != null) {
                    pts = [fallbackPt] as Array<Array<Double>>;
                }
            }
            if (pts.size() == 1) {
                // Short hub interchange walk where start == end: keep a zero-length
                // path so arrival detection and guidance don't freeze.
                pts = [pts[0], pts[0]] as Array<Array<Double>>;
            }
            if (pts.size() >= 2) {
                var path = new NavPath(pts);
                _path = path;
                _legEnd = pts[pts.size() - 1];
                var tp = turnPoints();
                if (tp.size() == 0) {
                    tp = [pts[pts.size() - 1]] as Array<Array<Double>>;
                    _turns = [[pts[pts.size() - 1][0], pts[pts.size() - 1][1], "Arrive", 0, "arr", "", legTo()]] as Array;
                }
                _steps = new NavSteps(path, tp);
            }
        } else {
            if (leg["stops"] instanceof Array) {
                _stops = leg["stops"] as Array;
            }
            _depMin = NavLogic.parseHHMM(leg["dep"] as String?);
            _arrMin = NavLogic.parseHHMM(leg["arr"] as String?);
            _stopsLeft = _stops.size();
            setUpStopChain(leg, pts);
        }
    }

    private function adjacentLegPoint() as Array<Double>? {
        if (legIndex + 1 < _legs.size()) {
            var next = _legs[legIndex + 1];
            if (next["p"] instanceof Array) {
                var np = NavLogic.decodePoly(next["p"] as Array);
                if (np.size() > 0) {
                    return np[0];
                }
            }
        }
        if (legIndex > 0) {
            var prev = _legs[legIndex - 1];
            if (prev["p"] instanceof Array) {
                var pp = NavLogic.decodePoly(prev["p"] as Array);
                if (pp.size() > 0) {
                    return pp[pp.size() - 1];
                }
            }
        }
        return null;
    }

    private function turnPoints() as Array<Array<Double>> {
        var out = [] as Array<Array<Double>>;
        for (var i = 0; i < _turns.size(); i++) {
            var t = _turns[i];
            if (t instanceof Array && (t as Array).size() >= 2) {
                var ta = t as Array;
                out.add([(ta[0] as Numeric).toDouble(), (ta[1] as Numeric).toDouble()] as Array<Double>);
            }
        }
        return out;
    }

    // Cached polylines for legs after legIndex, used by Full Remaining Journey overview.
    // Each entry: [color as Number, pts as Array<Array<Double>>].
    private function buildRemainingLegs() as Array<Array> {
        var out = [] as Array<Array>;
        for (var i = legIndex + 1; i < _legs.size(); i++) {
            var l = _legs[i];
            var pts = [] as Array<Array<Double>>;
            if (l["p"] instanceof Array) {
                pts = NavLogic.decodePoly(l["p"] as Array);
            }
            if (pts.size() < 2 && l["turns"] instanceof Array) {
                var ts = l["turns"] as Array;
                for (var k = 0; k < ts.size(); k++) {
                    var t = ts[k];
                    if (t instanceof Array && (t as Array).size() >= 2) {
                        var ta = t as Array;
                        pts.add([(ta[0] as Numeric).toDouble(), (ta[1] as Numeric).toDouble()] as Array<Double>);
                    }
                }
            }
            if (pts.size() < 2 && l["sp"] instanceof Array) {
                pts = NavLogic.decodePoly(l["sp"] as Array);
            }
            if (pts.size() >= 2) {
                // Keep at most ~24 vertices per future leg so overview redraws stay instant.
                var slim = pts;
                if (pts.size() > 24) {
                    slim = [] as Array<Array<Double>>;
                    var step = (pts.size() - 1) / 23.0f;
                    for (var j = 0; j < 23; j++) {
                        slim.add(pts[(j * step).toNumber()]);
                    }
                    slim.add(pts[pts.size() - 1]);
                }
                var m = (l["m"] instanceof String) ? (l["m"] as String) : "";
                var col = (m.equals("walk") || m.equals("cycle"))
                    ? C_ROUTE
                    : GeoMath.parseHexColor(l["c"] as String?, C_ROUTE);
                out.add([col, slim] as Array);
            }
        }
        return out;
    }

    // Boarding point + each stop's coordinates, for counting stops from GPS.
    private function setUpStopChain(leg as Dictionary, legPts as Array<Array<Double>>) as Void {
        if (!(leg["sp"] instanceof Array)) {
            return;
        }
        var sp = NavLogic.decodePoly(leg["sp"] as Array);
        if (sp.size() == 0 || sp.size() != _stops.size()) {
            return; // incomplete: timetable only
        }
        // Prefer the train's own route: TfL stop coordinates can be a station
        // hub centroid hundreds of metres from the platforms, so project each
        // stop onto the line and end the last stop at the line's end.
        if (legPts.size() >= 2) {
            var lp = new NavPath(legPts);
            var hint = 0;
            var prevA = 0.0f;
            for (var k = 0; k < sp.size(); k++) {
                var a = (k == sp.size() - 1) ? lp.total : lp.alongOf(sp[k][0], sp[k][1], hint);
                hint = lp.lastSeg;
                if (a < prevA) { a = prevA; }
                prevA = a;
                _stopAlong.add(a);
            }
            _stopPath = lp;
            return;
        }
        var board = null as Array<Double>?;
        if (legPts.size() > 0) {
            board = legPts[0];
        } else if (legIndex > 0) {
            var prev = _legs[legIndex - 1];
            if (prev["p"] instanceof Array) {
                var pp = NavLogic.decodePoly(prev["p"] as Array);
                if (pp.size() > 0) {
                    board = pp[pp.size() - 1];
                }
            }
        }
        var chain = [] as Array<Array<Double>>;
        if (board != null) {
            chain.add(board);
        }
        for (var i = 0; i < sp.size(); i++) {
            chain.add(sp[i]);
        }
        if (chain.size() < 2) {
            return;
        }
        var path = new NavPath(chain);
        _stopPath = path;
        var offset = (board != null) ? 1 : 0;
        for (var j = 0; j < sp.size(); j++) {
            _stopAlong.add(path.cum[j + offset]);
        }
    }

    private function legTo() as String {
        var leg = currentLeg();
        if (leg != null && leg["to"] instanceof String) {
            return NavLogic.niceName(leg["to"] as String);
        }
        return (trip["to"] instanceof String) ? NavLogic.niceName(trip["to"] as String) : "Destination";
    }

    // ------------------------------------------------------------------
    // Navigation update (GPS callback and 1 s tick)
    // ------------------------------------------------------------------

    function update() as Void {
        if (_arrived) {
            return;
        }
        var now = System.getTimer();
        var fix = _gps.hasGoodFix(now);
        if (_isWalk) {
            updateWalk(now, fix);
        } else {
            updateTransit(now, fix);
        }
    }

    private function updateWalk(now as Number, fix as Boolean) as Void {
        var path = _path;
        var steps = _steps;
        if (path == null || steps == null) {
            return;
        }
        if (!fix) {
            // No position yet: show the streets around the start of the walk
            // (route-up) instead of a black map, then follow once a fix arrives.
            _frameHdg = path.bearingAt(_seg);
            _dispHdg = _frameHdg;
            maybeFetchTile(now, path.lat0, path.lon0);
            return;
        }
        var xy = path.toXY(_gps.lat, _gps.lon);
        _perp = path.project(xy[0], xy[1], _seg);
        _seg = path.lastSeg;
        _along = path.lastAlong;

        // Steps
        var cur = steps.current;
        var dCur = turnDistance(cur);
        var dNext = (cur + 1 < steps.count()) ? turnDistance(cur + 1) : -1.0f;
        if (steps.update(_along, dCur, dNext)) {
            _showPreview = false;
        }
        cur = steps.current;
        _distToTurn = (_perp < 25.0f) ? steps.distanceToCurrent(_along) : turnDistance(cur);

        var lvl = NavLogic.alertFor(_distToTurn, steps.fired, steps.approachLength());
        if (lvl > 0) {
            steps.fired = lvl;
            // Arrival turn has its own (leg) alert below.
            if (!isArriveTurn(cur) || lvl < 3) {
                alert(lvl);
            }
        }

        // End of the walking leg
        var endD = 1.0e9f;
        var end = _legEnd;
        if (end != null) {
            endD = GeoMath.haversineMeters(_gps.lat, _gps.lon, end[0], end[1]);
        }
        // Not in the first seconds of a leg (e.g. still at a station's hub
        // coordinate right after the train), unless the walk is tiny.
        var settled = (now - _legStartMs) > 15000 || path.total < 40.0f;
        if (settled && ((path.total - _along <= NavLogic.ARRIVE_M && _perp < 30.0f) || endD <= NavLogic.ARRIVE_M)) {
            finishLeg();
            return;
        }

        // Turn around / destination behind: once per GPS fix (update() also runs on the 1 s tick).
        var gpsHdg = _gps.headingDeg();
        if (_gps.lastFixMs != _sampleFixMs) {
            _sampleFixMs = _gps.lastFixMs;
            sampleDirection(path, xy, gpsHdg);
        }

        // Heading-up frame: follow the route when on it (steadier than GPS course at walking pace).
        var moving = _gps.speed > 0.6f;
        if (_perp < 25.0f) {
            // On the route: snap to it (GPS course at walking pace is noisy).
            _frameHdg = path.bearingAt(_seg);
            // Walking the wrong way: the arrow shows where he is really heading.
            _userHdg = (_ta.active && moving) ? gpsHdg : _frameHdg;
        } else {
            if (moving) {
                _frameHdg = gpsHdg;
            }
            _userHdg = moving ? gpsHdg : _frameHdg;
        }

        // Off route: only after a clear distance plus a dwell (NavLogic), so GPS
        // jitter never fires a reroute. No connection: "Back to route" to the
        // nearest point of the route, and retry as soon as the phone is back.
        _offSince = NavLogic.offRouteSince(_perp, _gps.accuracyMeters(), _offSince, now);
        var connected = ApiClient.isPhoneConnected();
        if (NavLogic.isOffRoute(_offSince, now)) {
            var back = path.pointAt(_along);
            _backLat = back[0];
            _backLon = back[1];
            _backDist = _perp;
            var wait = _rerouteOffline ? NavLogic.REROUTE_RETRY_MS : NavLogic.REROUTE_GAP_MS;
            if (connected && !_wasConnected) {
                wait = 0; // connection just came back
            }
            if (!_rerouting && (now - _lastRerouteMs) >= wait) {
                startReroute(now);
            }
        } else if (_offSince < 0) {
            _offMsg = "";
            _rerouteOffline = false;
            _backDist = -1.0f;
        }
        _wasConnected = connected;

        checkCorridorEdge(now);
        maybeFetchTile(now, _gps.lat, _gps.lon);
    }

    // One GPS fix: is he walking away from the route ahead (prompt), and is the
    // destination close behind him while the route goes round (note)?
    private function sampleDirection(path as NavPath, xy as Array<Float>, courseDeg as Float) as Void {
        var moving = _gps.speed > NavLogic.TA_MOVING_MPS;
        var aim = path.aimFrom(xy[0], xy[1], _along, NavLogic.TA_LOOKAHEAD_M);
        var decidable = aim[1] >= NavLogic.TA_MIN_AIM_M && (path.total - _along) > NavLogic.TA_END_M;
        var ev = _ta.onFix(xy[0], xy[1], _along, NavLogic.offDeg(courseDeg, aim[0]), moving, decidable);
        if (ev == NavLogic.EV_SHOW) {
            _showPreview = false;
            alert(3);
            Perf.ev("turn around");
        } else if (ev == NavLogic.EV_CLEAR) {
            Perf.ev("turn around clear");
        }

        // Only on the trip's last leg: its end is the destination.
        var end = _legEnd;
        if (end == null || legIndex != _legs.size() - 1) {
            return;
        }
        var straight = GeoMath.haversineMeters(_gps.lat, _gps.lon, end[0], end[1]);
        var brg = NavLogic.bearingDeg(_gps.lat, _gps.lon, end[0], end[1]);
        var left = path.total - _along;
        var dev = _dh.onFix(straight, NavLogic.offDeg(courseDeg, brg), left, moving);
        _dhDist = straight;
        _dhLat = end[0];
        _dhLon = end[1];
        if (dev == NavLogic.EV_SHOW) {
            alert(6);
            Perf.ev("dest behind " + straight.toNumber());
        }
    }

    private function updateTransit(now as Number, fix as Boolean) as Void {
        var n = _stops.size();
        var left = n;
        _stopsByGps = false;

        if (n == 0) {
            // No intermediate stop list: track arrival by timetable instead of treating
            // 0 stops as "already arrived".
            var minsLeft = (_arrMin >= 0) ? NavLogic.minutesBetween(nowSec() / 60, _arrMin) : 1;
            if (minsLeft > 1) {
                left = -1;
            } else if (minsLeft == 1) {
                left = -1;
                if (_transitAlerted < 1) {
                    _transitAlerted = 1;
                    alert(4);
                    flash("Arriving soon", 6000);
                }
            } else {
                left = 0;
            }
        } else {
            var sp = _stopPath;
            if (fix && sp != null && _stopAlong.size() == n) {
                var xy = sp.toXY(_gps.lat, _gps.lon);
                var perp = sp.project(xy[0], xy[1], 0);
                if (perp < 600.0f) {
                    left = NavLogic.stopsLeftByAlong(_stopAlong, sp.lastAlong, 120.0f);
                    _stopsByGps = true;
                }
            }
            if (!_stopsByGps) {
                left = NavLogic.stopsLeftByTimetable(n, _depMin, _arrMin, nowSec());
            }
        }
        _stopsLeft = left;

        if (n > 1 && left == 1 && _transitAlerted < 1) {
            _transitAlerted = 1;
            alert(4);
            flash("Next stop: get off", 6000);
        } else if (left == 0 && _transitAlerted < 2) {
            _transitAlerted = 2;
            _transitArrivedMs = now;
            alert(4);
            flash("Get off now", 8000);
        }

        // Carry on into the next leg once off the train: by GPS near the next
        // walk, or by the clock 2 min after the timetabled arrival. For a final
        // transit leg, wait briefly until stopped or past arrival so "Get off" is seen.
        if (left == 0) {
            var nextReady = false;
            var isLast = legIndex + 1 >= _legs.size();
            if (!isLast && fix && _gps.speed < 3.0f) {
                var next = _legs[legIndex + 1];
                if (next["p"] instanceof Array) {
                    var np = NavLogic.decodePoly(next["p"] as Array);
                    if (np.size() > 0) {
                        var d = GeoMath.haversineMeters(_gps.lat, _gps.lon, np[0][0], np[0][1]);
                        nextReady = d < 150.0f;
                    }
                }
            }
            if (isLast && fix && _gps.speed < 2.0f && _transitArrivedMs >= 0 && (now - _transitArrivedMs) >= 3000) {
                nextReady = true;
            }
            if (!nextReady && _arrMin >= 0) {
                nextReady = NavLogic.minutesBetween(_arrMin, nowSec() / 60) >= 2;
            }
            if (!nextReady && isLast && _arrMin < 0 && _transitArrivedMs >= 0 && (now - _transitArrivedMs) >= 15000) {
                nextReady = true;
            }
            if (nextReady) {
                finishLeg();
            }
        }
    }

    private function turnDistance(i as Number) as Float {
        if (i < 0 || i >= _turns.size()) {
            return -1.0f;
        }
        var t = _turns[i] as Array;
        return GeoMath.haversineMeters(_gps.lat, _gps.lon, (t[0] as Numeric).toDouble(), (t[1] as Numeric).toDouble());
    }

    private function isArriveTurn(i as Number) as Boolean {
        return "arr".equals(turnField(i, 4));
    }

    private function turnField(i as Number, f as Number) as String? {
        if (i < 0 || i >= _turns.size()) {
            return null;
        }
        var t = _turns[i];
        if (!(t instanceof Array) || (t as Array).size() <= f) {
            return null;
        }
        var v = (t as Array)[f];
        return (v instanceof String) ? (v as String) : null;
    }

    private function finishLeg() as Void {
        if (legIndex + 1 < _legs.size()) {
            legIndex += 1;
            enterLeg();
            alert(4);
            var leg = currentLeg();
            if (leg != null) {
                flash(_isWalk ? "Walk to " + legTo() : "Board " + lineName(leg), 5000);
            }
        } else {
            _arrived = true;
            var ct = System.getClockTime();
            _arrivedAt = ct.hour.format("%02d") + ":" + ct.min.format("%02d");
            alert(5);
            _tile = null;
        }
        WatchUi.requestUpdate();
    }

    function isArrived() as Boolean {
        return _arrived;
    }

    // "You've arrived": one tap / press ends the trip and leaves the app, instead of
    // stepping back through Navigate, the journey and the menu. Nothing about the trip
    // is persisted, so the next launch starts at the menu. GPS is released explicitly
    // because System.exit() does not run the app's onStop.
    function exitApp() as Void {
        _gps.setListener(null);
        _gps.release();
        _gps.stop();
        System.exit();
    }

    // Swipe up / down: skip forward or back a leg (e.g. already on the train).
    function manualLeg(delta as Number) as Void {
        var next = legIndex + delta;
        if (_arrived && delta < 0) {
            _arrived = false;
            next = legIndex;
        }
        if (next < 0 || next >= _legs.size()) {
            return;
        }
        legIndex = next;
        enterLeg();
        update();
        WatchUi.requestUpdate();
    }

    function togglePreview() as Void {
        _showPreview = !_showPreview;
        WatchUi.requestUpdate();
    }

    function canPan() as Boolean {
        return _isWalk && !_arrived && _legs.size() > 0;
    }

    function canZoom() as Boolean {
        return canPan() && (corridor.size() > 0 || _tile == null);
    }

    function isPanned() as Boolean {
        return _panX != 0 || _panY != 0;
    }

    function isZoomed() as Boolean {
        return _zoomIdx != 2;
    }

    function isOverview() as Boolean {
        return _overview;
    }

    function isOffCenter() as Boolean {
        return _overview || isPanned() || isZoomed();
    }

    function currentZoom() as Float {
        return _zoomLevels[_zoomIdx];
    }

    function zoomLabel() as String {
        if (_zoomIdx == 0) { return "0.35x"; }
        if (_zoomIdx == 1) { return "0.6x"; }
        if (_zoomIdx == 3) { return "1.5x"; }
        if (_zoomIdx == 4) { return "2x"; }
        return "1x";
    }

    function toggleOverview() as Void {
        if (!canPan()) {
            return;
        }
        if (isOffCenter()) {
            recenter();
            return;
        }
        _overview = true;
        _panX = 0;
        _panY = 0;
        _panLastMs = 0;
        _zoomIdx = 2;
        WatchUi.requestUpdate();
    }

    function zoomBy(delta as Number) as Void {
        if (!canZoom()) {
            return;
        }
        if (_overview) {
            if (delta > 0) {
                _overview = false;
                _zoomIdx = 1;
                _panX = 0;
                _panY = 0;
                _panLastMs = 0;
                WatchUi.requestUpdate();
            }
            return;
        }
        var next = _zoomIdx + delta;
        if (next < 0) { next = 0; }
        if (next >= _zoomLevels.size()) { next = _zoomLevels.size() - 1; }
        if (next == _zoomIdx) {
            return;
        }
        var oldScale = _zoomLevels[_zoomIdx];
        var newScale = _zoomLevels[next];
        var ratio = newScale / oldScale;
        _panX = (_panX * ratio).toNumber();
        _panY = (_panY * ratio).toNumber();
        _zoomIdx = next;
        if (isPanned()) {
            _panLastMs = System.getTimer();
        }
        if (_zoomIdx == 2 && !isPanned()) {
            flash("Zoom 1x", 1000);
        }
        WatchUi.requestUpdate();
    }

    function hitMapButton(coords as Array<Number>) as Number {
        if (!canPan() || !System.getDeviceSettings().isTouchScreen) {
            return BTN_NONE;
        }
        var tx = coords[0];
        var ty = coords[1];
        // Generous touch strip along the right rim so thumb taps always register.
        if (tx < _zoomBtnX - _zoomBtnR - 18) {
            return BTN_NONE;
        }
        var maxDy = _zoomBtnR + 12;
        var bestBtn = BTN_NONE;
        var bestDy = maxDy + 1;

        var dFit = (ty - _fitBtnY).abs();
        if (dFit <= maxDy && dFit < bestDy) {
            bestDy = dFit;
            bestBtn = BTN_FIT;
        }
        if (canZoom()) {
            var dPlus = (ty - _zoomPlusY).abs();
            if (dPlus <= maxDy && dPlus < bestDy) {
                bestDy = dPlus;
                bestBtn = BTN_PLUS;
            }
            var dMinus = (ty - _zoomMinusY).abs();
            if (dMinus <= maxDy && dMinus < bestDy) {
                bestDy = dMinus;
                bestBtn = BTN_MINUS;
            }
        }
        return bestBtn;
    }

    function isOnZoomButton(coords as Array<Number>) as Boolean {
        return hitMapButton(coords) != BTN_NONE;
    }

    function handleMapTap(coords as Array<Number>) as Boolean {
        var btn = hitMapButton(coords);
        if (btn == BTN_FIT) {
            toggleOverview();
            return true;
        }
        if (btn == BTN_PLUS) {
            zoomBy(1);
            return true;
        }
        if (btn == BTN_MINUS) {
            zoomBy(-1);
            return true;
        }
        return false;
    }

    function panBy(dx as Number, dy as Number) as Void {
        if (!canPan()) {
            return;
        }
        if (_overview) {
            _overview = false;
            _zoomIdx = 1;
            _panHdg = 0.0f;
        } else if (!isPanned()) {
            _panHdg = _drawHdg;
        }
        var nx = _panX + dx;
        var ny = _panY + dy;
        var lim = _w * 2;
        if (nx > lim) { nx = lim; }
        if (nx < -lim) { nx = -lim; }
        if (ny > lim) { ny = lim; }
        if (ny < -lim) { ny = -lim; }
        _panX = nx;
        _panY = ny;
        _panLastMs = System.getTimer();
        WatchUi.requestUpdate();
    }

    function recenter() as Void {
        if (!isOffCenter()) {
            return;
        }
        _overview = false;
        _panX = 0;
        _panY = 0;
        _panLastMs = 0;
        _zoomIdx = 2;
        flash("Centered", 900);
        WatchUi.requestUpdate();
    }

    private function flash(text as String, ms as Number) as Void {
        _flash = text;
        _flashUntil = System.getTimer() + ms;
    }

    private function nowSec() as Number {
        var ct = System.getClockTime();
        return ct.hour * 3600 + ct.min * 60 + ct.sec;
    }

    // ------------------------------------------------------------------
    // Alerts
    // ------------------------------------------------------------------

    // 1: ~100 m, 2: ~25 m, 3: at the turn (and "Turn around"), 4: strong (stop / leg change),
    // 5: arrival, 6: one soft tap and no tone (information: destination close behind)
    private function alert(kind as Number) as Void {
        if (kind == 6) {
            if (Attention has :vibrate) {
                Attention.vibrate([new Attention.VibeProfile(40, 120)] as Array<Attention.VibeProfile>);
            }
            return;
        }
        var vibes = [new Attention.VibeProfile(60, 150)] as Array<Attention.VibeProfile>;
        var tone = Attention.TONE_ALERT_LO;
        if (kind == 2) {
            vibes = [new Attention.VibeProfile(80, 180), new Attention.VibeProfile(0, 120), new Attention.VibeProfile(80, 180)] as Array<Attention.VibeProfile>;
            tone = Attention.TONE_ALERT_HI;
        } else if (kind == 3) {
            vibes = [new Attention.VibeProfile(100, 450)] as Array<Attention.VibeProfile>;
            tone = Attention.TONE_LOUD_BEEP;
        } else if (kind == 4) {
            vibes = [
                new Attention.VibeProfile(100, 400), new Attention.VibeProfile(0, 150),
                new Attention.VibeProfile(100, 400), new Attention.VibeProfile(0, 150),
                new Attention.VibeProfile(100, 400)
            ] as Array<Attention.VibeProfile>;
            tone = Attention.TONE_INTERVAL_ALERT;
        } else if (kind == 5) {
            vibes = [new Attention.VibeProfile(100, 300), new Attention.VibeProfile(0, 100), new Attention.VibeProfile(100, 600)] as Array<Attention.VibeProfile>;
            tone = Attention.TONE_SUCCESS;
        }
        if (Attention has :vibrate) {
            Attention.vibrate(vibes);
        }
        if (Attention has :playTone) {
            try {
                Attention.playTone(tone);
            } catch (e) {
            }
        }
        if (Attention has :backlight) {
            try {
                Attention.backlight(true);
            } catch (e2) {
                // BacklightOnTooLongException: the screen is on anyway.
            }
        }
    }

    // ------------------------------------------------------------------
    // Reroute
    // ------------------------------------------------------------------

    private function startReroute(now as Number) as Void {
        var end = _legEnd;
        var leg = currentLeg();
        if (end == null || leg == null) {
            return;
        }
        if (!ApiClient.isPhoneConnected()) {
            _rerouteOffline = true;
            _lastRerouteMs = now;
            return;
        }
        var mode = (leg["m"] instanceof String && (leg["m"] as String).equals("cycle")) ? "cycle" : "walk";
        _rerouting = true;
        _rerouteLeg = legIndex;
        _lastRerouteMs = now;
        Perf.ev("req reroute");
        ApiClient.reroute(_gps.lat, _gps.lon, end[0], end[1], _tripId, legIndex, mode, legTo(), corridor.haveParam(), method(:onReroute));
        WatchUi.requestUpdate();
    }

    function onReroute(code as Number, data as Dictionary or String or Null) as Void {
        Perf.ev("resp reroute " + code);
        var reqLeg = _rerouteLeg;
        _rerouting = false;
        _rerouteLeg = -1;
        _lastRerouteMs = System.getTimer();
        // Discard stale response if the view closed or the user already moved to another leg.
        if (!_visible || reqLeg != legIndex) {
            return;
        }
        var leg = currentLeg();
        if (code == 200 && data instanceof Dictionary && leg != null && _isWalk) {
            var d = data as Dictionary;
            _rerouteOffline = false;
            // The new route's streets came with it: the map is right at once.
            var cor = d["cor"];
            if (cor instanceof Dictionary) {
                var added = corridor.addPage(cor as Dictionary);
                if (corridor.size() > 0 && corState != COR_READY) {
                    corState = COR_READY;
                }
                if ((cor as Dictionary)["more"] == 1 && added > 0 && !corridor.isFull()) {
                    fetchCorridorPage(null);
                }
            }
            if (d["turns"] instanceof Array && d["p"] instanceof Array) {
                leg["turns"] = d["turns"];
                leg["p"] = d["p"];
                if (d["dist"] != null) { leg["dist"] = d["dist"]; }
                if (d["mins"] != null) { leg["mins"] = d["mins"]; }
                if (d["arr"] instanceof String) { leg["arr"] = d["arr"]; }
                enterLeg();
                flash("New route", 3000);
                alert(1);
                update();
            }
        } else if (code < 0 || code == 404 || code >= 500) {
            // No connection (or no server): guide back to the route, retry later.
            _rerouteOffline = true;
        } else {
            _offMsg = "Off route";
        }
        WatchUi.requestUpdate();
    }

    // ------------------------------------------------------------------
    // Corridor street map
    // ------------------------------------------------------------------

    private function startCorridor() as Void {
        if (corState == COR_READY || _corInFlight || _tripId == null) {
            return;
        }
        corState = COR_LOADING;
        _corPages = 0;
        fetchCorridorPage(null);
    }

    // One page of the trip corridor (at == null) or of the cells around `at`.
    private function fetchCorridorPage(at as String?) as Void {
        if (_corInFlight || !ApiClient.isPhoneConnected()) {
            if (corridor.size() == 0 && corState == COR_LOADING) {
                corState = COR_FAILED;
            }
            return;
        }
        _corInFlight = true;
        _edgeFetch = at != null;
        _edgeAt = at;
        Perf.ev(at != null ? "req nav-corridor at" : "req nav-corridor");
        ApiClient.fetchCorridor(_tripId, legIndex, at, corridor.haveParam(), method(:onCorridor));
    }

    function onCorridor(code as Number, data as Dictionary or String or Null) as Void {
        Perf.ev("resp nav-corridor " + code);
        _corInFlight = false;
        var wasEdge = _edgeFetch;
        var edgeAt = _edgeAt;
        _edgeFetch = false;
        _edgeAt = null;
        if (code == 200 && data instanceof Dictionary) {
            _corFails = 0;
            var d = data as Dictionary;
            var added = corridor.addPage(d);
            _corPages++;
            // Stop paging when hidden, no new cells arrived, or the watch cache is full
            // (prevents an eviction/refetch loop on very long walks).
            if (_visible && d["more"] == 1 && _corPages < 16 && added > 0 && !corridor.isFull()) {
                fetchCorridorPage(wasEdge ? edgeAt : null);
            } else if (corridor.size() > 0) {
                corState = COR_READY;
                // The corridor replaces the raster tiles.
                if (!_tileStatic) {
                    _tile = null;
                }
            } else if (!wasEdge) {
                corState = COR_FAILED;
            }
        } else {
            if (code == 404 && !wasEdge) {
                // Expired/offline trip won't appear on the server: fall back immediately without retrying.
                _corFails = 6;
            } else {
                _corFails++;
            }
            _corRetryAt = System.getTimer() + (_corFails < 3 ? 5000 : 30000);
            if (corridor.size() == 0) {
                corState = COR_FAILED; // raster tiles until a retry works
            }
        }
        WatchUi.requestUpdate();
    }

    // Past (or about to pass) the edge of the held streets: fetch the cells
    // around the walker. Rare by design; the route line and arrow carry on
    // over whatever is held meanwhile, with an "Updating map" note.
    private function checkCorridorEdge(now as Number) as Void {
        if (corState == COR_FAILED && !_corInFlight && now >= _corRetryAt && _corFails < 6) {
            corState = COR_LOADING;
            _corPages = 0;
            fetchCorridorPage(null);
            return;
        }
        if (corridor.size() == 0) {
            _offCorridor = false;
            return;
        }
        var wx = Corridor.worldX(_gps.lon);
        var wy = Corridor.worldY(_gps.lat);
        _offCorridor = !corridor.covers(wx, wy);
        var near = _offCorridor || corridor.nearEdge(wx, wy, NavLogic.EDGE_PX);
        if (near && !_corInFlight && !_rerouting && (now - _edgeReqMs) >= NavLogic.EDGE_GAP_MS) {
            _edgeReqMs = now;
            fetchCorridorPage(_gps.lat.format("%.5f") + "," + _gps.lon.format("%.5f"));
        }
    }

    // The small note over the map while streets are being fetched.
    function mapNote() as String? {
        if (_rerouting || (_edgeFetch && _corInFlight) || (_offCorridor && corridor.size() > 0)) {
            return "Updating map";
        }
        if (corState == COR_LOADING && corridor.size() == 0) {
            return "Loading map";
        }
        return null;
    }

    // ------------------------------------------------------------------
    // Following map tiles
    // ------------------------------------------------------------------

    // cLat/cLon: the map centre (the position, or the walk's start before a fix).
    // Fallback only: used when the corridor could not be downloaded, refreshed
    // by distance (never by heading).
    private function maybeFetchTile(now as Number, cLat as Double, cLon as Double) as Void {
        if (!_isWalk || !_visible || _tileInFlight || now < _tileRetryAt) {
            return;
        }
        if (corridor.size() > 0 || corState == COR_LOADING || corState == COR_NONE) {
            return;
        }
        if (!ApiClient.isPhoneConnected()) {
            useStaticTile();
            return;
        }
        var live = _tile != null && !_tileStatic;
        var moved = live ? GeoMath.haversineMeters(_tileLat, _tileLon, cLat, cLon) : 0.0f;
        var turned = 0.0f; // 0.3.2: a heading change never fetches a map
        var since = now - _lastTileReqMs;
        var want = NavLogic.needNewTile(live, moved, turned, since, _tileInFlight);
        if (_forceTile && since >= 3000) {
            want = true;
        }
        if (!want) {
            return;
        }
        _forceTile = false;
        _tileInFlight = true;
        _lastTileReqMs = now;
        // Round the heading so small wobbles reuse server-side work.
        var hdg = (Math.round(_frameHdg / 5.0f) * 5.0f).toFloat();
        _pendLat = cLat;
        _pendLon = cLon;
        _pendHdg = hdg;
        _pendLeg = legIndex;
        var bandH = _bandBot - _bandTop;
        var params = {
            "lat" => _pendLat.format("%.5f"),
            "lon" => _pendLon.format("%.5f"),
            "hdg" => hdg.toNumber().toString(),
            "z" => NAV_Z.toString(),
            "w" => _w.toString(),
            "h" => bandH.toString(),
            "ay" => (_ay - _bandTop).toString(),
            "sw" => _w.toString(),
            "top" => _bandTop.toString(),
            "leg" => legIndex.toString()
        };
        Perf.ev("req nav-tile");
        ApiClient.fetchNavTile(params, _tripId, _navSig, _w, bandH, method(:onTile));
    }

    function onTile(code as Number, data as WatchUi.BitmapResource or Graphics.BitmapReference or Null) as Void {
        Perf.ev("resp nav-tile " + code);
        _tileInFlight = false;
        if (code == 200 && data != null) {
            _tileFails = 0;
            if (_visible && _pendLeg == legIndex && _isWalk) {
                _tile = data;
                _tileStatic = false;
                _tileLat = _pendLat;
                _tileLon = _pendLon;
                _tileHdg = _pendHdg;
                tilesLoaded++;
            }
        } else {
            // Failed (HTTP error, timeout or an image the watch couldn't decode).
            // Retry soon once; from the second failure the map is "offline": drop
            // the stale heading-up tile so the route and arrow keep turning with
            // the walker, drawn natively (over the saved trip map if there is one).
            _tileFails++;
            _tileRetryAt = System.getTimer() + NavLogic.tileRetryMs(_tileFails);
            if (NavLogic.mapOffline(_tileFails) && _tile != null && !_tileStatic) {
                _tile = null;
            }
            if (_tile == null) {
                useStaticTile();
            }
        }
        WatchUi.requestUpdate();
    }

    // Offline: the north-up map saved with the trip for this leg, if any.
    private function useStaticTile() as Void {
        if (_tile != null || _tripId == null) {
            return;
        }
        var tiles = trip["tiles"];
        if (!(tiles instanceof Array)) {
            return;
        }
        var arr = tiles as Array;
        for (var i = 0; i < arr.size(); i++) {
            var t = arr[i];
            if (!(t instanceof Dictionary)) {
                continue;
            }
            var td = t as Dictionary;
            if (td["leg"] == legIndex && td["bbox"] instanceof Array && td["id"] instanceof String) {
                var bmp = OfflineStore.loadTileBitmap(_tripId as String, td["id"] as String);
                if (bmp != null) {
                    _tile = bmp;
                    _tileStatic = true;
                    _tileBbox = td["bbox"] as Array<Numeric>;
                }
                return;
            }
        }
    }

    // ------------------------------------------------------------------
    // Drawing
    // ------------------------------------------------------------------

    function onUpdate(dc as Graphics.Dc) as Void {
        var perfT0 = System.getTimer();
        onUpdateInner(dc);
        if (Perf.ON) {
            Perf.frame(perfT0, NavLogic.absF(NavLogic.headingDelta(_drawHdg, _frameHdg)).toNumber(),
                (_isWalk ? "walk" : "transit") + " tile=" + (_tile == null ? "none" : (_tileStatic ? "static" : "live")) +
                " cor=" + corridor.size() + " lab=" + _labDrawn);
        }
    }

    private function onUpdateInner(dc as Graphics.Dc) as Void {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        if (_legs.size() == 0) {
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(_w / 2, _h / 2, Graphics.FONT_SMALL, "No route", Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
            return;
        }
        if (_arrived) {
            drawArrival(dc);
            return;
        }
        var hasFlash = _flash.length() > 0 && System.getTimer() < _flashUntil;
        if (_isWalk) {
            drawWalkMap(dc);
            drawZoomControls(dc);
            drawWalkBanner(dc);
            // Draw flash pill before drawBottomStrip: drawBottomStrip uses dc.setFill()
            // for translucency, which takes precedence over dc.setColor() on subsequent fills.
            if (hasFlash) {
                drawPill(dc, 7, _w / 2, _noteCy, _flash, Graphics.COLOR_WHITE, 0x1E293B);
            }
            drawBottomStrip(dc);
        } else {
            drawTransit(dc);
            if (hasFlash) {
                drawPill(dc, 7, _w / 2, (_h * 80) / 100, _flash, Graphics.COLOR_WHITE, 0x1E293B);
            }
        }
    }

    // Metres per screen pixel for the frame in use.
    private function framePixelScale(lat as Double) as Float {
        var mpp = (156543.03392d * Math.cos(lat * Math.PI / 180.0d) / Math.pow(2, NAV_Z)).toFloat();
        if (_tileStatic && _tileBbox != null) {
            var bb = _tileBbox as Array<Numeric>;
            var lonSpan = (bb[3] as Numeric).toFloat() - (bb[1] as Numeric).toFloat();
            mpp = (lonSpan * NavLogic.M_PER_DEG_LAT * Math.cos(lat * Math.PI / 180.0d) / _w).toFloat();
        }
        return mpp;
    }

    // Position on screen of (lat, lon) with (cLat, cLon) anchored at (ax, ay), heading `hdg` up.
    private function toScreenAt(lat as Double, lon as Double, cLat as Double, cLon as Double, hdg as Float, mpp as Float, ax as Number, ay as Number) as Array<Number> {
        var kx = (NavLogic.M_PER_DEG_LAT * Math.cos(cLat * Math.PI / 180.0d)).toFloat();
        var e = ((lon - cLon) * kx).toFloat();
        var n = ((lat - cLat) * NavLogic.M_PER_DEG_LAT).toFloat();
        var r = hdg * Math.PI / 180.0f;
        var c = Math.cos(r).toFloat();
        var s = Math.sin(r).toFloat();
        var x = (e * c - n * s) / mpp;
        var y = -(e * s + n * c) / mpp;
        return [ax + x.toNumber(), ay + y.toNumber()] as Array<Number>;
    }

    // Position on screen of (lat, lon) with the walker at (_ax + _panX, _ay + _panY), heading `hdg` up.
    private function toScreen(lat as Double, lon as Double, cLat as Double, cLon as Double, hdg as Float, mpp as Float) as Array<Number> {
        return toScreenAt(lat, lon, cLat, cLon, hdg, mpp, _ax + _panX, _ay + _panY);
    }

    private function drawWalkMap(dc as Graphics.Dc) as Void {
        var now = System.getTimer();
        var fix = _gps.hasGoodFix(now);
        var cLat = _gps.lat;
        var cLon = _gps.lon;
        var path = _path;
        if (fix && _dispInit) {
            // The animated position (smooth between 1 Hz fixes).
            cLat = _dispLat;
            cLon = _dispLon;
        }
        if (!fix && path != null) {
            // No position yet: show the route from its start.
            cLat = path.lat0;
            cLon = path.lon0;
        }
        if (_overview) {
            drawOverviewMap(dc, fix, cLat, cLon, path);
            return;
        }
        var hdg = _dispInit ? _dispHdg : _frameHdg;
        if (!fix) {
            hdg = _frameHdg;
        }
        var vector = corridor.size() > 0;
        if (!vector && _tile != null) {
            hdg = _tileStatic ? 0.0f : _tileHdg;
        }
        var panned = isPanned();
        if (panned && (vector || !_tileStatic)) {
            hdg = _panHdg;
        }
        _drawHdg = hdg;
        var zoom = (vector || _tile == null) ? currentZoom() : 1.0f;
        var mpp = framePixelScale(cLat) / zoom;
        var ax = _ax + _panX;
        var ay = _ay + _panY;


        // Base map: the corridor streets (vector, rotated every frame), else a raster tile
        var tile = vector ? null : _tile;
        if (vector) {
            // Cull to the visible circle (plus the width of a road)
            var vr = (_w < _h ? _w : _h) / 2;
            corridor.draw(dc, Corridor.worldX(cLon), Corridor.worldY(cLat), hdg, ax, ay, _w / 2, _h / 2, vr + 6, zoom);
        } else if (tile != null) {
            if (_tileStatic) {
                var bb = _tileBbox as Array<Numeric>;
                var pt = GeoMath.projectToTile(cLat, cLon, bb, _w, _h);
                dc.drawBitmap(ax - pt[0], ay - pt[1], tile);
            } else {
                var anchor = toScreen(_tileLat, _tileLon, cLat, cLon, hdg, mpp);
                dc.drawBitmap(anchor[0] - _w / 2, anchor[1] - (_ay - _bandTop), tile);
            }
        }

        // Route ahead, drawn natively so it moves smoothly between tiles
        if (path != null && path.size() >= 2) {
            var kx = path.kx;
            var startI = (_seg > 0) ? _seg : 0;
            var pts = [] as Array<Array<Number>>;
            if (fix && _perp < 25.0f) {
                // Start at the walker's point on the route.
                pts.add([ax, ay] as Array<Number>);
                startI = _seg + 1;
            }
            for (var i = startI; i < path.size(); i++) {
                var lat = path.lat0 + (path.ys[i] / NavLogic.M_PER_DEG_LAT).toDouble();
                var lon = path.lon0 + (path.xs[i] / kx).toDouble();
                pts.add(toScreen(lat, lon, cLat, cLon, hdg, mpp));
            }
            for (var pass = 0; pass < 2; pass++) {
                dc.setPenWidth(pass == 0 ? 13 : 8);
                dc.setColor(pass == 0 ? C_ROUTE_CASE : C_ROUTE, Graphics.COLOR_TRANSPARENT);
                for (var j = 1; j < pts.size(); j++) {
                    var a0 = pts[j - 1];
                    var q = pts[j];
                    dc.drawLine(a0[0], a0[1], q[0], q[1]);
                }
            }
            dc.setPenWidth(1);

            // Next turn marker
            var steps = _steps;
            if (steps != null && steps.current < _turns.size()) {
                var t = _turns[steps.current] as Array;
                var tp = toScreen((t[0] as Numeric).toDouble(), (t[1] as Numeric).toDouble(), cLat, cLon, hdg, mpp);
                dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
                dc.fillCircle(tp[0], tp[1], 7);
                dc.setColor(C_ROUTE_CASE, Graphics.COLOR_TRANSPARENT);
                dc.fillCircle(tp[0], tp[1], 3);
            }
        }

        // Off route without a connection: dashed line back to the route
        if (fix && _rerouteOffline && _backDist > 0.0f) {
            var bp = toScreen(_backLat, _backLon, cLat, cLon, hdg, mpp);
            dc.setColor(C_WARN, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(4);
            var dxl = bp[0] - ax;
            var dyl = bp[1] - ay;
            var len = Math.sqrt(dxl * dxl + dyl * dyl).toFloat();
            var dashes = (len / 14.0f).toNumber();
            for (var q2 = 0; q2 < dashes; q2 += 2) {
                var f0 = q2 / dashes.toFloat();
                var f1 = (q2 + 1) / dashes.toFloat();
                dc.drawLine(ax + (dxl * f0).toNumber(), ay + (dyl * f0).toNumber(), ax + (dxl * f1).toNumber(), ay + (dyl * f1).toNumber());
            }
            dc.fillCircle(bp[0], bp[1], 6);
            dc.setPenWidth(1);
        }

        // Street names (placed only when the view moved or turned enough; skipped on
        // static overview/leg fallback tiles whose zoom differs from z17).
        var cwx = Corridor.worldX(cLon);
        var cwy = Corridor.worldY(cLat);
        var steps2 = _steps;
        if (_tileStatic && !vector) {
            _labView = false;
            _labDrawn = 0;
        } else {
            _labKey = legIndex.toString() + "/" + _pathVer + "/" + ((steps2 != null) ? steps2.current : -1) + "/" + corridor.names.size() + "/" + corridor.decoded;
            _labX = cwx;
            _labY = cwy;
            _labH = hdg;
            _labView = true;
            labels.measure(dc);
            _labDrawn = labels.draw(dc, cwx, cwy, hdg, ax, ay, zoom);
        }

        // Walker arrow, at (ax, ay)
        if (fix) {
            drawMe(dc, ax, ay, _userHdg - hdg, true);
        }
    }

    // Full Remaining Journey overview: north-up fit of everything left from
    // current position through all remaining legs to the final destination.
    private function drawOverviewMap(dc as Graphics.Dc, fix as Boolean, curLat as Double, curLon as Double, path as NavPath?) as Void {
        var minLat = curLat;
        var maxLat = curLat;
        var minLon = curLon;
        var maxLon = curLon;
        var endLat = curLat;
        var endLon = curLon;

        var curPts = [] as Array<Array<Double>>;
        if (path != null && path.size() >= 2) {
            var kx = path.kx;
            var startI = (_seg > 0) ? _seg : 0;
            if (fix && _perp < 25.0f) {
                curPts.add([curLat, curLon] as Array<Double>);
                startI = _seg + 1;
            }
            for (var i = startI; i < path.size(); i++) {
                var la = path.lat0 + (path.ys[i] / NavLogic.M_PER_DEG_LAT).toDouble();
                var lo = path.lon0 + (path.xs[i] / kx).toDouble();
                curPts.add([la, lo] as Array<Double>);
                if (la < minLat) { minLat = la; }
                if (la > maxLat) { maxLat = la; }
                if (lo < minLon) { minLon = lo; }
                if (lo > maxLon) { maxLon = lo; }
                endLat = la;
                endLon = lo;
            }
        }
        for (var r = 0; r < _remLegs.size(); r++) {
            var legPts = _remLegs[r][1] as Array<Array<Double>>;
            for (var k = 0; k < legPts.size(); k++) {
                var la2 = legPts[k][0];
                var lo2 = legPts[k][1];
                if (la2 < minLat) { minLat = la2; }
                if (la2 > maxLat) { maxLat = la2; }
                if (lo2 < minLon) { minLon = lo2; }
                if (lo2 > maxLon) { maxLon = lo2; }
                endLat = la2;
                endLon = lo2;
            }
        }

        var ovLat = (minLat + maxLat) / 2.0d;
        var ovLon = (minLon + maxLon) / 2.0d;
        var kxOv = (NavLogic.M_PER_DEG_LAT * Math.cos(ovLat * Math.PI / 180.0d)).toFloat();
        var spanM_E = ((maxLon - minLon) * kxOv).toFloat();
        var spanM_N = ((maxLat - minLat) * NavLogic.M_PER_DEG_LAT).toFloat();
        if (spanM_E < 80.0f) { spanM_E = 80.0f; }
        if (spanM_N < 80.0f) { spanM_N = 80.0f; }

        // Keep the fitted route comfortably clear of top chip, bottom strip and right buttons.
        var availW = (_w * 54) / 100.0f;
        var availH = (_h * 42) / 100.0f;
        var mppE = spanM_E / availW;
        var mppN = spanM_N / availH;
        var ovMpp = (mppE > mppN) ? mppE : mppN;
        var baseMpp = framePixelScale(ovLat);
        var ovZoom = (ovMpp > 0.01f) ? (baseMpp / ovMpp) : 1.0f;
        if (ovZoom > 1.5f) {
            ovZoom = 1.5f;
            ovMpp = baseMpp / ovZoom;
        }

        // Shift horizontal center slightly left so the right-edge buttons never cover the route.
        var ox = (_w * 46) / 100;
        var oy = (_h * 52) / 100;
        _drawHdg = 0.0f;
        _labView = false;
        _labDrawn = 0;

        // Draw vector streets when scale is legible (down to ~2.5 km overview).
        if (corridor.size() > 0 && ovZoom >= 0.14f) {
            var vr = (_w < _h ? _w : _h) / 2;
            corridor.draw(dc, Corridor.worldX(ovLon), Corridor.worldY(ovLat), 0.0f, ox, oy, _w / 2, _h / 2, vr + 4, ovZoom);
        }

        // Draw future legs first (each in its real TfL/mode colour), then current leg on top.
        var interchanges = [] as Array<Array<Number>>;
        for (var r2 = 0; r2 < _remLegs.size(); r2++) {
            var col = _remLegs[r2][0] as Number;
            var lpts = _remLegs[r2][1] as Array<Array<Double>>;
            var spts = [] as Array<Array<Number>>;
            for (var k2 = 0; k2 < lpts.size(); k2++) {
                spts.add(toScreenAt(lpts[k2][0], lpts[k2][1], ovLat, ovLon, 0.0f, ovMpp, ox, oy));
            }
            if (spts.size() >= 2) {
                interchanges.add(spts[0]);
                for (var p2 = 0; p2 < 2; p2++) {
                    dc.setPenWidth(p2 == 0 ? 9 : 5);
                    dc.setColor(p2 == 0 ? C_ROUTE_CASE : col, Graphics.COLOR_TRANSPARENT);
                    for (var j2 = 1; j2 < spts.size(); j2++) {
                        dc.drawLine(spts[j2 - 1][0], spts[j2 - 1][1], spts[j2][0], spts[j2][1]);
                    }
                }
            }
        }

        if (curPts.size() >= 2) {
            var cSpts = [] as Array<Array<Number>>;
            for (var ci = 0; ci < curPts.size(); ci++) {
                cSpts.add(toScreenAt(curPts[ci][0], curPts[ci][1], ovLat, ovLon, 0.0f, ovMpp, ox, oy));
            }
            for (var p1 = 0; p1 < 2; p1++) {
                dc.setPenWidth(p1 == 0 ? 10 : 6);
                dc.setColor(p1 == 0 ? C_ROUTE_CASE : C_ROUTE, Graphics.COLOR_TRANSPARENT);
                for (var j1 = 1; j1 < cSpts.size(); j1++) {
                    dc.drawLine(cSpts[j1 - 1][0], cSpts[j1 - 1][1], cSpts[j1][0], cSpts[j1][1]);
                }
            }
        }
        dc.setPenWidth(1);

        // Interchange dots between legs
        for (var ic = 0; ic < interchanges.size(); ic++) {
            var ip = interchanges[ic];
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(ip[0], ip[1], 6);
            dc.setColor(C_BANNER, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(ip[0], ip[1], 3);
        }

        // Destination pin (green bullseye)
        var ep = toScreenAt(endLat, endLon, ovLat, ovLon, 0.0f, ovMpp, ox, oy);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(ep[0], ep[1], 9);
        dc.setColor(C_OK, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(ep[0], ep[1], 6);

        // Current position marker (blue dot or directional arrow)
        var mp = toScreenAt(curLat, curLon, ovLat, ovLon, 0.0f, ovMpp, ox, oy);
        if (fix) {
            drawMe(dc, mp[0], mp[1], _userHdg, true);
        } else {
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(mp[0], mp[1], 8);
            dc.setColor(C_ME, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(mp[0], mp[1], 5);
        }
    }

    // Compact right-edge map controls: Full Remaining Journey / Recenter, + and -.
    private function drawZoomControls(dc as Graphics.Dc) as Void {
        if (!System.getDeviceSettings().isTouchScreen || !canPan()) {
            return;
        }
        var r = _zoomBtnR;
        drawFitRecenterButton(dc, _zoomBtnX, _fitBtnY, r, isOffCenter());
        if (!canZoom()) {
            return;
        }
        var canIn = _overview || (_zoomIdx + 1 < _zoomLevels.size());
        var canOut = !_overview && (_zoomIdx > 0);
        drawZoomButton(dc, _zoomBtnX, _zoomPlusY, r, true, canIn);
        drawZoomButton(dc, _zoomBtnX, _zoomMinusY, r, false, canOut);
    }

    // Top button: full-screen brackets when following live nav; highlighted
    // recenter crosshair when showing full journey, panned, or zoomed.
    private function drawFitRecenterButton(dc as Graphics.Dc, cx as Number, cy as Number, r as Number, active as Boolean) as Void {
        dc.setColor(active ? C_ROUTE : C_BANNER, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx, cy, r);
        dc.setPenWidth(2);
        dc.setColor(active ? Graphics.COLOR_WHITE : C_ROUTE, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        var fg = active ? C_BANNER : Graphics.COLOR_WHITE;
        dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
        if (active) {
            // Recenter crosshair target
            var cr = (r * 38) / 100;
            var arm = (r * 62) / 100;
            dc.drawCircle(cx, cy, cr);
            dc.drawLine(cx - arm, cy, cx - cr, cy);
            dc.drawLine(cx + cr, cy, cx + arm, cy);
            dc.drawLine(cx, cy - arm, cx, cy - cr);
            dc.drawLine(cx, cy + cr, cx, cy + arm);
            dc.fillCircle(cx, cy, 2);
        } else {
            // Full-screen 4-corner expand brackets
            var d = (r * 44) / 100;
            var k = (r * 24) / 100;
            if (k < 4) { k = 4; }
            dc.drawLine(cx - d, cy - d, cx - d + k, cy - d);
            dc.drawLine(cx - d, cy - d, cx - d, cy - d + k);
            dc.drawLine(cx + d, cy - d, cx + d - k, cy - d);
            dc.drawLine(cx + d, cy - d, cx + d, cy - d + k);
            dc.drawLine(cx - d, cy + d, cx - d + k, cy + d);
            dc.drawLine(cx - d, cy + d, cx - d, cy + d - k);
            dc.drawLine(cx + d, cy + d, cx + d - k, cy + d);
            dc.drawLine(cx + d, cy + d, cx + d, cy + d - k);
        }
        dc.setPenWidth(1);
    }

    private function drawZoomButton(dc as Graphics.Dc, cx as Number, cy as Number, r as Number, isPlus as Boolean, enabled as Boolean) as Void {
        dc.setColor(C_BANNER, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx, cy, r);
        dc.setPenWidth(2);
        dc.setColor(enabled ? C_ROUTE : 0x334155, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        var arm = (r * 45) / 100;
        dc.setColor(enabled ? Graphics.COLOR_WHITE : 0x475569, Graphics.COLOR_TRANSPARENT);
        dc.drawLine(cx - arm, cy, cx + arm, cy);
        if (isPlus) {
            dc.drawLine(cx, cy - arm, cx, cy + arm);
        }
        dc.setPenWidth(1);
    }

    // Street-name candidates, most useful first:
    //   the street of the next turn (at the turn), the street he is on (just
    //   ahead, beside the route), then up to two named streets crossing the
    //   visible route ahead. Each: [text, wx, wy, ux, uy, color, mode].
    private function labelCandidates() as Array<Array> {
        var out = [] as Array<Array>;
        var path = _path;
        var steps = _steps;
        if (path == null || steps == null || path.size() < 2) {
            return out;
        }
        var cur = steps.current;
        var skip = [] as Array<String>;
        // a) next turn: the route's street name, or the named street the
        // route takes after the turn on the map when the route has none
        var typ = turnField(cur, 4);
        if (cur < _turns.size() && cur < steps.stepAlong.size() && !"arr".equals(typ)) {
            var ta = steps.stepAlong[cur];
            var dir = worldDir(path, ta + 2.0f, ta + 30.0f);
            var turnName = labelStreet(cur);
            if (dir != null && (turnName == null || turnName.length() == 0)) {
                var q = path.pointAt(ta + 15.0f);
                var g = corridor.nameNear(Corridor.worldX(q[1]), Corridor.worldY(q[0]), dir[0], dir[1], 20.0d);
                turnName = (g >= 0) ? corridor.names[g] : null;
            }
            if (dir != null && turnName != null && turnName.length() > 0 && !"Station entrance".equals(turnName)) {
                var t = _turns[cur] as Array;
                out.add([turnName, Corridor.worldX((t[1] as Numeric).toDouble()), Corridor.worldY((t[0] as Numeric).toDouble()),
                    dir[0], dir[1], 0x9BEFFB, 2]);
                skip.add(turnName);
            }
        }
        // b) the street he is on
        var onName = labelStreet(cur > 0 ? cur - 1 : 0);
        var limit = (cur < steps.stepAlong.size()) ? steps.stepAlong[cur] - 30.0f : path.total;
        var at = _along + 45.0f;
        if (at > limit) {
            at = (_along + limit) / 2.0f;
        }
        if (at > _along + 12.0f) {
            var dir2 = worldDir(path, at - 6.0f, at + 6.0f);
            if (dir2 != null) {
                var p = path.pointAt(at);
                var px = Corridor.worldX(p[1]);
                var py = Corridor.worldY(p[0]);
                if (onName == null || onName.length() == 0) {
                    var g2 = corridor.nameNear(px, py, dir2[0], dir2[1], 20.0d);
                    onName = (g2 >= 0) ? corridor.names[g2] : null;
                }
                if (onName != null && onName.length() > 0 && skip.indexOf(onName) < 0 && !"Station entrance".equals(onName)) {
                    out.add([onName, px, py, dir2[0], dir2[1], 0xE2E8F0, 0]);
                    skip.add(onName);
                }
            }
        }
        // c) crossing streets on the visible route ahead (~220 m)
        if (corridor.names.size() > 0) {
            var rx = [] as Array<Double>;
            var ry = [] as Array<Double>;
            var a0 = _along;
            var a1 = _along + 220.0f;
            var p0 = path.pointAt(a0);
            rx.add(Corridor.worldX(p0[1]));
            ry.add(Corridor.worldY(p0[0]));
            for (var i = 0; i < path.size(); i++) {
                if (path.cum[i] > a0 && path.cum[i] < a1) {
                    var lat = path.lat0 + (path.ys[i] / NavLogic.M_PER_DEG_LAT).toDouble();
                    var lon = path.lon0 + (path.xs[i] / path.kx).toDouble();
                    rx.add(Corridor.worldX(lon));
                    ry.add(Corridor.worldY(lat));
                }
            }
            var p1 = path.pointAt(a1);
            rx.add(Corridor.worldX(p1[1]));
            ry.add(Corridor.worldY(p1[0]));
            var hits = corridor.crossings(rx, ry, skip, 2);
            for (var h = 0; h < hits.size(); h++) {
                var hit = hits[h];
                out.add([corridor.names[hit[0] as Number], hit[1], hit[2], hit[3], hit[4], 0xCBD5E1, 1]);
            }
        }
        return out;
    }

    // A street name for a map label: the route sometimes joins two names
    // ("Lambeth Palace Rd/Westmi…", cut at 24 characters); keep the first.
    private function labelStreet(i as Number) as String? {
        var n = turnField(i, 6);
        if (n == null) {
            return null;
        }
        var k = n.find("/");
        return (k != null && k > 0) ? n.substring(0, k) : n;
    }

    // Unit direction (world px) of the route from `a` to `b` metres along it.
    private function worldDir(path as NavPath, a as Float, b as Float) as Array<Double>? {
        if (b > path.total) {
            b = path.total;
            a = b - 28.0f;
        }
        if (a < 0.0f) {
            a = 0.0f;
        }
        var p = path.pointAt(a);
        var q = path.pointAt(b);
        var dx = Corridor.worldX(q[1]) - Corridor.worldX(p[1]);
        var dy = Corridor.worldY(q[0]) - Corridor.worldY(p[0]);
        var len = Math.sqrt(dx * dx + dy * dy);
        if (len < 2.0d) {
            return null;
        }
        return [dx / len, dy / len] as Array<Double>;
    }

    // The note chip under the guidance chip: one at a time, most urgent first.
    private function walkNote() as Array? {
        if (_overview) {
            return ["Full journey · Tap to recenter", C_ROUTE];
        }
        if (isPanned()) {
            var zTxt = isZoomed() ? (" · " + zoomLabel()) : "";
            return ["Tap to re-center" + zTxt, C_ROUTE];
        }
        if (isZoomed()) {
            return ["Zoom " + zoomLabel() + " · Tap to reset", C_ROUTE];
        }
        var fix = _gps.hasGoodFix(System.getTimer());
        var backMode = _rerouteOffline && _backDist > 0.0f && !_rerouting;
        if (_rerouting) {
            return ["Rerouting...", C_WARN];
        }
        if (backMode) {
            return ["Back to route", C_WARN];
        }
        if (_offMsg.length() > 0) {
            return [_offMsg, C_WARN];
        }
        if (!fix) {
            return ["Waiting for GPS", C_WARN];
        }
        // Destination close behind (0.3.5): information, above the map notes.
        if (_dh.shown) {
            return [legTo(), C_DIM, NavLogic.formatTurnDist(_dhDist)];
        }
        var note = mapNote();
        if (note != null) {
            return [note, C_DIM];
        }
        var steps = _steps;
        var cur = (steps != null) ? steps.current : 0;
        var typ = turnField(cur, 4);
        var mod = turnField(cur, 5);
        var kind = NavLogic.arrowFor(typ != null ? typ : "turn", mod);
        if (kind == NavLogic.ARROW_ARRIVE) {
            return [arriveText(), C_ROUTE];
        }
        if ("Station entrance".equals(turnField(cur, 6))) {
            return ["Enter the station", C_ROUTE];
        }
        if (corridor.size() == 0) {
            if (_tile == null && !ApiClient.isPhoneConnected()) {
                return ["No phone · route only", C_DIM];
            } else if (NavLogic.mapOffline(_tileFails)) {
                return ["Map offline", C_DIM];
            }
        }
        return null;
    }

    private function drawMe(dc as Graphics.Dc, x as Number, y as Number, relDeg as Float, good as Boolean) as Void {
        var r = relDeg * Math.PI / 180.0f;
        var s = 17.0f;
        var pts = [[0.0f, -s * 1.2f], [s * 0.8f, s * 0.9f], [0.0f, s * 0.45f], [-s * 0.8f, s * 0.9f]];
        var c = Math.cos(r).toFloat();
        var sn = Math.sin(r).toFloat();
        var outer = [] as Array<[Numeric, Numeric]>;
        var inner = [] as Array<[Numeric, Numeric]>;
        for (var i = 0; i < pts.size(); i++) {
            var px = pts[i][0];
            var py = pts[i][1];
            var rx = px * c - py * sn;
            var ry = px * sn + py * c;
            outer.add([x + (rx * 1.3f).toNumber(), y + (ry * 1.3f).toNumber()]);
            inner.add([x + rx.toNumber(), y + ry.toNumber()]);
        }
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.fillPolygon(outer);
        dc.setColor(good ? C_ME : 0x64748B, Graphics.COLOR_TRANSPARENT);
        dc.fillPolygon(inner);
    }

    // Guidance (0.3.2): a compact chip at the top with the turn arrow and the
    // distance; the street name is on the map. Notes go in a small chip below.
    private function drawWalkBanner(dc as Graphics.Dc) as Void {
        var steps = _steps;
        var cur = (steps != null) ? steps.current : 0;
        var typ = turnField(cur, 4);
        var mod = turnField(cur, 5);
        if (typ == null) {
            typ = "turn";
        }
        var kind = NavLogic.arrowFor(typ, mod);
        var backMode = _rerouteOffline && _backDist > 0.0f && !_rerouting;
        // Turn around (0.3.5): a U-turn arrow and the words instead of the distance.
        var turnAround = _ta.active && !_rerouting && !backMode && _gps.hasGoodFix(System.getTimer());
        if (turnAround) {
            kind = NavLogic.ARROW_UTURN;
            mod = "u";
        }

        var distText = "--";
        if (_rerouting) {
            distText = "...";
        } else if (turnAround) {
            distText = "Turn around";
        } else if (backMode) {
            distText = NavLogic.formatTurnDist(_backDist);
        } else if (_distToTurn >= 0.0f && _gps.hasGoodFix(System.getTimer())) {
            distText = NavLogic.formatTurnDist(_distToTurn);
        }
        var font = Graphics.FONT_MEDIUM;
        var tw = dc.getTextWidthInPixels(distText, font);
        var iconS = (_chipH * 34) / 100;
        var gap = 12;
        var cw = iconS * 2 + gap + tw + 36;
        if (turnAround) {
            // Keep the words inside the round screen at the chip's top edge.
            var chord = _mq.chordBounds(dc, _chipCy - _chipH / 2, _chipH);
            if (cw > chord[1] - chord[0] - 8) {
                font = Graphics.FONT_SMALL;
                tw = dc.getTextWidthInPixels(distText, font);
                cw = iconS * 2 + gap + tw + 36;
            }
        }
        var x0 = _w / 2 - cw / 2;
        var y0 = _chipCy - _chipH / 2;
        dc.setColor(C_BANNER, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(x0, y0, cw, _chipH, _chipH / 2);
        dc.setPenWidth(2);
        dc.setColor(backMode || _rerouting || turnAround ? C_WARN : C_ROUTE, Graphics.COLOR_TRANSPARENT);
        dc.drawRoundedRectangle(x0, y0, cw, _chipH, _chipH / 2);
        dc.setPenWidth(1);
        var iconCx = x0 + 18 + iconS;
        if (backMode) {
            // Arrow toward the nearest point of the route, relative to the way he faces.
            var brg = NavLogic.bearingDeg(_gps.lat, _gps.lon, _backLat, _backLon);
            drawMe(dc, iconCx, _chipCy, brg - _userHdg, true);
        } else {
            drawManeuver(dc, kind, NavLogic.angleForMod(mod), iconCx, _chipCy, iconS, Graphics.COLOR_WHITE);
        }
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(iconCx + iconS + gap, _chipCy, font, distText, Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);

        var note = walkNote();
        if (note != null && !(_flash.length() > 0 && System.getTimer() < _flashUntil)) {
            if (note.size() > 2) {
                drawBehindPill(dc, note[0] as String, note[2] as String);
            } else {
                drawPill(dc, 8, _w / 2, _noteCy, note[0] as String, note[1] as Number, C_BANNER);
            }
        }
    }

    // Destination close behind (0.3.5): a two-line note, the destination's name over
    // "120 m behind you", with a small arrow pointing at it on the map. (One line
    // can't hold both on a watch: the name scrolls if even it is too wide.)
    private function drawBehindPill(dc as Graphics.Dc, name as String, dist as String) as Void {
        var font = Graphics.FONT_XTINY;
        var fh = dc.getFontHeight(font);
        var top = _noteCy - (fh + 8) / 2;
        var ph = fh * 2 + 6;
        var chord = _mq.chordBounds(dc, top, ph);
        var icon = fh;
        var line2 = dist + " behind you";
        var tw = dc.getTextWidthInPixels(name, font);
        var w2 = dc.getTextWidthInPixels(line2, font);
        if (w2 > tw) { tw = w2; }
        var maxText = chord[1] - chord[0] - 24 - icon - 10;
        if (tw > maxText) { tw = maxText; }
        var pw = tw + icon + 10 + 24;
        var x0 = _w / 2 - pw / 2;
        var cy = top + ph / 2;
        dc.setColor(C_BANNER, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(x0, top, pw, ph, 18);
        dc.setPenWidth(1);
        dc.setColor(C_DIM, Graphics.COLOR_TRANSPARENT);
        dc.drawRoundedRectangle(x0, top, pw, ph, 18);
        // Arrow toward the destination, in the map's frame.
        var rel = NavLogic.bearingDeg(_gps.lat, _gps.lon, _dhLat, _dhLon) - _drawHdg;
        var ix = x0 + 12 + icon / 2;
        var a = rel * Math.PI / 180.0f;
        var dx = Math.sin(a).toFloat();
        var dy = -Math.cos(a).toFloat();
        var hl = icon / 2;
        dc.setColor(C_ROUTE, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(4);
        dc.drawLine(ix - (dx * hl * 0.8f).toNumber(), cy - (dy * hl * 0.8f).toNumber(), ix + (dx * hl * 0.3f).toNumber(), cy + (dy * hl * 0.3f).toNumber());
        dc.setPenWidth(1);
        drawHead(dc, ix + (dx * hl * 0.2f).toNumber(), cy + (dy * hl * 0.2f).toNumber(), rel.toNumber(), icon * 3 / 4);
        var tx = x0 + 12 + icon + 10;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        _mq.drawInBox(dc, 8, tx, top + 3, tw, font, name, Graphics.TEXT_JUSTIFY_LEFT, tx);
        dc.setColor(C_ROUTE, Graphics.COLOR_TRANSPARENT);
        _mq.drawInBox(dc, 20, tx, top + 3 + fh, tw, font, line2, Graphics.TEXT_JUSTIFY_LEFT, tx);
    }

    // "Oxford Circus, then Victoria line" when the walk ends at a station.
    private function arriveText() as String {
        var to = legTo();
        if (legIndex + 1 < _legs.size()) {
            var next = _legs[legIndex + 1];
            var nm = (next["m"] instanceof String) ? (next["m"] as String) : "";
            if (!nm.equals("walk") && !nm.equals("cycle")) {
                return to + ", then " + lineName(next);
            }
        }
        return to;
    }

    private function lineName(leg as Dictionary) as String {
        var ln = (leg["ln"] instanceof String) ? (leg["ln"] as String) : "";
        var m = (leg["m"] instanceof String) ? (leg["m"] as String) : "";
        if (m.equals("tube") && ln.find("line") == null) {
            return ln + " line";
        }
        if (m.equals("bus")) {
            return "bus " + ln;
        }
        return ln;
    }

    private function drawBottomStrip(dc as Graphics.Dc) as Void {
        // Translucent where the watch blends (the map shows through faintly),
        // otherwise a solid dark band.
        var solid = true;
        if ((Graphics has :createColor) && (dc has :setFill)) {
            try {
                dc.setFill(Graphics.createColor(0xD8, 0x0B, 0x13, 0x24));
                dc.fillRectangle(0, _stripTop, _w, _h - _stripTop);
                solid = false;
            } catch (e) {
                solid = true;
            }
        }
        if (solid) {
            dc.setColor(C_STRIP, C_STRIP);
            dc.fillRectangle(0, _stripTop, _w, _h - _stripTop);
        }
        var y1 = _stripTop + 4;
        var fh = dc.getFontHeight(Graphics.FONT_TINY) - 2;

        // Arrival time · time left · distance left
        var rem = remaining();
        var secLeft = rem[0];
        var distLeft = rem[1].toFloat();
        var ct = System.getClockTime();
        var etaSec = ct.hour * 3600 + ct.min * 60 + secLeft;
        var etaH = (etaSec / 3600) % 24;
        var etaM = (etaSec % 3600) / 60;
        var hhmm = etaH.format("%02d") + ":" + etaM.format("%02d");
        var line1 = hhmm + " · " + ((secLeft + 59) / 60).toString() + " min";
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        _mq.drawFirstFitting(dc, 2, y1, Graphics.FONT_TINY, [line1, hhmm] as Array<String>);
        var distTxt = GeoMath.formatDist(distLeft);

        var line2 = "";
        var short2 = "";
        var short3 = "";
        var col = C_DIM;
        var steps = _steps;
        if (_showPreview && steps != null && steps.current + 1 < _turns.size()) {
            var ni = steps.current + 1;
            var st = turnField(ni, 6);
            var txt = turnField(ni, 2);
            line2 = "Then " + ((txt != null) ? txt : ((st != null) ? st : ""));
            if (txt != null && st != null && st.length() > 0) {
                short2 = "Then " + st;
            }
            col = C_ROUTE;
        } else if (legIndex + 1 < _legs.size()) {
            var next = _legs[legIndex + 1];
            var nm = (next["m"] instanceof String) ? (next["m"] as String) : "";
            if (!nm.equals("walk") && !nm.equals("cycle")) {
                line2 = "Then " + lineName(next);
                short3 = lineName(next);
                var dir = (next["dir"] instanceof String) ? (next["dir"] as String) : "";
                if (dir.length() > 0) {
                    line2 = line2 + " to " + dir;
                }
                short2 = line2;
                var plat = (next["plat"] instanceof String) ? (next["plat"] as String) : "";
                if (plat.length() > 0) {
                    line2 = line2 + " · " + plat;
                }
                col = GeoMath.parseHexColor(next["c"] as String?, C_DIM);
                if (col == 0x000000 || col == 0x00782A) {
                    col = C_DIM;
                }
            }
        }
        // Longest wording that fits the narrowing circle down here: with the
        // distance and platform, then without the distance, then without the
        // platform; scroll only the shortest if even that is too wide.
        var cands = [] as Array<String>;
        if (line2.length() == 0 && !_showPreview) {
            cands.add(distTxt + " left");
        } else {
            cands.add(distTxt + " · " + line2);
            cands.add(line2);
            if (short2.length() > 0 && !short2.equals(line2)) {
                cands.add(short2);
            }
            if (short3.length() > 0) {
                cands.add("Then " + short3);
                cands.add(short3);
            }
        }
        dc.setColor(col, Graphics.COLOR_TRANSPARENT);
        _mq.drawFirstFitting(dc, 3, y1 + fh, Graphics.FONT_XTINY, cands);
    }

    // [seconds left, metres left] for the whole trip from here.
    private function remaining() as Array<Number> {
        var sec = 0;
        var dist = 0;
        var leg = currentLeg();
        if (leg != null) {
            if (_isWalk) {
                var path = _path;
                var left = (path != null) ? (path.total - _along) : 0.0f;
                if (left < 0.0f) { left = 0.0f; }
                if (path == null && GeoMath.isNum(leg["dist"])) {
                    left = (leg["dist"] as Numeric).toFloat();
                }
                var mps = (leg["m"] instanceof String && (leg["m"] as String).equals("cycle")) ? CYCLE_MPS : WALK_MPS;
                sec += (left / mps).toNumber();
                dist += left.toNumber();
            } else {
                if (_arrMin >= 0) {
                    var mins = NavLogic.minutesBetween(nowSec() / 60, _arrMin);
                    sec += (mins > 0) ? mins * 60 : 0;
                }
                if (GeoMath.isNum(leg["dist"]) && _stops.size() > 0 && _stopsLeft >= 0) {
                    dist += ((leg["dist"] as Numeric).toFloat() * _stopsLeft / _stops.size()).toNumber();
                }
            }
        }
        for (var i = legIndex + 1; i < _legs.size(); i++) {
            var l = _legs[i];
            if (GeoMath.isNum(l["mins"])) {
                sec += (l["mins"] as Numeric).toNumber() * 60;
            }
            if (GeoMath.isNum(l["dist"])) {
                dist += (l["dist"] as Numeric).toNumber();
            }
        }
        return [sec, dist] as Array<Number>;
    }

    private function drawTransit(dc as Graphics.Dc) as Void {
        var leg = currentLeg();
        if (leg == null) {
            return;
        }
        var col = GeoMath.parseHexColor(leg["c"] as String?, 0x0098D4);
        var n = _stops.size();
        var dest = (n > 0 && _stops[n - 1] instanceof String) ? (_stops[n - 1] as String) : legTo();
        var dir = (leg["dir"] instanceof String) ? (leg["dir"] as String) : "";

        // Line badge
        var pillW = (_w * 60) / 100;
        var pillH = (_h * 10) / 100;
        var pillY = (_h * 12) / 100;
        dc.setColor(col, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle((_w - pillW) / 2, pillY, pillW, pillH, pillH / 2);
        var tc = (col == 0xFFD300 || col == 0xF3A9BB || col == 0xA0A5A9 || col == 0x95CDBA) ? Graphics.COLOR_BLACK : Graphics.COLOR_WHITE;
        dc.setColor(tc, Graphics.COLOR_TRANSPARENT);
        var badge = lineName(leg);
        if (dir.length() > 0) {
            badge = badge + " to " + dir;
        }
        var bf = Graphics.FONT_TINY;
        _mq.drawInBox(dc, 4, (_w - pillW) / 2 + pillH / 2, pillY + (pillH - dc.getFontHeight(bf)) / 2, pillW - pillH, bf, badge, Graphics.TEXT_JUSTIFY_CENTER, _w / 2);

        // Big countdown
        var big = "";
        var sub = "";
        var bigCol = Graphics.COLOR_WHITE;
        var waiting = _depMin >= 0 && NavLogic.minutesBetween(nowSec() / 60, _depMin) > 0 && !_stopsByGps && (n == 0 || _stopsLeft == n);
        if (waiting) {
            big = "Board";
            var stopsTail = (n > 0) ? (" · ride " + n.toString() + (n == 1 ? " stop" : " stops")) : "";
            sub = "Dep " + (leg["dep"] as String) + ((leg["plat"] instanceof String && (leg["plat"] as String).length() > 0) ? " · " + (leg["plat"] as String) : "") + stopsTail;
        } else if (_stopsLeft < 0) {
            var minsLeft = (_arrMin >= 0) ? NavLogic.minutesBetween(nowSec() / 60, _arrMin) : 0;
            big = (minsLeft > 0) ? (minsLeft.toString() + " min") : "On board";
            sub = "get off at " + dest;
        } else if (_stopsLeft == 0) {
            big = "Get off";
            sub = "at " + dest;
            bigCol = C_OK;
        } else if (_stopsLeft == 1) {
            big = "Next stop";
            sub = "get off at " + dest;
            bigCol = C_WARN;
        } else {
            big = _stopsLeft.toString() + " stops";
            sub = "get off at " + dest;
        }
        dc.setColor(bigCol, Graphics.COLOR_TRANSPARENT);
        var bigY = (_h * 24) / 100;
        dc.drawText(_w / 2, bigY, Graphics.FONT_LARGE, big, Graphics.TEXT_JUSTIFY_CENTER);
        var subY = bigY + dc.getFontHeight(Graphics.FONT_LARGE);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        _mq.drawCentered(dc, 5, subY, Graphics.FONT_TINY, sub);

        // Remaining stops, top to bottom, ending at the stop to get off
        var listTop = subY + dc.getFontHeight(Graphics.FONT_TINY) + 26;
        var listBot = (_h * 77) / 100;
        var firstIdx = n - _stopsLeft;
        if (firstIdx < 0) { firstIdx = 0; }
        var shown = n - firstIdx;
        if (shown > 4) { shown = 4; }
        var lineX = (_w * 30) / 100;
        if (shown > 0) {
            var gap = (shown > 1) ? (listBot - listTop) / (shown - 1) : 0;
            var ys = [] as Array<Number>;
            for (var k = 0; k < shown; k++) {
                ys.add((shown > 1) ? listTop + k * gap : (listTop + listBot) / 2);
            }
            dc.setColor(col, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(8);
            dc.drawLine(lineX, ys[0] - 14, lineX, ys[shown - 1]);
            dc.setPenWidth(1);
            for (var k2 = 0; k2 < shown; k2++) {
                // When more than 4 remain, the last row is the stop to get off.
                var si = (k2 == shown - 1) ? n - 1 : firstIdx + k2;
                var isDest = si == n - 1;
                dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
                dc.fillCircle(lineX, ys[k2], isDest ? 11 : 7);
                dc.setColor(isDest ? col : C_BANNER, Graphics.COLOR_TRANSPARENT);
                dc.fillCircle(lineX, ys[k2], isDest ? 6 : 3);
                var nm = (_stops[si] instanceof String) ? (_stops[si] as String) : "";
                if (k2 == shown - 2 && n - firstIdx > 4) {
                    nm = "... " + nm;
                }
                dc.setColor(isDest ? Graphics.COLOR_WHITE : C_DIM, Graphics.COLOR_TRANSPARENT);
                var f = isDest ? Graphics.FONT_TINY : Graphics.FONT_XTINY;
                var fh = dc.getFontHeight(f);
                var b = _mq.chordBounds(dc, ys[k2] - fh / 2, fh);
                _mq.drawInBox(dc, 10 + k2, lineX + 22, ys[k2] - fh / 2, b[1] - lineX - 28, f, nm, Graphics.TEXT_JUSTIFY_LEFT, lineX + 22);
            }
        }

        // Footer: arrival + how we count
        dc.setColor(C_STRIP, C_STRIP);
        dc.fillRectangle(0, (_h * 84) / 100, _w, _h);
        var arr = (leg["arr"] instanceof String) ? (leg["arr"] as String) : "";
        var foot = "Arr " + arr + (_stopsByGps ? " · GPS" : " · by timetable");
        dc.setColor(C_DIM, Graphics.COLOR_TRANSPARENT);
        _mq.drawCentered(dc, 6, (_h * 86) / 100, Graphics.FONT_XTINY, foot);
    }

    private function drawArrival(dc as Graphics.Dc) as Void {
        var cx = _w / 2;
        var cy = (_h * 34) / 100;
        var r = (_h * 13) / 100;
        dc.setColor(C_OK, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx, cy, r);
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(r / 4);
        dc.drawLine(cx - r / 2, cy, cx - r / 8, cy + r * 2 / 5);
        dc.drawLine(cx - r / 8, cy + r * 2 / 5, cx + r / 2, cy - r * 2 / 5);
        dc.setPenWidth(1);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, (_h * 52) / 100, Graphics.FONT_MEDIUM, "You've arrived", Graphics.TEXT_JUSTIFY_CENTER);
        var to = (trip["to"] instanceof String) ? (trip["to"] as String) : legTo();
        dc.setColor(C_ROUTE, Graphics.COLOR_TRANSPARENT);
        _mq.drawCentered(dc, 9, (_h * 64) / 100, Graphics.FONT_SMALL, to);
        dc.setColor(C_DIM, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, (_h * 76) / 100, Graphics.FONT_TINY, "at " + _arrivedAt + (System.getDeviceSettings().isTouchScreen ? " · Tap to exit" : " · Press to exit"), Graphics.TEXT_JUSTIFY_CENTER);
    }

    private function drawPill(dc as Graphics.Dc, slot as Number, cx as Number, cy as Number, text as String, fg as Number, bg as Number) as Void {
        var font = Graphics.FONT_XTINY;
        var fh = dc.getFontHeight(font);
        var ph = fh + 8;
        var chord = _mq.chordBounds(dc, cy - ph / 2, ph);
        var maxPw = chord[1] - chord[0];
        var pw = dc.getTextWidthInPixels(text, font) + 24;
        if (pw > maxPw) {
            pw = maxPw;
        }
        dc.setColor(bg, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(cx - pw / 2, cy - ph / 2, pw, ph, ph / 2);
        dc.setColor(fg, Graphics.COLOR_TRANSPARENT);
        _mq.drawInBox(dc, slot, cx - pw / 2 + 12, cy - fh / 2, pw - 24, font, text, Graphics.TEXT_JUSTIFY_CENTER, cx);
    }

    // Turn icon: a stem from below plus an arm at the turn angle, ending in a head.
    private function drawManeuver(dc as Graphics.Dc, kind as Number, angle as Number, cx as Number, cy as Number, s as Number, color as Number) as Void {
        var pw = s / 4;
        if (pw < 4) { pw = 4; }
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(pw);
        if (kind == NavLogic.ARROW_ARRIVE) {
            dc.fillCircle(cx, cy, s * 7 / 10);
            dc.setColor(C_BANNER, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(cx, cy, s * 45 / 100);
            dc.setColor(C_OK, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(cx, cy, s * 25 / 100);
            dc.setPenWidth(1);
            return;
        }
        if (kind == NavLogic.ARROW_UTURN) {
            var rx = s * 4 / 10;
            dc.drawLine(cx + rx, cy + s, cx + rx, cy - s / 4);
            dc.drawArc(cx, cy - s / 4, rx, Graphics.ARC_COUNTER_CLOCKWISE, 0, 180);
            dc.drawLine(cx - rx, cy - s / 4, cx - rx, cy + s / 3);
            drawHead(dc, cx - rx, cy + s / 3, 180, s);
            dc.setPenWidth(1);
            return;
        }
        if (kind == NavLogic.ARROW_ROUNDABOUT) {
            var rr = s * 35 / 100;
            var rcy = cy - s / 10;
            dc.drawCircle(cx, rcy, rr);
            dc.drawLine(cx, cy + s, cx, rcy + rr);
            var a = angle * Math.PI / 180.0f;
            var sx = cx + (Math.sin(a) * rr).toNumber();
            var sy = rcy - (Math.cos(a) * rr).toNumber();
            var ex = cx + (Math.sin(a) * (rr + s * 0.55f)).toNumber();
            var ey = rcy - (Math.cos(a) * (rr + s * 0.55f)).toNumber();
            dc.drawLine(sx, sy, ex, ey);
            drawHead(dc, ex, ey, angle, s);
            dc.setPenWidth(1);
            return;
        }
        if (kind == NavLogic.ARROW_STRAIGHT || kind == NavLogic.ARROW_DEPART) {
            dc.drawLine(cx, cy + s, cx, cy - s / 2);
            drawHead(dc, cx, cy - s / 2, 0, s);
            if (kind == NavLogic.ARROW_DEPART) {
                dc.fillCircle(cx, cy + s, pw);
            }
            dc.setPenWidth(1);
            return;
        }
        // Turns: stem up to the corner, then the arm
        var corner = cy - s / 6;
        dc.drawLine(cx, cy + s, cx, corner);
        var ang = angle * Math.PI / 180.0f;
        var len = s * 0.75f;
        var ex2 = cx + (Math.sin(ang) * len).toNumber();
        var ey2 = corner - (Math.cos(ang) * len).toNumber();
        dc.drawLine(cx, corner, ex2, ey2);
        dc.fillCircle(cx, corner, pw / 2);
        drawHead(dc, ex2, ey2, angle, s);
        dc.setPenWidth(1);
    }

    // Filled arrow head at (x, y) pointing `deg` (clockwise from up).
    private function drawHead(dc as Graphics.Dc, x as Number, y as Number, deg as Number, s as Number) as Void {
        var a = deg * Math.PI / 180.0f;
        var dx = Math.sin(a).toFloat();
        var dy = -Math.cos(a).toFloat();
        var hl = s * 0.55f;
        var hw = s * 0.42f;
        var tipX = x + dx * hl * 0.8f;
        var tipY = y + dy * hl * 0.8f;
        var bx = x - dx * hl * 0.2f;
        var by = y - dy * hl * 0.2f;
        dc.fillPolygon([
            [tipX.toNumber(), tipY.toNumber()],
            [(bx - dy * hw).toNumber(), (by + dx * hw).toNumber()],
            [(bx + dy * hw).toNumber(), (by - dx * hw).toNumber()]
        ]);
    }
}

// Uses InputDelegate (not BehaviorDelegate) so screen taps reach onTap(evt)
// with exact coordinates instead of being swallowed by BehaviorDelegate.onSelect().
class NavigateDelegate extends WatchUi.InputDelegate {
    private var _view as NavigateView;
    private var _dragX as Number = 0;
    private var _dragY as Number = 0;
    private var _dragStartX as Number = 0;
    private var _dragStartY as Number = 0;
    private var _dragging as Boolean = false;
    private var _dragMoved as Boolean = false;
    private var _dragOnBtn as Boolean = false;

    function initialize(view as NavigateView) {
        InputDelegate.initialize();
        _view = view;
    }

    // Touch drag on walking map: pan smoothly in any direction (8 px deadzone so
    // tiny wrist wiggles while tapping map buttons never accidentally pan).
    function onDrag(evt as WatchUi.DragEvent) as Boolean {
        if (!_view.canPan()) {
            return false;
        }
        var type = evt.getType();
        var c = evt.getCoordinates();
        var x = c[0];
        var y = c[1];
        if (type == WatchUi.DRAG_TYPE_START) {
            _dragX = x;
            _dragY = y;
            _dragStartX = x;
            _dragStartY = y;
            _dragging = true;
            _dragMoved = false;
            _dragOnBtn = _view.isOnZoomButton(c);
            return true;
        }
        if (type == WatchUi.DRAG_TYPE_CONTINUE && _dragging) {
            if (!_dragMoved) {
                var tdx = x - _dragStartX;
                var tdy = y - _dragStartY;
                if (tdx * tdx + tdy * tdy < 64) {
                    return true;
                }
                if (_dragOnBtn) {
                    return true;
                }
                _dragMoved = true;
                _dragX = _dragStartX;
                _dragY = _dragStartY;
            }
            var dx = x - _dragX;
            var dy = y - _dragY;
            if (dx != 0 || dy != 0) {
                _dragX = x;
                _dragY = y;
                _view.panBy(dx, dy);
            }
            return true;
        }
        if (type == WatchUi.DRAG_TYPE_STOP) {
            var was = _dragging;
            var moved = _dragMoved;
            var onBtn = _dragOnBtn;
            var sx = _dragStartX;
            var sy = _dragStartY;
            _dragging = false;
            _dragMoved = false;
            _dragOnBtn = false;
            if (was && !moved && onBtn) {
                _view.handleMapTap([sx, sy] as Array<Number>);
            }
            return was;
        }
        return false;
    }

    // Tap right-edge buttons (Full Journey/Recenter, +, -), or recenter if
    // off-center/overview, else toggle next-turn preview.
    function onTap(evt as WatchUi.ClickEvent) as Boolean {
        if (_view.isArrived()) {
            _view.exitApp();
            return true;
        }
        var c = evt.getCoordinates();
        if (_view.handleMapTap(c)) {
            return true;
        }
        if (_view.isOffCenter()) {
            _view.recenter();
            return true;
        }
        _view.togglePreview();
        return true;
    }

    // Swipe on transit legs switches legs (or pops back on swipe right).
    // On walking legs, onDrag owns panning so accidental swipes don't skip legs.
    function onSwipe(evt as WatchUi.SwipeEvent) as Boolean {
        if (_view.canPan()) {
            return true;
        }
        var dir = evt.getDirection();
        if (dir == WatchUi.SWIPE_UP) {
            _view.manualLeg(1);
            return true;
        }
        if (dir == WatchUi.SWIPE_DOWN) {
            _view.manualLeg(-1);
            return true;
        }
        if (dir == WatchUi.SWIPE_RIGHT) {
            WatchUi.popView(WatchUi.SLIDE_RIGHT);
            return true;
        }
        return false;
    }

    // Physical buttons: Start/Enter, Back, Up/Down leg switching.
    function onKey(evt as WatchUi.KeyEvent) as Boolean {
        var k = evt.getKey();
        if (k == WatchUi.KEY_ENTER || k == WatchUi.KEY_START) {
            if (_view.isArrived()) {
                _view.exitApp();
                return true;
            }
            if (_view.isOffCenter()) {
                _view.recenter();
                return true;
            }
            _view.togglePreview();
            return true;
        }
        if (k == WatchUi.KEY_ESC) {
            if (_view.isOffCenter()) {
                _view.recenter();
                return true;
            }
            WatchUi.popView(WatchUi.SLIDE_RIGHT);
            return true;
        }
        if (k == WatchUi.KEY_DOWN) {
            _view.manualLeg(1);
            return true;
        }
        if (k == WatchUi.KEY_UP) {
            _view.manualLeg(-1);
            return true;
        }
        return false;
    }
}
