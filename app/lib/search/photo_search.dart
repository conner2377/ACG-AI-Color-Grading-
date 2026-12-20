// Photo search: find photos by a word ("구름") or a description ("언리얼엔진 시험 설명
// 이미지") without spending AI tokens on every search.
//
// Three sources are combined, all kept on this PC:
// 1. Local image-text model (SigLIP 2, run by the engine): compares the query with every
//    photo's image embedding. Works offline and for photos nobody described.
// 2. Text inside the photo, read by the Windows built-in OCR (engine).
// 3. AI memo: once per photo the user's chosen AI (Gemini first) looks at a small copy and
//    writes what it shows (scene, composition, buildings, text). Saved here and editable,
//    so searching never calls the AI again.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../ai/ai_service.dart';
import '../engine/engine.dart';

/// One photo's memo: written by the AI or the user.
class PhotoMemo {
  PhotoMemo({required this.memo, this.tags = const [], this.text = '', this.by = 'ai', DateTime? at})
      : at = at ?? DateTime.now();

  /// 1-2 sentences: what is in the photo, where, how it is framed.
  final String memo;

  /// Search keywords (Korean and English).
  final List<String> tags;

  /// Text visible in the photo, as written there.
  final String text;

  /// 'ai' or 'user' (edited by hand: the AI never overwrites it).
  final String by;
  final DateTime at;

  bool get isEmpty => memo.trim().isEmpty && tags.isEmpty && text.trim().isEmpty;

  Map<String, dynamic> toJson() => {'memo': memo, 'tags': tags, 'text': text, 'by': by, 'at': at.toIso8601String()};

  static PhotoMemo fromJson(Map<String, dynamic> j) => PhotoMemo(
        memo: j['memo']?.toString() ?? '',
        tags: [for (final t in (j['tags'] as List? ?? const [])) t.toString()],
        text: j['text']?.toString() ?? '',
        by: j['by']?.toString() ?? 'ai',
        at: DateTime.tryParse(j['at']?.toString() ?? ''),
      );
}

/// Where search data lives: the app's data folder, never next to the user's photos.
class SearchStore {
  static Directory get dir {
    final base = Platform.isWindows
        ? (Platform.environment['APPDATA'] ?? Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path)
        : p.join(Platform.environment['HOME'] ?? Directory.systemTemp.path, '.config');
    return Directory(p.join(base, 'ACG', 'search'));
  }

  /// Per-photo engine index (embedding + OCR text).
  static String get indexDir => p.join(dir.path, 'index');
}

/// All memos, keyed by photo path (case-insensitive on Windows). Loaded once.
class MemoStore {
  static Map<String, PhotoMemo>? _memos;
  static Future<void>? _loading;
  static Timer? _saveTimer;

  /// Bumped whenever a memo changes, so open views can refresh.
  static final changed = ValueNotifier<int>(0);

  static File get _file => File(p.join(SearchStore.dir.path, 'memos.json'));

  static String _key(String path) => Platform.isWindows ? path.toLowerCase() : path;

  static Future<void> load() => _loading ??= () async {
        final m = <String, PhotoMemo>{};
        try {
          if (await _file.exists()) {
            final j = jsonDecode(await _file.readAsString()) as Map<String, dynamic>;
            for (final e in j.entries) {
              if (e.value is Map) m[e.key] = PhotoMemo.fromJson((e.value as Map).cast<String, dynamic>());
            }
          }
        } catch (_) {
          // A damaged file must not block the app; it is rewritten on the next save.
        }
        _memos = m;
      }();

  /// The memo of [path] (null if none or not loaded yet; call [load] first).
  static PhotoMemo? get(String path) => _memos?[_key(path)];

  static Future<void> put(String path, PhotoMemo? memo) async {
    await load();
    if (memo == null || memo.isEmpty) {
      _memos!.remove(_key(path));
    } else {
      _memos![_key(path)] = memo;
    }
    changed.value++;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), _save);
  }

  static Future<void> _save() async {
    final m = _memos;
    if (m == null) return;
    await _file.parent.create(recursive: true);
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(jsonEncode({for (final e in m.entries) e.key: e.value.toJson()}));
    await tmp.rename(_file.path);
  }

  /// Write pending changes now (e.g. before the app closes).
  static Future<void> flush() async {
    _saveTimer?.cancel();
    await _save();
  }
}

// ---------------------------------------------------------------------------
// Ranking (pure functions, unit-tested).

/// What search knows about one photo.
class SearchDoc {
  SearchDoc({required this.path, this.sim, this.ocr = '', this.memo});
  final String path;

