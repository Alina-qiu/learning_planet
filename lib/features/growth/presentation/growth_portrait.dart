import 'package:flutter/material.dart';

const avatarLabels = {'astronaut': '星际探索员', 'explorer': '自然观察员'};

/// Static, compact presentation of the server-confirmed appearance slots.
class GrowthPortrait extends StatelessWidget {
  const GrowthPortrait({required this.data, this.size = 80, super.key});

  final Map<String, dynamic> data;
  final double size;

  @override
  Widget build(BuildContext context) {
    final appearance = data['appearance'] as Map? ?? const {};
    final assets = (data['assets'] as List? ?? const []).whereType<Map>();
    String title(String slot, String fallback) {
      final key = appearance[slot];
      if (key == null) return '未选择';
      return assets
              .where((asset) => asset['key'] == key)
              .map((asset) => asset['title'])
              .whereType<String>()
              .firstOrNull ??
          fallback;
    }

    final colors = Theme.of(context).colorScheme;
    final avatar = appearance['avatar'] ?? 'astronaut';
    final outfit = appearance['outfit'] as String?;
    final badge = appearance['badge'] as String?;
    final pet = appearance['pet'] as String?;
    return Semantics(
      label:
          '我的角色：${avatarLabels[avatar] ?? '基础角色'}，装扮${title('outfit', '已穿戴')}，徽章${title('badge', '已佩戴')}，伙伴${title('pet', '已选择')}',
      image: true,
      child: ExcludeSemantics(
        child: SizedBox.square(
          dimension: size,
          child: Stack(
            alignment: Alignment.center,
            children: [
              FractionallySizedBox(
                widthFactor: .8,
                heightFactor: .8,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: outfit == null
                        ? colors.primaryContainer
                        : colors.tertiaryContainer,
                  ),
                  child: Center(
                    child: Icon(
                      avatar == 'explorer' ? Icons.forest : Icons.rocket_launch,
                      size: size * .43,
                      color: outfit == null
                          ? colors.onPrimaryContainer
                          : colors.onTertiaryContainer,
                    ),
                  ),
                ),
              ),
              if (outfit != null)
                Positioned.fill(
                  child: CustomPaint(painter: _OutfitPainter(outfit, colors)),
                ),
              if (badge != null)
                Positioned(
                  left: 0,
                  bottom: 0,
                  child: _Emblem(
                    size: size * .36,
                    background: colors.primaryContainer,
                    child: Icon(
                      switch (badge) {
                        'streak7' => Icons.military_tech_rounded,
                        'level5' => Icons.star_rounded,
                        'level15' => Icons.dark_mode_rounded,
                        'level30' => Icons.wb_sunny_rounded,
                        'level45' => Icons.auto_awesome_rounded,
                        _ => Icons.workspace_premium,
                      },
                      size: size * .29,
                      color: colors.onPrimaryContainer,
                    ),
                  ),
                ),
              if (pet != null)
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: _Emblem(
                    size: size * .38,
                    background: colors.secondaryContainer,
                    child: switch (pet) {
                      'starter_rabbit' || 'level20' || 'level35' => CustomPaint(
                        size: Size.square(size * .34),
                        painter: _CompanionPainter(pet, colors),
                      ),
                      _ => Icon(
                        pet == 'starter_star' ? Icons.star_rounded : Icons.pets,
                        size: size * .30,
                        color: colors.onSecondaryContainer,
                      ),
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Emblem extends StatelessWidget {
  const _Emblem({
    required this.size,
    required this.background,
    required this.child,
  });

  final double size;
  final Color background;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: background,
      shape: BoxShape.circle,
      border: Border.all(
        color: Theme.of(context).colorScheme.surface,
        width: size * .06,
      ),
    ),
    child: child,
  );
}

// The outline uses the theme's matching on-container ink. All coordinates are
// in a 100-unit canvas, so silhouettes keep their proportions at either size.
class _OutfitPainter extends CustomPainter {
  const _OutfitPainter(this.outfit, this.colors);
  final String outfit;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 100, size.height / 100);
    final ink = colors.onTertiaryContainer;
    final fabric = Paint()..color = colors.tertiaryContainer;
    final outline = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.8
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    final solid = Paint()..color = colors.tertiary;
    void shape(Path path) {
      canvas.drawPath(path, fabric);
      canvas.drawPath(path, outline);
    }

    switch (outfit) {
      case 'level10': // A short pointed cape, open at the centre.
        shape(
          Path()
            ..moveTo(38, 51)
            ..lineTo(29, 57)
            ..lineTo(16, 80)
            ..lineTo(39, 73)
            ..lineTo(49, 57)
            ..lineTo(60, 74)
            ..lineTo(82, 80)
            ..lineTo(69, 56)
            ..lineTo(62, 51)
            ..quadraticBezierTo(51, 62, 38, 51)
            ..close(),
        );
        canvas.drawCircle(const Offset(50, 57), 3.2, solid);
      case 'level40': // Wide scalloped space cape with a four-point star.
        shape(
          Path()
            ..moveTo(34, 50)
            ..quadraticBezierTo(25, 58, 10, 77)
            ..quadraticBezierTo(21, 72, 28, 82)
            ..quadraticBezierTo(35, 74, 39, 82)
            ..lineTo(50, 61)
            ..lineTo(62, 82)
            ..quadraticBezierTo(69, 74, 75, 82)
            ..quadraticBezierTo(82, 72, 90, 77)
            ..quadraticBezierTo(77, 58, 65, 50)
            ..quadraticBezierTo(50, 62, 34, 50)
            ..close(),
        );
        canvas.drawPath(
          Path()
            ..moveTo(30, 58)
            ..lineTo(32, 63)
            ..lineTo(37, 65)
            ..lineTo(32, 67)
            ..lineTo(30, 72)
            ..lineTo(28, 67)
            ..lineTo(23, 65)
            ..lineTo(28, 63)
            ..close(),
          solid,
        );
      case 'level25': // Expedition hat with a broad brim and a hatband.
        shape(
          Path()
            ..moveTo(27, 29)
            ..lineTo(33, 15)
            ..quadraticBezierTo(35, 11, 44, 14)
            ..quadraticBezierTo(50, 17, 55, 14)
            ..quadraticBezierTo(63, 10, 66, 16)
            ..lineTo(72, 29)
            ..close(),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTRB(20, 27, 80, 34),
            const Radius.circular(4),
          ),
          solid,
        );
      case 'level50': // Three crown points and a distinct jewel.
        shape(
          Path()
            ..moveTo(27, 13)
            ..lineTo(41, 22)
            ..lineTo(50, 8)
            ..lineTo(59, 22)
            ..lineTo(74, 13)
            ..lineTo(69, 35)
            ..lineTo(31, 35)
            ..close(),
        );
        canvas.drawPath(
          Path()
            ..moveTo(50, 22)
            ..lineTo(54, 27)
            ..lineTo(50, 32)
            ..lineTo(46, 27)
            ..close(),
          solid,
        );
      case 'streak30': // A celebratory sash with a forked ribbon end.
        shape(
          Path()
            ..moveTo(31, 22)
            ..lineTo(22, 28)
            ..lineTo(62, 72)
            ..lineTo(64, 82)
            ..lineTo(70, 77)
            ..lineTo(77, 78)
            ..lineTo(72, 66)
            ..close(),
        );
        canvas.drawCircle(const Offset(31, 30), 3, solid);
      default: // Still show an equipped slot if a newer catalog adds an outfit.
        canvas.drawCircle(const Offset(50, 50), 38.5, outline);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OutfitPainter old) =>
      old.outfit != outfit || old.colors != colors;
}

class _CompanionPainter extends CustomPainter {
  const _CompanionPainter(this.pet, this.colors);
  final String pet;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 100, size.height / 100);
    final ink = Paint()..color = colors.onSecondaryContainer;
    final light = Paint()..color = colors.secondaryContainer;
    if (pet == 'starter_rabbit') {
      canvas.drawOval(const Rect.fromLTRB(24, 3, 42, 58), ink);
      canvas.drawOval(const Rect.fromLTRB(57, 3, 75, 58), ink);
      canvas.drawOval(const Rect.fromLTRB(30, 12, 36, 43), light);
      canvas.drawOval(const Rect.fromLTRB(63, 12, 69, 43), light);
      canvas.drawOval(const Rect.fromLTRB(15, 41, 85, 92), ink);
    } else if (pet == 'level20') {
      canvas.drawPath(
        Path()
          ..moveTo(13, 18)
          ..lineTo(40, 38)
          ..quadraticBezierTo(50, 35, 60, 38)
          ..lineTo(87, 18)
          ..lineTo(87, 64)
          ..quadraticBezierTo(84, 89, 50, 90)
          ..quadraticBezierTo(16, 89, 13, 64)
          ..close(),
        ink,
      );
    } else {
      canvas.drawCircle(const Offset(25, 29), 17, ink);
      canvas.drawCircle(const Offset(75, 29), 17, ink);
      canvas.drawOval(const Rect.fromLTRB(14, 30, 86, 93), ink);
      canvas.drawOval(const Rect.fromLTRB(38, 66, 62, 82), light);
    }
    canvas.drawCircle(const Offset(36, 59), 4, light);
    canvas.drawCircle(const Offset(64, 59), 4, light);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CompanionPainter old) =>
      old.pet != pet || old.colors != colors;
}
