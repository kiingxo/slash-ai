import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../tokens.dart';

/// Minimal area sparkline for live metrics.
class Sparkline extends StatelessWidget {
  const Sparkline({
    super.key,
    required this.values,
    this.color,
    this.height = 40,
    this.max,
  });

  final List<double> values;
  final Color? color;
  final double height;

  /// Fixed upper bound (e.g. 100 for percentages); defaults to the data max.
  final double? max;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SparkPainter(
          values,
          color ?? context.palette.accent,
          max,
        ),
      ),
    );
  }
}

class _SparkPainter extends CustomPainter {
  _SparkPainter(this.values, this.color, this.max);

  final List<double> values;
  final Color color;
  final double? max;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    final top = max ?? values.reduce(math.max).clamp(1, double.infinity);
    final dx = size.width / (values.length - 1);
    Offset at(int i) => Offset(
      i * dx,
      size.height - (values[i] / top).clamp(0, 1) * (size.height - 2) - 1,
    );

    final line = Path()..moveTo(at(0).dx, at(0).dy);
    for (var i = 1; i < values.length; i++) {
      final p0 = at(i - 1);
      final p1 = at(i);
      final mid = (p0.dx + p1.dx) / 2;
      line.cubicTo(mid, p0.dy, mid, p1.dy, p1.dx, p1.dy);
    }
    final area = Path.from(line)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();

    canvas.drawPath(
      area,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: 0.28), color.withValues(alpha: 0)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawCircle(at(values.length - 1), 2.6, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_SparkPainter old) =>
      old.values != values || old.color != color || old.max != max;
}

/// Circular percentage gauge.
class RingGauge extends StatelessWidget {
  const RingGauge({
    super.key,
    required this.percent,
    required this.label,
    this.size = 76,
    this.color,
  });

  final double percent;
  final String label;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final c = color ??
        (percent >= 90
            ? p.danger
            : percent >= 75
            ? p.warning
            : p.success);
    return SizedBox.square(
      dimension: size,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: percent.clamp(0, 100) / 100),
        duration: Motion.medium,
        curve: Motion.curve,
        builder: (context, value, _) => CustomPaint(
          painter: _RingPainter(value, c, p.raised),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${(value * 100).round()}%',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: size * 0.2,
                    color: p.text,
                  ),
                ),
                Text(
                  label,
                  style: TextStyle(fontSize: size * 0.13, color: p.textMuted),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.value, this.color, this.track);

  final double value;
  final Color color;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(5);
    final base = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, 0, math.pi * 2, false, base..color = track);
    canvas.drawArc(
      rect,
      -math.pi / 2,
      math.pi * 2 * value,
      false,
      base..color = color,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.value != value || old.color != color;
}

/// Horizontal usage bar.
class UsageBar extends StatelessWidget {
  const UsageBar({super.key, required this.percent, this.height = 6});

  final double percent;
  final double height;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final c = percent >= 90
        ? p.danger
        : percent >= 75
        ? p.warning
        : p.accent;
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: LinearProgressIndicator(
        value: (percent / 100).clamp(0, 1),
        minHeight: height,
        color: c,
        backgroundColor: p.raised,
      ),
    );
  }
}
