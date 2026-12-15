// Color-grading knowledge base (local RAG).
//
// A curated, sourced library of well-known grading techniques (assets/knowledge/
// grading_kb.json) is searched with the user's request and the engine's photo analysis,
// and the few entries that fit are put into the AI prompt. The AI still decides every
// value for the photo in front of it: entries are principles and value ranges with their
// sources, never presets to copy. Everything is offline: keyword + metadata retrieval over
// ~30 entries needs no embeddings or vector database.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart' show rootBundle;

class KbSource {
  KbSource(this.title, this.url, this.type);
  final String title;
  final String url;
  final String type;
}

class KbEntry {
  KbEntry({
    required this.id,
    required this.kind,
    required this.titleKo,
    required this.credibility,
    this.always = false,
    this.when = const {},
    this.triggers = const [],
    this.principles = const [],
    this.controls = const [],
    this.avoid = const [],
    this.sources = const [],
  });

  final String id;

  /// core | skin | correction | scene | style
  final String kind;
  final String titleKo;

  /// A (technical data / textbooks / standards), B (official docs, established
  /// publications), C (popular community practice).
  final String credibility;
  final bool always;
  final Map<String, dynamic> when;
  final List<String> triggers;
  final List<String> principles;
  final List<String> controls;
  final List<String> avoid;
  final List<KbSource> sources;

  factory KbEntry.fromJson(Map<String, dynamic> j) {
    List<String> strs(dynamic v) => v is List ? v.map((e) => e.toString()).toList() : const [];
    return KbEntry(
      id: j['id'] as String,
      kind: j['kind'] as String? ?? 'style',
      titleKo: j['title_ko'] as String? ?? j['id'] as String,
      credibility: j['credibility'] as String? ?? 'C',
      always: j['always'] == true,
      when: (j['when'] as Map?)?.cast<String, dynamic>() ?? const {},
      triggers: strs(j['triggers']).map((t) => t.toLowerCase()).toList(),
      principles: strs(j['principles']),
      controls: strs(j['controls']),
      avoid: strs(j['avoid']),
      sources: [
        for (final s in (j['sources'] as List? ?? const []).whereType<Map>())
          KbSource(s['title']?.toString() ?? '', s['url']?.toString() ?? '', s['type']?.toString() ?? ''),
      ],
    );
  }

  /// Whether the photo statistics satisfy every condition in [when]. Entries without
  /// conditions never match on statistics alone.
  bool matchesStats(Map<String, dynamic> stats) {
    if (when.isEmpty) return false;
    double n(String k) => (stats[k] is num) ? (stats[k] as num).toDouble() : 0;
    for (final e in when.entries) {
      final v = e.value;
      final ok = switch (e.key) {
        'skin_min' => n('skin_fraction') >= (v as num),
        'skin_depth' => (v as List).contains(stats['skin_depth']),
        'clipped_min' => n('clipped') >= (v as num),
        'p50_max' => n('p50') <= (v as num),
        'range_max' => (n('p95') - n('p05')) <= (v as num),
        'cast_abs_min' => math.sqrt(n('cast_a') * n('cast_a') + n('cast_b') * n('cast_b')) >= (v as num),
        'scene' => (v as List).contains(stats['scene']),
        'scene_not' => !(v as List).contains(stats['scene']),
        _ => false,
      };
      if (!ok) return false;
    }
    return true;
  }

  /// Number of trigger words found in the (lowercased, space-padded) query.
  int hits(String query) => triggers.where((t) => t.isNotEmpty && query.contains(t)).length;

  String toPrompt() {
    final b = StringBuffer('### $titleKo [$id] (credibility $credibility)\n');
    for (final p in principles) {
      b.writeln('- $p');
    }
    if (controls.isNotEmpty) {
      b.writeln('Typical moves in this editor (ranges to choose from for THIS photo, not fixed values):');
      for (final c in controls) {
        b.writeln('  * $c');
      }
    }
    if (avoid.isNotEmpty) b.writeln('Avoid: ${avoid.join('; ')}');
    if (sources.isNotEmpty) b.writeln('Sources: ${sources.map((s) => s.title).join(' | ')}');
    return b.toString();
  }
}

class KbRetrieval {
  KbRetrieval(this.entries, this.skinDepth);
  final List<KbEntry> entries;
  final String skinDepth;

