import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/media_format_hint.dart';
import 'file_browser.dart';
import 'header_policy.dart';

/// 一条播放进度记忆（断点续播 / 下载页“继续观看”入口的数据源）。
class PlaybackRecord {
  const PlaybackRecord({
    required this.key,
    required this.url,
    required this.title,
    required this.positionMs,
    required this.durationMs,
    required this.speed,
    required this.updatedAt,
    required this.local,
    this.referer,
    this.customHeaders = const <String, String>{},
    this.formatHint,
  });

  final String key;
  final String url;
  final String title;
  final int positionMs;
  final int durationMs;
  final double speed;
  final int updatedAt;
  final bool local;
  final String? referer;
  final Map<String, String> customHeaders;
  final MediaFormatHint? formatHint;

  bool get resumable =>
      positionMs > 3000 && (durationMs <= 0 || positionMs < durationMs * 0.95);

  /// 自动采集的鉴权头只服务当前播放请求，进度记录只保留用户手动入口的头。
  static Map<String, String> headersForStorage({
    required Map<String, String> headers,
    required bool ephemeral,
  }) =>
      ephemeral ? const <String, String>{} : HeaderPolicy.sanitize(headers);

  String get progressText {
    String two(int n) => n.toString().padLeft(2, '0');
    final secs = positionMs ~/ 1000;
    return secs >= 3600
        ? '${two(secs ~/ 3600)}:${two((secs % 3600) ~/ 60)}:${two(secs % 60)}'
        : '${two(secs ~/ 60)}:${two(secs % 60)}';
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'key': key,
        'url': url,
        'title': title,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'speed': speed,
        'updatedAt': updatedAt,
        'local': local,
        if (referer != null) 'referer': referer,
        if (customHeaders.isNotEmpty)
          'customHeaders': HeaderPolicy.sanitize(customHeaders),
        if (formatHint != null) 'formatHint': formatHint!.wireName,
      };

  static PlaybackRecord? fromJson(dynamic raw) {
    try {
      final m = Map<String, dynamic>.from(raw as Map);
      final rawHint =
          m.containsKey('formatHint') ? m['formatHint'] : m['format'];
      return PlaybackRecord(
        key: m['key'] as String? ?? '',
        url: m['url'] as String? ?? '',
        title: m['title'] as String? ?? '',
        positionMs: (m['positionMs'] as num?)?.toInt() ?? 0,
        durationMs: (m['durationMs'] as num?)?.toInt() ?? 0,
        speed: (m['speed'] as num?)?.toDouble() ?? 1.0,
        updatedAt: (m['updatedAt'] as num?)?.toInt() ?? 0,
        local: m['local'] as bool? ?? false,
        referer: m['referer'] as String?,
        customHeaders: _decodeHeaders(m['customHeaders']),
        formatHint: MediaFormatHint.fromWire(rawHint),
      );
    } catch (_) {
      return null;
    }
  }

  static Map<String, String> _decodeHeaders(dynamic raw) {
    if (raw is! Map) return const <String, String>{};
    final values = <String, String>{};
    for (final entry in raw.entries) {
      if (entry.key is String && entry.value is String) {
        values[entry.key as String] = entry.value as String;
      }
    }
    return HeaderPolicy.sanitize(values);
  }
}

/// 播放进度记忆：SharedPreferences 持久化，最多保留 50 条。
class PlaybackMemory {
  static const String kStorageKey = 'nerelict_playback_memory';

  /// 旧版键：首次读取时一次性搬到新键并删除旧键，避免换名后续播记录丢失。
  static const String kLegacyStorageKey = 'ma8_playback_memory';
  static bool _migrationDone = false;
  static Future<void> _writeTail = Future<void>.value();

  static Future<void> _migrate(SharedPreferences prefs) async {
    if (_migrationDone) return;
    _migrationDone = true;
    if (prefs.containsKey(kStorageKey)) return;
    final legacy = prefs.getString(kLegacyStorageKey);
    if (legacy == null) return;
    await prefs.setString(kStorageKey, legacy);
    await prefs.remove(kLegacyStorageKey);
  }

  Future<List<PlaybackRecord>> all() async {
    await _writeTail;
    return _readAll();
  }

