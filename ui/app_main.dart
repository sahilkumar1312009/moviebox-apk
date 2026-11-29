import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';
import 'package:xterm/xterm.dart';

class OttMovieBoxApp extends StatefulWidget {
  const OttMovieBoxApp({super.key});
  @override
  State<OttMovieBoxApp> createState() => _OttMovieBoxAppState();
}

class _OttMovieBoxAppState extends State<OttMovieBoxApp> {
  late final Terminal terminal;
  Pty? pty;
  int _tabIndex = 0;
  bool _showRawEngine = false;
  String _selectedCategory = 'All';
  String _currentProvider = 'Default';
  String? _detectedUrl;
  final List<Map<String, dynamic>> _downloads = [];
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _streamUrlCtrl = TextEditingController();

  final List<Map<String, String>> _featuredCatalog = [
    {
      'title': 'Trending Action & Sci-Fi',
      'tag': 'Movies',
      'badge': 'HD • OTT',
      'desc': 'Search & stream movies via MovieBox engine or paste stream URL.',
    },
    {
      'title': 'Binge Series & Thrillers',
      'tag': 'Series',
      'badge': 'TOP PICK',
      'desc': 'Switch providers anytime from the search bar corner and download.',
    },
    {
      'title': 'Anime & Dubbed Specials',
      'tag': 'Anime',
      'badge': 'ANIME HUB',
      'desc': 'Smooth built-in player with 10s skip and offline download queue.',
    },
  ];

  @override
  void initState() {
    super.initState();
    terminal = Terminal(maxLines: 5000);
    _startEngine();
  }

  Future<void> _startEngine() async {
    const channel = MethodChannel('moviebox/native');
    final libDir = await channel.invokeMethod<String>('getLibDir');
    final appDir = await getApplicationDocumentsDirectory();

    if (libDir == null || libDir.isEmpty) return;
    final binPath = '$libDir/libmoviebox.so';
    if (!File(binPath).existsSync()) return;

    pty = Pty.start(
      binPath,
      environment: {
        'TERM': 'xterm-256color',
        'HOME': appDir.path,
      },
    );

    pty!.output
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((chunk) {
      terminal.write(chunk);
      _scanStreamUrl(chunk);
    });

    terminal.onOutput = (data) => pty?.write(const Utf8Encoder().convert(data));
  }

