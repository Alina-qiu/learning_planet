import 'dart:typed_data';

import 'package:flutter/material.dart';
import '../domain/ocr_fields.dart';
import '../domain/review_answers.dart';

class OcrAnswerRepairScreen extends StatefulWidget {
  const OcrAnswerRepairScreen({
    required this.row,
    required this.onConfirm,
    super.key,
  });

  final Map<String, dynamic> row;
  final Future<void> Function(List<String>) onConfirm;

  @override
  State<OcrAnswerRepairScreen> createState() => _OcrAnswerRepairScreenState();
}

class _OcrAnswerRepairScreenState extends State<OcrAnswerRepairScreen> {
  late final Map<String, dynamic> metadata =
      widget.row['metadata'] as Map<String, dynamic>;
  late final Map<String, dynamic> config =
      metadata['config'] as Map<String, dynamic>;
  late final answers = TextEditingController(
    text: (config['answers'] as List).join('\n'),
  );
  String? error;
  bool saving = false;

  @override
  void dispose() {
    answers.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (saving) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final values = answers.text
          .split('\n')
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .toList();
      await widget.onConfirm(values);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          error = e.toString().replaceFirst('Bad state: ', '');
          saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final corrections = config['ocr_corrections'] as Map?;
    final raw = (metadata['recognition'] as Map?)?['text'];
    return Scaffold(
      appBar: AppBar(title: const Text('重新校对标准答案')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(config['prompt'] as String),
          ExpansionTile(
            title: const Text('查看原图、处理图和已校对文字'),
            children: [
              for (final (key, label) in [
                ('original', '原图'),
                ('processed', '处理图'),
              ])
                if (widget.row[key] case final Uint8List bytes) ...[
                  Text(label),
                  SizedBox(
                    height: 220,
                    child: InteractiveViewer(child: Image.memory(bytes)),
                  ),
                ],
              if (raw is String && raw.isNotEmpty)
                ListTile(
                  title: const Text('原始识别文字'),
                  subtitle: SelectableText(raw),
                ),
              if (corrections != null)
                for (final field in ocrFieldLabels.entries)
                  if ((corrections[field.key] as String? ?? '').isNotEmpty)
                    ListTile(
                      title: Text(field.value),
                      subtitle: SelectableText(
                        corrections[field.key] as String,
                      ),
                    ),
            ],
          ),
          TextField(
            controller: answers,
            minLines: 2,
            maxLines: 5,
            enabled: !saving,
            decoration: InputDecoration(
              labelText: '标准答案',
              helperText: '一行一个可接受答案，最多5行，每行最多$maxGradingAnswerCharacters字。',
              helperMaxLines: 3,
              errorText: error,
              errorMaxLines: 4,
            ),
          ),
          FilledButton(
            onPressed: saving ? null : _confirm,
            child: Text(saving ? '正在保存…' : '确认更正标准答案'),
          ),
        ],
      ),
    );
  }
}
