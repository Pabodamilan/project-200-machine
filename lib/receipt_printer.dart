// Loading Bill printing for the PrintX LQ58 (58 mm, 8-pin impact dot
// matrix, Bluetooth "Qsprinter", ESC/POS).
//
// - PrinterSettings: stored locally (SharedPreferences) on each phone.
// - buildBillLines / buildBillBytes: PURE functions (unit-tested). Every
//   text line fits charsPerLine, ASCII only. Both supervisors sign the
//   paper with a pen — nothing digital is printed or stored.
// - ReceiptPrinter: interface. Android uses Classic Bluetooth SPP through
//   the "noda/receipt_printer" MethodChannel in MainActivity.kt (no new pub
//   dependency). Web has no Bluetooth (isSupported == false); the UI prints
//   via the browser / PDF instead.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------- settings

// Company profiles for "Company on bill" (names + phone editable in
// Printer setup). The custom name ("Other") is typed on the bill screen.
const String kDefaultCompanyAName = 'NODA CIVIMECH ENGINEERING (PVT) LTD';
const String kDefaultCompanyBName = 'CEYLON MINERAL CORPORATION (PVT) LTD';
const String kDefaultCompanyPhone = '0112405727';
const int kMaxCompanyNameLength = 45;
const int kMaxCompanyPhoneLength = 20;
const int kMinCharsPerLine = 24;
const int kMaxCharsPerLine = 32;
// Defaults for NEW installs (measured on the real PrintX LQ58): spacing 2
// and 26 characters per line. Saved settings are never changed.
const int kDefaultCharsPerLine = 26;
const int kDefaultLetterSpacing = 2;
// Company name lines use their own letter spacing (ESC SP n, 1..4,
// default 2) so the bold letters stay readable on the 8-pin head; the rest
// of the bill uses the letterSpacing setting.
const int kMinCompanyLetterSpacing = 1;
const int kMaxCompanyLetterSpacing = 4;
const int kDefaultCompanyLetterSpacing = 2;
// Headings printed with "Bold headings" ON use spacing 1.
const int kBoldHeadingSpacing = 1;

// Width model for "does it fit", MEASURED on the real PrintX LQ58: at
// spacing 1, 28 characters fill about 87% of the printable width, i.e. a
// normal character cell is about 6.5 dots plus its ESC SP n gap, and the
// printable width is about 240 dots. Double width / double height multiply
// both the cell and the gap.
const double kCharCellDots = 6.5;
const double kPrintableWidthDots = 240;
// "Suggested characters per line" keeps a 6% margin.
const double kSuggestionFill = 0.94;

// floor(0.94 * 240 / (6.5 + spacing)): spacing 0 -> 34, 1 -> 30, 2 -> 26.
// Not clamped (the setup screen clamps to 24..32 when applying it).
int suggestedCharsPerLine(int spacing) =>
    (kSuggestionFill * kPrintableWidthDots / (kCharCellDots + spacing)).floor();

// Body font (ESC M n). Font A is the default.
enum BodyFont { a, b }

const Map<BodyFont, String> kBodyFontLabels = {
  BodyFont.a: 'Font A',
  BodyFont.b: 'Font B',
};

// Frame around the WHOLE bill. ASCII styles: inner width = characters per
// line minus 4 (Simple: "| " + text + " |") or minus 6 (Double: "|| " +
// text + " ||"). The GBK box style uses the printer's double-byte box
// characters (each 2 columns wide): EXPERIMENTAL.
enum FrameStyle { none, simpleAscii, doubleAscii, boxGbk }

const Map<FrameStyle, String> kFrameStyleLabels = {
  FrameStyle.none: 'None',
  FrameStyle.simpleAscii: 'Simple ASCII',
  FrameStyle.doubleAscii: 'Double ASCII',
  FrameStyle.boxGbk: 'Box drawing (GBK, experimental)',
};

// Inner width below this gets cramped: the setup screen warns.
const int kMinFrameInnerWidth = 22;

// The printed heading (bill, preview, web/PDF, Test print).
const String kBillHeading = 'LOADING DETAILS';

// How the company name lines are printed. Bold at normal size is the
// default: double height smudged on the real LQ58.
enum CompanyNameStyle { bold, doubleWidth, doubleHeight }

const Map<CompanyNameStyle, String> kCompanyNameStyleLabels = {
  CompanyNameStyle.bold: 'Bold',
  CompanyNameStyle.doubleWidth: 'Double width',
  CompanyNameStyle.doubleHeight: 'Double height',
};

// GS ! n value for each style.
int companyStyleSize(CompanyNameStyle s) => switch (s) {
  CompanyNameStyle.bold => kSizeNormal,
  CompanyNameStyle.doubleWidth => kSizeDoubleWidth,
  CompanyNameStyle.doubleHeight => kSizeDoubleHeight,
};

class PrinterSettings {
  final String? printerAddress;
  final String? printerName;
  final int charsPerLine; // 24..32
  final int letterSpacing; // 0..2 (ESC SP n)
  final CompanyNameStyle companyStyle;
  final int companyLetterSpacing; // 1..4, company name lines only
  final bool boldHeadings; // default OFF
  final BodyFont bodyFont; // ESC M n, default Font A
  final bool doubleStrike; // ESC G 1, default OFF
  final bool boldBody; // ESC E 1 on every non-heading line, default OFF
  final FrameStyle frame; // default None
  // Company profiles (a) and (b) for "Company on bill".
  final String companyAName;
  final String companyAPhone;
  final String companyBName;
  final String companyBPhone;

  const PrinterSettings({
    this.printerAddress,
    this.printerName,
    int charsPerLine = kDefaultCharsPerLine,
    int letterSpacing = kDefaultLetterSpacing,
    this.companyStyle = CompanyNameStyle.bold,
    int companyLetterSpacing = kDefaultCompanyLetterSpacing,
    this.boldHeadings = false,
    this.bodyFont = BodyFont.a,
    this.doubleStrike = false,
    this.boldBody = false,
    this.frame = FrameStyle.none,
    this.companyAName = kDefaultCompanyAName,
    this.companyAPhone = kDefaultCompanyPhone,
    this.companyBName = kDefaultCompanyBName,
    this.companyBPhone = kDefaultCompanyPhone,
  }) : charsPerLine = charsPerLine < kMinCharsPerLine
           ? kMinCharsPerLine
           : (charsPerLine > kMaxCharsPerLine ? kMaxCharsPerLine : charsPerLine),
       letterSpacing = letterSpacing < 0
           ? 0
           : (letterSpacing > 2 ? 2 : letterSpacing),
       companyLetterSpacing = companyLetterSpacing < kMinCompanyLetterSpacing
           ? kMinCompanyLetterSpacing
           : (companyLetterSpacing > kMaxCompanyLetterSpacing
                 ? kMaxCompanyLetterSpacing
                 : companyLetterSpacing);

