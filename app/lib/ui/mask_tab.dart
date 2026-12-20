// 부분 보정 (masks) and AI 지우기 (erase): the side panels and the canvas drawn over the
// photo (mask overlay, gradient handles, brush painting).

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../engine/geo.dart';
import '../engine/models.dart';
import 'editor_controller.dart';
import 'widgets.dart';

const _maskIcons = {
  'subject': Icons.person_outline,
  'sky': Icons.cloud_outlined,
  'background': Icons.landscape_outlined,
  'linear': Icons.gradient,
  'radial': Icons.radio_button_unchecked,
  'brush': Icons.brush_outlined,
  'object': Icons.crop_free,
  'color': Icons.colorize_outlined,
  'luminance': Icons.brightness_6_outlined,
  'depth': Icons.filter_center_focus,
  'landscape': Icons.terrain_outlined,
  'person': Icons.face_retouching_natural,
};

const _opNames = {'add': '더하기', 'subtract': '빼기', 'intersect': '겹치는 곳만'};

/// Card asking to download the local AI models [keys].
class ModelCard extends StatelessWidget {
  const ModelCard({super.key, required this.c, required this.keys, required this.text});
  final EditorController c;
  final List<String> keys;
  final String text;
  @override
  Widget build(BuildContext context) {
    final missing = [for (final m in aiModels) if (keys.contains(m.key) && c.models[m.key] != true) m];
    if (missing.isEmpty) return const SizedBox.shrink();
    final mb = missing.fold<int>(0, (a, m) => a + m.mb);
    final p = c.modelProgress;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(radius)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.download_for_offline_outlined, color: accent, size: 20),
          const SizedBox(width: 8),
          const Expanded(child: Text('AI 모델이 필요해요', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14))),
          Text('약 $mb MB', style: readout.copyWith(fontSize: 11.5, color: textDim)),
        ]),
        const SizedBox(height: 6),
        Text(text, style: const TextStyle(color: textDim, fontSize: 12, height: 1.45)),
        const SizedBox(height: 10),
        if (p != null) ...[
          LinearProgressIndicator(value: p, color: accent, backgroundColor: fieldColor, minHeight: 4, borderRadius: BorderRadius.circular(4)),
          const SizedBox(height: 6),
          Text('${c.modelLabel} 받는 중… ${(p * 100).round()}%', style: const TextStyle(color: textDim, fontSize: 11.5)),
        ] else
          SizedBox(width: double.infinity, child: GradientButton(label: '한 번만 받기', icon: Icons.download, onPressed: () => c.downloadModels(keys))),
      ]),
    );
  }
}

/// A one-line pill button that never wraps (shrinks the label instead).
class PillButton extends StatelessWidget {
  const PillButton({super.key, required this.label, required this.icon, this.onTap, this.selected = false});
  final String label;
  final IconData icon;
  final VoidCallback? onTap;
  final bool selected;
  @override
  Widget build(BuildContext context) => Material(
        color: selected ? accentDim : fieldColor,
        borderRadius: BorderRadius.circular(100),
        child: InkWell(
          borderRadius: BorderRadius.circular(100),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 16, color: selected ? accent : Colors.white70),
              const SizedBox(width: 6),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(label, maxLines: 1, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: selected ? accent : null)),
                ),
              ),
            ]),
          ),
        ),
      );
}

Widget _grid(List<Widget> children) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: LayoutBuilder(builder: (context, box) {
        final w = (box.maxWidth - 8) / 2;
        return Wrap(spacing: 8, runSpacing: 8, children: [for (final c in children) SizedBox(width: w, child: c)]);
      }),
    );

class MaskPanel extends StatelessWidget {
  const MaskPanel(this.c, {super.key});
  final EditorController c;

  Widget _slider(String label, String key, {double min = -1, double max = 1, String Function(double)? display, Gradient? track}) {
    final adj = (c.currentMask?['adjust'] as Map?)?.cast<String, dynamic>() ?? const {};
    return AdjustSlider(
      label: label,
      value: (adj[key] as num?)?.toDouble() ?? 0,
      min: min,
      max: max,
      display: display,
      track: track,
      onChanged: (v) => c.editMaskAdjust((m) => (m['adjust'] ??= <String, dynamic>{})[key] = v),
      onChangeEnd: (_) => c.commitHistory(),
    );
  }

  /// Color-grading wheel of the mask as two sliders (hue, strength).
  List<Widget> _wheel(String label, String key) {
    final w = ((c.currentMask?['adjust'] as Map?)?[key] as Map?) ?? const {};
    void set(String f, double v) => c.editMaskAdjust((m) {
          final adj = (m['adjust'] ??= <String, dynamic>{}) as Map;
          adj[key] = {...((adj[key] as Map?) ?? const {}), f: v};
        });
    return [
      AdjustSlider(
        label: '$label 색',
        value: (w['hue'] as num?)?.toDouble() ?? 0,
        min: 0,
        max: 360,
        reset: 0,
        display: (v) => '${v.round()}°',
        track: const LinearGradient(colors: [Colors.red, Colors.yellow, Colors.green, Colors.cyan, Colors.blue, Color(0xFFFF00FF), Colors.red]),
        onChanged: (v) => set('hue', v),
        onChangeEnd: (_) => c.commitHistory(),
      ),
      AdjustSlider(
        label: '$label 세기',
        value: (w['sat'] as num?)?.toDouble() ?? 0,
        min: 0,
        max: 1,
        reset: 0,
        onChanged: (v) => set('sat', v),
        onChangeEnd: (_) => c.commitHistory(),
      ),
    ];
  }