  void _scanStreamUrl(String raw) {
    final clean = raw.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '');
    final match = RegExp(
      r'https?://[^\s\)\]\x27"]+\.(?:mp4|mkv|m3u8|webm)(?:[^\s\)\]\x27"]*)?',
      caseSensitive: false,
    ).firstMatch(clean);
    if (match != null) {
      final url = match.group(0)!;
      if (url != _detectedUrl && mounted) {
        setState(() {
          _detectedUrl = url;
          if (_streamUrlCtrl.text.isEmpty) {
            _streamUrlCtrl.text = url;
          }
        });
      }
    }
  }

  void _sendRaw(String seq) {
    pty?.write(const Utf8Encoder().convert(seq));
  }

  void _triggerSearch(String query) {
    final q = query.trim();
    if (q.isEmpty) return;
    setState(() => _showRawEngine = true);
    _sendRaw('\x1b');
    Future.delayed(const Duration(milliseconds: 150), () {
      _sendRaw('$q\r');
    });
  }

  void _triggerChangeProvider() {
    setState(() {
      _tabIndex = 0;
      _showRawEngine = true;
      _currentProvider = _currentProvider == 'Default' ? 'Switched' : 'Default';
    });
    _sendRaw('\x10');
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Provider switcher triggered (Ctrl+P)')),
    );
  }

  Future<void> _startDownload(String rawUrl, {String? customTitle}) async {
    final url = rawUrl.trim();
    if (url.isEmpty || !url.startsWith('http')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Stream link nahi mila—pehle video URL paste ya detect karein')),
      );
      return;
    }

    final saveDir = Directory('/storage/emulated/0/Download/MovieBox');
    if (!await saveDir.exists()) {
      await saveDir.create(recursive: true);
    }

    final safeName = (customTitle ?? 'MovieBox_${DateTime.now().millisecondsSinceEpoch}')
        .replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final filePath = '${saveDir.path}/$safeName.mp4';

    final entry = <String, dynamic>{
      'name': '$safeName.mp4',
      'path': filePath,
      'progress': 0.0,
      'status': 'Starting download...',
    };

    setState(() {
      _downloads.insert(0, entry);
      _tabIndex = 2;
    });

    try {
      final client = http.Client();
      final request = http.Request('GET', Uri.parse(url));
      final response = await client.send(request);
      final totalBytes = response.contentLength ?? -1;
      int received = 0;

      final fileSink = File(filePath).openWrite();
      await for (final chunk in response.stream) {
        received += chunk.length;
        fileSink.add(chunk);
        if (totalBytes > 0 && mounted) {
          setState(() {
            entry['progress'] = (received / totalBytes).clamp(0.0, 1.0);
            entry['status'] = 'Downloading ${(entry['progress'] * 100).toStringAsFixed(0)}%';
          });
        }
      }
      await fileSink.close();
      client.close();

      if (mounted) {
        setState(() {
          entry['progress'] = 1.0;
          entry['status'] = 'Completed • Saved in Downloads/MovieBox';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          entry['status'] = 'Error: $e';
        });
      }
    }
  }

  void _openPlayer(String source, {required bool isFile, String title = 'MovieBox Player'}) {
    if (source.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Koi video URL ya file select karein')),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => OttVideoPlayerPage(source: source.trim(), isFile: isFile, title: title),
      ),
    );
  }

  @override
  void dispose() {
    pty?.kill();
    _searchCtrl.dispose();
    _streamUrlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: IndexedStack(
          index: _tabIndex,
          children: [
            _buildHomeOttTab(),
            _buildPlayerHubTab(),
            _buildDownloadsTab(),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        backgroundColor: const Color(0xFF121218),
        indicatorColor: const Color(0xFFE50914).withOpacity(0.22),
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_filled), label: 'Home'),
          NavigationDestination(icon: Icon(Icons.play_circle_fill), label: 'Player'),
          NavigationDestination(icon: Icon(Icons.download_for_offline), label: 'Downloads'),
        ],
      ),
    );
  }

  Widget _buildHomeOttTab() {
    final categories = ['All', 'Movies', 'Series', 'Anime'];
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFF1D0C10), Color(0xFF0A0A0C)],
            ),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: const Color(0xFFE50914),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.play_arrow, color: Colors.white, size: 18),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    'MOVIEBOX',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1.4,
                      color: Colors.white,
                    ),
                  ),
                  const Spacer(),
                  OutlinedButton.icon(
                    onPressed: () => setState(() => _showRawEngine = !_showRawEngine),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Colors.white24),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    ),
                    icon: Icon(_showRawEngine ? Icons.grid_view : Icons.terminal, size: 15),
                    label: Text(_showRawEngine ? 'OTT View' : 'Engine', style: const TextStyle(fontSize: 11)),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF181820),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.white12),
                ),
                child: Row(
                  children: [
                    const SizedBox(width: 12),
                    const Icon(Icons.search, color: Colors.white54, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        textInputAction: TextInputAction.search,
                        onSubmitted: _triggerSearch,
                        decoration: const InputDecoration(
                          hintText: 'Search movies, series, anime...',
                          hintStyle: TextStyle(color: Colors.white38, fontSize: 13),
                          border: InputBorder.none,
                        ),
                      ),
                    ),
                    InkWell(
                      onTap: _triggerChangeProvider,
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        margin: const EdgeInsets.all(4),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE50914),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.swap_horiz, size: 16, color: Colors.white),
                            const SizedBox(width: 4),
                            Text(
                              _currentProvider == 'Default' ? 'Provider' : _currentProvider,
                              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.white),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 32,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: categories.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (context, idx) {
                    final cat = categories[idx];
                    final selected = _selectedCategory == cat;
                    return ChoiceChip(
                      label: Text(cat, style: TextStyle(fontSize: 12, color: selected ? Colors.white : Colors.white70)),
                      selected: selected,
                      selectedColor: const Color(0xFFE50914),
                      backgroundColor: const Color(0xFF181820),
                      onSelected: (_) => setState(() => _selectedCategory = cat),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        if (_detectedUrl != null)
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFF1A1418),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE50914).withOpacity(0.5)),
            ),
            child: Row(
              children: [
                const Icon(Icons.live_tv, color: Color(0xFFE50914), size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _detectedUrl!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, color: Colors.white70),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.play_arrow, color: Colors.white),
                  onPressed: () => _openPlayer(_detectedUrl!, isFile: false),
                ),
                IconButton(
                  icon: const Icon(Icons.download, color: Color(0xFFE50914)),
                  onPressed: () => _startDownload(_detectedUrl!),
                ),
              ],
            ),
          ),
        Expanded(
          child: _showRawEngine ? _buildEngineView() : _buildOttCatalogueView(),
        ),
      ],
    );
  }

  Widget _buildOttCatalogueView() {
    final items = _selectedCategory == 'All'
        ? _featuredCatalog
        : _featuredCatalog.where((e) => e['tag'] == _selectedCategory).toList();

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Container(
          height: 190,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF6B0F1A), Color(0xFF161622), Color(0xFF0C0C10)],
            ),
          ),
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFE50914),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text('FEATURED STREAM', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold)),
              ),
              const SizedBox(height: 8),
              const Text(
                'Stream & Download Without Limits',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.white),
              ),
              const SizedBox(height: 4),
              const Text(
                'Search above, switch provider on the right, or open stream in player.',
                style: TextStyle(fontSize: 12, color: Colors.white70),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: Colors.black,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: () => setState(() => _tabIndex = 1),
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Open Player', style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white38),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: () => _startDownload(_streamUrlCtrl.text, customTitle: 'Featured_Stream'),
                    icon: const Icon(Icons.download),
                    label: const Text('Download'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        const Text('Collections', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const SizedBox(height: 10),
        ...items.map((card) {
          return Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: const Color(0xFF14141B),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white10),
            ),
            child: Row(
              children: [
                Container(
                  width: 64,
                  height: 84,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    gradient: const LinearGradient(
                      colors: [Color(0xFFE50914), Color(0xFF2B1117)],
                    ),
                  ),
                  child: const Icon(Icons.movie, color: Colors.white, size: 28),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(card['badge']!, style: const TextStyle(fontSize: 10, color: Color(0xFFFF6B00), fontWeight: FontWeight.bold)),
                      const SizedBox(height: 2),
                      Text(card['title']!, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 4),
                      Text(card['desc']!, style: const TextStyle(fontSize: 12, color: Colors.white60)),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.arrow_forward_ios, size: 16, color: Colors.white54),
                  onPressed: () => _triggerSearch(card['tag']!),
                ),
              ],
            ),
          );
        }),
      ],
    );
  }

  Widget _buildEngineView() {
    return Column(
      children: [
        Expanded(
          child: TerminalView(
            terminal,
            autofocus: true,
            backgroundOpacity: 1.0,
            textStyle: const TerminalStyle(fontSize: 9.0),
          ),
        ),
        Container(
          color: const Color(0xFF141418),
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _keyChip('↑', '\x1b[A'),
              _keyChip('↓', '\x1b[B'),
              _keyChip('Enter', '\r'),
              _keyChip('Esc', '\x1b'),
              _keyChip('Provider', '\x10'),
              _keyChip('DL Key', 'd'),
            ],
          ),
        ),
      ],
    );
  }

  Widget _keyChip(String label, String seq) {
    return InkWell(
      onTap: () => _sendRaw(seq),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xFF22222C),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
      ),
    );
  }

  Widget _buildPlayerHubTab() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Built-in OTT Player', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          const Text('Direct MP4 / stream link paste karein aur app ke andar chalayein ya download karein.', style: TextStyle(color: Colors.white60, fontSize: 12)),
          const SizedBox(height: 16),
          TextField(
            controller: _streamUrlCtrl,
            decoration: InputDecoration(
              hintText: 'https://example.com/video.mp4',
              filled: true,
              fillColor: const Color(0xFF16161E),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              prefixIcon: const Icon(Icons.link),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFE50914),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: () => _openPlayer(_streamUrlCtrl.text, isFile: false),
                  icon: const Icon(Icons.play_circle_fill),
                  label: const Text('Play Now'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF23232E),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: () => _startDownload(_streamUrlCtrl.text),
                  icon: const Icon(Icons.download),
                  label: const Text('Download'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDownloadsTab() {
    if (_downloads.isEmpty) {
      return const Center(
        child: Text('Abhi koi download queue mein nahi hai', style: TextStyle(color: Colors.white54)),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.all(14),
      itemCount: _downloads.length,
      itemBuilder: (context, idx) {
        final item = _downloads[idx];
        final double prog = (item['progress'] as double?) ?? 0.0;
        final bool completed = prog >= 1.0;
        return Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFF15151D),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(item['name'], style: const TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  if (completed)
                    IconButton(
                      icon: const Icon(Icons.play_circle, color: Color(0xFFE50914)),
                      onPressed: () => _openPlayer(item['path'], isFile: true, title: item['name']),
                    ),
                ],
              ),
              Text(item['status'], style: const TextStyle(fontSize: 12, color: Colors.white70)),
              const SizedBox(height: 8),
              LinearProgressIndicator(value: prog, color: const Color(0xFFE50914)),
            ],
          ),
        );
      },
    );
  }
}