  PrinterSettings copyWith({
    String? printerAddress,
    String? printerName,
    int? charsPerLine,
    int? letterSpacing,
    CompanyNameStyle? companyStyle,
    int? companyLetterSpacing,
    bool? boldHeadings,
    BodyFont? bodyFont,
    bool? doubleStrike,
    bool? boldBody,
    FrameStyle? frame,
    String? companyAName,
    String? companyAPhone,
    String? companyBName,
    String? companyBPhone,
  }) => PrinterSettings(
    printerAddress: printerAddress ?? this.printerAddress,
    printerName: printerName ?? this.printerName,
    charsPerLine: charsPerLine ?? this.charsPerLine,
    letterSpacing: letterSpacing ?? this.letterSpacing,
    companyStyle: companyStyle ?? this.companyStyle,
    companyLetterSpacing: companyLetterSpacing ?? this.companyLetterSpacing,
    boldHeadings: boldHeadings ?? this.boldHeadings,
    bodyFont: bodyFont ?? this.bodyFont,
    doubleStrike: doubleStrike ?? this.doubleStrike,
    boldBody: boldBody ?? this.boldBody,
    frame: frame ?? this.frame,
    companyAName: companyAName ?? this.companyAName,
    companyAPhone: companyAPhone ?? this.companyAPhone,
    companyBName: companyBName ?? this.companyBName,
    companyBPhone: companyBPhone ?? this.companyBPhone,
  );

  static const _kAddress = 'receipt_printer.address';
  static const _kName = 'receipt_printer.name';
  static const _kCpl = 'receipt_printer.charsPerLine';
  static const _kSpacing = 'receipt_printer.letterSpacing';
  static const _kCompanyStyle = 'receipt_printer.companyStyle';
  static const _kCompanySpacing = 'receipt_printer.companyLetterSpacing';
  static const _kBoldHeadings = 'receipt_printer.boldHeadings';
  static const _kBodyFont = 'receipt_printer.bodyFont';
  static const _kDoubleStrike = 'receipt_printer.doubleStrike';
  static const _kBoldBody = 'receipt_printer.boldBody';
  static const _kFrame = 'receipt_printer.frame';
  static const _kCompanyAName = 'receipt_printer.companyAName';
  static const _kCompanyAPhone = 'receipt_printer.companyAPhone';
  static const _kCompanyBName = 'receipt_printer.companyBName';
  static const _kCompanyBPhone = 'receipt_printer.companyBPhone';

  // True when this phone has saved any style value (not just a printer):
  // "Bill print style" then offers them as the central settings.
  static Future<bool> hasLocalStyle() async {
    final p = await SharedPreferences.getInstance();
    return [
      _kCpl, _kSpacing, _kCompanyStyle, _kCompanySpacing, _kBoldHeadings, _kBodyFont, _kDoubleStrike,
      _kBoldBody, _kFrame, _kCompanyAName, _kCompanyAPhone, _kCompanyBName, _kCompanyBPhone,
    ].any(p.containsKey);
  }

  static Future<PrinterSettings> load() async {
    final p = await SharedPreferences.getInstance();
    final styleName = p.getString(_kCompanyStyle);
    return PrinterSettings(
      printerAddress: p.getString(_kAddress),
      printerName: p.getString(_kName),
      charsPerLine: p.getInt(_kCpl) ?? kDefaultCharsPerLine,
      letterSpacing: p.getInt(_kSpacing) ?? kDefaultLetterSpacing,
      companyStyle: CompanyNameStyle.values.firstWhere(
        (s) => s.name == styleName,
        orElse: () => CompanyNameStyle.bold,
      ),
      companyLetterSpacing:
          p.getInt(_kCompanySpacing) ?? kDefaultCompanyLetterSpacing,
      boldHeadings: p.getBool(_kBoldHeadings) ?? false,
      bodyFont: p.getString(_kBodyFont) == BodyFont.b.name ? BodyFont.b : BodyFont.a,
      doubleStrike: p.getBool(_kDoubleStrike) ?? false,
      boldBody: p.getBool(_kBoldBody) ?? false,
      frame: FrameStyle.values.firstWhere(
        (f) => f.name == p.getString(_kFrame),
        orElse: () => FrameStyle.none,
      ),
      companyAName: p.getString(_kCompanyAName) ?? kDefaultCompanyAName,
      companyAPhone: p.getString(_kCompanyAPhone) ?? kDefaultCompanyPhone,
      companyBName: p.getString(_kCompanyBName) ?? kDefaultCompanyBName,
      companyBPhone: p.getString(_kCompanyBPhone) ?? kDefaultCompanyPhone,
    );
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    if (printerAddress == null) {
      await p.remove(_kAddress);
      await p.remove(_kName);
    } else {
      await p.setString(_kAddress, printerAddress!);
      await p.setString(_kName, printerName ?? '');
    }
    await p.setInt(_kCpl, charsPerLine);
    await p.setInt(_kSpacing, letterSpacing);
    await p.setString(_kCompanyStyle, companyStyle.name);
    await p.setInt(_kCompanySpacing, companyLetterSpacing);
    await p.setBool(_kBoldHeadings, boldHeadings);
    await p.setString(_kBodyFont, bodyFont.name);
    await p.setBool(_kDoubleStrike, doubleStrike);
    await p.setBool(_kBoldBody, boldBody);
    await p.setString(_kFrame, frame.name);
    await p.setString(_kCompanyAName, companyAName);
    await p.setString(_kCompanyAPhone, companyAPhone);
    await p.setString(_kCompanyBName, companyBName);
    await p.setString(_kCompanyBPhone, companyBPhone);
  }
}

