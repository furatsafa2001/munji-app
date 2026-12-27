import 'package:flutter/material.dart';

import '../theme/munji_theme.dart';
import 'sos_bar.dart';

/// Marks the patient's side of the app: the tabs (PatientShell) and every
/// screen the patient pushes from them. A screen pushed from under it gets
/// the SOS bar ([WithSos]); a screen pushed from the caregiver's side, or
/// from device setup, does not.
class PatientSide extends InheritedWidget {
  const PatientSide({super.key, required this.isArabic, required super.child});

  final bool isArabic;

  /// The patient side above [context], or null (caregiver, device setup).
  static PatientSide? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PatientSide>();

  @override
  bool updateShouldNotify(PatientSide oldWidget) =>
      oldWidget.isArabic != isArabic;
}

/// A screen the patient pushed, with the same SOS bar under it as on the
/// tabs. The bar is the screen's bottom bar, so, as on the tabs, the
/// keyboard covers it while it is open and it is back when it closes; the
/// screen above is lifted over the keyboard by its Scaffold as usual.
class WithSos extends StatelessWidget {
  const WithSos({super.key, required this.isArabic, required this.child});

  final bool isArabic;
  final Widget child;

  @override
  Widget build(BuildContext context) => PatientSide(
        isArabic: isArabic,
        child: Scaffold(
          backgroundColor: MunjiColors.bg,
          body: child,
          bottomNavigationBar: ColoredBox(
            color: MunjiColors.bg,
            child: SafeArea(top: false, child: SosBar(isArabic: isArabic)),
          ),
        ),
      );
}
