import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pdf_cos/pdf_cos.dart';
import 'package:pdf_document/pdf_document.dart';
import 'package:pdf_document/src/type0_font.dart';
import 'package:pdf_test_fixtures/pdf_test_fixtures.dart';
import 'package:test/test.dart';

const _text = 'Ostfeld, 22.12.2026';

/// Replaces the `cmap` of [sfnt] with one format-12 group U+0020.. -> gid 0..,
/// the synthetic subset cmap the Dart `pdf` package writes. It overwrites
/// the table's first bytes in place, so the rest of the program is unchanged.
Uint8List _syntheticCmapProgram(Uint8List sfnt) {
  final out = Uint8List.fromList(sfnt);
  final data = ByteData.sublistView(out);
  final numTables = data.getUint16(4);
  var cmapOffset = -1;
  for (var i = 0; i < numTables; i++) {
    final rec = 12 + i * 16;
    if (String.fromCharCodes(out, rec, rec + 4) == 'cmap') {
      cmapOffset = data.getUint32(rec + 8);
    }
  }
  expect(cmapOffset, greaterThan(0), reason: 'font has a cmap table');
  final c = cmapOffset;
  data
    ..setUint16(c, 0) // version
    ..setUint16(c + 2, 1) // numTables
    ..setUint16(c + 4, 3) // platform: Windows
    ..setUint16(c + 6, 10) // encoding: UCS-4
    ..setUint32(c + 8, 12); // subtable offset
  final s = c + 12;
  data
    ..setUint16(s, 12) // format
    ..setUint16(s + 2, 0)
    ..setUint32(s + 4, 28) // length
    ..setUint32(s + 8, 0) // language
    ..setUint32(s + 12, 1) // one group
    ..setUint32(s + 16, 32) // startCharCode
    ..setUint32(s + 20, 0xFFFF) // endCharCode
    ..setUint32(s + 24, 0); // startGlyphID
  return out;
}

/// A classic PDF with one text field whose /DR font is an embedded Type0
/// font over [sfnt] showing [text]: a correct producer, correct glyph ids.
Uint8List _goodPdf(Uint8List sfnt, String text) {
  final editor = PdfEditor(PdfDocument.open(buildClassicPdf()));
  final field = editor.addTextField(0, 'name', const PdfRect(20, 20, 300, 50));
  editor.setTextFieldStyle(field,
      font: PdfEmbeddedFont.parse(sfnt), fontSize: 10);
  editor.setTextValue(field, text);
  return editor.save();
}

/// [pdf] with the /DR font's embedded program swapped for [program] and its
/// /ToUnicode set to the one its field appearance shows - as a producer
/// whose /DR font maps the glyphs it draws would have. Glyph ids and widths
/// are unchanged.
///
/// [toUnicode] replaces the mapping; [dropCidToGidMap] removes the
/// descendant's explicit /CIDToGIDMap Identity (the CIDFontType2 default).
Uint8List _withProgram(Uint8List pdf, Uint8List program,
    {Uint8List? toUnicode, bool dropCidToGidMap = false}) {
  final doc = PdfDocument.open(pdf);
  final updater = CosIncrementalUpdater(doc.cos);
  final map = toUnicode ??
      Uint8List.fromList(doc.cos.decodeStreamData(_toUnicodeOf(doc,
          _appearanceFont(doc, PdfAcroForm.of(doc)!.fieldNamed('name')!))));
  final toUnicodeRef = updater.addObject(CosStream(
    CosDictionary({'Length': CosInteger(map.length)}),
    map,
  ));
  final fonts = doc.cos.resolve(PdfAcroForm.of(doc)!.defaultResources!['Font'])
      as CosDictionary;
  final drRef = fonts['FF0'] as CosReference;
  final type0 = doc.cos.resolve(drRef) as CosDictionary;
  updater.replaceObject(drRef.objectNumber,
      CosDictionary({...type0.entries, 'ToUnicode': toUnicodeRef}));
  final descendants = doc.cos.resolve(type0['DescendantFonts']) as CosArray;
  final cidRef = descendants.items.first as CosReference;
  final cid = doc.cos.resolve(cidRef) as CosDictionary;
  if (dropCidToGidMap) {
    updater.replaceObject(cidRef.objectNumber,
        CosDictionary({...cid.entries}..remove('CIDToGIDMap')));
  }
  final descriptor = doc.cos.resolve(cid['FontDescriptor']) as CosDictionary;
  final fileRef = descriptor['FontFile2'] as CosReference;
  updater.replaceObject(
      fileRef.objectNumber,
      CosStream(
        CosDictionary({
          'Length': CosInteger(program.length),
          'Length1': CosInteger(program.length),
        }),
        program,
      ));
  return updater.save();
}

