import 'package:flutter/material.dart';

import '../services/account_service.dart';
import '../services/background_monitor.dart';
import '../services/device_service.dart';
import '../theme/munji_theme.dart';
import 'munji_widgets.dart';

/// Nothing may write for this account while it is being removed.
Future<void> _stopMonitoring() async {
  MunjiDevice.hourly.stop();
  MunjiDevice.registry.stop();
  await BackgroundMonitor.stop();
  await MunjiDevice.stopAi();
}

Future<void> _forgetDevice() async {
  try {
    await MunjiDevice.instance.forget();
  } catch (_) {}
}

/// Still here: put monitoring back the way it was.
void _restartMonitoring(bool isArabic) {
  MunjiDevice.registry.start();
  MunjiDevice.hourly.start();
  if (MunjiDevice.registry.isPaired) {
    BackgroundMonitor.start(isArabic: isArabic);
    MunjiDevice.startAi();
  }
}

/// Asks for the password, says plainly what will be lost, then deletes.
/// Answers true once the account is gone. From Profile, and from device
/// setup for someone who picked the wrong role.
///
/// [stopMonitoring], [forgetDevice] and [restartMonitoring] are for tests;
/// the app uses the defaults.
class DeleteAccountDialog extends StatefulWidget {
  const DeleteAccountDialog({
    super.key,
    required this.isArabic,
    required this.isPatient,
    required this.service,
    this.stopMonitoring = _stopMonitoring,
    this.forgetDevice = _forgetDevice,
    this.restartMonitoring = _restartMonitoring,
  });

  final bool isArabic;
  final bool isPatient;
  final AccountService service;
  final Future<void> Function() stopMonitoring;
  final Future<void> Function() forgetDevice;
  final void Function(bool isArabic) restartMonitoring;

  @override
  State<DeleteAccountDialog> createState() => _DeleteAccountDialogState();
}

class _DeleteAccountDialogState extends State<DeleteAccountDialog> {
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  bool get ar => widget.isArabic;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _delete() async {
    if (_password.text.isEmpty) {
      setState(() => _error = ar ? 'اكتب كلمة المرور للتأكيد' : 'Enter your password to confirm');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    await widget.stopMonitoring();
    try {
      await widget.service.deleteAccount(_password.text);
      await widget.forgetDevice();
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (widget.isPatient) widget.restartMonitoring(ar);
      if (mounted) {
        setState(() {
          _busy = false;
          _error = authErrorMessage(e, ar);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final lose = widget.isPatient
        ? (ar
            ? 'سيُحذف نهائيًا: ملفك، قراءاتك، تقاريرك، تسجيلات تخطيط القلب، وربطك بكل المرافقين. لا يمكن التراجع.'
            : 'This permanently deletes your profile, readings, reports, ECG recordings and every caregiver link. It cannot be undone.')
        : (ar
            ? 'سيُحذف حسابك نهائيًا ويُلغى ربطك بكل من ترعاهم. بياناتهم لا تتأثر. لا يمكن التراجع.'
            : 'This permanently deletes your account and ends every link to the people you care for. Their data is not affected. It cannot be undone.');

    return AlertDialog(
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(MunjiRadius.r3)),
      title: Text(ar ? 'حذف الحساب؟' : 'Delete account?', style: MunjiText.h3),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(lose, style: MunjiText.small.copyWith(fontSize: 13)),
            const SizedBox(height: MunjiSpace.lg),
            TextField(
              controller: _password,
              obscureText: true,
              enabled: !_busy,
              textDirection: TextDirection.ltr,
              decoration: InputDecoration(
                labelText: ar ? 'كلمة المرور' : 'Password',
              ),
              onSubmitted: (_) => _busy ? null : _delete(),
            ),
            if (_error != null) ...[
              const SizedBox(height: MunjiSpace.md),
              MunjiError(_error!),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: Text(ar ? 'إلغاء' : 'Cancel', style: MunjiText.label),
        ),
        TextButton(
          onPressed: _busy ? null : _delete,
          child: _busy
              ? const SizedBox(
                  width: 18, height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : Text(ar ? 'حذف نهائي' : 'Delete for good',
                  style: MunjiText.label.copyWith(color: MunjiColors.red)),
        ),
      ],
    );
  }
}