class OttVideoPlayerPage extends StatefulWidget {
  final String source;
  final bool isFile;
  final String title;
  const OttVideoPlayerPage({
    super.key,
    required this.source,
    required this.isFile,
    required this.title,
  });

  @override
  State<OttVideoPlayerPage> createState() => _OttVideoPlayerPageState();
}

class _OttVideoPlayerPageState extends State<OttVideoPlayerPage> {
  late VideoPlayerController _playerCtrl;
  bool _initialized = false;
  String? _errorMsg;

  @override
  void initState() {
    super.initState();
    _playerCtrl = widget.isFile
        ? VideoPlayerController.file(File(widget.source))
        : VideoPlayerController.networkUrl(Uri.parse(widget.source));
    _playerCtrl.initialize().then((_) {
      if (mounted) {
        setState(() => _initialized = true);
        _playerCtrl.play();
      }
    }).catchError((err) {
      if (mounted) {
        setState(() => _errorMsg = err.toString());
      }
    });
  }

  @override
  void dispose() {
    _playerCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text(widget.title, style: const TextStyle(fontSize: 15)),
      ),
      body: Center(
        child: _errorMsg != null
            ? Padding(
                padding: const EdgeInsets.all(16),
                child: Text('Playback Error: $_errorMsg', style: const TextStyle(color: Colors.redAccent)),
              )
            : _initialized
                ? Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      AspectRatio(
                        aspectRatio: _playerCtrl.value.aspectRatio,
                        child: VideoPlayer(_playerCtrl),
                      ),
                      const SizedBox(height: 8),
                      VideoProgressIndicator(
                        _playerCtrl,
                        allowScrubbing: true,
                        colors: const VideoProgressColors(playedColor: Color(0xFFE50914)),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.replay_10, color: Colors.white, size: 28),
                            onPressed: () => _playerCtrl.seekTo(_playerCtrl.value.position - const Duration(seconds: 10)),
                          ),
                          IconButton(
                            icon: Icon(
                              _playerCtrl.value.isPlaying ? Icons.pause_circle_filled : Icons.play_circle_fill,
                              color: const Color(0xFFE50914),
                              size: 44,
                            ),
                            onPressed: () {
                              setState(() {
                                _playerCtrl.value.isPlaying ? _playerCtrl.pause() : _playerCtrl.play();
                              });
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.forward_10, color: Colors.white, size: 28),
                            onPressed: () => _playerCtrl.seekTo(_playerCtrl.value.position + const Duration(seconds: 10)),
                          ),
                        ],
                      ),
                    ],
                  )
                : const CircularProgressIndicator(color: Color(0xFFE50914)),
      ),
    );
  }
}
