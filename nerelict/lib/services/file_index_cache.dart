import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'file_kinds.dart';

/// 磁盘索引缓存的内容（0.10.2）
class CachedFileIndex {
  const CachedFileIndex({
    required this.root,
    required this.extraRoots,
    required this.scannedAt,
    required this.truncated,
    required this.incomplete,
    required this.errors,
    required this.files,
    required this.dirs,
  });

  final String root;
  final List<String> extraRoots;
  final DateTime scannedAt;
  final bool truncated;
  final bool incomplete;
  final int errors;
  final List<LocalFile> files;
  final List<LocalFile> dirs;
}

/// 文件索引缓存的版本化编解码与原子写入
///
/// 布局：8 字节魔数 `NERIDX01` + 4 字节大端 FNV-1a 32 校验和 + UTF-8 JSON 负载
/// 纯 Dart、不依赖 Flutter 插件；缓存损坏 / 版本不符一律当作未命中，不阻断全盘扫描
class FileIndexCache {
  const FileIndexCache._();

  static const int schemaVersion = 1;
  static const String magicText = 'NERIDX01';
  static const int maxBytes = 64 * 1024 * 1024;
  static const Duration maxAge = Duration(days: 7);
  static const int offloadThreshold = 128 * 1024;
  static final List<int> _magic = ascii.encode(magicText);

  static int checksum32(List<int> bytes, [int start = 0]) {
    var hash = 0x811C9DC5;
    for (var i = start; i < bytes.length; i++) {
      hash ^= bytes[i];
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash;
  }

  static Uint8List encode(CachedFileIndex data) {
    final payload = utf8.encode(jsonEncode(<String, Object?>{
      'schema': schemaVersion,
      'root': data.root,
      'extraRoots': data.extraRoots,
      'scannedAtMs': data.scannedAt.millisecondsSinceEpoch,
      'truncated': data.truncated,
      'incomplete': data.incomplete,
      'errors': data.errors,
      'files': <List<Object>>[
        for (final f in data.files)
          if (!f.isDir)
            <Object>[
              f.path,
              f.name,
              f.size,
              f.modifiedAt.millisecondsSinceEpoch,
              f.kind.index,
            ],
      ],
      'dirs': <List<Object>>[
        for (final d in data.dirs)
          if (d.isDir)
            <Object>[
              d.path,
              d.name,
              d.modifiedAt.millisecondsSinceEpoch,
            ],
      ],
    }));
    final checksum = checksum32(payload);
    final header = ByteData(4)..setUint32(0, checksum, Endian.big);
    final out = BytesBuilder(copy: false)
      ..add(_magic)
      ..add(header.buffer.asUint8List())
      ..add(payload);
    return out.takeBytes();
  }

  static CachedFileIndex? decode(Uint8List bytes) {
    if (bytes.length < 12 || bytes.length > maxBytes) return null;
    for (var i = 0; i < _magic.length; i++) {
      if (bytes[i] != _magic[i]) return null;
    }
    final expected = ByteData.sublistView(bytes, 8, 12).getUint32(0, Endian.big);
    if (checksum32(bytes, 12) != expected) return null;
    try {
      final raw = jsonDecode(utf8.decode(bytes.sublist(12)));
      if (raw is! Map<String, dynamic>) return null;
      if ((raw['schema'] as num?)?.toInt() != schemaVersion) return null;
      final root = raw['root'];
      if (root is! String) return null;
      final extraRaw = raw['extraRoots'];
      if (extraRaw is! List) return null;
      final extraRoots = <String>[];
      for (final e in extraRaw) {
        if (e is! String) return null;
        extraRoots.add(e);
      }
      final fileRaw = raw['files'];
      final dirRaw = raw['dirs'];
      if (fileRaw is! List || dirRaw is! List) return null;
      final files = <LocalFile>[];
      for (final item in fileRaw) {
        if (item is! List || item.length < 5) return null;
        final path = item[0];
        final name = item[1];
        final size = item[2];
        final modifiedMs = item[3];
        final kindIndex = item[4];
        if (path is! String ||
            name is! String ||
            size is! num ||
            modifiedMs is! num ||
            kindIndex is! num) {
          return null;
        }
        final k = kindIndex.toInt();
        if (k < 0 || k >= LocalFileKind.values.length) return null;
        files.add(LocalFile(
          path: path,
          name: name,
          size: size.toInt(),
          modifiedAt: DateTime.fromMillisecondsSinceEpoch(modifiedMs.toInt()),
          kind: LocalFileKind.values[k],
        ));
      }
      final dirs = <LocalFile>[];
      for (final item in dirRaw) {
        if (item is! List || item.length < 3) return null;
        final path = item[0];
        final name = item[1];
        final modifiedMs = item[2];
        if (path is! String || name is! String || modifiedMs is! num) {
          return null;
        }
        dirs.add(LocalFile(
          path: path,
          name: name,
          size: 0,
          modifiedAt: DateTime.fromMillisecondsSinceEpoch(modifiedMs.toInt()),
          kind: LocalFileKind.other,
          isDir: true,
        ));
      }
      return CachedFileIndex(
        root: root,
        extraRoots: extraRoots,
        scannedAt:
            DateTime.fromMillisecondsSinceEpoch((raw['scannedAtMs'] as num).toInt()),
        truncated: raw['truncated'] == true,
        incomplete: raw['incomplete'] == true,
        errors: (raw['errors'] as num?)?.toInt() ?? 0,
        files: List<LocalFile>.unmodifiable(files),
        dirs: List<LocalFile>.unmodifiable(dirs),
      );
    } catch (_) {
      return null;
    }
  }

  /// 读缓存；文件不存在、过大、损坏、版本不符都返回 null
  static Future<CachedFileIndex?> read(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final len = await file.length();
      if (len < 12 || len > maxBytes) return null;
      final bytes = await file.readAsBytes();
      if (bytes.length >= offloadThreshold) {
        try {
          return await Isolate.run(() => decode(bytes));
        } catch (_) {
          // isolate 不可用时退回当前 isolate，缓存仍然可用
        }
      }
      return decode(bytes);
    } catch (_) {
      return null;
    }
  }

  /// 原子写入：先写同目录临时文件并 flush，再 rename 替换目标
  static Future<void> write(String path, CachedFileIndex data) async {
    final bytes = encode(data);
    final target = File(path);
    if (!await target.parent.exists()) {
      await target.parent.create(recursive: true);
    }
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final tmp = File('$path.tmp.$pid.$stamp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      try {
        await tmp.rename(path);
      } catch (_) {
        // 某些平台 rename 不能覆盖旧文件：删旧后重试，失败最多损失一次缓存
        try {
          if (await target.exists()) await target.delete();
          await tmp.rename(path);
        } catch (_) {
          rethrow;
        }
      }
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }
}
