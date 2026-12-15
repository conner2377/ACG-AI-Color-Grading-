// 폴더 나누기: sort the scanned photos into folders inside the app first (by color, date,
// place, brightness, or by asking the AI in words), adjust them like a gallery (rename
// folders, move photos between them), and only then apply it to real folders on disk.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/ai_service.dart';
import '../engine/engine.dart';
import 'widgets.dart';

/// Photo facts the sorting uses (from the engine's measurements).
class SortPhoto {
  SortPhoto(this.path, this.display, this.time, this.color, this.gps);
  final String path;
  final String display; // file to show (preview for RAW/TIFF)
  final double time; // seconds since 1970
  final List<double> color; // mean sRGB 0..1
  final List<double>? gps;

  factory SortPhoto.fromMetrics(Map<String, dynamic> m) => SortPhoto(
        m['path'] as String,
        (m['preview'] as String?)?.isNotEmpty == true ? m['preview'] as String : m['path'] as String,
        (m['time'] as num?)?.toDouble() ?? 0,
        [for (final v in (m['color'] as List? ?? const [0.5, 0.5, 0.5])) (v as num).toDouble()],
        (m['gps'] as List?)?.map((v) => (v as num).toDouble()).toList(),
      );

  double get brightness => 0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2];
}

/// Folders (name → photo paths), in display order.
typedef Folders = List<(String, List<String>)>;

Folders _bucket(List<SortPhoto> photos, String Function(SortPhoto) key, {List<String>? order}) {
  final m = <String, List<String>>{};
  for (final ph in photos) {
    (m[key(ph)] ??= []).add(ph.path);
  }
  final keys = m.keys.toList()..sort((a, b) => order == null ? a.compareTo(b) : order.indexOf(a).compareTo(order.indexOf(b)));
  return [for (final k in keys) (k, m[k]!)];
}

const _colorOrder = ['빨강', '주황', '노랑', '초록', '청록', '파랑', '보라', '분홍', '흑백·무채색', '어두운 사진'];

String colorName(List<double> c) {
  final mx = c.reduce(math.max), mn = c.reduce(math.min);
  if (mx < 0.12) return '어두운 사진';
  if (mx - mn < 0.06) return '흑백·무채색';
  final d = mx - mn;
  double h;
  if (mx == c[0]) {
    h = 60 * (((c[1] - c[2]) / d) % 6);
  } else if (mx == c[1]) {
    h = 60 * ((c[2] - c[0]) / d + 2);
  } else {
    h = 60 * ((c[0] - c[1]) / d + 4);
  }
  if (h < 0) h += 360;
  if (h < 15 || h >= 345) return '빨강';
  if (h < 40) return '주황';
  if (h < 70) return '노랑';
  if (h < 160) return '초록';
  if (h < 200) return '청록';
  if (h < 255) return '파랑';
  if (h < 290) return '보라';
  return '분홍';
}

Folders sortByColor(List<SortPhoto> ps) => _bucket(ps, (x) => colorName(x.color), order: _colorOrder);

Folders sortByDate(List<SortPhoto> ps) => _bucket(ps, (x) {
      if (x.time <= 0) return '날짜 모름';
      final d = DateTime.fromMillisecondsSinceEpoch((x.time * 1000).round(), isUtc: true);
      return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    });

/// Places: photos within about 3 km of each other share a folder.
Folders sortByPlace(List<SortPhoto> ps) {
  final centers = <List<double>>[];
  String key(SortPhoto x) {
    final g = x.gps;
    if (g == null) return '위치 정보 없음';
    for (var i = 0; i < centers.length; i++) {
      final c = centers[i];
      final dy = (g[0] - c[0]) * 111.0, dx = (g[1] - c[1]) * 111.0 * math.cos(c[0] * math.pi / 180);
      if (dx * dx + dy * dy < 9) return '장소 ${i + 1} (${c[0].toStringAsFixed(3)}, ${c[1].toStringAsFixed(3)})';
    }
    centers.add(g);
    return '장소 ${centers.length} (${g[0].toStringAsFixed(3)}, ${g[1].toStringAsFixed(3)})';
  }

  return _bucket(ps, key);
}

Folders sortByBrightness(List<SortPhoto> ps) => _bucket(
    ps, (x) => x.brightness < 0.25 ? '어두운 사진' : x.brightness > 0.55 ? '밝은 사진' : '보통 밝기',
    order: const ['어두운 사진', '보통 밝기', '밝은 사진']);

