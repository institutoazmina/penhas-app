import 'package:intl/intl.dart' show DateFormat;

/// Interface formatting for instants stored in UTC.
///
/// Storage, manifests and the API keep UTC. The interface must always show the
/// device's own time zone, otherwise the same event appears at two different
/// times to the user.
const _displayPattern = 'dd/MM/yyyy HH:mm:ss';

/// Formats [value] in the device's time zone as `dd/MM/yyyy HH:mm:ss`.
String formatLocalDateTime(DateTime value) =>
    DateFormat(_displayPattern).format(value.toLocal());

/// Formats an instant declared in UTC (for example `2026-12-04T11:56:21.990Z`)
/// in the device's time zone.
///
/// Returns [value] unchanged when it cannot be parsed, or when it carries no
/// time zone to convert from: a declared instant must never be silently
/// reinterpreted as local time.
String formatDeclaredInstant(String value) {
  final parsed = DateTime.tryParse(value);
  if (parsed == null || !parsed.isUtc) return value;

  return formatLocalDateTime(parsed);
}
