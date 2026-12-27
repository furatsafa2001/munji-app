import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'with_sos.dart';

/// The route of a screen opened from [context]: with the SOS bar under it
/// when [context] is on the patient's side ([PatientSide]), without it
/// otherwise.
MaterialPageRoute<T> screenRoute<T>(BuildContext context, WidgetBuilder builder) {
  final side = PatientSide.maybeOf(context);
  return MaterialPageRoute<T>(
    builder: side == null
        ? builder
        : (c) => WithSos(isArabic: side.isArabic, child: builder(c)),
  );
}

/// The route each navigator is pushing now, until it has slid in.
final _pushing = Expando<Route<Object?>>('openScreen');

/// Opens a screen, once: a second call on the same navigator while the
/// first screen is still sliding in is ignored (a quick double tap pushes
/// one screen, not two). Once it is in, that screen can open its own.
/// Answers null for an ignored call.
Future<T?> openScreen<T>(
  BuildContext context,
  WidgetBuilder builder, {
  bool rootNavigator = false,
}) {
  final nav = Navigator.of(context, rootNavigator: rootNavigator);
  if (_pushing[nav] != null) return Future<T?>.value();
  final route = screenRoute<T>(context, builder);
  _pushing[nav] = route;
  void release() {
    if (identical(_pushing[nav], route)) _pushing[nav] = null;
  }

  final done = nav.push(route);
  done.whenComplete(release);
  // Right after push() the route's animation is not its own yet (it reads
  // as complete); its slide-in starts with the next frame. So look then.
  SchedulerBinding.instance.addPostFrameCallback((_) {
    final animation = route.animation;
    if (animation == null || animation.status != AnimationStatus.forward) {
      release();
      return;
    }
    void onStatus(AnimationStatus s) {
      if (s == AnimationStatus.forward) return;
      animation.removeStatusListener(onStatus);
      release();
    }

    animation.addStatusListener(onStatus);
  });
  return done;
}
