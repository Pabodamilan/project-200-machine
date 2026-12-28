// Loading bill as a PNG "as it looks on the paper" (Loading Bills screen,
// Download PNG). Pure Dart (package:image, already a dependency; the same
// package table_export.dart uses for its PNG export), so it renders the
// same on web, Android and in tests.
//
// Drawn from BillLines (the saved print copy's lines, or lines rebuilt from
// the bill data with the printer's own billPrintLines):
//   - a fixed character grid (58 mm look): every character sits in its own
//     cell, so centring, dashed lines and frames line up as on paper;
//   - alignment (left / centre / right), bold (drawn twice, 1 dot apart),
//     double width / height (the line scaled 2x), frame borders, GBK box
//     characters drawn as lines;
//   - white background, then scaled up (default 3x) for reading;
//   - printed bills: a light-grey diagonal "PRINTED" watermark BEHIND the
//     text (only here and on the screen preview, never on the paper).
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'loading_bill.dart';
import 'receipt_printer.dart';

const int _cell = 11; // dots per character cell (before scaling)
const int _marginCells = 2;

int _cols(String s) {
  var n = 0;
  for (final r in s.runes) {
    n += kGbkBoxBytes.containsKey(String.fromCharCode(r)) ? 2 : 1;
  }
  return n;
}

int billLineColumns(BillLine l) => _cols(l.frameLeft) + l.textColumns + _cols(l.frameRight);

// Draws `s` (normal size) into a transparent strip, one character per cell.
img.Image _strip(String s, {required bool bold, required img.BitmapFont font, required int lineH}) {
  final w = (_cols(s) * _cell).clamp(1, 1 << 20);
  final out = img.Image(width: w, height: lineH, numChannels: 4);
  final black = img.ColorRgba8(0, 0, 0, 255);
  var col = 0;
  for (final r in s.runes) {
    final ch = String.fromCharCode(r);
    final x = col * _cell;
    if (kGbkBoxBytes.containsKey(ch)) {
      _box(out, ch, x, lineH, black);
      col += 2;
      continue;
    }
    final glyph = font.characters[r];
    final gw = glyph?.xAdvance ?? _cell;
    final gx = x + ((_cell - gw) / 2).round();
    final gy = ((lineH - font.lineHeight) / 2).round();
    img.drawString(out, ch, font: font, x: gx, y: gy, color: black);
    if (bold) img.drawString(out, ch, font: font, x: gx + 1, y: gy, color: black);
    col += 1;
  }
  return out;
}

// ┌ ┐ └ ┘ ─ │ in a 2-cell box.
void _box(img.Image im, String ch, int x, int h, img.Color c) {
  final w = _cell * 2;
  final mx = x + w ~/ 2, my = h ~/ 2;
  void hl(int x1, int x2) => img.drawLine(im, x1: x1, y1: my, x2: x2, y2: my, color: c, thickness: 2);
  void vl(int y1, int y2) => img.drawLine(im, x1: mx, y1: y1, x2: mx, y2: y2, color: c, thickness: 2);
  switch (ch) {
    case '─':
      hl(x, x + w - 1);
    case '│':
      vl(0, h - 1);
    case '┌':
      hl(mx, x + w - 1);
      vl(my, h - 1);
    case '┐':
      hl(x, mx);
      vl(my, h - 1);
    case '└':
      hl(mx, x + w - 1);
      vl(0, my);
    case '┘':
      hl(x, mx);
      vl(0, my);
  }
}

img.Image _scaled(img.Image s, {required bool dw, required bool dh}) => dw || dh
    ? img.copyResize(s, width: s.width * (dw ? 2 : 1), height: s.height * (dh ? 2 : 1))
    : s;

void _watermark(img.Image dst) {
  final font = img.arial48;
  const word = 'PRINTED';
  var w = 0;
  for (final r in word.runes) {
    w += font.characters[r]?.xAdvance ?? 30;
  }
  final t = img.Image(width: w + 8, height: font.lineHeight + 8, numChannels: 4);
  img.drawString(t, word, font: font, x: 4, y: 4, color: img.ColorRgba8(150, 150, 150, 80));
  final target = (dst.width * 0.8).round();
  final big = img.copyResize(t, width: target, height: (t.height * target / t.width).round(),
      interpolation: img.Interpolation.linear);
  final rotated = img.copyRotate(big, angle: -30, interpolation: img.Interpolation.linear);
  img.compositeImage(dst, rotated,
      dstX: (dst.width - rotated.width) ~/ 2, dstY: (dst.height - rotated.height) ~/ 2);
}

