/// Key/value persistence abstraction for identity caching.
///
/// The default implementation ([SharedPreferencesStorage]) is backed by
/// `shared_preferences`; [InMemoryStorage] is provided for tests and headless
/// use. When used for offline tracking, propagate write failures so the SDK
/// can return a storage error to the caller.
abstract interface class Besh24Storage {
  /// Reads the value stored under [key], or `null` if absent.
  Future<String?> read(String key);

  /// Writes [value] under [key].
  Future<void> write(String key, String value);

  /// Removes [key].
  Future<void> delete(String key);
}
