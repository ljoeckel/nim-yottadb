## Geographic points and distance helpers for YottaDB object fields.
##
## `GeoPoint` is a plain object, so it serializes inline as a nested object with
## `ydbser` (`pos: GeoPoint` -> `global(subs..., "pos", "lat")` / `"lon"`).
## Distances are great-circle (haversine) distances in kilometers.

import std/math

const
  EarthRadiusKm* = 6371.0088

type
  GeoPoint* = object
    lat*: float
    lon*: float

  GeoBox* = object
    minLat*: float
    maxLat*: float
    minLon*: float
    maxLon*: float

func initGeoPoint*(lat, lon: float): GeoPoint =
  ## Create a geographic point in decimal degrees.
  GeoPoint(lat: lat, lon: lon)

func initGeoBox*(minLat, maxLat, minLon, maxLon: float): GeoBox =
  ## Create an axis-aligned latitude/longitude box.
  GeoBox(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)

func toRad(deg: float): float = deg * PI / 180.0
func toDeg(rad: float): float = rad * 180.0 / PI

func distanceKm*(a, b: GeoPoint): float =
  ## Great-circle distance between two points in kilometers.
  let lat1 = toRad(a.lat)
  let lat2 = toRad(b.lat)
  let dLat = toRad(b.lat - a.lat)
  let dLon = toRad(b.lon - a.lon)
  let sLat = sin(dLat * 0.5)
  let sLon = sin(dLon * 0.5)
  let h = min(1.0, sLat * sLat + cos(lat1) * cos(lat2) * sLon * sLon)
  2.0 * EarthRadiusKm * arcsin(sqrt(h))

func distanceMeters*(a, b: GeoPoint): float =
  ## Great-circle distance between two points in meters.
  distanceKm(a, b) * 1000.0

func distanceSquaredKm*(a, b: GeoPoint): float =
  ## Squared great-circle distance in square kilometers.
  let d = distanceKm(a, b)
  d * d

func withinRadius*(point, center: GeoPoint, radiusKm: float): bool =
  ## True when `point` lies within `radiusKm` kilometers of `center`.
  radiusKm >= 0.0 and distanceKm(point, center) <= radiusKm

func boundingBox*(center: GeoPoint, radiusKm: float): GeoBox =
  ## Latitude/longitude box that contains the circle of `radiusKm` around
  ## `center`.
  let latDelta = toDeg(radiusKm / EarthRadiusKm)
  let cosLat = max(cos(toRad(center.lat)), 1e-6)
  let lonDelta = toDeg(radiusKm / (EarthRadiusKm * cosLat))
  GeoBox(minLat: max(-90.0, center.lat - latDelta),
         maxLat: min(90.0, center.lat + latDelta),
         minLon: center.lon - lonDelta,
         maxLon: center.lon + lonDelta)

func withinBox*(point: GeoPoint, box: GeoBox): bool =
  ## True when `point` is inside the latitude/longitude box.
  point.lat >= box.minLat and point.lat <= box.maxLat and
    point.lon >= box.minLon and point.lon <= box.maxLon

func withinSquare*(point, center: GeoPoint, halfSideKm: float): bool =
  ## True when `point` is inside the latitude/longitude square of
  ## `halfSideKm` kilometers around `center`.
  withinBox(point, boundingBox(center, halfSideKm))