  Widget _compSlider(String label, String key, double def, {double min = 0, double max = 1}) => AdjustSlider(
        label: label,
        value: (c.currentComp?[key] as num?)?.toDouble() ?? def,
        min: min,
        max: max,
        reset: def,
        display: (v) => '${(v * 100).round()}',
        onChanged: (v) => c.editComp({key: v}),
        onChangeEnd: (_) => c.commitHistory(),
      );

  Future<void> _addMenu(BuildContext context, {required bool component}) async {
    final ops = component ? ['add', 'subtract', 'intersect'] : ['add'];
    final pick = await showModalBottomSheet<(String, String)>(
      context: context,
      backgroundColor: surfaceColor,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final op in ops) ...[
              Text(component ? '영역 ${_opNames[op]}' : '새 마스크', style: const TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final e in EditorController.maskTypeNames.entries)
                  PillButton(label: e.value, icon: _maskIcons[e.key]!, onTap: () => Navigator.pop(ctx, (e.key, op))),
              ]),
              const SizedBox(height: 14),
            ],
          ]),
        ),
      ),
    );
    if (pick == null) return;
    if (component) {
      c.addComponent(pick.$1, pick.$2);
    } else {
      c.addMask(pick.$1);
    }
  }

  @override
  Widget build(BuildContext context) {
    final masks = c.masks;
    final m = c.currentMask;
    final comps = (m?['components'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
    final comp = c.currentComp;
    return ListView(padding: const EdgeInsets.only(bottom: 24), children: [
      ModelCard(c: c, keys: const ['subject', 'sky', 'depth', 'scene', 'face'], text: '피사체·하늘·배경·물체·거리·풍경·사람 세부를 자동으로 고르려면 PC에서 돌아가는 작은 AI 모델이 필요해요. 사진은 밖으로 나가지 않아요. 그라디언트, 브러시, 색·밝기 범위는 모델 없이 바로 쓸 수 있어요.'),
      const PanelLabel('새 마스크'),
      _grid([
        for (final e in EditorController.maskTypeNames.entries)
          PillButton(label: e.value, icon: _maskIcons[e.key]!, onTap: () => c.addMask(e.key)),
      ]),
      if (masks.isNotEmpty) ...[
        PanelLabel('마스크 ${masks.length}개',
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              const Text('영역 표시', style: TextStyle(fontSize: 12, color: textDim)),
              Switch(value: c.showMaskOverlay, onChanged: c.setMaskOverlay),
            ])),
        for (var i = 0; i < masks.length; i++) _MaskRow(c: c, index: i),
      ],
      if (m != null) ...[
        PanelLabel('영역', trailing: TextButton.icon(onPressed: () => _addMenu(context, component: true), icon: const Icon(Icons.add, size: 16), label: const Text('영역 더하기·빼기'))),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Wrap(spacing: 6, runSpacing: 6, children: [
            for (var i = 0; i < comps.length; i++)
              InputChip(
                selected: comp == comps[i],
                onSelected: (_) {
                  c.selectedComp = i;
                  c.touch();
                },
                avatar: Icon(_maskIcons[comps[i]['type']] ?? Icons.layers, size: 16),
                label: Text('${EditorController.maskTypeNames[comps[i]['type']] ?? ''}${i == 0 ? '' : ' · ${_opNames[comps[i]['op'] ?? 'add']}'}',
                    style: const TextStyle(fontSize: 12)),
                onDeleted: comps.length > 1 ? () => c.removeComponent(i) : null,
              ),
          ]),
        ),
        SwitchListTile(
          dense: true,
          title: const Text('반전 (선택한 곳 말고 나머지)', style: TextStyle(fontSize: 13)),
          value: m['invert'] == true,
          onChanged: (v) => c.editMask((m) => m['invert'] = v, commit: true),
        ),
        if (comp?['type'] == 'brush') ..._brushControls(c, eraser: true),
        if (comp?['type'] == 'color') ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Row(children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.white24),
                  color: Color.from(alpha: 1, red: (comp!['r'] as num).toDouble(), green: (comp['g'] as num).toDouble(), blue: (comp['b'] as num).toDouble()),
                ),
              ),
              const SizedBox(width: 10),
              const Expanded(child: Text('사진에서 고르고 싶은 색을 눌러요.', style: TextStyle(color: textDim, fontSize: 11.5))),
            ]),
          ),
          _compSlider('범위 (좁게 ↔ 넓게)', 'range', 0.4),
        ],
        if (comp?['type'] == 'landscape' || comp?['type'] == 'person')
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              for (final e in (comp!['type'] == 'person' ? EditorController.personParts : EditorController.landscapeParts).entries)
                ChoiceChip(
                  label: Text(e.value, maxLines: 1),
                  selected: comp['part'] == e.key,
                  onSelected: (_) {
                    c.editComp({'part': e.key}, commit: true);
                    c.editMask((m) => m['name'] = e.value);
                  },
                ),
            ]),
          ),
        if (comp?['type'] == 'depth') ...[
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text('0은 가장 먼 곳, 100은 가장 가까운 곳이에요.', style: TextStyle(color: textDim, fontSize: 11.5)),
          ),
          _compSlider('먼 쪽 끝', 'lo', 0.6),
          _compSlider('가까운 쪽 끝', 'hi', 1.0),
          _compSlider('경계 부드럽게', 'feather', 0.1, max: 0.5),
        ],
        if (comp?['type'] == 'luminance') ...[
          _compSlider('가장 어두운 쪽', 'lo', 0.6),
          _compSlider('가장 밝은 쪽', 'hi', 1.0),
          _compSlider('경계 부드럽게', 'feather', 0.1, max: 0.5),
        ],
        if (comp?['type'] == 'object')
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Text('고르고 싶은 물건을 사진 위에서 네모로 감싸듯 끌어 주세요. 안에서 AI가 물건만 골라요.', style: TextStyle(color: textDim, fontSize: 11.5)),
          ),
        if (comp?['type'] == 'linear' || comp?['type'] == 'radial' || comp?['type'] == 'brush')
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
                switch (comp?['type']) {
                  'linear' => '사진 위의 두 점을 끌어서 방향과 길이를 바꿔요. 첫 점 쪽이 가장 강해요.',
                  'radial' => '가운데 점으로 옮기고, 오른쪽·위 점으로 크기를 바꿔요.',
                  _ => '사진 위를 칠하세요. "지우개"로 칠한 곳을 덜어낼 수 있어요.',
                },
                style: const TextStyle(color: textDim, fontSize: 11.5)),
          ),
        if (comp?['type'] == 'radial')
          AdjustSlider(
            label: '경계 부드럽게',
            value: (comp!['feather'] as num?)?.toDouble() ?? 0.5,
            min: 0,
            max: 1,
            reset: 0.5,
            onChanged: (v) {
              c.showMaskOverlay = true;
              c.editMask((m) => (m['components'] as List)[c.selectedComp]['feather'] = v);
            },
            onChangeEnd: (_) => c.commitHistory(),
          ),
        AdjustSlider(
          label: '마스크 세기',
          value: (m['amount'] as num?)?.toDouble() ?? 1,
          min: 0,
          max: 1,
          reset: 1,
          display: (v) => '${(v * 100).round()}%',
          onChanged: (v) => c.editMaskAdjust((m) => m['amount'] = v),
          onChangeEnd: (_) => c.commitHistory(),
        ),
        // The red area hides while you adjust, so the real result shows.
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
          child: Row(children: [
            Expanded(
              child: PillButton(
                label: c.showMaskOverlay ? '영역 숨기기' : '영역 보기',
                icon: c.showMaskOverlay ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                selected: c.showMaskOverlay,
                onTap: () => c.setMaskOverlay(!c.showMaskOverlay),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(child: GradientButton(label: '완료', icon: Icons.check, onPressed: () => c.selectMask(null))),
          ]),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 2, 16, 0),
          child: Text('값을 바꾸면 빨간 영역 표시는 자동으로 숨겨져요. "완료"를 누르면 이 마스크를 닫고 사진 전체를 봐요.',
              style: TextStyle(color: textDim, fontSize: 11.5)),
        ),
        const PanelLabel('빛'),
        _slider('노출', 'exposure', min: -3, max: 3, display: (v) => '${v >= 0 ? '+' : ''}${v.toStringAsFixed(2)}'),
        _slider('대비', 'contrast'),
        _slider('하이라이트', 'highlights'),
        _slider('섀도우', 'shadows'),
        _slider('흰색 계열', 'whites'),
        _slider('검정 계열', 'blacks'),
        const PanelLabel('색'),
        _slider('색온도', 'temperature', track: tempGradient),
        _slider('색조', 'tint', track: tintGradient),
        _slider('생동감', 'vibrance'),
        _slider('채도', 'saturation'),
        _slider('색상 (색 바꾸기)', 'hue', min: -45, max: 45, display: (v) => '${v.round()}°'),
        const PanelLabel('디테일'),
        _slider('텍스처', 'texture'),
        _slider('부분 대비 (클래리티)', 'clarity'),
        _slider('디헤이즈', 'dehaze'),
        _slider('선명하게', 'sharpen', min: 0, max: 1),
        _slider('노이즈 줄이기', 'noise_reduction', min: 0, max: 1),
        const PanelLabel('컬러 그레이딩'),
        ..._wheel('어두운 곳', 'grade_shadows'),
        ..._wheel('중간 톤', 'grade_midtones'),
        ..._wheel('밝은 곳', 'grade_highlights'),
      ] else if (masks.isEmpty)
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 18, 16, 0),
          child: Text('사진의 한 부분만 따로 보정해요. 예: 인물은 밝게, 배경은 어둡고 차갑게, 하늘만 진하게.\n'
              'AI 보정을 쓰면 AI가 필요한 마스크를 알아서 만들기도 해요.',
              style: TextStyle(color: textDim, fontSize: 12, height: 1.5)),
        ),
    ]);
  }
}

