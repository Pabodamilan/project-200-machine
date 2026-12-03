// Pure helpers for setting / sharing a site's GPS point: Google Maps link
// or coordinate parsing, the shareable link, and truck-GPS fix selection.
// No Flutter / Firebase imports, so every rule here is unit-testable.

class GeoPointValue {
  final double latitude;
  final double longitude;
  const GeoPointValue(this.latitude, this.longitude);

  @override
  bool operator ==(Object other) =>
      other is GeoPointValue && other.latitude == latitude && other.longitude == longitude;

  @override
  int get hashCode => Object.hash(latitude, longitude);

  @override
  String toString() => '${latitude.toStringAsFixed(6)}, ${longitude.toStringAsFixed(6)}';
}

class MapsLinkParseResult {
  final GeoPointValue? point;
  final String? error;
  // maps.app.goo.gl / goo.gl/maps: the coordinates are only behind a
  // redirect, which a web app cannot follow (CORS) — the user is guided to
  // paste the expanded link instead.
  final bool isShortLink;
  const MapsLinkParseResult._(this.point, this.error, this.isShortLink);
  const MapsLinkParseResult.ok(GeoPointValue p) : this._(p, null, false);
  const MapsLinkParseResult.fail(String e, {bool shortLink = false}) : this._(null, e, shortLink);
  bool get ok => point != null;
}

const String kShortMapsLinkMessage =
    'This is a short Google Maps link (maps.app.goo.gl). It can’t be read '
    'here. Open it in your browser, then copy the full link from the address '
    'bar (or the coordinates, e.g. 7.290600, 80.633700) and paste that instead.';

const String kMapsLinkNoCoordinatesMessage =
    'No coordinates found. Paste a full Google Maps link (one containing '
    '@lat,lng or ?q=lat,lng) or coordinates like 7.290600, 80.633700.';

final RegExp _num = RegExp(r'[-+]?\d{1,3}(?:\.\d+)?');

GeoPointValue? _pair(String? a, String? b) {
  if (a == null || b == null) return null;
  final lat = double.tryParse(a.trim());
  final lng = double.tryParse(b.trim());
  if (lat == null || lng == null) return null;
  if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return null;
  if (lat == 0 && lng == 0) return null;
  return GeoPointValue(lat, lng);
}

// "lat,lng" / "lat, lng" / "lat lng" anywhere at the start of [s].
GeoPointValue? _leadingPair(String s) {
  final m = RegExp('^\\s*(${_num.pattern})\\s*[, ]\\s*(${_num.pattern})').firstMatch(s);
  return m == null ? null : _pair(m[1], m[2]);
}

