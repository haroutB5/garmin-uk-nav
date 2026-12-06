# Garmin UK Transit Nav (Venu 3 & Forerunner)

A watch-first **Citymapper-style UK transit & offline visual navigation app** for Garmin **Venu 3 / Venu 3S** and **Forerunner** watches (`fr165`, `fr255`, `fr265`, `fr570`, `fr955`, `fr965`, `fr970`), paired with a tiny HTTPS backend and mobile "Send to Watch" PWA.

## Features
- **Start directly on your watch:** Saved Places (Home, Work, favourites), Nearby UK/London live departures, on-watch Search (`TextPicker`), or pick up a trip queued from your phone.
- **Search keyboard (0.3.1):** On round touch watches (≥ 360 px, e.g. Venu 3) *Search Place* opens your 5 most recent places first, then a QWERTY keyboard shaped to the round screen (`123` page for postcodes and numbers, keys ≥ 38 px, a short buzz per key). After 2 letters it shows up to 3 suggestions (stations, postcodes, places near you, from `/api/suggest`, 400 ms after you stop typing); tap one to plan. Button-only and smaller watches keep the native `TextPicker`.
- **Turn around (0.3.5):** when the route ahead is behind him (the route point 25 m ahead is more than 120° off his GPS course) Navigate shows a U-turn arrow and "Turn around" in the top chip, with the normal turn buzz and tone. It is quick at Start and right after a reroute (2 fixes, ~5 m), otherwise it needs a sustained wrong-way stretch (3 fixes, ~20 m); it clears after 2 fixes heading along the route (within 60°). Standing still keeps the current state (no compass: on a wrist it points across the body). When the destination is under 150 m away in a straight line, behind him, and the route left is more than twice that, a note shows the destination's name and "N m behind you" with an arrow, once per approach and with one soft tap: the map may have no path that way, so the route and the turn chip are unchanged. Thresholds: `TA_*` / `DB_*` in `watch/source/NavLogic.mc`.
- **Home & Work quick picks (0.3.4):** Home and Work are the first main-menu items (under a queued "Phone:" trip). A set slot shows its place and one tap plans the trip; an unset one says "Tap to set" and opens Search Place. Change or clear either from *Home & Work* (works with touch or buttons). They live on the server as favourites with the fixed ids `home` and `work` (`/api/places`) and show in the PWA with a Set-as-Home/Work option. On the "You've arrived" screen one tap (or one Select/Start press) ends the trip and exits the app.
- **Version on Home (0.3.1):** the app version (e.g. `v0.3.1`) is shown small under the title, so you can tell which build is on the watch.
- **Map offline fallback (0.3.1):** if the Navigate map image fails twice, the route line and your arrow keep being drawn natively with a small "Map offline" chip; the map retries in the background. Before the first GPS fix the map shows the streets around the start of the walk instead of a black screen.
- **No clipped text (0.3.1):** lines on the round screen are drawn in the largest font that fits the circle at their height, shortened or wrapped onto two lines; they only scroll if nothing else fits.
- **Offline street map while walking (0.3.2):** at Start the watch downloads the streets within about 150 m of the walk (about 10 KB per km, street names included) and draws them itself, full screen and rotated to your heading, so walking and turning need no Bluetooth requests at all. The arrow and map glide between GPS fixes. When you go off route it reroutes (with the new streets in the same answer, "Updating map" meanwhile); with no connection it points you "Back to route" and retries when the phone is back. A small chip at the top shows the next turn and its distance, street names sit on the map along the roads (next turn's street, the one you're on, and a cross street or two), and the bottom strip keeps the arrival time and next leg.
- **Citymapper-style Journey View:** Official UK transit line colour badges, live countdowns, direction/platform, stop counts, alighting stop, and walking turns.
- **Navigate (turn-by-turn, 0.3.0):** Press **Start** on the journey screen. A banner shows the next turn arrow, the live distance and the street; the map below follows you heading-up; the bottom strip shows arrival time, time and distance left (tap for a next-turn preview). Alerts (vibrate, tone, backlight) fire at about 100 m, 25 m and at the turn. On the train it counts down stops by GPS (timetable underground) and buzzes one stop before you get off, then carries on into the next walk. More than ~40 m off the route for ~10 s (so GPS jitter doesn't count) reroutes from where you are. Continuous GPS runs only while Navigate is open.
- **Overview map pages:** Dark-mode map tiles pre-rendered with coloured route polylines and overlaid natively with your live GPS blue dot, heading tick, distance-to-next-turn pill, and vibration alerts (`100m` / `25m`).
- **One-Tap Offline Mode (Underground & Airplane Mode):** Downloads the full itinerary, polyline, and 3–6 route map tiles into watch flash storage (`Application.Storage`). Keeps tracking GPS above ground and lets you step through stops underground.
- **Type on your phone instead:** Open the "Send to Watch" page on your phone, type the destination there and press Send. The trip appears at the top of the watch's home menu as **Phone: <destination>** the next time the app opens or you pick Refresh.
- **Mobile "Send to Watch" PWA:** Dark-mode mobile web page with Android **Web Share Target** so you can share any place from Google Maps or Citymapper straight to your watch.
- **Multi-Watch Support:** Same Monkey C codebase works on touch + 2-button watches (Venu 3) and 5-button watches (Forerunner AMOLED & MIP), adapting screen size (`260×260` through `454×454`) automatically.

---

## Architecture

```
Garmin Watch (Monkey C) <--BT/Garmin Connect--> HTTPS Backend (Node + sharp) --> TfL Unified API (free)
                                                       ^                     --> Google Routes v2 (optional UK-wide)
Mobile Browser / PWA (Send to Watch) ------------------+                     --> OpenStreetMap dark tiles (cached)
```

- **London & TfL coverage:** Works out of the box with **£0 / zero API keys** using the free **TfL Unified API** + **Postcodes.io** + **OpenStreetMap** tiles (auto-styled to AMOLED dark mode server-side).
- **Rest of UK (National Rail & regional buses):** Add an optional `GOOGLE_MAPS_API_KEY` (Google Routes API v2 free monthly tier covers single-user usage easily).

---

## Option A: Self-Host with Docker / Coolify (Default)

This repo includes `docker-compose.coolify.yml` + `Dockerfile.tailscale` + `tailscale/serve.json` for 24/7 zero-cost self-hosting with automatic Tailscale Funnel HTTPS and local disk caching (`/data`).

1. Create a Coolify Docker Compose stack pointing at `docker-compose.coolify.yml`.
2. Set environment variables in Coolify:
   - `WATCH_API_TOKEN` — generate a strong random secret (`openssl rand -hex 24`)
   - `TS_AUTHKEY` — reusable Tailscale auth key (for the Tailscale Funnel sidecar)
   - `PUBLIC_BASE_URL` — e.g. `https://uknav.tailededb2.ts.net`
   - `TFL_APP_KEY` *(optional)* — free TfL API key for higher rate limits
   - `GOOGLE_MAPS_API_KEY` *(optional)* — enables UK-wide National Rail & regional bus routing outside London
3. Deploy and verify `GET https://<your-host>/api/health` returns `{"ok":true,...}`.

---

## Option B: Fork & Deploy to Vercel (Easy Setup for Friends)

If you forked this repo and want a quick hosted backend on **Vercel**:

1. **Fork** this repository on GitHub.
2. Go to [vercel.com/new](https://vercel.com/new) → import your fork → set **Root Directory** to `server`.
3. Add Environment Variables in Vercel:
   - `WATCH_API_TOKEN` — any strong secret you choose (`openssl rand -hex 24`)
   - `PUBLIC_BASE_URL` — your Vercel URL, e.g. `https://garmin-uk-nav.vercel.app`
   - *(Optional, recommended on Vercel for persistent favourites across cold starts)* `UPSTASH_REDIS_REST_URL` and `UPSTASH_REDIS_REST_TOKEN` (free tier)
   - *(Optional)* `TFL_APP_KEY` and `GOOGLE_MAPS_API_KEY`
4. Click **Deploy**.
5. Open `https://<your-vercel-url>/` on your phone → enter your `WATCH_API_TOKEN` in Settings → add your Home/Work favourites → install to Home Screen as a PWA.

---

## Build & Sideload the Garmin Watch App

### 1. Install Garmin Connect IQ SDK (One-Time)
- **macOS / Windows / Linux GUI:** Download the [Connect IQ SDK Manager](https://developer.garmin.com/connect-iq/sdk/), sign in with a free Garmin account, install **SDK 9.3.0** (or ≥ 7.4.3), and download your watch device profile (e.g. `venu3`, `fr265`, `fr965`).
- **Linux CLI (headless):**
  ```bash
  # Install connect-iq-sdk-manager (https://github.com/lindell/connect-iq-sdk-manager-cli)
  connect-iq-sdk-manager agreement accept
  connect-iq-sdk-manager login
  connect-iq-sdk-manager sdk download 9.3.0
  connect-iq-sdk-manager sdk set 9.3.0
  connect-iq-sdk-manager device download -d venu3 -d fr265 -d fr965
  ```

### 2. Generate Your Developer Signing Key (One-Time, Never Commit)
```bash
mkdir -p ~/.config/garmin-ciq && chmod 700 ~/.config/garmin-ciq
openssl genrsa -out ~/.config/garmin-ciq/developer_key.pem 4096
openssl pkcs8 -topk8 -inform PEM -outform DER \
  -in ~/.config/garmin-ciq/developer_key.pem \
  -out ~/.config/garmin-ciq/developer_key.der -nocrypt
chmod 400 ~/.config/garmin-ciq/developer_key.*
```

### 3. Access key and server URL (app settings)
The watch app reads two settings, editable in the **Connect IQ** phone app (or Garmin Express) under *UK Transit Nav → Settings*:

| Setting | Property | Notes |
|---|---|---|
| **Access key** | `apiToken` | The backend's `WATCH_API_TOKEN`. Empty by default in store builds. |
| **Server URL (optional)** | `baseUrl` | Defaults to the live server. Only `https://` URLs are used. |

A setting that is filled in wins; when it is empty the app falls back to the value baked in at build time (`Config.mc`). Settings are re-read as soon as they change (`onSettingsChanged`). With no key at all the watch shows **"Access key needed — Set Access key in Connect IQ app"** instead of making requests that would fail with 401.

### 4a. Cable build (sideload, key baked in)
For testing on your own watch today. The key is passed via environment variables, so git stays clean:
```bash
cd watch
WATCH_BASE_URL="https://your-backend-url" \
WATCH_API_TOKEN="your-secret-token" \
./build.sh venu3 fr265
```
`build.sh` restores `Config.mc` afterwards (empty token). Then sideload:
- Plug the watch in over USB.
- Copy `watch/bin/uknav-<device>.prg` into the watch's `GARMIN/APPS/` folder (or on Linux run `./sideload.sh bin/uknav-venu3.prg`).
- Unplug: the watch verifies and installs **UK Transit Nav**.

### 4b. Store build (Connect IQ Store private beta)
Store packages **never** contain the access key: each tester enters it in the app settings.
```bash
cd watch
./release.sh            # bumps the patch version (0.2.0 -> 0.2.1) and exports bin/uknav-<version>.iq
./release.sh minor      # or: major | 0.4.0 | --no-bump
# Optional leak check: fails if the key is found anywhere inside the .iq
UKNAV_VERIFY_TOKEN="the-key" ./release.sh --no-bump
```
`release.sh` refuses to build if `Config.mc` has a non-empty `DEFAULT_API_TOKEN`, builds every product in `manifest.xml` (release mode, `monkeyc -e -r`) and signs with the same developer key as cable builds.

**Versioning:** the version lives in `manifest.xml` (`<iq:application version="X.Y.Z">`, which the store compares) and `resources/strings/strings.xml` (`AppVersion`, shown on the watch). `release.sh` keeps both in step. Every upload needs a higher version. Never change the app `id` in `manifest.xml`, or the store treats it as a different app.

**Private beta upload flow:**
1. Run `./release.sh` and commit the version bump.
2. Sign in to the [Connect IQ developer dashboard](https://apps.garmin.com/developer/dashboard).
3. First time: *Upload an app* → choose `bin/uknav-<version>.iq` → tick **Beta app** so it is not publicly listed (a beta app is only offered to the Garmin account that uploaded it, so upload with the same account the watch is paired to) → fill in the listing and submit. Later releases: open the app → *Upload a new version* → choose the new `.iq`.
4. Once Garmin approves it, install it from the Connect IQ phone app. Updates then arrive over Bluetooth.
5. In the Connect IQ app, open *UK Transit Nav → Settings* and paste the **Access key** once. It survives later updates.
6. Remove any sideloaded copy (`GARMIN/APPS/UKNAV.PRG`) first so you don't have two copies of the app.

**Adding a watch model:** add the `<iq:product>` to `manifest.xml`, download its profile (`connect-iq-sdk-manager device download -d <id>`), and add a `<id>.resourcePath` line to `monkey.jungle` pointing at the launcher icon of its size (see the device's `compiler.json` → `launcherIcon`). Icons are rendered from `art/launcher_icon.svg`, e.g. `rsvg-convert -w 70 -h 70 art/launcher_icon.svg -o resources-launcher/70/drawables/launcher_icon.png`.

---

## Watch Controls
| Action | Venu 3 (Touch + 2 Buttons) | Forerunner (5 Buttons) |
|---|---|---|
| Scroll legs / stops / map tiles | Swipe up/down | Up / Down buttons |
| Start Navigate (journey screen) | Tap **Start** / Top button | Start (top-right) button |
| Navigate: next-turn preview | Tap | Start button |
| Navigate: skip to next / previous leg | Swipe up/down | Up / Down buttons |
| Trip Actions (Overview map, Save Offline, Refresh) | Long-press / Menu | Hold Up (Menu) |
| Back | Bottom button / Swipe right | Back (bottom-right) |
| Search keyboard: delete all | Hold ⌫ | (TextPicker) |
| Search keyboard: plan | Tap **Go** or a suggestion | (TextPicker) |

---

## Local Development & Tests
```bash
cd server
env -u NODE_ENV pnpm install
env -u NODE_ENV pnpm test
env -u NODE_ENV pnpm typecheck
```
