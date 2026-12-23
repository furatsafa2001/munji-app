import 'package:flutter/material.dart';

import '../l10n/sos_strings.dart';
import '../screens/sos_screen.dart';
import '../services/sos_service.dart';
import '../theme/munji_theme.dart';

/// The SOS button: a red bar above the tabs, on every one of them. One press
/// starts the countdown, which is what protects from a press by mistake.
///
/// While an alert has not reached the server, a line above it says so and
/// opens its status, also after the app was closed. An alert that expired
/// is said there too, until the patient has opened it.
class SosBar extends StatefulWidget {
  const SosBar({super.key, required this.isArabic});
  final bool isArabic;

  /// The SOS screen is open. An alert of the AI does not cover it: it holds
  /// the Cancel button, and then the ambulance call.
  static final screenOpen = ValueNotifier(false);

  @override
  State<SosBar> createState() => _SosBarState();
}

class _SosBarState extends State<SosBar> {
  bool _open = false; // two quick taps are one SOS

  Future<void> _show([SosAlert? alert]) async {
    if (_open) return;
    _open = true;
    SosBar.screenOpen.value = true;
    await Navigator.of(context, rootNavigator: true)
        .push(MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => SosScreen(isArabic: widget.isArabic, alert: alert),
    ));
    _open = false;
    SosBar.screenOpen.value = false;
  }

  @override
  void dispose() {
    if (_open) SosBar.screenOpen.value = false;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = SosStrings(widget.isArabic);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ValueListenableBuilder(
            valueListenable: SosAlerts.instance.unsent,
            builder: (context, alert, _) => alert == null
                ? const SizedBox.shrink()
                : TextButton.icon(
                    onPressed: () => _show(alert),
                    style: TextButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                        foregroundColor: MunjiColors.danger700),
                    icon: const Icon(Icons.error_outline_rounded, size: 20),
                    label: ValueListenableBuilder(
                      valueListenable:
                          SosAlerts.instance.stateOf(alert.eventId),
                      builder: (context, state, _) => Text(
                          state == SosSendState.expired
                              ? t.expired(alert.detectedAt)
                              : t.unsent,
                          style: MunjiText.label
                              .copyWith(color: MunjiColors.danger700)),
                    ),
                  ),
          ),
          Semantics(
            button: true,
            label: t.buttonLabel,
            excludeSemantics: true,
            onTap: _show,
            child: ElevatedButton.icon(
              onPressed: _show,
              style: ElevatedButton.styleFrom(
                backgroundColor: MunjiColors.red,
                foregroundColor: Colors.white,
                minimumSize: const Size.fromHeight(56),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(MunjiRadius.r4)),
              ),
              icon: const Icon(Icons.emergency_rounded, size: 26),
              label: Text('SOS  ${t.button}',
                  style: MunjiText.h2.copyWith(color: Colors.white)),
            ),
          ),
        ],
      ),
    );
  }
}
