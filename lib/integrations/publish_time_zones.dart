import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'publish_queue_models.dart';

/// Result of turning a local wall time in a zone into UTC.
enum PublishWallTimeKind {
  exact,

  /// The wall time occurs twice (end of daylight saving time).
  ambiguous,

  /// The wall time does not exist (start of daylight saving time).
  /// [PublishWallTimeResolution.earlierUtc] is the next valid instant.
  skipped,
}

class PublishWallTimeResolution {
  const PublishWallTimeResolution({
    required this.kind,
    required this.earlierUtc,
    required this.laterUtc,
    required this.earlierOffsetMinutes,
    required this.laterOffsetMinutes,
  });

  final PublishWallTimeKind kind;
  final DateTime earlierUtc;
  final DateTime laterUtc;
  final int earlierOffsetMinutes;
  final int laterOffsetMinutes;

  /// Instant for a stored [PublishDstResolution].
  DateTime instantFor(PublishDstResolution resolution) =>
      resolution == PublishDstResolution.later ? laterUtc : earlierUtc;
}

typedef _Status = Pointer<Int32>;

/// IANA time zones from the ICU library that ships with Windows 10 1903 and
/// later (`icu.dll`). Its rules are updated by Windows Update, so no time zone
/// database is bundled with Vexumi.
class PublishTimeZones {
  PublishTimeZones._(DynamicLibrary icu)
    : _open = icu.lookupFunction<
        Pointer<Void> Function(Pointer<Uint16>, Int32, Pointer<Utf8>, Int32, _Status),
        Pointer<Void> Function(Pointer<Uint16>, int, Pointer<Utf8>, int, _Status)
      >('ucal_open'),
      _close = icu.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('ucal_close'),
      _clear = icu.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('ucal_clear'),
      _setAttribute = icu.lookupFunction<
        Void Function(Pointer<Void>, Int32, Int32),
        void Function(Pointer<Void>, int, int)
      >('ucal_setAttribute'),
      _setDateTime = icu.lookupFunction<
        Void Function(Pointer<Void>, Int32, Int32, Int32, Int32, Int32, Int32, _Status),
        void Function(Pointer<Void>, int, int, int, int, int, int, _Status)
      >('ucal_setDateTime'),
      _getMillis = icu.lookupFunction<
        Double Function(Pointer<Void>, _Status),
        double Function(Pointer<Void>, _Status)
      >('ucal_getMillis'),
      _setMillis = icu.lookupFunction<
        Void Function(Pointer<Void>, Double, _Status),
        void Function(Pointer<Void>, double, _Status)
      >('ucal_setMillis'),
      _get = icu.lookupFunction<
        Int32 Function(Pointer<Void>, Int32, _Status),
        int Function(Pointer<Void>, int, _Status)
      >('ucal_get'),
      _defaultZone = icu.lookupFunction<
        Int32 Function(Pointer<Uint16>, Int32, _Status),
        int Function(Pointer<Uint16>, int, _Status)
      >('ucal_getDefaultTimeZone'),
      _canonical = icu.lookupFunction<
        Int32 Function(Pointer<Uint16>, Int32, Pointer<Uint16>, Int32, Pointer<Int8>, _Status),
        int Function(Pointer<Uint16>, int, Pointer<Uint16>, int, Pointer<Int8>, _Status)
      >('ucal_getCanonicalTimeZoneID'),
      _openZones = icu.lookupFunction<
        Pointer<Void> Function(_Status),
        Pointer<Void> Function(_Status)
      >('ucal_openTimeZones'),
      _next = icu.lookupFunction<
        Pointer<Utf8> Function(Pointer<Void>, Pointer<Int32>, _Status),
        Pointer<Utf8> Function(Pointer<Void>, Pointer<Int32>, _Status)
      >('uenum_next'),
      _closeEnum = icu.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('uenum_close'),
      _dataVersion = icu.lookupFunction<
        Pointer<Utf8> Function(_Status),
        Pointer<Utf8> Function(_Status)
      >('ucal_getTZDataVersion');

  static PublishTimeZones? _instance;
  static bool _loaded = false;

  /// Null when ICU is unavailable (not Windows, or Windows older than 1903).
  static PublishTimeZones? get instance {
    if (_loaded) return _instance;
    _loaded = true;
    if (!Platform.isWindows) return null;
    try {
      _instance = PublishTimeZones._(DynamicLibrary.open('icu.dll'));
    } on Object {
      _instance = null;
    }
    return _instance;
  }