CosDictionary _drFont(PdfDocument doc) {
  final fonts = doc.cos.resolve(PdfAcroForm.of(doc)!.defaultResources!['Font'])
      as CosDictionary;
  return doc.cos.resolve(fonts['FF0']) as CosDictionary;
}

/// The Type0 font that [field]'s normal appearance draws with.
CosDictionary _appearanceFont(PdfDocument doc, PdfFormField field) {
  final ap = doc.cos.resolve(field.widgets.single['AP']) as CosDictionary;
  final stream = doc.cos.resolve(ap['N']) as CosStream;
  final resources =
      doc.cos.resolve(stream.dictionary['Resources']) as CosDictionary;
  final fonts = doc.cos.resolve(resources['Font']) as CosDictionary;
  return doc.cos.resolve(fonts.entries.values.single) as CosDictionary;
}

CosStream _toUnicodeOf(PdfDocument doc, CosDictionary type0) =>
    doc.cos.resolve(type0['ToUnicode']) as CosStream;

/// The 2-byte glyph codes of [field]'s appearance (its Identity-H hex
/// operands), in drawing order.
List<int> _appearanceCodes(PdfDocument doc, PdfFormField field) {
  final ap = doc.cos.resolve(field.widgets.single['AP']) as CosDictionary;
  final stream = doc.cos.resolve(ap['N']) as CosStream;
  final content = latin1.decode(doc.cos.decodeStreamData(stream));
  return [
    for (final match in RegExp(r'<([0-9A-Fa-f]+)>\s*Tj').allMatches(content))
      for (var i = 0; i < match.group(1)!.length; i += 4)
        int.parse(match.group(1)!.substring(i, i + 4), radix: 16),
  ];
}

/// The text [codes] decode to through the /ToUnicode of [field]'s font.
String _decodeCodes(PdfDocument doc, PdfFormField field, List<int> codes) {
  final toUnicode = parseToUnicodeCmap(
      doc.cos.decodeStreamData(_toUnicodeOf(doc, _appearanceFont(doc, field))));
  return [for (final code in codes) toUnicode[code] ?? '?'].join();
}

/// A /ToUnicode CMap pairing each rune of [runes] with its glyph in [good].
Uint8List _toUnicodeFor(PdfEmbeddedFont good, String runes) {
  String hex4(int v) => v.toRadixString(16).padLeft(4, '0');
  final body = [
    for (final rune in runes.runes.toSet())
      '<${hex4(good.glyphForRune(rune))}> <${hex4(rune)}>',
  ].join('\n');
  return Uint8List.fromList(latin1.encode('beginbfchar\n$body\nendbfchar\n'));
}