List<Widget> _brushControls(EditorController c, {required bool eraser}) => [
      if (eraser)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Row(children: [
            Expanded(child: PillButton(label: '칠하기', icon: Icons.brush_outlined, selected: !c.brushErase, onTap: () { c.brushErase = false; c.touch(); })),
            const SizedBox(width: 8),
            Expanded(child: PillButton(label: '지우개', icon: Icons.auto_fix_normal_outlined, selected: c.brushErase, onTap: () { c.brushErase = true; c.touch(); })),
          ]),
        ),
      AdjustSlider(
        label: '브러시 크기',
        value: c.brushSize,
        min: 0.001,
        max: 0.05,
        reset: 0.008,
        display: (v) => '${(v * 100).toStringAsFixed(1)}%',
        onChanged: (v) { c.brushSize = v; c.touch(); },
        onChangeEnd: (_) {},
      ),
      if (eraser) ...[
        AdjustSlider(
          label: '경계 부드럽게',
          value: c.brushFeather,
          min: 0,
          max: 1,
          reset: 0.5,
          onChanged: (v) { c.brushFeather = v; c.touch(); },
          onChangeEnd: (_) {},
        ),
        AdjustSlider(
          label: '흐름 (한 번에 칠하는 양)',
          value: c.brushFlow,
          min: 0.1,
          max: 1,
          reset: 1,
          display: (v) => '${(v * 100).round()}%',
          onChanged: (v) { c.brushFlow = v; c.touch(); },
          onChangeEnd: (_) {},
        ),
      ],
    ];