const _sortPrompt = '''You sort photos into folders for a photographer. You get small numbered
photos and the user's request in Korean (e.g. sort by color, by subject, by mood).
Reply with JSON only: {"folders": [{"name": "짧은 한국어 폴더 이름", "items": [0, 3, 5]}]}
- Every photo index goes into exactly one folder. Use 2-12 folders.
- Folder names: short, clear Korean, usable as file names (no / \\ : * ? " < > |).
- If folders already exist (listed in the request), reuse those names when they fit.''';

/// Ask the AI to sort [photos] by [request]; batches of 30 keep requests small.
Future<Folders> sortByAi(AiSettings settings, String request, List<SortPhoto> photos, void Function(String) progress) async {
  final out = <String, List<String>>{};
  const batch = 30;
  for (var i = 0; i < photos.length; i += batch) {
    final part = photos.sublist(i, math.min(i + batch, photos.length));
    progress('AI가 사진을 보는 중… $i/${photos.length}');
    final imgs = [for (final ph in part) await enginePhotoThumb(ph.path, 192)];
    final prompt = 'Request: $request\nPhotos: ${part.length} (indices 0-${part.length - 1}, in the order of the images)\n'
        '${out.isEmpty ? '' : 'Existing folders: ${out.keys.join(', ')}\n'}';
    final j = await AiService(settings).askJson(_sortPrompt, prompt, imgs);
    final seen = <int>{};
    for (final f in (j['folders'] as List? ?? const []).whereType<Map>()) {
      final name = _safeName(f['name']?.toString() ?? '');
      for (final ix in (f['items'] as List? ?? const []).whereType<num>()) {
        final k = ix.toInt();
        if (k >= 0 && k < part.length && seen.add(k)) (out[name] ??= []).add(part[k].path);
      }
    }
    for (var k = 0; k < part.length; k++) {
      if (!seen.contains(k)) (out['기타'] ??= []).add(part[k].path);
    }
  }
  return [for (final e in out.entries) (e.key, e.value)];
}

String _safeName(String s) {
  final t = s.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ').trim();
  return t.isEmpty ? '폴더' : (t.length > 40 ? t.substring(0, 40) : t);
}

/// A saved way of sorting ("피사체별"): the request is re-run on any folder.
class SavedSort {
  SavedSort(this.title, this.request);
  final String title;
  final String request;
  static const _key = 'organizer.savedSorts';

  static Future<List<SavedSort>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return [];
    return [for (final m in (jsonDecode(raw) as List).whereType<Map>()) SavedSort(m['title'] as String, m['request'] as String)];
  }

  static Future<void> store(List<SavedSort> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode([for (final s in list) {'title': s.title, 'request': s.request}]));
  }
}

class SortView extends StatefulWidget {
  const SortView({super.key, required this.photos, required this.source, required this.onApplied});
  final List<SortPhoto> photos;
  final String source;
  final VoidCallback onApplied;
  @override
  State<SortView> createState() => _SortViewState();
}

class _SortViewState extends State<SortView> {
  String tab = '색별';
  Folders folders = [];
  List<SavedSort> saved = [];
  final _ask = TextEditingController();
  String? busy;
  String? lastRequest;

  /// Results per tab, so switching back keeps the user's adjustments.
  final _cache = <String, Folders>{};

  late final Map<String, Folders Function(List<SortPhoto>)> _basic = {
    '색별': sortByColor,
    '날짜별': sortByDate,
    '장소별': sortByPlace,
    '밝기별': sortByBrightness,
  };

  Map<String, SortPhoto> get _byPath => {for (final ph in widget.photos) ph.path: ph};

  @override
  void initState() {
    super.initState();
    _select('색별');
    SavedSort.load().then((s) => mounted ? setState(() => saved = s) : null);
  }

  @override
  void didUpdateWidget(SortView old) {
    super.didUpdateWidget(old);
    if (old.photos != widget.photos) {
      _cache.clear();
      _select(tab);
    }
  }