  // ICU enum values (ucal.h).
  static const _gregorian = 1;
  static const _repeatedWallTime = 3;
  static const _skippedWallTime = 4;
  static const _wallTimeLast = 0;
  static const _wallTimeFirst = 1;
  static const _wallTimeNextValid = 2;
  static const _year = 1, _month = 2, _date = 5, _hourOfDay = 11;
  static const _minute = 12, _second = 13, _zoneOffset = 15, _dstOffset = 16;

  final Pointer<Void> Function(Pointer<Uint16>, int, Pointer<Utf8>, int, _Status) _open;
  final void Function(Pointer<Void>) _close;
  final void Function(Pointer<Void>) _clear;
  final void Function(Pointer<Void>, int, int) _setAttribute;
  final void Function(Pointer<Void>, int, int, int, int, int, int, _Status) _setDateTime;
  final double Function(Pointer<Void>, _Status) _getMillis;
  final void Function(Pointer<Void>, double, _Status) _setMillis;
  final int Function(Pointer<Void>, int, _Status) _get;
  final int Function(Pointer<Uint16>, int, _Status) _defaultZone;
  final int Function(Pointer<Uint16>, int, Pointer<Uint16>, int, Pointer<Int8>, _Status) _canonical;
  final Pointer<Void> Function(_Status) _openZones;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Int32>, _Status) _next;
  final void Function(Pointer<Void>) _closeEnum;
  final Pointer<Utf8> Function(_Status) _dataVersion;

  static void _check(_Status status, String operation) {
    if (status.value > 0) {
      throw StateError('ICU $operation failed with code ${status.value}');
    }
  }

  T _withStatus<T>(T Function(_Status status, Arena arena) body) =>
      using((arena) {
        final status = arena<Int32>()..value = 0;
        return body(status, arena);
      });

  /// The system time zone as an IANA identifier.
  String get defaultZoneId => _withStatus((status, arena) {
    final buffer = arena<Uint16>(128);
    final length = _defaultZone(buffer, 128, status);
    _check(status, 'getDefaultTimeZone');
    return String.fromCharCodes(buffer.asTypedList(length));
  });

  String? get dataVersion => _withStatus((status, _) {
    final version = _dataVersion(status);
    return status.value > 0 || version == nullptr ? null : version.toDartString();
  });

  bool isValid(String zoneId) => _withStatus((status, arena) {
    final id = _utf16(zoneId, arena);
    final result = arena<Uint16>(128);
    final system = arena<Int8>();
    _canonical(id, zoneId.length, result, 128, system, status);
    return status.value <= 0 && system.value != 0;
  });

  List<String> zoneIds() => _withStatus((status, arena) {
    final enumeration = _openZones(status);
    _check(status, 'openTimeZones');
    final length = arena<Int32>();
    final ids = <String>[];
    try {
      while (true) {
        final next = _next(enumeration, length, status);
        _check(status, 'uenum_next');
        if (next == nullptr) break;
        ids.add(next.toDartString(length: length.value));
      }
    } finally {
      _closeEnum(enumeration);
    }
    return ids;
  });

  /// Local wall time (fields of a `DateTime.utc`) and UTC offset of
  /// [instantUtc] in [zoneId].
  ({DateTime wall, int offsetMinutes}) localize(
    String zoneId,
    DateTime instantUtc,
  ) => _calendar(zoneId, (calendar, status) {
    _setMillis(
      calendar,
      instantUtc.toUtc().millisecondsSinceEpoch.toDouble(),
      status,
    );
    _check(status, 'setMillis');
    int field(int index) {
      final value = _get(calendar, index, status);
      _check(status, 'get');
      return value;
    }

    return (
      wall: DateTime.utc(
        field(_year),
        field(_month) + 1,
        field(_date),
        field(_hourOfDay),
        field(_minute),
        field(_second),
      ),
      offsetMinutes: (field(_zoneOffset) + field(_dstOffset)) ~/ 60000,
    );
  });

  /// UTC instants for the wall time `wall` in [zoneId], detecting repeated and
  /// skipped local times. Wall times are carried in the fields of a
  /// `DateTime.utc` value: a local `DateTime` would already have been shifted
  /// by the computer's own zone rules.
  PublishWallTimeResolution resolve(String zoneId, DateTime wall) {
    if (!wall.isUtc) {
      throw ArgumentError.value(wall, 'wall', 'Use DateTime.utc fields');
    }
    if (!isValid(zoneId)) {
      throw ArgumentError.value(zoneId, 'zoneId', 'Unknown time zone');
    }
    DateTime instant(int repeated) => _calendar(zoneId, (calendar, status) {
      _setAttribute(calendar, _repeatedWallTime, repeated);
      _setAttribute(calendar, _skippedWallTime, _wallTimeNextValid);
      // ucal_open starts at the current time; drop its milliseconds.
      _clear(calendar);
      _setDateTime(
        calendar,
        wall.year,
        wall.month - 1,
        wall.day,
        wall.hour,
        wall.minute,
        wall.second,
        status,
      );
      _check(status, 'setDateTime');
      final millis = _getMillis(calendar, status);
      _check(status, 'getMillis');
      return DateTime.fromMillisecondsSinceEpoch(millis.round(), isUtc: true);
    });
    final earlier = instant(_wallTimeFirst);
    final later = instant(_wallTimeLast);
    final local = localize(zoneId, earlier);
    final sameWall =
        local.wall.year == wall.year &&
        local.wall.month == wall.month &&
        local.wall.day == wall.day &&
        local.wall.hour == wall.hour &&
        local.wall.minute == wall.minute &&
        local.wall.second == wall.second;
    return PublishWallTimeResolution(
      kind: !sameWall
          ? PublishWallTimeKind.skipped
          : earlier != later
          ? PublishWallTimeKind.ambiguous
          : PublishWallTimeKind.exact,
      earlierUtc: earlier,
      laterUtc: later,
      earlierOffsetMinutes: local.offsetMinutes,
      laterOffsetMinutes: localize(zoneId, later).offsetMinutes,
    );
  }

  T _calendar<T>(String zoneId, T Function(Pointer<Void>, _Status) body) =>
      _withStatus((status, arena) {
        final calendar = _open(
          _utf16(zoneId, arena),
          zoneId.length,
          nullptr,
          _gregorian,
          status,
        );
        _check(status, 'ucal_open');
        try {
          return body(calendar, status);
        } finally {
          _close(calendar);
        }
      });

  static Pointer<Uint16> _utf16(String text, Arena arena) {
    final units = text.codeUnits;
    final pointer = arena<Uint16>(units.length + 1);
    pointer.asTypedList(units.length + 1)
      ..setAll(0, units)
      ..[units.length] = 0;
    return pointer;
  }
}

