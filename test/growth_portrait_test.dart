import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/features/growth/presentation/growth_portrait.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final font = FontLoader('MaterialIcons')
      ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await font.load();
  });

  // Render all options in the same two colours. A new tint alone cannot make
  // two unlocked rewards pass the silhouette comparison.
  final theme = ThemeData(
    colorScheme: const ColorScheme.light(
      primary: Colors.black,
      primaryContainer: Colors.white,
      onPrimaryContainer: Colors.black,
      secondaryContainer: Colors.white,
      onSecondaryContainer: Colors.black,
      tertiary: Colors.black,
      tertiaryContainer: Colors.white,
      onTertiaryContainer: Colors.black,
      surface: Colors.white,
    ),
  );
  const base = <String, dynamic>{
    'avatar': 'astronaut',
    'outfit': 'level10',
    'badge': 'level5',
    'pet': 'level20',
  };
  const catalog = {
    'avatar': ['astronaut', 'explorer'],
    'outfit': [
      'streak30',
      'level10',
      'level25',
      'level40',
      'level50',
      'future_outfit',
    ],
    'badge': [
      'streak7',
      'level5',
      'level15',
      'level30',
      'level45',
      'future_badge',
    ],
    'pet': [
      'starter_star',
      'starter_rabbit',
      'level20',
      'level35',
      'future_pet',
    ],
  };
  for (final size in [72, 160]) {
    testWidgets('catalog rewards have different silhouettes at ${size}px', (
      tester,
    ) async {
      final boundary = GlobalKey();
      Future<Uint8List> silhouette(String slot, String? selection) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Center(
              child: RepaintBoundary(
                key: boundary,
                child: GrowthPortrait(
                  size: size.toDouble(),
                  data: {
                    'appearance': {...base, slot: selection},
                    'assets': const [],
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final mask = await tester.runAsync(() async {
          final render =
              boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final image = await render.toImage();
          try {
            final raw = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            final pixels = raw.buffer.asUint8List(
              raw.offsetInBytes,
              raw.lengthInBytes,
            );
            return Uint8List.fromList([
              for (int p = 0; p < pixels.length; p += 4)
                pixels[p + 3] >= 128 && pixels[p] < 150 ? 1 : 0,
            ]);
          } finally {
            image.dispose();
          }
        });
        return mask!;
      }

      for (final group in catalog.entries) {
        final silhouettes = <String, Uint8List>{};
        if (group.key != 'avatar') {
          silhouettes['empty'] = await silhouette(group.key, null);
        }
        for (final asset in group.value) {
          final painted = await silhouette(group.key, asset);
          for (final previous in silhouettes.entries) {
            var different = 0;
            for (var i = 0; i < painted.length; i++) {
              if (painted[i] != previous.value[i]) different++;
            }
            expect(
              different,
              greaterThan(size * size * .004),
              reason:
                  '$asset and ${previous.key} should have different visible shapes',
            );
          }
          silhouettes[asset] = painted;
        }
      }
    });
  }

  testWidgets(
    'one image label names all equipped slots, including offline and future catalog items',
    (tester) async {
      Future<void> portrait(Map<String, dynamic> data) =>
          tester.pumpWidget(MaterialApp(home: GrowthPortrait(data: data)));
      await portrait({
        'offline': true,
        'appearance': {
          'avatar': 'explorer',
          'outfit': 'level50',
          'badge': 'streak7',
          'pet': 'future_pet',
        },
        'assets': [
          {'key': 'level50', 'title': '学习星球皇冠'},
          {'key': 'streak7', 'title': '坚持七天徽章'},
          {'key': 'future_pet', 'title': '新伙伴'},
        ],
      });
      expect(
        find.bySemanticsLabel('我的角色：自然观察员，装扮学习星球皇冠，徽章坚持七天徽章，伙伴新伙伴'),
        findsOneWidget,
      );
      await portrait({
        'appearance': {'avatar': 'future_avatar', 'pet': 'older_pet'},
        'assets': const [],
      });
      expect(
        find.bySemanticsLabel('我的角色：基础角色，装扮未选择，徽章未选择，伙伴已选择'),
        findsOneWidget,
      );
      await portrait({});
      expect(
        find.bySemanticsLabel('我的角色：星际探索员，装扮未选择，徽章未选择，伙伴未选择'),
        findsOneWidget,
      );
    },
  );
}
