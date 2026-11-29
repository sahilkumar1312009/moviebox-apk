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

// ---------------------------------------------------------------------------
// HOW THIS APP WORKS
//
// * MovieBox-TUI (libmoviebox.so) runs inside a hidden, fixed-size PTY. We never
//   show its terminal by default; we read its screen text through xterm's buffer
//   and turn it into OTT cards (see ScreenParser).
// * TUI wants an external "mpv". We point MOVIEBOX_MPV_PATH to libmbplayer.so
//   (a tiny shim built in the workflow). When the TUI "plays" something, the shim
//   writes the stream URL + headers into <appDir>/.mb_play/*.args and exits.
//   The app picks that file up and plays it in OttVideoPlayerPage (video_player)
//   or downloads it with the built-in downloader. No Android player needed.
// ---------------------------------------------------------------------------

enum MbStage { idle, loading, results, details, failed }

class MbCell {
  final String text;
  final int row;
  final int col;
  const MbCell(this.text, this.row, this.col);
}

class MbItem {
  final String title;
  final String year;
  final String type;
  final String rating;
  final String meta;
  final int row;
  final int col;
  const MbItem({
    required this.title,
    required this.year,
    required this.type,
    required this.rating,
    required this.meta,
    required this.row,
    required this.col,
  });

  int get clickCol => col + 2;
}

class MbStream {
  final String quality;
  final String size;
  final String codec;
  final String detail;
  final String raw;
  final int row;
  final int col;
  const MbStream({
    required this.quality,
    required this.size,
    required this.codec,
    required this.detail,
    required this.raw,
    required this.row,
    required this.col,
  });

  int get clickCol => col + 2;

  String get label {
    final parts = <String>[];
    if (quality.isNotEmpty) parts.add(quality);
    if (size.isNotEmpty) parts.add(size);
    if (codec.isNotEmpty) parts.add(codec);
    return parts.isEmpty ? raw : parts.join(' \u2022 ');
  }
}

class MbEntry {
  final String label;
  final int row;
  final int col;
  const MbEntry({required this.label, required this.row, required this.col});

  int get clickCol => col + 1;
}

class PlayRequest {
  final String url;
  final bool isFile;
  final String title;
  final Map<String, String> headers;
  final int startSeconds;

  const PlayRequest({
    required this.url,
    this.isFile = false,
    this.title = 'MovieBox Player',
    this.headers = const <String, String>{},
    this.startSeconds = 0,
  });

  /// Parses the argv that MovieBox-TUI passes to "mpv" (our shim).
  /// URL = last http(s) argument; headers come from --http-header-fields etc.
  static PlayRequest? fromArgs(List<String> args, {String fallbackTitle = ''}) {
    String url = '';
    for (var i = args.length - 1; i >= 0; i--) {
      final a = args[i].trim();
      if (a.startsWith('http://') || a.startsWith('https://')) {
        url = a;
        break;
      }
    }
    if (url.isEmpty) return null;

    final headers = <String, String>{};
    var title = fallbackTitle;
    var start = 0;

    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (!a.startsWith('-')) continue;
      var key = a;
      var value = '';
      final eq = a.indexOf('=');
      if (eq > 0) {
        key = a.substring(0, eq);
        value = a.substring(eq + 1);
      } else if (i + 1 < args.length && !args[i + 1].startsWith('-')) {
        value = args[i + 1];
      }
      if (value.isEmpty) continue;
      switch (key) {
        case '--http-header-fields':
          headers.addAll(_parseHeaderFields(value));
          break;
        case '--user-agent':
        case '--http-user-agent':
          headers['User-Agent'] = value;
          break;
        case '--referrer':
        case '--referer':
        case '--http-referrer':
          headers['Referer'] = value;
          break;
        case '--start':
        case '--start-time':
          start = int.tryParse(value.split('.').first) ?? 0;
          break;
        case '--force-media-title':
        case '--title':
        case '--media-title':
          title = value;
          break;
        default:
          break;
      }
    }
    if (title.isEmpty) title = 'MovieBox';
    return PlayRequest(url: url, title: title, headers: headers, startSeconds: start);
  }

  static Map<String, String> _parseHeaderFields(String raw) {
    final out = <String, String>{};
    final parts = raw.split(RegExp(r',(?=\s*[A-Za-z][A-Za-z0-9\-]*:\s)'));
    for (final p in parts) {
      final idx = p.indexOf(':');
      if (idx <= 0) continue;
      final k = p.substring(0, idx).trim();
      final v = p.substring(idx + 1).trim();
      if (k.isNotEmpty && v.isNotEmpty) out[k] = v;
    }
    return out;
  }
}

