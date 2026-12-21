# Garmin UK Nav — Shared API Contract (`server/` ↔ `watch/`)

All watch endpoints return **compact UTF-8 JSON** strictly within the Garmin Connect IQ memory budget (**≤ 8 KB per JSON response**). Coordinates are `[lat, lon]` rounded to 5 decimal places (~1.1 m).

## Authentication
- All `/api/*` endpoints (except `/api/health` and PWA static assets `/`, `/sw.js`, `/manifest.webmanifest`) require authentication when `WATCH_API_TOKEN` is set.
- JSON requests accept either `X-Api-Key: <token>` header or `?k=<token>` query param.
- `/api/map-tile` accepts either `?t=<hmac>` (HMAC-SHA256 hex prefix of `tripId:tileId:w:h:colors` using `WATCH_API_TOKEN`, valid without leaking the raw token) OR `X-Api-Key` / `?k=<token>`.
- Fail closed: missing/invalid token returns `401 {"err":"unauthorized"}`.

## Endpoints

### `GET /api/health`
Public health check (no auth):
```json
{ "ok": true, "service": "garmin-uk-nav", "version": "0.1.0" }
```

### `GET /api/home?lat=<f>&lon=<f>` (Budget: ≤ 3 KB)
Returns the saved Home and Work places, the other favourites, and the currently queued "Send to Watch" trip (if any).
`home` and `work` are `null` until set; `favs` never repeats them (0.3.4).
```json
{
  "favs": [
    { "id": "gym_ab12", "n": "Gym", "q": "N1 9GU", "lat": 51.53, "lon": -0.12 }
  ],
  "home": { "id": "home", "n": "SW1A 1AA", "q": "SW1A 1AA", "lat": 51.50101, "lon": -0.14159 },
  "work": null,
  "queued": {
    "id": "trp_abc123",
    "to": "King's Cross",
    "mins": 28,
    "eta": "14:22",
    "sum": "Victoria • 6 stops",
    "at": 1732968000
  }
}
```
`queued` is `null` if none is queued.

### `GET /api/nearby?lat=<f>&lon=<f>` (Budget: ≤ 6 KB)
Returns up to 6 nearest UK/London transit stops with up to 3 live departures each.
```json
{
  "stops": [
    {
      "id": "940GZZLUOXC",
      "n": "Oxford Circus",
      "m": "tube",
      "dist": 140,
      "deps": [
        { "ln": "Victoria", "c": "0098D4", "dir": "Brixton", "min": 2, "plat": "SB 6" }
      ]
    }
  ]
}
```
Modes `m`: `"tube"`, `"elizabeth"`, `"overground"`, `"dlr"`, `"bus"`, `"rail"`, `"tram"`, `"walk"`.

### `GET /api/plan?from=<lat,lon|query>&to=<lat,lon|query>&mode=transit|walk|cycle[&near=<lat,lon>]` (Budget: ≤ 4 KB)
**When the journey planners do not answer (0.5.0)** `/api/plan`, `/api/queue`, `/api/nearby` and place lookups return `503 {"err":"upstream"}` instead of "no route" or "no stops".

Plans a UK journey (TfL Unified API for London/TfL + Google Routes API v2 or OSRM fallback for UK-wide), caches the full trimmed trip server-side for 30 min, and returns up to 3 options.

**Place lookup near the caller.** When one end is a `lat,lon` (the watch always sends its position as `from`), the text end is resolved near that point: a TfL station (StopPoint search, tube/rail/DLR/Overground/Elizabeth/tram) within 50 km wins, then an OpenStreetMap place within 50 km, then a TfL bus stop within 50 km. A nearby street or bus stop whose name only *contains* the query (e.g. "Leeds Road" for "Leeds") is used only if nothing UK-wide matches. Only if nothing is near does the lookup fall back to UK-wide OpenStreetMap. Postcodes always go to postcodes.io. When both ends are text, pass `near=<lat,lon>` to get the same bias. Example: from Oxford Circus, `to=Kings Cross` resolves to King's Cross & St Pancras International, not the Kings Cross hamlet in Buckinghamshire.

```json
{
  "to": "King's Cross St. Pancras",
  "opts": [
    {
      "id": "trp_abc123",
      "mins": 24,
      "eta": "14:18",
      "walkM": 420,
      "legs": [
        { "m": "walk", "ln": "Walk", "c": "8E9AAF" },
        { "m": "tube", "ln": "Victoria", "c": "0098D4" }
      ],
      "disr": false
    }
  ]
}
```

