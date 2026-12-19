/// Files out of and into the app: Android's own share / save / print / choose
/// sheets on the phone, the browser's on web. No package, no storage permission.
library;

export 'files_io.dart' if (dart.library.js_interop) 'files_web.dart';

/// The largest PDF the import takes; the server has the same limit.
const kMaxImportPdfBytes = 5 * 1024 * 1024;