// ------------------------------------------------------- company on bill

class BillCompany {
  final String name;
  final String phone; // '' = no TEL line
  const BillCompany(this.name, this.phone);
  @override
  bool operator ==(Object other) => other is BillCompany && other.name == name && other.phone == phone;
  @override
  int get hashCode => Object.hash(name, phone);
  @override
  String toString() => '$name / $phone';
}

String? validateCompanyName(String? raw) {
  final t = (raw ?? '').trim();
  if (t.isEmpty) return 'Type the company name.';
  if (!isPrintableAscii(t)) return 'Use English letters, numbers and symbols only.';
  if (t.length > kMaxCompanyNameLength) return 'At most $kMaxCompanyNameLength characters.';
  return null;
}

// Optional (empty = no TEL line).
String? validateCompanyPhone(String? raw) {
  final t = (raw ?? '').trim();
  if (!isPrintableAscii(t)) return 'Use English letters, numbers and symbols only.';
  if (t.length > kMaxCompanyPhoneLength) return 'At most $kMaxCompanyPhoneLength characters.';
  return null;
}

// (a) NODA, (b) CEYLON MINERAL, or a typed name.
enum CompanyOption { a, b, custom }

// "Company on bill" selection, remembered on the phone. Default (a). The
// custom name's TEL is its own optional number, else the number of the
// last profile (a or b) that was chosen.
class BillCompanyChoice {
  final CompanyOption option;
  final String customName;
  final String customPhone;
  final CompanyOption lastProfile; // a or b
  const BillCompanyChoice({
    this.option = CompanyOption.a,
    this.customName = '',
    this.customPhone = '',
    this.lastProfile = CompanyOption.a,
  });

  BillCompanyChoice copyWith({
    CompanyOption? option,
    String? customName,
    String? customPhone,
  }) {
    final o = option ?? this.option;
    return BillCompanyChoice(
      option: o,
      customName: customName ?? this.customName,
      customPhone: customPhone ?? this.customPhone,
      lastProfile: o == CompanyOption.custom ? lastProfile : o,
    );
  }

  static BillCompany profile(PrinterSettings s, CompanyOption o) => o == CompanyOption.b
      ? BillCompany(s.companyBName.trim(), s.companyBPhone.trim())
      : BillCompany(s.companyAName.trim(), s.companyAPhone.trim());

  BillCompany resolve(PrinterSettings s) {
    if (option != CompanyOption.custom) return profile(s, option);
    final phone = customPhone.trim();
    return BillCompany(
      customName.trim(),
      phone.isNotEmpty ? phone : profile(s, lastProfile).phone,
    );
  }

  // Null when OK.
  String? get error => option != CompanyOption.custom
      ? null
      : (validateCompanyName(customName) ?? validateCompanyPhone(customPhone));

  static const _kOption = 'loading_bill.company';
  static const _kCustomName = 'loading_bill.customCompanyName';
  static const _kCustomPhone = 'loading_bill.customCompanyPhone';
  static const _kLastProfile = 'loading_bill.lastCompanyProfile';

  static Future<BillCompanyChoice> load() async {
    final p = await SharedPreferences.getInstance();
    CompanyOption parse(String? n, CompanyOption d) =>
        CompanyOption.values.firstWhere((o) => o.name == n, orElse: () => d);
    final last = parse(p.getString(_kLastProfile), CompanyOption.a);
    return BillCompanyChoice(
      option: parse(p.getString(_kOption), CompanyOption.a),
      customName: p.getString(_kCustomName) ?? '',
      customPhone: p.getString(_kCustomPhone) ?? '',
      lastProfile: last == CompanyOption.custom ? CompanyOption.a : last,
    );
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kOption, option.name);
    await p.setString(_kCustomName, customName);
    await p.setString(_kCustomPhone, customPhone);
    await p.setString(_kLastProfile, lastProfile.name);
  }
}

// ------------------------------------------------------------ bill content

// Everything the paper needs, nothing else. No unloading-side name field
// exists on purpose: that block is for handwriting.
class BillPrintData {
  // Header: the company chosen when the bill was first saved, and its
  // phone ('' = no TEL line, e.g. bills saved before companyPhone existed).
  final String companyName;
  final String companyPhone;
  final String billNumber;
  final DateTime issuedAt;
  final String lorryNumber;
  // The load's type/material exactly as stored (work_records.category,
  // e.g. EX-SOIL). Empty -> the "Type" line is omitted.
  final String materialType;
  final String loadingSiteName;
  final String unloadingSiteName;
  final String supervisorName;
  // Successful prints so far. The bill shows "PRINT n" with n = this
  // print's own number (printCount + 1) = printNumber of its saved copy.
  final int printCount;

  const BillPrintData({
    this.companyName = '',
    this.companyPhone = '',
    required this.billNumber,
    required this.issuedAt,
    required this.lorryNumber,
    this.materialType = '',
    required this.loadingSiteName,
    required this.unloadingSiteName,
    required this.supervisorName,
    this.printCount = 0,
  });
}

const int kAlignLeft = 0;
const int kAlignCenter = 1;
// GS ! n
const int kSizeNormal = 0x00;
const int kSizeDoubleHeight = 0x01;
const int kSizeDoubleWidth = 0x10;

class BillLine {
  final String text;
  final int align;
  final bool bold;
  final int size; // GS ! n
  final int? charSpacing; // null = the letterSpacing setting
  // true = "Bold body text" does not apply (headings, Test print samples).
  final bool fixedWeight;
  final BodyFont? font; // null = the bodyFont setting
  final bool? doubleStrike; // null = the doubleStrike setting
  // Frame: border + padding printed before / after `text`, always normal
  // weight and size at the body letter spacing. Box characters (GBK) are
  // sent in the printer's Chinese mode.
  final String frameLeft;
  final String frameRight;
  const BillLine(
    this.text, {
    this.align = kAlignLeft,
    this.bold = false,
    this.size = kSizeNormal,
    this.charSpacing,
    this.fixedWeight = false,
    this.font,
    this.doubleStrike,
    this.frameLeft = '',
    this.frameRight = '',
  });
  bool get framed => frameLeft.isNotEmpty || frameRight.isNotEmpty;
  bool get usesGbk => _hasGbk(frameLeft) || _hasGbk(frameRight);
  // Printed columns of the text part (double width = 2 per character).
  int get textColumns => text.length * (doubleWidth ? 2 : 1);
  bool get doubleWidth => size & kSizeDoubleWidth != 0;
  bool get doubleHeight => size & kSizeDoubleHeight != 0;
  @override
  String toString() => '$frameLeft$text$frameRight';
}