### `GET /api/trip/:id?w=454&h=454&colors=64[&np=160][&fresh=1]` (Budget: ≤ 8 KB)
- `np` (0.5.0): walking points this watch can take per trip; without it (builds up to 0.4.1) the answer keeps 70.
- `fresh=1` (0.5.0): a trip planned more than 8 minutes ago is planned again, and the answer has a new `id`. Without it the stored trip comes back as it was.
- All turns are kept; when the answer is too big, stop names and shape points go first (0.5.0).

Returns the full watch-ready compact itinerary, walking waypoints, simplified route polyline, and signed offline map tile descriptors.
```json
{
  "id": "trp_abc123",
  "from": "Current location",
  "to": "King's Cross St. Pancras",
  "mins": 24,
  "eta": "14:18",
  "dep": "13:54",
  "disr": null,
  "legs": [
    {
      "m": "walk",
      "ln": "Walk",
      "c": "8E9AAF",
      "mins": 5,
      "dist": 380,
      "from": "Current location",
      "to": "Oxford Circus",
      "dep": "13:54",
      "arr": "13:59",
      "dir": "Head north on Regent St",
      "plat": "",
      "stops": [],
      "turns": [
        [51.51420, -0.14190, "Left onto Oxford St", 180],
        [51.51522, -0.14185, "Enter Oxford Circus", 200]
      ]
    },
    {
      "m": "tube",
      "ln": "Victoria",
      "c": "0098D4",
      "mins": 8,
      "dist": 2900,
      "from": "Oxford Circus",
      "to": "King's Cross St. Pancras",
      "dep": "14:01",
      "arr": "14:09",
      "dir": "Walthamstow Central",
      "plat": "Northbound",
      "stops": ["Warren Street", "Euston", "King's Cross St. Pancras"],
      "turns": []
    }
  ],
  "poly": [[51.51420, -0.14190], [51.51522, -0.14185], [51.53080, -0.12380]],
  "tiles": [
    {
      "id": "ov",
      "lbl": "Overview",
      "leg": -1,
      "bbox": [51.51000, -0.15000, 51.53500, -0.11500],
      "url": "/api/map-tile?tripId=trp_abc123&tileId=ov&w=454&h=454&colors=64&t=<hmac>"
    }
  ]
}
```
- `bbox` is `[minLat, minLon, maxLat, maxLon]` representing the exact Web Mercator bounds of the `w × h` PNG returned by `url`.
- The watch projects any GPS `(lat, lon)` onto pixel `(x, y)` using standard Web Mercator `mercY(lat) = ln(tan(pi/4 + lat*pi/360))`:
  - `x = (lon - minLon) / (maxLon - minLon) * w`
  - `y = (mercY(maxLat) - mercY(lat)) / (mercY(maxLat) - mercY(minLat)) * h`
- Maximum 5 tiles per trip (`ov` overview + up to 4 zoomed segment tiles for start/walking/interchange/destination).
- Trips are kept for **3 hours** after planning.

#### Navigate fields (0.3.0)
- **Turns** are `[lat, lon, text, distM, typ, mod, street]`. Watch 0.2.0 reads only the first four, so the payload stays backward-compatible.
  - `typ`: `dep` | `turn` | `cont` | `rb` (roundabout) | `fork` | `merge` | `end` | `arr` (arrival point, always last on a walking leg).
  - `mod`: `l` | `r` | `sl` | `sr` | `shl` | `shr` | `u` | `s` | `''` (picks the banner arrow).
  - `street`: the short street name after the manoeuvre (`"Oxford St"`), at most 24 chars; `"Station entrance"` for TfL entrance steps.
  - Straight "continue" steps are folded into the previous turn; at most 14 turns per leg (10 when the trip must shrink to fit 8 KB).
- **`p`** (per leg): the leg geometry as a delta-encoded polyline `[lat0·1e5, lon0·1e5, dLat1, dLon1, …]` (integers, 1e-5° ≈ 1.1 m). Walking legs keep up to 70 points (5 m tolerance); transit legs up to 24.
- **`sp`** (transit legs): the coordinates of each stop in `stops`, in the same delta encoding. It is omitted when TfL doesn't return them all; the watch then counts stops by timetable.
- **`nt`** (trip): the 16-hex signature for `/api/nav-tile` (`HMAC(token, "nav:" + tripId)`), because image requests can't send headers.
- Walking geometry comes from TfL Journey Planner (transit) or OSRM foot routing (`routing.openstreetmap.de/routed-foot`, override `OSRM_FOOT_URL` / `OSRM_BIKE_URL`).

