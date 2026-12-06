import Toybox.Communications;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.WatchUi;

module ApiClient {
    function buildHeaders() as Dictionary {
        var headers = {
            "Accept" => "application/json"
        };
        var token = Config.getApiToken();
        if (token.length() > 0) {
            headers["X-Api-Key"] = token;
        }
        return headers;
    }

    function fetchHome(
        lat as Double?,
        lon as Double?,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/home";
        var params = {} as Dictionary;
        if (lat != null && lon != null) {
            params["lat"] = lat.format("%.5f");
            params["lon"] = lon.format("%.5f");
        }
        Communications.makeWebRequest(
            url,
            params,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    function fetchNearby(
        lat as Double,
        lon as Double,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/nearby";
        var params = {
            "lat" => lat.format("%.5f"),
            "lon" => lon.format("%.5f")
        };
        Communications.makeWebRequest(
            url,
            params,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    function planRoute(
        fromStr as String,
        toStr as String,
        mode as String,
        toName as String?,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/plan";
        var params = {
            "from" => fromStr,
            "to" => toStr,
            "mode" => mode
        };
        // A tapped suggestion or favourite sends "lat,lon"; toName keeps its name.
        if (toName != null && toName.length() > 0 && !toName.equals(toStr)) {
            params["toName"] = toName;
        }
        Communications.makeWebRequest(
            url,
            params,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    // Search-as-you-type suggestions for the keyboard (<= 2 KB): {s:[{l,q,k}]}.
    function suggest(
        q as String,
        lat as Double?,
        lon as Double?,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/suggest";
        var params = { "q" => q };
        if (lat != null && lon != null) {
            params["near"] = lat.format("%.4f") + "," + lon.format("%.4f");
        }
        Communications.makeWebRequest(
            url,
            params,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    // Home / Work: save a place (the server finds its coordinates) or clear it.
    // Same authenticated calls as everything else; no token is ever put in the URL.
    function savePlace(
        slot as String,
        name as String,
        query as String,
        lat as Double?,
        lon as Double?,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/places/" + slot;
        var body = { "n" => name, "q" => query } as Dictionary;
        if (lat != null && lon != null) {
            body["near"] = lat.format("%.4f") + "," + lon.format("%.4f");
        }
        var headers = buildHeaders();
        headers["Content-Type"] = Communications.REQUEST_CONTENT_TYPE_JSON;
        Communications.makeWebRequest(
            url,
            body,
            {
                :method => Communications.HTTP_REQUEST_METHOD_POST,
                :headers => headers,
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    function clearPlace(
        slot as String,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/places/" + slot;
        Communications.makeWebRequest(
            url,
            {},
            {
                :method => Communications.HTTP_REQUEST_METHOD_DELETE,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    function fetchTrip(
        tripId as String,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/trip/" + tripId;
        var params = {
            "w" => Config.getScreenWidth().toString(),
            "h" => Config.getScreenHeight().toString(),
            "colors" => Config.getPreferredColors().toString()
        };
        Communications.makeWebRequest(
            url,
            params,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    function fetchMapTile(
        relativeUrl as String,
        cb as Method(code as Number, data as WatchUi.BitmapResource or Graphics.BitmapReference or Null) as Void
    ) as Void {
        var url = relativeUrl;
        if (url.find("http") != 0) {
            url = Config.getBaseUrl() + relativeUrl;
        }
        var opts = {
            :maxWidth => Config.getScreenWidth(),
            :maxHeight => Config.getScreenHeight(),
            :dithering => Communications.IMAGE_DITHERING_NONE
        };
        Communications.makeImageRequest(url, null, opts, cb);
    }

    // Navigate: new walking or cycling path from the walker to the end of the current leg.
    function reroute(
        fromLat as Double,
        fromLon as Double,
        toLat as Double,
        toLon as Double,
        tripId as String?,
        leg as Number,
        mode as String,
        name as String,
        have as String,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/reroute";
        var params = {
            "from" => fromLat.format("%.5f") + "," + fromLon.format("%.5f"),
            "to" => toLat.format("%.5f") + "," + toLon.format("%.5f"),
            "leg" => leg.toString(),
            "mode" => mode,
            "name" => name,
            // Streets of the new route ride along, minus the cells already held.
            "have" => have
        };
        if (tripId != null) {
            params["trip"] = tripId;
        }
        Communications.makeWebRequest(
            url,
            params,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    // Navigate: street geometry around the trip's walking legs (from leg `leg`),
    // or around `at` ("lat,lon") past the corridor's edge. `have` lists held cells.
    function fetchCorridor(
        tripId as String?,
        leg as Number,
        at as String?,
        have as String,
        cb as Method(code as Number, data as Dictionary or String or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/nav-corridor";
        var params = { "have" => have, "leg" => leg.toString() } as Dictionary;
        if (tripId != null) {
            params["trip"] = tripId;
        }
        if (at != null) {
            params["at"] = at;
        }
        Communications.makeWebRequest(
            url,
            params,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => buildHeaders(),
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            cb
        );
    }

    // Navigate: heading-up map PNG centred on the walker. Image requests cannot
    // carry headers, so the trip's nav signature (or, failing that, the key) goes
    // in the query string.
    function fetchNavTile(
        params as Dictionary,
        tripId as String?,
        navSig as String?,
        w as Number,
        h as Number,
        cb as Method(code as Number, data as WatchUi.BitmapResource or Graphics.BitmapReference or Null) as Void
    ) as Void {
        var url = Config.getBaseUrl() + "/api/nav-tile";
        if (tripId != null) {
            params["trip"] = tripId;
        }
        if (navSig != null && navSig.length() > 0) {
            params["t"] = navSig;
        } else if (Config.hasApiToken()) {
            params["k"] = Config.getApiToken();
        }
        var opts = {
            :maxWidth => w,
            :maxHeight => h,
            :dithering => Communications.IMAGE_DITHERING_NONE
        };
        Communications.makeImageRequest(url, params, opts, cb);
    }

    function isPhoneConnected() as Boolean {
        return System.getDeviceSettings().phoneConnected;
    }

    function describeError(code as Number) as String {
        if (code == -104) {
            return "Phone disconnected";
        } else if (code == -300 || code == -2) {
            return "No signal / timeout";
        } else if (code == 401 || code == 403) {
            return "Access key rejected";
        } else if (code == 404) {
            return "Not found";
        } else if (code == -402 || code == -403) {
            return "Response too large";
        }
        return "Network err " + code.toString();
    }
}