// Accepted (in this priority order):
//   geo:7.1,80.1                          geo URI
//   ...!3d7.1!4d80.1...                   place pin in a full Maps URL
//   ...?q=7.1,80.1 / query= / ll= / center= / destination= / daddr=
//   .../maps/place/7.1,80.1 , .../maps/search/7.1,+80.1
//   ...@7.1,80.1,17z                      map view centre
//   7.1, 80.1  /  7.1 80.1  /  -33.8, 151.2   plain coordinates
MapsLinkParseResult parseMapsLinkOrCoordinates(String input) {
  var text = input.trim();
  if (text.isEmpty) {
    return const MapsLinkParseResult.fail('Paste a Google Maps link or coordinates.');
  }
  final lower = text.toLowerCase();
  if (lower.contains('maps.app.goo.gl') || RegExp(r'goo\.gl/maps').hasMatch(lower)) {
    return const MapsLinkParseResult.fail(kShortMapsLinkMessage, shortLink: true);
  }
  try {
    text = Uri.decodeFull(text);
  } catch (_) {}
  text = text.replaceAll('+', ' ');

  final geo = RegExp('^geo:\\s*(${_num.pattern})\\s*,\\s*(${_num.pattern})', caseSensitive: false)
      .firstMatch(text);
  if (geo != null) {
    final p = _pair(geo[1], geo[2]);
    if (p != null) return MapsLinkParseResult.ok(p);
  }

  final pin = RegExp('!3d(${_num.pattern})!4d(${_num.pattern})').firstMatch(text);
  if (pin != null) {
    final p = _pair(pin[1], pin[2]);
    if (p != null) return MapsLinkParseResult.ok(p);
  }

  final param = RegExp(
    '[?&](?:q|query|ll|center|destination|daddr|sll)=(?:loc:)?\\s*(${_num.pattern})\\s*,\\s*(${_num.pattern})',
    caseSensitive: false,
  ).firstMatch(text);
  if (param != null) {
    final p = _pair(param[1], param[2]);
    if (p != null) return MapsLinkParseResult.ok(p);
  }

  final path = RegExp('/maps/(?:place|search|dir)/(?:[^/]*/)?\\s*(${_num.pattern})\\s*,\\s*(${_num.pattern})')
      .firstMatch(text);
  if (path != null) {
    final p = _pair(path[1], path[2]);
    if (p != null) return MapsLinkParseResult.ok(p);
  }

  final at = RegExp('@(${_num.pattern}),(${_num.pattern})').firstMatch(text);
  if (at != null) {
    final p = _pair(at[1], at[2]);
    if (p != null) return MapsLinkParseResult.ok(p);
  }

  if (!text.contains('://') && !lower.startsWith('www.')) {
    final p = _leadingPair(text);
    if (p != null) return MapsLinkParseResult.ok(p);
  }
  return const MapsLinkParseResult.fail(kMapsLinkNoCoordinatesMessage);
}

// Opens the pin in Google Maps (app or web), 6 decimals (~0.1 m).
String googleMapsLinkFor(double latitude, double longitude) =>
    'https://www.google.com/maps/search/?api=1&query='
    '${latitude.toStringAsFixed(6)},${longitude.toStringAsFixed(6)}';

// ---- Truck GPS fix (Traccar /api/devices + /api/positions) ----
class TruckGpsFix {
  final GeoPointValue point;
  final DateTime? fixTime;
  final double? speedKmh;
  const TruckGpsFix({required this.point, this.fixTime, this.speedKmh});

  Duration? age(DateTime now) => fixTime == null ? null : now.difference(fixTime!);

  // Older than [threshold] (default 15 min) or without a fix time.
  bool isStale(DateTime now, {Duration threshold = const Duration(minutes: 15)}) {
    final a = age(now);
    return a == null || a > threshold;
  }
}

const Duration kTruckGpsStaleAfter = Duration(minutes: 15);

// gpsDeviceId (Traccar uniqueId) -> numeric device id -> latest position.
TruckGpsFix? truckGpsFixFrom({
  required String gpsDeviceId,
  required List<Map<String, dynamic>> devices,
  required List<Map<String, dynamic>> positions,
}) {
  final want = gpsDeviceId.trim();
  if (want.isEmpty) return null;
  int? deviceId;
  for (final d in devices) {
    if ((d['uniqueId'] ?? '').toString().trim() == want && d['id'] is int) {
      deviceId = d['id'] as int;
      break;
    }
  }
  if (deviceId == null) return null;
  for (final p in positions) {
    if (p['deviceId'] != deviceId) continue;
    final lat = (p['latitude'] as num?)?.toDouble();
    final lng = (p['longitude'] as num?)?.toDouble();
    if (lat == null || lng == null) return null;
    final knots = (p['speed'] as num?)?.toDouble();
    return TruckGpsFix(
      point: GeoPointValue(lat, lng),
      fixTime: DateTime.tryParse((p['fixTime'] ?? '').toString())?.toLocal(),
      speedKmh: knots == null ? null : knots * 1.852,
    );
  }
  return null;
}

String formatFixAge(Duration? age) {
  if (age == null) return 'unknown time';
  if (age.inSeconds < 60) return 'just now';
  if (age.inMinutes < 60) return '${age.inMinutes} min ago';
  if (age.inHours < 48) return '${age.inHours} h ago';
  return '${age.inDays} days ago';
}