// ASCII printable only; anything else (Sinhala, Tamil, emoji, accents)
// becomes '?'. Tabs / newlines become spaces.
String asciiOnly(String s) {
  final b = StringBuffer();
  for (final r in s.runes) {
    if (r == 0x09 || r == 0x0A || r == 0x0D) {
      b.write(' ');
    } else if (r >= 0x20 && r <= 0x7E) {
      b.writeCharCode(r);
    } else {
      b.write('?');
    }
  }
  return b.toString();
}

bool isPrintableAscii(String s) => s.runes.every((r) => r >= 0x20 && r <= 0x7E);

// Word-boundary wrap to `width`; words longer than width are hard-split.
List<String> wrapWords(String text, int width, {String indent = ''}) {
  final avail = width - indent.length;
  final words = asciiOnly(text)
      .split(' ')
      .where((w) => w.isNotEmpty)
      .toList();
  if (words.isEmpty) return [indent.trimRight()];
  final out = <String>[];
  var line = '';
  for (var w in words) {
    while (w.length > avail) {
      if (line.isNotEmpty) {
        out.add('$indent$line');
        line = '';
      }
      out.add('$indent${w.substring(0, avail)}');
      w = w.substring(avail);
    }
    if (w.isEmpty) continue;
    if (line.isEmpty) {
      line = w;
    } else if (line.length + 1 + w.length <= avail) {
      line = '$line $w';
    } else {
      out.add('$indent$line');
      line = w;
    }
  }
  if (line.isNotEmpty) out.add('$indent$line');
  return out;
}

String _two(int n) => n.toString().padLeft(2, '0');
String formatBillDateTime(DateTime d) =>
    '${d.year}-${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)}';

// Usable width in dots for lines with their own spacing (company name,
// bold headings): what charsPerLine characters take at the normal
// letterSpacing, but never more than the measured printable width.
double paperWidthDots(PrinterSettings s) {
  final chosen = s.charsPerLine * (kCharCellDots + s.letterSpacing);
  return chosen < kPrintableWidthDots ? chosen : kPrintableWidthDots;
}

// Width of one printed line in dots. Double width multiplies the cell and
// its ESC SP gap.
double lineWidthDots(int chars, int spacing, {bool doubleWidth = false}) =>
    chars * (kCharCellDots + spacing) * (doubleWidth ? 2 : 1);

// How many characters fit on one line at this spacing.
int charsThatFit(PrinterSettings s, int spacing, {bool doubleWidth = false}) {
  final n = (paperWidthDots(s) / lineWidthDots(1, spacing, doubleWidth: doubleWidth)).floor();
  return n < 1 ? 1 : n;
}

// ------------------------------------------------------------------ frame

// GBK double-byte codes of the box characters (Chinese mode, FS &).
const Map<String, List<int>> kGbkBoxBytes = {
  '┌': [0xA9, 0xB0],
  '┐': [0xA9, 0xB4],
  '└': [0xA9, 0xB8],
  '┘': [0xA9, 0xBC],
  '─': [0xA9, 0xA4],
  '│': [0xA9, 0xA6],
};
bool _hasGbk(String t) => t.runes.any((r) => r > 0x7E);

// Columns a frame side takes (border only, without the 1-space padding).
int frameSideColumns(FrameStyle f) => switch (f) {
  FrameStyle.none => 0,
  FrameStyle.simpleAscii => 1,
  FrameStyle.doubleAscii => 2,
  FrameStyle.boxGbk => 2, // one double-byte character
};

// Total printed columns of a framed line. GBK characters are 2 columns,
// so the box frame is an even width (one column less for an odd cpl).
int frameOuterColumns(int charsPerLine, FrameStyle f) =>
    f == FrameStyle.boxGbk && charsPerLine.isOdd ? charsPerLine - 1 : charsPerLine;

// Text width inside the frame (= charsPerLine with no frame).
int contentWidthFor(int charsPerLine, FrameStyle f) => f == FrameStyle.none
    ? charsPerLine
    : frameOuterColumns(charsPerLine, f) - 2 * (frameSideColumns(f) + 1);

int contentWidth(PrinterSettings s, [FrameStyle? f]) =>
    contentWidthFor(s.charsPerLine, f ?? s.frame);

// Wrap `content` (lines laid out for contentWidth) in the frame: top edge,
// every line as border + padding + text + padding + border, bottom edge.
// Centering inside the frame is done with spaces. No frame -> unchanged.
List<BillLine> applyFrame(List<BillLine> content, PrinterSettings s, [FrameStyle? style]) {
  final f = style ?? s.frame;
  if (f == FrameStyle.none) return content;
  final outer = frameOuterColumns(s.charsPerLine, f);
  final inner = contentWidthFor(s.charsPerLine, f);
  final (top, bottom, side) = switch (f) {
    FrameStyle.simpleAscii => ('+${'-' * (outer - 2)}+', '+${'-' * (outer - 2)}+', '|'),
    FrameStyle.doubleAscii => ('=' * outer, '=' * outer, '||'),
    _ => (
        '┌${'─' * ((outer - 4) ~/ 2)}┐',
        '└${'─' * ((outer - 4) ~/ 2)}┘',
        '│',
      ),
  };
  final out = <BillLine>[BillLine('', frameLeft: top)];
  for (final l in content) {
    final pad = inner - l.textColumns;
    final left = l.align == kAlignCenter && pad > 0 ? pad ~/ 2 : 0;
    final right = pad - left < 0 ? 0 : pad - left;
    out.add(
      BillLine(
        l.text,
        bold: l.bold,
        size: l.size,
        fixedWeight: l.fixedWeight,
        font: l.font,
        doubleStrike: l.doubleStrike,
        frameLeft: '$side ${' ' * left}',
        frameRight: '${' ' * right} $side',
      ),
    );
  }
  out.add(BillLine('', frameLeft: bottom));
  return out;
}

