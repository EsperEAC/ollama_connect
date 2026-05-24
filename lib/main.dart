import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

void main() {
  runApp(const OllamaWlanFinderApp());
}

class OllamaWlanFinderApp extends StatelessWidget {
  const OllamaWlanFinderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Ollama WLAN Finder',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF4B6BFB),
        useMaterial3: true,
      ),
      home: const FinderPage(),
    );
  }
}

class OllamaServer {
  const OllamaServer({
    required this.host,
    required this.port,
    required this.models,
  });

  final String host;
  final int port;
  final List<String> models;

  String get baseUrl => 'http://$host:$port';

  @override
  bool operator ==(Object other) {
    return other is OllamaServer && other.host == host && other.port == port;
  }

  @override
  int get hashCode => Object.hash(host, port);
}

class ScanProgress {
  const ScanProgress({
    required this.scanned,
    required this.total,
    required this.currentHost,
  });

  final int scanned;
  final int total;
  final String currentHost;

  double get ratio => total == 0 ? 0 : scanned / total;
}

class OllamaDiscoveryService {
  OllamaDiscoveryService({
    this.port = 11434,
    this.timeout = const Duration(milliseconds: 550),
    this.concurrency = 48,
  });

  final int port;
  final Duration timeout;
  final int concurrency;

  Future<List<OllamaServer>> discover({
    required void Function(ScanProgress progress) onProgress,
    required void Function(OllamaServer server) onFound,
    bool stopAfterFirst = false,
  }) async {
    final localIps = await _localPrivateIpv4s();
    final subnets = localIps.map(_subnet24).whereType<String>().toSet();

    final targets = <String>{
      for (final subnet in subnets)
        for (var i = 1; i <= 254; i++) '$subnet.$i',
    }.toList()
      ..sort(_compareIpv4);

    if (targets.isEmpty) {
      throw StateError(
        'No private IPv4 address found. Connect this device to Wi-Fi/WLAN first.',
      );
    }

    final results = <OllamaServer>{};
    final queue = Queue<String>.from(targets);
    var scanned = 0;
    var shouldStop = false;

    final client = HttpClient()..connectionTimeout = timeout;

    Future<void> worker() async {
      while (queue.isNotEmpty && !shouldStop) {
        final host = queue.removeFirst();

        final server = await _probe(client, host);
        scanned++;

        onProgress(
          ScanProgress(
            scanned: scanned,
            total: targets.length,
            currentHost: host,
          ),
        );

        if (server != null && results.add(server)) {
          onFound(server);

          if (stopAfterFirst) {
            shouldStop = true;
            return;
          }
        }
      }
    }

    try {
      final workerCount = concurrency.clamp(1, 128).toInt();

      await Future.wait(
        List.generate(workerCount, (_) => worker()),
      );
    } finally {
      client.close(force: true);
    }

    return results.toList()..sort((a, b) => _compareIpv4(a.host, b.host));
  }

  Future<OllamaServer?> probeManual(String input) async {
    final target = _normalizeManualTarget(input);

    if (target == null) {
      return null;
    }

    final client = HttpClient()..connectionTimeout = timeout;

    try {
      return _probe(client, target.host, portOverride: target.port);
    } finally {
      client.close(force: true);
    }
  }

