import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Graphics;
import Toybox.Lang;

module OfflineStore {
    const MAX_OFFLINE_TRIPS = 3;
    const KEY_INDEX = "off_idx";

    // Index entries: { "id" => String, "to" => String, "mins" => Number, "eta" => String, "tiles" => Array<String> }
    function listTrips() as Array<Dictionary> {
        var raw = Storage.getValue(KEY_INDEX);
        if (raw instanceof Array) {
            return raw as Array<Dictionary>;
        }
        return [] as Array<Dictionary>;
    }

    function hasTrip(tripId as String) as Boolean {
        var idx = listTrips();
        for (var i = 0; i < idx.size(); i++) {
            var item = idx[i] as Dictionary;
            if (tripId.equals(item["id"] as Object?)) {
                return true;
            }
        }
        return false;
    }

    function saveTrip(trip as Dictionary) as Boolean {
        var tripId = trip["id"] as String?;
        if (tripId == null) {
            return false;
        }

        // Remove any prior copy of this trip before re-saving
        deleteTrip(tripId);

        // Enforce cap by evicting oldest trips first
        var idx = listTrips();
        while (idx.size() >= MAX_OFFLINE_TRIPS) {
            var oldest = idx[idx.size() - 1] as Dictionary;
            deleteTrip(oldest["id"] as String);
            idx = listTrips();
        }

        var meta = {
            "id" => tripId,
            "from" => trip["from"],
            "to" => trip["to"],
            "mins" => trip["mins"],
            "eta" => trip["eta"],
            "dep" => trip["dep"],
            "disr" => trip["disr"],
            "nt" => trip["nt"]
        };

        var tileIds = [] as Array<String>;
        var tiles = trip["tiles"];
        if (tiles instanceof Array) {
            var tArr = tiles as Array;
            for (var i = 0; i < tArr.size(); i++) {
                var t = tArr[i] as Dictionary;
                if (t["id"] instanceof String) {
                    tileIds.add(t["id"] as String);
                }
            }
        }

        if (!safeSet("tm_" + tripId, meta, tripId)) {
            return false;
        }
        if (!safeSet("tl_" + tripId, trip["legs"], tripId)) {
            deleteTrip(tripId);
            return false;
        }
        if (!safeSet("tp_" + tripId, trip["poly"], tripId)) {
            deleteTrip(tripId);
            return false;
        }
        if (!safeSet("tt_" + tripId, trip["tiles"], tripId)) {
            deleteTrip(tripId);
            return false;
        }

        var summary = {
            "id" => tripId,
            "to" => (trip["to"] != null) ? trip["to"] : "Saved Trip",
            "mins" => (trip["mins"] != null) ? trip["mins"] : 0,
            "eta" => (trip["eta"] != null) ? trip["eta"] : "",
            "tiles" => tileIds
        };

        // Read the list again: making room above may have deleted older trips,
        // which must not come back as entries that open nothing.
        if (!safeSet(KEY_INDEX, indexWith(summary, listTrips()), tripId)) {
            deleteTrip(tripId);
            return false;
        }
        return true;
    }

    // The new trip first, then the others.
    function indexWith(summary as Dictionary, others as Array<Dictionary>) as Array<Dictionary> {
        var out = [summary] as Array<Dictionary>;
        for (var j = 0; j < others.size(); j++) {
            if (!(summary["id"] as String).equals(others[j]["id"] as Object?)) {
                out.add(others[j]);
            }
        }
        return out;
    }

    function saveTileBitmap(tripId as String, tileId as String, bmp as Object) as Boolean {
        var key = "ti_" + tripId + "_" + tileId;
        return safeSet(key, bmp as Application.PropertyValueType, tripId);
    }

    function loadTileBitmap(tripId as String, tileId as String) as Graphics.BitmapReference? {
        var raw = Storage.getValue("ti_" + tripId + "_" + tileId);
        if (raw != null) {
            return raw as Graphics.BitmapReference;
        }
        return null;
    }

    function loadTrip(tripId as String) as Dictionary? {
        var meta = Storage.getValue("tm_" + tripId);
        if (!(meta instanceof Dictionary)) {
            return null;
        }
        var m = meta as Dictionary;
        var legs = Storage.getValue("tl_" + tripId);
        var poly = Storage.getValue("tp_" + tripId);
        var tiles = Storage.getValue("tt_" + tripId);
        return {
            "id" => tripId,
            "from" => m["from"],
            "to" => m["to"],
            "mins" => m["mins"],
            "eta" => m["eta"],
            "dep" => m["dep"],
            "disr" => m["disr"],
            "nt" => m["nt"],
            "legs" => (legs instanceof Array) ? legs : [],
            "poly" => (poly instanceof Array) ? poly : [],
            "tiles" => (tiles instanceof Array) ? tiles : [],
            "offline" => true
        };
    }

    function deleteTrip(tripId as String) as Void {
        var idx = listTrips();
        var nextIdx = [] as Array<Dictionary>;
        var tileIds = [] as Array<String>;

        for (var i = 0; i < idx.size(); i++) {
            var item = idx[i] as Dictionary;
            if (tripId.equals(item["id"] as Object?)) {
                if (item["tiles"] instanceof Array) {
                    tileIds = item["tiles"] as Array<String>;
                }
            } else {
                nextIdx.add(item);
            }
        }

        Storage.deleteValue("tm_" + tripId);
        Storage.deleteValue("tl_" + tripId);
        Storage.deleteValue("tp_" + tripId);
        Storage.deleteValue("tt_" + tripId);
        for (var j = 0; j < tileIds.size(); j++) {
            Storage.deleteValue("ti_" + tripId + "_" + tileIds[j]);
        }
        try {
            Storage.setValue(KEY_INDEX, nextIdx);
        } catch (e) {
            // Storage still full: the entry stays listed, and opening it says so.
        }
    }

    function findEvictCandidate(protectTripId as String?) as String? {
        var idx = listTrips();
        for (var i = idx.size() - 1; i >= 0; i--) {
            var cand = idx[i] as Dictionary;
            var cid = cand["id"] as String?;
            if (cid != null && (protectTripId == null || !cid.equals(protectTripId))) {
                return cid;
            }
        }
        return null;
    }

    function safeSet(key as String, val as Application.PropertyValueType, protectTripId as String?) as Boolean {
        try {
            Storage.setValue(key, val);
            return true;
        } catch (e instanceof Lang.StorageFullException) {
            // Evict oldest *other* offline trip and retry once; never evict the trip being saved.
            var victimId = findEvictCandidate(protectTripId);
            if (victimId != null) {
                deleteTrip(victimId);
                try {
                    Storage.setValue(key, val);
                    return true;
                } catch (e2) {
                    return false;
                }
            }
            return false;
        } catch (e3) {
            return false;
        }
    }
}