// --------------------------------------------------------- company header

List<String> _words(String t) =>
    asciiOnly(t).split(' ').where((w) => w.isNotEmpty).toList();

int _longestWord(String t) => _words(t).fold<int>(0, (a, w) => w.length > a ? w.length : a);

// Word-boundary split into the FEWEST lines that fit `width`, with the
// line lengths balanced (e.g. NODA CIVIMECH / ENGINEERING (PVT) LTD).
// A word longer than the width is hard-split (wrapWords).
List<String> splitBalanced(String text, int width) {
  final words = _words(text);
  if (words.isEmpty) return const [];
  if (words.any((w) => w.length > width)) return wrapWords(text, width);
  final count = wrapWords(text, width).length;
  for (var limit = _longestWord(text); limit <= width; limit++) {
    final l = wrapWords(text, limit);
    if (l.length <= count) return l;
  }
  return wrapWords(text, width);
}

// The company spacing actually used without a frame: the requested one
// (default: the setting), lowered until the longest WORD of the name fits
// on one line. Never below 1. With a frame every line prints at the body
// letter spacing so the borders line up.
int effectiveCompanySpacing(
  PrinterSettings s,
  String companyName, {
  int? requested,
  CompanyNameStyle? style,
}) {
  if (s.frame != FrameStyle.none) return s.letterSpacing;
  final dw = (style ?? s.companyStyle) == CompanyNameStyle.doubleWidth;
  var n = (requested ?? s.companyLetterSpacing)
      .clamp(kMinCompanyLetterSpacing, kMaxCompanyLetterSpacing);
  final longest = _longestWord(companyName);
  while (n > kMinCompanyLetterSpacing &&
      charsThatFit(s, n, doubleWidth: dw) < longest) {
    n--;
  }
  return n;
}

// The company name: bold, centered, in the given style, split on word
// boundaries into as many lines as needed. Double width falls back to
// normal width when a word can't fit even at spacing 1.
List<BillLine> companyNameLines(
  String companyName,
  PrinterSettings s,
  CompanyNameStyle style, {
  int? spacing,
}) {
  final name = asciiOnly(companyName).trim();
  if (name.isEmpty) return const [];
  final framed = s.frame != FrameStyle.none;
  var st = style;
  int widthFor(CompanyNameStyle x, int n) {
    final dw = x == CompanyNameStyle.doubleWidth;
    if (framed) return dw ? contentWidth(s) ~/ 2 : contentWidth(s);
    return charsThatFit(s, n, doubleWidth: dw);
  }

  var n = effectiveCompanySpacing(s, name, requested: spacing, style: st);
  if (st == CompanyNameStyle.doubleWidth && _longestWord(name) > widthFor(st, n)) {
    st = CompanyNameStyle.bold;
    n = effectiveCompanySpacing(s, name, requested: spacing, style: st);
  }
  return [
    for (final l in splitBalanced(name, widthFor(st, n)))
      BillLine(
        l,
        align: kAlignCenter,
        bold: true,
        size: companyStyleSize(st),
        charSpacing: framed ? null : n,
      ),
  ];
}

// "TEL: <phone>" centered, normal weight; nothing when there is no phone.
List<BillLine> companyPhoneLines(String phone, int width) {
  final p = asciiOnly(phone).trim();
  if (p.isEmpty) return const [];
  return [
    for (final l in wrapWords('TEL: $p', width))
      BillLine(l, align: kAlignCenter, fixedWeight: true),
  ];
}

// Company name + TEL line (the bill header).
List<BillLine> companyHeaderLines(BillCompany c, PrinterSettings s) => [
  ...companyNameLines(c.name, s, s.companyStyle),
  ...companyPhoneLines(c.phone, contentWidth(s)),
];

// Section headings: normal by default; "Bold headings" = bold, spacing 1
// (with a frame: the body spacing, so the borders line up).
const List<String> kBillHeadings = [
  'LOADING SITE:',
  'UNLOADING SITE:',
  'SUPERVISOR:',
  'RECEIVED BY (UNLOADING):',
];

List<BillLine> headingLines(String heading, PrinterSettings s, {bool? bold}) {
  final b = bold ?? s.boldHeadings;
  final framed = s.frame != FrameStyle.none;
  final spacing = b && !framed ? kBoldHeadingSpacing : null;
  final width = b && !framed ? charsThatFit(s, kBoldHeadingSpacing) : contentWidth(s);
  return [
    for (final l in wrapWords(heading, width))
      BillLine(l, bold: b, charSpacing: spacing, fixedWeight: true),
  ];
}

// The bill CONTENT, laid out for contentWidth (inside the frame when one
// is set). billPrintLines adds the frame.
List<BillLine> buildBillLines(BillPrintData bill, PrinterSettings s) {
  final w = contentWidth(s);
  final lines = <BillLine>[];
  final dashed = BillLine('-' * w);

  void text(String t, {int align = kAlignLeft, bool bold = false}) {
    for (final l in wrapWords(t, w)) {
      lines.add(BillLine(l, align: align, bold: bold));
    }
  }

  // "Label: value" on one line when it fits, else label line + value
  // wrapped with a 1-space indent.
  void field(String label, String value) {
    final v = asciiOnly(value).trim();
    final one = '$label: $v';
    if (one.length <= w) {
      lines.add(BillLine(one));
    } else {
      lines.add(BillLine('$label:'));
      for (final l in wrapWords(v, w, indent: ' ')) {
        lines.add(BillLine(l));
      }
    }
  }

  void block(String label, String value) {
    lines.addAll(headingLines('$label:', s));
    final v = asciiOnly(value).trim();
    for (final l in wrapWords(v.isEmpty ? '-' : v, w, indent: ' ')) {
      lines.add(BillLine(l));
    }
  }

  String dotted(String label) => '$label: ${'.' * (w - label.length - 2)}';

  lines.addAll(companyHeaderLines(BillCompany(bill.companyName, bill.companyPhone), s));
  lines.add(dashed);
  text(kBillHeading, align: kAlignCenter, bold: true);
  text(billPrintNumberLine(bill.printCount), align: kAlignCenter, bold: true);
  field('Bill No', bill.billNumber);
  field('Date', formatBillDateTime(bill.issuedAt));
  field('Lorry', bill.lorryNumber);
  if (asciiOnly(bill.materialType).trim().isNotEmpty) {
    field('Type', bill.materialType);
  }
  lines.add(dashed);
  block('LOADING SITE', bill.loadingSiteName);
  block('UNLOADING SITE', bill.unloadingSiteName);
  lines.add(dashed);
  block('SUPERVISOR', bill.supervisorName);
  lines.add(BillLine(dotted('Sign')));
  lines.add(dashed);
  // Unloading side: blank lines for HANDWRITING only. One empty line before
  // "Name:" and before "Sign:" (the line after "Name:" serves as the one
  // before "Sign:").
  lines.addAll(headingLines('RECEIVED BY (UNLOADING):', s));
  lines.add(const BillLine(''));
  lines.add(BillLine(dotted('Name')));
  lines.add(const BillLine(''));
  lines.add(BillLine(dotted('Sign')));
  lines.add(const BillLine(''));
  lines.add(dashed);
  text('Thank you', align: kAlignCenter);
  return lines;
}