// ---------------------------------------------------------------------------
// Screen parser: terminal text -> structured OTT data.
// All heuristics live here so they can be tuned in one place.
// ---------------------------------------------------------------------------
class ScreenParser {
  static final RegExp _vbar = RegExp(r'[\u2502\u2503\u2551\u250A\u250B\u2506\u2507]');
  static final RegExp _shapes = RegExp(r'[\u2500-\u259F\u25A0-\u25FF]');
  static final RegExp _letters = RegExp(r'\p{L}', unicode: true);
  static final RegExp _year = RegExp(r'\b(?:19|20)\d{2}\b');
  static final RegExp _typeWord = RegExp(
    r'\b(?:movies?|series|tv shows?|tv|shows?|anime|dramas?|cartoon)\b',
    caseSensitive: false,
  );
  static final RegExp _rating = RegExp(r'\b\d{1,2}\.\d\b');
  static final RegExp _noise = RegExp(
    r'\[[A-Za-z]{1,8}\]|ctrl\+|\besc\b|\bpress\b|navigate|/help|/settings|^\s*search\b|^\s*provider\b|loading|searching|no results|\bquit\b',
    caseSensitive: false,
  );
  static final RegExp _busy = RegExp(
    r'loading|searching|fetching|resolving|please wait',
    caseSensitive: false,
  );
  static final RegExp _quality = RegExp(
    r'\b(?:4K|8K|2160p|1440p|1080p|720p|480p|360p|240p|Auto)\b',
    caseSensitive: false,
  );
  static final RegExp _size = RegExp(
    r'\b\d+(?:\.\d+)?\s?(?:GB|MB|GiB|MiB)\b',
    caseSensitive: false,
  );
  static final RegExp _codec = RegExp(
    r'\b(?:H\.?264|H\.?265|x264|x265|HEVC|AVC|AV1|VP9)\b',
    caseSensitive: false,
  );
  static final RegExp _seasonStart = RegExp(r'^(?:season|s)\s?0*\d{1,2}$', caseSensitive: false);
  static final RegExp _seasonWord = RegExp(r'^season\s?0*\d{1,2}\b', caseSensitive: false);
  static final RegExp _episodeStart = RegExp(
    r'^(?:episode|ep\.?|s\d{1,2}\s?e|e)\s?0*\d{1,3}\b',
    caseSensitive: false,
  );
  static const List<String> _providerNames = <String>[
    'MovieBox',
    '4KHDHub',
    'Dramachi',
    'CircleFTP',
    'DhakaFlix',
    'BDIX',
    'ToonWorld',
    'Stremio',
  ];

  /// Splits each screen row into "cells" at vertical border characters so that
  /// side-by-side panes (Seasons | Episodes | Streams) stay separate.
  static List<MbCell> cells(List<String> lines) {
    final out = <MbCell>[];
    for (var r = 0; r < lines.length; r++) {
      final line = lines[r];
      var start = 0;
      void add(int s, int e) {
        if (e <= s) return;
        final cleaned = line.substring(s, e).replaceAll(_shapes, ' ');
        final t = cleaned.trim();
        if (t.isEmpty) return;
        out.add(MbCell(t, r, s + (cleaned.length - cleaned.trimLeft().length)));
      }

      for (final m in _vbar.allMatches(line)) {
        add(start, m.start);
        start = m.end;
      }
      add(start, line.length);
    }
    return out;
  }

  static bool looksBusy(List<String> lines) => _busy.hasMatch(lines.join('\n'));

  static bool isStreamText(String t) {
    final q = _quality.hasMatch(t);
    final s = _size.hasMatch(t);
    final c = _codec.hasMatch(t);
    return (q && (s || c)) || (s && c);
  }

  static int _modalCol(List<int> cols) {
    final counts = <int, int>{};
    for (final c in cols) {
      counts[c] = (counts[c] ?? 0) + 1;
    }
    var best = cols.first;
    var bestN = 0;
    counts.forEach((int c, int n) {
      if (n > bestN) {
        best = c;
        bestN = n;
      }
    });
    return best;
  }

  static String _normType(String t) {
    final s = t.toLowerCase();
    if (s.isEmpty) return '';
    if (s.startsWith('movie')) return 'Movies';
    if (s.contains('anime')) return 'Anime';
    return 'Series';
  }

  // ---- search results ------------------------------------------------------
  static List<MbItem> parseResults(List<String> lines) {
    final cand = <MbCell>[];
    for (final c in cells(lines)) {
      if (c.row == 0) continue; // title bar
      final t = c.text;
      if (t.length < 3 || t.length > 160) continue;
      if (!_letters.hasMatch(t)) continue;
      if (_noise.hasMatch(t)) continue;
      if (isStreamText(t)) continue;
      if (_year.hasMatch(t) || _typeWord.hasMatch(t) || _rating.hasMatch(t)) {
        cand.add(c);
      }
    }
    if (cand.isEmpty) return <MbItem>[];
    final modal = _modalCol(cand.map((MbCell c) => c.col).toList());
    final items = <MbItem>[];
    for (final c in cand) {
      if ((c.col - modal).abs() > 3) continue;
      final item = _toItem(c);
      if (item.title.isNotEmpty) items.add(item);
    }
    return items;
  }

  static MbItem _toItem(MbCell c) {
    var body = c.text.replaceFirst(RegExp(r'^[>\-\*\u2022\s]+'), '');
    body = body.replaceFirst(RegExp(r'^\d{1,2}[\.\)]\s+'), '');
    var title = body;
    final cut = RegExp(r'\s{2,}|\s[\u2022\u00B7|]\s|\s-\s|[\(\[]').firstMatch(body);
    if (cut != null && cut.start >= 2) {
      title = body.substring(0, cut.start);
    }
    title = title.trim();
    if (title.isEmpty) title = body.trim();
    final meta = body.length > title.length ? body.substring(title.length).trim() : '';
    final yearMatch = _year.firstMatch(meta) ?? _year.firstMatch(body);
    final typeMatch = _typeWord.firstMatch(body);
    final ratingMatch = _rating.firstMatch(meta);
    return MbItem(
      title: title,
      year: yearMatch == null ? '' : yearMatch.group(0)!,
      type: _normType(typeMatch == null ? '' : typeMatch.group(0)!),
      rating: ratingMatch == null ? '' : ratingMatch.group(0)!,
      meta: meta,
      row: c.row,
      col: c.col,
    );
  }