  Future<OllamaServer?> _probe(
    HttpClient client,
    String host, {
    int? portOverride,
  }) async {
    final targetPort = portOverride ?? port;

    final uri = Uri(
      scheme: 'http',
      host: host,
      port: targetPort,
      path: '/api/tags',
    );

    try {
      final request = await client.getUrl(uri).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');

      final response = await request.close().timeout(timeout);

      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return null;
      }

      final body = await response.transform(utf8.decoder).join().timeout(
            timeout,
          );

      final decoded = jsonDecode(body);

      if (decoded is! Map<String, dynamic>) {
        return null;
      }

      final rawModels = decoded['models'];

      if (rawModels is! List) {
        return null;
      }

      final names = <String>[];

      for (final item in rawModels) {
        if (item is Map<String, dynamic>) {
          final name = item['name'] ?? item['model'];

          if (name is String && name.trim().isNotEmpty) {
            names.add(name.trim());
          }
        }
      }

      return OllamaServer(
        host: host,
        port: targetPort,
        models: names,
      );
    } on Object {
      return null;
    }
  }

  Future<List<String>> _localPrivateIpv4s() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLinkLocal: false,
      includeLoopback: false,
    );

    final ips = <String>[];

    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        final ip = address.address;

        if (_isPrivateIpv4(ip)) {
          ips.add(ip);
        }
      }
    }

    return ips.toSet().toList()..sort(_compareIpv4);
  }

  bool _isPrivateIpv4(String ip) {
    final parts = ip.split('.').map(int.tryParse).toList();

    if (parts.length != 4 || parts.any((part) => part == null)) {
      return false;
    }

    final a = parts[0]!;
    final b = parts[1]!;

    return a == 10 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168);
  }

  String? _subnet24(String ip) {
    final parts = ip.split('.');

    if (parts.length != 4) {
      return null;
    }

    return '${parts[0]}.${parts[1]}.${parts[2]}';
  }

  int _compareIpv4(String a, String b) {
    final aa = a.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final bb = b.split('.').map((e) => int.tryParse(e) ?? 0).toList();

    for (var i = 0; i < 4; i++) {
      final diff = aa[i].compareTo(bb[i]);

      if (diff != 0) {
        return diff;
      }
    }

    return 0;
  }

  _ManualTarget? _normalizeManualTarget(String input) {
    var value = input.trim();

    if (value.isEmpty) {
      return null;
    }

    if (!value.startsWith('http://') && !value.startsWith('https://')) {
      value = 'http://$value';
    }

    final uri = Uri.tryParse(value);

    if (uri == null || uri.host.isEmpty) {
      return null;
    }

    return _ManualTarget(
      host: uri.host,
      port: uri.hasPort ? uri.port : port,
    );
  }
}

class _ManualTarget {
  const _ManualTarget({
    required this.host,
    required this.port,
  });

  final String host;
  final int port;
}

class FinderPage extends StatefulWidget {
  const FinderPage({super.key});

  @override
  State<FinderPage> createState() => _FinderPageState();
}

class _FinderPageState extends State<FinderPage> {
  final OllamaDiscoveryService _service = OllamaDiscoveryService();
  final TextEditingController _manualController = TextEditingController(
    text: '192.168.1.10:11434',
  );

  final List<OllamaServer> _servers = [];

  bool _isScanning = false;
  bool _manualTesting = false;
  String _status = 'Ready';
  ScanProgress? _progress;
  OllamaServer? _selected;

  @override
  void dispose() {
    _manualController.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    if (_isScanning) {
      return;
    }

    setState(() {
      _isScanning = true;
      _servers.clear();
      _selected = null;
      _progress = null;
      _status = 'Scanning local WLAN...';
    });

    try {
      final found = await _service.discover(
        onProgress: (progress) {
          if (!mounted) {
            return;
          }

          setState(() {
            _progress = progress;
            _status = 'Checking ${progress.currentHost}';
          });
        },
        onFound: (server) {
          if (!mounted) {
            return;
          }

          setState(() {
            if (!_servers.contains(server)) {
              _servers.add(server);
              _selected ??= server;
            }
          });
        },
      );

      if (!mounted) {
        return;
      }

      setState(() {
        _status = found.isEmpty
            ? 'No Ollama server found. Check OLLAMA_HOST and firewall.'
            : 'Found ${found.length} server(s).';
      });
    } on Object catch (error) {
      if (!mounted) {
        return;
      }

      setState(() {
        _status = error.toString();
      });
    } finally {
      if (mounted) {
        setState(() {
          _isScanning = false;
        });
      }
    }
  }

  Future<void> _testManual() async {
    if (_manualTesting) {
      return;
    }

    setState(() {
      _manualTesting = true;
      _status = 'Testing manual address...';
    });

    try {
      final server = await _service.probeManual(_manualController.text);

      if (!mounted) {
        return;
      }

      setState(() {
        if (server == null) {
          _status = 'Manual address did not respond as Ollama.';
        } else {
          if (!_servers.contains(server)) {
            _servers.insert(0, server);
          }

          _selected = server;
          _status = 'Manual server connected: ${server.baseUrl}';
        }
      });
    } finally {
      if (mounted) {
        setState(() {
          _manualTesting = false;
        });
      }
    }
  }