  bool get isEmpty => entries.isEmpty;

  /// Short Korean list for the UI ("참고한 보정 지식").
  List<String> get titles => [for (final e in entries) e.titleKo];

  String toPrompt() {
    if (entries.isEmpty) return '';
    final b = StringBuffer()
      ..writeln('<knowledge>')
      ..writeln('Verified color-grading knowledge retrieved for this photo and request, from the '
          "app's curated library (each entry lists its sources and credibility: A = technical data / "
          'textbooks, B = official docs / established publications, C = popular practice). Use it as '
          'the professional basis for YOUR values: pick the amount inside each range from this '
          "photo's statistics and what you see, combine entries only where they agree, prefer higher "
          'credibility when they conflict, and keep skin rules above style rules. Do not copy numbers '
          'blindly and do not mention entry ids in your answer.');
    if (skinDepth != 'none' && skinDepth.isNotEmpty) {
      b.writeln('Detected skin in this photo appears "$skinDepth" (apparent lightness under this '
          "light). Keep the person's own skin lightness and hue; never move it toward a different tone.");
    }
    for (final e in entries) {
      b.writeln(e.toPrompt());
    }
    b.writeln('</knowledge>');
    return b.toString();
  }
}

class KnowledgeBase {
  KnowledgeBase(this.entries);
  final List<KbEntry> entries;

  static const assetPath = 'assets/knowledge/grading_kb.json';
  static KnowledgeBase? _cached;

  factory KnowledgeBase.fromJsonString(String s) {
    final j = jsonDecode(s) as Map<String, dynamic>;
    return KnowledgeBase([
      for (final e in (j['entries'] as List).whereType<Map>()) KbEntry.fromJson(e.cast<String, dynamic>()),
    ]);
  }

  /// Load the bundled library once. Returns an empty base if the asset is missing, so the
  /// AI keeps working without it.
  static Future<KnowledgeBase> load() async {
    if (_cached != null) return _cached!;
    try {
      _cached = KnowledgeBase.fromJsonString(await rootBundle.loadString(assetPath));
    } catch (_) {
      _cached = KnowledgeBase(const []);
    }
    return _cached!;
  }

  static const _kindWeight = {'skin': 4.0, 'correction': 2.5, 'scene': 1.5, 'style': 1.0, 'core': 0.0};
  static const _kindCap = {'skin': 3, 'correction': 2, 'scene': 2, 'style': 3};

  /// Pick the entries that fit the request and the photo.
  ///
  /// An entry qualifies when its statistic conditions hold for this photo, when the request
  /// names it (Korean or English trigger words), or when it is a core entry. Styles come
  /// ONLY from the request (or a guide), so an empty request gets a clean correction, not a
  /// random look. Skin entries rank first, and the result is kept under [maxChars].
  KbRetrieval retrieve({
    required String request,
    required Map<String, dynamic> stats,
    int maxChars = 9000,
  }) {
    final query = ' ${request.toLowerCase().replaceAll(RegExp(r'\s+'), ' ')} ';
    final scored = <(KbEntry, double)>[];
    for (final e in entries) {
      if (e.always) continue;
      final statMatch = e.matchesStats(stats);
      final h = e.hits(query);
      final eligible = statMatch || h > 0;
      if (!eligible) continue;
      final score = (statMatch ? _kindWeight[e.kind] ?? 1.0 : 0.0) + 3.0 * math.min(h, 3);
      scored.add((e, score));
    }
    scored.sort((a, b) {
      final ka = a.$1.kind == 'skin' ? 0 : 1, kb = b.$1.kind == 'skin' ? 0 : 1;
      return ka != kb ? ka - kb : b.$2.compareTo(a.$2);
    });

    final out = <KbEntry>[...entries.where((e) => e.always)];
    var chars = out.fold<int>(0, (s, e) => s + e.toPrompt().length);
    final perKind = <String, int>{};
    for (final (e, _) in scored) {
      final cap = _kindCap[e.kind] ?? 2;
      if ((perKind[e.kind] ?? 0) >= cap) continue;
      final len = e.toPrompt().length;
      if (chars + len > maxChars) continue;
      out.add(e);
      chars += len;
      perKind[e.kind] = (perKind[e.kind] ?? 0) + 1;
    }
    return KbRetrieval(out, stats['skin_depth']?.toString() ?? 'none');
  }
}