// ESC/POS command bytes.
const int _esc = 0x1B;
const int _gs = 0x1D;
const int _lf = 0x0A;
List<int> escInit() => [_esc, 0x40];
List<int> escAlign(int a) => [_esc, 0x61, a];
List<int> escBold(bool on) => [_esc, 0x45, on ? 1 : 0];
List<int> gsSize(int n) => [_gs, 0x21, n];
List<int> escCharSpacing(int n) => [_esc, 0x20, n];
List<int> escFeed(int n) => [_esc, 0x64, n];
List<int> escFont(BodyFont f) => [_esc, 0x4D, f == BodyFont.b ? 1 : 0];
List<int> escDoubleStrike(bool on) => [_esc, 0x47, on ? 1 : 0];

// ESC @, then the body font, double strike and letter spacing.
List<int> billStartBytes(PrinterSettings s) => [
  ...escInit(),
  ...escFont(s.bodyFont),
  ...escDoubleStrike(s.doubleStrike),
  ...escCharSpacing(s.letterSpacing),
];
const int kTrailingFeedLines = 4;

// Chinese (GBK) mode for the box frame: FS & on, FS S 0 (2 x letter
// spacing) so a 2-column box character matches 2 ASCII cells; FS S 0 0 and
// FS . back to ASCII mode right after the frame. EXPERIMENTAL.
const int _fs = 0x1C;
List<int> fsChineseOn(int letterSpacing) => [_fs, 0x26, _fs, 0x53, 0, 2 * letterSpacing];
List<int> fsChineseOff() => [_fs, 0x53, 0, 0, _fs, 0x2E];

// Frame border text -> bytes (GBK codes for the box characters).
List<int> frameBytes(String t) => [
  for (final r in t.runes)
    ...(kGbkBoxBytes[String.fromCharCode(r)] ?? asciiOnly(String.fromCharCode(r)).codeUnits),
];

Uint8List encodeBillLines(List<BillLine> lines, PrinterSettings s) {
  final out = <int>[...billStartBytes(s)];
  var align = -1;
  var bold = false;
  var size = kSizeNormal;
  var spacing = s.letterSpacing;
  var font = s.bodyFont;
  var strike = s.doubleStrike;
  var chinese = false;
  void setBold(bool b) {
    if (b != bold) {
      out.addAll(escBold(b));
      bold = b;
    }
  }

  void setSize(int n) {
    if (n != size) {
      out.addAll(gsSize(n));
      size = n;
    }
  }

  for (final l in lines) {
    final wantChinese = l.usesGbk;
    if (wantChinese != chinese) {
      out.addAll(wantChinese ? fsChineseOn(s.letterSpacing) : fsChineseOff());
      chinese = wantChinese;
    }
    final wantFont = l.font ?? s.bodyFont;
    if (wantFont != font) {
      out.addAll(escFont(wantFont));
      font = wantFont;
    }
    final wantStrike = l.doubleStrike ?? s.doubleStrike;
    if (wantStrike != strike) {
      out.addAll(escDoubleStrike(wantStrike));
      strike = wantStrike;
    }
    // Framed lines: everything at the body spacing so the borders line up.
    final wantSpacing = l.framed ? s.letterSpacing : (l.charSpacing ?? s.letterSpacing);
    if (wantSpacing != spacing) {
      out.addAll(escCharSpacing(wantSpacing));
      spacing = wantSpacing;
    }
    final wantAlign = l.framed ? kAlignLeft : l.align;
    if (wantAlign != align) {
      out.addAll(escAlign(wantAlign));
      align = wantAlign;
    }
    final wantBold = l.bold || (s.boldBody && !l.fixedWeight);
    if (l.framed) {
      setBold(false);
      setSize(kSizeNormal);
      out.addAll(frameBytes(l.frameLeft));
      if (l.text.isNotEmpty) {
        setBold(wantBold);
        setSize(l.size);
        out.addAll(asciiOnly(l.text).codeUnits);
        setBold(false);
        setSize(kSizeNormal);
      }
      out.addAll(frameBytes(l.frameRight));
    } else {
      setBold(wantBold);
      setSize(l.size);
      out.addAll(asciiOnly(l.text).codeUnits);
    }
    out.add(_lf);
  }
  if (chinese) out.addAll(fsChineseOff());
  out.addAll(resetBytes());
  out.addAll(escFeed(kTrailingFeedLines));
  return Uint8List.fromList(out);
}

// End of every print: back to printer defaults (normal size, bold off,
// double strike off, Font A, spacing 0), then the paper feed.
List<int> resetBytes() => [
  ...gsSize(kSizeNormal),
  ...escBold(false),
  ...escDoubleStrike(false),
  ...escFont(BodyFont.a),
  ...escCharSpacing(0),
];

// What goes on the paper: the content inside the frame setting.
List<BillLine> billPrintLines(BillPrintData bill, PrinterSettings s) =>
    applyFrame(buildBillLines(bill, s), s);

Uint8List buildBillBytes(BillPrintData bill, PrinterSettings settings) =>
    encodeBillLines(billPrintLines(bill, settings), settings);

// A clearly fake sample for "Test print" — never a real bill number.
const String kSampleBillNumber = 'SAMPLE-0000';
// "PRINT 1" on the first print, "PRINT 2" on the next, ...
String billPrintNumberLine(int printCountBefore) => 'PRINT ${printCountBefore + 1}';

