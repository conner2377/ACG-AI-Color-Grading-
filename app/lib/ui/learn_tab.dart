// AI와 함께 배우며 보정: the AI does not touch the photo. The user asks "~하려면 뭘 만져요?",
// the AI answers which sliders to move, by how much and why (plus the principle behind it),
// and the user drags them. They can then ask the AI to check what they did.

import 'package:flutter/material.dart';

import '../ai/ai_service.dart';
import 'ai_settings.dart';
import 'coach.dart';
import 'editor_controller.dart';
import 'widgets.dart';

class LearnPanel extends StatefulWidget {
  const LearnPanel(this.c, {super.key});
  final EditorController c;
  @override
  State<LearnPanel> createState() => _LearnPanelState();
}

class _LearnPanelState extends State<LearnPanel> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  AiSettings? _settings;

  EditorController get c => widget.c;

  static const photoQuick = ['하늘이 너무 하얘요', '얼굴이 어두워요', '전체가 칙칙해요', '너무 노래요', '배경이 너무 눈에 띄어요', '필름 느낌을 내려면?', '더 감성적으로 하려면?'];
  static const conceptQuick = ['하이라이트와 흰색 계열 차이는?', '색온도와 색조는 뭐가 달라요?', '대비와 부분 대비 차이는?', '생동감과 채도 차이는?', '디헤이즈는 언제 써요?'];
  static const reviewAsk = '제가 직접 움직여 봤어요. 지금 값이 괜찮은지 봐 주고, 더 고칠 점을 이유와 함께 알려주세요.';

  @override
  void initState() {
    super.initState();
    AiSettings.load().then((s) => mounted ? setState(() => _settings = s) : null);
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<bool> _ensureKey() async {
    final s = _settings;
    if (s == null) return false;
    if (s.apiKey.isEmpty) {
      final result = await showDialog<AiSettings>(context: context, builder: (_) => AiSettingsDialog(initial: s));
      if (result != null) {
        await result.save();
        setState(() => _settings = result);
      }
    }
    return (_settings?.apiKey ?? '').isNotEmpty;
  }

  Future<void> _ask([String? q]) async {
    if (c.session == null) {
      c.error = '먼저 사진을 열어 주세요';
      c.touch();
      return;
    }
    if (!await _ensureKey()) return;
    final text = (q ?? _input.text).trim();
    _input.clear();
    await c.withBusy('${_settings!.provider.label} · 어떤 값을 왜 만지면 되는지 보는 중…', () => c.runCoach(_settings!, text));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.animateTo(_scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    });
  }

  String _fmt(String key, double v) => key == 'exposure' ? '${v >= 0 ? '+' : ''}${v.toStringAsFixed(2)}' : '${(v * 100).round()}';

  Widget _intro() => Container(
        margin: const EdgeInsets.fromLTRB(12, 14, 12, 4),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0x33A59AE0), Color(0x0FA59AE0)]),
          borderRadius: BorderRadius.circular(radius),
        ),
        child: const Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Icon(Icons.school_outlined, size: 16, color: accent),
            SizedBox(width: 8),
            Text('묻고, 직접 움직이며 배워요', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
          ]),
          SizedBox(height: 6),
          Text(
            '"~하려고 하는데 뭘 만지면 돼요?"라고 물어보세요. AI가 어떤 슬라이더를 얼마나, 왜 움직이는지 원리와 함께 알려줘요. '
            '사진은 AI가 바꾸지 않아요. 직접 움직여 본 뒤 "제가 한 거 봐주세요"로 점검받을 수 있어요.',
            style: TextStyle(color: Colors.white70, fontSize: 12, height: 1.5),
          ),
          SizedBox(height: 6),
          Text('AI가 대신 보정해 주길 원하면 AI 탭이나 에이전트를 쓰세요.', style: TextStyle(color: textDim, fontSize: 11.5, height: 1.4)),
        ]),
      );

  Widget _chips(String title, List<String> items, bool busy) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(color: textDim, fontSize: 11.5, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final q in items)
              ActionChip(visualDensity: VisualDensity.compact, label: Text(q, style: const TextStyle(fontSize: 11.5)), onPressed: busy ? null : () => _ask(q)),
          ]),
        ]),
      );

  Widget _question(String q) => Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.fromLTRB(48, 14, 12, 0),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(color: selectedFill, borderRadius: BorderRadius.circular(14)),
          child: Text(q, style: const TextStyle(fontSize: 12.5, height: 1.4)),
        ),
      );

  Widget _step(CoachStep st, int i) {
    final cur = c.coachCurrent(st);
    final close = cur != null && (cur - st.suggest).abs() <= (st.key == 'exposure' ? 0.15 : 0.08);
    final where = '${st.tab} › ${st.mask != null ? '${st.maskName ?? EditorController.maskTypeNames[st.mask] ?? ''} › ' : ''}${st.label}';
    final help = sliderHelp[st.label];
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
      decoration: BoxDecoration(color: fieldColor, borderRadius: BorderRadius.circular(12)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Container(
            width: 20,
            height: 20,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: close ? const Color(0xFF6FCF97) : accent, shape: BoxShape.circle),
            child: close
                ? const Icon(Icons.check, size: 13, color: onAccent)
                : Text('${i + 1}', style: const TextStyle(color: onAccent, fontSize: 11, fontWeight: FontWeight.w800)),
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(where, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
        ]),
        Padding(
          padding: const EdgeInsets.only(top: 4, left: 28),
          child: Text.rich(TextSpan(style: readout.copyWith(fontSize: 11.5), children: [
            TextSpan(text: '지금 ${cur == null ? '–' : _fmt(st.key, cur)}', style: const TextStyle(color: textDim)),
            const TextSpan(text: '  →  ', style: TextStyle(color: textDim)),
            TextSpan(text: '추천 ${_fmt(st.key, st.suggest)}', style: const TextStyle(color: accent)),
            if (close) const TextSpan(text: '  ✓ 맞췄어요', style: TextStyle(color: Color(0xFF6FCF97))),
          ])),
        ),
        if (st.why.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 28),
            child: Text('왜? ${st.why}', style: const TextStyle(fontSize: 12, height: 1.5)),
          ),
        if (help != null)
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 28),
            child: Text('${st.label}란? $help', style: const TextStyle(color: textDim, fontSize: 11.5, height: 1.45)),
          ),
        Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          TextButton(onPressed: () => c.goToCoachStep(st), child: oneLine('직접 움직여 볼게요')),
          TextButton(onPressed: () => c.goToCoachStep(st, apply: true), child: oneLine('추천 값 넣고 보기')),
        ]),
      ]),
    );
  }

  Widget _answer(CoachPlan plan) => Container(
        margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(radius)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (plan.summary.isNotEmpty) Text(plan.summary, style: const TextStyle(fontSize: 13, height: 1.55)),
          if (plan.concept.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: accentDim, borderRadius: BorderRadius.circular(10)),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Icon(Icons.lightbulb_outline, size: 15, color: accent),
                const SizedBox(width: 8),
                Expanded(child: Text(plan.concept, style: const TextStyle(fontSize: 12, height: 1.5))),
              ]),
            ),
          ],
          for (var i = 0; i < plan.steps.length; i++) _step(plan.steps[i], i),
          if (plan.tip.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('팁: ${plan.tip}', style: const TextStyle(color: textDim, fontSize: 12, height: 1.45)),
          ],
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final busy = c.busy != null;
    final log = c.coachLog;
    return Column(children: [
      Expanded(
        child: ListView(controller: _scroll, padding: const EdgeInsets.only(bottom: 12), children: [
          _intro(),
          if (log.isEmpty) ...[
            _chips('이 사진에서 고민되는 것', photoQuick, busy),
            _chips('개념이 궁금해요', conceptQuick, busy),
          ],
          for (final (q, plan) in log) ...[_question(q), _answer(plan)],
          if (log.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: Wrap(spacing: 6, runSpacing: 6, children: [
                ActionChip(
                  avatar: const Icon(Icons.fact_check_outlined, size: 15),
                  visualDensity: VisualDensity.compact,
                  label: const Text('제가 한 거 봐주세요', style: TextStyle(fontSize: 11.5)),
                  onPressed: busy ? null : () => _ask(reviewAsk),
                ),
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  label: const Text('왜 그런지 더 자세히', style: TextStyle(fontSize: 11.5)),
                  onPressed: busy ? null : () => _ask('방금 설명을 원리부터 더 자세히, 예를 들어 설명해 주세요.'),
                ),
                ActionChip(
                  avatar: const Icon(Icons.refresh, size: 15),
                  visualDensity: VisualDensity.compact,
                  label: const Text('처음부터', style: TextStyle(fontSize: 11.5)),
                  onPressed: busy ? null : c.clearCoach,
                ),
              ]),
            ),
        ]),
      ),
      Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        decoration: const BoxDecoration(border: Border(top: BorderSide(color: borderColor))),
        child: TextField(
          controller: _input,
          minLines: 1,
          maxLines: 3,
          style: const TextStyle(fontSize: 13),
          onSubmitted: busy ? null : (_) => _ask(),
          decoration: InputDecoration(
            hintText: '예) 노을을 더 붉게 하려는데 뭘 만지면 돼요?',
            isDense: true,
            suffixIcon: IconButton(icon: const Icon(Icons.arrow_upward, size: 18), onPressed: busy ? null : () => _ask()),
          ),
        ),
      ),
    ]);
  }
}