class _MaskRow extends StatelessWidget {
  const _MaskRow({required this.c, required this.index});
  final EditorController c;
  final int index;
  @override
  Widget build(BuildContext context) {
    final m = c.masks[index];
    final sel = c.selectedMask == index;
    final type = ((m['components'] as List?)?.firstOrNull as Map?)?['type'] as String?;
    final hidden = m['hidden'] == true;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      decoration: BoxDecoration(
        color: sel ? raisedColor : cardColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: sel ? accent : Colors.transparent, width: 1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => c.selectMask(sel ? null : index),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
          child: Row(children: [
            Icon(_maskIcons[type] ?? Icons.layers_outlined, size: 18, color: sel ? accent : textDim),
            const SizedBox(width: 10),
            Expanded(
              child: Text('${m['name'] ?? '마스크'}${m['by_ai'] == true ? ' · AI' : ''}',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            ),
            IconButton(
              tooltip: hidden ? '보이기' : '잠깐 끄기',
              icon: Icon(hidden ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18, color: textDim),
              onPressed: () {
                final prev = c.selectedMask;
                c.selectedMask = index;
                c.editMask((m) => m['hidden'] = !hidden, commit: true);
                c.selectedMask = prev;
              },
            ),
            IconButton(
              tooltip: '삭제',
              icon: const Icon(Icons.delete_outline, size: 18, color: textDim),
              onPressed: () => c.deleteMask(index),
            ),
          ]),
        ),
      ),
    );
  }
}

