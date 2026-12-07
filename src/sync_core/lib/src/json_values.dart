import 'dart:async';
import 'dart:isolate';

const largeJsonBytes = 64 * 1024;

// Strings, including encoded attachments, are immutable. Copy containers only.
Map<String, dynamic> copyJsonMap(Map<String, Object?> value) => value.map((key, item) => MapEntry(key, _copy(item)));

Object? _copy(Object? value) {
  if (value is Map<Object?, Object?>) {
    return <String, dynamic>{for (final entry in value.entries) entry.key as String: _copy(entry.value)};
  }
  if (value is List<Object?>) return value.map(_copy).toList();
  if (value == null || value is String || value is num || value is bool) return value;
  throw const FormatException('Unsupported JSON value');
}

bool sameJson(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map<Object?, Object?> && b is Map<Object?, Object?>) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) || !sameJson(entry.value, b[entry.key])) return false;
    }
    return true;
  }
  if (a is List<Object?> && b is List<Object?>) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!sameJson(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is num && b is num) return a.runtimeType == b.runtimeType && a == b;
  return a == b;
}

bool isLargeJson(Object? value) {
  if (value is String) return value.length >= largeJsonBytes;
  if (value is Map<Object?, Object?>) return value.values.any(isLargeJson);
  if (value is List<Object?>) return value.length >= 512 || value.any(isLargeJson);
  return false;
}

Future<T> runForLargeJson<T>(Object? value, FutureOr<T> Function() action) async => isLargeJson(value) ? Isolate.run(action) : await action();
