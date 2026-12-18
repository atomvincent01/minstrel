import 'dart:async';

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../boolean_preference.dart';
import '../demo/demo_music.dart';
import '../playback/renderer_output.dart';
import '../widgets/cover_art.dart';
import '../widgets/rooms_section.dart';
import '../widgets/mini_player.dart';
import 'offline_page.dart';
import 'add_home_page.dart';
import 'browse_page.dart';
import 'settings_page.dart';
import 'sharing_page.dart';

/// Home: the media servers found on the network or added by URL.
class ServersPage extends StatefulWidget {
  const ServersPage({super.key});

  @override
  State<ServersPage> createState() => _ServersPageState();
}

class _ServersPageState extends State<ServersPage> {
  final _app = AppServices.instance;
  late final StreamSubscription<void> _sub;
  AppLifecycleListener? _firstOpen;
  // Rooms of players behind speaker switches, read when the page opens and
  // when homes reconnect; the output picker reads them afresh each time.
  final _rooms = RoomsLoader();
  bool _searching = false;

  @override
  void initState() {
    super.initState();
    _sub = _app.registry.changes.listen((_) => setState(() {}));
    _app.homes.addListener(_changed);
    _app.homes.addListener(_loadRooms);
    _loadRooms();
    if (_app.shouldShowWelcome) {
      _firstOpen = AppLifecycleListener(onResume: _showWelcome);
      unawaited(_showWelcome());
    }
  }

  Future<void> _showWelcome() async {
    // Resuming an otherwise idle screen may not schedule a frame.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _firstOpen == null || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    _firstOpen?.dispose();
    _firstOpen = null;
    if (!_app.shouldShowWelcome) return;
    var classical = false;
    var cellular = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => StatefulBuilder(builder: (context, update) {
        Widget choices(String first, String second, bool value, ValueChanged<bool> select) =>
            Wrap(spacing: 8, children: [
              for (final (label, choice) in [(first, false), (second, true)])
                ChoiceChip(
                  label: Text(label),
                  selected: value == choice,
                  onSelected: (_) => update(() => select(choice)),
                ),
            ]);

        final text = Theme.of(context).textTheme;
        return AlertDialog(
          scrollable: true,
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          title: const Text('Welcome to Minstrel'),
          content: SizedBox(
            width: 380,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('What do you mostly listen to?', style: text.titleMedium),
              choices('Popular', 'Classical', classical, (value) => classical = value),
              const SizedBox(height: 16),
              Text('Which networks should Minstrel use to preload music?', style: text.titleMedium),
              const Text('Minstrel saves up to three tracks ahead so music can keep playing when you lose signal.'),
              choices('Wi-Fi only', 'Wi-Fi and cellular', cellular, (value) => cellular = value),
              const SizedBox(height: 16),
              Text('This sets some options for you. You can change all of them later in Settings.', style: text.bodySmall),
            ]),
          ),
          actions: [
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Continue')),
          ],
        );
      }),
    );
    if (!mounted) return;
    await saveSetting(context, _app.finishWelcome(
      classical: confirmed == true && classical,
      cellular: confirmed == true && cellular,
    ));
  }

  void _changed() => setState(() {});

  void _loadRooms() => unawaited(_rooms.load(ifOlderThan: const Duration(seconds: 30)));

  @override
  void dispose() {
    _firstOpen?.dispose();
    _sub.cancel();
    _app.homes.removeListener(_changed);
    _app.homes.removeListener(_loadRooms);
    _rooms.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() => _searching = true);
    await Future.wait([_app.registry.refresh(), _app.homes.refreshAll()]);
    await Future<void>.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _searching = false);
  }

  Future<void> _addManual() async {
    final controller = TextEditingController(text: 'http://');
    final url = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Add server by address'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            labelText: 'Device description URL',
            helperText: 'For servers reached over a VPN, e.g.\n'
                'http://10.0.0.5:9791/<uuid>/Upnp/device.xml',
            helperMaxLines: 3,
          ),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('Add')),
        ],
      ),
    );
    final uri = url == null ? null : Uri.tryParse(url.trim());
    if (uri == null || !uri.hasAuthority) return;
    try {
      await _app.addManualDevice(uri);
    } on Object catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Could not reach $uri: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final servers = _app.registry.servers;
    final manual = _app.manualDevices.toSet();
    final homes = _app.homes.homes;
    void open(Widget page) => pushKeepingScrollPosition(context, page);
    void offline() => open(const OfflinePage());

    return Scaffold(
      appBar: AppBar(
        title: const Text('Minstrel'),
        actions: [
          IconButton(
            tooltip: 'Add home',
            icon: const Icon(Icons.add_home),
            onPressed: () => open(const AddHomePage()),
          ),
          IconButton(
            tooltip: 'Add server by address',
            icon: const Icon(Icons.add_link),
            onPressed: _addManual,
          ),
          IconButton(
            tooltip: 'Search again',
            icon: _searching
                ? const SizedBox.square(
                    dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
            onPressed: _searching ? null : _refresh,
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings),
            onPressed: () => open(const SettingsPage()),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          primary: true,
          children: [
            if (homes.isNotEmpty) ...[
              const _Header('Homes'),
              for (final h in homes) _HomeTile(home: h),
            ],
            const _Header('Music servers'),
            // A source like any other, and listed even when empty: seeing
            // what you have is the point of it before a journey.
            ListenableBuilder(
              listenable: _app.cache,
              builder: (context, _) => ListTile(
                leading: const Icon(Icons.phone_android, size: 40),
                title: const Text('On this device'),
                subtitle: Text(_app.cache.entries.isEmpty
                    ? _app.cache.enabled ? 'Nothing kept yet' : 'Turned off'
                    : '${_app.cache.entries.length} tracks · '
                        '${formatBytes(_app.cache.bytes)}'),
                onTap: offline,
              ),
            ),
            if (servers.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Text(
                  _app.registry.localNetworkDenied
                      ? 'Minstrel isn\'t allowed to search this network. '
                          'Turn on Local Network access for Minstrel in Settings > Privacy.'
                      : _app.registry.multicastBlocked
                          ? 'This phone is blocking Minstrel\'s search for servers. Servers found before are '
                              'still tried. Pull down to search again, or add a server by address.'
                          : 'Looking for music servers… Servers on this network appear automatically. '
                          'Away from home, pair with your home\'s launchpad (Add home), '
                          'or add a server by address over a VPN.',
                ),
              ),
            if (_app.offersDemo) _DemoOffer(offline),
            for (final s in servers)
              ListTile(
                leading: CoverArt(s.device.bestIcon?.url, size: 40, placeholder: Icons.dns),
                title: Text(s.name),
                subtitle: Text([
                  if (s.device.modelName != null) s.device.modelName!,
                  s.via != null ? 'via ${s.via}' : s.device.location.host,
                ].join(' · ')),
                trailing: manual.contains(s.device.location.toString())
                    ? IconButton(
                        tooltip: 'Remove',
                        icon: const Icon(Icons.link_off),
                        onPressed: () async {
                          await _app.removeManualDevice(s.device.location);
                          setState(() {});
                        })
                    : null,
                onTap: () => open(BrowsePage(server: s, containerId: '0', title: s.name)),
              ),
            const _Header('Play on'),
            _OutputTile(id: 'local', name: 'This device', icon: Icons.smartphone),
            for (final r in _app.registry.renderers) ...[
              _OutputTile(
                id: r.udn,
                name: r.name,
                icon: Icons.speaker,
                detail: [
                  if (r.device.manufacturer != null) r.device.manufacturer!,
                  r.device.location.host,
                ].join(' · '),
                renderer: r,
              ),
              RoomsSection(loader: _rooms, renderer: r),
            ],
          ],
        ),
      ),
      bottomNavigationBar: const MiniPlayer(),
    );
  }
}