  void _openChat(OllamaServer server, String model) {
    setState(() {
      _selected = server;
    });

    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => OllamaChatPage(
          baseUrl: server.baseUrl,
          model: model,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final progress = _progress;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Ollama WLAN Finder'),
        centerTitle: false,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _HeaderCard(
              status: _status,
              selected: _selected,
            ),
            const SizedBox(height: 12),
            if (progress != null) ...[
              LinearProgressIndicator(value: progress.ratio),
              const SizedBox(height: 8),
              Text(
                '${progress.scanned}/${progress.total} hosts checked',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
            ],
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _isScanning ? null : _scan,
                    icon: _isScanning
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.radar),
                    label: Text(_isScanning ? 'Scanning...' : 'Scan WLAN'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Text(
              'Manual address',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _manualController,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText: '192.168.1.10:11434',
                    ),
                    keyboardType: TextInputType.url,
                    onSubmitted: (_) => _testManual(),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  onPressed: _manualTesting ? null : _testManual,
                  icon: _manualTesting
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check),
                  tooltip: 'Test',
                ),
              ],
            ),
            const SizedBox(height: 24),
            Text(
              'Discovered servers',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            if (_servers.isEmpty)
              const _EmptyState()
            else
              for (final server in _servers)
                _ServerCard(
                  server: server,
                  selected: server == _selected,
                  onSelect: () {
                    setState(() {
                      _selected = server;
                    });
                  },
                  onOpenChat: (model) => _openChat(server, model),
                ),
          ],
        ),
      ),
    );
  }
}

class _HeaderCard extends StatelessWidget {
  const _HeaderCard({
    required this.status,
    required this.selected,
  });