// The bill as PNG bytes. `charsPerLine` = the paper width in characters
// (the copy's own setting); wider lines widen the image.
Uint8List renderBillPng(List<BillLine> lines, {required int charsPerLine, bool watermark = false, int scale = 3}) {
  final font = img.arial14;
  final lineH = font.lineHeight + 6;
  var cols = charsPerLine;
  for (final l in lines) {
    final c = billLineColumns(l);
    if (c > cols) cols = c;
  }
  final rowsH = lines.fold<int>(0, (a, l) => a + lineH * (l.doubleHeight ? 2 : 1));
  final width = (cols + _marginCells * 2) * _cell;
  final height = rowsH + lineH * 2;
  final page = img.Image(width: width, height: height, numChannels: 4);
  img.fill(page, color: img.ColorRgba8(255, 255, 255, 255));
  if (watermark) _watermark(page);

  var y = lineH;
  for (final l in lines) {
    final dw = l.doubleWidth, dh = l.doubleHeight;
    final rowH = lineH * (dh ? 2 : 1);
    if (l.framed) {
      // Border + padding normal, the text with its own bold / size.
      var x = _marginCells * _cell;
      for (final part in [
        (l.frameLeft, false, false, false),
        (l.text, l.bold, dw, dh),
        (l.frameRight, false, false, false),
      ]) {
        if (part.$1.isEmpty) continue;
        final s = _scaled(_strip(part.$1, bold: part.$2, font: font, lineH: lineH), dw: part.$3, dh: part.$4);
        // Borders span the whole row height (double-height text lines).
        final piece = s.height < rowH ? img.copyResize(s, width: s.width, height: rowH) : s;
        img.compositeImage(page, piece, dstX: x, dstY: y);
        x += piece.width;
      }
    } else if (l.text.isNotEmpty) {
      final s = _scaled(_strip(l.text, bold: l.bold, font: font, lineH: lineH), dw: dw, dh: dh);
      final textCols = l.textColumns;
      final offset = switch (l.align) {
        kAlignCenter => (cols - textCols) ~/ 2,
        2 => cols - textCols, // ESC a 2 (right)
        _ => 0,
      };
      img.compositeImage(page, s, dstX: (_marginCells + (offset < 0 ? 0 : offset)) * _cell, dstY: y);
    }
    y += rowH;
  }
  final out = scale > 1 ? img.copyResize(page, width: width * scale, height: height * scale) : page;
  return img.encodePng(out);
}

// Bill_<number>_<yyyy-mm-dd>.png (number: letters, digits and '-' only);
// "_draft" for a bill that was never printed.
String billPngFileName(String billNumber, DateTime? date, {bool draft = false}) {
  final n = billNumber.trim().replaceAll(RegExp(r'[^A-Za-z0-9-]+'), '-');
  final d = date == null
      ? 'nodate'
      : '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
  return 'Bill_${n.isEmpty ? 'NONUMBER' : n}_$d${draft ? '_draft' : ''}.png';
}

// What a bill's PNG shows:
//   printed + a saved copy  -> that copy's lines, watermark;
//   printed, no saved copy  -> rebuilt from the bill data (as its latest
//                              print), watermark;
//   not printed             -> rebuilt from the bill data, no watermark,
//                              "_draft" file name.
class BillPngSource {
  final List<BillLine> lines;
  final int charsPerLine;
  final bool watermark;
  final bool rebuilt;
  final String fileName;
  const BillPngSource(this.lines, this.charsPerLine, {required this.watermark, required this.rebuilt, required this.fileName});

  Uint8List render() => renderBillPng(lines, charsPerLine: charsPerLine, watermark: watermark);
}

BillPngSource billPngSource(LoadingBill b, {Map<String, dynamic>? copy, required PrinterSettings settings}) {
  final printed = b.printCount >= 1;
  if (printed && copy != null) {
    return BillPngSource(
      billLinesFromMaps(copy['lines']),
      (copy['charsPerLine'] as num?)?.toInt() ?? settings.charsPerLine,
      watermark: true,
      rebuilt: false,
      fileName: billPngFileName(b.billNumber, b.issuedAt),
    );
  }
  // The printer's own lines (billPrintLines = buildBillLines + frame) with
  // the current printer settings; a printed bill as its latest print.
  final data = (printed ? b.copyWith(printCount: b.printCount - 1) : b).toPrintData();
  return BillPngSource(
    billPrintLines(data, settings),
    settings.charsPerLine,
    watermark: printed,
    rebuilt: true,
    fileName: billPngFileName(b.billNumber, b.issuedAt, draft: !printed),
  );
}