/// The show operators of [field]'s appearance, one list per operator: hex
/// glyph runs as [String]s and TJ numeric gaps as [int]s.
List<List<Object>> _showOps(PdfDocument doc, PdfFormField field) {
  final ap = doc.cos.resolve(field.widgets.single['AP']) as CosDictionary;
  final stream = doc.cos.resolve(ap['N']) as CosStream;
  final content = latin1.decode(doc.cos.decodeStreamData(stream));
  return [
    for (final match
        in RegExp(r'\[([^\]]*)\] TJ|<([0-9A-Fa-f]*)> Tj').allMatches(content))
      if (match.group(1) != null)
        <Object>[
          for (final token in RegExp(r'<([0-9A-Fa-f]*)>|(-?\d+)')
              .allMatches(match.group(1)!))
            token.group(1) ?? int.parse(token.group(2)!),
        ]
      else
        <Object>[match.group(2)!],
  ];
}

/// The text of show operators decoded through [toUnicode]; a negative gap is
/// read as a space.
String _textOf(List<List<Object>> ops, Map<int, String> toUnicode) {
  final out = StringBuffer();
  for (final op in ops) {
    for (final item in op) {
      if (item is int) {
        if (item < 0) out.write(' ');
        continue;
      }
      final hex = item as String;
      for (var i = 0; i < hex.length; i += 4) {
        out.write(
            toUnicode[int.parse(hex.substring(i, i + 4), radix: 16)] ?? '?');
      }
    }
  }
  return out.toString();
}

/// Every glyph code drawn by [ops], in order.
List<int> _codesOf(List<List<Object>> ops) => [
      for (final op in ops)
        for (final item in op)
          if (item is String)
            for (var i = 0; i < item.length; i += 4)
              int.parse(item.substring(i, i + 4), radix: 16),
    ];