class ErasePanel extends StatelessWidget {
  const ErasePanel(this.c, {super.key});
  final EditorController c;
  @override
  Widget build(BuildContext context) {
    final layers = c.eraseLayers;
    final ready = c.models['erase'] == true;
    return ListView(padding: const EdgeInsets.only(bottom: 24), children: [
      ModelCard(c: c, keys: const ['erase', ...pickModelKeys], text: '지우기와 "눌러서 고르기"는 PC에서 돌아가는 AI 모델로 해요. 사진은 밖으로 나가지 않아요.'),
      // Short honest note: this is the one tool that makes new pixels.
      Container(
        margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(color: fieldColor, borderRadius: BorderRadius.circular(10)),
        child: const Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.info_outline, size: 15, color: textDim),
          SizedBox(width: 8),
          Expanded(
            child: Text('채운 부분은 AI가 새로 만든 픽셀이라, 크게 확대하면 디테일이 원본과 조금 다를 수 있어요.',
                style: TextStyle(color: textDim, fontSize: 11.5, height: 1.45)),
          ),
        ]),
      ),
      const PanelLabel('지우는 방식'),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
        child: Row(children: [
          Expanded(child: PillButton(label: '눌러서 고르기', icon: Icons.touch_app_outlined, selected: c.eraseMode == 'object', onTap: () => c.setEraseMode('object'))),
          const SizedBox(width: 8),
          Expanded(child: PillButton(label: '직접 칠하기', icon: Icons.brush_outlined, selected: c.eraseMode == 'brush', onTap: () => c.setEraseMode('brush'))),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        child: Row(children: [
          Expanded(child: PillButton(label: '복구 브러시', icon: Icons.healing_outlined, selected: c.eraseMode == 'heal', onTap: () => c.setEraseMode('heal'))),
          const SizedBox(width: 8),
          Expanded(child: PillButton(label: '복제 브러시', icon: Icons.content_copy_outlined, selected: c.eraseMode == 'clone', onTap: () => c.setEraseMode('clone'))),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        child: OutlinedButton.icon(onPressed: c.healSpots, icon: const Icon(Icons.blur_on, size: 16), label: oneLine('먼지·잡티 자동으로 찾아 지우기')),
      ),
      if (c.eraseFindObject) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
          child: Row(children: [
            Expanded(child: PillButton(label: '영역 더하기', icon: Icons.add_circle_outline, selected: !c.pickSubtract, onTap: () { c.pickSubtract = false; c.touch(); })),
            const SizedBox(width: 8),
            Expanded(child: PillButton(label: '영역 빼기', icon: Icons.remove_circle_outline, selected: c.pickSubtract, onTap: () { c.pickSubtract = true; c.touch(); })),
          ]),
        ),
        if (c.hasPick)
          Container(
            margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: raisedColor, borderRadius: BorderRadius.circular(12), border: Border.all(color: accent)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('표시된 영역을 지울까요?', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
              const SizedBox(height: 4),
              const Text('더 누르면 영역이 넓어지고, "영역 빼기"나 오른쪽 클릭으로 누르면 그 부분이 빠져요.',
                  style: TextStyle(color: textDim, fontSize: 11.5, height: 1.4)),
              const SizedBox(height: 10),
              Row(children: [
                Expanded(child: GradientButton(label: '지우기', icon: Icons.auto_fix_high_outlined, onPressed: () => c.resolvePick(true))),
                const SizedBox(width: 8),
                IconButton(tooltip: '마지막 점 취소', icon: const Icon(Icons.undo, size: 18, color: textDim), onPressed: c.undoPickPoint),
                Expanded(child: OutlinedButton(onPressed: () => c.resolvePick(false), child: oneLine('다시 고르기'))),
              ]),
            ]),
          ),
      ],
      if (c.erasePending != null)
        Container(
          margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: raisedColor, borderRadius: BorderRadius.circular(12), border: Border.all(color: accent)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('표시된 것을 지울까요?', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
            const SizedBox(height: 10),
            Row(children: [
              Expanded(child: GradientButton(label: '지우기', icon: Icons.healing_outlined, onPressed: () => c.resolveEraseObject(true))),
              const SizedBox(width: 8),
              Expanded(child: OutlinedButton(onPressed: () => c.resolveEraseObject(false), child: oneLine('취소'))),
            ]),
          ]),
        ),
      if (!c.eraseFindObject || !c.pickReady) ...[
        const PanelLabel('브러시'),
        ..._brushControls(c, eraser: false),
      ],
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
        child: Text(
            c.eraseMode == 'heal'
                ? '고칠 곳을 칠하면 옆의 깨끗한 곳을 가져와 밝기·색을 맞춰 덮어요. 점선 원을 끌어 가져올 곳을 바꿀 수 있어요. (AI 모델 없이 돼요)'
                : c.eraseMode == 'clone'
                    ? '칠한 곳에 옆 부분을 그대로 복사해요. 점선 원을 끌어 가져올 곳을 바꿀 수 있어요. (AI 모델 없이 돼요)'
                    : !ready
                        ? '모델을 받으면 바로 쓸 수 있어요.'
                        : c.eraseFindObject
                            ? c.pickReady
                                ? '지우고 싶은 물건을 한 번 누르거나 대충 그어 주세요. AI가 윤곽을 딱 잡아 보여줘요.'
                                : '위에서 영역 선택 모델을 받으면 눌러서 고를 수 있어요. 지금은 물건 위를 슥 칠하면 AI가 찾아 보여줘요.'
                            : '지우고 싶은 곳을 칠하고 손을 떼면 바로 지워져요. 작은 브러시로 가장자리까지 덮어 주세요.',
            style: const TextStyle(color: textDim, fontSize: 12)),
      ),
      if (layers.isNotEmpty) ...[
        PanelLabel('지운 곳 ${layers.length}개'),
        for (var i = 0; i < layers.length; i++)
          GestureDetector(
            onTap: () {
              c.selectedErase = c.selectedErase == i ? null : i;
              c.touch();
            },
            child: Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
            decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.selectedErase == i ? accent : Colors.transparent)),
            padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
            child: Row(children: [
              Icon(layers[i]['source'] == null ? Icons.auto_fix_high_outlined : layers[i]['heal'] == true ? Icons.healing_outlined : Icons.content_copy_outlined,
                  size: 18, color: accent),
              const SizedBox(width: 10),
              Expanded(
                  child: Text(
                      '${layers[i]['spot'] == true ? '먼지·잡티' : layers[i]['source'] == null ? '지우기' : layers[i]['heal'] == true ? '복구' : '복제'} ${i + 1}',
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
              if (layers[i]['source'] == null)
                IconButton(
                  tooltip: '다른 결과 보기 (${((layers[i]['variant'] as num?)?.toInt() ?? 0) + 1}/3)',
                  icon: const Icon(Icons.autorenew, size: 18, color: textDim),
                  onPressed: () {
                    c.busyUntilRender('AI가 다르게 채워 보는 중…');
                    c.editErase(i, (l) => l['variant'] = (((l['variant'] as num?)?.toInt() ?? 0) + 1) % 3);
                  },
                ),
              IconButton(
                tooltip: layers[i]['hidden'] == true ? '다시 적용' : '잠깐 끄기',
                icon: Icon(layers[i]['hidden'] == true ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18, color: textDim),
                onPressed: () => c.editErase(i, (l) => l['hidden'] = l['hidden'] != true),
              ),
              IconButton(tooltip: '삭제', icon: const Icon(Icons.delete_outline, size: 18, color: textDim), onPressed: () => c.editErase(i, null)),
            ]),
          )),
      ],
    ]);
  }
}

/// Drawn over the photo while the mask or erase tool is open.
class MaskCanvas extends StatefulWidget {
  const MaskCanvas({super.key, required this.c, required this.image, required this.erase});
  final EditorController c;
  final ui.Image image;
  final bool erase;
  @override
  State<MaskCanvas> createState() => _MaskCanvasState();
}

class _MaskCanvasState extends State<MaskCanvas> {
  List<Offset> _stroke = []; // framed 0..1
  Offset? _boxStart, _boxEnd; // framed 0..1, while drawing an object box
  String? _handle;
  Offset? _hover;

  EditorController get c => widget.c;

  GeoMap get _geo => GeoMap(c.recipe, (c.session?.width ?? 1).toDouble(), (c.session?.height ?? 1).toDouble());

  bool get _painting => widget.erase || c.currentComp?['type'] == 'brush';