String _two(int value) => value.toString().padLeft(2, '0');

/// `YYYY-MM-DDTHH:MM:SS` without an offset.
String publishWallTimeText(DateTime wall) =>
    '${wall.year.toString().padLeft(4, '0')}-${_two(wall.month)}-${_two(wall.day)}'
    'T${_two(wall.hour)}:${_two(wall.minute)}:${_two(wall.second)}';

DateTime? parsePublishWallTime(String text) {
  final match = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?$',
  ).firstMatch(text);
  if (match == null) return null;
  int part(int index) => int.parse(match.group(index) ?? '0');
  return DateTime.utc(part(1), part(2), part(3), part(4), part(5), part(6));
}

/// Builds a schedule for a wall time in [zoneId]. A repeated time needs an
/// explicit [choice] ([PublishDstResolution.earlier] or `later`); a skipped
/// time is accepted only with [PublishDstResolution.shiftedForward].
PublishSchedule? publishScheduleFor(
  PublishTimeZones zones,
  String zoneId,
  DateTime wall, {
  PublishDstResolution? choice,
}) {
  final resolution = zones.resolve(zoneId, wall);
  final dst = switch (resolution.kind) {
    PublishWallTimeKind.exact => PublishDstResolution.exact,
    PublishWallTimeKind.ambiguous =>
      choice == PublishDstResolution.earlier ||
              choice == PublishDstResolution.later
          ? choice!
          : null,
    PublishWallTimeKind.skipped =>
      choice == PublishDstResolution.shiftedForward ? choice! : null,
  };
  if (dst == null) return null;
  final instant = resolution.instantFor(dst);
  return PublishSchedule(
    instantUtc: instant,
    timeZoneId: zoneId,
    wallTime: publishWallTimeText(wall),
    offsetMinutes: dst == PublishDstResolution.later
        ? resolution.laterOffsetMinutes
        : resolution.earlierOffsetMinutes,
    dstResolution: dst,
  );
}

/// The instant the stored wall time maps to under the current zone rules, or
/// null when it cannot be checked (unknown zone, ICU unavailable).
DateTime? currentInstantFor(PublishTimeZones? zones, PublishSchedule schedule) {
  final wall = parsePublishWallTime(schedule.wallTime);
  if (zones == null || wall == null || !zones.isValid(schedule.timeZoneId)) {
    return null;
  }
  final resolution = zones.resolve(schedule.timeZoneId, wall);
  if (resolution.kind == PublishWallTimeKind.skipped &&
      schedule.dstResolution != PublishDstResolution.shiftedForward) {
    return resolution.earlierUtc;
  }
  return resolution.instantFor(schedule.dstResolution);
}
