import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// The Aerovolt stacked lockup: the mark in the brand gradient, the wordmark
/// tinted by the theme.
///
/// The asset paints the wordmark with `currentColor`, so its colour is not
/// baked in and there is no light/dark pair to keep in sync. The gradient on
/// the mark is the brand and stays fixed — which is why this is an [SvgTheme]
/// and not a `ColorFilter`, which would flatten the gradient to one colour.
/// The viewBox is normalised to the ink, so [width] is the width you see —
/// there is no invisible padding to compensate for.
class AerovoltLogo extends StatelessWidget {
  const AerovoltLogo({super.key, required this.width, this.color});

  /// Sized by the caller against its box, never against a point constant.
  final double width;

  /// The wordmark's colour. Defaults to `colorScheme.onSurface`.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final tint = color ?? Theme.of(context).colorScheme.onSurface;
    return SvgPicture.asset(
      'assets/logo/aerovolt.svg',
      width: width,
      theme: SvgTheme(currentColor: tint),
      semanticsLabel: 'Aerovolt',
    );
  }
}