  /// Erase tab, "tap to select": taps and rough strokes become selection points.
  bool get _pickMode => widget.erase && c.eraseFindObject && c.pickReady;
  /// While dragging the heal / clone source: how far it moved on screen.
  Offset? _sourceDrag;

  /// The selected heal / clone layer: (its strokes' center + offset, on screen; radius).
  (Offset, double, int, List<double>)? _sourceInfo(Rect rect) {
    final i = c.selectedErase;
    final layers = c.eraseLayers;
    if (!widget.erase || i == null || i >= layers.length) return null;
    final l = layers[i];
    final off = l['source'];
    if (off is! List || l['hidden'] == true) return null;
    final strokes = (l['strokes'] as List).cast<Map>();
    var sx = 0.0, sy = 0.0, n = 0, r = 0.0;
    for (final st in strokes) {
      r = math.max(r, (st['radius'] as num).toDouble());
      for (final p in (st['points'] as List)) {
        sx += (p[0] as num).toDouble();
        sy += (p[1] as num).toDouble();
        n++;
      }
    }
    if (n == 0) return null;
    final g = _geo;
    final o = [(off[0] as num).toDouble(), (off[1] as num).toDouble()];
    final f = g.toFramed(Offset(sx / n + o[0], sy / n + o[1]));
    final screen = Offset(rect.left + f.dx * rect.width, rect.top + f.dy * rect.height) + (_sourceDrag ?? Offset.zero);
    return (screen, r * g.longSideInFramedWidths * rect.width, i, o);
  }

  (Offset, double)? _source(Rect rect) {
    final s = _sourceInfo(rect);
    return s == null ? null : (s.$1, s.$2);
  }

  void _dropSource(Rect rect) {
    final info = _sourceInfo(rect);
    final moved = _sourceDrag;
    _sourceDrag = null;
    if (info == null || moved == null || moved.distance < 1) {
      setState(() {});
      return;
    }
    // Screen delta -> photo-coordinate delta, through the framing.
    final g = _geo;
    final before = info.$1 - moved;
    Offset toSrc(Offset p) => g.toSource(Offset((p.dx - rect.left) / rect.width, (p.dy - rect.top) / rect.height));
    final d = toSrc(info.$1) - toSrc(before);
    c.setEraseSource(info.$3, [info.$4[0] + d.dx, info.$4[1] + d.dy]);
    setState(() {});
  }

  bool get _boxing => !widget.erase && c.currentComp?['type'] == 'object';
  bool get _picking => !widget.erase && c.currentComp?['type'] == 'color';

