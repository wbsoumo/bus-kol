#!/usr/bin/env python3
"""
Refines transit coordinates from town/locality centers to exact roadside
Google Maps Bus Stops / Bus Stands / Transit Stations using Places API (New)
Text Search Pro (5,000 FREE/month with essentials/pro FieldMask).

Safety guarantees:
  - Uses current corridor-verified coordinate as tight circle bias (3.5-5 km).
  - Never accepts cross-district jumps (> 3.5 km in city, > 5.0 km in district).
  - Prefers bus_stop / bus_station / transit_depot / transit_station / subway_station
    and penalizes travel_agency / unrelated businesses.
  - Persistent disk cache + hard --max-calls budget (<= 2500 << 5000 free/mo).
"""

import argparse
import concurrent.futures
import json
import math
import os
import re
import ssl
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

ROOT = Path(__file__).resolve().parent.parent
BUS_PATH = ROOT / "cholo_kolkata" / "assets" / "kolkata_bus_routes.json"
COORDS_COMPACT = ROOT / "cholo_kolkata" / "assets" / "kolkata_stop_coords.json"
COORDS_PRETTY = ROOT / "cholo_kolkata" / "assets" / "kolkata-corrected-reviewed.json"
COORDS_OTA = ROOT / "ota_data" / "kolkata_stop_coords.json"
CACHE_PATH = ROOT / "scripts" / ".gmaps_places_busstop_cache.json"
REPORT_PATH = ROOT / "scripts" / "places_refine_report.json"


def norm_key(raw: str) -> str:
    s = re.sub(r"\([^)]*\)", " ", raw.lower())
    return re.sub(r"\s+", " ", re.sub(r"[^a-z0-9 ]", " ", s)).strip()


def haversine_km(a: Tuple[float, float], b: Tuple[float, float]) -> float:
    p = math.pi / 180.0
    v = (
        0.5
        - math.cos((b[0] - a[0]) * p) / 2.0
        + math.cos(a[0] * p) * math.cos(b[0] * p) * (1.0 - math.cos((b[1] - a[1]) * p)) / 2.0
    )
    return 12742.0 * math.asin(math.sqrt(max(0.0, min(1.0, v))))


def is_kolkata_box(pt: Tuple[float, float]) -> bool:
    return 22.38 <= pt[0] <= 22.76 and 88.24 <= pt[1] <= 88.55


def build_display_names() -> Dict[str, str]:
    counts: Dict[str, Dict[str, int]] = {}
    if BUS_PATH.exists():
        bus = json.loads(BUS_PATH.read_text(encoding="utf-8"))
        for _, bucket in bus.items():
            for rt in bucket:
                for raw in rt.get("s", []):
                    nk = norm_key(str(raw))
                    if nk:
                        d = counts.setdefault(nk, {})
                        d[str(raw).strip()] = d.get(str(raw).strip(), 0) + 1
    out: Dict[str, str] = {}
    for nk, freq in counts.items():
        out[nk] = max(freq.items(), key=lambda kv: kv[1])[0]
    return out