BillPrintData sampleBill([BillCompany company = const BillCompany(kDefaultCompanyAName, kDefaultCompanyPhone)]) =>
    BillPrintData(
  companyName: company.name,
  companyPhone: company.phone,
  billNumber: kSampleBillNumber,
  issuedAt: DateTime(2026, 1, 15, 9, 30),
  lorryNumber: 'XX-0000',
  materialType: 'EX-SOIL',
  loadingSiteName: 'SAMPLE LOADING SITE',
  unloadingSiteName: 'SAMPLE UNLOADING YARD',
  supervisorName: 'SAMPLE SUPERVISOR',
);

// "Test print" (company = the one chosen on the bill screen, default (a)):
// the company name in bold at spacing 1..4 (each labelled; a spacing that
// had to be lowered says so), Double width and Double height, headings
// normal vs bold, CLARITY, FRAME (the sample header in every frame style),
// then a fake sample bill with the current settings (and frame).
List<BillLine> buildTestPrintLines(PrinterSettings settings, {BillCompany? company}) {
  final c = company ?? BillCompanyChoice.profile(settings, CompanyOption.a);
  // Sample sections print without a frame, at the full width.
  final s = settings.copyWith(frame: FrameStyle.none);
  final w = s.charsPerLine;
  final dashed = BillLine('-' * w);
  final lines = <BillLine>[
    const BillLine('*** TEST PRINT ***', align: kAlignCenter, bold: true),
    const BillLine('NOT A REAL BILL', align: kAlignCenter),
    dashed,
  ];
  void label(String t) {
    for (final l in wrapWords(t, w)) {
      lines.add(BillLine(l));
    }
  }

  for (var n = kMinCompanyLetterSpacing; n <= kMaxCompanyLetterSpacing; n++) {
    final used = effectiveCompanySpacing(s, c.name, requested: n, style: CompanyNameStyle.bold);
    label(used == n ? 'SPACING $n' : 'SPACING $n (FITS ONLY $used)');
    lines.addAll(companyNameLines(c.name, s, CompanyNameStyle.bold, spacing: n));
    lines.add(dashed);
  }
  for (final style in [CompanyNameStyle.doubleWidth, CompanyNameStyle.doubleHeight]) {
    label('STYLE: ${kCompanyNameStyleLabels[style]!.toUpperCase()}');
    lines.addAll(companyNameLines(c.name, s, style));
    lines.add(dashed);
  }
  label('HEADINGS NORMAL:');
  lines.addAll(headingLines('LOADING SITE:', s, bold: false));
  label('HEADINGS BOLD:');
  lines.addAll(headingLines('LOADING SITE:', s, bold: true));
  lines.add(dashed);
  lines.addAll(clarityLines(s));
  lines.addAll(frameSectionLines(settings, c));
  label(
    'SAMPLE BILL: ${kCompanyNameStyleLabels[settings.companyStyle]}, spacing '
    '${effectiveCompanySpacing(settings, c.name)}, headings '
    '${settings.boldHeadings ? 'bold' : 'normal'}, frame ${kFrameStyleLabels[settings.frame]}',
  );
  lines.add(const BillLine(''));
  lines.addAll(billPrintLines(sampleBill(c), settings));
  return lines;
}

// Test print "FRAME" section: the sample bill header (company name, TEL,
// a few lines) in every frame style, each labelled.
List<BillLine> frameSectionLines(PrinterSettings settings, BillCompany c) {
  final w = settings.charsPerLine;
  final out = <BillLine>[
    const BillLine('FRAME', bold: true, fixedWeight: true),
    BillLine('-' * w),
  ];
  for (final f in FrameStyle.values) {
    for (final l in wrapWords('FRAME: ${kFrameStyleLabels[f]!.toUpperCase()}', w)) {
      out.add(BillLine(l, fixedWeight: true));
    }
    final s = settings.copyWith(frame: f);
    final iw = contentWidth(s);
    final content = <BillLine>[
      ...companyHeaderLines(c, s),
      BillLine('-' * iw),
      for (final l in wrapWords(kBillHeading, iw)) BillLine(l, align: kAlignCenter, bold: true),
      for (final t in ['Bill No: $kSampleBillNumber', 'Lorry: XX-0000', 'Type: EX-SOIL'])
        for (final l in wrapWords(t, iw)) BillLine(l),
    ];
    out.addAll(applyFrame(content, s));
    out.add(const BillLine(''));
  }
  return out;
}

// Test print "CLARITY" section: the same 3 sample lines in each font /
// double strike / bold variant, at the current letter spacing, each
// labelled. Sample lines keep their exact text when they fit, else wrap.
const List<String> kClaritySampleLines = [
  'LOADING SITE: WEWELPANAWA SITE',
  'Lorry: LK-6085  Bill No: 4711',
  'SUPERVISOR: Test supervisor',
];

const List<(String, BodyFont, bool, bool)> kClarityVariants = [
  // (label, font, double strike, bold)
  ('A', BodyFont.a, false, false),
  ('B', BodyFont.b, false, false),
  ('A + DOUBLE STRIKE', BodyFont.a, true, false),
  ('B + DOUBLE STRIKE', BodyFont.b, true, false),
  ('A + BOLD', BodyFont.a, false, true),
  ('B + BOLD', BodyFont.b, false, true),
];

List<BillLine> clarityLines(PrinterSettings s) {
  final w = s.charsPerLine;
  final out = <BillLine>[
    const BillLine('CLARITY', bold: true, fixedWeight: true),
    BillLine('-' * w),
  ];
  for (final (label, font, strike, bold) in kClarityVariants) {
    out.add(BillLine(label, fixedWeight: true));
    for (final sample in kClaritySampleLines) {
      final parts = sample.length <= w ? [sample] : wrapWords(sample, w);
      for (final t in parts) {
        out.add(
          BillLine(t, font: font, doubleStrike: strike, bold: bold, fixedWeight: true),
        );
      }
    }
    out.add(BillLine('-' * w));
  }
  return out;
}

Uint8List buildTestPrintBytes(PrinterSettings s, {BillCompany? company}) =>
    encodeBillLines(buildTestPrintLines(s, company: company), s);

