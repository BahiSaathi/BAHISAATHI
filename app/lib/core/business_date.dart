/// `business_date`, computed on the device — never by the server, per
/// CLAUDE.md: "`business_date` is computed on the device in `Asia/Kolkata`
/// and never rewritten by the server."
library;

/// Today's date (or, for a timestamp other than "now", that timestamp's
/// date) as the device clock would read it in `Asia/Kolkata`, formatted
/// `YYYY-MM-DD`.
///
/// India has a single, DST-free UTC+05:30 offset with no scheduled change,
/// so adding a fixed offset to UTC is exact here — not an approximation
/// that would need a full timezone database (which this app does not
/// depend on and was told not to add a package for).
String businessDateInIst(DateTime at) {
  final ist = at.toUtc().add(const Duration(hours: 5, minutes: 30));
  return '${ist.year.toString().padLeft(4, '0')}-'
      '${ist.month.toString().padLeft(2, '0')}-'
      '${ist.day.toString().padLeft(2, '0')}';
}

/// [businessDateInIst] for right now.
String businessDateNowIst() => businessDateInIst(DateTime.now());
