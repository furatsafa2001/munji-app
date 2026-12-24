import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme/munji_theme.dart';

enum MunjiButtonKind {
  /// The one that matters most. Never two on a screen.
  danger,

  /// The second one, calm.
  tonal,

  /// White, on the red countdown.
  onRed,
}

/// The big button of the alert and SOS screens: a capsule as wide as the
/// screen, its icon in a circle at the start and its text in the very middle.
/// Pressed, its corners tighten and it shrinks a little.
class MunjiBigButton extends StatefulWidget {
  const MunjiBigButton({
    super.key,
    required this.text,
    required this.icon,
    required this.onPressed,
    this.kind = MunjiButtonKind.danger,
  });

  final String text;
  final IconData icon;

  /// Null while it cannot be pressed.
  final VoidCallback? onPressed;
  final MunjiButtonKind kind;

  static const _circle = 44.0;

  @override
  State<MunjiBigButton> createState() => _MunjiBigButtonState();
}

class _MunjiBigButtonState extends State<MunjiBigButton> {
  final _states = WidgetStatesController();

  @override
  void initState() {
    super.initState();
    _states.addListener(_changed);
  }

  // A button that becomes disabled changes its states while it is built.
  void _changed() {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _states.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (bg, fg, circle) = switch (widget.kind) {
      MunjiButtonKind.danger => (
        MunjiColors.alertDanger,
        Colors.white,
        MunjiColors.alertDangerBg,
      ),
      MunjiButtonKind.tonal => (
        MunjiColors.calmBg,
        MunjiColors.calm,
        Colors.white,
      ),
      MunjiButtonKind.onRed => (
        Colors.white,
        MunjiColors.danger700,
        MunjiColors.alertDangerBg,
      ),
    };
    final onRed = widget.kind == MunjiButtonKind.onRed;
    final height = onRed ? 80.0 : 64.0;
    final still = MediaQuery.disableAnimationsOf(context);
    const circleSize = MunjiBigButton._circle;

    final content = Row(
      children: [
        Container(
          width: circleSize,
          height: circleSize,
          decoration: BoxDecoration(color: circle, shape: BoxShape.circle),
          child: Icon(
            widget.icon,
            size: 24,
            color: widget.kind == MunjiButtonKind.danger ? bg : fg,
          ),
        ),
        const SizedBox(width: MunjiSpace.sm),
        Expanded(
          child: Text(
            widget.text,
            textAlign: TextAlign.center,
            style: onRed
                ? MunjiText.button.copyWith(fontSize: MunjiText.h1.fontSize)
                : MunjiText.button,
          ),
        ),
        // As wide as the circle, so the text is centred in the button.
        const SizedBox(width: circleSize + MunjiSpace.sm),
      ],
    );

    final pressed = _states.value.contains(WidgetState.pressed);
    final focused = _states.value.contains(WidgetState.focused);
    return TweenAnimationBuilder<double>(
      tween: Tween(end: pressed && !still ? 1 : 0),
      duration: still ? Duration.zero : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      builder: (context, v, _) {
        final shape = v == 0
            ? const StadiumBorder()
            : ShapeBorder.lerp(
                    const StadiumBorder(),
                    RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MunjiRadius.r4),
                    ),
                    v,
                  )!
                  as OutlinedBorder;
        return Transform.scale(
          scale: 1 - 0.02 * v,
          child: Opacity(
            opacity: widget.onPressed == null ? 0.5 : 1,
            child: CustomPaint(
              foregroundPainter: focused
                  ? _FocusRing(shape, onRed ? Colors.white : MunjiColors.calm)
                  : null,
              child: ElevatedButton(
                statesController: _states,
                onPressed: widget.onPressed,
                style: ElevatedButton.styleFrom(
                  backgroundColor: bg,
                  foregroundColor: fg,
                  disabledBackgroundColor: bg,
                  disabledForegroundColor: fg,
                  elevation: 0,
                  minimumSize: Size.fromHeight(height),
                  padding: EdgeInsets.symmetric(
                    horizontal: (height - circleSize) / 2,
                    vertical: MunjiSpace.sm,
                  ),
                  animationDuration: Duration.zero, // it follows v
                  shape: shape,
                  side: widget.kind == MunjiButtonKind.tonal
                      ? const BorderSide(color: MunjiColors.calmBorder)
                      : null,
                ),
                child: content,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Around the button with a small space between: on the danger colour itself
/// it would hardly show.
class _FocusRing extends CustomPainter {
  _FocusRing(this.shape, this.color);
  final ShapeBorder shape;
  final Color color;

  static const _width = 3.0, _space = 2.0;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
    shape.getOuterPath((Offset.zero & size).inflate(_space + _width / 2)),
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = _width
      ..color = color,
  );

  @override
  bool shouldRepaint(_FocusRing old) =>
      old.shape != shape || old.color != color;
}

/// "Back" on the alert and SOS screens.
class MunjiBackPill extends StatelessWidget {
  const MunjiBackPill({super.key, required this.text, required this.onPressed});
  final String text;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: onPressed,
    style: ButtonStyle(
      backgroundColor: const WidgetStatePropertyAll(MunjiColors.calmBg),
      foregroundColor: const WidgetStatePropertyAll(MunjiColors.calm),
      minimumSize: const WidgetStatePropertyAll(Size(0, 48)),
      padding: const WidgetStatePropertyAll(
        EdgeInsetsDirectional.fromSTEB(8, 4, 18, 4),
      ),
      shape: const WidgetStatePropertyAll(StadiumBorder()),
      side: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.focused)
            ? const BorderSide(color: MunjiColors.calm, width: 3)
            : null,
      ),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: const BoxDecoration(
            color: Colors.white,
            shape: BoxShape.circle,
          ),
          // turns with the direction of the text
          child: const Icon(
            Icons.arrow_back_rounded,
            size: 20,
            color: MunjiColors.calm,
          ),
        ),
        const SizedBox(width: MunjiSpace.sm),
        Text(
          text,
          style: MunjiText.alertBody.copyWith(color: MunjiColors.calm),
        ),
      ],
    ),
  );
}

/// Where the big buttons are: fixed at the bottom, near the thumb. For
/// [Scaffold.bottomNavigationBar].
class MunjiActionZone extends StatelessWidget {
  const MunjiActionZone({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const BoxDecoration(
      color: MunjiColors.alertBg,
      border: Border(top: BorderSide(color: MunjiColors.alertLine)),
    ),
    child: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.all(MunjiSpace.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, c) in children.indexed) ...[
              if (i > 0) const SizedBox(height: MunjiSpace.md),
              c,
            ],
          ],
        ),
      ),
    ),
  );
}

/// One line of a list on these screens: an icon, a text and a thin line under
/// it, with no card.
class AlertLine extends StatelessWidget {
  const AlertLine({
    super.key,
    required this.icon,
    required this.text,
    this.last = false,
    this.dense = false,
  });
  final Widget icon;
  final String text;
  final bool last;

  /// Closer lines, for a list that has to be seen whole.
  final bool dense;

  @override
  Widget build(BuildContext context) => Container(
    padding: EdgeInsets.symmetric(vertical: dense ? 6 : MunjiSpace.md),
    decoration: last
        ? null
        : const BoxDecoration(
            border: Border(bottom: BorderSide(color: MunjiColors.alertLine)),
          ),
    child: Row(
      children: [
        icon,
        const SizedBox(width: MunjiSpace.md),
        Expanded(child: Text(text, style: MunjiText.alertBody)),
      ],
    ),
  );
}
