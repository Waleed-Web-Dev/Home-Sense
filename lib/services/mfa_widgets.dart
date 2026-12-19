import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:homesense/services/apiClient.dart';

/// Asks for a 6-digit authenticator code (or a backup code). Returns null if cancelled.
Future<String?> showMfaCodeDialog(
  BuildContext context, {
  String title = 'Two-step verification',
  String message =
      'Enter the 6-digit code from your authenticator app, or one of your backup codes.',
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _MfaCodeDialog(title: title, message: message),
  );
}

class _MfaCodeDialog extends StatefulWidget {
  final String title;
  final String message;
  const _MfaCodeDialog({required this.title, required this.message});

  @override
  State<_MfaCodeDialog> createState() => _MfaCodeDialogState();
}

class _MfaCodeDialogState extends State<_MfaCodeDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final code = _controller.text.trim();
    if (code.length >= 6) Navigator.of(context).pop(code);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.message),
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            autofocus: true,
            maxLength: 20,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.visiblePassword,
            decoration: const InputDecoration(
              labelText: 'Verification code',
              prefixIcon: Icon(Icons.shield_outlined),
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Verify')),
      ],
    );
  }
}

/// Settings card to turn two-step verification (TOTP) on or off.
class MfaSettingsCard extends StatefulWidget {
  const MfaSettingsCard({super.key});

  @override
  State<MfaSettingsCard> createState() => _MfaSettingsCardState();
}

class _MfaSettingsCardState extends State<MfaSettingsCard> {
  bool? _enabled; // null = still loading
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final me = await ApiClient().fetchCurrentUser();
      if (!mounted) return;
      setState(() => _enabled = me != null && me['mfa_enabled'] == true);
    } catch (_) {
      if (!mounted) return;
      setState(() => _enabled = false);
    }
  }


  void _snack(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      backgroundColor: error ? Colors.red.shade800 : null,
      behavior: SnackBarBehavior.floating,
      content: Text(msg),
    ));
  }

  String _err(Object e) =>
      e is DioException ? (e.error?.toString() ?? 'Request failed') : e.toString();

  Future<void> _enable() async {
    setState(() => _busy = true);
    try {
      final setup = await ApiClient().mfaSetup();
      final secret = setup['secret'].toString();
      if (!mounted) return;

      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Add to your authenticator app'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'In Google Authenticator, Authy, Microsoft Authenticator (or similar) '
                'choose "Enter a setup key" and type this key (time-based):',
              ),
              const SizedBox(height: 12),
              SelectableText(secret,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 16, fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: () => Clipboard.setData(ClipboardData(text: secret)),
                icon: const Icon(Icons.copy, size: 18),
                label: const Text('Copy key'),
              ),
            ],
          ),
          actions: [
            FilledButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Next')),
          ],
        ),
      );
      if (!mounted) return;

      final code = await showMfaCodeDialog(
        context,
        title: 'Confirm setup',
        message: 'Enter the 6-digit code now shown in your authenticator app.',
      );
      if (code == null) return;

      final backups = await ApiClient().mfaEnable(code);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('Save your backup codes'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Each code works once if you lose your phone. They will not be shown again.'),
              const SizedBox(height: 12),
              SelectableText(backups.join('\n'),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 15)),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Clipboard.setData(ClipboardData(text: backups.join('\n'))),
              child: const Text('Copy'),
            ),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('I saved them')),
          ],
        ),
      );
      _snack('Two-step verification is on.');
      await _refresh();
    } catch (e) {
      _snack(_err(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _disable() async {
    final passCtrl = TextEditingController();
    final password = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Turn off two-step verification'),
        content: TextField(
          controller: passCtrl,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Account password'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(null), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(ctx).pop(passCtrl.text),
              child: const Text('Continue')),
        ],
      ),
    );
    passCtrl.dispose();
    if (password == null || password.isEmpty || !mounted) return;

    final code = await showMfaCodeDialog(context, title: 'Confirm with a code');
    if (code == null) return;

    setState(() => _busy = true);
    try {
      await ApiClient().mfaDisable(password: password, code: code);
      _snack('Two-step verification is off.');
      await _refresh();
    } catch (e) {
      _snack(_err(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFE7EAE3),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFD0D5CC)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                enabled == true
                    ? Icons.verified_user_rounded
                    : Icons.shield_outlined,
                color: const Color(0xFF1F3A2E),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Two-step verification',
                      style: TextStyle(
                        color: Color(0xFF1A1C19),
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      enabled == null
                          ? 'Checking status...'
                          : enabled
                          ? 'On - a code from your authenticator app is required at sign-in.'
                          : 'Off - add an authenticator app for extra account protection.',
                      style: const TextStyle(
                        color: Color(0xFF5A6058),
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (enabled != null) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF1F3A2E),
                side: const BorderSide(color: Color(0xFFB5BDB2)),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: _busy ? null : (enabled ? _disable : _enable),
              icon: Icon(
                enabled ? Icons.lock_open_rounded : Icons.security_rounded,
                size: 18,
              ),
              label: Text(enabled ? 'Turn off' : 'Turn on'),
            ),
          ],
        ],
      ),
    );
  }


}
