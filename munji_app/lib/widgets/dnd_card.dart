import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/alert_strings.dart';
import '../theme/munji_theme.dart';
import 'munji_widgets.dart';

/// "Keep Do Not Disturb off". A reminder only: the app cannot tell whether
/// it is on.
class DndCard extends StatelessWidget {
  const DndCard({super.key, required this.isArabic});
  final bool isArabic;

  @override
  Widget build(BuildContext context) => MunjiCard(
        color: MunjiColors.warn50,
        borderColor: MunjiColors.warn200,
        child: Row(
          children: [
            const Icon(Icons.do_not_disturb_on_outlined,
                size: 26, color: MunjiColors.warn700),
            const SizedBox(width: MunjiSpace.md),
            Expanded(
              child: Text(AlertStrings(isArabic).dnd, style: MunjiText.body),
            ),
          ],
        ),
      );
}

/// Shows the card once over [child], after an account's first sign-in on
/// this phone.
class DndFirstTime extends StatefulWidget {
  const DndFirstTime({
    super.key,
    required this.uid,
    required this.isArabic,
    required this.child,
  });
  final String uid;
  final bool isArabic;
  final Widget child;

  @override
  State<DndFirstTime> createState() => _DndFirstTimeState();
}

class _DndFirstTimeState extends State<DndFirstTime> {
  @override
  void initState() {
    super.initState();
    _show();
  }

  Future<void> _show() async {
    final key = 'dnd_card_seen_${widget.uid}';
    try {
      final prefs = SharedPreferencesAsync();
      if (await prefs.getBool(key) ?? false) return;
      // Not over an alert that came first; the next opening shows it.
      if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: MunjiColors.surface,
          contentPadding: const EdgeInsets.all(MunjiSpace.lg),
          content: SingleChildScrollView(
              child: DndCard(isArabic: widget.isArabic)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(AlertStrings(widget.isArabic).gotIt,
                  style: MunjiText.body.copyWith(color: MunjiColors.blue)),
            ),
          ],
        ),
      );
      await prefs.setBool(key, true);
    } catch (e) {
      debugPrint('[dnd] $e'); // shown again at the next opening
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