  // ---- streams (quality / size / codec rows) -------------------------------
  static List<MbStream> parseStreams(List<String> lines) {
    final out = <MbStream>[];
    for (final c in cells(lines)) {
      if (!isStreamText(c.text)) continue;
      final qm = _quality.firstMatch(c.text);
      final sm = _size.firstMatch(c.text);
      final cm = _codec.firstMatch(c.text);
      var q = qm == null ? '' : qm.group(0)!.toLowerCase();
      if (q == '4k' || q == '8k') q = q.toUpperCase();
      if (q == 'auto') q = 'Auto';
      var detail = c.text.replaceAll(_quality, ' ').replaceAll(_size, ' ').replaceAll(_codec, ' ');
      detail = detail.replaceAll(RegExp(r'[\s\u2022\u00B7|,/\->]+'), ' ').trim();
      out.add(MbStream(
        quality: q,
        size: sm == null ? '' : sm.group(0)!.replaceAll(' ', ''),
        codec: cm == null ? '' : cm.group(0)!.toUpperCase(),
        detail: detail,
        raw: c.text,
        row: c.row,
        col: c.col,
      ));
    }
    return out;
  }

  // ---- seasons / episodes --------------------------------------------------
  static String _stripPointer(String t) {
    return t.replaceFirst(RegExp(r'^[>\-\*\u2022\s]+'), '');
  }

  static List<MbEntry> parseSeasons(List<String> lines) {
    final out = <MbEntry>[];
    for (final c in cells(lines)) {
      final t = _stripPointer(c.text);
      if (t.length > 40 || isStreamText(t)) continue;
      if (_seasonWord.hasMatch(t) || _seasonStart.hasMatch(t)) {
        out.add(MbEntry(label: t, row: c.row, col: c.col));
      }
    }
    return out;
  }

  static List<MbEntry> parseEpisodes(List<String> lines) {
    final out = <MbEntry>[];
    for (final c in cells(lines)) {
      final t = _stripPointer(c.text);
      if (t.length > 90 || isStreamText(t)) continue;
      if (_episodeStart.hasMatch(t)) {
        out.add(MbEntry(label: t, row: c.row, col: c.col));
      }
    }
    return out;
  }

  // ---- provider popup (Ctrl+P) ---------------------------------------------
  static List<MbEntry> parseProviders(List<String> lines) {
    final best = <String, MbEntry>{};
    for (final c in cells(lines)) {
      final low = c.text.toLowerCase();
      if (low.contains('-tui')) continue; // app title, not a provider row
      for (final name in _providerNames) {
        if (low.contains(name.toLowerCase())) {
          final prev = best[name];
          if (prev == null || c.row > prev.row) {
            best[name] = MbEntry(label: name, row: c.row, col: c.col);
          }
          break;
        }
      }
    }
    if (best.isEmpty) return <MbEntry>[];
    final all = best.values.toList();
    final modal = _modalCol(all.map((MbEntry e) => e.col).toList());
    final out = all.where((MbEntry e) => (e.col - modal).abs() <= 3).toList();
    out.sort((MbEntry a, MbEntry b) => a.row.compareTo(b.row));
    return out;
  }
}

// ---------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------
class OttMovieBoxApp extends StatefulWidget {
  const OttMovieBoxApp({super.key});
  @override
  State<OttMovieBoxApp> createState() => _OttMovieBoxAppState();
}

class _OttMovieBoxAppState extends State<OttMovieBoxApp> {
  static const int _cols = 100;
  static const int _rows = 32;

  late final Terminal terminal;
  Pty? pty;

  Timer? _scanTimer;
  Timer? _queueTimer;
  Timer? _pendingTimer;
  Timer? _loadingTimer;
  bool _screenDirty = false;

  int _tabIndex = 0;
  bool _showRawEngine = false;
  String _selectedCategory = 'All';
  String _currentProvider = 'Default';
  String? _engineError;
  MbStage _stage = MbStage.idle;

  List<String> _screenLines = <String>[];
  List<MbItem> _results = <MbItem>[];
  List<MbStream> _streams = <MbStream>[];
  List<MbEntry> _seasons = <MbEntry>[];
  List<MbEntry> _episodes = <MbEntry>[];
  List<String> _baselineTitles = <String>[];

  String _lastQuery = '';
  String _openedTitle = '';
  DateTime _actionAt = DateTime.now();

  String? _pendingAction; // 'play' or 'download'
  PlayRequest? _lastRequest;
  String _lastPlayUrl = '';
  DateTime _lastPlayAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _playDir = '';

  final List<Map<String, dynamic>> _downloads = <Map<String, dynamic>>[];
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _streamUrlCtrl = TextEditingController();

  final List<Map<String, String>> _featuredCatalog = <Map<String, String>>[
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
    terminal = Terminal(maxLines: 2000);
    terminal.resize(_cols, _rows);
    _startEngine();
    _scanTimer = Timer.periodic(const Duration(milliseconds: 350), (Timer t) {
      if (_screenDirty) {
        _screenDirty = false;
        _onScreenUpdate();
      }
    });
    _queueTimer = Timer.periodic(const Duration(milliseconds: 400), (Timer t) {
      _drainPlayQueue();
    });
  }

  // ------------------------------------------------------------------ engine
  void _setEngineError(String message) {
    if (mounted) {
      setState(() => _engineError = message);
    } else {
      _engineError = message;
    }
  }