### `GET /api/suggest?q=<text>&near=<lat,lon>` (Budget: ≤ 2 KB)
Search-as-you-type for the watch keyboard (0.3.1). Fewer than 2 characters returns `{"s":[]}`.
Returns at most 4 items: `l` is the label to show, `q` the value to pass as `to` on `/api/plan`, `k` the kind (`t` station, `p` postcode, `o` other place).
Sources: postcodes.io autocomplete (sorted by distance from `near`), TfL stations (nearby first), Photon (OSM). Cached 10 min per query and ~1 km grid; empty answers are not cached.
```json
{ "s": [ { "l": "London Bridge", "q": "51.50503,-0.08624", "k": "t" }, { "l": "SE1 9SG", "q": "SE1 9SG", "k": "p" } ] }
```
`/api/plan` also takes `toName=<label>` (≤ 40 chars): the name the watch shows for the destination when `to` is a coordinate from a suggestion.

### `GET /api/nav-tile?lat&lon&hdg&z&w&h&ay&sw&top&trip&leg&t=<nt>` (Budget: ≤ 25 KB PNG)
Since 0.3.2 only a fallback: the watch asks for it when the corridor download failed, and never because the heading changed.
Heading-up following map for the Navigate screen. The walker sits at `(w/2, ay)` and `hdg` (degrees, 0–359) points up.
- `z` 14–18 (default 17, ≈ 0.74 m/px in London); `w` 120–480 (454); `h` 80–480 (260); `ay` defaults to `0.75·h`.
- `sw` / `top`: the screen width and the tile's top offset on the round screen, used to mask the corners outside the circle.
- `leg`: highlights that leg's route (cyan for walking); other legs are drawn thin.
- Auth: `trip` + `t=<nt>`, or `X-Api-Key`. It still renders after the trip expires (without a route).
- Dark base: OSM tiles graded into four tones (ground, buildings, streets, major roads; pedestrian, living and service streets count as streets, which are widened by 1 px), then the route is drawn without dimming the base, the tile rotated and cropped, and quantised to ≤ 25 KB (typically 5–9 KB).
- Before the first GPS fix the watch asks for the tile centred on the start of the walk, heading along the route.
- Request log (0.3.1): every `/api/*` request except `/api/health` is logged as `[req] GET /api/nav-tile 200 8106B 142ms ua="…"` (no query string, so no signatures or positions). Turn it off with `REQUEST_LOG=0`.

### `GET /api/nav-corridor?trip=<id>[&leg=<n>][&at=<lat,lon>][&have=<cells>]` (Budget: ≤ 14 KB per page)
Street geometry for the Navigate map (0.3.2). The watch downloads it once at Start and draws it itself, so walking and turning on route make **no requests**. Requires `X-Api-Key`.
```json
{ "z": 17, "c": [[65501, 43712, "?E??_OY@cNCC…", "?C_@G…"], [65502, 43712, "…"], "…"], "nm": ["Park Ln", "Station Rd", "…"], "more": 0 }
```
- **Cells** are z17 slippy tiles (~190 m in London) within 150 m of the trip's walking and cycling legs (from `leg` on), nearest the start first. `at=` instead asks for the cells within 250 m of that point (the walker is near the edge of what the watch holds).
- **`c`**: `[x, y, enc]` per cell. `enc` is ASCII (chars 63–126, the Google-polyline varint alphabet) of zig-zag integers: per line `cls n x0 y0 dx1 dy1 …`, with points in z17 world pixels relative to the cell's corner (0–256; one unit is one screen pixel at Navigate's zoom), simplified to 1.5 px. `cls`: 0 major road, 1 street, 2 path/footway/steps, 3 surface railway. Service roads, tunnels and platforms are left out.
- **Street names** (4th entry, only on cells with named streets): the same encoding, per line `name n x0 y0 dx1 dy1 …`, where `name` indexes the page's **`nm`** table (each name once per page, already shortened: Street → St, Road → Rd, Lane → Ln…), simplified to 4 px. Only named roads, streets and paths; never railways, tunnels, platforms or numeric way refs. The watch places at most four labels from these: the next turn's street, the current street and one or two streets crossing the route ahead.
- **`have`**: comma list of cells the watch already holds, as `base36(x).base36(y)` (max 200); they are not sent again.
- **`more`**: 1 when the page hit 14 KB; the watch asks again with `have` updated. `miss`: cells that could not be built (street source down); the watch then falls back to the raster `/api/nav-tile`.
- Source: OpenFreeMap vector tiles (OpenMapTiles `transportation` and `transportation_name` layers, z14), cached on disk 30 days (`${DATA_DIR}/vtiles`), built cells cached in `${DATA_DIR}/corridor`. Override with `CORRIDOR_TILEJSON_URL` or `CORRIDOR_TILE_URL_TEMPLATE`; `CORRIDOR_BUFFER_M` (150) and `CORRIDOR_EPS` (1.5) tune the size. Croydon → East Croydon (1.26 km of walking): 22 cells, 13.2 KB with 67 street names (10 KB without), about 10 KB per km.