class PlacesBusClient:
    def __init__(self, api_key: str, cache_path: Path, max_calls: int = 2500) -> None:
        self.api_key = api_key
        self.cache_path = cache_path
        self.max_calls = max_calls
        self.calls_made = 0
        self.lock = threading.Lock()
        self.ssl_ctx = ssl.create_default_context()
        self.cache: Dict[str, Any] = {}
        if cache_path.exists():
            try:
                self.cache = json.loads(cache_path.read_text(encoding="utf-8"))
            except Exception:
                self.cache = {}

    def save_cache(self) -> None:
        with self.lock:
            self.cache_path.parent.mkdir(parents=True, exist_ok=True)
            self.cache_path.write_text(json.dumps(self.cache, ensure_ascii=False), encoding="utf-8")

    def search_bus_stop(self, display_name: str, center: Tuple[float, float], radius_m: float) -> List[Dict[str, Any]]:
        ck = f"pbus::{display_name}::{center[0]:.3f},{center[1]:.3f}"
        with self.lock:
            if ck in self.cache:
                return self.cache[ck]
            if self.calls_made >= self.max_calls:
                raise RuntimeError(f"Stopped at safety budget --max-calls={self.max_calls}")

        low = display_name.lower()
        if any(w in low for w in ("bus stand", "bus stop", "stand", "depot", "terminus", "ghat", "station", "more")):
            q = f"{display_name}, West Bengal"
        else:
            q = f"{display_name} bus stop, West Bengal"

        body = {
            "textQuery": q,
            "regionCode": "IN",
            "maxResultCount": 5,
            "locationBias": {
                "circle": {
                    "center": {"latitude": center[0], "longitude": center[1]},
                    "radius": radius_m,
                }
            },
        }
        req = urllib.request.Request(
            "https://places.googleapis.com/v1/places:searchText",
            data=json.dumps(body).encode("utf-8"),
            method="POST",
            headers={
                "Content-Type": "application/json",
                "X-Goog-Api-Key": self.api_key,
                # Text Search Pro SKU only (5,000 FREE/month)
                "X-Goog-FieldMask": "places.id,places.displayName,places.location,places.types,places.formattedAddress",
            },
        )
        for attempt in range(3):
            try:
                with urllib.request.urlopen(req, timeout=20, context=self.ssl_ctx) as resp:
                    payload = json.loads(resp.read().decode("utf-8"))
                places = [
                    {
                        "name": p.get("displayName", {}).get("text", ""),
                        "types": p.get("types", []),
                        "lat": p["location"]["latitude"],
                        "lng": p["location"]["longitude"],
                        "addr": p.get("formattedAddress", ""),
                    }
                    for p in payload.get("places", [])
                    if "location" in p
                ]
                with self.lock:
                    self.calls_made += 1
                    self.cache[ck] = places
                    if self.calls_made % 100 == 0:
                        self.cache_path.parent.mkdir(parents=True, exist_ok=True)
                        self.cache_path.write_text(json.dumps(self.cache, ensure_ascii=False), encoding="utf-8")
                return places
            except urllib.error.HTTPError as e:
                txt = e.read().decode("utf-8", errors="replace")
                if e.code == 403:
                    raise RuntimeError(f"Places API 403: {txt}")
                if e.code == 429 or e.code >= 500:
                    time.sleep(1.5 * (attempt + 1))
                    continue
                return []
            except Exception:
                time.sleep(1.0 * (attempt + 1))
        return []


TRANSIT_STRONG_TYPES = {"bus_stop", "bus_station", "transit_station", "transit_depot", "subway_station", "light_rail_station", "train_station", "ferry_terminal"}
TRANSIT_SOFT_TYPES = {"transportation_service"}
BAD_COMMERCIAL_TYPES = {"travel_agency", "lodging", "restaurant", "store", "shopping_mall", "school", "hospital", "doctor", "bank", "atm", "real_estate_agency"}


def pick_best_bus_stop(
    stop_key: str,
    old_pt: Tuple[float, float],
    candidates: List[Dict[str, Any]],
    max_shift_km: float,
) -> Optional[Dict[str, Any]]:
    key_tokens = [t for t in stop_key.split() if len(t) >= 3 and t not in {"more", "bus", "stop", "stand", "station", "road", "bridge"}]
    best = None
    best_score = -1e9

    for c in candidates:
        pt = (float(c["lat"]), float(c["lng"]))
        dist = haversine_km(old_pt, pt)
        if dist > max_shift_km:
            continue

        types = set(c.get("types", []))
        name_low = (c.get("name") or "").lower()

        is_strong = bool(types & TRANSIT_STRONG_TYPES)
        is_soft = bool(types & TRANSIT_SOFT_TYPES)
        has_stop_words = any(w in name_low for w in ("bus stop", "bus stand", "bus terminus", "metro station", "railway station", "ferry ghat", " more", "stand"))

        # Must actually look like a transit/bus stop POI (unless stop already uses 'hospital'/'school'/'park')
        if not (is_strong or has_stop_words or (is_soft and not (types & {"travel_agency"}))):
            continue

        score = 0.0
        if types & {"bus_stop", "bus_station", "transit_depot", "transit_station"}:
            score += 40.0
        elif types & {"subway_station", "train_station", "ferry_terminal"}:
            score += 35.0
        elif is_soft:
            score += 18.0

        if has_stop_words:
            score += 20.0
        if "bus stop" in name_low or "bus stand" in name_low:
            score += 12.0

        if types & BAD_COMMERCIAL_TYPES:
            score -= 35.0
        if "travel" in name_low or "tour" in name_low or "ticket" in name_low or "night queen" in name_low:
            score -= 40.0

        # Require name relevance when tokens exist
        matched_toks = sum(1 for tok in key_tokens if tok in name_low)
        if key_tokens:
            if matched_toks == 0:
                score -= 25.0
            else:
                score += matched_toks * 12.0

        # Closer to verified corridor center is better (mild tie-breaker)
        score -= dist * 2.5

        if score > best_score and score >= 15.0:
            best_score = score
            best = {**c, "dist_km": round(dist, 3), "score": round(score, 1)}

    return best