  /// Pick the color under a framed point of the displayed photo for a color-range mask.
  Future<void> _pick(Offset n) async {
    final img = widget.image;
    final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null || !mounted) return;
    // Average a small square so noise doesn't decide the color.
    final cx = (n.dx * img.width).round(), cy = (n.dy * img.height).round();
    final rgb = [0.0, 0.0, 0.0];
    var count = 0;
    for (var y = cy - 2; y <= cy + 2; y++) {
      for (var x = cx - 2; x <= cx + 2; x++) {
        if (x < 0 || y < 0 || x >= img.width || y >= img.height) continue;
        final o = (y * img.width + x) * 4;
        for (var k = 0; k < 3; k++) {
          rgb[k] += data.getUint8(o + k) / 255;
        }
        count++;
      }
    }
    if (count == 0) return;
    c.editComp({'r': rgb[0] / count, 'g': rgb[1] / count, 'b': rgb[2] / count}, commit: true);
  }

  /// Handles of the selected gradient, in framed 0..1 coordinates.
  Map<String, Offset> _handles() {
    final comp = c.currentComp;
    if (widget.erase || comp == null) return const {};
    final g = _geo;
    double n(String k) => (comp[k] as num?)?.toDouble() ?? 0;
    if (comp['type'] == 'linear') {
      return {'p0': g.toFramed(Offset(n('x0'), n('y0'))), 'p1': g.toFramed(Offset(n('x1'), n('y1')))};
    }
    if (comp['type'] == 'radial') {
      final a = n('angle') * math.pi / 180;
      final iw = c.session!.width.toDouble(), ih = c.session!.height.toDouble();
      final l = math.max(iw, ih);
      // Axis ends in source space (rotation in long-side units, like the engine).
      Offset end(double rx, double ry) {
        final px = rx * math.cos(a) - ry * math.sin(a), py = rx * math.sin(a) + ry * math.cos(a);
        return Offset(n('cx') + px * l / iw, n('cy') + py * l / ih);
      }

      return {
        'c': g.toFramed(Offset(n('cx'), n('cy'))),
        'rx': g.toFramed(end(n('rx') * iw / l, 0)),
        'ry': g.toFramed(end(0, -n('ry') * ih / l)),
      };
    }
    return const {};
  }

  void _drag(String h, Offset framed, {bool commit = false}) {
    final s = _geo.toSource(framed);
    c.showMaskOverlay = true;
    c.editMask((m) {
      final comp = (m['components'] as List)[c.selectedComp.clamp(0, (m['components'] as List).length - 1)] as Map;
      switch (h) {
        case 'p0':
          comp['x0'] = s.dx;
          comp['y0'] = s.dy;
        case 'p1':
          comp['x1'] = s.dx;
          comp['y1'] = s.dy;
        case 'c':
          comp['cx'] = s.dx.clamp(-0.5, 1.5);
          comp['cy'] = s.dy.clamp(-0.5, 1.5);
        case 'rx' || 'ry':
          final iw = c.session!.width.toDouble(), ih = c.session!.height.toDouble();
          final l = math.max(iw, ih);
          final dx = (s.dx - (comp['cx'] as num)) * iw / l, dy = (s.dy - (comp['cy'] as num)) * ih / l;
          final d = math.sqrt(dx * dx + dy * dy);
          if (h == 'rx') {
            comp['rx'] = (d * l / iw).clamp(0.01, 2.0);
            comp['angle'] = math.atan2(dy, dx) * 180 / math.pi;
          } else {
            comp['ry'] = (d * l / ih).clamp(0.01, 2.0);
          }
      }
    }, commit: commit);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final iw = widget.image.width.toDouble(), ih = widget.image.height.toDouble();
      final scale = math.min(box.maxWidth / iw, box.maxHeight / ih);
      final rect = Rect.fromLTWH((box.maxWidth - iw * scale) / 2, (box.maxHeight - ih * scale) / 2, iw * scale, ih * scale);
      Offset toN(Offset p) => Offset((p.dx - rect.left) / rect.width, (p.dy - rect.top) / rect.height);
      final handles = _handles();
      final brushPx = _pickMode ? 3.0 : c.brushSize * _geo.longSideInFramedWidths * rect.width;
      final g0 = _geo;
      Offset toScreen(Offset framed) => Offset(rect.left + framed.dx * rect.width, rect.top + framed.dy * rect.height);
      final picks = _pickMode
          ? [for (final p in c.pickPoints) (toScreen(g0.toFramed(Offset(p[0], p[1]))), p[2] > 0.5)]
          : const <(Offset, bool)>[];
      List<double> srcPt(Offset local) {
        final o = g0.toSource(toN(local));
        return [o.dx, o.dy];
      }

      return MouseRegion(
        cursor: _painting || _boxing || _picking ? SystemMouseCursors.precise : SystemMouseCursors.basic,
        onHover: (e) => setState(() => _hover = e.localPosition),
        onExit: (_) => setState(() => _hover = null),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (d) {
            if (_picking) _pick(toN(d.localPosition));
            if (_pickMode) c.addPickPoints([srcPt(d.localPosition)]);
          },
          onSecondaryTapUp: (d) {
            if (_pickMode) c.addPickPoints([srcPt(d.localPosition)], subtract: true);
          },
          onPanStart: (d) {
            final p = d.localPosition;
            _handle = null;
            final src = _source(rect);
            if (src != null && (src.$1 - p).distance < math.max(18, src.$2)) {
              _sourceDrag = Offset.zero;
              setState(() {});
              return;
            }
            for (final e in handles.entries) {
              final hp = Offset(rect.left + e.value.dx * rect.width, rect.top + e.value.dy * rect.height);
              if ((hp - p).distance < 18) _handle = e.key;
            }
            if (_handle == null && _painting && (widget.erase || c.currentMask != null)) _stroke = [toN(p)];
            if (_handle == null && _boxing) _boxStart = _boxEnd = toN(p);
            setState(() {});
          },
          onPanUpdate: (d) {
            final p = d.localPosition;
            if (_sourceDrag != null) {
              setState(() => _sourceDrag = _sourceDrag! + d.delta);
              return;
            }
            if (_handle != null) {
              _drag(_handle!, toN(p));
            } else if (_boxStart != null) {
              _boxEnd = toN(p);
            } else if (_stroke.isNotEmpty) {
              // Keep points about a quarter brush apart.
              final last = Offset(rect.left + _stroke.last.dx * rect.width, rect.top + _stroke.last.dy * rect.height);
              if ((p - last).distance > math.max(2, brushPx * 0.25)) _stroke.add(toN(p));
            }
            setState(() => _hover = p);
          },
          onPanEnd: (_) {
            if (_sourceDrag != null) {
              _dropSource(rect);
              return;
            }
            if (_handle != null) {
              c.commitHistory();
            } else if (_boxStart != null) {
              final g = _geo;
              final a = g.toSource(_boxStart!), b = g.toSource(_boxEnd!);
              _boxStart = _boxEnd = null;
              if ((a - b).distance > 0.01) {
                c.busyUntilRender('AI가 물체를 찾는 중…');
                c.editComp({
                  'x0': math.min(a.dx, b.dx), 'y0': math.min(a.dy, b.dy),
                  'x1': math.max(a.dx, b.dx), 'y1': math.max(a.dy, b.dy),
                }, commit: true);
              }
            } else if (_stroke.isNotEmpty) {
              final g = _geo;
              final pts = [for (final s in _stroke) g.toSource(s)].map((o) => [o.dx, o.dy]).toList();
              if (widget.erase) {
                if (_pickMode) {
                  c.addPickPoints(EditorController.strokeSamples(pts));
                } else if (c.eraseMode == 'heal' || c.eraseMode == 'clone') {
                  c.addRetouch(pts, heal: c.eraseMode == 'heal');
                } else if (c.models['erase'] == true && c.eraseFindObject && c.models['subject'] == true) {
                  c.proposeEraseObject(pts);
                } else if (c.models['erase'] == true) {
                  c.addErase(pts);
                } else {
                  c.setError('먼저 오른쪽에서 AI 지우기 모델을 받아 주세요');
                }
              } else {
                c.addMaskStroke(pts);
              }
            }
            _handle = null;
            setState(() => _stroke = []);
          },
          child: CustomPaint(
            size: Size(box.maxWidth, box.maxHeight),
            painter: _MaskPainter(
              rect: rect,
              overlay: widget.erase ? c.erasePendingOverlay : c.maskOverlay,
              handles: handles,
              linear: c.currentComp?['type'] == 'linear' && !widget.erase,
              box: _boxStart != null ? Rect.fromPoints(_boxStart!, _boxEnd!) : null,
              stroke: _stroke,
              brushPx: brushPx,
              hover: _painting && !_pickMode ? _hover : null,
              picks: picks,
              erase: widget.erase,
              source: _source(rect),
            ),
          ),
        ),
      );
    });
  }
}

