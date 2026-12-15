// Local AI models (subject, sky, erase): downloaded once into a folder on this PC and
// run by the engine offline. Nothing about the photo leaves the computer.

import 'dart:io';

import 'package:http/http.dart' as http;

import 'engine.dart';

class AiModel {
  const AiModel(this.key, this.file, this.url, this.label, this.mb);
  final String key;
  final String file;
  final String url;
  final String label;
  final int mb;
}

const aiModels = [
  AiModel('subject', 'isnet-general-use.onnx',
      'https://github.com/danielgatis/rembg/releases/download/v0.0.0/isnet-general-use.onnx', '피사체 인식', 170),
  AiModel('sky', 'skyseg.onnx', 'https://huggingface.co/JianyuanWang/skyseg/resolve/main/skyseg.onnx', '하늘 인식', 176),
  AiModel('erase', 'lama_fp32.onnx', 'https://huggingface.co/Carve/LaMa-ONNX/resolve/main/lama_fp32.onnx', 'AI 지우기', 208),
];

class ModelStore {
  // shortcut: Windows-only folder (~/.acg/models); use the app's support dir on Android.
  static String get dir {
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '.';
    return '$home${Platform.pathSeparator}.acg${Platform.pathSeparator}models';
  }

  static bool _init = false;

  /// Tell the engine where the models are; returns which are installed.
  static Map<String, bool> status() {
    if (!_init) {
      Directory(dir).createSync(recursive: true);
      engineSetModelDir(dir);
      _init = true;
    }
    return engineModels();
  }

  /// Download the models that are missing, reporting overall progress 0..1.
  static Future<void> download(List<String> keys, void Function(double p, String label) onProgress) async {
    status();
    final todo = [for (final m in aiModels) if (keys.contains(m.key) && status()[m.key] != true) m];
    final total = todo.fold<int>(0, (a, m) => a + m.mb) * 1024 * 1024;
    var done = 0;
    final client = http.Client();
    try {
      for (final m in todo) {
        final res = await client.send(http.Request('GET', Uri.parse(m.url)));
        if (res.statusCode != 200) throw Exception('${m.label} 모델을 받지 못했어요 (${res.statusCode})');
        final part = File('$dir${Platform.pathSeparator}${m.file}.part');
        final sink = part.openWrite();
        try {
          await for (final chunk in res.stream) {
            sink.add(chunk);
            done += chunk.length;
            onProgress((done / total).clamp(0.0, 1.0), m.label);
          }
        } finally {
          await sink.close();
        }
        await part.rename('$dir${Platform.pathSeparator}${m.file}');
      }
    } finally {
      client.close();
    }
    engineSetModelDir(dir); // re-scan, drops cached sessions
  }
}
