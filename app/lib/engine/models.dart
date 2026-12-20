// Local AI models (subject, sky, erase): downloaded once into a folder on this PC and
// run by the engine offline. Nothing about the photo leaves the computer.

import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

import 'package:http/http.dart' as http;

import 'engine.dart';

class AiModel {
  const AiModel(this.key, this.file, this.url, this.label, this.mb, this.bytes, this.sha256);
  final String key;
  final String file;
  final String url;
  final String label;
  final int mb;

  /// Exact size and SHA-256 of the file we tested with; anything else is rejected.
  final int bytes;
  final String sha256;
}

const aiModels = [
  AiModel('subject', 'isnet-general-use.onnx',
      'https://github.com/danielgatis/rembg/releases/download/v0.0.0/isnet-general-use.onnx', '피사체 인식', 170,
      178648008, '60920e99c45464f2ba57bee2ad08c919a52bbf852739e96947fbb4358c0d964a'),
  AiModel('sky', 'skyseg.onnx', 'https://huggingface.co/JianyuanWang/skyseg/resolve/main/skyseg.onnx', '하늘 인식', 168,
      175997079, 'ab9c34c64c3d821220a2886a4a06da4642ffa14d5b30e8d5339056a089aa1d39'),
  AiModel('erase', 'lama_fp32.onnx', 'https://huggingface.co/Carve/LaMa-ONNX/resolve/main/lama_fp32.onnx', 'AI 지우기', 198,
      208044816, '1faef5301d78db7dda502fe59966957ec4b79dd64e16f03ed96913c7a4eb68d6'),
  // Tap-to-select for AI erase (MobileSAM, Apache-2.0, samexporter export): encoder + decoder.
  AiModel('pick_encoder', 'mobile-sam-encoder.onnx', '$_samexporter/mobile_sam/mobile_sam.encoder.onnx', '영역 선택 (이미지)', 27,
      28157853, '8c1494f7dc70b61b15bc7ab8e4291804d47294d881da137b099b04c1776535dd'),
  AiModel('pick_decoder', 'mobile-sam-decoder.onnx', '$_samexporter/mobile_sam/mobile_sam.decoder.onnx', '영역 선택 (윤곽)', 16,
      16502895, '23c11087a0c1930d863ba37fdf0f2b0080f5a94269191f679ffd16b8415f0a38'),
  AiModel('depth', 'depth-anything-v2-small.onnx',
      'https://huggingface.co/onnx-community/depth-anything-v2-small/resolve/main/onnx/model.onnx', '거리 인식', 95,
      99060839, 'afb6a5c28f3b6bf1618c6e43f02073ef9dfdc70e937502d51603e57b0a1df10c'),
  AiModel('scene', 'segformer-b0-ade.onnx',
      'https://huggingface.co/Xenova/segformer-b0-finetuned-ade-512-512/resolve/main/onnx/model.onnx', '풍경 인식', 15,
      15335446, '3e5c18a4be395f16646438d54c42377ddc202edfa33d5eced0c9506de75c44c2'),
  AiModel('face', 'face-parsing-q.onnx',
      'https://huggingface.co/jonathandinu/face-parsing/resolve/main/onnx/model_quantized.onnx', '사람 세부 인식', 85,
      89439678, '5bab9bfb3cb979f3098ac3b934b1641dbf87f835e0b03c2ca6d88dcf18c83d27'),
  AiModel('upscale', 'realesrgan-x4plus.onnx',
      'https://huggingface.co/jonathanst29/tinier-upscale-models/resolve/899dc1e4b22bbf1955c2f1739c085edc080cb366/realesrgan-x4plus.onnx',
      'AI 화질', 64, 67051618, '4ed6a45a8185bde6c8d7c7790a6e80e3c5b9f608946f634021068dd0fd0473c8'),
  AiModel('upscale_fast', 'realesr-general-x4v3.onnx',
      'https://huggingface.co/jonathanst29/tinier-upscale-models/resolve/899dc1e4b22bbf1955c2f1739c085edc080cb366/realesr-general-x4v3.onnx',
      'AI 화질 빠른 모드', 5, 4866396, '924ebad6532777303582d4ce7811849b88869231a3ae7093e0f21200249df8d5'),
  // Photo search: SigLIP 2 base (Apache-2.0), multilingual image-text embeddings, int8.
  // Three files work together; `search` in the engine's status is true when all are here.
  AiModel('search_vision', 'siglip2-vision-int8.onnx', '$_siglip/onnx/vision_model_quantized.onnx', '사진 검색 (이미지)', 91,
      94553333, '5f2b401c1a4fc095702a5d45348e17ad46c4f87064085365b43c6e8eaa5c0070'),
  AiModel('search_text', 'siglip2-text-int8.onnx', '$_siglip/onnx/text_model_quantized.onnx', '사진 검색 (글)', 271,
      283438275, '3a0603d3a00c05a80a6ded4743c16aaac7b1e62cdcc7e362e7ce418659b96400'),
  AiModel('search_tokenizer', 'siglip2-tokenizer.json', '$_siglip/tokenizer.json', '사진 검색 (단어표)', 33,
      34363039, 'cb9140fae3ac5122c972d37adf83e1248471a38147ad76f8215c8872c6fd8322'),
];

const _samexporter = 'https://huggingface.co/nrl-ai/samexporter-onnx-models/resolve/5050a79cd4b912dd745fff83047c4ef6fbd97be5';

/// Both files of the tap-to-select model.
const pickModelKeys = ['pick_encoder', 'pick_decoder'];

const _siglip =
    'https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/resolve/dedd1e35000301332db9d8d769b3c0f9d5af72ad';

/// The files of the local photo-search model.
const searchModelKeys = ['search_vision', 'search_text', 'search_tokenizer'];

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
      engineSetLensDir([File(Platform.resolvedExecutable).parent.path, 'data', 'flutter_assets', 'assets', 'lensfun'].join(Platform.pathSeparator));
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
        // Only a byte-exact copy of the model we tested is used.
        final path = part.path;
        final ok = await part.length() == m.bytes &&
            await Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString()) == m.sha256;
        if (!ok) {
          await part.delete();
          throw Exception('${m.label} 모델 파일이 예상과 달라서 쓰지 않았어요');
        }
        await part.rename('$dir${Platform.pathSeparator}${m.file}');
      }
    } finally {
      client.close();
    }
    engineSetModelDir(dir); // re-scan, drops cached sessions
  }
}
