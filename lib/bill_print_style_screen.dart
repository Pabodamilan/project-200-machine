// "Bill print style": the central print style of the Loading Bill
// (settings/loadingBillPrint, see bill_print_style.dart). Admin / owner and
// management only. Live preview with the printer's own bill lines, the
// style controls (moved here from the phone's Printer setup), Save (with
// confirm; settingsVersion + 1), Reset to defaults. Works on web (preview
// only); on Android also Test print / Calibration / Sample bill with the
// values on screen (saved or not) on this phone's printer.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'bill_print_style.dart';
import 'loading_bill.dart';
import 'receipt_printer.dart';

class BillPrintStyleScreen extends StatefulWidget {
  // Test seams; production passes none.
  final FirebaseFirestore? firestoreOverride;
  final String? currentUidOverride;
  final bool? isWebOverride;
  final ReceiptPrinter? printerOverride;
  // The phone's saved settings (printer; and the old local style for the
  // one-time "use this phone's settings" offer).
  final Future<PrinterSettings> Function()? deviceSettingsLoader;
  final Future<bool> Function()? hasLocalStyleOverride;
  const BillPrintStyleScreen({
    super.key,
    this.firestoreOverride,
    this.currentUidOverride,
    this.isWebOverride,
    this.printerOverride,
    this.deviceSettingsLoader,
    this.hasLocalStyleOverride,
  });

  @override
  State<BillPrintStyleScreen> createState() => _BillPrintStyleScreenState();
}

class _BillPrintStyleScreenState extends State<BillPrintStyleScreen> {
  FirebaseFirestore get _db => widget.firestoreOverride ?? FirebaseFirestore.instance;
  String? get _uid => widget.currentUidOverride ?? FirebaseAuth.instance.currentUser?.uid;
  late final ReceiptPrinter _printer = widget.printerOverride ?? defaultReceiptPrinter();
  bool get _bt => !(widget.isWebOverride ?? kIsWeb) && _printer.isSupported;
  late final BillPrintStyleService _service = BillPrintStyleService(_db);

