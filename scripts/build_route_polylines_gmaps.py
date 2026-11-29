#!/usr/bin/env python3
"""
Option B Road-Polyline Precomputer for CholoKolkata (Bus, Auto, Ferry & Rail).

Precomputes compact Google Encoded Polylines once into assets/route_polylines.json
and ota_data/route_polylines.json so millions of users get crisp road-aligned
route lines on Google Maps with ZERO live Routes API cost per user.

Billing / Tier Strategy:
  - Chunks each route to <= 12 stops (10 intermediates max) -> Compute Routes Essentials
    (10,000 FREE/month, $5/1k after).
  - Deduplicates identical directional stop-coordinate sequences via persistent cache.
  - Metro & Ferry keep clean station/ghat polylines without driving bridge detours.
"""

import argparse
import concurrent.futures
import json
import math
import os
import re
import ssl
import statistics
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

ROOT = Path(__file__).resolve().parent.parent
BUS_PATH = ROOT / "cholo_kolkata" / "assets" / "kolkata_bus_routes.json"
AUTO_PATH = ROOT / "cholo_kolkata" / "assets" / "kolkata_auto_routes.json"
FERRY_PATH = ROOT / "cholo_kolkata" / "assets" / "kolkata_ferry_routes.json"
RAIL_PATH = ROOT / "cholo_kolkata" / "assets" / "kolkata_rail_routes.json"
COORDS_PATH = ROOT / "cholo_kolkata" / "assets" / "kolkata_stop_coords.json"

OUT_APP = ROOT / "cholo_kolkata" / "assets" / "route_polylines.json"
OUT_OTA = ROOT / "ota_data" / "route_polylines.json"
CACHE_PATH = ROOT / "scripts" / ".gmaps_routes_cache.json"


def norm_key(raw: str) -> str:
    s = re.sub(r"\([^)]*\)", " ", raw.lower())
    return re.sub(r"\s+", " ", re.sub(r"[^a-z0-9 ]", " ", s)).strip()


def haversine_km(a: Tuple[float, float], b: Tuple[float, float]) -> float:
    p = math.pi / 180.0
    v = 0.5 - math.cos((b[0] - a[0]) * p) / 2.0 + math.cos(a[0] * p) * math.cos(b[0] * p) * (1.0 - math.cos((b[1] - a[1]) * p)) / 2.0
    return 12742.0 * math.asin(math.sqrt(max(0.0, min(1.0, v))))


def decode_polyline5(encoded: str) -> List[Tuple[float, float]]:
    pts: List[Tuple[float, float]] = []
    idx, length = 0, len(encoded)
    lat = lng = 0
    while idx < length:
        for is_lng in (False, True):
            shift = result = 0
            while True:
                if idx >= length:
                    return pts
                b = ord(encoded[idx]) - 63
                idx += 1
                result |= (b & 0x1F) << shift
                shift += 5
                if b < 0x20:
                    break
            delta = ~(result >> 1) if (result & 1) else (result >> 1)
            if is_lng:
                lng += delta
            else:
                lat += delta
        pts.append((lat / 1e5, lng / 1e5))
    return pts


def encode_polyline5(pts: List[Tuple[float, float]]) -> str:
    def _enc(v: int) -> str:
        v = ~(v << 1) if v < 0 else (v << 1)
        out = []
        while v >= 0x20:
            out.append(chr((0x20 | (v & 0x1F)) + 63))
            v >>= 5
        out.append(chr(v + 63))
        return "".join(out)

    res = []
    prev_lat = prev_lng = 0
    for lat, lng in pts:
        ilat = round(lat * 1e5)
        ilng = round(lng * 1e5)
        res.append(_enc(ilat - prev_lat))
        res.append(_enc(ilng - prev_lng))
        prev_lat, prev_lng = ilat, ilng
    return "".join(res)


def _perp_dist(p: Tuple[float, float], a: Tuple[float, float], b: Tuple[float, float]) -> float:
    dx, dy = b[0] - a[0], b[1] - a[1]
    if dx == 0.0 and dy == 0.0:
        return math.hypot(p[0] - a[0], p[1] - a[1])
    t = max(0.0, min(1.0, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / (dx * dx + dy * dy)))
    return math.hypot(p[0] - (a[0] + t * dx), p[1] - (a[1] + t * dy))


def simplify_dp(pts: List[Tuple[float, float]], tol_deg: float = 0.00022) -> List[Tuple[float, float]]:
    if len(pts) <= 2:
        return pts
    keep = [False] * len(pts)
    keep[0] = keep[-1] = True
    stack = [(0, len(pts) - 1)]
    while stack:
        s, e = stack.pop()
        if e - s <= 1:
            continue
        max_d, idx = 0.0, s
        for i in range(s + 1, e):
            d = _perp_dist(pts[i], pts[s], pts[e])
            if d > max_d:
                max_d, idx = d, i
        if max_d > tol_deg:
            keep[idx] = True
            stack.append((s, idx))
            stack.append((idx, e))
    return [pts[i] for i, flag in enumerate(keep) if flag]


