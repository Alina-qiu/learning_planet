import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/features/wrong_questions/domain/ocr_fields.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_question_editor.dart';

Map<String, dynamic> ocrSample() => structureQuestionOcr({
  'text': '题目：2+2=?\nA.3\nB.4\n学生作答：3\n批注：再算一次',
  'lines': [
    {'text': '题目：2+2=?', 'confidence': 0.95},
    {'text': 'A.3', 'confidence': 0.92},
    {'text': 'B.4', 'confidence': 0.7},
    {'text': '学生作答：3', 'confidence': null},
    {'text': '批注：再算一次', 'confidence': 0.8},
  ],
});
const overallConfirmation = '我已逐项核对原图、所有题目文字（含低置信/未知置信内容）及标准答案';
Future<void> seeOcr(
  WidgetTester tester,
  Finder finder, {
  double delta = 240,
}) async {
  await tester.scrollUntilVisible(
    finder,
    delta,
    scrollable: find.byType(Scrollable).first,
    maxScrolls: 50,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

void main() {
  test(
    'Android ML Kit overlapping album rows share one printed response and retain both source lines',
    () {
      final lines = [
        {
          'text': '【题干】计算3+5x3',
          'box': [174, 208, 651, 255],
          'confidence': 0.6850141882896423,
        },
        {
          'text': '【选项】A. 18 B.20 【作答】18',
          'box': [152, 358, 846, 408],
          'confidence': 0.6545138955116272,
        },
        {
          'text': '【作答】18 【解析】先乘后加',
          'box': [625, 357, 1242, 411],
          'confidence': 0.7237723469734192,
        },
        {
          'text': '再检查个位',
          'box': [148, 484, 383, 531],
          'confidence': 0.7367187738418579,
        },
      ];
      final original = lines.map((line) => line['text']).join('\n');
      final result = structureQuestionOcr({'text': original, 'lines': lines});
      final fields = questionOcrFields(result);
      expect(result['lines'], lines);
      expect(result['text'], original);
      expect(fields['answer'], {
        'text': '18',
        'line_indices': [1, 2],
        'confidence': 0.6545138955116272,
      });
      expect(fields['annotation']['text'], '先乘后加\n再检查个位');
      expect(
        composeOcrQuestion({
          for (final key in ocrFieldLabels.keys) key: fields[key]['text'],
        }),
        '计算3+5x3\nA. 18 B.20',
      );
    },
  );
  test(
    'equal values on separate rows or without exact labelled overlap remain separate',
    () {
      const left = [152, 358, 846, 408], right = [625, 357, 1242, 411];
      for (final (box, second) in <(List<int>?, String)>[
        ([625, 407, 1242, 461], '【作答】18'),
        ([850, 357, 1467, 411], '【作答】18'),
        ([844, 357, 1461, 411], '【作答】18'),
        (null, '【作答】18'),
        ([625, 357, 1242], '【作答】18'),
        (right, '18'),
        (right, '【学生答案】18'),
      ]) {
        final fields = questionOcrFields(
          structureQuestionOcr({
            'lines': [
              {'text': '【选项】A. 18 B.18 【作答】18', 'box': left},
              {'text': '$second  【解析】再算', 'box': box},
            ],
          }),
        );
        expect(fields['options']['text'], 'A. 18 B.18');
        expect(fields['answer']['text'], '18\n18', reason: '$box, $second');
      }
    },
  );
  test(
    'inline worksheet columns keep the response and explanation out of the exercise',
    () {
      const lines = [
        '【题目】6 × 3 + 2 等于几？',
        '【选项】A. 18    B. 20   【作答】18   【解析】先乘后加',
      ];
      final original = [
        {
          'text': lines.first,
          'confidence': 0.95,
          'box': [0, 0, 10, 10],
        },
        {
          'text': lines.last,
          'confidence': 0.61,
          'box': [0, 11, 80, 22],
        },
      ];
      final raw = structureQuestionOcr({
        'text': lines.join('\n'),
        'lines': original,
      });
      final fields = questionOcrFields(raw);
      expect(raw['text'], lines.join('\n'));
      expect(raw['lines'], original);
      expect(raw['field_method'], 'explicit-labels-v3');
      expect(fields['prompt']['text'], '6 × 3 + 2 等于几？');
      expect(fields['options']['text'], 'A. 18    B. 20');
      expect(fields['answer']['text'], '18');
      expect(fields['annotation']['text'], '先乘后加');
      for (final key in ['options', 'answer', 'annotation']) {
        expect(fields[key]['line_indices'], [1]);
        expect(fields[key]['confidence'], 0.61);
      }
      expect(
        composeOcrQuestion({
          for (final key in ocrFieldLabels.keys) key: fields[key]['text'],
        }),
        '6 × 3 + 2 等于几？\nA. 18    B. 20',
      );
    },
  );
  test(
    'tightly marked question, numeric choices, units and multiline continuation retain punctuation',
    () {
      const lines = [
        '【题目】货架上有12.5米布，',
        '又放入0.75米。共多少米？［选项］Ａ．12.75米　Ｂ．13.25米 【学生作答】12.75米 【批注】重算，',
        '请写单位。',
      ];
      final fields = questionOcrFields(
        structureQuestionOcr({
          'text': lines.join('\n'),
          'lines': [
            for (final line in lines) {'text': line, 'confidence': null},
          ],
        }),
      );
      expect(fields['prompt']['text'], '货架上有12.5米布，\n又放入0.75米。共多少米？');
      expect(fields['prompt']['line_indices'], [0, 1]);
      expect(fields['options']['text'], 'Ａ．12.75米　Ｂ．13.25米');
      expect(fields['answer']['text'], '12.75米');
      expect(fields['annotation']['text'], '重算，\n请写单位。');
      expect(fields['annotation']['line_indices'], [1, 2]);
      expect(fields['annotation']['confidence'], isNull);
      final sameLine = questionOcrFields(
        structureQuestionOcr({'text': '题目：2+3？【选项】A.4 B.5【作答】4【解析】应相加'}),
      );
      expect(sameLine['options']['text'], 'A.4 B.5');
      expect(sameLine['answer']['text'], '4');
      expect(sameLine['annotation']['text'], '应相加');
    },
  );
  test(
    'quoted headings, narrative references and incomplete brackets remain in the stem',
    () {
      const stem =
          '请解释词条2【答案】的含义。句子里的【答案】是原文。“请写  【作答】4”中的数字是什么？\n'
          'Compare "A.1  [Answer] 2"; read 《【答案解析】》 and \'x? [answer] 2\'.\n'
          'Choose  an answer: blue, red or yellow.\n'
          '下文提到  答案：这是词语。\n'
          '答案可能有多个，文中的答案：是词语。请保留  [批注】及说明。';
      final raw = structureQuestionOcr({'text': '【题目】$stem\n学生作答：2'});
      final fields = questionOcrFields(raw);
      expect(fields['prompt']['text'], stem);
      expect(fields['answer']['text'], '2');
      expect(fields['annotation']['text'], isEmpty);
    },
  );
  test(
    'a saved older grouping is kept even when its raw text now has recognizable columns',
    () {
      const old = {
        'text': '题目：2+2？  【作答】3',
        'field_schema': 1,
        'field_method': 'explicit-labels-v2',
        'fields': {
          'prompt': {
            'text': '2+2？  【作答】3',
            'line_indices': [0],
            'confidence': 0.95,
          },
        },
      };
      expect(questionOcrFields(old), old['fields']);
    },
  );
  test(
    'bracketed headings on a printed math question identify all four fields',
    () {
      const lines = [
        '【题目】6 × 3 + 2 等于几？',
        '【选项】A. 18    B. 20',
        '【作答】18',
        '【批注】先乘后加',
      ];
      final raw = structureQuestionOcr({
        'text': lines.join('\n'),
        'lines': [
          for (var i = 0; i < lines.length; i++)
            {'text': lines[i], 'confidence': i == 3 ? null : 0.9},
        ],
      });
      final fields = questionOcrFields(raw);
      const expected = ['6 × 3 + 2 等于几？', 'A. 18    B. 20', '18', '先乘后加'];
      for (final (i, key) in ocrFieldLabels.keys.indexed) {
        expect(fields[key]['text'], expected[i], reason: key);
        expect(fields[key]['line_indices'], [i]);
        expect(fields[key]['confidence'], i == 3 ? null : 0.9);
      }
      expect(raw['text'], lines.join('\n'));
      expect((raw['lines'] as List).map((line) => line['text']), lines);
    },
  );
  test('only paired known headings can omit the colon', () {
    const prompt = '【选词填空】填入词语\n[答案】在下文\n答案可能有多个\n句子里的【答案】是原文';
    final fields = questionOcrFields({
      'text': '$prompt\n[ options ] A. 猫\n［ 我的答案 ］：猫\n【 批注 】\n再读一遍',
    });
    expect(fields['prompt']['text'], prompt);
    expect(fields['options']['text'], 'A. 猫');
    expect(fields['answer']['text'], '猫');
    expect(fields['annotation']['text'], '再读一遍');
    expect(fields['annotation']['line_indices'], [6, 7]);
  });
  test(
    'school worksheet labels distinguish the student response from the explanation',
    () {
      for (final (student, explanation) in [
        ('学生作答：四', '【答案解析】两数相加'),
        ('［学生作答］四', '答案解析：两数相加'),
      ]) {
        const prompt = '题目：三加二等于几？\n学生作答前请读题\n答案解析在下一页';
        final fields = questionOcrFields({
          'text': '$prompt\n选项：A. 四  B. 五\n$student\n$explanation',
        });
        expect(fields['prompt']['text'], '三加二等于几？\n学生作答前请读题\n答案解析在下一页');
        expect(fields['options']['text'], 'A. 四  B. 五');
        expect(fields['answer']['text'], '四');
        expect(fields['annotation']['text'], '两数相加');
        expect(fields['answer']['line_indices'], [4]);
        expect(fields['annotation']['line_indices'], [5]);
      }
    },
  );
  test(
    'partial OCR line arrays fall back to all raw text without dropping unknown content',
    () {
      final raw = structureQuestionOcr({
        'text': '题目：完整题目\n答案：4\n批注：漏行',
        'lines': [
          {'text': '题目：完整题目', 'confidence': 0.99},
        ],
      });
      expect(raw['field_line_source'], 'text');
      final fields = questionOcrFields(raw);
      expect(fields['answer']['text'], '4');
      expect(fields['annotation']['text'], '漏行');
      expect(fields['prompt']['confidence'], null);
    },
  );
  test(
    'explicit labels split four fields and preserve source text indices and weakest line confidence',
    () {
      final value = ocrSample(), fields = questionOcrFields(value);
      expect(fields['prompt']['text'], '2+2=?');
      expect(fields['options']['text'], 'A.3\nB.4');
      expect(fields['answer']['text'], '3');
      expect(fields['annotation']['text'], '再算一次');
      expect(fields['options']['confidence'], 0.7);
      expect(fields['answer']['confidence'], null);
      expect(fields['options']['line_indices'], [1, 2]);
      expect(value['text'], contains('学生作答：3'));
      expect(
        composeOcrQuestion({
          for (final key in ocrFieldLabels.keys) key: fields[key]['text'],
        }),
        '2+2=?\nA.3\nB.4',
      );
    },
  );
  test(
    'unlabelled and continuation lines are retained without inventing confidence or semantic answers',
    () {
      final fields = questionOcrFields({
        'text': '没有标签的题目\n继续题目\n答案：\n4\n批注：字迹不清\n再检查',
      });
      expect(fields['prompt']['text'], '没有标签的题目\n继续题目');
      expect(fields['answer']['text'], '4');
      expect(fields['annotation']['text'], '字迹不清\n再检查');
      expect(fields['prompt']['confidence'], null);
      expect(
        questionOcrFields({'text': '这句话中的答案：只是题干的一部分'})['answer']['text'],
        '',
      );
    },
  );
  test(
    'English labels full width options and invalid confidence remain conservative',
    () {
      final fields = questionOcrFields({
        'lines': [
          {'text': 'Question: Choose', 'confidence': 1.2},
          {'text': 'Ａ．cat', 'confidence': 0.9},
          {'text': 'Answer: A', 'confidence': double.nan},
          {'text': 'Comment: check again', 'confidence': 0.3},
        ],
      });
      expect(fields['prompt']['text'], 'Choose');
      expect(fields['options']['text'], 'Ａ．cat');
      expect(fields['answer']['confidence'], null);
      expect(fields['prompt']['confidence'], null);
    },
  );
  test(
    'stored field schema is reused without reclassifying original source',
    () {
      const source = '【题目】3＋4\n【答案】8';
      const raw = {
        'text': source,
        'field_schema': 1,
        'field_method': 'explicit-labels-v1',
        'fields': {
          'prompt': {
            'text': source,
            'line_indices': [0, 1],
          },
          'options': {'text': ''},
          'answer': {'text': ''},
          'annotation': {'text': ''},
        },
      };
      expect(questionOcrFields(raw), raw['fields']);
      final fresh = structureQuestionOcr({'text': source});
      expect(questionOcrFields(fresh)['answer']['text'], '8');
      expect(questionOcrFields(raw)['answer']['text'], '');
      expect(
        composeOcrQuestion({
          'prompt': '  题目  ',
          'options': '  A.1  ',
          'answer': 'private',
          'annotation': 'private',
        }),
        '题目\nA.1',
      );
    },
  );
  testWidgets(
    'parent corrects each recognized field and standard answer remains independently required',
    (tester) async {
      Map<String, dynamic>? result, draft;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                child: const Text('open'),
                onPressed: () async {
                  result = await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ReviewQuestionEditor(
                        pinyin: false,
                        fromImage: true,
                        ocrResult: ocrSample(),
                        onDraftChanged: (v) => draft = v,
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      for (final key in ocrFieldLabels.keys) {
        final confirm = find.text('已核对${ocrFieldLabels[key]}的文字与字段归属');
        await seeOcr(tester, confirm);
        await tester.tap(confirm);
        await tester.pumpAndSettle();
      }
      final answer = find.widgetWithText(TextFormField, '标准答案（一行一个可接受答案）');
      await seeOcr(tester, answer);
      expect(tester.widget<TextFormField>(answer).controller!.text, '');
      await tester.enterText(answer, '4');
      tester.testTextInput.hide();
      await tester.pumpAndSettle();
      await seeOcr(tester, find.text(overallConfirmation));
      await tester.tap(find.text(overallConfirmation));
      await tester.pumpAndSettle();
      await seeOcr(tester, find.text('保存'));
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(result?['prompt'], '2+2=?\nA.3\nB.4');
      expect(result?['answers'], ['4']);
      expect(result?['ocr_corrections']['answer'], '3');
      expect(result?['ocr_corrections']['annotation'], '再算一次');
      expect(result?['ocr_field_confirmations'], ocrFieldLabels.keys.toList());
      expect(draft?['ocr_corrections']['options'], 'A.3\nB.4');
    },
  );
  testWidgets(
    'editing a confirmed field clears its confirmation and blocks final submission',
    (tester) async {
      final fields = {
        'prompt': '2+2=?',
        'options': 'A.3\nB.4',
        'answer': '3',
        'annotation': '再算一次',
      };
      await tester.pumpWidget(
        MaterialApp(
          home: ReviewQuestionEditor(
            pinyin: false,
            fromImage: true,
            ocrResult: ocrSample(),
            initial: {
              'ocr_corrections': fields,
              'ocr_field_confirmations': ocrFieldLabels.keys.toList(),
              'answers': ['4'],
            },
          ),
        ),
      );
      final prompt = find.widgetWithText(TextFormField, '题目');
      await seeOcr(tester, prompt);
      await tester.enterText(prompt, '2+3=?');
      tester.testTextInput.hide();
      await tester.pumpAndSettle();
      await seeOcr(tester, find.text('已核对题干的文字与字段归属'));
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, '已核对题干的文字与字段归属'),
            )
            .value,
        false,
      );
      await seeOcr(tester, find.text(overallConfirmation));
      await tester.tap(find.text(overallConfirmation));
      await tester.pumpAndSettle();
      await seeOcr(tester, find.text('保存'));
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.textContaining('请逐字段核对'), findsOneWidget);
    },
  );
  testWidgets(
    'restored field corrections override raw OCR and keep cleared recognized fields reviewable',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ReviewQuestionEditor(
            pinyin: false,
            fromImage: true,
            childSubmission: true,
            ocrResult: ocrSample(),
            initial: {
              'final_text': 'legacy combined',
              'ocr_corrections': {
                'prompt': '校对题干',
                'options': '',
                'answer': '',
                'annotation': '校对批注',
              },
              'ocr_field_confirmations': ['prompt'],
            },
          ),
        ),
      );
      final prompt = find.widgetWithText(TextFormField, '题目');
      await seeOcr(tester, prompt);
      expect(tester.widget<TextFormField>(prompt).controller!.text, '校对题干');
      await seeOcr(tester, find.text('已核对图片中的作答的文字与字段归属'));
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, '已核对图片中的作答的文字与字段归属'),
            )
            .value,
        false,
      );
    },
  );
}