  bool _loading = true;
  bool _allowed = false;
  String _myName = '';
  PrinterSettings _device = const PrinterSettings();
  BillPrintStyle? _central;
  bool _offerLocal = false;
  // The values on screen (saved or not), with this phone's printer.
  PrinterSettings? _s;
  bool _busy = false;
  String? _error;
  String? _info;
  final _aName = TextEditingController();
  final _aPhone = TextEditingController();
  final _bName = TextEditingController();
  final _bPhone = TextEditingController();

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    for (final c in [_aName, _aPhone, _bName, _bPhone]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<PrinterSettings> _loadDevice() async {
    try {
      return await (widget.deviceSettingsLoader ?? PrinterSettings.load)();
    } catch (_) {
      return const PrinterSettings();
    }
  }

  Future<void> _init() async {
    try {
      final me = _uid == null ? null : (await _db.collection('users').doc(_uid).get()).data();
      _allowed = canEditBillPrintStyle(me?['role'] as String?);
      _myName = (me?['name'] ?? '').toString();
      if (_allowed) {
        _device = await _loadDevice();
        final central = await _service.load(device: _device);
        var local = false;
        if (!central.exists && !central.fromCache) {
          try {
            local = await (widget.hasLocalStyleOverride ?? PrinterSettings.hasLocalStyle)();
          } catch (_) {}
        }
        _offerLocal = local;
        _setEditor(central.settings);
        _central = central;
      }
    } catch (e) {
      _error = 'Could not load: $e';
    }
    if (mounted) setState(() => _loading = false);
  }

  void _setEditor(PrinterSettings s) {
    _s = s.copyWith(printerAddress: _device.printerAddress, printerName: _device.printerName);
    _aName.text = s.companyAName;
    _aPhone.text = s.companyAPhone;
    _bName.text = s.companyBName;
    _bPhone.text = s.companyBPhone;
  }

  PrinterSettings get _current => _s!.copyWith(
    companyAName: _aName.text.trim(),
    companyAPhone: _aPhone.text.trim(),
    companyBName: _bName.text.trim(),
    companyBPhone: _bPhone.text.trim(),
  );

  String? get _profileError {
    for (final (what, name, phone) in [('(a)', _aName, _aPhone), ('(b)', _bName, _bPhone)]) {
      final e = validateCompanyName(name.text) ?? validateCompanyPhone(phone.text);
      if (e != null) return 'Company $what: $e';
    }
    return null;
  }

  bool get _dirty => _central != null && !samePrintStyle(_current, _central!.settings);

  Future<bool> _confirm(String title, String text, String ok) async =>
      await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: Text(text),
          actions: [
            TextButton(
              key: const ValueKey('style-confirm-cancel'),
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const ValueKey('style-confirm-ok'),
              onPressed: () => Navigator.pop(c, true),
              child: Text(ok),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _run(Future<String?> Function() job) async {
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      final ok = await job();
      if (mounted && ok != null) setState(() => _info = ok);
    } on PrinterException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String> _store(PrinterSettings s) async {
    final v = await _service.save(s, uid: _uid ?? '', name: _myName);
    final central = await _service.load(device: _device);
    if (mounted) {
      setState(() {
        _central = central;
        _offerLocal = false;
        _setEditor(central.settings);
      });
    }
    return 'Saved. Version $v: every phone prints the next bills with this style.';
  }

  Future<void> _save() async {
    final err = _profileError;
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    if (!await _confirm(
      'Save the bill print style?',
      'All supervisors\' phones print the next bills with these settings.',
      'Save',
    )) {
      return;
    }
    await _run(() => _store(_current));
  }

  Future<void> _useLocal() async {
    if (!await _confirm(
      'Use this phone\'s settings?',
      'The print settings saved on this phone become the central settings for every phone.',
      'Use them',
    )) {
      return;
    }
    await _run(() async => _store(await _loadDevice()));
  }

  Future<void> _reset() async {
    if (!await _confirm(
      'Reset to defaults?',
      'The defaults are loaded here. Nothing is saved until you tap Save.',
      'Reset',
    )) {
      return;
    }
    setState(() {
      _setEditor(defaultPrintStyle(_device));
      _error = null;
      _info = 'Defaults loaded. Not saved yet.';
    });
  }

  // Android: the values on screen (saved or not) on this phone's printer.
  Future<void> _send(Uint8List Function(PrinterSettings) build, String ok) => _run(() async {
    final err = _profileError;
    if (err != null) throw err;
    final address = _device.printerAddress;
    if (address == null) throw const PrinterException(PrinterErrorKind.noPrinterChosen);
    await _printer.printBytes(address, build(_current));
    return ok;
  });

  Future<void> _choosePrinter() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PrinterSetupScreen(
          printerOverride: widget.printerOverride,
          isWebOverride: widget.isWebOverride,
          settingsLoader: widget.deviceSettingsLoader,
          firestoreOverride: widget.firestoreOverride,
        ),
      ),
    );
    final d = await _loadDevice();
    if (!mounted) return;
    setState(() {
      _device = d;
      _s = _s?.copyWith(printerAddress: d.printerAddress, printerName: d.printerName);
    });
  }