def main() -> None:
    parser = argparse.ArgumentParser(description="Refine bus stop coords via Places API (New).")
    parser.add_argument("--limit", type=int, default=0)
    parser.add_argument("--max-calls", type=int, default=2500)
    args = parser.parse_args()

    api_key = os.environ.get("GOOGLE_MAPS_API_KEY", "").strip()
    if not api_key:
        raise SystemExit("ERROR: Set GOOGLE_MAPS_API_KEY env var.")

    coords: Dict[str, List[float]] = json.loads(COORDS_COMPACT.read_text(encoding="utf-8"))
    disp_map = build_display_names()
    client = PlacesBusClient(api_key=api_key, cache_path=CACHE_PATH, max_calls=args.max_calls)

    keys = list(coords.keys())
    if args.limit > 0:
        keys = keys[: args.limit]

    refined = dict(coords)
    updates = []

    def process_one(sk: str) -> Optional[Tuple[str, List[float], Dict[str, Any]]]:
        old_val = coords[sk]
        old_pt = (float(old_val[0]), float(old_val[1]))
        is_kol = is_kolkata_box(old_pt)
        radius_m = 3500.0 if is_kol else 5000.0
        max_shift_km = 3.5 if is_kol else 5.0
        disp = disp_map.get(sk, sk.title())

        cands = client.search_bus_stop(disp, old_pt, radius_m)
        picked = pick_best_bus_stop(sk, old_pt, cands, max_shift_km)
        if picked:
            new_coord = [round(float(picked["lat"]), 5), round(float(picked["lng"]), 5)]
            return (sk, new_coord, {
                "stop": sk,
                "old": old_val,
                "new": new_coord,
                "shift_m": round(picked["dist_km"] * 1000),
                "poi": picked["name"],
                "types": picked.get("types", [])[:3],
            })
        return None

    done = 0
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            futs = [pool.submit(process_one, sk) for sk in keys]
            for fut in concurrent.futures.as_completed(futs):
                res = fut.result()
                if res:
                    sk, new_coord, meta = res
                    refined[sk] = new_coord
                    if meta["shift_m"] >= 80:
                        updates.append(meta)
                done += 1
                if done % 250 == 0 or done == len(keys):
                    print(f"[{done}/{len(keys)}] bus_stop_refined>80m={len(updates)} places_calls={client.calls_made}")
    finally:
        client.save_cache()

    if args.limit == 0:
        compact = json.dumps(refined, separators=(",", ":"), ensure_ascii=False)
        pretty = json.dumps(refined, indent=1, ensure_ascii=False)
        COORDS_COMPACT.write_text(compact, encoding="utf-8")
        COORDS_OTA.write_text(compact, encoding="utf-8")
        COORDS_PRETTY.write_text(pretty, encoding="utf-8")

    REPORT_PATH.write_text(json.dumps({
        "summary": {
            "total": len(keys),
            "refined_over_80m": len(updates),
            "live_places_calls": client.calls_made,
        },
        "sample_updates": sorted(updates, key=lambda x: -x["shift_m"])[:100],
    }, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"DONE! Refined {len(updates)} stops (>80m) using {client.calls_made} Places Pro calls.")


if __name__ == "__main__":
    main()