class RoutesApiClient:
    def __init__(self, api_key: str, cache_path: Path, max_calls: int = 8500) -> None:
        self.api_key = api_key
        self.cache_path = cache_path
        self.max_calls = max_calls
        self.calls_made = 0
        self.lock = threading.Lock()
        self.ssl_ctx = ssl.create_default_context()
        self.cache: Dict[str, str] = {}
        if cache_path.exists():
            try:
                self.cache = json.loads(cache_path.read_text(encoding="utf-8"))
            except Exception:
                self.cache = {}

    def save_cache(self) -> None:
        with self.lock:
            self.cache_path.parent.mkdir(parents=True, exist_ok=True)
            self.cache_path.write_text(json.dumps(self.cache, ensure_ascii=False), encoding="utf-8")

    def route_chunk(self, coords: List[Tuple[float, float]]) -> List[Tuple[float, float]]:
        if len(coords) < 2:
            return coords
        key = "|".join(f"{lat:.4f},{lng:.4f}" for lat, lng in coords)
        with self.lock:
            cached = self.cache.get(key)
            if cached:
                dec = decode_polyline5(cached)
                return dec if dec else coords
            if self.calls_made >= self.max_calls:
                raise RuntimeError(f"Stopped at safety budget --max-calls={self.max_calls}")

        body: Dict[str, Any] = {
            "origin": {"location": {"latLng": {"latitude": coords[0][0], "longitude": coords[0][1]}}},
            "destination": {"location": {"latLng": {"latitude": coords[-1][0], "longitude": coords[-1][1]}}},
            "travelMode": "DRIVE",
            "polylineQuality": "OVERVIEW",
        }
        if len(coords) > 2:
            body["intermediates"] = [
                {"location": {"latLng": {"latitude": lat, "longitude": lng}}, "via": True}
                for lat, lng in coords[1:-1]
            ]

        req = urllib.request.Request(
            "https://routes.googleapis.com/directions/v2:computeRoutes",
            data=json.dumps(body).encode("utf-8"),
            method="POST",
            headers={
                "Content-Type": "application/json",
                "X-Goog-Api-Key": self.api_key,
                "X-Goog-FieldMask": "routes.polyline.encodedPolyline",
            },
        )
        for attempt in range(4):
            try:
                with urllib.request.urlopen(req, timeout=20, context=self.ssl_ctx) as resp:
                    payload = json.loads(resp.read().decode("utf-8"))
                enc = (payload.get("routes") or [{}])[0].get("polyline", {}).get("encodedPolyline", "")
                with self.lock:
                    self.calls_made += 1
                    if enc:
                        self.cache[key] = enc
                        if self.calls_made % 200 == 0:
                            self.cache_path.parent.mkdir(parents=True, exist_ok=True)
                            self.cache_path.write_text(json.dumps(self.cache, ensure_ascii=False), encoding="utf-8")
                if enc:
                    return decode_polyline5(enc)
                return coords
            except urllib.error.HTTPError as e:
                err_txt = e.read().decode("utf-8", errors="replace")
                if e.code == 403:
                    raise RuntimeError(f"Routes API 403 PERMISSION_DENIED: {err_txt}")
                if e.code == 429 or e.code >= 500:
                    time.sleep(1.5 * (attempt + 1))
                    continue
                return coords
            except Exception:
                time.sleep(1.2 * (attempt + 1))
        return coords


def resolve_stops_coords(stop_names: List[str], stop_coords: Dict[str, List[float]]) -> List[Tuple[float, float]]:
    pts: List[Tuple[float, float]] = []
    for s in stop_names:
        nk = norm_key(s)
        c = stop_coords.get(nk)
        if c and len(c) >= 2:
            pt = (float(c[0]), float(c[1]))
            if not pts or haversine_km(pts[-1], pt) > 0.05:
                pts.append(pt)
    return pts


def compute_road_polyline(pts: List[Tuple[float, float]], client: Optional[RoutesApiClient]) -> Optional[str]:
    if len(pts) < 2:
        return None
    if client is None:
        return encode_polyline5(pts)

    stitched: List[Tuple[float, float]] = []
    # Chunk into overlapping groups of at most 12 points (<= 10 intermediate 'via' stops => Essentials tier)
    idx = 0
    while idx < len(pts) - 1:
        chunk = pts[idx : idx + 12]
        seg = client.route_chunk(chunk)
        if not stitched:
            stitched.extend(seg)
        else:
            stitched.extend(seg[1:] if len(seg) > 1 else seg)
        idx += 11
    return encode_polyline5(simplify_dp(stitched)) if len(stitched) >= 2 else None


