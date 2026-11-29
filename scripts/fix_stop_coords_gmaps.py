#!/usr/bin/env python3
"""
Route-Aware Google Maps Geocoder & Stop Coordinate Fixer for CholoKolkata.

Reads transit stops from kolkata-corrected-reviewed.json (plus all bus routes & auto routes
for geographic context), queries Google Geocoding API (and Places API New Text Search as a
corridor-biased fallback), disambiguates duplicate town names across districts using adjacent
stops along actual bus/auto routes, and writes verified coordinates back cleanly.

Billing / Quota Safety:
  - Geocoding API free monthly cap: 10,000 requests/mo.
  - Places API (New) Text Search Pro (FieldMask = places.id,places.displayName,places.location):
    5,000 free requests/mo.
  - Hard --max-calls cutoff and persistent JSON response cache prevent repeat charges.

Usage:
  export GOOGLE_MAPS_API_KEY="AIza..."
  python3 scripts/fix_stop_coords_gmaps.py --dry-run
  python3 scripts/fix_stop_coords_gmaps.py --limit 25
  python3 scripts/fix_stop_coords_gmaps.py
"""

import argparse
import collections
import json
import math
import os
import re
import ssl
import statistics
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_INPUT = ROOT / "cholo_kolkata" / "assets" / "kolkata-corrected-reviewed.json"
DEFAULT_BUS = ROOT / "cholo_kolkata" / "assets" / "kolkata_bus_routes.json"
DEFAULT_AUTO = ROOT / "cholo_kolkata" / "assets" / "kolkata_auto_routes.json"
DEFAULT_FERRY = ROOT / "cholo_kolkata" / "assets" / "kolkata_ferry_routes.json"
DEFAULT_RAIL = ROOT / "cholo_kolkata" / "assets" / "kolkata_rail_routes.json"
DEFAULT_CACHE = ROOT / "scripts" / ".gmaps_geocode_cache.json"
DEFAULT_REPORT = ROOT / "scripts" / "gmaps_fix_report.json"

WB_LAT_MIN, WB_LAT_MAX = 21.20, 27.50
WB_LNG_MIN, WB_LNG_MAX = 85.50, 90.00

# High-confidence anchor hubs used to seed neighbor centroids when disambiguating corridors.
RELIABLE_HUBS: Dict[str, Tuple[float, float]] = {
    "esplanade": (22.5645, 88.3524),
    "howrah station": (22.5850, 88.3426),
    "howrah": (22.5850, 88.3426),
    "sealdah station": (22.5675, 88.3713),
    "sealdah": (22.5675, 88.3713),
    "ultadanga": (22.5975, 88.3887),
    "airport": (22.6547, 88.4467),
    "airport 1no": (22.6417, 88.4314),
    "barasat": (22.7230, 88.4820),
    "barrackpore": (22.7640, 88.3700),
    "krishnanagar": (23.4059, 88.4959),
    "bethuadahari": (23.6100, 88.3900),
    "berhampore": (24.1000, 88.2500),
    "malda": (25.0108, 88.1411),
    "siliguri": (26.7271, 88.3953),
    "durgapur": (23.5204, 87.3119),
    "asansol": (23.6889, 86.9661),
    "bardhaman": (23.2324, 87.8615),
    "burdwan": (23.2324, 87.8615),
    "kharagpur": (22.3460, 87.2320),
    "medinipur": (22.4257, 87.3199),
    "midnapore": (22.4257, 87.3199),
    "haldia": (22.0667, 88.0698),
    "digha": (21.6266, 87.5074),
    "bolpur": (23.6687, 87.6828),
    "suri": (23.9056, 87.5269),
    "bankura": (23.2313, 87.0784),
    "purulia": (23.3322, 86.3616),
    "jalpaiguri": (26.5435, 88.7199),
    "cooch behar": (26.3452, 89.4482),
    "raiganj": (25.6329, 88.1319),
    "balurghat": (25.2367, 88.7773),
    "darjeeling": (27.0410, 88.2663),
    "ranaghat": (23.1753, 88.5736),
    "chakdah": (23.0764, 88.5236),
    "kalyani": (22.9751, 88.4345),
    "bangaon": (23.0435, 88.8318),
    "basirhat": (22.6572, 88.8700),
    "diamond harbour": (22.1927, 88.1895),
    "kolaghat": (22.4338, 87.8818),
    "santragachi": (22.5831, 88.2825),
    "dankuni": (22.6778, 88.2994),
    "serampore": (22.7520, 88.3420),
    "chinsurah": (22.8950, 88.3930),
    "tarakeswar": (22.8878, 88.0156),
    "arambagh": (22.8825, 87.7810),
    "bishnupur": (23.0679, 87.3165),
    "rampurhat": (24.1756, 87.7817),
    "farakka": (24.7995, 87.9125),
    "jangipur": (24.4700, 88.0700),
    "nawabganj": (22.7700, 88.3700),
    "baruipur": (22.3654, 88.4326),
    "canning": (22.3106, 88.6579),
    "kakdwip": (21.8763, 88.1856),
}

