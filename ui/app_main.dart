import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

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
// * MovieBox-TUI (libmoviebox.so) runs in a hidden, fixed-size PTY. Its screen
//   text is read through xterm's buffer and turned into OTT cards (ScreenParser,
//   written against the real TUI layout).
// * The TUI is driven with plain keys (Down/Up/Home/Enter/Tab), not guesses.
// * The TUI wants an external "mpv": MOVIEBOX_MPV_PATH points to libmbplayer.so
//   (a tiny shim). On "play" the shim writes URL + headers into
//   <appDir>/.mb_play/*.args; the app then plays (ExoPlayer / external player)
//   or downloads it with its own resumable downloader.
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
  final String provider;
  final int index; // 1-based position in the TUI list
  final int row;
  final int col;
  const MbItem({
    required this.title,
    required this.year,
    required this.type,
    required this.rating,
    required this.meta,
    required this.provider,
    required this.index,
    required this.row,
    required this.col,
  });

  MbItem withIndex(int i) => MbItem(
        title: title,
        year: year,
        type: type,
        rating: rating,
        meta: meta,
        provider: provider,
        index: i,
        row: row,
        col: col,
      );
}

class MbResultsPage {
  final List<MbItem> items;
  final int selected;
  final int total;
  final int page;
  final int pages;
  const MbResultsPage({
    required this.items,
    required this.selected,
    required this.total,
    required this.page,
    required this.pages,
  });
}

class MbStream {
  final String quality;
  final String size;
  final String codec;
  final String detail;
  final String raw;
  final int index; // index inside the Streams pane
  const MbStream({
    required this.quality,
    required this.size,
    required this.codec,
    required this.detail,
    required this.raw,
    required this.index,
  });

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
}

class MbPane {
  final String key; // audio | seasons | episodes | subtitles | streams
  final int total;
  final bool focused;
  final int row;
  final int col;
  final List<MbCell> items;
  const MbPane({
    required this.key,
    required this.total,
    required this.focused,
    required this.row,
    required this.col,
    required this.items,
  });
}

class MbDetails {
  final String synopsis;
  final List<MbPane> panes;
  final List<MbStream> streams;
  final bool loadingStreams;
  const MbDetails({
    required this.synopsis,
    required this.panes,
    required this.streams,
    required this.loadingStreams,
  });

  static const MbDetails empty = MbDetails(
    synopsis: '',
    panes: <MbPane>[],
    streams: <MbStream>[],
    loadingStreams: false,
  );

  MbPane? pane(String key) {
    for (final p in panes) {
      if (p.key == key) return p;
    }
    return null;
  }
}

class PlayRequest {
  final String url;
  final bool isFile;
  final String title;
  final Map<String, String> headers;
  final int startSeconds;
  final List<String> subtitles;

  const PlayRequest({
    required this.url,
    this.isFile = false,
    this.title = 'MovieBox Player',
    this.headers = const <String, String>{},
    this.startSeconds = 0,
    this.subtitles = const <String>[],
  });

  /// Parses the argv that MovieBox-TUI passes to "mpv" (our shim).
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
    final subs = <String>[];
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
        case '--sub-file':
        case '--sub-files':
          subs.add(value);
          break;
        default:
          break;
      }
    }
    if (title.isEmpty) title = 'MovieBox';
    return PlayRequest(url: url, title: title, headers: headers, startSeconds: start, subtitles: subs);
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
// Native bridge (MainActivity.kt) and tiny JSON store
// ---------------------------------------------------------------------------
class NativeBridge {
  static const MethodChannel _ch = MethodChannel('moviebox/native');

  static Future<String?> libDir() => _ch.invokeMethod<String>('getLibDir');

  static Future<void> keepScreenOn(bool on) async {
    try {
      await _ch.invokeMethod<bool>('keepScreenOn', <String, dynamic>{'on': on});
    } catch (_) {}
  }

