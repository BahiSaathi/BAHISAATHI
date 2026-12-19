import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../core/export/files.dart';
import '../core/export/report.dart';
import '../core/export/xlsx.dart';
import '../core/voice/voice_io.dart' show shareText;

/// The PDF and Excel buttons of a screen's header.
class ExportButtons extends StatelessWidget {
  const ExportButtons({super.key, required this.onPdf, required this.onExcel});

  final VoidCallback? onPdf;
  final VoidCallback? onExcel;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: 'PDF',
          icon: const Icon(Icons.picture_as_pdf_rounded),
          color: const Color(0xFFD93025),
          onPressed: onPdf,
        ),
        IconButton(
          tooltip: 'Excel',
          icon: const Icon(Icons.table_chart_rounded),
          color: const Color(0xFF1E7145),
          onPressed: onExcel,
        ),
      ],
    );
  }
}

void _say(ScaffoldMessengerState messenger, String text) => messenger
  ..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(text)));

/// What to do with the file: share it, save it on the phone, or (a PDF) print it.
/// In a browser there is only one thing to do with each, so nothing is asked.
///
/// Says "save ho gaya" only once the file is written, and nothing at all after
/// sharing: the app cannot know whether it was sent (D-021).
Future<void> exportReport(BuildContext context, Report report, {bool excel = false, String? text}) async {
  final messenger = ScaffoldMessenger.of(context);
  var action = excel ? 'save' : 'print';
  if (!kFilesAreInBrowser) {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheet) {
        Widget option(String value, IconData icon, String label) => ListTile(
              leading: Icon(icon),
              title: Text(label, style: const TextStyle(fontSize: 18)),
              onTap: () => Navigator.pop(sheet, value),
            );
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              option('share', Icons.share_outlined, excel ? 'Excel share karein' : 'PDF share karein'),
              if (text != null) option('text', Icons.chat_outlined, 'Message mein likh kar bhejein'),
              option('save', Icons.download_rounded, 'Phone mein save karein'),
              if (!excel) option('print', Icons.print_outlined, 'Print karein'),
            ],
          ),
        );
      },
    );
    if (chosen == null) return;
    action = chosen;
  }
  if (action == 'text') return shareText(text!);
  await _run(messenger, () async {
    if (action == 'print') return printReport(report);
    final Uint8List bytes = excel ? buildXlsx(report) : await renderPdf(report);
    final name = '${report.fileName}.${excel ? 'xlsx' : 'pdf'}';
    final mime = excel ? kXlsxMime : 'application/pdf';
    if (action == 'share') return shareFile(name, mime, bytes);
    if (await saveFile(name, mime, bytes) && !kFilesAreInBrowser) _say(messenger, 'Save ho gaya: $name');
  });
}

/// Straight to the print dialog, for a Print button.
Future<void> printReportNow(BuildContext context, Report report) =>
    _run(ScaffoldMessenger.of(context), () => printReport(report));

Future<void> _run(ScaffoldMessengerState messenger, Future<void> Function() work) async {
  try {
    await work();
  } catch (_) {
    if (messenger.mounted) _say(messenger, 'File nahi ban payi. Dobara koshish karein.');
  }
}
