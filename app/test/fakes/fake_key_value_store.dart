import 'package:bahisaathi/core/secure_storage.dart';

/// An in-memory [KeyValueStore] for tests. Stands in for the platform
/// channel `flutter_secure_storage` needs, which does not exist under
/// `flutter test` with no device attached. Confined to tests
/// (CLAUDE.md rule 10) — nothing in `lib/` constructs this.
class FakeKeyValueStore implements KeyValueStore {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async => _values[key] = value;

  @override
  Future<void> delete(String key) async => _values.remove(key);

  @override
  Future<void> deleteAll() async => _values.clear();

  /// Every key currently stored (tests assert what survives a sign-out).
  Set<String> get keys => _values.keys.toSet();
}