### `GET /api/reroute?from=<lat,lon>&trip=<id>&leg=<n>[&to=<lat,lon>&name=<s>&mode=walk|cycle][&hdg=<deg>][&np=160]` (Budget: ≤ 6 KB, ≤ 13 KB with `cor`)
New foot route from the walker's position to the end of a **walking** leg (OSRM). Requires `X-Api-Key`.
```json
{ "leg": 2, "mins": 4, "dist": 310, "arr": "14:13", "turns": [[51.53, -0.12, "Head along Pentonville Rd", 120, "dep", "", "Pentonville Rd"], "…"], "p": [5153080, -12380, "…"] }
```
- The stored trip is updated, so a later `/api/trip/:id` or nav tile shows the new route.
- `have=<cells>` (0.3.2): the answer also carries `cor`, a `/api/nav-corridor` page (what is left of the 13 KB) of the new route's cells the watch doesn't hold yet, so the map is right as soon as the new route shows. With `more: 1` the watch fetches the rest from `/api/nav-corridor`.
- `hdg` (0.5.0): the way he is walking, 0–359, sent only while moving. The route that carries on that way is used when it is at most 25 % longer than the shortest one, and never more than 120 m longer.
- `400` for missing input or a transit leg; `502` when no route is found.

### `GET /api/map-tile?tripId=<id>&tileId=<tileId>&w=454&h=454&colors=64&t=<hmac>` (Budget: ≤ 35 KB PNG)
- Returns `Content-Type: image/png` directly (no redirect, no extra bytes).
- Renders OpenStreetMap raster tiles (styled to AMOLED dark mode server-side, or a custom `MAP_TILE_URL_TEMPLATE`) cached locally in `${DATA_DIR}/tiles/osm/`, composites to `w × h` with round-watch corner masking, draws the route polyline (official line hex colours) + start/change/end markers via SVG overlay, and quantizes to `colors` (default `64`, clamped `16..128`).

### PWA Management Endpoints
- `GET /api/favourites` — `{ "favs": [...], "home": {...}|null, "work": {...}|null }` (`favs` leaves out Home and Work)
- `POST /api/favourites` — `{ "n": "Home", "q": "SW1A 1AA", "lat": 51.501, "lon": -0.141 }` (auto-geocodes if `lat`/`lon` omitted; add `"near": "lat,lon"` to resolve the query near that point)
- `DELETE /api/favourites/:id` — remove favourite
- `GET /api/places` — `{ "home": {...}|null, "work": {...}|null }`
- `POST /api/places/home` and `POST /api/places/work` (0.3.4) — body as for `POST /api/favourites` (`n`, `q`, optional `lat`/`lon`/`near`; geocodes when no coordinates). Stored as a favourite with the fixed id `home` / `work`, replacing any earlier one. `404 unknown_slot`, `400 missing_fields | geocode_failed`. The watch uses this.
- `DELETE /api/places/home` and `DELETE /api/places/work` — clears the slot (`200` even when it was already empty).
- `POST /api/favourites` refuses the ids `home` and `work` (`400 reserved_id`).
- `POST /api/queue` — `{ "from": "lat,lon or query", "to": "query or lat,lon", "mode": "transit", "near": "lat,lon (optional)" }` — plans the trip (same near-caller place lookup as `/api/plan`) and sets it as the watch's `queued` trip.
- `DELETE /api/queue` — clears the queued trip.
- `GET /share?title=&text=&url=` — Web Share Target handler on the PWA that extracts a place/postcode/Google Maps or Citymapper share URL and pre-fills "Send to Watch".
