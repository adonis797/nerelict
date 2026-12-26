import 'package:path_provider/path_provider.dart';

import 'app_paths.dart';

/// 全盘索引缓存的默认位置：应用私有支持目录，不随缓存清理被误删
Future<String?> defaultFileIndexCachePath() async {
  try {
    final dir = await getApplicationSupportDirectory();
    return joinPath(dir.path, 'nerelict_file_index.cache');
  } catch (_) {
    return null;
  }
}
