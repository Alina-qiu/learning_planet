const ocrFieldLabels = <String, String>{
  'prompt': '题干',
  'options': '选项',
  'answer': '图片中的作答',
  'annotation': '批注',
};

const _headingNames =
    '题干|题目|问题|选项|参考答案|标准答案|正确答案|学生答案|学生作答|我的答案|答案解析|答案|作答|教师批注|老师批注|批注|点评|解析|question|options|answer|annotation|comment';
const _closingBrackets = {'【': '】', '[': ']', '［': '］'};
final _tokens = RegExp(
  // Skip quoted examples, even when the quoted heading follows wide spacing.
  r'''“[^”]*(?:”|$)|‘[^’]*(?:’|$)|「[^」]*(?:」|$)|『[^』]*(?:』|$)|《[^》]*(?:》|$)|"[^"]*(?:"|$)|(?<![a-z0-9])'[^']*(?:'|$)|'''
  r'(?<open>[【\[［])\s*(?<framed>'
  '$_headingNames'
  r')\s*(?<close>[】\]］])(?:\s*[:：])?|'
  r'(?<plain>'
  '$_headingNames'
  r')\s*[:：]',
  caseSensitive: false,
);
final _option = RegExp(r'^\s*[A-HＡ-Ｈ][.．、)）]\s*');
final _columnGap = RegExp(r'(?:\s\s|[\t　])$');
final _sentenceEnd = RegExp(r'[?？!！。；;]$');
final _numericEnd = RegExp(r'[0-9０-９]$');

String _section(String name) => switch (name.toLowerCase()) {
  '题干' || '题目' || '问题' || 'question' => 'prompt',
  '选项' || 'options' => 'options',
  '教师批注' ||
  '老师批注' ||
  '批注' ||
  '点评' ||
  '答案解析' ||
  '解析' ||
  'annotation' ||
  'comment' => 'annotation',
  _ => 'answer',
};

/// Local layout hints only: every unlabelled line is retained. Neither answer
/// recognition nor a layout hint authorizes a grading answer.
Map<String, dynamic> structureQuestionOcr(Map<String, dynamic> raw) {
  final lines = (raw['lines'] as List? ?? []).whereType<Map>().toList();
  final fullText = raw['text'] as String? ?? '';
  String normalize(String text) => text.replaceAll(RegExp(r'\s+'), '');
  final useLines =
      lines.isNotEmpty &&
      (fullText.isEmpty ||
          normalize(
                lines
                    .map((line) => line['text'] is String ? line['text'] : '')
                    .join('\n'),
              ) ==
              normalize(fullText));
  final source = useLines
      ? lines
      : fullText.split('\n').map((s) => {'text': s}).toList();
  final texts = {for (final key in ocrFieldLabels.keys) key: <String>[]};
  final indices = {for (final key in ocrFieldLabels.keys) key: <int>[]};
  final confidence = {for (final key in ocrFieldLabels.keys) key: <double?>[]};
  var section = 'prompt';
  for (var i = 0; i < source.length; i++) {
    final line = source[i], text = line['text'];
    if (text is! String || text.trim().isEmpty) continue;
    final optionLine = _option.hasMatch(text);
    if (optionLine) section = 'options';
    void add(String value) {
      texts[section]!.add(value);
      if (indices[section]!.lastOrNull == i) return;
      indices[section]!.add(i);
      final score = line['confidence'];
      confidence[section]!.add(
        score is num && score.isFinite && score >= 0 && score <= 1
            ? score.toDouble()
            : null,
      );
    }

    var start = 0;
    for (final token in _tokens.allMatches(text)) {
      final frame = token.namedGroup('open');
      final name = token.namedGroup('framed') ?? token.namedGroup('plain');
      if (name == null ||
          (frame != null &&
              token.namedGroup('close') != _closingBrackets[frame])) {
        continue;
      }
      final prefix = text.substring(start, token.start);
      final content = prefix.trimRight();
      final lineStart = start == 0 && content.isEmpty;
      final afterChoiceOrAnswer =
          (start > 0 || optionLine) &&
          (section == 'options' || section == 'answer') &&
          (_numericEnd.hasMatch(content) || content.length < prefix.length);
      // Plain colon headings apply only at the start of a physical line.
      // Inside prose, require a matched frame and a visible column boundary.
      final inlineHeading =
          frame != null &&
          (_columnGap.hasMatch(prefix) ||
              _sentenceEnd.hasMatch(content) ||
              afterChoiceOrAnswer ||
              (start > 0 && content.isEmpty));
      if (!lineStart && !inlineHeading) continue;
      if (!lineStart) add(start == 0 ? content : content.trimLeft());
      section = _section(name);
      start = token.end;
    }
    add(start == 0 ? text : text.substring(start).trimLeft());
  }
  return {
    ...raw,
    'field_schema': 1,
    'field_method': 'explicit-labels-v3',
    'field_line_source': useLines ? 'lines' : 'text',
    'fields': {
      for (final key in ocrFieldLabels.keys)
        key: {
          'text': texts[key]!.join('\n').trim(),
          'line_indices': indices[key],
          'confidence':
              confidence[key]!.isEmpty || confidence[key]!.contains(null)
              ? null
              : confidence[key]!.cast<double>().reduce((a, b) => a < b ? a : b),
        },
    },
  };
}

Map<String, dynamic> questionOcrFields(Map<String, dynamic> raw) =>
    Map<String, dynamic>.from(
      (raw['field_schema'] == 1 && raw['fields'] is Map
              ? raw['fields']
              : structureQuestionOcr(raw)['fields'])
          as Map,
    );

String composeOcrQuestion(Map<String, dynamic> fields) => [
  (fields['prompt'] as String? ?? '').trim(),
  (fields['options'] as String? ?? '').trim(),
].where((text) => text.isNotEmpty).join('\n');
