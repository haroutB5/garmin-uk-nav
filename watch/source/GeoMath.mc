import Toybox.Lang;
import Toybox.Math;

module GeoMath {
    const EARTH_RADIUS_M = 6371000.0d;
    const DEG_TO_RAD = 0.017453292519943295d;
    const RAD_TO_DEG = 57.29577951308232d;

    function haversineMeters(lat1 as Double, lon1 as Double, lat2 as Double, lon2 as Double) as Float {
        var dLat = (lat2 - lat1) * DEG_TO_RAD;
        var dLon = (lon2 - lon1) * DEG_TO_RAD;
        var a1 = Math.sin(dLat / 2.0d);
        var a2 = Math.sin(dLon / 2.0d);
        var a = a1 * a1 + Math.cos(lat1 * DEG_TO_RAD) * Math.cos(lat2 * DEG_TO_RAD) * a2 * a2;
        var c = 2.0d * Math.atan2(Math.sqrt(a), Math.sqrt(1.0d - a));
        return (EARTH_RADIUS_M * c).toFloat();
    }

    function mercatorY(latDeg as Double) as Double {
        var clamped = latDeg;
        if (clamped > 85.0511d) {
            clamped = 85.0511d;
        } else if (clamped < -85.0511d) {
            clamped = -85.0511d;
        }
        var rad = clamped * DEG_TO_RAD;
        return Math.ln(Math.tan(Math.PI / 4.0d + rad / 2.0d));
    }

    // bbox = [minLat, minLon, maxLat, maxLon]
    // Returns [px, py] in tile coordinates (0..w, 0..h)
    function projectToTile(
        lat as Double,
        lon as Double,
        bbox as Array<Numeric>,
        w as Number,
        h as Number
    ) as Array<Number> {
        var minLat = (bbox[0] as Numeric).toDouble();
        var minLon = (bbox[1] as Numeric).toDouble();
        var maxLat = (bbox[2] as Numeric).toDouble();
        var maxLon = (bbox[3] as Numeric).toDouble();

        var lonSpan = maxLon - minLon;
        var yTop = mercatorY(maxLat);
        var yBot = mercatorY(minLat);
        var ySpan = yTop - yBot;

        if (lonSpan <= 0.0d || ySpan <= 0.0d) {
            return [w / 2, h / 2];
        }

        var x = ((lon - minLon) / lonSpan) * w.toDouble();
        var y = ((yTop - mercatorY(lat)) / ySpan) * h.toDouble();
        return [Math.round(x).toNumber(), Math.round(y).toNumber()];
    }

    function isInsideBbox(lat as Double, lon as Double, bbox as Array<Numeric>) as Boolean {
        var minLat = (bbox[0] as Numeric).toDouble();
        var minLon = (bbox[1] as Numeric).toDouble();
        var maxLat = (bbox[2] as Numeric).toDouble();
        var maxLon = (bbox[3] as Numeric).toDouble();
        return lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon;
    }

    // Numeric is a type alias, so `instanceof Numeric` does not compile.
    function isNum(v as Object?) as Boolean {
        return v instanceof Lang.Number || v instanceof Lang.Float ||
            v instanceof Lang.Double || v instanceof Lang.Long;
    }

    function formatDist(meters as Numeric) as String {
        var m = meters.toFloat();
        if (m < 1000.0f) {
            return m.toNumber().toString() + "m";
        }
        var km = m / 1000.0f;
        return km.format("%.1f") + "km";
    }

    // Black or white text, whichever reads on this line colour (Circle, Jubilee,
    // Hammersmith & City and Waterloo & City need black).
    function textOn(col as Number) as Number {
        var lum = (((col >> 16) & 0xFF) * 299 + ((col >> 8) & 0xFF) * 587 + (col & 0xFF) * 114) / 1000;
        return (lum > 150) ? 0x000000 : 0xFFFFFF;
    }

    function parseHexColor(hex as String?, fallback as Number) as Number {
        if (hex == null || hex.length() < 6) {
            return fallback;
        }
        var clean = hex;
        if (clean.substring(0, 1).equals("#")) {
            clean = clean.substring(1, clean.length());
        }
        var val = clean.toNumberWithBase(16);
        return (val != null) ? val : fallback;
    }
}
