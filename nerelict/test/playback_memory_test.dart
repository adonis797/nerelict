import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/models/media_format_hint.dart';
import 'package:nerelict/services/media_source.dart';
import 'package:nerelict/services/playback_identity.dart';
import 'package:nerelict/services/playback_memory.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('续播身份区分方案、端口与语义查询参数', () {
    final first = playbackMemoryKeyForUri(
      Uri.parse(
        'https://Video.Example.com:443/video?id=1&lang=zh&token=old'
        '&X-Amz-Signature=abc&expires=100',
      ),
    );
    final reorderedAndRotated = playbackMemoryKeyForUri(
      Uri.parse(
        'https://video.example.com/video?lang=zh&id=1&sig=new'
        '&X-Amz-Credential=xyz&expires=200',
      ),
    );
    final secondVideo = playbackMemoryKeyForUri(
      Uri.parse('https://video.example.com/video?id=2&lang=zh'),
    );
    final otherPort = playbackMemoryKeyForUri(
      Uri.parse('https://video.example.com:444/video?id=1&lang=zh'),
    );
    final plainHttp = playbackMemoryKeyForUri(
      Uri.parse('http://video.example.com/video?id=1&lang=zh'),
    );

    expect(first, reorderedAndRotated);
    expect(first, 'https://video.example.com:443/video?id=1&lang=zh');
    expect(secondVideo, isNot(first));
    expect(otherPort, isNot(first));
    expect(plainHttp, isNot(first));
  });

  test('精确记录优先，旧 host/path 记录仍可兜底并一起清理', () async {
    final old = PlaybackRecord(
      key: 'video.example.com/video',
      url: 'https://video.example.com/video?id=1',
      title: '旧记录',
      positionMs: 42000,
      durationMs: 120000,
      speed: 1,
      updatedAt: 1,
      local: false,
    );
    final exact = PlaybackRecord(
      key: 'https://video.example.com:443/video?id=2',
      url: 'https://video.example.com/video?id=2',
      title: '精确记录',
      positionMs: 90000,
      durationMs: 120000,
      speed: 1,
      updatedAt: 2,
      local: false,
    );
    final memory = PlaybackMemory();
    await memory.save(old);
    await memory.save(exact);

    expect(
      (await memory.get(
        'https://video.example.com:443/video?id=2',
        legacyKey: 'video.example.com/video',
      ))
          ?.title,
      '精确记录',
    );
    expect(
      (await memory.get(
        'https://video.example.com:443/video?id=3',
        legacyKey: 'video.example.com/video',
      ))
          ?.title,
      '旧记录',
    );

    await memory.migrateLegacy(
      from: 'video.example.com/video',
      to: 'https://video.example.com:443/video?id=3',
    );
    expect(
      (await memory.get('https://video.example.com:443/video?id=3'))?.title,
      '旧记录',
    );
    expect(await memory.get('video.example.com/video'), isNull);

    await memory.remove(
      'https://video.example.com:443/video?id=3',
      legacyKey: 'video.example.com/video',
    );
    expect(
      await memory.get(
        'https://video.example.com:443/video?id=3',
        legacyKey: 'video.example.com/video',
      ),
      isNull,
    );
  });

  test('鉴权头按白名单持久化且旧记录保持兼容', () {
    final record = PlaybackRecord.fromJson(<String, dynamic>{
      'key': 'https://cdn.example.com:443/a.mp4',
      'url': 'https://cdn.example.com/a.mp4',
      'title': '鉴权视频',
      'positionMs': 12000,
      'durationMs': 60000,
      'speed': 1.25,
      'updatedAt': 10,
      'local': false,
      'customHeaders': <String, dynamic>{
        'Authorization': 'Bearer secret',
        'X-Playback-Token': 'custom',
        'Cookie': 'session=must-not-persist',
        'Referer': 'https://evil.example',
        'X-Bad\nHeader': 'line-break',
      },
    });

    expect(record, isNotNull);
    expect(record!.customHeaders, <String, String>{
      'Authorization': 'Bearer secret',
      'X-Playback-Token': 'custom',
    });
    final encoded = record.toJson();
    expect(
      encoded['customHeaders'],
      <String, String>{
        'Authorization': 'Bearer secret',
        'X-Playback-Token': 'custom',
      },
    );
    final legacy = PlaybackRecord.fromJson(<String, dynamic>{
      'key': 'file:/old.mp4',
      'url': '/old.mp4',
      'title': '旧文件',
      'positionMs': 5000,
      'durationMs': 0,
      'speed': 1,
      'updatedAt': 1,
      'local': true,
    });
    expect(legacy?.customHeaders, isEmpty);
  });

  test('并发写入串行合并，不丢记录', () async {
    final memory = PlaybackMemory();
    await Future.wait(
      List<Future<void>>.generate(
        24,
        (index) => memory.save(PlaybackRecord(
          key: 'https://cdn.example.com:443/item/$index',
          url: 'https://cdn.example.com/item/$index',
          title: '视频 $index',
          positionMs: 1000 + index,
          durationMs: 60000,
          speed: 1,
          updatedAt: index,
          local: false,
        )),
      ),
    );

    final records = await memory.all();
    expect(records, hasLength(24));
    expect(
      records.map((record) => record.title).toSet(),
      List<String>.generate(24, (index) => '视频 $index').toSet(),
    );
  });

  test('已落盘数据只保留白名单请求头', () async {
    final raw = jsonEncode(<Map<String, dynamic>>[
      <String, dynamic>{
        'key': 'https://cdn.example.com:443/a.mp4',
        'url': 'https://cdn.example.com/a.mp4',
        'title': '测试',
        'positionMs': 5000,
        'durationMs': 10000,
        'speed': 1,
        'updatedAt': 1,
        'local': false,
        'customHeaders': <String, String>{
          'X-Auth': 'ok',
          'Cookie': 'nope',
        },
      },
    ]);
    SharedPreferences.setMockInitialValues(<String, Object>{
      PlaybackMemory.kStorageKey: raw,
    });

    final records = await PlaybackMemory().all();
    expect(records.single.customHeaders, <String, String>{'X-Auth': 'ok'});
  });

  test('格式提示兼容旧记录，自动采集头不写进进度记录', () {
    final record = PlaybackRecord.fromJson(<String, dynamic>{
      'key': 'https://cdn.example.com:443/noext',
      'url': 'https://cdn.example.com/noext',
      'title': '无后缀 HLS',
      'positionMs': 7000,
      'durationMs': 60000,
      'speed': 1,
      'updatedAt': 2,
      'local': false,
      'formatHint': 'hls',
    });
    expect(record?.formatHint, MediaFormatHint.hls);
    expect(record?.toJson()['formatHint'], 'hls');

    final legacy = PlaybackRecord.fromJson(<String, dynamic>{
      'key': 'https://cdn.example.com:443/a.mp4',
      'url': 'https://cdn.example.com/a.mp4',
      'title': '旧记录',
      'positionMs': 5000,
      'durationMs': 60000,
      'speed': 1,
      'updatedAt': 1,
      'local': false,
    });
    expect(legacy?.formatHint, isNull);
    expect(legacy?.toJson().containsKey('formatHint'), isFalse);

    final unknown = PlaybackRecord.fromJson(<String, dynamic>{
      'key': 'https://cdn.example.com:443/noext',
      'url': 'https://cdn.example.com/noext',
      'title': '未知格式',
      'positionMs': 5000,
      'durationMs': 60000,
      'speed': 1,
      'updatedAt': 1,
      'local': false,
      'format': 'future-container',
    });
    expect(unknown?.formatHint, MediaFormatHint.unknown);

    expect(
      PlaybackRecord.headersForStorage(
        headers: const <String, String>{
          'X-Token': 'temporary',
          'Cookie': 'never',
        },
        ephemeral: true,
      ),
      isEmpty,
    );
    expect(
      PlaybackRecord.headersForStorage(
        headers: const <String, String>{
          'X-Token': 'manual',
          'Cookie': 'never',
        },
        ephemeral: false,
      ),
      const <String, String>{'X-Token': 'manual'},
    );
  });

  test('显式格式提示优先于后缀，旧记录缺提示才回退后缀', () {
    final explicit = MediaSource.parse(
      url: 'https://cdn.example.com/noext',
      formatHint: MediaFormatHint.hls,
    );
    expect(explicit.kind, MediaKind.hls);
    expect(explicit.formatHint, MediaFormatHint.hls);

    final explicitlyUnknown = MediaSource.parse(
      url: 'https://cdn.example.com/looks.m3u8',
      formatHint: MediaFormatHint.unknown,
    );
    expect(explicitlyUnknown.kind, MediaKind.unknown);
    expect(explicitlyUnknown.formatHint, MediaFormatHint.unknown);

    final legacy = MediaSource.parse(
      url: 'https://cdn.example.com/legacy.mp4',
    );
    expect(legacy.kind, MediaKind.progressive);
    expect(legacy.formatHint, MediaFormatHint.progressive);
  });
}