CITY_INDICATORS = {
    "esplanade", "howrah station", "howrah", "sealdah station", "sealdah", "ultadanga",
    "shyambazar", "park street", "gariahat", "jadavpur", "exide", "rabindra sadan",
    "kalighat", "tollygunge", "behala chowrasta", "sector v", "karunamoyee", "ruby hospital",
    "science city", "chingrighata", "park circus", "bbd bagh", "dalhousie", "barabazar",
    "newtown", "dum dum", "nagerbazar", "bagbazar", "ballygunge", "rashbehari",
}

GENERIC_STOP_WORDS = {
    "more", "bus stand", "stand", "crossing", "gate", "1no", "2no", "3no", "market",
    "bazar", "bazaar", "hospital", "school", "college", "mandir", "temple", "colony",
    "park", "math", "para", "pally", "bridge", "station", "bypass", "depot", "terminus",
    "post office", "police station", "chowmatha", "trinath", "kalibari", "shibtala",
}


def norm_key(raw: str) -> str:
    s = re.sub(r"\([^)]*\)", " ", raw.lower())
    s = re.sub(r"[^a-z0-9 ]", " ", s)
    return re.sub(r"\s+", " ", s).strip()


def haversine_km(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    p = math.pi / 180.0
    v = (
        0.5
        - math.cos((lat2 - lat1) * p) / 2.0
        + math.cos(lat1 * p) * math.cos(lat2 * p) * (1.0 - math.cos((lng2 - lng1) * p)) / 2.0
    )
    return 12742.0 * math.asin(math.sqrt(max(0.0, min(1.0, v))))


def in_wb_bounds(lat: float, lng: float) -> bool:
    return WB_LAT_MIN <= lat <= WB_LAT_MAX and WB_LNG_MIN <= lng <= WB_LNG_MAX


def build_route_context(
    bus_path: Path,
    auto_path: Path,
    existing_coords: Dict[str, List[float]],
) -> Dict[str, Dict[str, Any]]:
    """
    Collects display variants, neighbor stop frequencies, and Kolkata-vs-district affinity
    for every normalized stop key across all bus & auto routes.
    """
    neighbors: Dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    display_counts: Dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    city_votes: Dict[str, int] = collections.defaultdict(int)
    route_count: Dict[str, int] = collections.Counter()
    sample_corridors: Dict[str, List[str]] = collections.defaultdict(list)

    def ingest_stop_seq(seq: List[str], label: str) -> None:
        norm_seq = [norm_key(s) for s in seq if norm_key(s)]
        if not norm_seq:
            return
        is_city_route = sum(1 for k in norm_seq if k in CITY_INDICATORS) >= 2 and len(norm_seq) <= 50
        for idx, nk in enumerate(norm_seq):
            route_count[nk] += 1
            if idx < len(seq):
                display_counts[nk][seq[idx].strip()] += 1
            if is_city_route:
                city_votes[nk] += 1
            if len(sample_corridors[nk]) < 3 and label not in sample_corridors[nk]:
                sample_corridors[nk].append(label)
            for step in (-2, -1, 1, 2):
                j = idx + step
                if 0 <= j < len(norm_seq) and norm_seq[j] != nk:
                    weight = 3 if abs(step) == 1 else 1
                    neighbors[nk][norm_seq[j]] += weight

    if bus_path.exists():
        bus_data = json.loads(bus_path.read_text(encoding="utf-8"))
        for _, bucket in bus_data.items():
            for route in bucket:
                stops = [str(s) for s in route.get("s", []) if str(s).strip()]
                lbl = f"{route.get('r', '')}: {route.get('f', '')} -> {route.get('t', '')}"
                ingest_stop_seq(stops, lbl)

    if auto_path.exists():
        auto_data = json.loads(auto_path.read_text(encoding="utf-8"))
        for route in auto_data:
            stops = [
                (s.get("n", "") if isinstance(s, dict) else str(s)).strip()
                for s in route.get("stops", [])
            ]
            stops = [s for s in stops if s]
            lbl = f"AUTO: {route.get('f', '')} -> {route.get('t', '')}"
            ingest_stop_seq(stops, lbl)

    context: Dict[str, Dict[str, Any]] = {}
    all_keys = set(existing_coords.keys()) | set(route_count.keys())

    for nk in sorted(all_keys):
        disp = display_counts[nk].most_common(1)[0][0] if display_counts[nk] else nk.title()
        nbrs = neighbors[nk].most_common(8)

        # Compute robust anchor centroid from RELIABLE_HUBS first, else existing coords
        pts_lat: List[float] = []
        pts_lng: List[float] = []
        hub_pts_lat: List[float] = []
        hub_pts_lng: List[float] = []
        for nb_key, weight in neighbors[nk].most_common(14):
            if nb_key in RELIABLE_HUBS:
                lat, lng = RELIABLE_HUBS[nb_key]
                reps = min(weight, 5)
                hub_pts_lat.extend([lat] * reps)
                hub_pts_lng.extend([lng] * reps)
            elif nb_key in existing_coords and isinstance(existing_coords[nb_key], list) and len(existing_coords[nb_key]) >= 2:
                lat, lng = float(existing_coords[nb_key][0]), float(existing_coords[nb_key][1])
                if in_wb_bounds(lat, lng):
                    pts_lat.append(lat)
                    pts_lng.append(lng)

        anchor: Optional[Tuple[float, float]] = None
        if hub_pts_lat:
            anchor = (statistics.median(hub_pts_lat), statistics.median(hub_pts_lng))
        elif pts_lat:
            anchor = (statistics.median(pts_lat), statistics.median(pts_lng))

        total_votes = max(1, route_count[nk])
        is_kolkata_core = (city_votes[nk] / total_votes) >= 0.6 and (
            anchor is None or haversine_km(anchor[0], anchor[1], 22.5726, 88.3639) <= 35.0
        )

        context[nk] = {
            "display": disp,
            "routes": route_count[nk],
            "neighbors": [k for k, _ in nbrs],
            "anchor": anchor,
            "is_kolkata_core": is_kolkata_core,
            "corridors": sample_corridors[nk],
        }

    return context


class GoogleMapsClient:
    def __init__(self, api_key: str, cache_path: Path, max_calls: int = 3000) -> None:
        self.api_key = api_key
        self.cache_path = cache_path
        self.max_calls = max_calls
        self.calls_made = 0
        self.geocode_calls = 0
        self.places_calls = 0
        self.ssl_ctx = ssl.create_default_context()
        self.cache: Dict[str, Any] = {}
        if cache_path.exists():
            try:
                self.cache = json.loads(cache_path.read_text(encoding="utf-8"))
            except Exception:
                self.cache = {}

    def save_cache(self) -> None:
        self.cache_path.parent.mkdir(parents=True, exist_ok=True)
        self.cache_path.write_text(json.dumps(self.cache, ensure_ascii=False, indent=2), encoding="utf-8")

    def _check_budget(self) -> None:
        if self.calls_made >= self.max_calls:
            raise RuntimeError(f"Reached safety limit (--max-calls={self.max_calls}). Progress saved cleanly.")

    def _urlopen_json_with_retry(self, req: urllib.request.Request, retries: int = 3) -> Dict[str, Any]:
        last_err: Optional[Exception] = None
        for attempt in range(retries):
            try:
                with urllib.request.urlopen(req, timeout=25, context=self.ssl_ctx) as resp:
                    return json.loads(resp.read().decode("utf-8"))
            except urllib.error.HTTPError:
                raise
            except Exception as e:
                last_err = e
                time.sleep(1.5 * (attempt + 1))
        return {"status": "TRANSIENT_TIMEOUT", "results": [], "places": [], "error_message": str(last_err)}

    def geocode(self, query: str) -> Dict[str, Any]:
        ck = f"geo::{query}"
        if ck in self.cache:
            return self.cache[ck]
        self._check_budget()

        params = urllib.parse.urlencode({
            "address": query,
            "bounds": f"{WB_LAT_MIN},{WB_LNG_MIN}|{WB_LAT_MAX},{WB_LNG_MAX}",
            "region": "in",
            "key": self.api_key,
        })
        url = f"https://maps.googleapis.com/maps/api/geocode/json?{params}"
        req = urllib.request.Request(url, method="GET")
        payload = self._urlopen_json_with_retry(req)

        self.calls_made += 1
        self.geocode_calls += 1

        status = payload.get("status", "UNKNOWN")
        if status == "OVER_QUERY_LIMIT":
            raise RuntimeError("Google Geocoding API OVER_QUERY_LIMIT hit; stopping safely.")
        if status == "REQUEST_DENIED":
            msg = payload.get("error_message", "API key or billing rejected by Google")
            raise RuntimeError(f"Google Geocoding API REQUEST_DENIED: {msg}")
        if status == "TRANSIENT_TIMEOUT":
            return {"status": status, "results": []}

        compact = {
            "status": status,
            "results": [
                {
                    "lat": r["geometry"]["location"]["lat"],
                    "lng": r["geometry"]["location"]["lng"],
                    "formatted": r.get("formatted_address", ""),
                    "types": r.get("types", []),
                }
                for r in payload.get("results", [])
                if "geometry" in r and "location" in r["geometry"]
            ],
        }
        self.cache[ck] = compact
        if self.calls_made % 25 == 0:
            self.save_cache()
        time.sleep(0.03)
        return compact

    def places_text_search(self, query: str, anchor: Optional[Tuple[float, float]], radius_m: float = 15000.0) -> Dict[str, Any]:
        bias_key = f"{anchor[0]:.2f},{anchor[1]:.2f}:{int(radius_m)}" if anchor else "wb"
        ck = f"places::{bias_key}::{query}"
        if ck in self.cache:
            return self.cache[ck]
        self._check_budget()

        body: Dict[str, Any] = {
            "textQuery": query,
            "regionCode": "IN",
            "maxResultCount": 5,
        }
        if anchor:
            body["locationBias"] = {
                "circle": {
                    "center": {"latitude": anchor[0], "longitude": anchor[1]},
                    "radius": min(max(radius_m, 1000.0), 50000.0),
                }
            }
        else:
            body["locationRestriction"] = {
                "rectangle": {
                    "low": {"latitude": WB_LAT_MIN, "longitude": WB_LNG_MIN},
                    "high": {"latitude": WB_LAT_MAX, "longitude": WB_LNG_MAX},
                }
            }

        req = urllib.request.Request(
            "https://places.googleapis.com/v1/places:searchText",
            data=json.dumps(body).encode("utf-8"),
            method="POST",
            headers={
                "Content-Type": "application/json",
                "X-Goog-Api-Key": self.api_key,
                # Pro SKU only (places.id + places.displayName + places.location => 5,000 free/mo cap)
                "X-Goog-FieldMask": "places.id,places.displayName,places.location,places.types,places.formattedAddress",
            },
        )
        try:
            payload = self._urlopen_json_with_retry(req)
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", errors="replace")
            if e.code in (403, 429):
                return {"status": f"HTTP_{e.code}", "error": err_body, "results": []}
            raise

        self.calls_made += 1
        self.places_calls += 1
        compact = {
            "status": "OK",
            "results": [
                {
                    "lat": p["location"]["latitude"],
                    "lng": p["location"]["longitude"],
                    "formatted": p.get("formattedAddress", p.get("displayName", {}).get("text", "")),
                    "types": p.get("types", []),
                }
                for p in payload.get("places", [])
                if "location" in p
            ],
        }
        self.cache[ck] = compact
        if self.calls_made % 25 == 0:
            self.save_cache()
        time.sleep(0.04)
        return compact


def score_candidate(
    cand: Dict[str, Any],
    anchor: Optional[Tuple[float, float]],
    is_kolkata_core: bool,
) -> float:
    lat, lng = float(cand["lat"]), float(cand["lng"])
    if not in_wb_bounds(lat, lng):
        return 1e9

    dist_penalty = 0.0
    if anchor is not None:
        dist_penalty = haversine_km(lat, lng, anchor[0], anchor[1])
        # Heavy penalty if inside Kolkata core but candidate lies > 40 km outside city
        if is_kolkata_core and dist_penalty > 40.0:
            dist_penalty += 200.0
    elif is_kolkata_core:
        dist_penalty = haversine_km(lat, lng, 22.5726, 88.3639)

    types = set(cand.get("types", []))
    type_bonus = 0.0
    if types & {"bus_station", "transit_station", "train_station", "subway_station", "light_rail_station"}:
        type_bonus = -5.0
    elif types & {"locality", "sublocality", "sublocality_level_1", "sublocality_level_2", "neighborhood"}:
        type_bonus = -3.0
    elif types & {"route", "intersection"}:
        type_bonus = -2.0

    # Mild penalty if formatted address isn't West Bengal
    fmt = (cand.get("formatted") or "").lower()
    if fmt and "west bengal" not in fmt and "kolkata" not in fmt and "howrah" not in fmt:
        dist_penalty += 150.0

    return dist_penalty + type_bonus


def load_verified_local_pins() -> Dict[str, Tuple[float, float]]:
    pins = dict(RELIABLE_HUBS)
    if DEFAULT_RAIL.exists():
        for corr in json.loads(DEFAULT_RAIL.read_text(encoding="utf-8")):
            for d in corr.get("dirs", []):
                for st in d.get("stops", []):
                    if st.get("lat") and st.get("lng"):
                        pins.setdefault(norm_key(st["n"]), (float(st["lat"]), float(st["lng"])))
    for path in (DEFAULT_FERRY, DEFAULT_AUTO):
        if path.exists():
            for route in json.loads(path.read_text(encoding="utf-8")):
                for st in route.get("stops", []):
                    if isinstance(st, dict) and st.get("lat") and st.get("lng"):
                        pins.setdefault(norm_key(st["n"]), (float(st["lat"]), float(st["lng"])))
    return pins


def resolve_stop_with_google(
    stop_key: str,
    ctx: Dict[str, Any],
    old_coord: Optional[List[float]],
    client: GoogleMapsClient,
    verified_pins: Optional[Dict[str, Tuple[float, float]]] = None,
) -> Dict[str, Any]:
    # Preserve verified rail/ferry/auto & major hub pins verbatim
    hub = (verified_pins or RELIABLE_HUBS).get(stop_key)
    if hub is not None:
        return {
            "coord": [round(hub[0], 5), round(hub[1], 5)],
            "source": "verified_pin",
            "formatted": stop_key,
            "shifted_km": round(haversine_km(hub[0], hub[1], old_coord[0], old_coord[1]), 2) if old_coord else 0.0,
        }

    disp = ctx["display"]
    anchor: Optional[Tuple[float, float]] = ctx["anchor"]
    is_kol = bool(ctx["is_kolkata_core"])
    candidates: List[Dict[str, Any]] = []

    # 1. Context-aware Geocoding query
    region_hint = "Kolkata, West Bengal, India" if is_kol else "West Bengal, India"
    geo1 = client.geocode(f"{disp}, {region_hint}")
    candidates.extend(geo1.get("results", []))

    best = None
    if candidates:
        best = min(candidates, key=lambda c: score_candidate(c, anchor, is_kol))

    # 2. If missing, outside WB, or far from corridor anchor, try Places (New) if enabled
    needs_places = best is None or not in_wb_bounds(best["lat"], best["lng"])
    if not needs_places and anchor is not None:
        dist = haversine_km(best["lat"], best["lng"], anchor[0], anchor[1])
        threshold = 10.0 if is_kol else 28.0
        if dist > threshold:
            needs_places = True

    if needs_places:
        radius = 8000.0 if is_kol else 25000.0
        q_places = f"{disp} bus stop, West Bengal" if stop_key not in GENERIC_STOP_WORDS else f"{disp} Kolkata"
        p_res = client.places_text_search(q_places, anchor, radius_m=radius)
        candidates.extend(p_res.get("results", []))
        if candidates:
            best = min(candidates, key=lambda c: score_candidate(c, anchor, is_kol))

    if best is None or not in_wb_bounds(best["lat"], best["lng"]):
        return {
            "coord": old_coord,
            "source": "kept_existing_unverified" if old_coord else "unresolved",
            "formatted": "",
            "shifted_km": 0.0,
        }

    new_lat = round(float(best["lat"]), 5)
    new_lng = round(float(best["lng"]), 5)
    shifted = haversine_km(new_lat, new_lng, old_coord[0], old_coord[1]) if old_coord else 0.0

    # Strict Corridor Guardrail: never overwrite an accurate existing stop with a distant false match
    if old_coord and in_wb_bounds(old_coord[0], old_coord[1]):
        old_rounded = [round(float(old_coord[0]), 5), round(float(old_coord[1]), 5)]
        if anchor is None:
            if shifted > 12.0:
                return {
                    "coord": old_rounded,
                    "source": "kept_existing_no_corridor",
                    "formatted": best.get("formatted", ""),
                    "shifted_km": 0.0,
                }
        else:
            d_old = haversine_km(old_coord[0], old_coord[1], anchor[0], anchor[1])
            d_new = haversine_km(new_lat, new_lng, anchor[0], anchor[1])
            small_refinement = shifted <= 3.5 and d_new <= max(8.0 if is_kol else 25.0, d_old + 2.0)
            corridor_improved = d_new <= d_old + (1.5 if is_kol else 4.0) and d_new <= (25.0 if is_kol else 80.0)
            if not (small_refinement or corridor_improved):
                return {
                    "coord": old_rounded,
                    "source": "kept_existing_closer_to_corridor",
                    "formatted": best.get("formatted", ""),
                    "shifted_km": 0.0,
                }

    return {
        "coord": [new_lat, new_lng],
        "source": "google_verified",
        "formatted": best.get("formatted", ""),
        "shifted_km": round(shifted, 2),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Fix West Bengal transit stop coordinates via Google Maps API.")
    parser.add_argument("--input", type=Path, default=DEFAULT_INPUT)
    parser.add_argument("--output", type=Path, default=DEFAULT_INPUT)
    parser.add_argument("--limit", type=int, default=0, help="Only process first N stops (0 = all)")
    parser.add_argument("--max-calls", type=int, default=3000, help="Hard cap on total live Google API calls")
    parser.add_argument("--include-all-bus-stops", action="store_true", help="Also resolve unmapped bus stops from kolkata_bus_routes.json")
    parser.add_argument("--dry-run", action="store_true", help="Inspect route context & quota budget without making API calls")
    args = parser.parse_args()

    existing: Dict[str, List[float]] = json.loads(args.input.read_text(encoding="utf-8"))
    context = build_route_context(DEFAULT_BUS, DEFAULT_AUTO, existing)

    if args.include_all_bus_stops:
        target_keys = sorted(set(existing.keys()) | set(context.keys()))
    else:
        target_keys = list(existing.keys())

    if args.limit > 0:
        target_keys = target_keys[: args.limit]

    if args.dry_run:
        print(f"Loaded input coords: {len(existing)}")
        print(f"Total stops with route context: {len(context)}")
        print(f"Targets to geocode: {len(target_keys)}")
        for sample in ["debagram", "palashi", "plassey", "bethuadahari", "krishnanagar", "rejinagar"]:
            if sample in context:
                c = context[sample]
                print(
                    f"  {sample}: old={existing.get(sample)} anchor={c['anchor']} "
                    f"neighbors={c['neighbors'][:4]} kolkata={c['is_kolkata_core']} routes={c['routes']}"
                )
        return

    api_key = os.environ.get("GOOGLE_MAPS_API_KEY", "").strip()
    if not api_key:
        raise SystemExit("ERROR: Set GOOGLE_MAPS_API_KEY environment variable first.")

    client = GoogleMapsClient(api_key=api_key, cache_path=DEFAULT_CACHE, max_calls=args.max_calls)
    verified_pins = load_verified_local_pins()
    updated: Dict[str, List[float]] = dict(existing)
    report: Dict[str, Any] = {"summary": {}, "major_fixes": [], "unresolved": []}

    try:
        for i, sk in enumerate(target_keys, 1):
            old_val = existing.get(sk)
            ctx = context.get(
                sk,
                {"display": sk, "routes": 0, "neighbors": [], "anchor": None, "is_kolkata_core": False, "corridors": []},
            )
            res = resolve_stop_with_google(sk, ctx, old_val, client, verified_pins=verified_pins)
            if res["coord"] is not None:
                updated[sk] = res["coord"]
                if res["shifted_km"] >= 2.0:
                    report["major_fixes"].append({
                        "stop": sk,
                        "old": old_val,
                        "new": res["coord"],
                        "shifted_km": res["shifted_km"],
                        "formatted": res["formatted"],
                        "corridors": ctx.get("corridors", [])[:2],
                    })
            else:
                report["unresolved"].append(sk)

            if i % 100 == 0 or i == len(target_keys):
                print(
                    f"[{i}/{len(target_keys)}] API calls={client.calls_made} "
                    f"(geo={client.geocode_calls}, places={client.places_calls}) major_fixes={len(report['major_fixes'])}"
                )
    finally:
        client.save_cache()

    args.output.write_text(json.dumps(updated, indent=1, ensure_ascii=False), encoding="utf-8")
    report["summary"] = {
        "total_targets": len(target_keys),
        "output_entries": len(updated),
        "live_api_calls": client.calls_made,
        "geocode_calls": client.geocode_calls,
        "places_calls": client.places_calls,
        "major_fixes_count": len(report["major_fixes"]),
        "unresolved_count": len(report["unresolved"]),
    }
    DEFAULT_REPORT.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print("DONE:", json.dumps(report["summary"]))


if __name__ == "__main__":
    main()
