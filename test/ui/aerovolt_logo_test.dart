import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fly_app/ui/widgets/aerovolt_logo.dart';

void main() {
  testWidgets('the wordmark takes its colour from the theme', (tester) async {
    const onSurface = Color(0xFFE6EDF3);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(
        colorScheme: const ColorScheme.dark(onSurface: onSurface),
      ),
      home: const Scaffold(body: AerovoltLogo(width: 200)),
    ));

    final svg = tester.widget<SvgPicture>(find.byType(SvgPicture));
    final loader = svg.bytesLoader as SvgAssetLoader;
    expect(loader.theme?.currentColor, onSurface);
  });

  testWidgets('no colour filter flattens the gradient on the mark',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: AerovoltLogo(width: 200)),
    ));

    final svg = tester.widget<SvgPicture>(find.byType(SvgPicture));
    expect(svg.colorFilter, isNull,
        reason: 'a srcIn filter would paint the brand gradient one colour');
  });

  testWidgets('an explicit colour wins over the theme', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: AerovoltLogo(width: 200, color: Color(0xFF3FB950)),
      ),
    ));

    final svg = tester.widget<SvgPicture>(find.byType(SvgPicture));
    final loader = svg.bytesLoader as SvgAssetLoader;
    expect(loader.theme?.currentColor, const Color(0xFF3FB950));
  });
}