// Rulers of 24..34 characters at the current spacing and font. Under each
// ruler: "LAST FULL LINE: n" — find the last ruler that printed on ONE line
// and read n under it. Then a 28-character line and a double-height line.
const int kCalibrationMinChars = 24;
const int kCalibrationMaxChars = 34;

Uint8List buildCalibrationBytes(PrinterSettings s) {
  const digits = '1234567890';
  String ruler(int n) => (digits * 4).substring(0, n);
  final out = <int>[...billStartBytes(s)];
  void line(String t) => out
    ..addAll(t.codeUnits)
    ..add(_lf);
  out.addAll(escAlign(kAlignLeft));
  line('CALIBRATION');
  line('spacing ${s.letterSpacing} ${kBodyFontLabels[s.bodyFont]}');
  for (var n = kCalibrationMinChars; n <= kCalibrationMaxChars; n++) {
    line(ruler(n));
    line('LAST FULL LINE: $n');
  }
  line('28 chars:');
  line('#' * 28);
  out.addAll(gsSize(kSizeDoubleHeight));
  line('DOUBLE HEIGHT');
  out.addAll(resetBytes());
  out.addAll(escFeed(kTrailingFeedLines));
  return Uint8List.fromList(out);
}

// ------------------------------------------------------------- printer I/O

enum PrinterErrorKind {
  unsupported,
  noBluetooth,
  bluetoothOff,
  permissionDenied,
  noPrinterChosen,
  notPaired,
  printerUnavailable,
  unknown,
}

class PrinterException implements Exception {
  final PrinterErrorKind kind;
  final String? detail;
  const PrinterException(this.kind, [this.detail]);

  String get message => switch (kind) {
    PrinterErrorKind.unsupported =>
      'Bluetooth printing is only available in the Android app.',
    PrinterErrorKind.noBluetooth => 'This phone has no Bluetooth.',
    PrinterErrorKind.bluetoothOff =>
      'Bluetooth is OFF. Turn Bluetooth on and try again.',
    PrinterErrorKind.permissionDenied =>
      'Bluetooth permission was denied. Allow "Nearby devices" for this app '
          'in Android Settings > Apps, then try again.',
    PrinterErrorKind.noPrinterChosen =>
      'No printer chosen. Open Printer setup and pick the paired printer.',
    PrinterErrorKind.notPaired =>
      'The chosen printer is not paired. Pair "Qsprinter" in Android '
          'Bluetooth settings, then choose it in Printer setup.',
    PrinterErrorKind.printerUnavailable =>
      'Could not reach the printer. Check it is switched ON, close by, '
          'and has paper, then try again.',
    PrinterErrorKind.unknown => 'Printing failed${detail == null ? '' : ': $detail'}',
  };

  @override
  String toString() => message;
}

class PrinterDevice {
  final String name;
  final String address;
  const PrinterDevice(this.name, this.address);
}

abstract class ReceiptPrinter {
  bool get isSupported;
  Future<bool> requestPermission();
  Future<List<PrinterDevice>> pairedDevices();
  // Connect, send, disconnect. Throws PrinterException.
  Future<void> printBytes(String address, Uint8List bytes);
}

class UnsupportedReceiptPrinter implements ReceiptPrinter {
  const UnsupportedReceiptPrinter();
  @override
  bool get isSupported => false;
  @override
  Future<bool> requestPermission() async => false;
  @override
  Future<List<PrinterDevice>> pairedDevices() async =>
      throw const PrinterException(PrinterErrorKind.unsupported);
  @override
  Future<void> printBytes(String address, Uint8List bytes) async =>
      throw const PrinterException(PrinterErrorKind.unsupported);
}

class MethodChannelReceiptPrinter implements ReceiptPrinter {
  static const MethodChannel _channel = MethodChannel('noda/receipt_printer');
  const MethodChannelReceiptPrinter();

  @override
  bool get isSupported => true;

  static PrinterException _map(Object e) {
    if (e is PrinterException) return e;
    if (e is MissingPluginException) {
      return const PrinterException(PrinterErrorKind.unsupported);
    }
    if (e is PlatformException) {
      return switch (e.code) {
        'no_bluetooth' => const PrinterException(PrinterErrorKind.noBluetooth),
        'bluetooth_off' => const PrinterException(PrinterErrorKind.bluetoothOff),
        'permission_denied' =>
          const PrinterException(PrinterErrorKind.permissionDenied),
        'not_paired' => const PrinterException(PrinterErrorKind.notPaired),
        'printer_unavailable' =>
          PrinterException(PrinterErrorKind.printerUnavailable, e.message),
        _ => PrinterException(PrinterErrorKind.unknown, e.message ?? e.code),
      };
    }
    return PrinterException(PrinterErrorKind.unknown, e.toString());
  }

  @override
  Future<bool> requestPermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestPermissions') ?? false;
    } catch (e) {
      throw _map(e);
    }
  }

  Future<void> _ensurePermission() async {
    if (!await requestPermission()) {
      throw const PrinterException(PrinterErrorKind.permissionDenied);
    }
  }

  @override
  Future<List<PrinterDevice>> pairedDevices() async {
    await _ensurePermission();
    try {
      final raw = await _channel.invokeListMethod<Map>('pairedDevices') ?? [];
      return [
        for (final m in raw)
          PrinterDevice(
            (m['name'] ?? '').toString(),
            (m['address'] ?? '').toString(),
          ),
      ];
    } catch (e) {
      throw _map(e);
    }
  }

  @override
  Future<void> printBytes(String address, Uint8List bytes) async {
    await _ensurePermission();
    try {
      await _channel.invokeMethod('print', {'address': address, 'bytes': bytes});
    } catch (e) {
      throw _map(e);
    }
  }
}

// Test seam: null in production.
@visibleForTesting
ReceiptPrinter? receiptPrinterOverride;

ReceiptPrinter defaultReceiptPrinter() {
  final o = receiptPrinterOverride;
  if (o != null) return o;
  if (kIsWeb) return const UnsupportedReceiptPrinter();
  if (defaultTargetPlatform == TargetPlatform.android) {
    return const MethodChannelReceiptPrinter();
  }
  return const UnsupportedReceiptPrinter();
}
