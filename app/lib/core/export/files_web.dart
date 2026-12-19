/// The browser's side of `files.dart`: its print dialog (which also saves a PDF),
/// a download, and its file chooser.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'print_page.dart';
import 'report.dart';

/// The browser prints or downloads; it has no share / save sheets.
const bool kFilesAreInBrowser = true;

JSObject get _document => globalContext['document'] as JSObject;

JSObject _element(String tag) => _document.callMethod<JSObject>('createElement'.toJS, tag.toJS);

void _attach(JSObject element) => (_document['body'] as JSObject).callMethod('appendChild'.toJS, element);

Future<Uint8List> renderPdf(Report report) =>
    throw UnsupportedError('the browser makes the PDF in its own print dialog');

/// The page goes in a hidden frame, so no pop-up blocker is in the way.
Future<void> printReport(Report report) async {
  _document.callMethod<JSObject?>('getElementById'.toJS, 'bahi-print'.toJS)?.callMethod('remove'.toJS);
  final frame = _element('iframe');
  frame['id'] = 'bahi-print'.toJS;
  (frame['style'] as JSObject)['cssText'] = 'position:fixed;width:0;height:0;border:0'.toJS;
  final loaded = Completer<void>();
  frame['onload'] = (() {
    if (!loaded.isCompleted) loaded.complete();
  }).toJS;
  frame['srcdoc'] = printPage(report).toJS;
  _attach(frame);
  await loaded.future.timeout(const Duration(seconds: 10));
  final window = frame['contentWindow'] as JSObject;
  window.callMethod('focus'.toJS);
  window.callMethod('print'.toJS);
}

Future<void> shareFile(String name, String mime, Uint8List bytes) => saveFile(name, mime, bytes);

/// The browser's own download.
Future<bool> saveFile(String name, String mime, Uint8List bytes) async {
  final options = JSObject();
  options['type'] = mime.toJS;
  final parts = [bytes.toJS].toJS;
  final blob = (globalContext['Blob'] as JSFunction).callAsConstructor<JSObject>(parts, options);
  final urls = globalContext['URL'] as JSObject;
  final url = urls.callMethod<JSString>('createObjectURL'.toJS, blob);
  final link = _element('a');
  link['href'] = url;
  link['download'] = name.toJS;
  _attach(link);
  link.callMethod('click'.toJS);
  link.callMethod('remove'.toJS);
  Timer(const Duration(minutes: 1), () => urls.callMethod('revokeObjectURL'.toJS, url));
  return true;
}

Future<Uint8List?> pickPdf() {
  final chosen = Completer<Uint8List?>();
  final input = _element('input');
  input['type'] = 'file'.toJS;
  input['accept'] = 'application/pdf'.toJS;
  Future<void> read() async {
    try {
      final file = (input['files'] as JSObject).callMethod<JSObject?>('item'.toJS, 0.toJS);
      if (file == null) {
        chosen.complete(null);
        return;
      }
      final buffer = await file.callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS).toDart;
      chosen.complete(buffer.toDart.asUint8List());
    } catch (e) {
      if (!chosen.isCompleted) chosen.completeError(e);
    }
  }

  input['onchange'] = (() {
    read();
  }).toJS;
  input['oncancel'] = (() {
    if (!chosen.isCompleted) chosen.complete(null);
  }).toJS;
  input.callMethod('click'.toJS);
  return chosen.future;
}
