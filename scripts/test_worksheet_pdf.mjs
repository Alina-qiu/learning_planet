import assert from 'node:assert/strict';
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { PDFArray, PDFDocument, PDFDict, PDFHexString, PDFName, PDFRawStream, decodePDFRawStream } from 'pdf-lib';
import { renderWorksheet, validateWorksheetConfig, printablePinyin } from '../supabase/functions/_shared/worksheet_pdf.mjs';
import { longExplanation as detailed, snapshot } from './fixtures/worksheet_snapshot.mjs';
import { copyWorksheet } from './fixtures/worksheet_copy.mjs';

const font = await readFile('supabase/functions/worksheet-render/fonts/NotoSansSC-Regular.ttf');
// Independently read the PDF page operators and referenced ToUnicode maps. This
// checks what a reader can copy, including font changes inside a single line.
function copiedLines(page) {
  const resources = page.node.Resources().lookup(PDFName.of('Font'), PDFDict);
  const maps = new Map();
  for (const [name, ref] of resources.entries()) {
    const dict = page.doc.context.lookup(ref, PDFDict);
    const cmap = decodePDFRawStream(dict.lookup(PDFName.of('ToUnicode'), PDFRawStream)).decode();
    const entries = new Map();
    for (const match of Buffer.from(cmap).toString('ascii').matchAll(/^<([0-9a-f]{4})>\s+<([0-9a-f]+)>$/gmi)) {
      entries.set(parseInt(match[1],16), PDFHexString.of('FEFF'+match[2]).decodeText());
    }
    maps.set(name.asString(),entries);
  }
  const lines = [];
  const streams = page.node.Contents();
  for (let i=0; i<streams.size(); i++) {
    const commands = Buffer.from(decodePDFRawStream(streams.lookup(i,PDFRawStream)).decode()).toString('ascii');
    for (const [,block] of commands.matchAll(/\bBT\b([\s\S]*?)\bET\b/g)) {
      let text = '', map;
      for (const match of block.matchAll(/(\/[^\s]+)\s+[\d.]+\s+Tf|<([\da-f]+)>\s+Tj/gi)) {
        if (match[1]) map=maps.get(match[1]);
        else for (const code of match[2].match(/.{4}/g)) text += map.get(parseInt(code,16)) ?? '�';
      }
      lines.push(text);
    }
  }
  return lines;
}

const copy = await renderWorksheet(copyWorksheet,font);
const opened = await PDFDocument.load(copy.bytes);
const heading = '姓名：________________    日期：________________';
const expectedPages = [
  [copyWorksheet.config.title, '练习卷', heading, '1. ORBIT 11 + 7 = ? 中文第9题',
    '2. fi ﬁ fl ﬂ ffi ﬃ ffl ﬄ ff ﬀ | Office 第8题', '3. 给词语写拼音：绿叶', '语境：青山绿水。', '学习星球 | 第 1 / 2 页'],
  [copyWorksheet.config.title, '参考答案', heading, '1.', '答案：18', '解析：ORBIT 11 + 7 = 18。',
    '2.', '答案：office 0123456789', '解析：复制 fi 与 ﬁ，分清 ffi 和 ﬃ。',
    '3.', '答案：lǜ yè', '解析：银行读 yín háng。', '学习星球 | 第 2 / 2 页'],
];
assert.deepEqual(opened.getPages().map(copiedLines),expectedPages,'complete original Unicode sequences on each page');
const fontResources = opened.getPage(0).node.Resources().lookup(PDFName.of('Font'), PDFDict);
const descendants = new Set();
for (const [, ref] of fontResources.entries()) {
  const face = opened.context.lookup(ref, PDFDict);
  descendants.add(face.lookup(PDFName.of('DescendantFonts'), PDFArray).get(0).toString());
}
assert.equal(descendants.size, 1, 'all copy mappings must share the same embedded CJK font');
const face = opened.context.lookup(fontResources.entries()[0][1], PDFDict);
const descendant = face.lookup(PDFName.of('DescendantFonts'), PDFArray).lookup(0, PDFDict);
const descriptor = descendant.lookup(PDFName.of('FontDescriptor'), PDFDict);
const program = descriptor.lookup(PDFName.of('FontFile2'), PDFRawStream);
assert.deepEqual(Buffer.from(decodePDFRawStream(program).decode()),font,'all original glyph outlines must be embedded');
assert.deepEqual(copy.bytes,(await renderWorksheet(copyWorksheet,font)).bytes);
assert.equal(printablePinyin('yin2hang2'),'yín háng');
assert.equal(printablePinyin('nv3 liu2 shui3 lü4 ye4'),'nǚ liú shuǐ lǜ yè');
assert.equal(printablePinyin("hǎo3-shuǐ3'lü3·zi0"),'hǎo shuǐ lǚ zi');
assert.equal(printablePinyin('ng2 ng4'),'ng2 ng4', 'retain numeric tone when there is no vowel to mark');
assert.equal(createHash('sha256').update(font).digest('hex'), 'b6a3861ad594afe88f30c0eff922728198d51ac59323c922a29afc4322a7bead');
const first = await renderWorksheet(snapshot, font), second = await renderWorksheet(snapshot, font);
assert.deepEqual(first.bytes, second.bytes, 'identical immutable snapshot must produce identical bytes');
assert.equal(first.pages, 2);
assert.equal((await PDFDocument.load(first.bytes)).getPageCount(), 2);
assert.ok(first.trace.some(row => row.text.includes('lǜ yè')));
assert.ok(first.trace.some(row => row.text.includes('yín háng')));
for (const row of first.trace) {
  assert.ok(row.x >= first.size.margin);
  assert.ok(row.x + row.text_width <= first.size.width - first.size.margin + 0.01);
  assert.ok(row.baseline >= first.size.margin);
  assert.ok(row.baseline + row.size <= first.size.height - first.size.margin);
}
const questionsOnly = await renderWorksheet({ ...snapshot, config: { ...snapshot.config, include_answers: false, include_explanations: false } }, font);
assert.ok(!questionsOnly.trace.some(row => row.section === 'answers'));
assert.ok(!questionsOnly.trace.some(row => row.text.startsWith('答案：') || row.text.startsWith('解析：')));
const onlyExplanation = await renderWorksheet({ ...snapshot, config: { include_questions: false, include_answers: false, include_explanations: true } }, font);
assert.ok(!onlyExplanation.trace.some(row => row.text.startsWith('答案：')));
assert.ok(onlyExplanation.trace.some(row => row.text.startsWith('解析：')));
assert.ok(detailed.length > 3000);
const longItem = {...snapshot.items[0], prompt:'11 + 7 = ?', accepted_answers:['18'], explanation:detailed};
const paper = (item, config) => renderWorksheet({...snapshot, items:[item], config}, font);
const fullExplanation = await paper({...longItem, prompt:'隐藏题目😀', accepted_answers:['隐藏答案😀']},
  {include_questions:false, include_explanations:true});