  Future<void> _startEngine() async {
    try {
      const channel = MethodChannel('moviebox/native');
      final libDir = await channel.invokeMethod<String>('getLibDir');
      final appDir = await getApplicationDocumentsDirectory();
      if (libDir == null || libDir.isEmpty) {
        _setEngineError('Native lib folder nahi mila.');
        return;
      }
      final binPath = '$libDir/libmoviebox.so';
      final shimPath = '$libDir/libmbplayer.so';
      if (!File(binPath).existsSync()) {
        _setEngineError('libmoviebox.so nahi mili (jniLibs check karein).');
        return;
      }

      _playDir = '${appDir.path}/.mb_play';
      final queueDir = Directory(_playDir);
      if (!queueDir.existsSync()) {
        queueDir.createSync(recursive: true);
      }
      for (final f in queueDir.listSync()) {
        try {
          f.deleteSync();
        } catch (_) {}
      }

      final env = <String, String>{};
      env.addAll(Platform.environment);
      env['TERM'] = 'xterm-256color';
      env['HOME'] = appDir.path;
      env['MB_PLAY_DIR'] = _playDir;
      env['MOVIEBOX_NO_IMAGE'] = '1';
      if (File(shimPath).existsSync()) {
        env['MOVIEBOX_PLAYER'] = 'mpv';
        env['MOVIEBOX_MPV_PATH'] = shimPath;
      } else {
        _setEngineError('libmbplayer.so nahi mili: Play/Download kaam nahi karenge (workflow check karein).');
      }

      final p = Pty.start(binPath, environment: env, rows: _rows, columns: _cols);
      pty = p;

      p.output
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen(_onEngineOutput);

      terminal.onOutput = (String data) {
        pty?.write(const Utf8Encoder().convert(data));
      };

      p.exitCode.then((int code) {
        if (mounted) {
          setState(() => _engineError = 'Engine band ho gaya (exit $code). App dobara kholein.');
        }
      });
    } catch (e) {
      _setEngineError('Engine start error: $e');
    }
  }

  void _onEngineOutput(String chunk) {
    terminal.write(chunk);
    _screenDirty = true;
  }

  /// Visible rows of the (alternate) screen as plain text.
  List<String> _readScreen() {
    final out = <String>[];
    try {
      final lines = terminal.buffer.lines;
      final total = lines.length;
      final h = terminal.viewHeight;
      final w = terminal.viewWidth;
      final start = total > h ? total - h : 0;
      for (var i = start; i < total; i++) {
        out.add(lines[i].getText(0, w).trimRight());
      }
    } catch (_) {}
    return out;
  }

  bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _onScreenUpdate() {
    if (!mounted) return;
    final lines = _readScreen();
    var nextStage = _stage;
    var results = _results;
    var streams = _streams;
    var seasons = _seasons;
    var episodes = _episodes;

    if (_stage == MbStage.loading) {
      final found = ScreenParser.parseResults(lines);
      final titles = found.map((MbItem e) => e.title).toList();
      final aged = DateTime.now().difference(_actionAt).inMilliseconds > 900;
      if (found.isNotEmpty &&
          aged &&
          !ScreenParser.looksBusy(lines) &&
          !_sameList(titles, _baselineTitles)) {
        results = found;
        nextStage = MbStage.results;
        _loadingTimer?.cancel();
      }
    } else if (_stage == MbStage.details) {
      streams = ScreenParser.parseStreams(lines);
      seasons = ScreenParser.parseSeasons(lines);
      episodes = ScreenParser.parseEpisodes(lines);
    }

    setState(() {
      _screenLines = lines;
      _stage = nextStage;
      _results = results;
      _streams = streams;
      _seasons = seasons;
      _episodes = episodes;
    });
  }

  void _sendRaw(String seq) {
    pty?.write(const Utf8Encoder().convert(seq));
  }

  /// Mouse click (SGR protocol) on a 0-based screen cell.
  void _clickCell(int col0, int row0) {
    final x = col0 < 0 ? 1 : col0 + 1;
    final y = row0 < 0 ? 1 : row0 + 1;
    _sendRaw('\x1b[<0;$x;${y}M');
    _sendRaw('\x1b[<0;$x;${y}m');
  }

  // ------------------------------------------------------------ user actions
  Future<void> _triggerSearch(String query) async {
    final q = query.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
    if (q.isEmpty) return;
    FocusScope.of(context).unfocus();

    final wasDeep = _stage == MbStage.details || _stage == MbStage.results;
    _baselineTitles = ScreenParser.parseResults(_readScreen()).map((MbItem e) => e.title).toList();
    _actionAt = DateTime.now();
    _pendingAction = null;
    _loadingTimer?.cancel();
    _loadingTimer = Timer(const Duration(seconds: 25), _onLoadingTimeout);

    setState(() {
      _lastQuery = q;
      _stage = MbStage.loading;
      _results = <MbItem>[];
      _streams = <MbStream>[];
      _seasons = <MbEntry>[];
      _episodes = <MbEntry>[];
      _showRawEngine = false;
      _tabIndex = 0;
    });

    _sendRaw('\x1b');
    await Future<void>.delayed(const Duration(milliseconds: 160));
    if (wasDeep) {
      _sendRaw('\x1b');
      await Future<void>.delayed(const Duration(milliseconds: 160));
    }
    _sendRaw('$q\r');
  }

  void _onLoadingTimeout() {
    if (!mounted || _stage != MbStage.loading) return;
    final found = ScreenParser.parseResults(_readScreen());
    setState(() {
      if (found.isNotEmpty) {
        _results = found;
        _stage = MbStage.results;
      } else {
        _stage = MbStage.failed;
      }
    });
  }

