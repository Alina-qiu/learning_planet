import {
  PDFDict, PDFHexString, PDFName, beginText, cleanText, endText, popGraphicsState, pushGraphicsState,
  setFillingColor, setFontAndSize, setTextMatrix, showText,
} from 'pdf-lib';
import fontkit from '@pdf-lib/fontkit';

// A ToUnicode entry maps a PDF character code to a UTF-16BE string, including
// multi-character ligatures. The codes in our full Identity-H font are glyph IDs.
function unicodeCmap(entries) {
  const lines = [
    '/CIDInit /ProcSet findresource begin', '12 dict begin', 'begincmap',
    '/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def',
    '/CMapName /WorksheetText def', '/CMapType 2 def',
    '1 begincodespacerange', '<0000> <FFFF>', 'endcodespacerange',
  ];
  const sorted = [...entries].sort(([a], [b]) => a - b);
  for (let i = 0; i < sorted.length; i += 100) {
    const block = sorted.slice(i, i + 100);
    lines.push(`${block.length} beginbfchar`);
    for (const [id, source] of block) {
      const utf16 = PDFHexString.fromText(source).asString().slice(4); // omit the BOM
      lines.push(`<${id.toString(16).padStart(4, '0')}> <${utf16}>`);
    }
    lines.push('endbfchar');
  }
  lines.push('endcmap', 'CMapName currentdict /CMap defineresource pop', 'end', 'end');
  return lines.join('\n');
}

export async function worksheetTextFont(pdf, fontBytes) {
  const face = fontkit.create(fontBytes);
  // fontkit caches a Glyph by ID, even when a later layout supplies different
  // source code points (e.g. the two letters "fi" and the character "ﬁ").
  // Keep its cached outline and metrics, and retain each occurrence's source.
  const getGlyph = face.getGlyph.bind(face);
  face.getGlyph = (id, codePoints) => {
    const glyph = getGlyph(id, codePoints);
    if (!codePoints || (glyph.codePoints.length === codePoints.length &&
        glyph.codePoints.every((point, i) => point === codePoints[i]))) return glyph;
    return Object.create(glyph, {codePoints: {value: codePoints}});
  };
  pdf.registerFontkit({create: () => face});
  // Full CJK outlines are shared by every text map, including on alias collisions.
  const font = await pdf.embedFont(fontBytes, {subset: false});
  const maps = [];

  function draw(page, text, x, y, size, color) {
    const operators = [pushGraphicsState(), beginText(), setFillingColor(color), setTextMatrix(1, 0, 0, 1, x, y)];
    let current, codes = '';
    for (const glyph of face.layout(cleanText(text)).glyphs) {
      const source = String.fromCodePoint(...glyph.codePoints);
      let map = maps.find(m => !m.entries.has(glyph.id) || m.entries.get(glyph.id) === source);
      if (!map) {
        map = {
          name: PDFName.of(`WorksheetFont${maps.length}`),
          entries: new Map(),
          ref: maps.length === 0 ? font.ref : pdf.context.nextRef(),
        };
        maps.push(map);
      }
      map.entries.set(glyph.id, source);
      if (map !== current) {
        if (codes) operators.push(showText(PDFHexString.of(codes)));
        page.node.setFontDictionary(map.name, map.ref);
        operators.push(setFontAndSize(map.name, size));
        current = map;
        codes = '';
      }
      codes += glyph.id.toString(16).padStart(4, '0');
    }
    if (codes) operators.push(showText(PDFHexString.of(codes)));
    page.pushOperators(...operators, endText(), popGraphicsState());
  }

  async function embed() {
    await font.embed();
    const base = pdf.context.lookup(font.ref, PDFDict);
    const key = PDFName.of('ToUnicode');
    for (const map of maps) {
      const stream = pdf.context.flateStream(unicodeCmap(map.entries));
      if (map.ref === font.ref) {
        pdf.context.assign(base.get(key), stream);
      } else {
        // Same descendant font, glyph IDs, widths and text position. Only the
        // copy mapping differs where two source sequences share one glyph.
        const alias = base.clone();
        alias.set(key, pdf.context.register(stream));
        pdf.context.assign(map.ref, alias);
      }
    }
  }
  return {font, draw, embed};
}
