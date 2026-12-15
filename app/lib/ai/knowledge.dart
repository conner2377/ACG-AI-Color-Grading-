// Color-grading knowledge base (local RAG) as technique cards.
//
// A curated, sourced library of well-known grading techniques, written as cards in the
// editor's own recipe language (assets/knowledge/technique_cards.json), is searched with
// the user's request and the engine's photo analysis, and the few cards that fit are put
// into the AI prompt. The AI still decides every value for the photo in front of it: a
// card's moves are recipe keys with a min..max range and a reason, never presets to copy.
// Skin cards also carry hard limits that are enforced on the AI's answer
// ([KbRetrieval.enforce]). Everything is offline: keyword + metadata retrieval over ~30
// cards needs no embeddings or vector database.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart' show rootBundle;

/// HSL band names in recipe order.
const hslBands = ['red', 'orange', 'yellow', 'green', 'aqua', 'blue', 'purple', 'magenta'];

/// What [KbRetrieval.enforce] needs from an AI variation (implemented by AiVariation).
abstract class AiVariationLike {
  Map<String, dynamic> get absolute;
  AiVariationLike withAbsolute(Map<String, dynamic> absolute);
}

class KbSource {
  KbSource(this.title, this.url, this.type);
  final String title;
  final String url;
  final String type;
}

/// One move of a card, in recipe language. [key] forms:
/// - scalar recipe key (`highlights`): delta on the baseline
/// - `hsl.<band>.<hue|sat|lum>`, `grade_<zone>.<hue|sat>`: absolute values
/// - `curve.y@<x>`: output y of the tone curve at input x
/// - `monochrome`: [value]
/// - `channel_mixer`: blend factor min..max from identity toward [toward]
class KbMove {
  KbMove(this.key, {this.min, this.max, this.value, this.toward, this.why = ''});
  final String key;
  final double? min;
  final double? max;
  final Object? value;
  final List<List<double>>? toward;
  final String why;

  factory KbMove.fromJson(Map j) {
    double? n(dynamic v) => v is num ? v.toDouble() : null;
    final t = j['toward'];
    return KbMove(
      j['key'] as String,
      min: n(j['min']),
      max: n(j['max']),
      value: j['value'],
      toward: t is List ? [for (final r in t) [for (final v in r as List) (v as num).toDouble()]] : null,
      why: j['why']?.toString() ?? '',
    );
  }

  static String _f(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toString();

  String toPrompt() {
    final w = why.isEmpty ? '' : ' — $why';
    if (key == 'channel_mixer') {
      return 'channel_mixer = identity + t*(${jsonEncode(toward)} - identity), t ${_f(min ?? 0)}..${_f(max ?? 1)}$w';
    }
    if (value != null) return '$key = $value$w';
    return '$key: ${_f(min ?? 0)}..${_f(max ?? 0)}${key.contains('.') ? '' : ' (delta)'}$w';
  }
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
    this.moves = const [],
    this.limits = const [],
    this.notes = const [],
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
  final List<KbMove> moves;

  /// Hard ranges (skin cards) enforced on the AI's answer when the card applies.
  final List<KbMove> limits;
  final List<String> notes;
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
      moves: [for (final m in (j['moves'] as List? ?? const []).whereType<Map>()) KbMove.fromJson(m)],
      limits: [for (final m in (j['limits'] as List? ?? const []).whereType<Map>()) KbMove.fromJson(m)],
      notes: strs(j['notes']),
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
    if (moves.isNotEmpty) {
      b.writeln('Moves (recipe keys; pick values inside each range for THIS photo, skip what it does not need):');
      for (final m in moves) {
        b.writeln('  * ${m.toPrompt()}');
      }
    }
    if (limits.isNotEmpty) {
      b.writeln('Hard limits (enforced by the editor): ${limits.map((m) => m.toPrompt()).join('; ')}');
    }
    for (final n in notes) {
      b.writeln('Note: $n');
    }
    if (avoid.isNotEmpty) b.writeln('Avoid: ${avoid.join('; ')}');
    if (sources.isNotEmpty) b.writeln('Sources: ${sources.map((s) => s.title).join(' | ')}');
    return b.toString();
  }
}

class KbRetrieval {
  KbRetrieval(this.entries, this.skinDepth, {this.skinInPhoto = false, this.skinRequested = false});
  final List<KbEntry> entries;
  final String skinDepth;

  /// The photo has people, so skin-card limits are enforced.
  final bool skinInPhoto;

  /// The user asked to change skin itself ("피부 더 밝게"): limits are loosened 2x.
  final bool skinRequested;

  /// Clamp the AI's HSL / grading values into the active skin cards' limits. Returns the
  /// variation unchanged when the photo has no people or nothing is out of range.
  T enforce<T extends AiVariationLike>(T v) {
    if (!skinInPhoto) return v;
    final limits = [for (final e in entries) ...e.limits];
    if (limits.isEmpty) return v;
    final abs = <String, dynamic>{...v.absolute};
    final widen = skinRequested ? 2.0 : 1.0;
    var changed = false;
    for (final l in limits) {
      final lo = l.min == null ? double.negativeInfinity : (l.min! < 0 ? l.min! * widen : l.min!);
      final hi = l.max == null ? double.infinity : (l.max! > 0 ? l.max! * widen : l.max!);
      final parts = l.key.split('.');
      if (parts.length == 3 && parts[0] == 'hsl') {
        final band = hslBands.indexOf(parts[1]);
        final list = abs['hsl'];
        if (band < 0 || list is! List || band >= list.length || list[band] is! Map) continue;
        final b = Map<String, dynamic>.from(list[band] as Map);
        final cur = b[parts[2]];
        if (cur is num && (cur < lo || cur > hi)) {
          b[parts[2]] = cur.toDouble().clamp(lo, hi);
          abs['hsl'] = [...list]..[band] = b;
          changed = true;
        }
      } else if (parts.length == 2 && parts[0].startsWith('grade_')) {
        final g = abs[parts[0]];
        if (g is! Map) continue;
        final cur = g[parts[1]];
        if (cur is num && (cur < lo || cur > hi)) {
          abs[parts[0]] = {...g, parts[1]: cur.toDouble().clamp(lo, hi)};
          changed = true;
        }
      }
    }
    return changed ? v.withAbsolute(abs) as T : v;
  }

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

  static const assetPath = 'assets/knowledge/technique_cards.json';
  static KnowledgeBase? _cached;

  factory KnowledgeBase.fromJsonString(String s) {
    final j = jsonDecode(s) as Map<String, dynamic>;
    return KnowledgeBase([
      for (final e in (j['cards'] as List).whereType<Map>()) KbEntry.fromJson(e.cast<String, dynamic>()),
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
    final skin = stats['skin_fraction'] is num && (stats['skin_fraction'] as num) >= 0.01;
    return KbRetrieval(out, stats['skin_depth']?.toString() ?? 'none',
        skinInPhoto: skin, skinRequested: RegExp(r'피부|얼굴|skin|face').hasMatch(query));
  }
}