  /// Image-text similarity from the local model (null if not indexed / no model).
  final double? sim;
  final String ocr;
  final PhotoMemo? memo;
}

class SearchHit {
  SearchHit(this.path, this.score, this.why);
  final String path;
  final double score;

  /// Why it matched, for the tile: '메모', '사진 속 글자', '파일 이름', '이미지'.
  final List<String> why;
}

const _stopwords = {
  '사진', '이미지', '그림', '사진들', '이미지들', '것', '거', '좀', '있는', '나온', '나오는', '찍은', '같은', '보이는',
  '관련', '관련된', '들어간', '있던', 'photo', 'photos', 'image', 'images', 'picture', 'pictures', 'pic', 'of', 'the', 'a', 'an',
  'with', 'in', 'on', 'and',
};

// Korean particles at the end of a word ("구름이", "건물에서"), longest first.
const _particles = ['에서는', '에서', '으로', '에게', '까지', '부터', '처럼', '이랑', '하고', '이', '가', '을', '를', '은', '는', '의', '에', '로', '와', '과', '도', '만', '랑'];

/// Search terms of a query: lower-cased words, particles and filler words removed.
List<String> queryTerms(String query) {
  final words = query.toLowerCase().split(RegExp(r'[\s,.;:!?/·()\[\]"“”‘’]+')).where((w) => w.isNotEmpty);
  final out = <String>[];
  for (var w in words) {
    if (_stopwords.contains(w)) continue;
    for (final pt in _particles) {
      if (w.length > pt.length + 1 && w.endsWith(pt)) {
        w = w.substring(0, w.length - pt.length);
        break;
      }
    }
    if (w.isNotEmpty && !_stopwords.contains(w) && !out.contains(w)) out.add(w);
  }
  return out;
}

String _compact(String s) => s.toLowerCase().replaceAll(RegExp(r'\s+'), '');

/// Rank [docs] for [query]: keyword matches in the memo / photo text / file name, plus
/// the local model's similarity measured against the rest of the folder (a photo has to
/// stand out from the others to count as a visual match). Returns matches only, best first.
List<SearchHit> rankPhotos(String query, List<SearchDoc> docs) {
  final terms = queryTerms(query);
  final sims = [for (final d in docs) if (d.sim != null) d.sim!];
  double mean = 0, sd = 0, top = -1;
  if (sims.isNotEmpty) {
    mean = sims.reduce((a, b) => a + b) / sims.length;
    sd = math.sqrt(sims.map((s) => (s - mean) * (s - mean)).reduce((a, b) => a + b) / sims.length);
    top = sims.reduce(math.max);
  }
  final hits = <SearchHit>[];
  for (final d in docs) {
    final why = <String>[];
    var kw = 0.0;
    if (terms.isNotEmpty) {
      final m = d.memo;
      final sources = <(String, String)>[
        if (m != null) ('메모', '${m.memo} ${m.tags.join(' ')} ${m.text}'),
        if (d.ocr.isNotEmpty) ('사진 속 글자', d.ocr),
        ('파일 이름', p.basenameWithoutExtension(d.path)),
      ];
      var matched = 0;
      for (final t in terms) {
        for (final (label, text) in sources) {
          if (text.toLowerCase().contains(t) || _compact(text).contains(t)) {
            matched++;
            if (!why.contains(label)) why.add(label);
            break;
          }
        }
      }
      kw = matched / terms.length;
    }
    // Visual match: clearly above the folder's typical similarity and near the best one.
    var visual = 0.0;
    final s = d.sim;
    if (s != null && sims.length >= 2) {
      final z = sd > 1e-6 ? (s - mean) / sd : 0.0;
      final small = sims.length < 8;
      final standsOut = small ? s >= top - 0.015 && s > mean : z >= 1.6 && s >= top - 0.08;
      if (standsOut) visual = small ? 0.6 : ((z - 1.0) / 2.5).clamp(0.3, 1.0);
    }
    if (visual > 0) why.add('이미지');
    final keep = kw >= 0.5 || visual > 0;
    if (keep) hits.add(SearchHit(d.path, kw + 0.8 * visual + (s ?? 0) * 0.01, why));
  }
  hits.sort((a, b) => b.score.compareTo(a.score));
  return hits;
}

// ---------------------------------------------------------------------------
// Engine glue.

