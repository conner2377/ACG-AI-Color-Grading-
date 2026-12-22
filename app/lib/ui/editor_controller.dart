import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/ai_service.dart';
import '../ai/knowledge.dart';
import '../engine/engine.dart';
import '../engine/models.dart';
import '../engine/recipe.dart';
import 'coach.dart';
import 'export_options.dart';
import 'work_store.dart';

Future<ui.Image> frameToImage(Frame f) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(f.rgba, f.width, f.height, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

class PhotoThumb {
  PhotoThumb(this.recipe, this.image);
  final Map<String, dynamic> recipe;
  final ui.Image? image;
  String get name => (recipe['name'] as String?)?.isNotEmpty == true ? recipe['name'] as String : '이름 없음';
}

/// Editing state: the open photo, the current recipe, undo history and renders.
class EditorController extends ChangeNotifier {
  EngineSession? session;
  String? path;
  Map<String, dynamic> recipe = emptyRecipe();
  ui.Image? preview;
  ui.Image? original;
  bool showOriginal = false;
  String? busy;
  String? error;

  final List<String> _history = [];
  int _hIndex = -1;

  bool _rendering = false;
  bool _dirty = false;

  // Template "amount" blending.
  Map<String, dynamic>? _blendFrom;
  Map<String, dynamic>? _blendTo;
  double templateAmount = 1.0;
  String? activeTemplate;

  List<PhotoThumb> presetThumbs = [];
  List<PhotoThumb> userThumbs = [];
  List<PhotoThumb> candidateThumbs = [];
  Map<String, dynamic>? stats;

  /// Physical baseline from the histogram (exposure, WB, black/white points).
  Map<String, dynamic>? autoBase;

  /// Latest AI result: explanation and the variations to pick from.
  String? aiAnalysis;

  /// Knowledge-base entries the AI was given for the edit on screen ("참고한 보정 지식").
  List<String> aiKnowledge = const [];
  List<PhotoThumb> aiThumbs = [];

  /// Template category filter in the templates panel (null = all).
  String? templateCategory;

  /// True while the crop tool is open: the preview shows the uncropped frame.
  bool cropping = false;
  double? cropAspect;
  String cropAspectLabel = '자유';

  /// Live RGB + luma histogram of the current preview (64 bins each, normalized).
  List<List<double>>? histogram;

  void touch() => notifyListeners();

  /// Before/after split view: the original shows left of the divider.
  bool compareSplit = false;
  double splitPos = 0.5;
  String _originalGeoKey = '';

  /// Favorite look names (built-in templates and my looks).
  Set<String> favorites = {};

  Future<void> loadFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    favorites = (prefs.getStringList('favorites') ?? []).toSet();
    notifyListeners();
  }

  Future<void> toggleFavorite(String name) async {
    if (!favorites.remove(name)) favorites.add(name);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('favorites', favorites.toList());
  }

  /// Drop the active look and go back to the state before it.
  void clearLook() {
    final from = _blendFrom;
    if (from == null) return;
    recipe = withGeometryOf(from, recipe);
    _blendFrom = _blendTo = null;
    activeTemplate = null;
    _scheduleRender();
    commitHistory();
    notifyListeners();
  }

  /// Export many photos with the current look. With [perPhotoBase] each photo first
  /// gets its own histogram baseline and then the active built-in look at the current
  /// strength; otherwise the exact current values are reused. Returns files written.
  Future<int> batchExport(List<String> paths, String outDir, String ext, int quality,
      {required bool perPhotoBase,
      void Function(int done)? onProgress,
      Map<String, dynamic>? options,
      ExportSettings? settings,
      String suffix = '_ACG'}) async {
    final preset = perPhotoBase ? activePreset : null;
    // Any other edit (AI, manual) carries over as its style on each photo's own baseline.
    final mine = perPhotoBase && preset == null ? currentStyle() : null;
    final same = withGeometryOf(recipe, emptyRecipe());
    var done = 0;
    for (final p in paths) {
      final s = await EngineSession.open(p, previewSize: 1024);
      try {
        var r = same;
        if (preset != null || mine != null) {
          final res = await s.autoCandidates();
          final cands = (res['candidates'] as List).cast<Map<String, dynamic>>();
          final base = cands.isEmpty ? emptyRecipe() : cands.first;
          if (preset != null) {
            r = blendRecipe(base, layerRecipe(base, preset), templateAmount);
          } else {
            r = layerRecipe(base, mine!);
            try {
              r = ((await s.polish(r, base))['recipe'] as Map).cast<String, dynamic>();
            } catch (_) {} // the check only refines; the styled edit is still valid
          }
        }
        final name = p.split(RegExp(r'[\\/]')).last.replaceAll(RegExp(r'\.[^.]+$'), '');
        if (r['lens_off'] == true) await s.setLensCorrection(false);
        // The info frame carries each photo's own shooting info.
        final o = settings == null ? options : await settings.forPhoto(options, quality, p, s, r);
        await s.export(r, '$outDir${Platform.pathSeparator}$name$suffix.$ext', jpegQuality: quality, options: o);
        done++;
        onProgress?.call(done);
      } finally {
        await s.close();
      }
    }
    return done;
  }

  /// The current edit as a style other photos can wear (see [styleOf]).
  Map<String, dynamic> currentStyle() => styleOf(recipe, autoBase ?? emptyRecipe());

  /// The built-in look currently applied, if any.
  Map<String, dynamic>? get activePreset {
    if (_blendTo == null || activeTemplate == null) return null;
    for (final p in enginePresets()) {
      if (p['name'] == activeTemplate) return p;
    }
    return null;
  }

  bool get hasPhoto => session != null;
  bool get canUndo => _hIndex > 0 || hasPick;
  bool get canRedo => _hIndex < _history.length - 1;

  /// Recently opened photos (most recent first).
  List<String> recent = [];

  Future<void> loadRecent() async {
    final prefs = await SharedPreferences.getInstance();
    recent = (prefs.getStringList('recent') ?? []).where((p) => File(p).existsSync()).toList();
    notifyListeners();
  }

  Future<void> _remember(String p) async {
    recent
      ..remove(p)
      ..insert(0, p);
    if (recent.length > 12) recent = recent.sublist(0, 12);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('recent', recent);
  }

  /// Close the photo and go back to the start screen.
  void closePhoto() {
    flushAutosave();
    final s = session;
    session = null;
    path = null;
    preview = original = null;
    recipe = emptyRecipe();
    _blendFrom = _blendTo = null;
    activeTemplate = null;
    candidateThumbs = [];
    aiThumbs = [];
    compareSplit = false;
    notifyListeners();
    s?.close();
    loadRecent();
  }

  Future<void> openPhoto(String p) async {
    _setBusy('사진 불러오는 중…');
    try {
      final old = session;
      session = await EngineSession.open(p);
      unawaited(old?.close());
      path = p;
      unawaited(_remember(p));
      fitNotes = [];
      fitStrength = null;
      selectedMask = null;
      maskOverlay = null;
      erasePending = null;
      erasePendingOverlay = null;
      pickPoints = [];
      _pickHistory.clear();
      pickSubtract = false;
      recipe = emptyRecipe();
      // RAW files are flat without a profile; start them like a camera would.
      if (photoExtensions.skip(5).any((e) => p.toLowerCase().endsWith('.$e'))) {
        // Start like the camera's own JPEG when the file carries one, else a standard base.
        final look = await session!.cameraLook(p).catchError((_) => null);
        if (look != null) {
          recipe
            ..['profile'] = 'camera'
            ..['camera_look'] = look;
        } else {
          recipe['profile'] = 'standard';
        }
      }
      _history
        ..clear()
        ..add(jsonEncode(recipe));
      _hIndex = 0;
      _blendFrom = _blendTo = null;
      activeTemplate = null;
      candidateThumbs = [];
      aiThumbs = [];
      aiAnalysis = null;
      stats = null;
      autoBase = null;
      cropping = false;
      cropAspect = null;
      cropAspectLabel = '자유';
      lens = await session!.lensInfo().catchError((_) => null);
      // Camera JPEGs are lens-corrected in the camera already: they open untouched, with
      // the correction off (the engine opens them that way too); RAW opens with it on.
      if (lens != null && lens!['on'] != true) recipe['lens_off'] = true;
      // The untouched photo is the OPENING state: a RAW under its camera look (what the
      // camera's own JPEG shows), not the flat, ~1.5 stops darker development. Showing
      // the flat one first made every photo seem to "brighten" by itself on open.
      final opening = cloneRecipe(recipe);
      _opening = opening;
      original = await frameToImage(await session!.renderPreview(opening));
      preview = original;
      _originalGeoKey = jsonEncode(withGeometryOf(emptyRecipe(), opening));
      histogram = null;
      _scheduleRender();
      error = null;
      _setBusy(null);
      await runAuto();
      savedWorks = await WorkStore.saved(p);
      final prev = await WorkStore.current(p);
      if (prev != null && !_isUnedited(prev) && path == p) {
        recipe = cloneRecipe(prev);
        _history
          ..clear()
          ..add(jsonEncode(opening))
          ..add(jsonEncode(recipe));
        _hIndex = 1;
        _scheduleRender();
        notice = '지난번 작업을 이어서 불러왔어요';
        notifyListeners();
      }
      unawaited(refreshTemplateThumbs());
    } catch (e) {
      error = '사진을 열 수 없습니다: $e';
      _setBusy(null);
    }
  }

  void _setBusy(String? b) {
    busy = b;
    notifyListeners();
  }

  void setError(String? e) {
    error = e;
    notifyListeners();
  }

  /// Live edit (slider drag): render without adding history every frame.
  void edit(void Function(Map<String, dynamic> r) f, {bool commit = false}) {
    f(recipe);
    _blendFrom = _blendTo = null;
    activeTemplate = null;
    _scheduleRender();
    if (commit) commitHistory();
    notifyListeners();
  }

  void commitHistory() {
    final s = jsonEncode(recipe);
    if (_hIndex >= 0 && _history[_hIndex] == s) return;
    _history.removeRange(_hIndex + 1, _history.length);
    _history.add(s);
    if (_history.length > 200) _history.removeAt(0);
    _hIndex = _history.length - 1;
    _scheduleAutosave();
    notifyListeners();
  }

  Timer? _autosave;

  /// Write a pending autosave now (on close).
  void flushAutosave() {
    final t = _autosave;
    if (t == null || !t.isActive) return;
    t.cancel();
    final p = path;
    if (p != null) WorkStore.autosave(p, cloneRecipe(recipe));
  }

  void _scheduleAutosave() {
    final p = path;
    if (p == null) return;
    _autosave?.cancel();
    final r = cloneRecipe(recipe);
    _autosave = Timer(const Duration(milliseconds: 800), () => WorkStore.autosave(p, r));
  }

  /// Named versions of the open photo's edit.
  List<SavedWork> savedWorks = [];

  /// Shown once after a photo reopens with its previous edit.
  String? notice;

  Future<void> saveWork(String name) async {
    final p = path;
    if (p == null) return;
    await WorkStore.save(p, name, cloneRecipe(recipe));
    savedWorks = await WorkStore.saved(p);
    notice = '작업을 저장했어요: $name';
    notifyListeners();
  }

  Future<void> loadWork(SavedWork w) async {
    _blendFrom = _blendTo = null;
    activeTemplate = null;
    setRecipe(w.recipe);
  }

  Future<void> deleteWork(SavedWork w) async {
    final p = path;
    if (p == null) return;
    await WorkStore.delete(p, w);
    savedWorks = await WorkStore.saved(p);
    notifyListeners();
  }

  void setRecipe(Map<String, dynamic> r) {
    recipe = cloneRecipe(r);
    _scheduleRender();
    commitHistory();
    notifyListeners();
  }

  void undo() {
    // While picking what to erase, undo steps back through the taps first.
    if (hasPick) {
      undoPickPoint();
      return;
    }
    if (!canUndo) return;
    _hIndex--;
    recipe = jsonDecode(_history[_hIndex]) as Map<String, dynamic>;
    _blendFrom = _blendTo = null;
    _scheduleRender();
    notifyListeners();
  }

  void redo() {
    if (!canRedo) return;
    _hIndex++;
    recipe = jsonDecode(_history[_hIndex]) as Map<String, dynamic>;
    _blendFrom = _blendTo = null;
    _scheduleRender();
    notifyListeners();
  }

  /// How the photo opened, untouched (a RAW under its camera look).
  Map<String, dynamic>? _opening;

  /// Back to how the photo opened (a RAW keeps its camera look).
  void reset() {
    final o = _opening;
    if (o != null) {
      setRecipe(cloneRecipe(o));
      return;
    }
    final look = recipe['camera_look'];
    setRecipe(emptyRecipe()..addAll({if (look != null) 'profile': 'camera', 'camera_look': ?look}));
  }

  /// The edit a template is layered on: the state before the last template (so
  /// clicking through templates doesn't stack them), or the histogram baseline when the
  /// photo hasn't been edited yet. Geometry (crop/rotate) is always kept.
  Map<String, dynamic> _templateBase() {
    final from = _blendFrom ?? recipe;
    if (_isUnedited(from) && autoBase != null) return withGeometryOf(autoBase!, from);
    return cloneRecipe(from);
  }

  /// Kept when a look or AI edit is applied: framing, masks, erase layers and the profile.
  static const _geometryKeys = [
    'angle', 'rotate90', 'flip_h', 'flip_v', 'crop', 'masks', 'erase', 'profile', 'camera_look', 'lens_off',
    'distortion', 'vertical', 'horizontal', 'defringe',
  ];

  static Map<String, dynamic> withGeometryOf(Map<String, dynamic> r, Map<String, dynamic> geo) {
    final out = cloneRecipe(r);
    for (final k in _geometryKeys) {
      if (geo.containsKey(k)) {
        out[k] = geo[k];
      } else {
        out.remove(k);
      }
    }
    return out;
  }

  bool _isUnedited(Map<String, dynamic> r) {
    final stripped = cloneRecipe(r)..removeWhere((k, _) => _geometryKeys.contains(k) || k == 'name');
    return stripped.isEmpty;
  }

  /// Fit looks to the photo (on by default). Off = plain preset, like a LUT pasted on.
  bool autoFit = true;

  /// Why the last look was adjusted for this photo, and how strongly it was applied.
  List<String> fitNotes = [];
  double? fitStrength;

  /// Apply a look. Built-in looks are layered on the base and, with [autoFit], fitted to
  /// this photo by the engine (statistics + strength search). Saved looks apply as-is.
  Future<void> applyTemplate(Map<String, dynamic> t, {bool layer = true}) async {
    final base = _templateBase();
    Map<String, dynamic> to;
    fitNotes = [];
    fitStrength = null;
    if (layer && autoFit && session != null) {
      final res = await session!.adaptLook(base, t);
      to = res['recipe'] as Map<String, dynamic>;
      final rep = res['report'] as Map<String, dynamic>;
      fitNotes = (rep['notes'] as List).cast<String>();
      fitStrength = (rep['strength'] as num).toDouble();
    } else {
      to = layer ? layerRecipe(base, t) : withGeometryOf(t, recipe);
    }
    _blendFrom = base;
    _blendTo = to;
    activeTemplate = t['name'] as String?;
    templateAmount = 1.0;
    recipe = cloneRecipe(to);
    _scheduleRender();
    commitHistory();
    notifyListeners();
  }

  void setAutoFit(bool v) {
    autoFit = v;
    notifyListeners();
    final p = activePreset;
    if (p != null) applyTemplate(p);
  }

  /// Template strength 0..150%.
  void setTemplateAmount(double a, {bool commit = false}) {
    final from = _blendFrom, to = _blendTo;
    if (from == null || to == null) return;
    templateAmount = a;
    recipe = blendRecipe(from, to, a);
    _scheduleRender();
    if (commit) commitHistory();
    notifyListeners();
  }

  /// Edit geometry without breaking a template blend in progress.
  void editGeometry(void Function(Map<String, dynamic> r) f, {bool commit = false}) {
    f(recipe);
    for (final m in [_blendFrom, _blendTo]) {
      if (m != null) {
        for (final k in _geometryKeys) {
          if (recipe.containsKey(k)) {
            m[k] = recipe[k];
          } else {
            m.remove(k);
          }
        }
      }
    }
    _scheduleRender();
    if (commit) commitHistory();
    notifyListeners();
  }

  void setCropping(bool v) {
    cropping = v;
    _scheduleRender();
    notifyListeners();
  }

  bool get templateBlendActive => _blendTo != null;

  // ---------- masks (부분 보정) and AI erase ----------

  /// Installed local AI models: {subject, sky, erase}.
  Map<String, bool> models = const {};
  double? modelProgress;
  String modelLabel = '';

  void refreshModels() {
    try {
      models = ModelStore.status();
    } catch (_) {
      models = const {};
    }
    notifyListeners();
  }

  Future<void> downloadModels(List<String> keys) async {
    modelProgress = 0;
    notifyListeners();
    try {
      await ModelStore.download(keys, (p, label) {
        modelProgress = p;
        modelLabel = label;
        notifyListeners();
      });
      notice = 'AI 모델을 받았어요';
    } catch (e) {
      error = '모델을 받지 못했어요: $e';
    } finally {
      modelProgress = null;
      refreshModels();
    }
  }

  List<Map<String, dynamic>> get masks => ((recipe['masks'] as List?) ?? const []).cast<Map<String, dynamic>>();
  List<Map<String, dynamic>> get eraseLayers => ((recipe['erase'] as List?) ?? const []).cast<Map<String, dynamic>>();

  int? selectedMask;
  int selectedComp = 0;
  bool showMaskOverlay = true;
  ui.Image? maskOverlay;

  /// Brush settings (size relative to the photo's long side).
  double brushSize = 0.008;
  double brushFeather = 0.5;
  double brushFlow = 1.0;
  bool brushErase = false;

  bool _busyUntilRender = false;

  List<String> get _maskTargets => aiMaskTargets(models);

  /// Show [label] until the next render finishes (AI selection / erase are slow once).
  void busyUntilRender(String label) {
    busy = label;
    _busyUntilRender = true;
  }

  Map<String, dynamic>? get currentMask {
    final i = selectedMask;
    return i != null && i < masks.length ? masks[i] : null;
  }

  Map<String, dynamic>? get currentComp {
    final comps = (currentMask?['components'] as List?)?.cast<Map<String, dynamic>>();
    if (comps == null || comps.isEmpty) return null;
    return comps[selectedComp.clamp(0, comps.length - 1)];
  }

  static const maskTypeNames = {
    'subject': '피사체',
    'sky': '하늘',
    'background': '배경',
    'linear': '선형 그라디언트',
    'radial': '원형 그라디언트',
    'brush': '브러시',
    'object': '물체 선택',
    'color': '색 범위',
    'luminance': '밝기 범위',
    'depth': '거리 선택',
    'landscape': '풍경 선택',
    'person': '사람 세부',
  };

  /// Parts for 풍경 선택 / 사람 세부 (engine names → Korean).
  static const landscapeParts = {
    'sky': '하늘', 'mountain': '산', 'water': '물', 'vegetation': '나무·풀',
    'ground': '땅', 'road': '길·바닥', 'architecture': '건물',
  };
  static const personParts = {
    'face_skin': '얼굴 피부', 'body_skin': '목·몸 피부', 'eyes': '눈', 'brows': '눈썹',
    'lips': '입술', 'teeth': '치아', 'hair': '머리카락', 'clothes': '옷',
  };

  /// Which downloadable model each AI mask type needs.
  static const maskModel = {'subject': 'subject', 'background': 'subject', 'object': 'subject', 'sky': 'sky', 'depth': 'depth', 'landscape': 'scene', 'person': 'face'};

  static Map<String, dynamic> newComponent(String type, {String op = 'add'}) => switch (type) {
        'linear' => {'type': 'linear', 'x0': 0.5, 'y0': 0.0, 'x1': 0.5, 'y1': 0.5, 'op': op},
        'radial' => {'type': 'radial', 'cx': 0.5, 'cy': 0.5, 'rx': 0.3, 'ry': 0.3, 'angle': 0.0, 'feather': 0.5, 'op': op},
        'brush' => {'type': 'brush', 'strokes': <dynamic>[], 'op': op},
        'object' => {'type': 'object', 'x0': 0.3, 'y0': 0.3, 'x1': 0.7, 'y1': 0.7, 'op': op},
        'color' => {'type': 'color', 'r': 0.5, 'g': 0.5, 'b': 0.5, 'range': 0.4, 'op': op},
        'luminance' => {'type': 'luminance', 'lo': 0.6, 'hi': 1.0, 'feather': 0.1, 'op': op},
        'depth' => {'type': 'depth', 'lo': 0.6, 'hi': 1.0, 'feather': 0.1, 'op': op},
        'landscape' => {'type': 'landscape', 'part': 'sky', 'op': op},
        'person' => {'type': 'person', 'part': 'face_skin', 'op': op},
        _ => {'type': type, 'op': op},
      };

  bool _needsAi(String type) => maskModel.containsKey(type);

  /// Change fields of the selected component of the selected mask.
  void editComp(Map<String, dynamic> values, {bool commit = false}) {
    showMaskOverlay = true;
    editMask((m) {
        final comps = m['components'] as List;
        if (comps.isEmpty) return;
        (comps[selectedComp.clamp(0, comps.length - 1)] as Map).addAll(values);
      }, commit: commit);
  }

  /// Change the selected mask's look (exposure, color, …): hide the red area so the
  /// real result shows; "영역 보기" brings it back.
  void editMaskAdjust(void Function(Map<String, dynamic> m) f) {
    showMaskOverlay = false;
    editMask(f);
  }

  /// Show the red area again (editing where the mask acts).
  void revealMask() {
    if (showMaskOverlay) return;
    showMaskOverlay = true;
    _scheduleRender();
    notifyListeners();
  }

  void addMask(String type) {
    final list = [...masks.map(cloneRecipe), {'name': maskTypeNames[type] ?? '마스크', 'components': [newComponent(type)], 'adjust': <String, dynamic>{}}];
    selectedMask = list.length - 1;
    selectedComp = 0;
    showMaskOverlay = true;
    if (_needsAi(type)) busyUntilRender('AI가 ${maskTypeNames[type]}을(를) 찾는 중…');
    editGeometry((r) => r['masks'] = list, commit: true);
  }

  void addComponent(String type, String op) {
    final i = selectedMask;
    if (i == null) return;
    showMaskOverlay = true;
    editMask((m) => (m['components'] as List).add(newComponent(type, op: op)), commit: true);
    selectedComp = ((masks[i]['components'] as List).length - 1);
    if (_needsAi(type)) busyUntilRender('AI가 ${maskTypeNames[type]}을(를) 찾는 중…');
    notifyListeners();
  }

  void removeComponent(int ci) {
    editMask((m) {
      final comps = m['components'] as List;
      if (ci < comps.length) comps.removeAt(ci);
    }, commit: true);
    selectedComp = 0;
  }

  /// Edit the selected mask in place (keeps a look's strength slider working).
  void editMask(void Function(Map<String, dynamic> m) f, {bool commit = false}) {
    final i = selectedMask;
    if (i == null || i >= masks.length) return;
    final list = [...masks.map(cloneRecipe)];
    f(list[i]);
    editGeometry((r) => r['masks'] = list, commit: commit);
  }

  void selectMask(int? i) {
    if (i != null && i != selectedMask) showMaskOverlay = true;
    selectedMask = i;
    selectedComp = 0;
    _scheduleRender();
    notifyListeners();
  }

  void deleteMask(int i) {
    final list = [...masks.map(cloneRecipe)]..removeAt(i);
    selectedMask = list.isEmpty ? null : (i - 1).clamp(0, list.length - 1);
    editGeometry((r) {
      if (list.isEmpty) {
        r.remove('masks');
      } else {
        r['masks'] = list;
      }
    }, commit: true);
  }

  void setMaskOverlay(bool v) {
    showMaskOverlay = v;
    _scheduleRender();
    notifyListeners();
  }

  /// Add a finished brush stroke (normalized original-photo points) to the selected
  /// mask's brush component, creating one when needed.
  void addMaskStroke(List<List<double>> points) {
    if (points.isEmpty || selectedMask == null) return;
    final stroke = {'points': points, 'radius': brushSize, 'feather': brushFeather, 'flow': brushFlow, 'erase': brushErase};
    var comp = currentComp;
    if (comp?['type'] != 'brush') {
      addComponent('brush', 'add');
      comp = currentComp;
    }
    final ci = selectedComp;
    showMaskOverlay = true;
    editMask((m) => ((m['components'] as List)[ci]['strokes'] as List).add(stroke), commit: true);
  }

  /// Erase tab mode: 'object' = the AI finds the brushed object and asks (like a phone
  /// gallery's AI erase), 'brush' = erase exactly what is brushed, 'heal' = copy from a
  /// nearby spot and match its light and color, 'clone' = exact copy from a nearby spot.
  String eraseMode = 'object';
  bool get eraseFindObject => eraseMode == 'object';

  void setEraseMode(String m) {
    if (m != 'object' && hasPick) resolvePick(false);
    eraseMode = m;
    notifyListeners();
  }

  /// Erase layer whose heal / clone source is shown and can be dragged.
  int? selectedErase;

  /// Heal / clone: paint the spot; the source starts next to it (drag it on the photo to move).
  void addRetouch(List<List<double>> points, {required bool heal}) {
    final s = session;
    if (points.isEmpty || s == null) return;
    var x0 = 1.0, x1 = 0.0;
    for (final p in points) {
      x0 = math.min(x0, p[0]);
      x1 = math.max(x1, p[0]);
    }
    final l = math.max(s.width, s.height).toDouble();
    final gap = (x1 - x0) + brushSize * 3 * l / s.width;
    final du = x1 + gap <= 1 ? gap : -gap;
    final layer = {
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'strokes': [
        {'points': points, 'radius': brushSize, 'feather': 0.35, 'flow': 1.0}
      ],
      'source': [du, 0.0],
      'heal': heal,
    };
    selectedErase = eraseLayers.length;
    editGeometry((r) => r['erase'] = [...eraseLayers.map(cloneRecipe), layer], commit: true);
  }

  /// Find dust and blemishes on smooth areas and heal them all (each one can be removed).
  Future<void> healSpots() async {
    final s = session;
    if (s == null) return;
    final spots = await withBusy('먼지·잡티를 찾는 중…', () => s.findSpots(0.5));
    if (spots == null) return;
    if (spots.isEmpty) {
      error = '눈에 띄는 먼지나 잡티를 찾지 못했어요';
      notifyListeners();
      return;
    }
    final now = DateTime.now().microsecondsSinceEpoch;
    final added = [
      for (var i = 0; i < spots.length; i++)
        {
          'id': '${now}_$i',
          'strokes': [
            {
              'points': [
                [spots[i]['u'], spots[i]['v']]
              ],
              'radius': spots[i]['r'],
              'feather': 0.35,
              'flow': 1.0,
            }
          ],
          'source': [spots[i]['du'], spots[i]['dv']],
          'heal': true,
          'spot': true,
        }
    ];
    editGeometry((r) => r['erase'] = [...eraseLayers.map(cloneRecipe), ...added], commit: true);
  }

  /// Move the heal / clone source of erase layer [i] (offset in photo coords).
  void setEraseSource(int i, List<double> offset) => editErase(i, (l) => l['source'] = offset);

  /// The object the AI found, waiting for the user's yes: its box and the strokes
  /// (box mode, older selection model).
  ({List<double> box, List<List<double>> points})? erasePending;
  ui.Image? erasePendingOverlay;

  /// Tap-to-select (like a phone gallery's AI erase): the points tapped so far
  /// ([u, v, 1 = this / 0 = not this], photo coords). The outline shows on the photo.
  List<List<double>> pickPoints = [];

  /// Earlier selections (points + their outline), so "undo" goes back exactly one tap
  /// or one stroke and shows the very outline that was there before.
  final List<(List<List<double>>, ui.Image?)> _pickHistory = [];

  /// Next tap removes from the selection instead of adding to it.
  bool pickSubtract = false;
  bool _picking = false;

  bool get pickReady => models['pick'] == true;
  bool get hasPick => pickPoints.isNotEmpty;

  /// Add a tapped point (or a few points along a rough stroke) and outline the selection.
  void addPickPoints(List<List<double>> uv, {bool? subtract}) {
    if (uv.isEmpty || session == null) return;
    if (!pickReady) {
      error = '먼저 오른쪽 위 "한 번만 받기"로 영역 선택 모델을 받아 주세요';
      notifyListeners();
      return;
    }
    final label = (subtract ?? pickSubtract) ? 0.0 : 1.0;
    // A first "not this" tap means nothing: start with "this".
    final l = pickPoints.isEmpty ? 1.0 : label;
    _pickHistory.add((pickPoints, erasePendingOverlay));
    pickPoints = [...pickPoints, for (final p in uv) [p[0], p[1], l]];
    notifyListeners();
    _updatePick();
  }

  /// Rough stroke -> a handful of points spread along it.
  static List<List<double>> strokeSamples(List<List<double>> pts, {int n = 6}) {
    if (pts.length <= n) return pts;
    return [for (var i = 0; i < n; i++) pts[((pts.length - 1) * i / (n - 1)).round()]];
  }

  void undoPickPoint() {
    if (pickPoints.isEmpty) return;
    if (_pickHistory.isEmpty) {
      pickPoints = [];
      erasePendingOverlay = null;
      notifyListeners();
      return;
    }
    final (pts, overlay) = _pickHistory.removeLast();
    pickPoints = pts;
    if (pts.isEmpty) {
      erasePendingOverlay = null;
    } else if (overlay != null) {
      // Exactly what was shown before this tap; no new guess from the model.
      erasePendingOverlay = overlay;
    } else {
      _updatePick();
    }
    notifyListeners();
  }

  /// Render the outline of the current points (the newest wins if taps come quickly).
  Future<void> _updatePick() async {
    final s = session;
    if (s == null || _picking) return;
    _picking = true;
    final slow = erasePendingOverlay == null;
    if (slow) _setBusy('AI가 영역을 찾는 중…');
    try {
      List<List<double>> done;
      do {
        done = pickPoints;
        if (done.isEmpty) break;
        final probe = cloneRecipe(recipe)
          ..['masks'] = [
            {
              'components': [
                {'type': 'points', 'points': done}
              ],
              'adjust': {'exposure': 0.001},
            }
          ];
        final img = await frameToImage(await s.renderMask(probe, 0));
        if (pickPoints.isNotEmpty) erasePendingOverlay = img;
        notifyListeners();
      } while (!identical(done, pickPoints));
    } catch (e) {
      error = '$e'.replaceFirst('Exception: ', '');
      // Drop the tap that failed: back to the selection before it.
      if (_pickHistory.isNotEmpty) {
        final (pts, overlay) = _pickHistory.removeLast();
        pickPoints = pts;
        erasePendingOverlay = pts.isEmpty ? null : overlay;
      } else {
        pickPoints = [];
        erasePendingOverlay = null;
      }
    } finally {
      _picking = false;
      if (slow) _setBusy(null);
      notifyListeners();
    }
  }

  /// Erase what is selected (true) or drop the selection (false).
  void resolvePick(bool erase) {
    final pts = pickPoints;
    pickPoints = [];
    _pickHistory.clear();
    pickSubtract = false;
    erasePendingOverlay = null;
    if (erase && pts.isNotEmpty) {
      final layer = {
        'id': DateTime.now().microsecondsSinceEpoch.toString(),
        'strokes': <Map<String, dynamic>>[],
        'points': pts,
      };
      busyUntilRender('AI가 지우고 채우는 중…');
      editGeometry((r) => r['erase'] = [...eraseLayers.map(cloneRecipe), layer], commit: true);
    } else {
      notifyListeners();
    }
  }

  /// Find the thing the user brushed over and show it (red) before erasing
  /// (fallback when only the older subject model is installed).
  Future<void> proposeEraseObject(List<List<double>> points) async {
    final s = session;
    if (s == null || points.isEmpty) return;
    var x0 = 1.0, y0 = 1.0, x1 = 0.0, y1 = 0.0;
    for (final p in points) {
      x0 = math.min(x0, p[0]);
      y0 = math.min(y0, p[1]);
      x1 = math.max(x1, p[0]);
      y1 = math.max(y1, p[1]);
    }
    // The brush marks the object roughly: look a bit around it.
    final pad = math.max(brushSize * 1.5, math.max(x1 - x0, y1 - y0) * 0.25);
    final box = [(x0 - pad).clamp(0.0, 1.0), (y0 - pad).clamp(0.0, 1.0), (x1 + pad).clamp(0.0, 1.0), (y1 + pad).clamp(0.0, 1.0)];
    erasePending = (box: box, points: points);
    _setBusy('AI가 지울 물건을 찾는 중…');
    try {
      final probe = cloneRecipe(recipe)
        ..['masks'] = [
          {
            'components': [
              {'type': 'object', 'x0': box[0], 'y0': box[1], 'x1': box[2], 'y1': box[3]}
            ],
            'adjust': {'exposure': 0.001},
          }
        ];
      erasePendingOverlay = await frameToImage(await s.renderMask(probe, 0));
    } catch (e) {
      erasePending = null;
      error = '물건을 찾지 못했어요: $e';
    } finally {
      _setBusy(null);
    }
  }

  void resolveEraseObject(bool erase) {
    final p = erasePending;
    erasePending = null;
    erasePendingOverlay = null;
    if (erase && p != null) {
      addErase(p.points, object: p.box);
    } else {
      notifyListeners();
    }
  }

  /// AI erase: one layer per brushed area (or found object). The engine fills it on the next render.
  void addErase(List<List<double>> points, {List<double>? object}) {
    if (points.isEmpty) return;
    final layer = {
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'strokes': [
        {'points': points, 'radius': brushSize, 'feather': 0.35, 'flow': 1.0}
      ],
      'object': ?object,
    };
    busyUntilRender('AI가 지우고 채우는 중…');
    editGeometry((r) => r['erase'] = [...eraseLayers.map(cloneRecipe), layer], commit: true);
  }

  void editErase(int i, void Function(Map<String, dynamic> l)? f) {
    final list = [...eraseLayers.map(cloneRecipe)];
    if (f == null) {
      list.removeAt(i);
      if (selectedErase == i) selectedErase = null;
      if (selectedErase != null && selectedErase! > i) selectedErase = selectedErase! - 1;
    } else {
      f(list[i]);
    }
    editGeometry((r) {
      if (list.isEmpty) {
        r.remove('erase');
      } else {
        r['erase'] = list;
      }
    }, commit: true);
  }

  void _scheduleRender() {
    if (session == null) return;
    _dirty = true;
    if (!_rendering) _renderLoop();
  }

  /// A tool waiting for a click on the photo: 'wb' (white balance eyedropper) or
  /// 'point' (point color: pick a color to change just that color).
  String? pickMode;

  void setPickMode(String? m) {
    pickMode = pickMode == m ? null : m;
    notifyListeners();
  }

  /// Handle a click at framed point [n] (0..1) while [pickMode] is on.
  Future<void> pickAt(ui.Offset n) async {
    final img = preview;
    final mode = pickMode;
    if (img == null || mode == null) return;
    pickMode = null;
    final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return;
    final cx = (n.dx * img.width).round(), cy = (n.dy * img.height).round();
    final rgb = [0.0, 0.0, 0.0];
    var count = 0;
    for (var y = cy - 3; y <= cy + 3; y++) {
      for (var x = cx - 3; x <= cx + 3; x++) {
        if (x < 0 || y < 0 || x >= img.width || y >= img.height) continue;
        for (var k = 0; k < 3; k++) {
          rgb[k] += data.getUint8((y * img.width + x) * 4 + k) / 255;
        }
        count++;
      }
    }
    if (count == 0) return;
    final c = [for (final v in rgb) v / count];
    if (mode == 'wb') {
      // Gains that make this spot neutral (engine: R *= 2^(0.45 t), B *= 2^(-0.45 t), G *= 2^(-0.3 tint)).
      double lin(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
      final r = math.max(lin(c[0]), 1e-4), g = math.max(lin(c[1]), 1e-4), b = math.max(lin(c[2]), 1e-4);
      double log2(double x) => math.log(x) / math.ln2;
      final dt = log2(b / r) / 0.9;
      final dtint = log2(g / math.sqrt(r * b)) / 0.3;
      edit((rec) {
        rec['temperature'] = (getVal(rec, 'temperature') + dt).clamp(-1.0, 1.0);
        rec['tint'] = (getVal(rec, 'tint') + dtint).clamp(-1.0, 1.0);
      }, commit: true);
    } else {
      final list = [
        ...masks.map(cloneRecipe),
        {
          'name': '포인트 컬러',
          'components': [
            {'type': 'color', 'r': c[0], 'g': c[1], 'b': c[2], 'range': 0.35, 'op': 'add'}
          ],
          'adjust': <String, dynamic>{},
        }
      ];
      selectedMask = list.length - 1;
      selectedComp = 0;
      editGeometry((r) => r['masks'] = list, commit: true);
      requestTab = '마스크';
    }
    notifyListeners();
  }

  /// Auto upright: [verticals] = also fix converging verticals (buildings), else level only.
  Future<void> autoUpright({required bool verticals}) async {
    final s = session;
    if (s == null) return;
    final res = await withBusy('기울어진 선을 찾는 중…', () => s.autoUpright(recipe));
    if (res == null) return;
    editGeometry((r) {
      r['angle'] = (((res['angle'] as num).toDouble()) * 10).round() / 10;
      if (verticals) {
        r['vertical'] = ((res['vertical'] as num).toDouble() * 100).round() / 100;
      } else {
        r.remove('vertical');
      }
    }, commit: true);
  }

  /// AI detail (like Lightroom's Enhance): makes a new photo next to the original —
  /// mode 0 = AI noise reduction, 2 / 4 = super resolution — and opens it with the same edit.
  /// Lens found in the lens database for this photo: {"name", "on"}, or null.
  Map<String, dynamic>? lens;

  void setLensCorrection(bool on) {
    final r = cloneRecipe(recipe);
    on ? r.remove('lens_off') : r['lens_off'] = true;
    setRecipe(r);
  }

  /// Use the fast detail model (about 12x faster, a little softer).
  bool enhanceFast = false;

  Future<void> enhance(int mode, {double strength = 0.7}) async {
    final s = session, src = path;
    if (s == null || src == null) return;
    final dot = src.lastIndexOf('.');
    final base = dot > 0 ? src.substring(0, dot) : src;
    final out = '${base}_${mode == 0 ? 'AI노이즈제거' : '$mode배'}.png';
    final label = mode == 0 ? 'AI가 노이즈를 지우는 중' : 'AI가 화질을 $mode배로 키우는 중';
    final carried = cloneRecipe(recipe);
    final timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      busy = '$label… ${(engineEnhanceProgress() * 100).round()}%';
      notifyListeners();
    });
    final ok = await withBusy('$label…', () async {
      final fast = models['upscale_fast'] == true && (enhanceFast || models['upscale'] != true);
      await s.enhance(mode, strength, out, fast: fast);
      return true;
    });
    timer.cancel();
    if (ok != true) return;
    await openPhoto(out);
    if (path != out) return;
    recipe = carried;
    _history
      ..clear()
      ..add(jsonEncode(emptyRecipe()))
      ..add(jsonEncode(recipe));
    _hIndex = 1;
    _scheduleRender();
    notice = '새 사진으로 저장하고 같은 보정을 이어 붙였어요: ${out.split(Platform.pathSeparator).last}';
    notifyListeners();
  }

  /// Show blown highlights (red) and crushed shadows (blue) on the preview.
  bool clipWarning = false;

  void toggleClipWarning() {
    clipWarning = !clipWarning;
    _scheduleRender();
    notifyListeners();
  }

  static Frame _markClipping(Frame f) {
    final px = Uint8List.fromList(f.rgba);
    for (var i = 0; i < px.length; i += 4) {
      final r = px[i], g = px[i + 1], b = px[i + 2];
      if (r >= 254 || g >= 254 || b >= 254) {
        px[i] = 255;
        px[i + 1] = 0;
        px[i + 2] = 40;
      } else if (r <= 1 && g <= 1 && b <= 1) {
        px[i] = 0;
        px[i + 1] = 90;
        px[i + 2] = 255;
      }
    }
    return Frame(f.width, f.height, px);
  }

  Future<void> _renderLoop() async {
    _rendering = true;
    try {
      while (_dirty && session != null) {
        _dirty = false;
        final r = cropping ? (cloneRecipe(recipe)..remove('crop')) : recipe;
        // Automatic lens correction lives in the session; follow the recipe (also on undo).
        final lensOn = r['lens_off'] != true;
        if (lens != null && lens!['on'] != lensOn) {
          await session!.setLensCorrection(lensOn);
          lens = {...lens!, 'on': lensOn};
          _originalGeoKey = '';
        }
        // The "before" image is framed like the edit but without masks or erase.
        final geo = withGeometryOf(emptyRecipe(), r)
          ..remove('masks')
          ..remove('erase');
        final geoKey = jsonEncode(geo);
        if (geoKey != _originalGeoKey) {
          // Keep the "before" image framed like the edit so compare lines up.
          original = await frameToImage(await session!.renderPreview(geo));
          _originalGeoKey = geoKey;
        }
        final frame = await session!.renderPreview(r);
        histogram = _histogram(frame);
        preview = await frameToImage(clipWarning ? _markClipping(frame) : frame);
        final mi = selectedMask;
        maskOverlay = mi != null && showMaskOverlay && mi < masks.length && !cropping
            ? await frameToImage(await session!.renderMask(r, mi))
            : null;
        if (_busyUntilRender) {
          _busyUntilRender = false;
          busy = null;
        }
        notifyListeners();
      }
    } catch (e) {
      if (_busyUntilRender) {
        _busyUntilRender = false;
        busy = null;
      }
      error = '렌더링 오류: $e';
      notifyListeners();
    } finally {
      _rendering = false;
    }
  }

  static List<List<double>> _histogram(Frame f) {
    final h = List.generate(4, (_) => List<double>.filled(64, 0));
    final px = f.rgba;
    final step = math.max(1, (f.width * f.height / 120000).floor()) * 4;
    for (var i = 0; i + 3 < px.length; i += step) {
      final r = px[i], g = px[i + 1], b = px[i + 2];
      h[0][r >> 2]++;
      h[1][g >> 2]++;
      h[2][b >> 2]++;
      h[3][((r * 54 + g * 183 + b * 19) >> 8) >> 2]++;
    }
    for (final ch in h) {
      // Normalize ignoring the extreme bins so clipping spikes don't flatten the rest.
      var m = 1.0;
      for (var i = 1; i < 63; i++) {
        m = math.max(m, ch[i]);
      }
      for (var i = 0; i < 64; i++) {
        ch[i] = math.min(1.0, ch[i] / m);
      }
    }
    return h;
  }

  // ---------- templates ----------

  static Future<List<Map<String, dynamic>>> loadUserTemplates() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList('templates') ?? [])
        .map((s) => jsonDecode(s) as Map<String, dynamic>)
        .toList();
  }

  Future<void> saveUserTemplate(String name) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('templates') ?? [];
    final t = cloneRecipe(recipe)..['name'] = name;
    list.removeWhere((s) => (jsonDecode(s) as Map)['name'] == name);
    list.insert(0, jsonEncode(t));
    await prefs.setStringList('templates', list);
    await refreshTemplateThumbs();
  }

  Future<void> deleteUserTemplate(String name) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('templates') ?? [];
    list.removeWhere((s) => (jsonDecode(s) as Map)['name'] == name);
    await prefs.setStringList('templates', list);
    await refreshTemplateThumbs();
  }

  Future<void> importTemplate(Map<String, dynamic> t) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('templates') ?? [];
    list.insert(0, jsonEncode(t));
    await prefs.setStringList('templates', list);
    await refreshTemplateThumbs();
  }

  Future<List<PhotoThumb>> _thumbs(List<Map<String, dynamic>> recipes) async {
    final s = session;
    final out = <PhotoThumb>[];
    for (final r in recipes) {
      ui.Image? img;
      if (s != null) {
        try {
          img = await frameToImage(await s.renderThumb(r));
        } catch (_) {}
      }
      out.add(PhotoThumb(r, img));
    }
    return out;
  }

  Future<void> refreshTemplateThumbs() async {
    final base = autoBase ?? emptyRecipe();
    final thumbs = await _thumbs([for (final p in enginePresets()) layerRecipe(base, p)]);
    // Keep the original template (not the layered one) so applying it layers correctly.
    presetThumbs = [for (var i = 0; i < thumbs.length; i++) PhotoThumb(enginePresets()[i], thumbs[i].image)];
    notifyListeners();
    userThumbs = await _thumbs(await loadUserTemplates());
    notifyListeners();
  }

  Future<void> runAuto() async {
    final s = session;
    if (s == null) return;
    _setBusy('사진 분석 중…');
    try {
      final res = await s.autoCandidates();
      stats = res['stats'] as Map<String, dynamic>;
      final cands = (res['candidates'] as List).cast<Map<String, dynamic>>();
      if (cands.isNotEmpty) autoBase = cands.first;
      candidateThumbs = await _thumbs(cands);
      _setBusy(null);
    } catch (e) {
      error = '분석 실패: $e';
      _setBusy(null);
    }
  }

  /// The last AI request, so "한 번 더 다듬기" can refer to it.
  String aiRequest = '';

  /// Run the AI: the engine computes the physical baseline, then the model analyzes the
  /// photo and decides the edit values itself (3 variations). With a reference photo the
  /// engine also blends an exact color match.
  Future<void> runAi({
    required AiSettings settings,
    String request = '',
    String? guideText,
    String? referencePath,
  }) async {
    final s = session;
    if (s == null) return;
    if (autoBase == null) await runAuto();
    final base = withGeometryOf(autoBase ?? emptyRecipe(), recipe);
    final refB64 = referencePath == null ? null : await EngineSession.thumbnailOf(referencePath);
    final img = await s.aiThumbnail(base, size: 640);
    final plan = await AiService(settings, knowledge: await KnowledgeBase.load()).plan(
      current: base,
      imageB64: img,
      stats: stats ?? await s.analyze(),
      request: request,
      guideText: guideText,
      referenceImageB64: refB64,
      maskTargets: _maskTargets,
    );
    final recipes = <Map<String, dynamic>>[];
    for (final v in plan.variations) {
      var r = v.toRecipe(base);
      if (referencePath != null && v.referenceMatch > 0) {
        final matched = await s.matchReference(r, referencePath, v.referenceMatch);
        for (final k in ['name', 'category', 'description']) {
          matched[k] = r[k];
        }
        r = matched;
      }
      recipes.add(await _finishAi(r, base, cleanOnly: request.trim().isEmpty && guideText == null && referencePath == null));
    }
    aiRequest = request;
    aiRound = 1;
    aiKnowledge = plan.knowledge;
    await _showAi(plan.analysis, recipes, base);
  }

  /// How many follow-up rounds the current AI edit has been through (1 = first answer).
  int aiRound = 1;

  /// Follow-up pass on the AI edit that is on screen: the model compares the baseline
  /// with it and changes it per [followUp] (2차, 3차 수정…), or just polishes it when
  /// [followUp] is empty. The result is added as a new card and applied.
  Future<void> refineAi(AiSettings settings, {String followUp = ''}) async {
    final s = session;
    if (s == null) return;
    final base = withGeometryOf(autoBase ?? emptyRecipe(), recipe);
    final current = cloneRecipe(recipe);
    final before = await s.aiThumbnail(base, size: 640);
    final after = await s.aiThumbnail(current, size: 640);
    final plan = await AiService(settings, knowledge: await KnowledgeBase.load()).refine(
      beforeB64: before,
      afterB64: after,
      currentRecipe: current,
      request: aiRequest,
      followUp: followUp,
      stats: stats ?? await s.analyze(),
      maskTargets: _maskTargets,
    );
    final v = plan.variations.first;
    var r = v.toRecipe(current);
    r = await _finishAi(r, base, cleanOnly: aiRequest.trim().isEmpty && followUp.trim().isEmpty);
    aiRound++;
    final label = followUp.trim().isEmpty ? '다듬기' : followUp.trim();
    r['name'] = '$aiRound차 · ${label.length > 14 ? '${label.substring(0, 14)}…' : label}';
    if (v.reason.isNotEmpty) r['description'] = v.reason;
    final thumbs = await _thumbs([r]);
    aiThumbs = [...thumbs, ...aiThumbs];
    if (plan.analysis.isNotEmpty) aiAnalysis = plan.analysis;
    if (plan.knowledge.isNotEmpty) aiKnowledge = plan.knowledge;
    pickAiVariation(r);
  }

  /// Finishing pass on an AI edit, like a retoucher's last check: with no specific mood
  /// requested, effects that make a photo look processed (grain, glow, heavy matte,
  /// strong vignette, crunchy clarity) are kept to clean amounts; then the engine renders
  /// it and fixes clipped highlights, crushed shadows, over-saturated colors and skin.
  Future<Map<String, dynamic>> _finishAi(Map<String, dynamic> r, Map<String, dynamic> base, {required bool cleanOnly}) async {
    final s = session;
    if (s == null) return r;
    var out = cloneRecipe(r);
    if (cleanOnly) {
      const caps = {'grain': 0.0, 'halation': 0.0, 'bloom': 0.0, 'fade': 0.08, 'clarity': 0.35, 'texture': 0.3, 'dehaze': 0.3, 'sharpen': 0.3};
      caps.forEach((k, max) {
        if (getVal(out, k) > max) out[k] = max;
      });
      if (getVal(out, 'vignette') < -0.2) out['vignette'] = -0.2;
    }
    try {
      final res = await s.polish(out, base);
      final fixed = (res['recipe'] as Map).cast<String, dynamic>();
      final notes = (res['notes'] as List?)?.cast<String>() ?? const [];
      for (final k in ['name', 'category', 'description']) {
        fixed[k] = r[k];
      }
      if (notes.isNotEmpty) {
        final d = (r['description'] as String?) ?? '';
        fixed['description'] = '${d.isEmpty ? '' : '$d\n'}마무리: ${notes.join(' ')}';
      }
      out = fixed;
    } catch (_) {
      // The check is a refinement; the AI edit is still valid without it.
    }
    return out;
  }

  Future<void> _showAi(String analysis, List<Map<String, dynamic>> recipes, Map<String, dynamic> base) async {
    aiAnalysis = analysis;
    aiThumbs = await _thumbs(recipes);
    if (recipes.isNotEmpty) {
      _blendFrom = base;
      _blendTo = recipes.first;
      templateAmount = 1.0;
      activeTemplate = recipes.first['name'] as String?;
      setRecipe(recipes.first);
    }
    notifyListeners();
  }

  /// Pick one of the AI variations (keeps the strength slider working on it).
  void pickAiVariation(Map<String, dynamic> r) {
    final base = withGeometryOf(autoBase ?? emptyRecipe(), recipe);
    _blendFrom = base;
    _blendTo = withGeometryOf(r, recipe);
    templateAmount = 1.0;
    activeTemplate = r['name'] as String?;
    recipe = cloneRecipe(_blendTo!);
    _scheduleRender();
    commitHistory();
    notifyListeners();
  }

  // ---------- AI 코치 ----------

  CoachPlan? coachPlan;
  String coachRequest = '';

  /// The learning conversation (question, answer), oldest first.
  final coachLog = <(String, CoachPlan)>[];

  /// A tab the editor should switch to (by its rail label), set by the coach.
  String? requestTab;

  Future<void> runCoach(AiSettings settings, String request) async {
    final s = session;
    if (s == null) return;
    final img = await s.aiThumbnail(recipe, size: 640);
    final prompt = 'Photo statistics: ${jsonEncode(stats ?? await s.analyze())}\n'
        'Current slider values: ${jsonEncode(AiService.forPrompt(recipe))}\n'
        'Mask targets available on this PC: ${_maskTargets.join(', ')}\n'
        '${_coachHistory()}'
        'User: ${request.trim().isEmpty ? '이 사진을 더 좋게 만들려면 뭘 만져야 해요?' : request}';
    final j = await AiService(settings).askJson(coachPrompt, prompt, [img]);
    coachPlan = CoachPlan.fromJson(j);
    coachRequest = request;
    coachLog.add((request.trim().isEmpty ? '이 사진을 더 좋게 만들려면 뭘 만져야 해요?' : request.trim(), coachPlan!));
    notifyListeners();
  }

  /// The last few turns of the learning conversation, for follow-up questions.
  String _coachHistory() {
    if (coachLog.isEmpty) return '';
    final b = StringBuffer('Earlier in this conversation:\n');
    for (final (q, p) in coachLog.skip(coachLog.length > 4 ? coachLog.length - 4 : 0)) {
      b.writeln('User: $q');
      b.writeln('Coach: ${p.summary} ${p.concept} '
          '${p.steps.map((s) => '[${s.mask != null ? '${s.mask} mask ' : ''}${s.key}=${s.suggest.toStringAsFixed(2)}]').join(' ')}');
    }
    return b.toString();
  }

  void clearCoach() {
    coachLog.clear();
    coachPlan = null;
    notifyListeners();
  }

  /// Current value of a coach step's control (global slider, or the step's mask).
  double? coachCurrent(CoachStep step) {
    if (step.mask == null) return (recipe[step.key] as num?)?.toDouble() ?? 0;
    final m = masks.where((m) => m['coach_target'] == step.mask).firstOrNull;
    if (m == null) return null;
    return ((m['adjust'] as Map?)?[step.key] as num?)?.toDouble() ?? 0;
  }

  /// Take the user to the control of [step] and light it up (optionally setting the
  /// suggested starting value). The user moves it from there.
  void goToCoachStep(CoachStep step, {bool apply = false}) {
    if (step.mask != null) {
      // Reuse a mask on the same target, or make one.
      var i = masks.indexWhere((m) => m['coach_target'] == step.mask);
      if (i < 0) {
        final comp = switch (step.mask) {
          'top' => newComponent('linear'),
          'bottom' => {'type': 'linear', 'x0': 0.5, 'y0': 1.0, 'x1': 0.5, 'y1': 0.45, 'op': 'add'},
          'center' => {...newComponent('radial'), 'rx': 0.35, 'ry': 0.4, 'feather': 0.7},
          final t => newComponent(t!),
        };
        final list = [...masks.map(cloneRecipe), {'name': step.maskName ?? maskTypeNames[step.mask] ?? '마스크', 'components': [comp], 'adjust': <String, dynamic>{}, 'coach_target': step.mask}];
        if (_needsAi(step.mask!)) busyUntilRender('AI가 ${maskTypeNames[step.mask]}을(를) 찾는 중…');
        editGeometry((r) => r['masks'] = list, commit: true);
        i = list.length - 1;
      }
      selectedMask = i;
      selectedComp = 0;
      if (apply) editMask((m) => (m['adjust'] ??= <String, dynamic>{})[step.key] = step.suggest, commit: true);
    } else if (apply) {
      edit((r) => r[step.key] = step.suggest, commit: true);
    }
    requestTab = step.tab;
    coachScrollTo = step.label;
    coachHighlight.value = null;
    coachHighlight.value = step.label;
    _scheduleRender();
    notifyListeners();
  }

  Future<T?> withBusy<T>(String label, Future<T> Function() f) async {
    _setBusy(label);
    try {
      return await f();
    } catch (e) {
      error = '$e';
      return null;
    } finally {
      _setBusy(null);
    }
  }
}