const lines = (await PDFDocument.load(fullExplanation.bytes)).getPages().flatMap(copiedLines);
assert.ok(fullExplanation.pages > 1 && lines.includes('第 1 题解析（续）'));
assert.equal(lines.filter(line => line.startsWith('解析：') || detailed.includes(line) && line)
  .join('').replace(/^解析：/, ''), detailed, 'the downloaded explanation must contain every source character in order');
const hiddenExplanation = {...longItem, explanation:detailed + '😀'};
const shortPaper = await paper(hiddenExplanation, {});
assert.equal(shortPaper.pages, 1);
const answersOnly = await paper({...hiddenExplanation, prompt:'隐藏题目😀'}, {include_questions:false, include_answers:true});
assert.ok(answersOnly.trace.some(row => row.text === '答案：18'));
await assert.rejects(paper(hiddenExplanation, {include_explanations:true}), /UNSUPPORTED_FONT_GLYPH/);
await assert.rejects(paper({...longItem, explanation:'\n'.repeat(40000)}, {include_questions:false, include_explanations:true}),
  /PDF_TOO_LARGE/, 'stop at the existing 1,000-page publication limit');
const landscape = await renderWorksheet({ ...snapshot, config: { orientation: 'landscape', pinyin_mode: 'pinyin_to_word' } }, font);
assert.ok(landscape.size.width > landscape.size.height);
assert.ok(landscape.trace.some(row => row.text.includes('看拼音写词语：yín háng')));
assert.ok(!landscape.trace.some(row => row.text.includes('语境：我去银行存钱')));
const mixed = await renderWorksheet({...snapshot,config:{pinyin_mode:'mixed'}},font);
assert.ok(mixed.trace.some(row => row.text.includes('给词语写拼音：')));
assert.ok(mixed.trace.some(row => row.text.includes('看拼音写词语：')));
// Deliberately exceed one page of writing space; short blocks now stay together.
const long = await renderWorksheet({ ...snapshot, config: { title: '长题与作答区分页验证', blank_lines: 12, repeats: 3 }, items: [
  { ...snapshot.items[0], prompt: '这是较长题目，阅读题干并按顺序完成回答。'.repeat(145) }, ...snapshot.items,
] }, font);
assert.ok(long.pages >= 4, `long fixture must exercise at least four pages, got ${long.pages}`);
assert.ok(long.trace.filter(row => row.text.includes('这是较长题目')).length > 10);
assert.ok(long.trace.some(row => row.text.includes('题作答区（续）')));
for (const invalid of [{ margin_mm: 11 }, { repeats: 0 }, { include_questions: false, include_answers: false, include_explanations: false }]) {
  assert.throws(() => validateWorksheetConfig(invalid), /INVALID_WORKSHEET_CONFIG/);
}
await assert.rejects(renderWorksheet({ ...snapshot, items: [{ ...snapshot.items[0], prompt: '不支持的表情😀' }] }, font), /UNSUPPORTED_FONT_GLYPH/);
await mkdir('tmp/pdfs', { recursive: true });
await writeFile('tmp/pdfs/worksheet-mixed.pdf', first.bytes);
await writeFile('tmp/pdfs/worksheet-questions.pdf', questionsOnly.bytes);
await writeFile('tmp/pdfs/worksheet-landscape.pdf', landscape.bytes);
await writeFile('tmp/pdfs/worksheet-long.pdf', long.bytes);
console.log(`PDF checks passed: deterministic ${first.bytes.length} bytes, mixed ${first.pages} pages, long ${long.pages} pages, A4 margins and switches. QA samples in tmp/pdfs.`);