  /// Opens the stream in VLC / MX Player / any installed video app.
  static Future<bool> openExternal(PlayRequest r) async {
    final h = <String>[];
    r.headers.forEach((String k, String v) {
      h.add(k);
      h.add(v);
    });
    try {
      final ok = await _ch.invokeMethod<bool>('openExternal', <String, dynamic>{
        'url': r.url,
        'title': r.title,
        'headers': h,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }
}

class AppStore {
  static Map<String, dynamic> _data = <String, dynamic>{};
  static File? _file;

  static Future<void> init(String dir) async {
    final f = File('$dir/moviebox_store.json');
    _file = f;
    try {
      if (await f.exists()) {
        final d = jsonDecode(await f.readAsString());
        if (d is Map<String, dynamic>) _data = d;
      }
    } catch (_) {}
  }

  static dynamic get(String key) => _data[key];

  static Future<void> set(String key, dynamic value) async {
    _data[key] = value;
    try {
      await _file?.writeAsString(jsonEncode(_data));
    } catch (_) {}
  }
}

// ---------------------------------------------------------------------------
// Screen parser: terminal text -> structured OTT data.
// Written against the real MovieBox-TUI layout:
//   results : 3-line blocks  "Title" / "★ 8.4  2005  Series" / "[MovieBox]"
//             header         "❯ query      Item 3 of 9 • Page 1/2"
//   details : panes "Audio (15)", "Seasons (4)", "Episodes (71)", "Streams"
//             (lists show only ~7 rows, the title carries the real total)
// ---------------------------------------------------------------------------
class ScreenParser {
  static final RegExp _vbar = RegExp(r'[\u2502\u2503\u2551\u250A\u250B\u2506\u2507\u250C\u2510\u2514\u2518\u251C\u2524\u252C\u2534\u253C\u256D\u256E\u256F\u2570\u2554\u2557\u255A\u255D]');
  static final RegExp _shapes = RegExp(r'[\u2500-\u259F\u25A0-\u25FF]');
  static final RegExp _year = RegExp(r'\b(?:19|20)\d{2}\b');
  static final RegExp _typeWord = RegExp(
    r'\b(?:movies?|series|tv shows?|tv|shows?|anime|dramas?|cartoon)\b',
    caseSensitive: false,
  );
  static final RegExp _rating = RegExp(r'\b\d{1,2}\.\d\b');
  static final RegExp _tagLine = RegExp(r'^\[[^\]]{1,30}\]$');
  static final RegExp _itemOf = RegExp(r'Item\s+(\d+)\s+of\s+(\d+)', caseSensitive: false);
  static final RegExp _pageOf = RegExp(r'Page\s+(\d+)\s*/\s*(\d+)', caseSensitive: false);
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
  static final RegExp _paneTitle = RegExp(
    r'^([\u203A>]\s*)?(Audio|Languages?|Seasons?|Episodes?|Subtitles?|Streams?)(?:\s*\((\d+)\))?$',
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

  /// Splits each row at vertical border characters so side-by-side panes
  /// stay separate. Cell text is trimmed; col = column of its first character.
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

  static String stripPointer(String t) {
    return t.replaceFirst(RegExp(r'^[>\-\*\u2022\u203A\s]+'), '').trim();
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

  static MbCell? _near(List<MbCell>? row, int col) {
    if (row == null) return null;
    for (final c in row) {
      if ((c.col - col).abs() <= 3) return c;
    }
    return null;
  }

  // ---- search results ------------------------------------------------------
  static MbResultsPage parseResultsPage(List<String> lines) {
    final joined = lines.join('\n');
    final im = _itemOf.firstMatch(joined);
    final pm = _pageOf.firstMatch(joined);

    final byRow = <int, List<MbCell>>{};
    for (final c in cells(lines)) {
      byRow.putIfAbsent(c.row, () => <MbCell>[]).add(c);
    }
    final rows = byRow.keys.toList();
    rows.sort();

    final items = <MbItem>[];
    for (final r in rows) {
      for (final t in byRow[r]!) {
        if (!_tagLine.hasMatch(t.text)) continue;
        final metaCell = _near(byRow[r - 1], t.col);
        if (metaCell == null) continue;
        final meta = metaCell.text;
        if (!(_year.hasMatch(meta) || _typeWord.hasMatch(meta) || _rating.hasMatch(meta))) continue;

        final parts = <String>[];
        var rr = r - 2;
        while (rr >= 0 && parts.length < 3) {
          final tc = _near(byRow[rr], t.col);
          if (tc == null) break;
          if (_tagLine.hasMatch(tc.text) || _itemOf.hasMatch(tc.text) || tc.text.startsWith('\u276F')) break;
          parts.insert(0, tc.text);
          rr--;
        }
        if (parts.isEmpty) continue;

        final yearMatch = _year.firstMatch(meta);
        final typeMatch = _typeWord.firstMatch(meta);
        final ratingMatch = _rating.firstMatch(meta.replaceAll(_year, ' '));
        items.add(MbItem(
          title: parts.join(' ').trim(),
          year: yearMatch == null ? '' : yearMatch.group(0)!,
          type: _normType(typeMatch == null ? '' : typeMatch.group(0)!),
          rating: ratingMatch == null ? '' : ratingMatch.group(0)!,
          meta: meta,
          provider: t.text.substring(1, t.text.length - 1),
          index: items.length + 1,
          row: r - 2,
          col: t.col,
        ));
      }
    }
    return MbResultsPage(
      items: items,
      selected: im == null ? 0 : int.parse(im.group(1)!),
      total: im == null ? items.length : int.parse(im.group(2)!),
      page: pm == null ? 1 : int.parse(pm.group(1)!),
      pages: pm == null ? 1 : int.parse(pm.group(2)!),
    );
  }

  // ---- details screen (panes) ----------------------------------------------
  static String _paneKey(String n) {
    final s = n.toLowerCase();
    if (s.startsWith('audio') || s.startsWith('language')) return 'audio';
    if (s.startsWith('season')) return 'seasons';
    if (s.startsWith('episode')) return 'episodes';
    if (s.startsWith('subtitle')) return 'subtitles';
    return 'streams';
  }

  static MbDetails parseDetails(List<String> lines) {
    final all = cells(lines);
    final titles = <MbCell>[];
    final byRow = <int, List<MbCell>>{};
    for (final c in all) {
      byRow.putIfAbsent(c.row, () => <MbCell>[]).add(c);
      if (_paneTitle.hasMatch(c.text)) titles.add(c);
    }

    final panes = <MbPane>[];
    var firstPaneRow = lines.length;
    for (final t in titles) {
      final m = _paneTitle.firstMatch(t.text)!;
      var right = 100000;
      for (final o in titles) {
        if (o.row == t.row && o.col > t.col && o.col < right) right = o.col;
      }
      final items = <MbCell>[];
      var r = t.row + 1;
      while (true) {
        final rowCells = byRow[r];
        if (rowCells == null) break;
        final inPane = rowCells.where((MbCell c) => c.col >= t.col - 3 && c.col < right - 3).toList();
        if (inPane.isEmpty) break;
        if (inPane.any((MbCell c) => _paneTitle.hasMatch(c.text))) break;
        items.addAll(inPane);
        r++;
      }
      if (t.row < firstPaneRow) firstPaneRow = t.row;
      panes.add(MbPane(
        key: _paneKey(m.group(2)!),
        total: m.group(3) == null ? -1 : int.parse(m.group(3)!),
        focused: m.group(1) != null,
        row: t.row,
        col: t.col,
        items: items,
      ));
    }

    // synopsis = long sentence-like cells above the first pane
    final syn = <String>[];
    for (final c in all) {
      if (c.row >= firstPaneRow) continue;
      if (c.text.split(RegExp(r'\s+')).length >= 6) syn.add(c.text);
    }

    var streams = <MbStream>[];
    var loading = false;
    MbPane? sp;
    for (final p in panes) {
      if (p.key == 'streams') sp = p;
    }
    if (sp != null) {
      streams = _streamsFrom(sp.items);
      loading = sp.items.any((MbCell c) => _busy.hasMatch(c.text));
    }
    return MbDetails(
      synopsis: syn.join(' '),
      panes: panes,
      streams: streams,
      loadingStreams: loading,
    );
  }

  static List<MbStream> _streamsFrom(List<MbCell> items) {
    final out = <MbStream>[];
    for (var i = 0; i < items.length; i++) {
      final text = stripPointer(items[i].text);
      if (!isStreamText(text)) continue;
      final qm = _quality.firstMatch(text);
      final sm = _size.firstMatch(text);
      final cm = _codec.firstMatch(text);
      var q = qm == null ? '' : qm.group(0)!.toLowerCase();
      if (q == '4k' || q == '8k') q = q.toUpperCase();
      if (q == 'auto') q = 'Auto';
      var detail = text.replaceAll(_quality, ' ').replaceAll(_size, ' ').replaceAll(_codec, ' ');
      detail = detail.replaceAll(RegExp(r'[\s\u2022\u00B7|,/\->]+'), ' ').trim();
      out.add(MbStream(
        quality: q,
        size: sm == null ? '' : sm.group(0)!.replaceAll(' ', ''),
        codec: cm == null ? '' : cm.group(0)!.toUpperCase(),
        detail: detail,
        raw: text,
        index: i,
      ));
    }
    return out;
  }

  // ---- provider popup (Ctrl+P) ---------------------------------------------
  static List<MbEntry> parseProviders(List<String> lines) {
    final best = <String, MbEntry>{};
    for (final c in cells(lines)) {
      final low = c.text.toLowerCase();
      if (low.contains('-tui')) continue;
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
  static const String _down = '\x1b[B';
  static const String _up = '\x1b[A';
  static const String _home = '\x1b[H';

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
  bool _preferExternal = false;

  List<String> _screenLines = <String>[];
  List<MbItem> _results = <MbItem>[];
  MbDetails _details = MbDetails.empty;
  List<String> _baselineTitles = <String>[];
  final Map<String, List<String>> _paneAll = <String, List<String>>{};

  bool _actionBusy = false;
  bool _harvestingResults = false;
  String _harvesting = '';
  DateTime _harvestAfter = DateTime.fromMillisecondsSinceEpoch(0);

  String _lastQuery = '';
  String _openedTitle = '';
  String _currentEpisode = '';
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
    _initStore();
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

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  // ------------------------------------------------------------------ store
  Future<void> _initStore() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      await AppStore.init(dir.path);
      final saved = AppStore.get('downloads');
      if (saved is List) {
        for (final raw in saved) {
          if (raw is Map) {
            final m = Map<String, dynamic>.from(raw);
            if (m['state'] == 'running') {
              m['state'] = 'paused';
              m['status'] = 'Interrupted. Resume dabayein';
            }
            _downloads.add(m);
          }
        }
      }
      _preferExternal = AppStore.get('preferExternal') == true;
      if (mounted) setState(() {});
    } catch (_) {}
  }

  void _persistDownloads() {
    final out = <Map<String, dynamic>>[];
    for (final d in _downloads) {
      out.add(<String, dynamic>{
        'name': d['name'],
        'path': d['path'],
        'url': d['url'],
        'headers': d['headers'],
        'subs': d['subs'],
        'state': d['state'],
        'received': d['received'],
        'total': d['total'],
        'status': d['status'],
        'progress': d['progress'],
      });
    }
    AppStore.set('downloads', out);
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
      final libDir = await NativeBridge.libDir();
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
    var details = _details;
    var startResultsHarvest = false;

    if (_stage == MbStage.loading) {
      final page = ScreenParser.parseResultsPage(lines);
      final titles = page.items.map((MbItem e) => e.title).toList();
      final aged = DateTime.now().difference(_actionAt).inMilliseconds > 900;
      if (page.items.isNotEmpty &&
          aged &&
          !ScreenParser.looksBusy(lines) &&
          !_sameList(titles, _baselineTitles)) {
        results = <MbItem>[
          for (var i = 0; i < page.items.length; i++) page.items[i].withIndex(i + 1),
        ];
        nextStage = MbStage.results;
        startResultsHarvest = true;
        _loadingTimer?.cancel();
      }
    } else if (_stage == MbStage.details) {
      details = ScreenParser.parseDetails(lines);
    }

    setState(() {
      _screenLines = lines;
      _stage = nextStage;
      _results = results;
      _details = details;
    });

    if (startResultsHarvest) {
      _harvestResults();
    } else if (nextStage == MbStage.details) {
      _maybeHarvestPanes(details);
    }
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

  Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  // ------------------------------------------------------------ user actions
  Future<void> _triggerSearch(String query) async {
    final q = query.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
    if (q.isEmpty) return;
    FocusScope.of(context).unfocus();

    final wasDeep = _stage == MbStage.details || _stage == MbStage.results;
    _baselineTitles =
        ScreenParser.parseResultsPage(_readScreen()).items.map((MbItem e) => e.title).toList();
    _actionAt = DateTime.now();
    _pendingAction = null;
    _loadingTimer?.cancel();
    _loadingTimer = Timer(const Duration(seconds: 25), _onLoadingTimeout);

    setState(() {
      _lastQuery = q;
      _stage = MbStage.loading;
      _results = <MbItem>[];
      _details = MbDetails.empty;
      _paneAll.clear();
      _showRawEngine = false;
      _tabIndex = 0;
    });

    _sendRaw('\x1b');
    await _wait(160);
    if (wasDeep) {
      _sendRaw('\x1b');
      await _wait(160);
    }
    _sendRaw('$q\r');
  }

  void _onLoadingTimeout() {
    if (!mounted || _stage != MbStage.loading) return;
    final page = ScreenParser.parseResultsPage(_readScreen());
    setState(() {
      if (page.items.isNotEmpty) {
        _results = <MbItem>[
          for (var i = 0; i < page.items.length; i++) page.items[i].withIndex(i + 1),
        ];
        _stage = MbStage.results;
      } else {
        _stage = MbStage.failed;
      }
    });
  }

  /// The TUI shows ~7 results per page ("Item 3 of 9 • Page 1/2"). Page through
  /// the list with Down keys and collect everything, then jump back to the top.
  Future<void> _harvestResults() async {
    final first = ScreenParser.parseResultsPage(_readScreen());
    if (first.items.isEmpty || first.total <= first.items.length) return;
    _harvestingResults = true;
    if (mounted) setState(() {});
    try {
      final keys = <String>{};
      final all = <MbItem>[];
      for (final it in first.items) {
        if (keys.add('${it.title}|${it.meta}')) all.add(it.withIndex(all.length + 1));
      }
      final step = first.items.length;
      for (var iter = 0; iter < 25 && all.length < first.total; iter++) {
        _sendRaw(_down * step);
        await _wait(320);
        final pg = ScreenParser.parseResultsPage(_readScreen());
        var added = 0;
        for (final it in pg.items) {
          if (keys.add('${it.title}|${it.meta}')) {
            all.add(it.withIndex(all.length + 1));
            added++;
          }
        }
        if (added == 0) break;
      }
      _sendRaw(_home);
      await _wait(250);
      if (mounted && _stage == MbStage.results) {
        setState(() => _results = all);
      }
    } finally {
      _harvestingResults = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _openResult(MbItem item) async {
    if (_harvestingResults || _actionBusy) {
      _snack('Results load ho rahe hain, 2 second ruk kar tap karein.');
      return;
    }
    final page = ScreenParser.parseResultsPage(_readScreen());
    setState(() {
      _openedTitle = item.title;
      _currentEpisode = '';
      _details = MbDetails.empty;
      _paneAll.clear();
      _stage = MbStage.details;
    });

    if (page.selected > 0) {
      final delta = item.index - page.selected;
      if (delta > 0) _sendRaw(_down * delta);
      if (delta < 0) _sendRaw(_up * (-delta));
      await _wait(150 + delta.abs() * 4);
    } else {
      _sendRaw(_home);
      await _wait(150);
      if (item.index > 1) _sendRaw(_down * (item.index - 1));
      await _wait(150 + item.index * 4);
    }
    _sendRaw('\r');
  }

  void _goBack() {
    _cancelPending();
    _sendRaw('\x1b');
    setState(() {
      _stage = _results.isNotEmpty ? MbStage.results : MbStage.idle;
    });
  }

  // ---- details panes: focus, harvest, select ----
  Future<bool> _focusPane(String key) async {
    for (var attempt = 0; attempt < 6; attempt++) {
      final d = ScreenParser.parseDetails(_readScreen());
      final p = d.pane(key);
      if (p == null || p.items.isEmpty) return false;
      if (p.focused) return true;
      if (attempt == 0) {
        _clickCell(p.items.first.col + 1, p.items.first.row);
        if (!d.panes.any((MbPane x) => x.focused)) {
          // focus marker not detectable on this TUI build: trust the click
          await _wait(200);
          return true;
        }
      } else {
        _sendRaw('\t');
      }
      await _wait(200);
    }
    return false;
  }

  Future<void> _selectPaneIndex(String key, int index, {bool enter = true}) async {
    if (_actionBusy) return;
    _actionBusy = true;
    if (mounted) setState(() {});
    try {
      final ok = await _focusPane(key);
      if (!ok) {
        _snack('Pane focus nahi hua. Engine view mein check karein.');
        return;
      }
      _sendRaw(_home);
      await _wait(150);
      if (index > 0) {
        _sendRaw(_down * index);
        await _wait(120 + index * 4);
      }
      if (enter) _sendRaw('\r');
    } finally {
      _actionBusy = false;
      if (mounted) setState(() {});
    }
  }

  void _maybeHarvestPanes(MbDetails d) {
    if (_harvesting.isNotEmpty || _actionBusy) return;
    if (DateTime.now().isBefore(_harvestAfter)) return;
    for (final key in const <String>['audio', 'seasons', 'episodes']) {
      final p = d.pane(key);
      if (p != null && p.total > p.items.length && !_paneAll.containsKey(key)) {
        _harvestPane(key);
        break;
      }
    }
  }

  /// Panes show only ~7 rows but their title carries the real total
  /// ("Episodes (71)"). Walk the list with Down keys and record every label.
  Future<void> _harvestPane(String key) async {
    _harvesting = key;
    _actionBusy = true;
    if (mounted) setState(() {});
    try {
      final p0 = ScreenParser.parseDetails(_readScreen()).pane(key);
      if (p0 == null || p0.total <= 0 || p0.items.isEmpty) {
        _paneAll[key] = <String>[];
        return;
      }
      final total = p0.total;
      if (!await _focusPane(key)) {
        _paneAll[key] = <String>[];
        return;
      }
      _sendRaw(_home);
      await _wait(220);

      final labels = <int, String>{};
      var mismatch = false;
      var sel = 0;
      for (var iter = 0; iter < 60; iter++) {
        final p = ScreenParser.parseDetails(_readScreen()).pane(key);
        if (p == null || p.items.isEmpty) break;
        final n = p.items.length;
        final start = sel >= n ? sel - n + 1 : 0;
        for (var i = 0; i < n; i++) {
          final label = ScreenParser.stripPointer(p.items[i].text);
          final prev = labels[start + i];
          if (prev != null && prev != label) mismatch = true;
          labels[start + i] = label;
        }
        if (mismatch || labels.length >= total || sel >= total - 1) break;
        sel = math.min(sel + n, total - 1);
        _sendRaw(_down * n);
        await _wait(220);
      }
      _sendRaw(_home);
      await _wait(200);

      if (mismatch) {
        // list did not scroll the way we assumed: keep only the first window
        final first = <String>[];
        for (var i = 0; i < p0.items.length; i++) {
          first.add(ScreenParser.stripPointer(p0.items[i].text));
        }
        _paneAll[key] = first;
      } else {
        _paneAll[key] = <String>[
          for (var i = 0; i < total; i++) labels[i] ?? 'Item ${i + 1}',
        ];
      }
    } finally {
      _harvesting = '';
      _actionBusy = false;
      if (mounted) setState(() {});
    }
  }

  List<String> _labelsFor(String key) {
    final all = _paneAll[key];
    if (all != null && all.isNotEmpty) return all;
    final p = _details.pane(key);
    if (p == null) return <String>[];
    return p.items.map((MbCell c) => ScreenParser.stripPointer(c.text)).toList();
  }

  Future<void> _pickAudio(int i) => _selectPaneIndex('audio', i);

  Future<void> _pickSeason(int i) async {
    _paneAll.remove('episodes');
    _harvestAfter = DateTime.now().add(const Duration(milliseconds: 1500));
    await _selectPaneIndex('seasons', i);
  }

  Future<void> _pickEpisode(int i) async {
    final labels = _labelsFor('episodes');
    if (i < labels.length) _currentEpisode = labels[i];
    await _selectPaneIndex('episodes', i);
  }

  Future<void> _selectStream(MbStream s, String action) async {
    if (_actionBusy) return;
    _pendingAction = action;
    _pendingTimer?.cancel();
    _pendingTimer = Timer(const Duration(seconds: 60), () {
      if (_pendingAction == null || !mounted) return;
      setState(() => _pendingAction = null);
      _snack('Stream trigger nahi hua. Engine view kholkar check karein.');
    });
    if (mounted) setState(() {});
    await _selectPaneIndex('streams', s.index);
  }

  void _cancelPending() {
    _pendingTimer?.cancel();
    if (_pendingAction != null) {
      if (mounted) {
        setState(() => _pendingAction = null);
      } else {
        _pendingAction = null;
      }
    }
  }

  Future<void> _openProviderPicker() async {
    _sendRaw('\x10'); // Ctrl+P
    await _wait(700);
    final opts = ScreenParser.parseProviders(_readScreen());
    if (!mounted) return;
    if (opts.length < 2) {
      setState(() => _showRawEngine = true);
      _snack('Provider list auto-detect nahi hui. Engine view mein Enter/Esc se choose karein.');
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
    _clickCell(picked.col + 1, picked.row);
    await _wait(250);
    _sendRaw('\r');
    if (mounted) setState(() => _currentProvider = picked.label);
    if (_lastQuery.isNotEmpty) {
      await _wait(700);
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

  String _composeTitle() {
    if (_openedTitle.isEmpty) return '';
    return _currentEpisode.isEmpty ? _openedTitle : '$_openedTitle - $_currentEpisode';
  }

  void _handlePlayArgs(List<String> args) {
    final req = PlayRequest.fromArgs(args, fallbackTitle: _composeTitle());
    if (req == null || !mounted) return;
    final now = DateTime.now();
    if (req.url == _lastPlayUrl && now.difference(_lastPlayAt).inSeconds < 5) return;
    _lastPlayUrl = req.url;
    _lastPlayAt = now;
    _pendingTimer?.cancel();
    final action = _pendingAction ?? 'play';
    setState(() {
      _pendingAction = null;
      _lastRequest = req;
    });
    if (action == 'download') {
      _startDownload(req);
    } else {
      _openPlayer(req);
    }
  }

  Future<void> _openPlayer(PlayRequest req) async {
    if (req.url.trim().isEmpty) {
      _snack('Koi video URL ya file select karein');
      return;
    }
    if (_preferExternal && !req.isFile) {
      final ok = await NativeBridge.openExternal(req);
      if (ok) return;
      _snack('External player nahi khula, built-in player use ho raha hai.');
    }
    if (!mounted) return;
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

  String _safeName(String raw) {
    var s = raw.replaceAll(RegExp(r'[^\p{L}\p{N} _\-\(\)\.]+', unicode: true), '_');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (s.length > 100) s = s.substring(0, 100).trim();
    return s.isEmpty ? 'MovieBox' : s;
  }

  String _uniquePath(String dir, String base, String ext) {
    var n = 1;
    while (true) {
      final name = n == 1 ? base : '$base ($n)';
      final p = '$dir/$name.$ext';
      final taken = File(p).existsSync() ||
          File('$p.part').existsSync() ||
          _downloads.any((Map<String, dynamic> d) => d['path'] == p);
      if (!taken) return p;
      n++;
    }
  }

  Future<void> _startDownload(PlayRequest req) async {
    final url = req.url.trim();
    if (url.isEmpty || !url.startsWith('http')) {
      _snack('Stream link nahi mila. Pehle video URL paste ya detect karein');
      return;
    }
    final lower = url.toLowerCase();
    if (lower.contains('.mpd') || lower.contains('.m3u8')) {
      _snack('Ye adaptive (DASH/HLS) stream hai. Direct download possible nahi, Play use karein.');
      return;
    }

    final saveDir = await _resolveSaveDir();
    final base = _safeName(req.title.trim().isNotEmpty ? req.title : 'MovieBox_${DateTime.now().millisecondsSinceEpoch}');
    final path = _uniquePath(saveDir.path, base, _extOf(Uri.parse(url).path));
    final entry = <String, dynamic>{
      'name': path.split('/').last,
      'path': path,
      'url': url,
      'headers': req.headers,
      'subs': req.subtitles,
      'state': 'running',
      'received': 0,
      'total': -1,
      'progress': 0.0,
      'status': 'Starting download...',
    };
    setState(() {
      _downloads.insert(0, entry);
      _tabIndex = 2;
    });
    _persistDownloads();
    await _runDownload(entry);
  }

  void _tick() {
    if (mounted) setState(() {});
  }

  /// Resumable download: writes <file>.part, retries with Range, validates
  /// size / content-type, then renames to the final name.
  Future<void> _runDownload(Map<String, dynamic> e) async {
    final url = e['url'] as String;
    final headers = Map<String, String>.from(e['headers'] as Map);
    final finalPath = e['path'] as String;
    final partFile = File('$finalPath.part');

    e['state'] = 'running';
    e['status'] = 'Connecting...';
    _tick();

    final client = http.Client();
    var attempt = 0;
    try {
      while (true) {
        attempt++;
        IOSink? sink;
        try {
          var existing = 0;
          if (await partFile.exists()) existing = await partFile.length();
          final request = http.Request('GET', Uri.parse(url));
          request.headers.addAll(headers);
          if (existing > 0) request.headers['Range'] = 'bytes=$existing-';

          final response = await client.send(request).timeout(const Duration(seconds: 30));
          var start = existing;
          if (response.statusCode == 200 && existing > 0) {
            start = 0; // server ignored Range: restart from scratch
          } else if (response.statusCode != 200 && response.statusCode != 206) {
            throw Exception('HTTP ${response.statusCode}');
          }
          final ctype = (response.headers['content-type'] ?? '').toLowerCase();
          if (ctype.contains('text/html') || ctype.contains('application/json')) {
            throw Exception('Server ne video ki jagah error page diya. Link expire ho gaya ho sakta hai.');
          }
          final len = response.contentLength ?? -1;
          final total = len > 0 ? start + len : -1;
          e['total'] = total;

          sink = partFile.openWrite(mode: start > 0 ? FileMode.append : FileMode.write);
          var received = start;
          var lastUi = DateTime.now();
          await for (final chunk in response.stream.timeout(const Duration(seconds: 30))) {
            if (e['state'] != 'running') break;
            sink.add(chunk);
            received += chunk.length;
            e['received'] = received;
            final now = DateTime.now();
            if (now.difference(lastUi).inMilliseconds > 300) {
              lastUi = now;
              if (total > 0) {
                final double p = (received / total).clamp(0.0, 1.0);
                e['progress'] = p;
                e['status'] = 'Downloading ${(p * 100).toStringAsFixed(0)}% \u2022 ${(received / 1048576).toStringAsFixed(1)} MB';
              } else {
                e['status'] = 'Downloading ${(received / 1048576).toStringAsFixed(1)} MB';
              }
              _tick();
            }
          }
          await sink.flush();
          await sink.close();
          sink = null;

          if (e['state'] == 'paused') {
            e['status'] = 'Paused \u2022 ${((e['received'] as int) / 1048576).toStringAsFixed(1)} MB';
            return;
          }
          if (e['state'] == 'cancelled') {
            try {
              await partFile.delete();
            } catch (_) {}
            e['status'] = 'Cancelled';
            return;
          }
          if (total > 0 && received < total) {
            throw Exception('Incomplete ($received / $total bytes)');
          }
          if (received < 100 * 1024) {
            throw Exception('File bahut chhoti ($received bytes). Valid video nahi lagti.');
          }
          await partFile.rename(finalPath);
          e['state'] = 'done';
          e['progress'] = 1.0;
          e['status'] = finalPath.startsWith('/storage/emulated/0/Download')
              ? 'Completed \u2022 Downloads/MovieBox'
              : 'Completed \u2022 $finalPath';
          await _copySubtitles(e, finalPath);
          return;
        } catch (err) {
          try {
            await sink?.close();
          } catch (_) {}
          if (e['state'] != 'running') {
            if (e['state'] == 'cancelled') {
              try {
                await partFile.delete();
              } catch (_) {}
              e['status'] = 'Cancelled';
            } else {
              e['status'] = 'Paused';
            }
            return;
          }
          if (attempt < 4) {
            e['status'] = 'Network issue, retry $attempt/3...';
            _tick();
            await _wait(2000 * attempt);
            continue;
          }
          e['state'] = 'error';
          e['status'] = 'Error: $err';
          return;
        }
      }
    } finally {
      client.close();
      _persistDownloads();
      _tick();
    }
  }

  Future<void> _copySubtitles(Map<String, dynamic> e, String videoPath) async {
    try {
      final subs = e['subs'];
      if (subs is! List || subs.isEmpty) return;
      final first = '${subs.first}';
      if (first.startsWith('http')) return;
      final f = File(first);
      if (!await f.exists()) return;
      final ext = first.toLowerCase().contains('.vtt') ? 'vtt' : 'srt';
      final dot = videoPath.lastIndexOf('.');
      final base = dot > 0 ? videoPath.substring(0, dot) : videoPath;
      await f.copy('$base.$ext');
    } catch (_) {}
  }

  void _pauseDownload(Map<String, dynamic> e) {
    e['state'] = 'paused';
    e['status'] = 'Pausing...';
    _tick();
  }

  void _resumeDownload(Map<String, dynamic> e) {
    _runDownload(e);
  }

  void _cancelDownload(Map<String, dynamic> e) {
    if (e['state'] == 'running') {
      e['state'] = 'cancelled';
      e['status'] = 'Cancelling...';
      _tick();
    } else {
      try {
        File('${e['path']}.part').deleteSync();
      } catch (_) {}
      e['state'] = 'cancelled';
      e['status'] = 'Cancelled';
      _persistDownloads();
      _tick();
    }
  }

  void _removeDownload(Map<String, dynamic> e, {bool deleteFile = false}) {
    if (deleteFile) {
      try {
        File('${e['path']}').deleteSync();
      } catch (_) {}
    }
    try {
      File('${e['path']}.part').deleteSync();
    } catch (_) {}
    setState(() => _downloads.remove(e));
    _persistDownloads();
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
        if (_pendingAction != null) _buildPendingBanner(),
        Expanded(child: _buildBody()),
      ],
    );
  }

  Widget _buildPendingBanner() {
    return Container(
      color: const Color(0xFF1A1418),
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 4),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _pendingAction == 'download'
                      ? 'Download link nikal raha hu... (kuch second lag sakte hain)'
                      : 'Stream tayyar ho rahi hai... (kuch second lag sakte hain)',
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
              ),
              TextButton(onPressed: () => _sendRaw('\r'), child: const Text('Enter', style: TextStyle(fontSize: 12))),
              TextButton(onPressed: () => setState(() => _showRawEngine = true), child: const Text('Engine', style: TextStyle(fontSize: 12))),
              IconButton(onPressed: _cancelPending, icon: const Icon(Icons.close, size: 18)),
            ],
          ),
          const LinearProgressIndicator(color: Color(0xFFE50914), minHeight: 2),
        ],
      ),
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
                ElevatedButton(onPressed: () => _triggerSearch(_lastQuery), child: const Text('Retry')),
                OutlinedButton(onPressed: () => setState(() => _showRawEngine = true), child: const Text('Engine view')),
              ],
            ),
          ],
        ),
      ),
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

  Widget _sectionTitle(String text, {String trailing = ''}) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 8),
      child: Row(
        children: [
          Text(text, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
          const SizedBox(width: 8),
          if (trailing.isNotEmpty) Text(trailing, style: const TextStyle(fontSize: 11, color: Colors.white54)),
        ],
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
        Text('Results for "$_lastQuery" (${_results.length})',
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
        if (_harvestingResults)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: LinearProgressIndicator(color: Color(0xFFE50914), minHeight: 2),
          ),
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
                        Text(item.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            if (item.year.isNotEmpty) _tag(item.year),
                            if (item.type.isNotEmpty) _tag(item.type),
                            if (item.rating.isNotEmpty) _tag('\u2605 ${item.rating}'),
                            if (item.provider.isNotEmpty) _tag(item.provider),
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

  Widget _labelChips(String key, Future<void> Function(int) onPick) {
    final labels = _labelsFor(key);
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        for (var i = 0; i < labels.length; i++)
          ActionChip(
            label: Text(labels[i], style: const TextStyle(fontSize: 12)),
            onPressed: _actionBusy ? null : () => onPick(i),
          ),
      ],
    );
  }

  Widget _buildDetailsView() {
    final d = _details;
    final audio = _labelsFor('audio');
    final seasons = _labelsFor('seasons');
    final episodes = _labelsFor('episodes');
    final audioPane = d.pane('audio');
    final seasonPane = d.pane('seasons');
    final episodePane = d.pane('episodes');
    final noPanes = d.panes.isEmpty;

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Row(
          children: [
            IconButton(onPressed: _goBack, icon: const Icon(Icons.arrow_back)),
            Expanded(
              child: Text(_openedTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            ),
            IconButton(tooltip: 'Refresh streams', onPressed: () => _sendRaw('r'), icon: const Icon(Icons.refresh)),
          ],
        ),
        if (d.synopsis.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(d.synopsis, maxLines: 4, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: Colors.white60)),
          ),
        if (_harvesting.isNotEmpty || _actionBusy)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: LinearProgressIndicator(color: Color(0xFFE50914), minHeight: 2),
          ),
        if (audio.isNotEmpty) ...[
          _sectionTitle('Audio / Language', trailing: audioPane != null && audioPane.total > 0 ? '${audioPane.total}' : ''),
          _labelChips('audio', _pickAudio),
          const SizedBox(height: 10),
        ],
        if (seasons.isNotEmpty) ...[
          _sectionTitle('Seasons', trailing: seasonPane != null && seasonPane.total > 0 ? '${seasonPane.total}' : ''),
          _labelChips('seasons', _pickSeason),
          const SizedBox(height: 10),
        ],
        if (episodes.isNotEmpty) ...[
          _sectionTitle('Episodes', trailing: episodePane != null && episodePane.total > 0 ? '${episodePane.total}' : ''),
          for (var i = 0; i < episodes.length; i++)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.movie_outlined, color: Colors.white54),
              title: Text(episodes[i], maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: _actionBusy ? null : () => _pickEpisode(i),
            ),
          const SizedBox(height: 10),
        ],
        _sectionTitle('Streams'),
        if (d.streams.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Row(
              children: [
                if (d.loadingStreams || noPanes)
                  const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFE50914))),
                if (d.loadingStreams || noPanes) const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    noPanes
                        ? 'Details load ho rahi hain...'
                        : d.loadingStreams
                            ? 'Streams load ho rahe hain...'
                            : episodes.isNotEmpty
                                ? 'Episode chuniye, phir streams yahan aayenge.'
                                : 'Koi stream nahi mili. Refresh ya Engine view try karein.',
                    style: const TextStyle(color: Colors.white54, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),
        for (final s in d.streams)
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
                  onPressed: _actionBusy ? null : () => _selectStream(s, 'play'),
                ),
                IconButton(
                  tooltip: 'Download',
                  icon: const Icon(Icons.download_for_offline, color: Colors.white70, size: 28),
                  onPressed: _actionBusy ? null : () => _selectStream(s, 'download'),
                ),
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
                  if (_lastRequest != null) ...[
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white38)),
                      onPressed: () => _openPlayer(_lastRequest!),
                      icon: const Icon(Icons.replay),
                      label: const Text('Last'),
                    ),
                  ],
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
                    gradient: const LinearGradient(colors: [Color(0xFFE50914), Color(0xFF2B1117)]),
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
  /// (= mouse click in the TUI), a key pad is provided, and the screen text
  /// can be copied (handy for tuning the parser).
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
                _keyChip('Home', '\x1b[H'),
                _keyChip('PgDn', '\x1b[6~'),
                _keyChip('Provider', '\x10'),
                _keyChip('d', 'd'),
                _keyChip('r', 'r'),
                InkWell(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: lines.join('\n')));
                    _snack('Screen text copy ho gaya');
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
          const SizedBox(height: 18),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            activeColor: const Color(0xFFE50914),
            title: const Text('Hamesha external player (VLC/MX)', style: TextStyle(fontSize: 14)),
            subtitle: const Text('Agar built-in player kisi stream par decoder error de, to ise on karein.',
                style: TextStyle(fontSize: 11, color: Colors.white54)),
            value: _preferExternal,
            onChanged: (bool v) {
              setState(() => _preferExternal = v);
              AppStore.set('preferExternal', v);
            },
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
      itemCount: _downloads.length + 1,
      itemBuilder: (context, idx) {
        if (idx == 0) {
          return const Padding(
            padding: EdgeInsets.only(bottom: 10),
            child: Text('Download ke dauran app khula rakhein (background mein Android ise rok sakta hai).',
                style: TextStyle(fontSize: 11, color: Colors.white38)),
          );
        }
        final item = _downloads[idx - 1];
        final double prog = (item['progress'] as num?)?.toDouble() ?? 0.0;
        final String state = '${item['state']}';
        final String status = '${item['status']}';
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
                    child: Text('${item['name']}', maxLines: 2, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  if (state == 'done')
                    IconButton(
                      icon: const Icon(Icons.play_circle, color: Color(0xFFE50914)),
                      onPressed: () => _openPlayer(PlayRequest(
                        url: '${item['path']}',
                        isFile: true,
                        title: '${item['name']}',
                      )),
                    ),
                  if (state == 'running')
                    IconButton(
                      tooltip: 'Pause',
                      icon: const Icon(Icons.pause_circle_outline, color: Colors.white70),
                      onPressed: () => _pauseDownload(item),
                    ),
                  if (state == 'paused' || state == 'error')
                    IconButton(
                      tooltip: 'Resume',
                      icon: const Icon(Icons.play_circle_outline, color: Color(0xFFE50914)),
                      onPressed: () => _resumeDownload(item),
                    ),
                  if (state == 'running' || state == 'paused' || state == 'error')
                    IconButton(
                      tooltip: 'Cancel',
                      icon: const Icon(Icons.close, color: Colors.white70),
                      onPressed: () => _cancelDownload(item),
                    ),
                  if (state == 'done' || state == 'cancelled')
                    IconButton(
                      tooltip: 'Remove',
                      icon: const Icon(Icons.delete_outline, color: Colors.white54),
                      onPressed: () => _removeDownload(item, deleteFile: state == 'done'),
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

class _OttVideoPlayerPageState extends State<OttVideoPlayerPage> with WidgetsBindingObserver {
  VideoPlayerController? _ctrl;
  bool _initialized = false;
  String? _errorMsg;
  String _formatLabel = 'auto';
  bool _showControls = true;
  bool _landscape = true;
  bool _ccOn = true;
  bool _hasCaptions = false;
  double _speed = 1.0;
  Timer? _hideTimer;
  Timer? _saveTimer;
  Offset _dtPos = Offset.zero;

  String get _resumeKey => 'resume:${widget.request.title}';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _applyOrientation();
    NativeBridge.keepScreenOn(true);
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (Timer t) => _saveResume());
    final lower = widget.request.url.toLowerCase();
    if (lower.contains('.mpd')) {
      _init(VideoFormat.dash, 'dash');
    } else if (lower.contains('.m3u8')) {
      _init(VideoFormat.hls, 'hls');
    } else {
      _init(null, 'auto');
    }
  }

  void _applyOrientation() {
    if (_landscape) {
      SystemChrome.setPreferredOrientations(<DeviceOrientation>[
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  Future<ClosedCaptionFile> _readCaption(String s) async {
    try {
      String content;
      if (s.startsWith('http')) {
        final r = await http.get(Uri.parse(s), headers: widget.request.headers);
        content = utf8.decode(r.bodyBytes, allowMalformed: true);
      } else {
        content = await File(s).readAsString();
      }
      if (s.toLowerCase().contains('.vtt') || content.trimLeft().startsWith('WEBVTT')) {
        return WebVTTCaptionFile(content);
      }
      return SubRipCaptionFile(content);
    } catch (_) {
      return SubRipCaptionFile('');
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
      final subs = req.subtitles;
      final Future<ClosedCaptionFile>? caps = subs.isEmpty ? null : _readCaption(subs.first);
      final VideoPlayerController c = req.isFile
          ? VideoPlayerController.file(File(req.url), closedCaptionFile: caps)
          : VideoPlayerController.networkUrl(
              Uri.parse(req.url),
              httpHeaders: req.headers,
              formatHint: hint,
              closedCaptionFile: caps,
            );
      _ctrl = c;
      await c.initialize();
      if (!mounted) return; // dispose() already released the controller

      var startAt = req.startSeconds;
      final saved = AppStore.get(_resumeKey);
      if (startAt == 0 && saved is int && saved > 10) startAt = saved;
      if (startAt > 0) {
        await c.seekTo(Duration(seconds: startAt));
      }
      await c.play();
      if (mounted) {
        setState(() {
          _initialized = true;
          _hasCaptions = subs.isNotEmpty;
        });
        _kickControls();
      }
    } catch (e) {
      if (mounted) setState(() => _errorMsg = e.toString());
    }
  }

  void _saveResume() {
    final c = _ctrl;
    if (c == null || !_initialized) return;
    final pos = c.value.position.inSeconds;
    final dur = c.value.duration.inSeconds;
    if (dur > 0 && pos > dur - 30) {
      AppStore.set(_resumeKey, 0);
    } else if (pos > 10) {
      AppStore.set(_resumeKey, pos);
    }
  }

  void _kickControls() {
    _hideTimer?.cancel();
    if (!_showControls && mounted) setState(() => _showControls = true);
    _hideTimer = Timer(const Duration(milliseconds: 3500), () {
      final c = _ctrl;
      if (mounted && c != null && c.value.isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    if (_showControls) {
      _hideTimer?.cancel();
      setState(() => _showControls = false);
    } else {
      _kickControls();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _ctrl?.pause();
    }
  }

  @override
  void dispose() {
    _saveResume();
    _hideTimer?.cancel();
    _saveTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    NativeBridge.keepScreenOn(false);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _ctrl?.dispose();
    super.dispose();
  }

  Future<void> _openExternal({bool remember = false}) async {
    _ctrl?.pause();
    final ok = await NativeBridge.openExternal(widget.request);
    if (!mounted) return;
    if (ok) {
      if (remember) {
        AppStore.set('preferExternal', true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Aage se external player default hai (Player tab mein badal sakte hain).')),
        );
      }
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Koi external video player nahi mila. VLC ya MX Player install karein.')),
      );
    }
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  Widget _errorView() {
    final msg = _errorMsg ?? '';
    final decoder = msg.contains('MediaCodec') || msg.contains('Decoder') || msg.contains('decoder');
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Playback Error ($_formatLabel)', style: const TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(msg, maxLines: 5, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
            if (decoder)
              const Padding(
                padding: EdgeInsets.only(top: 10),
                child: Text(
                  'Is phone ka built-in decoder is stream ko nahi chala pa raha. External player (VLC/MX) mein ye chal jayegi.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ),
            const SizedBox(height: 14),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914), foregroundColor: Colors.white),
              onPressed: () => _openExternal(remember: true),
              icon: const Icon(Icons.open_in_new),
              label: const Text('Open in VLC / external player'),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton(onPressed: () => _init(null, 'auto'), child: const Text('Retry')),
                OutlinedButton(onPressed: () => _init(VideoFormat.dash, 'dash'), child: const Text('As DASH')),
                OutlinedButton(onPressed: () => _init(VideoFormat.hls, 'hls'), child: const Text('As HLS')),
                OutlinedButton(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: widget.request.url));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('URL copy ho gaya')),
                    );
                  },
                  child: const Text('Copy URL'),
                ),
                OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Back')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _controlsOverlay(VideoPlayerController c) {
    return AnimatedOpacity(
      opacity: _showControls ? 1.0 : 0.0,
      duration: const Duration(milliseconds: 200),
      child: IgnorePointer(
        ignoring: !_showControls,
        child: ValueListenableBuilder<VideoPlayerValue>(
          valueListenable: c,
          builder: (BuildContext ctx, VideoPlayerValue value, Widget? child) {
            return Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xAA000000), Color(0x00000000), Color(0xAA000000)],
                ),
              ),
              child: Column(
                children: [
                  Row(
                    children: [
                      IconButton(icon: const Icon(Icons.arrow_back, color: Colors.white), onPressed: () => Navigator.pop(context)),
                      Expanded(
                        child: Text(widget.request.title,
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
                      ),
                      if (_hasCaptions)
                        IconButton(
                          tooltip: 'Subtitles',
                          icon: Icon(_ccOn ? Icons.closed_caption : Icons.closed_caption_disabled, color: Colors.white),
                          onPressed: () {
                            setState(() => _ccOn = !_ccOn);
                            _kickControls();
                          },
                        ),
                      PopupMenuButton<double>(
                        tooltip: 'Speed',
                        onSelected: (double v) {
                          c.setPlaybackSpeed(v);
                          setState(() => _speed = v);
                          _kickControls();
                        },
                        itemBuilder: (BuildContext context) => <PopupMenuEntry<double>>[
                          for (final s in const <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
                            PopupMenuItem<double>(value: s, child: Text('${s}x')),
                        ],
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Text('${_speed}x', style: const TextStyle(fontSize: 13)),
                        ),
                      ),
                      IconButton(
                        tooltip: 'External player',
                        icon: const Icon(Icons.open_in_new, color: Colors.white),
                        onPressed: () => _openExternal(),
                      ),
                      IconButton(
                        tooltip: 'Rotate',
                        icon: Icon(_landscape ? Icons.screen_rotation : Icons.fullscreen, color: Colors.white),
                        onPressed: () {
                          setState(() => _landscape = !_landscape);
                          _applyOrientation();
                          _kickControls();
                        },
                      ),
                    ],
                  ),
                  const Spacer(),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        iconSize: 34,
                        icon: const Icon(Icons.replay_10, color: Colors.white),
                        onPressed: () {
                          c.seekTo(value.position - const Duration(seconds: 10));
                          _kickControls();
                        },
                      ),
                      const SizedBox(width: 18),
                      IconButton(
                        iconSize: 56,
                        icon: Icon(
                          value.isPlaying ? Icons.pause_circle_filled : Icons.play_circle_fill,
                          color: const Color(0xFFE50914),
                        ),
                        onPressed: () {
                          if (value.isPlaying) {
                            c.pause();
                          } else {
                            c.play();
                          }
                          _kickControls();
                        },
                      ),
                      const SizedBox(width: 18),
                      IconButton(
                        iconSize: 34,
                        icon: const Icon(Icons.forward_10, color: Colors.white),
                        onPressed: () {
                          c.seekTo(value.position + const Duration(seconds: 10));
                          _kickControls();
                        },
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        Text(_fmt(value.position), style: const TextStyle(fontSize: 12)),
                        const SizedBox(width: 10),
                        Expanded(
                          child: VideoProgressIndicator(
                            c,
                            allowScrubbing: true,
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            colors: const VideoProgressColors(playedColor: Color(0xFFE50914)),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(_fmt(value.duration), style: const TextStyle(fontSize: 12)),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _ctrl;
    Widget body;
    if (_errorMsg != null) {
      body = _errorView();
    } else if (_initialized && c != null) {
      body = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleControls,
        onDoubleTapDown: (TapDownDetails d) => _dtPos = d.localPosition,
        onDoubleTap: () {
          final w = MediaQuery.of(context).size.width;
          final back = _dtPos.dx < w / 2;
          c.seekTo(c.value.position + Duration(seconds: back ? -10 : 10));
          _kickControls();
        },
        child: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: AspectRatio(
              aspectRatio: c.value.aspectRatio == 0 ? 16 / 9 : c.value.aspectRatio,
              child: VideoPlayer(c),
            ),
          ),
          if (_ccOn && _hasCaptions)
            Positioned(
              left: 24,
              right: 24,
              bottom: 70,
              child: ValueListenableBuilder<VideoPlayerValue>(
                valueListenable: c,
                builder: (BuildContext ctx, VideoPlayerValue value, Widget? child) {
                  return ClosedCaption(text: value.caption.text);
                },
              ),
            ),
          ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: c,
            builder: (BuildContext ctx, VideoPlayerValue value, Widget? child) {
              if (!value.isBuffering) return const SizedBox.shrink();
              return const Center(child: CircularProgressIndicator(color: Color(0xFFE50914)));
            },
          ),
          _controlsOverlay(c),
        ],
        ),
      );
    } else {
      body = Stack(
        children: [
          const Center(child: CircularProgressIndicator(color: Color(0xFFE50914))),
          Positioned(
            top: 8,
            left: 4,
            child: IconButton(icon: const Icon(Icons.arrow_back), onPressed: () => Navigator.pop(context)),
          ),
        ],
      );
    }
    return Scaffold(backgroundColor: Colors.black, body: body);
  }
}
