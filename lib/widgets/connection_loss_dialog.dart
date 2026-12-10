import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Presents one dialog above whichever page is open. Removing that same
/// route on recovery also works when another route has since opened.
class ConnectionLossDialog extends StatefulWidget {
  const ConnectionLossDialog({super.key, required this.notice, required this.disconnect, required this.child});

  final ValueListenable<String?> notice;
  final VoidCallback disconnect;
  final Widget child;

  @override
  State<ConnectionLossDialog> createState() => _ConnectionLossDialogState();
}

class _ConnectionLossDialogState extends State<ConnectionLossDialog> {
  DialogRoute<void>? _dialog;

  @override
  void initState() {
    super.initState();
    widget.notice.addListener(_sync);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _sync();
    });
  }

  void _sync() {
    final name = widget.notice.value;
    final dialog = _dialog;
    if (dialog != null) {
      if (name == null) {
        _dialog = null;
        dialog.navigator?.removeRoute(dialog);
      }
      return;
    }
    if (name == null) return;
    final german = WidgetsBinding.instance.platformDispatcher.locale.languageCode == 'de';
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text(german ? 'Verbindung verloren' : 'Connection lost'),
          content: Text(german
              ? 'Minstrel versucht weiter, die Verbindung zu $name wiederherzustellen.'
              : 'Minstrel will keep trying to reconnect to $name.'),
          actions: [
            TextButton(onPressed: widget.disconnect, child: Text(german ? 'Verbindung beenden' : 'Disconnect')),
          ],
        ),
      ),
    );
    _dialog = route;
    Navigator.of(context, rootNavigator: true).push(route);
  }

  @override
  void dispose() {
    widget.notice.removeListener(_sync);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