/// Offers [DemoMusic] while there is no music of one's own, and shows the
/// download while it runs. The tracks land in the cache, so once they are
/// held this points there rather than offering them again.
class _DemoOffer extends StatelessWidget {
  final VoidCallback open;

  const _DemoOffer(this.open);

  @override
  Widget build(BuildContext context) {
    final app = AppServices.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([app.cache, app.cacheFetcher]),
      builder: (context, _) {
        if (!app.cache.enabled) return const SizedBox.shrink();
        final total = DemoMusic.tracks.length;
        final held = DemoMusic.heldIn(app.cache);
        final waiting = app.cacheFetcher.wanted.where((w) => DemoMusic.isDemo(w.key)).length;
        final theme = Theme.of(context);
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: switch ((held, waiting)) {
            (_, > 0) => Row(children: [
                const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 12),
                Expanded(child: Text('Downloading demo music… $held of $total')),
              ]),
            (final h, 0) when h == total => TextButton.icon(
                onPressed: open,
                icon: const Icon(Icons.library_music),
                label: const Text('Demo music is under On this device'),
              ),
            _ => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                FilledButton.tonalIcon(
                  onPressed: () {
                    app.download(DemoMusic.tracks);
                    open();
                  },
                  icon: const Icon(Icons.library_music),
                  label: const Text('Try Minstrel with demo music'),
                ),
                const SizedBox(height: 4),
                Text(
                  '$total public-domain piano pieces, ${formatBytes(DemoMusic.bytes)}, '
                  'downloaded from the Internet Archive to this device.',
                  style: theme.textTheme.bodySmall,
                ),
              ]),
          },
        );
      },
    );
  }
}