  final String status;
  final OllamaServer? selected;

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Status', style: Theme.of(context).textTheme.labelLarge),
            const SizedBox(height: 4),
            Text(status),
            const SizedBox(height: 12),
            Text(
              selected == null
                  ? 'Selected server: none'
                  : 'Selected server: ${selected!.baseUrl}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _ServerCard extends StatelessWidget {
  const _ServerCard({
    required this.server,
    required this.selected,
    required this.onSelect,
    required this.onOpenChat,
  });

  final OllamaServer server;
  final bool selected;
  final VoidCallback onSelect;
  final ValueChanged<String> onOpenChat;

  @override
  Widget build(BuildContext context) {
    final models = server.models;
    final firstModel = models.isEmpty ? null : models.first;

    return Card(
      elevation: selected ? 2 : 0,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onSelect,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(selected ? Icons.check_circle : Icons.dns),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      server.baseUrl,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (models.isEmpty)
                const Text(
                  'No local models returned by /api/tags. Pull a model before chatting.',
                )
              else ...[
                Text(
                  'Tap a model to chat',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final model in models.take(12))
                      ActionChip(
                        avatar: const Icon(Icons.smart_toy, size: 18),
                        label: Text(model),
                        onPressed: () => onOpenChat(model),
                      ),
                    if (models.length > 12)
                      Chip(label: Text('+${models.length - 12} more')),
                  ],
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    onPressed: firstModel == null
                        ? null
                        : () => onOpenChat(firstModel),
                    icon: const Icon(Icons.chat_rounded),
                    label: const Text('Open Chat'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Text(
          'Press Scan WLAN, or enter a manual IP such as 192.168.1.20:11434.',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      ),
    );
  }
}

class OllamaChatPage extends StatefulWidget {
  const OllamaChatPage({
    super.key,
    required this.baseUrl,
    required this.model,
  });

  final String baseUrl;
  final String model;

  @override
  State<OllamaChatPage> createState() => _OllamaChatPageState();
}

class _OllamaChatPageState extends State<OllamaChatPage> {
  final TextEditingController _inputController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  final List<_ChatMessage> _messages = [];
  bool _isSending = false;

  @override
  void dispose() {
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _sendMessage() async {
    final text = _inputController.text.trim();

    if (text.isEmpty || _isSending) {
      return;
    }

    setState(() {
      _messages.add(_ChatMessage(role: _ChatRole.user, content: text));
      _isSending = true;
    });

    _inputController.clear();
    _scrollToBottom();

    try {
      final reply = await _requestOllamaChat();

      if (!mounted) {
        return;
      }

      setState(() {
        _messages.add(_ChatMessage(role: _ChatRole.assistant, content: reply));
        _isSending = false;
      });

      _scrollToBottom();
    } catch (error) {
      if (!mounted) {
        return;
      }

      setState(() {
        _messages.add(
          _ChatMessage(
            role: _ChatRole.system,
            content: 'Error: $error',
          ),
        );
        _isSending = false;
      });

      _scrollToBottom();
    }
  }

  Future<String> _requestOllamaChat() async {
    final uri = Uri.parse('${widget.baseUrl}/api/chat');

    final payload = {
      'model': widget.model,
      'stream': false,
      'messages': _messages
          .where((message) => message.role != _ChatRole.system)
          .map((message) {
        return {
          'role': message.role.apiName,
          'content': message.content,
        };
      }).toList(),
    };

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);

    try {
      final request = await client.postUrl(uri).timeout(
            const Duration(seconds: 10),
          );

      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(payload));

      final response = await request.close().timeout(
            const Duration(seconds: 180),
          );

      final body = await response.transform(utf8.decoder).join();

      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw StateError('HTTP ${response.statusCode}: $body');
      }

      final decoded = jsonDecode(body);

      if (decoded is! Map<String, dynamic>) {
        throw StateError('Invalid Ollama response.');
      }

      final message = decoded['message'];

      if (message is! Map<String, dynamic>) {
        throw StateError('Missing message in Ollama response.');
      }

      final content = message['content'];

      if (content is! String || content.trim().isEmpty) {
        throw StateError('Empty assistant response.');
      }

      return content.trim();
    } finally {
      client.close(force: true);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) {
        return;
      }

      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Ollama Chat'),
            Text(
              widget.model,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            _ChatServerBar(
              baseUrl: widget.baseUrl,
              model: widget.model,
            ),
            Expanded(
              child: _messages.isEmpty
                  ? const _ChatEmptyState()
                  : ListView.builder(
                      controller: _scrollController,
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 20),
                      itemCount: _messages.length + (_isSending ? 1 : 0),
                      itemBuilder: (context, index) {
                        if (_isSending && index == _messages.length) {
                          return const _TypingBubble();
                        }

                        return _ChatBubble(message: _messages[index]);
                      },
                    ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                border: Border(
                  top: BorderSide(color: theme.colorScheme.outlineVariant),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _inputController,
                        minLines: 1,
                        maxLines: 5,
                        textInputAction: TextInputAction.newline,
                        decoration: const InputDecoration(
                          border: OutlineInputBorder(),
                          hintText: 'Ask Ollama...',
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: _isSending ? null : _sendMessage,
                      icon: _isSending
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.send_rounded),
                      label: const Text('Send'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatServerBar extends StatelessWidget {
  const _ChatServerBar({
    required this.baseUrl,
    required this.model,
  });

  final String baseUrl;
  final String model;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Material(
      color: theme.colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(
              Icons.dns_rounded,
              size: 18,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '$baseUrl • $model',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatEmptyState extends StatelessWidget {
  const _ChatEmptyState();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.chat_bubble_outline_rounded,
              size: 56,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text(
              'Ready to chat',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'Send a message to test this Ollama server.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatBubble extends StatelessWidget {
  const _ChatBubble({
    required this.message,
  });

  final _ChatMessage message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final isUser = message.role == _ChatRole.user;
    final isSystem = message.role == _ChatRole.system;

    final backgroundColor = isUser
        ? theme.colorScheme.primaryContainer
        : isSystem
            ? theme.colorScheme.errorContainer
            : theme.colorScheme.surfaceContainerHighest;

    final textColor = isUser
        ? theme.colorScheme.onPrimaryContainer
        : isSystem
            ? theme.colorScheme.onErrorContainer
            : theme.colorScheme.onSurface;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 720),
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: backgroundColor,
          borderRadius: BorderRadius.circular(18),
        ),
        child: SelectableText(
          message.content,
          style: theme.textTheme.bodyMedium?.copyWith(color: textColor),
        ),
      ),
    );
  }
}

class _TypingBubble extends StatelessWidget {
  const _TypingBubble();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(18),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 10),
            Text('Ollama is thinking...'),
          ],
        ),
      ),
    );
  }
}

class _ChatMessage {
  const _ChatMessage({
    required this.role,
    required this.content,
  });

  final _ChatRole role;
  final String content;
}

enum _ChatRole {
  user,
  assistant,
  system,
}

extension _ChatRoleApiName on _ChatRole {
  String get apiName {
    return switch (this) {
      _ChatRole.user => 'user',
      _ChatRole.assistant => 'assistant',
      _ChatRole.system => 'system',
    };
  }
}