/// Search [paths] for [query]: engine similarity + OCR, memos from [MemoStore].
Future<List<SearchHit>> searchPhotos(String query, List<String> paths) async {
  await MemoStore.load();
  final rows = await engineSearchQuery(query, paths, SearchStore.indexDir);
  final docs = [
    for (final r in rows)
      SearchDoc(
        path: r['path'] as String,
        sim: (r['sim'] as num?)?.toDouble(),
        ocr: r['ocr'] as String? ?? '',
        memo: MemoStore.get(r['path'] as String),
      ),
  ];
  return rankPhotos(query, docs);
}

/// Index [paths] for search in small batches; [onProgress] gets (done, total).
/// Stops early when [cancelled] returns true. Returns the paths that failed.
Future<List<String>> indexPhotos(List<String> paths, void Function(int done, int total) onProgress, bool Function() cancelled) async {
  final errors = <String>[];
  const batch = 8;
  for (var i = 0; i < paths.length; i += batch) {
    if (cancelled()) break;
    onProgress(i, paths.length);
    final r = await engineSearchIndex(paths.sublist(i, math.min(i + batch, paths.length)), SearchStore.indexDir);
    errors.addAll((r['errors'] as List? ?? const []).map((e) => e.toString()));
  }
  if (!cancelled()) onProgress(paths.length, paths.length);
  return errors;
}

// ---------------------------------------------------------------------------
// AI memos (the VLM part): one look per photo, saved for good.

const memoPrompt = '''You write search notes for a photographer's photo library. You get
small numbered photos. For each photo, describe what a person would type to find it later.
Reply with JSON only:
{"items": [{"i": 0, "memo": "...", "tags": ["..."], "text": "..."}]}
- memo: Korean, 1-2 short sentences. Main subject, place or setting, notable objects or
  buildings (name them if recognizable), people (count, no identities), time of day or
  weather, composition (close-up, wide shot, from below, symmetric, etc.). If it is a
  screenshot, slide, document or UI, say what it is about.
- tags: 8-15 search keywords, mostly Korean plus a few English ones (e.g. "구름", "하늘",
  "cloud"). Include colors, mood, objects, and the kind of image (풍경, 인물, 음식, 스크린샷...).
- text: the readable text in the photo exactly as written (signs, titles, slides), joined
  with " / ". Empty string if there is none.
- Never guess who a person is. Never invent text that is not visible.''';

/// Photos that still have no memo (user-written memos are never replaced).
List<String> photosWithoutMemo(List<String> paths) => [for (final path in paths) if (MemoStore.get(path) == null) path];

/// Ask the AI for memos of [paths] (batches of 6 small photos per request) and save them.
/// Returns how many memos were written. Rate limits (HTTP 429) are waited out.
Future<int> writeMemos(
  AiSettings settings,
  List<String> paths, {
  required void Function(int done, int total) onProgress,
  required bool Function() cancelled,
}) async {
  await MemoStore.load();
  const batch = 6;
  var written = 0;
  for (var i = 0; i < paths.length; i += batch) {
    if (cancelled()) break;
    onProgress(i, paths.length);
    final part = paths.sublist(i, math.min(i + batch, paths.length));
    final imgs = [for (final path in part) await enginePhotoThumb(path, 640)];
    final prompt = 'Photos: ${part.length} (indices 0-${part.length - 1}, in the order of the images).';
    Map<String, dynamic>? j;
    for (var attempt = 0; j == null; attempt++) {
      try {
        j = await AiService(settings).askJson(memoPrompt, prompt, imgs);
      } on AiException catch (e) {
        final limited = e.toString().contains('(429)') || e.toString().contains('(503)');
        if (!limited || attempt >= 3 || cancelled()) rethrow;
        await Future<void>.delayed(Duration(seconds: 20 * (attempt + 1)));
      }
    }
    for (final it in (j['items'] as List? ?? const []).whereType<Map>()) {
      final k = (it['i'] as num?)?.toInt() ?? -1;
      if (k < 0 || k >= part.length) continue;
      final existing = MemoStore.get(part[k]);
      if (existing != null && existing.by == 'user') continue;
      final memo = PhotoMemo(
        memo: it['memo']?.toString().trim() ?? '',
        tags: [for (final t in (it['tags'] as List? ?? const [])) if (t.toString().trim().isNotEmpty) t.toString().trim()],
        text: it['text']?.toString().trim() ?? '',
      );
      if (memo.isEmpty) continue;
      await MemoStore.put(part[k], memo);
      written++;
    }
  }
  if (!cancelled()) onProgress(paths.length, paths.length);
  await MemoStore.flush();
  return written;
}
