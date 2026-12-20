// The memo of one photo inside the photo info card: read it, fix it by hand, or let the
// AI write it now. Hand-edited memos are kept as they are (the AI never overwrites them).

import 'package:flutter/material.dart';

import '../ai/ai_service.dart';
import '../ui/widgets.dart';
import 'photo_search.dart';

class MemoSection extends StatefulWidget {
  const MemoSection({super.key, required this.path});
  final String path;

  @override
  State<MemoSection> createState() => _MemoSectionState();
}

class _MemoSectionState extends State<MemoSection> {
  bool busy = false;

  @override
  void initState() {
    super.initState();
    MemoStore.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  void _snack(String msg) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _ai() async {
    final settings = await AiSettings.load();
    if (settings.apiKey.isEmpty) {
      _snack('AI 키가 없어요. 보정 화면의 AI 설정에서 먼저 넣어 주세요.');
      return;
    }
    setState(() => busy = true);
    try {
      final n = await writeMemos(settings, [widget.path], onProgress: (_, _) {}, cancelled: () => !mounted);
      if (n == 0) _snack('AI가 메모를 쓰지 못했어요. 다시 해 주세요.');
    } catch (e) {
      _snack('AI 메모를 쓰지 못했어요: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _edit(PhotoMemo? m) async {
    final out = await showDialog<PhotoMemo>(context: context, builder: (_) => _MemoDialog(memo: m));
    if (out != null) await MemoStore.put(widget.path, out);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: MemoStore.changed,
        builder: (context, _, _) {
          final m = MemoStore.get(widget.path);
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.sticky_note_2_outlined, size: 14, color: accent),
              const SizedBox(width: 6),
              Text(m?.by == 'user' ? '메모 · 직접 씀' : '메모', style: const TextStyle(fontSize: 11, color: textDim, fontWeight: FontWeight.w700, letterSpacing: 0.4)),
              const Spacer(),
              if (busy)
                const Padding(padding: EdgeInsets.all(6), child: ApertureSpinner(size: 13))
              else ...[
                _SmallButton(icon: Icons.auto_awesome, tip: m == null ? 'AI로 메모 쓰기' : 'AI로 다시 쓰기', onTap: m?.by == 'user' ? null : _ai),
                _SmallButton(icon: Icons.edit_outlined, tip: '메모 고치기', onTap: () => _edit(m)),
              ],
            ]),
            const SizedBox(height: 4),
            if (m == null)
              const Text('아직 메모가 없어요. AI로 쓰거나 직접 적으면 검색에 쓰여요.', style: TextStyle(fontSize: 12, color: textDim, height: 1.45))
            else ...[
              if (m.memo.isNotEmpty) SelectableText(m.memo, style: const TextStyle(fontSize: 12.5, height: 1.5)),
              if (m.tags.isNotEmpty) ...[
                const SizedBox(height: 6),
                Wrap(spacing: 4, runSpacing: 4, children: [
                  for (final t in m.tags)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(color: accentDim, borderRadius: BorderRadius.circular(20)),
                      child: Text(t, style: const TextStyle(fontSize: 11, color: accent)),
                    ),
                ]),
              ],
              if (m.text.isNotEmpty) ...[
                const SizedBox(height: 6),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Padding(padding: EdgeInsets.only(top: 2), child: Icon(Icons.text_fields, size: 13, color: textDim)),
                  const SizedBox(width: 5),
                  Expanded(child: SelectableText(m.text, style: const TextStyle(fontSize: 12, color: textDim, height: 1.4))),
                ]),
              ],
            ],
          ]);
        },
      );
}

class _SmallButton extends StatelessWidget {
  const _SmallButton({required this.icon, required this.tip, this.onTap});
  final IconData icon;
  final String tip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tip,
        child: InkWell(
          borderRadius: BorderRadius.circular(100),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(5),
            child: Icon(icon, size: 15, color: onTap == null ? textDim.withValues(alpha: 0.35) : textDim),
          ),
        ),
      );
}

class _MemoDialog extends StatefulWidget {
  const _MemoDialog({this.memo});
  final PhotoMemo? memo;

  @override
  State<_MemoDialog> createState() => _MemoDialogState();
}

class _MemoDialogState extends State<_MemoDialog> {
  late final memo = TextEditingController(text: widget.memo?.memo ?? '');
  late final tags = TextEditingController(text: widget.memo?.tags.join(', ') ?? '');
  late final text = TextEditingController(text: widget.memo?.text ?? '');

  @override
  void dispose() {
    memo.dispose();
    tags.dispose();
    text.dispose();
    super.dispose();
  }

  PhotoMemo _result() => PhotoMemo(
        memo: memo.text.trim(),
        tags: [for (final t in tags.text.split(RegExp(r'[,，\n]'))) if (t.trim().isNotEmpty) t.trim()],
        text: text.text.trim(),
        by: 'user',
      );

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('사진 메모'),
        content: SizedBox(
          width: 440,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: memo,
              autofocus: true,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(labelText: '설명', hintText: '예: 언리얼엔진 시험 문제를 설명하는 슬라이드 화면'),
            ),
            const SizedBox(height: 12),
            TextField(controller: tags, decoration: const InputDecoration(labelText: '키워드 (쉼표로 구분)', hintText: '구름, 하늘, 노을')),
            const SizedBox(height: 12),
            TextField(controller: text, minLines: 1, maxLines: 3, decoration: const InputDecoration(labelText: '사진 속 글자')),
            const SizedBox(height: 10),
            const Text('직접 고친 메모는 AI가 다시 쓰지 않아요. 모두 비우고 저장하면 메모가 지워져요.', style: TextStyle(fontSize: 12, color: textDim)),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(context, _result()), child: const Text('저장')),
        ],
      );
}