class _Header extends StatelessWidget {
  final String text;

  const _Header(this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(text,
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: Theme.of(context).colorScheme.primary)),
      );
}

/// A place to play; tapping makes it the current output, moving anything
/// already playing there.
class _OutputTile extends StatelessWidget {
  final String id;
  final String name;
  final IconData icon;
  final String? detail;

  /// A network player, with a menu of its own settings.
  final MediaRenderer? renderer;

  const _OutputTile({
    required this.id,
    required this.name,
    required this.icon,
    this.detail,
    this.renderer,
  });

  @override
  Widget build(BuildContext context) {
    final app = AppServices.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([app.player.outputListenable, RendererOutput.volumeOff]),
      builder: (context, _) => ListTile(
        leading: Icon(icon),
        title: Text(name),
        subtitle: detail == null ? null : Text(detail!),
        trailing: renderer == null
            ? (app.player.output.id == id ? const Icon(Icons.check) : null)
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (app.player.output.id == id) const Icon(Icons.check),
                  FutureBuilder<bool>(
                    future: renderer!.wiimFixedVolume,
                    builder: (context, hint) {
                      final checked = app.volumeControl(id, fixed: hint.data == true);
                      return PopupMenuButton<void>(
                        tooltip: 'More',
                        enabled: hint.connectionState == ConnectionState.done,
                        itemBuilder: (context) => [
                          CheckedPopupMenuItem(
                            checked: checked,
                            onTap: () => unawaited(app.setVolumeControl(id, !checked)),
                            child: const Text('Volume control'),
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
        onTap: () async {
          final out = app.outputFor(id);
          if (out != null) await switchOutputAsking(context, out);
        },
      ),
    );
  }
}

Future<void> _rename(BuildContext context, Home home) async {
  final controller = TextEditingController(text: home.name);
  final name = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Rename home'),
      content: TextField(
        controller: controller,
        autofocus: true,
        maxLength: 40,
        textCapitalization: TextCapitalization.words,
        decoration: const InputDecoration(helperText: 'Leave empty to use the name set on the launchpad.'),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text('Save')),
      ],
    ),
  );
  if (name != null) await AppServices.instance.homes.rename(home, name);
}

/// A paired home and how it's connected right now.
class _HomeTile extends StatelessWidget {
  final Home home;

  const _HomeTile({required this.home});

  @override
  Widget build(BuildContext context) {
    final homes = AppServices.instance.homes;
    final status = homes.status(home);
    final error = Theme.of(context).colorScheme.error;
    final (text, color) = switch (status.state) {
      HomeState.connecting => ('Connecting…', null),
      HomeState.connected => (
          status.atHome
              ? 'Connected on this network'
              : status.viaSatellite
                  ? 'Connected through the satellite'
                  : status.isIPv6
                      ? 'Connected from outside over IPv6'
                      : 'Connected from outside over IPv4',
          null,
        ),
      HomeState.unreachable || HomeState.notPaired =>
        (status.problem?.message ?? LaunchpadProblem.unreachable.message, error),
    };
    // A home can be connected and still show nothing, when the launchpad
    // lists servers that don't answer. Saying so beats an empty list.
    final trouble = status.state == HomeState.connected ? homes.trouble(home) : const <String>[];
    final lines = [
      text,
      // Which addresses were tried and what happened, to tell a closed
      // router port from a launchpad that's down.
      if (status.state == HomeState.unreachable) ...status.tried,
      ...trouble,
    ];
    return ListTile(
      leading: Icon(status.state == HomeState.connected ? Icons.home : Icons.home_outlined),
      title: Text(home.name),
      subtitle: Text(
        lines.join('\n'),
        style: color == null && trouble.isEmpty ? null : TextStyle(color: color ?? error),
      ),
      isThreeLine: lines.length > 2,
      onTap: () => homes.refresh(home),
      trailing: PopupMenuButton<void>(
        tooltip: 'More',
        itemBuilder: (context) => [
          if (homes.canInvite(home))
            PopupMenuItem(
              onTap: () => Navigator.push(
                  context, MaterialPageRoute<void>(builder: (_) => SharingPage(home: home))),
              child: const Text('Invite someone'),
            ),
          PopupMenuItem(
            onTap: () => _rename(context, home),
            child: const Text('Rename'),
          ),
          PopupMenuItem(
            onTap: () => homes.remove(home),
            child: const Text('Forget this home'),
          ),
        ],
      ),
    );
  }
}