def main() -> None:
    parser = argparse.ArgumentParser(description="Precompute road-aligned Google Polylines for Bus, Auto, Ferry & Rail.")
    parser.add_argument("--dry-run", action="store_true", help="Count routes & chunks with 0 API calls")
    parser.add_argument("--baseline-only", action="store_true", help="Write Ferry/Rail baseline polylines with 0 API calls")
    parser.add_argument("--limit", type=int, default=0, help="Limit road routes computed (0 = all)")
    parser.add_argument("--max-calls", type=int, default=8500, help="Safety cap on Google Routes API calls")
    args = parser.parse_args()

    stop_coords = json.loads(COORDS_PATH.read_text(encoding="utf-8"))
    bus_data = json.loads(BUS_PATH.read_text(encoding="utf-8"))
    auto_data = json.loads(AUTO_PATH.read_text(encoding="utf-8"))
    ferry_data = json.loads(FERRY_PATH.read_text(encoding="utf-8"))
    rail_data = json.loads(RAIL_PATH.read_text(encoding="utf-8"))

    out_map: Dict[str, str] = {}
    if OUT_APP.exists():
        try:
            out_map = json.loads(OUT_APP.read_text(encoding="utf-8"))
        except Exception:
            out_map = {}

    # Always generate clean waterway/track polylines for Ferry & Rail (0 API calls)
    for fr in ferry_data:
        pts = [(float(s["lat"]), float(s["lon"])) for s in fr.get("stops", []) if isinstance(s, dict) and s.get("lat") and s.get("lon")]
        if len(pts) >= 2 and fr.get("rid"):
            out_map[f"f:{fr['rid']}"] = encode_polyline5(pts)

    for corr in rail_data:
        rid = corr.get("rid", "")
        dirs = corr.get("dirs", [])
        if rid and dirs:
            pts = [(float(s["lat"]), float(s["lon"])) for s in dirs[0].get("stops", []) if isinstance(s, dict) and s.get("lat") and s.get("lon")]
            if len(pts) >= 2:
                out_map[f"t:{rid}"] = encode_polyline5(pts)

    if args.baseline_only:
        compact = json.dumps(out_map, separators=(",", ":"), ensure_ascii=False)
        OUT_APP.write_text(compact, encoding="utf-8")
        OUT_OTA.write_text(compact, encoding="utf-8")
        print(f"Wrote baseline polylines: {len(out_map)} entries (ferry+rail).")
        return

    client: Optional[RoutesApiClient] = None
    if not args.dry_run:
        api_key = os.environ.get("GOOGLE_MAPS_API_KEY", "").strip()
        if not api_key:
            raise SystemExit("ERROR: Set GOOGLE_MAPS_API_KEY environment variable first.")
        client = RoutesApiClient(api_key=api_key, cache_path=CACHE_PATH, max_calls=args.max_calls)

    # Deduplicate work across Bus and Auto routes
    work_items: List[Tuple[str, List[Tuple[float, float]]]] = []
    for _, bucket in bus_data.items():
        for rt in bucket:
            rid = rt.get("id")
            if rid is None:
                continue
            pts = resolve_stops_coords([str(s) for s in rt.get("s", [])], stop_coords)
            if len(pts) >= 2:
                work_items.append((f"b:{rid}", pts))

    for rt in auto_data:
        rid = rt.get("rid", "")
        if not rid:
            continue
        raw_pts: List[Tuple[float, float]] = []
        for s in rt.get("stops", []):
            name = s.get("n", "") if isinstance(s, dict) else str(s)
            nk = norm_key(name)
            g_pt = stop_coords.get(nk)
            if isinstance(s, dict) and s.get("lat") and s.get("lon"):
                raw_pts.append((float(s["lat"]), float(s["lon"])))
            elif g_pt and len(g_pt) >= 2:
                raw_pts.append((float(g_pt[0]), float(g_pt[1])))
        # Filter obvious GPS spike stops (> 45 km away from median on short auto corridors)
        if len(raw_pts) >= 3:
            med_lat = statistics.median(p[0] for p in raw_pts)
            med_lng = statistics.median(p[1] for p in raw_pts)
            pts = [p for p in raw_pts if haversine_km(p, (med_lat, med_lng)) <= max(35.0, float(rt.get("km") or 10) * 2.5)]
        else:
            pts = raw_pts
        if len(pts) >= 2:
            work_items.append((f"a:{rid}", pts))

    if args.limit > 0:
        work_items = work_items[: args.limit]

    if args.dry_run:
        chunks = sum(max(1, (len(pts) - 2 + 10) // 11) for _, pts in work_items)
        print(f"Total road routes: {len(work_items)}, total Essentials chunks: {chunks}, ferry+rail baseline: {len(out_map)}")
        return

    assert client is not None
    done_cnt = 0
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            futs = {pool.submit(compute_road_polyline, pts, client): k for k, pts in work_items}
            for fut in concurrent.futures.as_completed(futs):
                k = futs[fut]
                enc = fut.result()
                if enc:
                    out_map[k] = enc
                done_cnt += 1
                if done_cnt % 250 == 0 or done_cnt == len(work_items):
                    print(f"[{done_cnt}/{len(work_items)}] polylines={len(out_map)} routes_api_calls={client.calls_made}")
    finally:
        client.save_cache()

    compact = json.dumps(out_map, separators=(",", ":"), ensure_ascii=False)
    OUT_APP.write_text(compact, encoding="utf-8")
    OUT_OTA.write_text(compact, encoding="utf-8")
    print(f"DONE! Saved {len(out_map)} polylines ({len(compact)//1024} KB), live calls={client.calls_made}")


if __name__ == "__main__":
    main()