void main() {
  final dejavu = File('test/fonts/DejaVuSans.ttf').readAsBytesSync();

  test('reparsed font maps runes through /ToUnicode when its cmap lies', () {
    final good = PdfEmbeddedFont.parse(dejavu);
    final bad =
        _withProgram(_goodPdf(dejavu, _text), _syntheticCmapProgram(dejavu));
    final doc = PdfDocument.open(bad);
    final type0 = _drFont(doc);
    final font = PdfEmbeddedFont.fromFontDict(doc.cos, type0, 'FF0')!;

    // The embedded cmap really is wrong for the digits of the text.
    expect(
        PdfEmbeddedFont.parse(_syntheticCmapProgram(dejavu)).glyphForRune(0x32),
        isNot(good.glyphForRune(0x32)));

    final toUnicode =
        parseToUnicodeCmap(doc.cos.decodeStreamData(_toUnicodeOf(doc, type0)));
    var checked = 0;
    toUnicode.forEach((code, text) {
      if (text.runes.length != 1) return;
      expect(font.glyphForRune(text.runes.single), code, reason: text);
      checked++;
    });
    expect(checked, greaterThan(0));
    expect(font.glyphForRune(0x32), good.glyphForRune(0x32),
        reason: '2 is drawn with the real glyph');
    expect(font.glyphForRune(0x51), 0, reason: 'Q is not in /ToUnicode');
    expect(font.measure(_text, 10), greaterThan(0));
    expect(font.canRender(_text), isTrue);
  });

  test('regenerated field appearance shows the typed text on a bad cmap', () {
    final bad =
        _withProgram(_goodPdf(dejavu, _text), _syntheticCmapProgram(dejavu));
    final editor = PdfEditor(PdfDocument.open(bad));
    editor.setTextValue(editor.acroForm!.fieldNamed('name')!, _text);
    final doc = PdfDocument.open(editor.save());
    final field = PdfAcroForm.of(doc)!.fieldNamed('name')!;
    final codes = _appearanceCodes(doc, field);
    // The drawn glyphs must be the font's real ones, not the synthetic cmap's:
    // a self-consistent /ToUnicode alone would decode back to _text anyway.
    final good = PdfEmbeddedFont.parse(dejavu);
    expect(codes, [for (final rune in _text.runes) good.glyphForRune(rune)]);
    expect(_decodeCodes(doc, field, codes), _text);
  });

  test('absent /CIDToGIDMap still corrects a bad cmap', () {
    final good = PdfEmbeddedFont.parse(dejavu);
    final doc = PdfDocument.open(_withProgram(
        _goodPdf(dejavu, _text), _syntheticCmapProgram(dejavu),
        dropCidToGidMap: true));
    final type0 = _drFont(doc);
    final cid = doc.cos.resolve(
            (doc.cos.resolve(type0['DescendantFonts']) as CosArray).items.first)
        as CosDictionary;
    expect(cid.containsKey('CIDToGIDMap'), isFalse);
    final font = PdfEmbeddedFont.fromFontDict(doc.cos, type0, 'FF0')!;
    for (final rune in _text.runes) {
      expect(font.glyphForRune(rune), good.glyphForRune(rune),
          reason: String.fromCharCode(rune));
    }
  });

  test('a minority of disagreeing ToUnicode entries keeps the cmap', () {
    final good = PdfEmbeddedFont.parse(dejavu);
    String hex4(int v) => v.toRadixString(16).padLeft(4, '0');
    // Three agreeing entries and one alternate glyph (e -> Z): 1 of 4 disagree.
    final entries = [
      for (final rune in 'Ost'.runes) (good.glyphForRune(rune), rune),
      (good.glyphForRune(0x65), 0x5A),
    ];
    final body = [
      for (final (gid, rune) in entries) '<${hex4(gid)}> <${hex4(rune)}>',
    ].join('\n');
    final toUnicode =
        Uint8List.fromList(latin1.encode('beginbfchar\n$body\nendbfchar\n'));
    final doc = PdfDocument.open(
        _withProgram(_goodPdf(dejavu, _text), dejavu, toUnicode: toUnicode));
    final font = PdfEmbeddedFont.fromFontDict(doc.cos, _drFont(doc), 'FF0')!;
    expect(font.glyphForRune(0x65), good.glyphForRune(0x65), reason: 'e');
    expect(font.glyphForRune(0x5A), good.glyphForRune(0x5A),
        reason: 'Z is only in the cmap');
    expect(font.glyphForRune(0x51), good.glyphForRune(0x51),
        reason: 'Q is only in the cmap');
  });

  test('a program whose cmap agrees with /ToUnicode keeps its own cmap', () {
    final good = PdfEmbeddedFont.parse(dejavu);
    final doc = PdfDocument.open(_withProgram(_goodPdf(dejavu, _text), dejavu));
    final font = PdfEmbeddedFont.fromFontDict(doc.cos, _drFont(doc), 'FF0')!;
    // Q is in the program's cmap but not in /ToUnicode: no override applies.
    expect(font.glyphForRune(0x51), isNot(0));
    expect(font.glyphForRune(0x51), good.glyphForRune(0x51));
    expect(font.glyphForRune(0x4F), good.glyphForRune(0x4F));
  });

  test('typed spaces the subset lacks become negative TJ gaps', () {
    final good = PdfEmbeddedFont.parse(dejavu);
    final bad = _withProgram(
        _goodPdf(dejavu, _text), _syntheticCmapProgram(dejavu),
        toUnicode: _toUnicodeFor(good, _text.replaceAll(' ', '')));
    final original = PdfDocument.open(bad);
    final drMap = parseToUnicodeCmap(original.cos
        .decodeStreamData(_toUnicodeOf(original, _drFont(original))));
    final editor = PdfEditor(original);
    editor.setTextValue(editor.acroForm!.fieldNamed('name')!, _text);
    final doc = PdfDocument.open(editor.save());
    final ops = _showOps(doc, PdfAcroForm.of(doc)!.fieldNamed('name')!);
    expect(ops, hasLength(1));
    final items = ops.single;
    final gap = items.indexOf(-250);
    expect(gap, greaterThan(0), reason: 'a gap between the comma and the 2');
    expect(items[gap - 1],
        endsWith(good.glyphForRune(0x2C).toRadixString(16).padLeft(4, '0')));
    expect(items[gap + 1],
        startsWith(good.glyphForRune(0x32).toRadixString(16).padLeft(4, '0')));
    expect(_codesOf(ops), isNot(contains(0)));
    expect(_textOf(ops, drMap), _text);
  });

  test('measure counts a space the subset lacks as a space advance', () {
    final good = PdfEmbeddedFont.parse(dejavu);
    final doc = PdfDocument.open(_withProgram(
        _goodPdf(dejavu, _text), _syntheticCmapProgram(dejavu),
        toUnicode: _toUnicodeFor(good, '${_text.replaceAll(' ', '')}ab')));
    final font = PdfEmbeddedFont.fromFontDict(doc.cos, _drFont(doc), 'FF0')!;
    final a = font.measure('a', 10);
    final b = font.measure('b', 10);
    expect(a, greaterThan(0));
    expect(font.measure('a b', 10), closeTo(a + b + 250 * 10 / 1000, 1e-9));
  });

  test('a real space glyph keeps a plain Tj', () {
    final good = PdfEmbeddedFont.parse(dejavu);
    final expected = PdfEmbeddedFont.parse(dejavu).encodeHex('a b');
    final writer = ContentWriter();
    good.writeRun(writer, 'a b');
    expect(latin1.decode(writer.takeBytes()), '<$expected> Tj\n');

    // An override whose /ToUnicode maps U+0020 draws its space as a glyph.
    final doc = PdfDocument.open(_withProgram(
        _goodPdf(dejavu, _text), _syntheticCmapProgram(dejavu),
        toUnicode: _toUnicodeFor(good, '${_text}ab')));
    final font = PdfEmbeddedFont.fromFontDict(doc.cos, _drFont(doc), 'FF0')!;
    final mapped = ContentWriter();
    font.writeRun(mapped, 'a b');
    final output = latin1.decode(mapped.takeBytes());
    expect(output, isNot(contains('TJ')));
    expect(output, endsWith(' Tj\n'));
    expect(font.glyphForRune(0x20), good.glyphForRune(0x20));
  });

  test('multiline value wraps at spaces with no glyph 0 and no overflow', () {
    const words = 'Weil er einfach 1 hammel ist sehr lang';
    final good = PdfEmbeddedFont.parse(dejavu);
    final bad = _withProgram(
        _goodPdf(dejavu, _text), _syntheticCmapProgram(dejavu),
        toUnicode: _toUnicodeFor(good, words.replaceAll(' ', '')));
    final original = PdfDocument.open(bad);
    final drMap = parseToUnicodeCmap(original.cos
        .decodeStreamData(_toUnicodeOf(original, _drFont(original))));
    final editor = PdfEditor(PdfDocument.open(bad));
    editor.resizeFormWidget('name', 0, const PdfRect(20, 20, 120, 120));
    editor.setTextValue(editor.acroForm!.fieldNamed('name')!, words,
        multiline: true);
    final doc = PdfDocument.open(editor.save());
    final ops = _showOps(doc, PdfAcroForm.of(doc)!.fieldNamed('name')!);
    expect(_codesOf(ops), isNot(contains(0)));
    expect(ops.expand((op) => op).whereType<int>(), isNotEmpty);
    expect(ops.expand((op) => op).whereType<int>().every((g) => g == -250),
        isTrue);
    expect(ops, hasLength(greaterThanOrEqualTo(2)), reason: 'wraps');
    expect(ops.map((op) => _textOf([op], drMap).trim()).join(' '), words);
    final measured =
        PdfEmbeddedFont.fromFontDict(doc.cos, _drFont(doc), 'FF0')!;
    for (final op in ops) {
      expect(measured.measure(_textOf([op], drMap).trim(), 10),
          lessThanOrEqualTo(120 - 20 - 4 + 0.01));
    }
  });
}