  Widget _banner(String text, {required bool error, Key? key}) => Container(
    key: key,
    margin: const EdgeInsets.only(bottom: 8),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: error ? Colors.red.shade50 : Colors.green.shade50,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: error ? Colors.red.shade200 : Colors.green.shade200),
    ),
    child: Text(text),
  );

  @override
  Widget build(BuildContext context) {
    final central = _central;
    return Scaffold(
      appBar: AppBar(title: const Text('Bill print style')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : !_allowed
          ? const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Only admin, owner and management can change the bill print style.',
                key: ValueKey('style-no-access'),
              ),
            )
          : _s == null
          ? Padding(padding: const EdgeInsets.all(24), child: Text(_error ?? 'Could not load.'))
          : Builder(
              builder: (context) {
                final s = _s!;
                return SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 560),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_error != null) _banner(_error!, error: true, key: const ValueKey('style-error')),
                          if (_info != null) _banner(_info!, error: false, key: const ValueKey('style-info')),
                          Text(
                            central == null || !central.exists
                                ? 'Not saved yet: every phone prints with the default style.'
                                : 'Version ${central.version}'
                                      '${central.updatedByName.isEmpty ? '' : ' · saved by ${central.updatedByName}'}'
                                      '${central.updatedAt == null ? '' : ' · ${formatBillDateTime(central.updatedAt!)}'}'
                                      '${central.fromCache ? ' (offline copy)' : ''}',
                            key: const ValueKey('style-version'),
                          ),
                          if (_offerLocal) ...[
                            const SizedBox(height: 8),
                            Card(
                              key: const ValueKey('style-offer-local'),
                              color: Colors.blue.shade50,
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'This phone has its own print settings from before. '
                                      'Use them as the central settings for every phone?',
                                    ),
                                    const SizedBox(height: 8),
                                    OutlinedButton(
                                      key: const ValueKey('style-use-local'),
                                      onPressed: _busy ? null : _useLocal,
                                      child: const Text("Use this phone's current settings as the central settings"),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                          const Divider(height: 28),
                          Row(
                            children: [
                              const Expanded(child: Text('Characters per line')),
                              DropdownButton<int>(
                                key: const ValueKey('printer-cpl'),
                                value: s.charsPerLine,
                                items: [
                                  for (var n = kMinCharsPerLine; n <= kMaxCharsPerLine; n++)
                                    DropdownMenuItem(value: n, child: Text('$n')),
                                ],
                                onChanged: (v) => setState(() => _s = s.copyWith(charsPerLine: v)),
                              ),
                            ],
                          ),
                          Row(
                            children: [
                              const Expanded(child: Text('Letter spacing')),
                              DropdownButton<int>(
                                key: const ValueKey('printer-spacing'),
                                value: s.letterSpacing,
                                items: const [
                                  DropdownMenuItem(value: 0, child: Text('0')),
                                  DropdownMenuItem(value: 1, child: Text('1')),
                                  DropdownMenuItem(value: 2, child: Text('2')),
                                ],
                                onChanged: (v) => setState(() => _s = s.copyWith(letterSpacing: v)),
                              ),
                            ],
                          ),
                          Builder(
                            builder: (context) {
                              final raw = suggestedCharsPerLine(s.letterSpacing);
                              final use = raw.clamp(kMinCharsPerLine, kMaxCharsPerLine);
                              return Wrap(
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: 8,
                                children: [
                                  Text(
                                    'Suggested characters per line: $use'
                                    '${raw != use ? ' ($raw measured, max $kMaxCharsPerLine)' : ''}',
                                    key: const ValueKey('printer-cpl-suggestion'),
                                    style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                                  ),
                                  if (use != s.charsPerLine)
                                    TextButton(
                                      key: const ValueKey('printer-cpl-use-suggestion'),
                                      onPressed: () => setState(() => _s = s.copyWith(charsPerLine: use)),
                                      child: const Text('Use suggestion'),
                                    ),
                                  if (s.frame != FrameStyle.none)
                                    Text(
                                      'Inside the frame: ${contentWidthFor(use, s.frame)} at $use per line'
                                      ' (now ${contentWidth(s)} at ${s.charsPerLine})',
                                      key: const ValueKey('printer-frame-inner'),
                                      style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                                    ),
                                ],
                              );
                            },
                          ),
                          Row(
                            children: [
                              const Expanded(child: Text('Frame')),
                              Flexible(
                                child: DropdownButton<FrameStyle>(
                                  key: const ValueKey('printer-frame'),
                                  isExpanded: true,
                                  value: s.frame,
                                  items: [
                                    for (final f in FrameStyle.values)
                                      DropdownMenuItem(
                                        value: f,
                                        child: Text(kFrameStyleLabels[f]!, overflow: TextOverflow.ellipsis),
                                      ),
                                  ],
                                  onChanged: (v) => setState(() => _s = s.copyWith(frame: v)),
                                ),
                              ),
                            ],
                          ),
                          if (s.frame != FrameStyle.none && contentWidth(s) < kMinFrameInnerWidth)
                            Text(
                              'Only ${contentWidth(s)} characters fit inside the frame '
                              '(less than $kMinFrameInnerWidth): long names wrap more. Use '
                              'a lower letter spacing with more characters per line, or the Simple frame.',
                              key: const ValueKey('printer-frame-narrow'),
                              style: TextStyle(color: Colors.orange.shade900, fontSize: 12),
                            ),
                          if (s.frame == FrameStyle.boxGbk)
                            Text(
                              'Experimental: uses the printer\'s Chinese (GBK) box characters. '
                              'If the Test print shows wrong symbols, use an ASCII frame.',
                              key: const ValueKey('printer-frame-gbk-note'),
                              style: TextStyle(color: Colors.orange.shade900, fontSize: 12),
                            ),
                          Row(
                            children: [
                              const Expanded(child: Text('Body font')),
                              DropdownButton<BodyFont>(
                                key: const ValueKey('printer-body-font'),
                                value: s.bodyFont,
                                items: [
                                  for (final f in BodyFont.values)
                                    DropdownMenuItem(value: f, child: Text(kBodyFontLabels[f]!)),
                                ],
                                onChanged: (v) => setState(() => _s = s.copyWith(bodyFont: v)),
                              ),
                            ],
                          ),
                          SwitchListTile(
                            key: const ValueKey('printer-double-strike'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Double strike'),
                            subtitle: const Text('Each dot printed twice: darker, slower.'),
                            value: s.doubleStrike,
                            onChanged: (v) => setState(() => _s = s.copyWith(doubleStrike: v)),
                          ),
                          SwitchListTile(
                            key: const ValueKey('printer-bold-body'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Bold body text'),
                            subtitle: const Text('All lines except the headings.'),
                            value: s.boldBody,
                            onChanged: (v) => setState(() => _s = s.copyWith(boldBody: v)),
                          ),
                          Row(
                            children: [
                              const Expanded(child: Text('Company name style')),
                              DropdownButton<CompanyNameStyle>(
                                key: const ValueKey('printer-company-style'),
                                value: s.companyStyle,
                                items: [
                                  for (final st in CompanyNameStyle.values)
                                    DropdownMenuItem(value: st, child: Text(kCompanyNameStyleLabels[st]!)),
                                ],
                                onChanged: (v) => setState(() => _s = s.copyWith(companyStyle: v)),
                              ),
                            ],
                          ),
                          Row(
                            children: [
                              const Expanded(child: Text('Company name letter spacing')),
                              DropdownButton<int>(
                                key: const ValueKey('printer-company-spacing'),
                                value: s.companyLetterSpacing,
                                items: [
                                  for (var n = kMinCompanyLetterSpacing; n <= kMaxCompanyLetterSpacing; n++)
                                    DropdownMenuItem(value: n, child: Text('$n')),
                                ],
                                onChanged: (v) => setState(() => _s = s.copyWith(companyLetterSpacing: v)),
                              ),
                            ],
                          ),
                          if (s.frame == FrameStyle.none &&
                              effectiveCompanySpacing(_current, '${_aName.text} ${_bName.text}') !=
                                  s.companyLetterSpacing)
                            Text(
                              'At this paper width the company name fits only with spacing '
                              '${effectiveCompanySpacing(_current, '${_aName.text} ${_bName.text}')}; '
                              'that is what prints.',
                              key: const ValueKey('printer-company-spacing-clamped'),
                              style: TextStyle(color: Colors.orange.shade900, fontSize: 12),
                            ),
                          SwitchListTile(
                            key: const ValueKey('printer-bold-headings'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Bold headings'),
                            subtitle: const Text('LOADING SITE:, UNLOADING SITE:, SUPERVISOR:, RECEIVED BY'),
                            value: s.boldHeadings,
                            onChanged: (v) => setState(() => _s = s.copyWith(boldHeadings: v)),
                          ),
                          const SizedBox(height: 12),
                          Text('Companies on the bill', style: Theme.of(context).textTheme.titleSmall),
                          for (final (key, what, name, phone) in [
                            ('a', '(a)', _aName, _aPhone),
                            ('b', '(b)', _bName, _bPhone),
                          ]) ...[
                            TextField(
                              key: ValueKey('printer-company-$key-name'),
                              controller: name,
                              textCapitalization: TextCapitalization.characters,
                              decoration: InputDecoration(
                                labelText: 'Company $what name',
                                errorText: validateCompanyName(name.text),
                              ),
                              onChanged: (_) => setState(() {}),
                            ),
                            TextField(
                              key: ValueKey('printer-company-$key-phone'),
                              controller: phone,
                              keyboardType: TextInputType.phone,
                              decoration: InputDecoration(
                                labelText: 'Company $what phone (TEL line; empty = none)',
                                errorText: validateCompanyPhone(phone.text),
                              ),
                              onChanged: (_) => setState(() {}),
                            ),
                          ],
                          const SizedBox(height: 16),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              ElevatedButton(
                                key: const ValueKey('style-save'),
                                onPressed: _busy ? null : _save,
                                child: Text(_dirty ? 'Save *' : 'Save'),
                              ),
                              OutlinedButton(
                                key: const ValueKey('style-reset'),
                                onPressed: _busy ? null : _reset,
                                child: const Text('Reset to defaults'),
                              ),
                              if (_bt) ...[
                                OutlinedButton(
                                  key: const ValueKey('printer-test'),
                                  onPressed: _busy
                                      ? null
                                      : () => _send(
                                          (x) => buildTestPrintBytes(
                                            x,
                                            company: BillCompanyChoice.profile(x, CompanyOption.a),
                                          ),
                                          'Test print sent.',
                                        ),
                                  child: const Text('Test print'),
                                ),
                                OutlinedButton(
                                  key: const ValueKey('printer-calibration'),
                                  onPressed: _busy ? null : () => _send(buildCalibrationBytes, 'Calibration sent.'),
                                  child: const Text('Calibration print'),
                                ),
                                OutlinedButton(
                                  key: const ValueKey('style-sample-print'),
                                  onPressed: _busy
                                      ? null
                                      : () => _send(
                                          (x) => buildBillBytes(
                                            sampleBill(BillCompanyChoice.profile(x, CompanyOption.a)),
                                            x,
                                          ),
                                          'Sample bill sent.',
                                        ),
                                  child: const Text('Sample bill (frame test)'),
                                ),
                                TextButton(
                                  key: const ValueKey('style-choose-printer'),
                                  onPressed: _busy ? null : _choosePrinter,
                                  child: Text(
                                    _device.printerAddress == null
                                        ? 'Choose printer'
                                        : 'Printer: ${(_device.printerName ?? '').isEmpty ? _device.printerAddress : _device.printerName}',
                                  ),
                                ),
                              ],
                            ],
                          ),
                          if (!_bt)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text(
                                'Printing is in the Android app; the preview shows the bill as it will print.',
                                key: const ValueKey('style-preview-only'),
                                style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                              ),
                            ),
                          if (_busy) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
                          const SizedBox(height: 12),
                          Text('Preview', style: Theme.of(context).textTheme.titleMedium),
                          const SizedBox(height: 8),
                          BillPreview(
                            key: const ValueKey('style-preview'),
                            lines: billPrintLines(
                              sampleBill(BillCompanyChoice.profile(_current, CompanyOption.a)),
                              _current,
                            ),
                          ),
                          const SizedBox(height: 16),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }
}