class _MaskPainter extends CustomPainter {
  _MaskPainter({
    required this.rect,
    required this.overlay,
    required this.handles,
    required this.linear,
    required this.box,
    required this.stroke,
    required this.brushPx,
    required this.hover,
    required this.erase,
    this.source,
    this.picks = const [],
  });
  final (Offset, double)? source;
  /// Tap-to-select points on screen (true = add, false = remove).
  final List<(Offset, bool)> picks;
  final Rect rect;
  final ui.Image? overlay;
  final Map<String, Offset> handles;
  final bool linear;
  final Rect? box;
  final List<Offset> stroke;
  final double brushPx;
  final Offset? hover;
  final bool erase;

  Offset _p(Offset n) => Offset(rect.left + n.dx * rect.width, rect.top + n.dy * rect.height);

  @override
  void paint(Canvas canvas, Size size) {
    final o = overlay;
    if (o != null) {
      canvas.drawImageRect(o, Rect.fromLTWH(0, 0, o.width.toDouble(), o.height.toDouble()), rect, Paint()..filterQuality = FilterQuality.medium);
    }
    if (stroke.isNotEmpty) {
      final paint = Paint()
        ..color = (erase ? const Color(0xFFFF4060) : accent).withValues(alpha: 0.45)
        ..strokeWidth = brushPx * 2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      final path = Path()..moveTo(_p(stroke.first).dx, _p(stroke.first).dy);
      for (final s in stroke.skip(1)) {
        path.lineTo(_p(s).dx, _p(s).dy);
      }
      if (stroke.length == 1) path.lineTo(_p(stroke.first).dx + 0.1, _p(stroke.first).dy);
      canvas.drawPath(path, paint);
    }
    final bx = box;
    if (bx != null) {
      canvas.drawRect(Rect.fromPoints(_p(bx.topLeft), _p(bx.bottomRight)), Paint()..style = PaintingStyle.stroke..color = accent..strokeWidth = 1.5);
    }
    final h = hover;
    if (h != null) {
      canvas.drawCircle(h, brushPx, Paint()..style = PaintingStyle.stroke..color = Colors.white70..strokeWidth = 1.2);
    }
    for (final (p, add) in picks) {
      canvas.drawCircle(p, 8, Paint()..color = Colors.black45);
      canvas.drawCircle(p, 7, Paint()..color = add ? Colors.white : const Color(0xFFFF4060));
      canvas.drawCircle(p, 4.5, Paint()..color = add ? accent : Colors.white);
      if (!add) canvas.drawLine(p - const Offset(3, 0), p + const Offset(3, 0), Paint()..color = const Color(0xFFFF4060)..strokeWidth = 1.8);
    }
    final src = source;
    if (src != null) {
      // Heal / clone source: dashed circle.
      final dash = Paint()..style = PaintingStyle.stroke..color = Colors.white..strokeWidth = 1.5;
      for (var a = 0.0; a < math.pi * 2; a += math.pi / 8) {
        canvas.drawArc(Rect.fromCircle(center: src.$1, radius: src.$2), a, math.pi / 14, false, dash);
      }
      canvas.drawCircle(src.$1, 3, Paint()..color = Colors.white);
    }
    if (linear && handles.length == 2) {
      final a = _p(handles['p0']!), b = _p(handles['p1']!);
      final line = Paint()..color = Colors.white70..strokeWidth = 1.2;
      canvas.drawLine(a, b, line);
      // Lines across the start (full effect) and end (no effect) of the gradient.
      final d = b - a;
      final n = d.distance < 1e-3 ? const Offset(1, 0) : Offset(-d.dy, d.dx) / d.distance * 2000;
      canvas.drawLine(a - n, a + n, line);
      canvas.drawLine(b - n, b + n, Paint()..color = Colors.white38..strokeWidth = 1);
    }
    if (handles.containsKey('c')) {
      final cpt = _p(handles['c']!), rx = _p(handles['rx']!), ry = _p(handles['ry']!);
      final ax = rx - cpt, ay = ry - cpt;
      final path = Path();
      for (var i = 0; i <= 64; i++) {
        final t = i / 64 * 2 * math.pi;
        final q = cpt + ax * math.cos(t) + ay * math.sin(t);
        i == 0 ? path.moveTo(q.dx, q.dy) : path.lineTo(q.dx, q.dy);
      }
      canvas.drawPath(path, Paint()..style = PaintingStyle.stroke..color = Colors.white70..strokeWidth = 1.2);
    }
    for (final e in handles.values) {
      final q = _p(e);
      canvas.drawCircle(q, 7, Paint()..color = Colors.white);
      canvas.drawCircle(q, 4.5, Paint()..color = accent);
    }
  }

  @override
  bool shouldRepaint(_MaskPainter old) => true;
}
