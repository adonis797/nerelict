/// 右上角的「标签数」按钮（0.8.0 统一）。
///
/// 0.7.x 时右上角两套：首页是「图标 + 角标」、网页形态**根本没有**标签入口——
/// 切标签必须先回首页，是全应用最绕的一条路。0.8.0 把主界面也算成标签后，
/// 两种形态的右上角都固定成这一个按钮：方框 + 数字 + ⋮，点方框进切换器。
///
/// **没有 `+`**：新建标签只留在切换器顶栏（低频动作不占顶部空间）。
///
/// 下载进行中的小圆点挂在这里——0.6.1 起它挂在底部工具条的标签按钮上，
/// 底栏删除后能力不能丢。
library;

import 'package:flutter/material.dart';

import '../app_theme.dart';

/// 方框 + 数字，点进标签切换器。
class TabCountButton extends StatelessWidget {
  const TabCountButton({
    super.key,
    required this.count,
    required this.onTap,
    this.max = 20,
    this.hasActiveDownload = false,
    this.tooltip,
  });

  /// 当前标签数（0.8.0 起含主界面，恒 ≥1）。
  final int count;

  final VoidCallback onTap;

  /// 上限，用于 tooltip 文案。
  final int max;

  /// 有下载在进行中：右上角挂一个小圆点。
  final bool hasActiveDownload;

  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return Tooltip(
      message: tooltip ?? '标签页 · 共 $count 个，最多 $max 个',
      child: InkWell(
        onTap: onTap,
        // 方框的点击区域比图标大一圈：图标本身只有 19px，拇指不好点
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              // Chrome 的形态：两层错开的方框表示「多个标签」
              SizedBox(
                width: 22,
                height: 22,
                child: Stack(
                  children: <Widget>[
                    Positioned(
                      right: 0,
                      top: 0,
                      child: Container(
                        width: 16,
                        height: 16,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: p.textFaint, width: 1.4),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      bottom: 0,
                      child: Container(
                        width: 16,
                        height: 16,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: p.bg,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: p.textSub, width: 1.4),
                        ),
                        child: Text(
                          '$count',
                          style: TextStyle(
                            fontSize: 9.5,
                            height: 1,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // 下载进行中：与数字无关的小圆点，位置在方框右上角外侧
              if (hasActiveDownload)
                Positioned(
                  right: -3,
                  top: -3,
                  child: Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: p.accent,
                      shape: BoxShape.circle,
                      border: Border.all(color: p.bg, width: 1.5),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
