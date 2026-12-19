/// The phone's side of `files.dart`: see `FileActions.kt` and `ReportPdf.kt`.
/// Every call throws when Android could not do it; the caller says so.
library;

import 'package:flutter/services.dart';

import 'report.dart';

const _channel = MethodChannel('bahisaathi/files');

/// The phone has share and save sheets of its own.
const bool kFilesAreInBrowser = false;

Future<Uint8List> renderPdf(Report report) async =>
    (await _channel.invokeMethod<Uint8List>('pdf', report.toPrintable()))!;

/// Opens the share sheet. Whether anything was then sent is not known (D-021).
Future<void> shareFile(String name, String mime, Uint8List bytes) =>
    _channel.invokeMethod<bool>('share', {'name': name, 'mime': mime, 'bytes': bytes});

/// False when the user closed the dialog; true only once the file is written.
Future<bool> saveFile(String name, String mime, Uint8List bytes) async =>
    await _channel.invokeMethod<bool>('save', {'name': name, 'mime': mime, 'bytes': bytes}) ?? false;

/// Android's print dialog, which also lists any printer app the phone has.
Future<void> printReport(Report report) async => _channel
    .invokeMethod<bool>('print', {'name': '${report.fileName}.pdf', 'bytes': await renderPdf(report)});

/// Null when nothing was chosen.
Future<Uint8List?> pickPdf() => _channel.invokeMethod<Uint8List>('pickPdf');
