import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

enum AppDiagnosticError { framework, unhandled }

/// Recent, structured events for user-initiated export. Never store raw logs.
class DiagnosticLog {
  DiagnosticLog({
    Future<Directory> Function()? directory,
    DateTime Function()? now,
  }) : _directory = directory ?? getApplicationCacheDirectory,
       _now = now ?? DateTime.now;

  static final DiagnosticLog instance = DiagnosticLog();
  static const int _maxEntries = 300;
  static const Duration _retention = Duration(hours: 48);
  static final RegExp _name = RegExp(r'^[a-z][a-zA-Z0-9_]{0,39}$');
  static const String _sourceLocation =
      r'[a-z0-9_/]{1,120}\.dart:\d{1,6}:\d{1,6}';
  static final RegExp _sourceFrame = RegExp(
    '\\(package:apexduanju/($_sourceLocation)\\)(?:\\n|\$)',
  );
  static final RegExp _sourceValue = RegExp('^$_sourceLocation\$');

  final Future<Directory> Function() _directory;
  final DateTime Function() _now;
  final List<Map<String, Object>> _pending = [];
  List<Map<String, Object>> _saved = [];
  Timer? _saveTimer;

  // POSIX file locks are process-wide, not per DiagnosticLog instance.
  static Future<void> _writes = Future<void>.value();

  /// Only pass fixed names, enums, booleans and numeric diagnostics.
  void record(String event, [Map<String, Object> fields = const {}]) {
    if (!_name.hasMatch(event)) return;
    _record(event, {
      for (final field in fields.entries)
        if (_name.hasMatch(field.key) &&
            field.key != 'event' &&
            field.key != 'time' &&
            field.key != 'source' &&
            (field.value is bool ||
                field.value is num && (field.value as num).isFinite ||
                field.value is Enum &&
                    _name.hasMatch((field.value as Enum).name)))
          field.key: switch (field.value) {
            final Enum value => value.name,
            final Object value => value,
          },
    });
  }

  void recordAppError(AppDiagnosticError kind, StackTrace? stack) {
    final String? source = stack == null
        ? null
        : _sourceFrame.firstMatch(stack.toString())?.group(1);
    _record('app_error', {'kind': kind.name, 'source': ?source});
  }

  void _record(String event, Map<String, Object> fields) {
    _pending.add({
      'time': _now().millisecondsSinceEpoch,
      'event': event,
      ...fields,
    });
    if (_pending.length > _maxEntries) _pending.removeAt(0);
    _saveTimer ??= Timer(
      const Duration(milliseconds: 400),
      () => unawaited(flush()),
    );
  }

  List<Map<String, Object>> _recent(List<Map<String, Object>> entries) {
    final int cutoff = _now().subtract(_retention).millisecondsSinceEpoch;
    int time(Map<String, Object> entry) => entry['time'] as int;
    final ordered = entries.indexed
        .where((entry) => time(entry.$2) >= cutoff)
        .toList();
    ordered.sort((a, b) {
      final int byTime = time(a.$2).compareTo(time(b.$2));
      return byTime == 0 ? a.$1.compareTo(b.$1) : byTime;
    });
    return [
      for (final (_, entry) in ordered.skip(
        ordered.length > _maxEntries ? ordered.length - _maxEntries : 0,
      ))
        entry,
    ];
  }

  Future<({List<Map<String, Object>> entries, bool needsRewrite})> _read(
    File file,
  ) async {
    final entries = <Map<String, Object>>[];
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(await file.readAsBytes()));
    } on PathNotFoundException {
      return (entries: entries, needsRewrite: false);
    } on FormatException {
      return (entries: entries, needsRewrite: true);
    }
    if (decoded is! List) return (entries: entries, needsRewrite: true);

    final int now = _now().millisecondsSinceEpoch;
    bool needsRewrite = false;
    for (final value in decoded) {
      if (value case {'time': final int time, 'event': final String event}
          when time <= now && _name.hasMatch(event)) {
        final raw = value as Map<String, dynamic>;
        final entry = <String, Object>{'time': time, 'event': event};
        for (final field in raw.entries) {
          final Object? item = field.value;
          if (field.key == 'time' || field.key == 'event') continue;
          if (_name.hasMatch(field.key) &&
              (field.key == 'source'
                  ? event == 'app_error' &&
                        item is String &&
                        _sourceValue.hasMatch(item)
                  : item is bool ||
                        item is num && item.isFinite ||
                        item is String && _name.hasMatch(item))) {
            entry[field.key] = item!;
          } else {
            needsRewrite = true;
          }
        }
        entries.add(entry);
      } else {
        needsRewrite = true;
      }
    }
    final recent = _recent(entries);
    return (
      entries: recent,
      needsRewrite: needsRewrite || recent.length != entries.length,
    );
  }

  Future<void> flush() {
    _saveTimer?.cancel();
    _saveTimer = null;
    return _writes = _writes.then((_) async {
      final Directory? directory;
      try {
        directory = await _directory();
      } catch (_) {
        // 目录不可得（平台通道未就绪的测试环境等）不是文件错误：
        // 保留未落盘事件，下次 flush 再试。
        return;
      }
      final file = File(
        '${directory.path}${Platform.pathSeparator}apex-diagnostics.json',
      );
      try {
        // Lock a separate file: renaming the data file must not replace the lock.
        final lock = await File('${file.path}.lock').open(mode: FileMode.append);
        try {
          await lock.lock(FileLock.blockingExclusive);
          final cached = await _read(file);
          _saved = cached.entries;
          final batch = _pending.toSet();
          if (batch.isEmpty && !cached.needsRewrite) return;
          final merged = _recent([..._saved, ...batch]);
          final File pending = await File('${file.path}.tmp')
              .writeAsString(jsonEncode(merged));
          await pending.rename(file.path);
          _saved = merged;
          _pending.removeWhere(batch.contains);
        } finally {
          await lock.close();
        }
      } on Exception {
        // Keep unsaved events exportable and retry on the next flush.
      }
    });
  }

  Future<String> buildReport({
    required String appVersion,
    required String platform,
    required String osVersion,
  }) async {
    await flush();
    final output = StringBuffer('ApexDrama 诊断日志\n')
      ..writeln('format=1')
      ..writeln('app_version=$appVersion')
      ..writeln('platform=$platform')
      ..writeln('os_version=$osVersion')
      ..writeln('exported_at=${_now().toUtc().toIso8601String()}')
      ..writeln()
      ..writeln('仅含用于排查的应用和播放事件。不含原始错误文本、播放链接、账号或凭据。')
      ..writeln('播放进度与视频尺寸不是实际出帧的证明。')
      ..writeln();
    final entries = _recent([..._saved, ..._pending]);
    if (entries.isEmpty) output.writeln('暂无近期诊断事件。');
    for (final entry in entries) {
      final String time = DateTime.fromMillisecondsSinceEpoch(
        entry['time'] as int,
        isUtc: true,
      ).toIso8601String();
      output.write('$time ${entry['event']}');
      for (final field in entry.entries) {
        if (field.key == 'time' || field.key == 'event') continue;
        output.write(' ${field.key}=${field.value}');
      }
      output.writeln();
    }
    return output.toString();
  }
}
