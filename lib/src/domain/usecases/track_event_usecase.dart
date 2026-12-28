import '../../core/clock.dart';
import '../../core/result.dart';
import '../../core/uuid_gen.dart';
import '../entities/identity.dart';
import '../entities/track_event.dart';
import '../repositories/tracking_repository.dart';

/// Builds a single tracking event from the current identity and sends it as a
/// batch of one — mirroring the shim's `doTrack` → `POST /events {events:[ev]}`.
///
/// The `event_id` (UUID v4), `ts` (UTC), identity ids and [source] are stamped
/// here; the caller supplies only the event [type] and its typed [payload].
class TrackEventUsecase {
  /// Creates the use-case.
  TrackEventUsecase({
    required TrackingRepository repository,
    required Clock clock,
    required UuidGenerator uuid,
    String? appVersion,
    String? appBuild,
    String? platform,
  })  : _appVersion = appVersion,
        _appBuild = appBuild,
        _platform = platform,
        _repository = repository,
        _clock = clock,
        _uuid = uuid;

  final TrackingRepository _repository;
  final Clock _clock;
  final UuidGenerator _uuid;
  final String? _appVersion;
  final String? _appBuild;
  final String? _platform;

  /// Tracks a single event.
  Future<Result<void>> call({
    required TrackEventType type,
    required Map<String, Object?> payload,
    required Identity identity,
    required String source,
    required String cityId,
    String? userId,
    DateTime? timestamp,
  }) {
    final event = TrackEvent(
      eventId: _uuid.v4(),
      type: type,
      anonymousId: identity.anonymousId,
      sessionId: identity.sessionId,
      ts: timestamp ?? _clock.nowUtc(),
      source: source,
      payload: payload,
      userId: userId,
      cityId: cityId,
      appVersion: _appVersion,
      appBuild: _appBuild,
      platform: _platform,
    );
    return _repository.track([event]);
  }
}