  Future<void> _openResult(MbItem item) async {
    final before = ScreenParser.parseResults(_readScreen());
    final beforeTitles = before.map((MbItem e) => e.title).toList();
    var row = item.row;
    var col = item.clickCol;
    for (final b in before) {
      if (b.title == item.title && b.year == item.year) {
        row = b.row;
        col = b.clickCol;
        break;
      }
    }

    setState(() {
      _openedTitle = item.title;
      _streams = <MbStream>[];
      _seasons = <MbEntry>[];
      _episodes = <MbEntry>[];
      _stage = MbStage.details;
    });

    _clickCell(col, row);
    await Future<void>.delayed(const Duration(milliseconds: 450));
    final after = ScreenParser.parseResults(_readScreen()).map((MbItem e) => e.title).toList();
    // If the click only moved the highlight, confirm with Enter.
    if (_sameList(after, beforeTitles)) {
      _sendRaw('\r');
    }
  }

  void _goBack() {
    _pendingAction = null;
    _pendingTimer?.cancel();
    _sendRaw('\x1b');
    setState(() {
      _stage = _results.isNotEmpty ? MbStage.results : MbStage.idle;
    });
  }

  Future<void> _selectStream(MbStream s, String action) async {
    var row = s.row;
    var col = s.clickCol;
    for (final cur in ScreenParser.parseStreams(_readScreen())) {
      if (cur.raw == s.raw) {
        row = cur.row;
        col = cur.clickCol;
        break;
      }
    }

    _pendingAction = action;
    _pendingTimer?.cancel();
    _pendingTimer = Timer(const Duration(seconds: 15), () {
      if (_pendingAction == null || !mounted) return;
      _pendingAction = null;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Player trigger nahi hua. TUI ko confirm chahiye ho sakta hai: Engine view kholkar check karein.'),
        ),
      );
    });

    _clickCell(col, row);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    _sendRaw('\r'); // duplicate launches are ignored in _handlePlayArgs
  }

  void _clickEntry(MbEntry e) {
    setState(() => _streams = <MbStream>[]);
    _clickCell(e.clickCol, e.row);
  }

  Future<void> _openProviderPicker() async {
    _sendRaw('\x10'); // Ctrl+P
    await Future<void>.delayed(const Duration(milliseconds: 700));
    final opts = ScreenParser.parseProviders(_readScreen());
    if (!mounted) return;
    if (opts.length < 2) {
      setState(() => _showRawEngine = true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Provider list auto-detect nahi hui. Engine view mein Enter/Esc se choose karein.')),
      );
      return;
    }

    final picked = await showModalBottomSheet<MbEntry>(
      context: context,
      backgroundColor: const Color(0xFF14141B),
      builder: (BuildContext ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Select Provider', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              for (final o in opts)
                ListTile(
                  leading: const Icon(Icons.swap_horiz, color: Color(0xFFE50914)),
                  title: Text(o.label),
                  onTap: () => Navigator.pop(ctx, o),
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );

    if (picked == null) {
      _sendRaw('\x1b');
      return;
    }
    _clickCell(picked.clickCol, picked.row);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    _sendRaw('\r');
    if (mounted) setState(() => _currentProvider = picked.label);
    if (_lastQuery.isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (mounted) _triggerSearch(_lastQuery);
    }
  }

  // ------------------------------------------- player-shim queue -> in-app UI
  void _drainPlayQueue() {
    if (_playDir.isEmpty) return;
    final dir = Directory(_playDir);
    if (!dir.existsSync()) return;
    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync();
    } catch (_) {
      return;
    }
    final files = entries.whereType<File>().where((File f) => f.path.endsWith('.args')).toList();
    files.sort((File a, File b) => a.path.compareTo(b.path));
    for (final f in files) {
      List<String> lines;
      try {
        lines = f.readAsLinesSync();
        f.deleteSync();
      } catch (_) {
        continue;
      }
      _handlePlayArgs(lines);
    }
  }

  void _handlePlayArgs(List<String> args) {
    final req = PlayRequest.fromArgs(args, fallbackTitle: _openedTitle);
    if (req == null || !mounted) return;
    final now = DateTime.now();
    if (req.url == _lastPlayUrl && now.difference(_lastPlayAt).inSeconds < 5) return;
    _lastPlayUrl = req.url;
    _lastPlayAt = now;
    _pendingTimer?.cancel();
    final action = _pendingAction ?? 'play';
    _pendingAction = null;
    setState(() => _lastRequest = req);
    if (action == 'download') {
      _startDownload(req);
    } else {
      _openPlayer(req);
    }
  }

  void _openPlayer(PlayRequest req) {
    if (req.url.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Koi video URL ya file select karein')),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (BuildContext ctx) => OttVideoPlayerPage(request: req)),
    );
  }

  // --------------------------------------------------------------- downloads
  Future<Directory> _resolveSaveDir() async {
    try {
      final dir = Directory('/storage/emulated/0/Download/MovieBox');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final probe = File('${dir.path}/.probe');
      await probe.writeAsString('ok');
      await probe.delete();
      return dir;
    } catch (_) {
      final ext = await getExternalStorageDirectory();
      final base = ext ?? await getApplicationDocumentsDirectory();
      final dir = Directory('${base.path}/MovieBox');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
  }

  String _extOf(String path) {
    final m = RegExp(r'\.(mp4|mkv|webm|m4v|mov|avi|ts)$', caseSensitive: false).firstMatch(path);
    return m == null ? 'mp4' : m.group(1)!.toLowerCase();
  }

  Future<void> _startDownload(PlayRequest req) async {
    final url = req.url.trim();
    if (url.isEmpty || !url.startsWith('http')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Stream link nahi mila. Pehle video URL paste ya detect karein')),
      );
      return;
    }
    final lower = url.toLowerCase();
    if (lower.contains('.mpd') || lower.contains('.m3u8')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Ye adaptive (DASH/HLS) stream hai. Direct download possible nahi, Play use karein.')),
      );
      return;
    }

    final saveDir = await _resolveSaveDir();
    final base = req.title.trim().isNotEmpty ? req.title : 'MovieBox_${DateTime.now().millisecondsSinceEpoch}';
    final safeName = base.replaceAll(RegExp(r'[^a-zA-Z0-9_-]+'), '_');
    final fileName = '$safeName.${_extOf(Uri.parse(url).path)}';
    final filePath = '${saveDir.path}/$fileName';
    final isPublic = saveDir.path.startsWith('/storage/emulated/0/Download');

    final entry = <String, dynamic>{
      'name': fileName,
      'path': filePath,
      'progress': 0.0,
      'status': 'Starting download...',
      'cancel': false,
    };
    setState(() {
      _downloads.insert(0, entry);
      _tabIndex = 2;
    });

    final client = http.Client();
    IOSink? sink;
    try {
      final request = http.Request('GET', Uri.parse(url));
      request.headers.addAll(req.headers);
      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception('HTTP ${response.statusCode}');
      }
      final totalBytes = response.contentLength ?? -1;
      var received = 0;
      var lastUi = DateTime.now();
      sink = File(filePath).openWrite();
      var cancelled = false;
      await for (final chunk in response.stream) {
        if (entry['cancel'] == true) {
          cancelled = true;
          break;
        }
        received += chunk.length;
        sink.add(chunk);
        final now = DateTime.now();
        if (mounted && now.difference(lastUi).inMilliseconds > 300) {
          lastUi = now;
          setState(() {
            if (totalBytes > 0) {
              final double p = (received / totalBytes).clamp(0.0, 1.0);
              entry['progress'] = p;
              entry['status'] = 'Downloading ${(p * 100).toStringAsFixed(0)}%';
            } else {
              entry['status'] = 'Downloading ${(received / 1048576).toStringAsFixed(1)} MB';
            }
          });
        }
      }
      await sink.close();
      sink = null;
      if (cancelled) {
        try {
          await File(filePath).delete();
        } catch (_) {}
        if (mounted) {
          setState(() {
            entry['status'] = 'Cancelled';
          });
        }
      } else if (mounted) {
        setState(() {
          entry['progress'] = 1.0;
          entry['status'] = isPublic ? 'Completed \u2022 Saved in Downloads/MovieBox' : 'Completed \u2022 $filePath';
        });
      }
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      if (mounted) {
        setState(() {
          entry['status'] = 'Error: $e';
        });
      }
    } finally {
      client.close();
    }
  }

  @override
  void dispose() {
    _scanTimer?.cancel();
    _queueTimer?.cancel();
    _pendingTimer?.cancel();
    _loadingTimer?.cancel();
    pty?.kill();
    _searchCtrl.dispose();
    _streamUrlCtrl.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------- UI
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
        onDestinationSelected: (int i) => setState(() => _tabIndex = i),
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
                      onTap: _openProviderPicker,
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
        if (_engineError != null)
          Container(
            width: double.infinity,
            color: const Color(0xFF3A1015),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Text(_engineError!, style: const TextStyle(fontSize: 11, color: Colors.redAccent)),
          ),
        if (_lastRequest != null && !_showRawEngine)
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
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
                    'Last: ${_lastRequest!.title}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, color: Colors.white70),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.play_arrow, color: Colors.white),
                  onPressed: () => _openPlayer(_lastRequest!),
                ),
                IconButton(
                  icon: const Icon(Icons.download, color: Color(0xFFE50914)),
                  onPressed: () => _startDownload(_lastRequest!),
                ),
              ],
            ),
          ),
        Expanded(child: _buildBody()),
      ],
    );
  }

  Widget _buildBody() {
    if (_showRawEngine) return _buildEngineView();
    switch (_stage) {
      case MbStage.idle:
        return _buildOttCatalogueView();
      case MbStage.loading:
        return _buildLoadingView();
      case MbStage.results:
        return _buildResultsView();
      case MbStage.details:
        return _buildDetailsView();
      case MbStage.failed:
        return _buildFailedView();
    }
  }

  Widget _buildLoadingView() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(color: Color(0xFFE50914)),
          const SizedBox(height: 14),
          Text('Searching "$_lastQuery"...', style: const TextStyle(color: Colors.white70)),
        ],
      ),
    );
  }

  Widget _buildFailedView() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.search_off, size: 42, color: Colors.white38),
            const SizedBox(height: 10),
            const Text(
              'Results parse nahi ho paaye.\nNetwork/provider check karein ya Engine view mein dekhein.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              children: [
                ElevatedButton(
                  onPressed: () => _triggerSearch(_lastQuery),
                  child: const Text('Retry'),
                ),
                OutlinedButton(
                  onPressed: () => setState(() => _showRawEngine = true),
                  child: const Text('Engine view'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResultsView() {
    final shown = _selectedCategory == 'All'
        ? _results
        : _results.where((MbItem e) => e.type.isEmpty || e.type == _selectedCategory).toList();
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Text('Results for "$_lastQuery"', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
        const SizedBox(height: 10),
        for (final item in shown)
          InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () => _openResult(item),
            child: Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF14141B),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white10),
              ),
              child: Row(
                children: [
                  Container(
                    width: 48,
                    height: 64,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      gradient: const LinearGradient(colors: [Color(0xFFE50914), Color(0xFF2B1117)]),
                    ),
                    child: Text(
                      item.title.isEmpty ? '?' : item.title.substring(0, 1).toUpperCase(),
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            if (item.year.isNotEmpty) _tag(item.year),
                            if (item.type.isNotEmpty) _tag(item.type),
                            if (item.rating.isNotEmpty) _tag('\u2605 ${item.rating}'),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const Icon(Icons.arrow_forward_ios, size: 16, color: Colors.white54),
                ],
              ),
            ),
          ),
        if (shown.isEmpty)
          const Padding(
            padding: EdgeInsets.all(20),
            child: Text('Is category mein kuch nahi mila. "All" try karein.', style: TextStyle(color: Colors.white54)),
          ),
        TextButton.icon(
          onPressed: () => setState(() => _showRawEngine = true),
          icon: const Icon(Icons.terminal, size: 16),
          label: const Text('Results sahi nahi dikh rahe? Engine view', style: TextStyle(fontSize: 12)),
        ),
      ],
    );
  }

  Widget _tag(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0xFF22222C),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(text, style: const TextStyle(fontSize: 11, color: Colors.white70)),
    );
  }

  Widget _buildDetailsView() {
    final nothingYet = _streams.isEmpty && _episodes.isEmpty && _seasons.isEmpty;
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Row(
          children: [
            IconButton(onPressed: _goBack, icon: const Icon(Icons.arrow_back)),
            Expanded(
              child: Text(_openedTitle, maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            ),
            IconButton(
              tooltip: 'Refresh streams',
              onPressed: () => _sendRaw('r'),
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (_seasons.isNotEmpty) ...[
          const Text('Seasons', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final s in _seasons)
                ActionChip(label: Text(s.label, style: const TextStyle(fontSize: 12)), onPressed: () => _clickEntry(s)),
            ],
          ),
          const SizedBox(height: 14),
        ],
        if (_episodes.isNotEmpty) ...[
          const Text('Episodes', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          for (final e in _episodes)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.movie_outlined, color: Colors.white54),
              title: Text(e.label, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => _clickEntry(e),
            ),
          const SizedBox(height: 14),
        ],
        if (_streams.isNotEmpty) ...[
          const Text('Streams', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          for (final s in _streams)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
              decoration: BoxDecoration(
                color: const Color(0xFF14141B),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white10),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(s.label, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                        if (s.detail.isNotEmpty)
                          Text(s.detail, maxLines: 1, overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 11, color: Colors.white54)),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Play',
                    icon: const Icon(Icons.play_circle_fill, color: Color(0xFFE50914), size: 30),
                    onPressed: () => _selectStream(s, 'play'),
                  ),
                  IconButton(
                    tooltip: 'Download',
                    icon: const Icon(Icons.download_for_offline, color: Colors.white70, size: 28),
                    onPressed: () => _selectStream(s, 'download'),
                  ),
                ],
              ),
            ),
        ],
        if (nothingYet)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 30),
            child: Column(
              children: [
                CircularProgressIndicator(color: Color(0xFFE50914)),
                SizedBox(height: 12),
                Text('Streams load ho rahe hain...', style: TextStyle(color: Colors.white54)),
              ],
            ),
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton(onPressed: () => _sendRaw('\r'), child: const Text('Confirm \u23CE')),
            OutlinedButton(onPressed: () => _sendRaw('\t'), child: const Text('Tab')),
            TextButton.icon(
              onPressed: () => setState(() => _showRawEngine = true),
              icon: const Icon(Icons.terminal, size: 16),
              label: const Text('Engine view', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildOttCatalogueView() {
    final items = _selectedCategory == 'All'
        ? _featuredCatalog
        : _featuredCatalog.where((Map<String, String> e) => e['tag'] == _selectedCategory).toList();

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
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        const Text('Collections', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const SizedBox(height: 10),
        for (final card in items)
          Container(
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
                  onPressed: () {
                    _searchCtrl.text = card['tag']!;
                    _triggerSearch(card['tag']!);
                  },
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// Optional raw view: screen text of the hidden TUI. Rows are tappable
  /// (= mouse click in the TUI) and a key pad is provided. Also lets you copy
  /// the screen text, handy for tuning the parser.
  Widget _buildEngineView() {
    final lines = _screenLines;
    return Column(
      children: [
        Expanded(
          child: Container(
            color: Colors.black,
            width: double.infinity,
            child: InteractiveViewer(
              minScale: 1,
              maxScale: 3,
              child: FittedBox(
                fit: BoxFit.fitWidth,
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: _cols * 6.7,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (var i = 0; i < lines.length; i++)
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _clickCell(2, i),
                          child: Text(
                            lines[i].isEmpty ? ' ' : lines[i],
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.clip,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              height: 1.15,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        Container(
          color: const Color(0xFF141418),
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _keyChip('\u2191', '\x1b[A'),
                _keyChip('\u2193', '\x1b[B'),
                _keyChip('\u2190', '\x1b[D'),
                _keyChip('\u2192', '\x1b[C'),
                _keyChip('Enter', '\r'),
                _keyChip('Esc', '\x1b'),
                _keyChip('Tab', '\t'),
                _keyChip('PgDn', '\x1b[6~'),
                _keyChip('Provider', '\x10'),
                _keyChip('d', 'd'),
                _keyChip('r', 'r'),
                InkWell(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: lines.join('\n')));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Screen text copy ho gaya')),
                    );
                  },
                  child: Container(
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xFF3A1015),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Text('Copy screen', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _keyChip(String label, String seq) {
    return InkWell(
      onTap: () => _sendRaw(seq),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 4),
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
                  onPressed: () => _openPlayer(PlayRequest(url: _streamUrlCtrl.text.trim())),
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
                  onPressed: () => _startDownload(PlayRequest(url: _streamUrlCtrl.text.trim(), title: '')),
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
        final bool cancelled = item['status'] == 'Cancelled';
        final String status = '${item['status']}';
        final bool running = !completed && !cancelled && !status.startsWith('Error');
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
                    child: Text('${item['name']}', style: const TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  if (completed)
                    IconButton(
                      icon: const Icon(Icons.play_circle, color: Color(0xFFE50914)),
                      onPressed: () => _openPlayer(PlayRequest(
                        url: '${item['path']}',
                        isFile: true,
                        title: '${item['name']}',
                      )),
                    ),
                  if (running)
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white70),
                      onPressed: () => setState(() => item['cancel'] = true),
                    ),
                ],
              ),
              Text(status, style: const TextStyle(fontSize: 12, color: Colors.white70)),
              const SizedBox(height: 8),
              LinearProgressIndicator(value: prog, color: const Color(0xFFE50914)),
            ],
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Built-in video player (ExoPlayer via video_player)
// ---------------------------------------------------------------------------
class OttVideoPlayerPage extends StatefulWidget {
  final PlayRequest request;
  const OttVideoPlayerPage({super.key, required this.request});

  @override
  State<OttVideoPlayerPage> createState() => _OttVideoPlayerPageState();
}

class _OttVideoPlayerPageState extends State<OttVideoPlayerPage> {
  VideoPlayerController? _ctrl;
  bool _initialized = false;
  String? _errorMsg;
  String _formatLabel = 'auto';

  @override
  void initState() {
    super.initState();
    final lower = widget.request.url.toLowerCase();
    if (lower.contains('.mpd')) {
      _init(VideoFormat.dash, 'dash');
    } else if (lower.contains('.m3u8')) {
      _init(VideoFormat.hls, 'hls');
    } else {
      _init(null, 'auto');
    }
  }

  Future<void> _init(VideoFormat? hint, String label) async {
    final old = _ctrl;
    if (mounted) {
      setState(() {
        _initialized = false;
        _errorMsg = null;
        _formatLabel = label;
      });
    }
    if (old != null) {
      _ctrl = null;
      await old.dispose();
    }
    try {
      final req = widget.request;
      final VideoPlayerController c = req.isFile
          ? VideoPlayerController.file(File(req.url))
          : VideoPlayerController.networkUrl(
              Uri.parse(req.url),
              httpHeaders: req.headers,
              formatHint: hint,
            );
      _ctrl = c;
      await c.initialize();
      if (!mounted) return; // dispose() already released the controller
      if (req.startSeconds > 0) {
        await c.seekTo(Duration(seconds: req.startSeconds));
      }
      await c.play();
      if (mounted) setState(() => _initialized = true);
    } catch (e) {
      if (mounted) setState(() => _errorMsg = e.toString());
    }
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  Widget _retryButtons() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.center,
      children: [
        OutlinedButton(onPressed: () => _init(null, 'auto'), child: const Text('Retry (auto)')),
        OutlinedButton(onPressed: () => _init(VideoFormat.dash, 'dash'), child: const Text('Try as DASH')),
        OutlinedButton(onPressed: () => _init(VideoFormat.hls, 'hls'), child: const Text('Try as HLS')),
        OutlinedButton(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: widget.request.url));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('URL copy ho gaya')),
            );
          },
          child: const Text('Copy URL'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _ctrl;
    Widget body;
    if (_errorMsg != null) {
      body = Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Playback Error ($_formatLabel): $_errorMsg',
                maxLines: 6, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.redAccent)),
            const SizedBox(height: 14),
            _retryButtons(),
          ],
        ),
      );
    } else if (_initialized && c != null) {
      body = Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          AspectRatio(
            aspectRatio: c.value.aspectRatio == 0 ? 16 / 9 : c.value.aspectRatio,
            child: VideoPlayer(c),
          ),
          const SizedBox(height: 8),
          VideoProgressIndicator(
            c,
            allowScrubbing: true,
            colors: const VideoProgressColors(playedColor: Color(0xFFE50914)),
          ),
          ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: c,
            builder: (BuildContext ctx, VideoPlayerValue value, Widget? child) {
              return Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    icon: const Icon(Icons.replay_10, color: Colors.white, size: 28),
                    onPressed: () => c.seekTo(value.position - const Duration(seconds: 10)),
                  ),
                  IconButton(
                    icon: Icon(
                      value.isPlaying ? Icons.pause_circle_filled : Icons.play_circle_fill,
                      color: const Color(0xFFE50914),
                      size: 44,
                    ),
                    onPressed: () => value.isPlaying ? c.pause() : c.play(),
                  ),
                  IconButton(
                    icon: const Icon(Icons.forward_10, color: Colors.white, size: 28),
                    onPressed: () => c.seekTo(value.position + const Duration(seconds: 10)),
                  ),
                ],
              );
            },
          ),
        ],
      );
    } else {
      body = const CircularProgressIndicator(color: Color(0xFFE50914));
    }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text(widget.request.title, style: const TextStyle(fontSize: 15)),
      ),
      body: Center(child: body),
    );
  }
}