  @override
  void dispose() {
    _ask.dispose();
    super.dispose();
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  Future<void> _select(String t) async {
    final cached = _cache[t];
    if (cached != null) {
      setState(() {
        tab = t;
        folders = cached;
      });
      return;
    }
    final basic = _basic[t];
    if (basic != null) {
      setState(() {
        tab = t;
        folders = _cache[t] = basic(widget.photos);
      });
      return;
    }
    final s = saved.where((x) => x.title == t).firstOrNull;
    if (s != null) await _runAi(s.request, title: t);
  }

  Future<void> _runAi(String request, {String? title}) async {
    if (request.trim().isEmpty || busy != null) return;
    final settings = await AiSettings.load();
    if (settings.apiKey.isEmpty) {
      _snack('AI 키가 없어요. 보정 화면의 AI 설정에서 먼저 넣어 주세요.');
      return;
    }
    setState(() => busy = 'AI가 사진을 보는 중…');
    try {
      final f = await sortByAi(settings, request, widget.photos, (m) => mounted ? setState(() => busy = m) : null);
      final t = title ?? 'AI: ${request.length > 14 ? '${request.substring(0, 14)}…' : request}';
      setState(() {
        tab = t;
        folders = _cache[t] = f;
        lastRequest = request;
      });
    } catch (e) {
      _snack('AI로 나누지 못했어요: $e');
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  Future<void> _saveTab() async {
    final req = lastRequest;
    if (req == null) return;
    final name = await _textDialog('탭 이름', req.length > 10 ? req.substring(0, 10) : req);
    if (name == null || name.isEmpty) return;
    final list = [...saved.where((s) => s.title != name), SavedSort(name, req)];
    await SavedSort.store(list);
    setState(() {
      saved = list;
      _cache[name] = folders;
      tab = name;
    });
  }

  Future<void> _deleteTab(String title) async {
    final list = saved.where((s) => s.title != title).toList();
    await SavedSort.store(list);
    setState(() => saved = list);
    if (tab == title) _select('색별');
  }

  Future<String?> _textDialog(String title, String initial) {
    final t = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(controller: t, autofocus: true, onSubmitted: (v) => Navigator.pop(ctx, v.trim())),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(ctx, t.text.trim()), child: const Text('확인')),
        ],
      ),
    );
  }

  void _edit(void Function(Folders f) change) {
    final f = [for (final (n, ps) in folders) (n, [...ps])];
    change(f);
    f.removeWhere((x) => x.$2.isEmpty);
    setState(() => folders = _cache[tab] = f);
  }

  Future<void> _rename(int i) async {
    final name = await _textDialog('폴더 이름', folders[i].$1);
    if (name == null || name.isEmpty) return;
    _edit((f) {
      final other = f.indexWhere((x) => x.$1 == _safeName(name));
      if (other >= 0 && other != i) {
        f[other].$2.addAll(f[i].$2);
        f[i].$2.clear();
      } else {
        f[i] = (_safeName(name), f[i].$2);
      }
    });
  }

  Future<void> _move(String path, Offset at) async {
    final names = [for (final (n, _) in folders) n];
    final pick = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        for (final n in names) PopupMenuItem(value: n, child: Text('→ $n')),
        const PopupMenuItem(value: '\u0000new', child: Text('새 폴더로…')),
      ],
    );
    if (pick == null) return;
    var target = pick;
    if (pick == '\u0000new') {
      final n = await _textDialog('새 폴더 이름', '');
      if (n == null || n.isEmpty) return;
      target = _safeName(n);
    }
    _edit((f) {
      for (final (_, ps) in f) {
        ps.remove(path);
      }
      final i = f.indexWhere((x) => x.$1 == target);
      if (i >= 0) {
        f[i].$2.add(path);
      } else {
        f.add((target, [path]));
      }
    });
  }

  Future<void> _apply() async {
    final choice = await showDialog<(String, bool)>(
      context: context,
      builder: (_) => _ApplyDialog(source: widget.source, count: folders.length),
    );
    if (choice == null) return;
    final (parent, move) = choice;
    var done = 0, failed = 0;
    final total = folders.fold<int>(0, (n, f) => n + f.$2.length);
    for (final (name, paths) in folders) {
      final dir = Directory(p.join(parent, name))..createSync(recursive: true);
      for (final src in paths) {
        setState(() => busy = '${move ? '옮기는' : '복사하는'} 중… $done/$total');
        var dest = p.join(dir.path, p.basename(src));
        for (var i = 2; File(dest).existsSync(); i++) {
          dest = p.join(dir.path, '${p.basenameWithoutExtension(src)}_$i${p.extension(src)}');
        }
        try {
          if (move) {
            try {
              await File(src).rename(dest);
            } on FileSystemException {
              await File(src).copy(dest);
              await File(src).delete();
            }
          } else {
            await File(src).copy(dest);
          }
        } catch (_) {
          failed++;
        }
        done++;
      }
    }
    if (!mounted) return;
    setState(() => busy = null);
    _snack('${folders.length}개 폴더로 ${done - failed}장을 정리했어요: $parent${failed == 0 ? '' : ' (실패 $failed장)'}');
    if (move) widget.onApplied();
  }

  @override
  Widget build(BuildContext context) {
    final byPath = _byPath;
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: Wrap(spacing: 6, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          for (final t in _basic.keys) ChoiceChip(label: Text(t), selected: tab == t, onSelected: busy == null ? (_) => _select(t) : null),
          for (final s in saved)
            InputChip(
              label: Text(s.title),
              selected: tab == s.title,
              onSelected: busy == null ? (_) => _select(s.title) : null,
              onDeleted: () => _deleteTab(s.title),
              deleteButtonTooltipMessage: '탭 지우기',
            ),
          if (tab.startsWith('AI: ') && lastRequest != null)
            ActionChip(avatar: const Icon(Icons.bookmark_add_outlined, size: 16), label: const Text('이 방식 탭으로 저장'), onPressed: _saveTab),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        child: Row(children: [
          Expanded(
            child: TextField(
              controller: _ask,
              enabled: busy == null,
              decoration: const InputDecoration(isDense: true, hintText: 'AI에게 부탁: "피사체별로 나눠줘", "분위기별로", "인물·풍경·음식으로"'),
              onSubmitted: (v) => _runAi(v),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(onPressed: busy == null ? () => _runAi(_ask.text) : null, icon: const Icon(Icons.auto_awesome, size: 16), label: oneLine('AI로 나누기')),
        ]),
      ),
      if (busy != null) Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(busy!, style: const TextStyle(color: textDim, fontSize: 12))),
      Expanded(
        child: ListView(padding: const EdgeInsets.fromLTRB(12, 0, 12, 16), children: [
          for (var i = 0; i < folders.length; i++) ...[
            Row(children: [
              const Icon(Icons.folder_outlined, size: 18, color: accent),
              const SizedBox(width: 6),
              Flexible(child: Text(folders[i].$1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700))),
              Text('  ${folders[i].$2.length}장', style: const TextStyle(color: textDim, fontSize: 12)),
              IconButton(tooltip: '이름 바꾸기', onPressed: () => _rename(i), icon: const Icon(Icons.edit_outlined, size: 16, color: textDim)),
            ]),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final path in folders[i].$2)
                Tooltip(
                  message: '${p.basename(path)}\n오른쪽 클릭(길게 누르기): 다른 폴더로',
                  child: GestureDetector(
                    onSecondaryTapDown: (d) => _move(path, d.globalPosition),
                    onLongPressStart: (d) => _move(path, d.globalPosition),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(
                        File(byPath[path]?.display ?? path),
                        width: 120,
                        height: 90,
                        fit: BoxFit.cover,
                        cacheWidth: 240,
                        errorBuilder: (_, _, _) => Container(width: 120, height: 90, color: cardColor, child: const Icon(Icons.image_outlined, color: textDim)),
                      ),
                    ),
                  ),
                ),
            ]),
            const SizedBox(height: 14),
          ],
        ]),
      ),
      Container(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        color: surfaceColor,
        child: Row(children: [
          Expanded(
            child: Text('앱 안에서 먼저 나눠 본 거예요. 폴더 이름을 바꾸거나 사진을 옮긴 뒤 적용하세요.',
                style: const TextStyle(color: textDim, fontSize: 12)),
          ),
          const SizedBox(width: 12),
          GradientButton(label: '실제 폴더에 적용', icon: Icons.drive_file_move_outline, onPressed: busy == null && folders.isNotEmpty ? _apply : null),
        ]),
      ),
    ]);
  }
}

class _ApplyDialog extends StatefulWidget {
  const _ApplyDialog({required this.source, required this.count});
  final String source;
  final int count;
  @override
  State<_ApplyDialog> createState() => _ApplyDialogState();
}

class _ApplyDialogState extends State<_ApplyDialog> {
  late String parent = widget.source;
  bool move = false;
  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text('${widget.count}개 폴더 만들기'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('만들 위치', style: TextStyle(color: textDim, fontSize: 12)),
          Row(children: [
            Expanded(child: Text(parent, overflow: TextOverflow.ellipsis)),
            TextButton(
              onPressed: () async {
                final d = await getDirectoryPath(initialDirectory: parent);
                if (d != null) setState(() => parent = d);
              },
              child: const Text('바꾸기'),
            ),
          ]),
          const SizedBox(height: 8),
          RadioGroup<bool>(
            groupValue: move,
            onChanged: (v) => setState(() => move = v ?? false),
            child: const Column(children: [
              RadioListTile(value: false, title: Text('복사 (원본은 그대로)')),
              RadioListTile(value: true, title: Text('옮기기')),
            ]),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(context, (parent, move)), child: const Text('적용')),
        ],
      );
}