  Future<List<PlaybackRecord>> _readAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _migrate(prefs);
      final raw = prefs.getString(kStorageKey);
      if (raw == null) return <PlaybackRecord>[];
      final list = (jsonDecode(raw) as List<dynamic>)
          .map(PlaybackRecord.fromJson)
          .whereType<PlaybackRecord>()
          .where((r) => r.key.isNotEmpty && r.url.isNotEmpty)
          .toList();
      list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      return list;
    } catch (_) {
      return <PlaybackRecord>[];
    }
  }

  Future<PlaybackRecord?> get(String key, {String? legacyKey}) async {
    final items = await all();
    for (final r in items) {
      if (r.key == key) return r;
    }
    if (legacyKey != null && legacyKey != key) {
      for (final r in items) {
        if (r.key == legacyKey) return r;
      }
    }
    return null;
  }

  /// 最近一条可续播记录（下载页“继续观看”用）
  Future<PlaybackRecord?> latestResumable() async {
    final items = await all();
    for (final r in items) {
      if (r.resumable) return r;
    }
    return null;
  }

  Future<void> save(PlaybackRecord record) async {
    await _enqueue(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final items = await _readAll();
        items.removeWhere((r) => r.key == record.key);
        items.insert(0, record);
        if (items.length > 50) items.removeRange(50, items.length);
        await prefs.setString(
          kStorageKey,
          jsonEncode(items.map((r) => r.toJson()).toList()),
        );
      } catch (_) {}
    });
  }

  Future<void> remove(String key, {String? legacyKey}) async {
    await _enqueue(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final items = await _readAll();
        items.removeWhere(
          (r) => r.key == key || (legacyKey != null && r.key == legacyKey),
        );
        await prefs.setString(
          kStorageKey,
          jsonEncode(items.map((r) => r.toJson()).toList()),
        );
      } catch (_) {}
    });
  }

  /// 将旧版宽泛键迁移到精确键；已有精确记录时只清掉旧键，绝不覆盖新进度。
  Future<void> migrateLegacy({
    required String from,
    required String to,
  }) async {
    if (from == to) return;
    await _enqueue(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final items = await _readAll();
        final exactIndex = items.indexWhere((r) => r.key == to);
        final legacyIndex = items.indexWhere((r) => r.key == from);
        if (legacyIndex < 0) return;
        if (exactIndex < 0) {
          final legacy = items[legacyIndex];
          items[legacyIndex] = PlaybackRecord(
            key: to,
            url: legacy.url,
            title: legacy.title,
            positionMs: legacy.positionMs,
            durationMs: legacy.durationMs,
            speed: legacy.speed,
            updatedAt: legacy.updatedAt,
            local: legacy.local,
            referer: legacy.referer,
            customHeaders: legacy.customHeaders,
            formatHint: legacy.formatHint,
          );
        } else {
          items.removeAt(legacyIndex);
        }
        await prefs.setString(
          kStorageKey,
          jsonEncode(items.map((r) => r.toJson()).toList()),
        );
      } catch (_) {}
    });
  }

  Future<void> clear() async {
    await _enqueue(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(kStorageKey);
        await prefs.remove(kLegacyStorageKey);
      } catch (_) {}
    });
  }

  String _retargetPath(String path, String fromDir, String toDir) =>
      '$toDir${path.substring(trimDirPath(fromDir).length)}';

  String _titleOf(String path) {
    final name = baseNameOfPath(path);
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  /// 文件夹重命名 / 移动：同步本地续播记录的 url 与 file: 键（0.10.3）
  Future<void> retargetFolder({
    required String fromDir,
    required String toDir,
  }) async {
    final from = trimDirPath(fromDir);
    final to = trimDirPath(toDir);
    if (sameDirPath(from, to)) return;
    await _enqueue(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final items = await _readAll();
        var changed = false;
        for (var i = 0; i < items.length; i++) {
          final r = items[i];
          if (!r.local || !isUnderDir(trimDirPath(r.url), from)) continue;
          final newUrl = _retargetPath(trimDirPath(r.url), from, to);
          items[i] = PlaybackRecord(
            key: 'file:$newUrl',
            url: newUrl,
            title: _titleOf(newUrl),
            positionMs: r.positionMs,
            durationMs: r.durationMs,
            speed: r.speed,
            updatedAt: r.updatedAt,
            local: true,
            referer: r.referer,
            customHeaders: r.customHeaders,
            formatHint: r.formatHint,
          );
          changed = true;
        }
        if (!changed) return;
        final seen = <String>{};
        items.removeWhere((r) => !seen.add(r.key));
        await prefs.setString(
          kStorageKey,
          jsonEncode(items.map((r) => r.toJson()).toList()),
        );
      } catch (_) {}
    });
  }

  /// 文件夹进回收站：移除其下本地文件的续播记录（0.10.3）
  Future<void> removeFolder(String dir) async {
    final from = trimDirPath(dir);
    await _enqueue(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final items = await _readAll();
        final before = items.length;
        items.removeWhere(
          (r) => r.local && isUnderDir(trimDirPath(r.url), from),
        );
        if (items.length == before) return;
        await prefs.setString(
          kStorageKey,
          jsonEncode(items.map((r) => r.toJson()).toList()),
        );
      } catch (_) {}
    });
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final result = _writeTail.then((_) => action());
    _writeTail = result.catchError((_) {});
    return result;
  }
}
