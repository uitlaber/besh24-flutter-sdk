import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http_parser/http_parser.dart';

import '../../core/clock.dart';
import '../../core/logger.dart';
import '../../core/result.dart';
import '../../core/storage/besh24_storage.dart';
import 'besh24_remote_data_source.dart';

/// Owns the persisted FIFO for one site and API base. Storage operations are
/// serialized, while HTTP runs outside the storage lock so track can enqueue
/// even on a slow connection.
class OfflineEventQueue {
  /// Creates a queue using the SDK storage and HTTP data source.
  OfflineEventQueue({
    required Besh24RemoteDataSource remote,
    required Besh24Storage storage,
    required Clock clock,
    required Besh24Logger logger,
  })  : _remote = remote,
        _storage = storage,
        _clock = clock,
        _logger = logger,
        _key = 'event_queue.v1.${jsonEncode([
              remote.config.baseUrl,
              remote.config.siteKey,
            ])}';

  final Besh24RemoteDataSource _remote;
  final Besh24Storage _storage;
  final Clock _clock;
  final Besh24Logger _logger;
  final String _key;
  final Random _random = Random();
  Future<void> _storageTail = Future.value();
  Future<void>? _flush;
  Timer? _timer;
  bool _loaded = false;
  bool _disposed = false;
  final Set<String> _revoked = {};
  bool _enqueuedDuringFlush = false;
  List<_QueuedEvent> _events = [];
  _Backoff _backoff = const _Backoff();

  /// Saves the serialized events before reporting acceptance.
  Future<Result<void>> enqueue(
    List<Map<String, Object?>> bodies, {
    bool redirect = false,
  }) async {
    try {
      final added = [
        for (final body in bodies)
          _QueuedEvent(
            // Snapshot the payload, including nested maps, before any await.
            body: jsonDecode(jsonEncode(body)) as Map<String, Object?>,
            createdAt: redirect
                ? _clock.nowUtc()
                : DateTime.parse(body['ts'] as String),
            redirect: redirect,
          ),
      ];
      await _withStorage(() async {
        if (_disposed) throw StateError('event queue disposed');
        final next = [..._unexpired(), ...added];
        final excess = next.length - _remote.config.eventQueueLimit;
        if (excess > 0) next.removeRange(0, excess);
        await _save(next, _backoff);
      });
      if (_flush != null) _enqueuedDuringFlush = true;
      start();
      return const Ok(null);
    } on JsonUnsupportedObjectError catch (e) {
      return Err(SerializationError('event is not JSON encodable', cause: e));
    } catch (e) {
      return Err(StorageError('could not persist tracking event', cause: e));
    }
  }

  /// Drops every queued event stamped with [anonymousId] (events of a previous
  /// identity owner must never leave under the new identity).
  Future<void> discardForIdentity(String anonymousId) async {
    // Takes effect synchronously for any drain/enqueue that runs afterwards.
    _revoked.add(anonymousId);
    try {
      await _withStorage(() async {
        if (_disposed) return;
        final next = _events
            .where((e) => e.body['anonymous_id'] != anonymousId)
            .toList();
        if (next.length != _events.length) {
          await _save(next, next.isEmpty ? const _Backoff() : _backoff);
        }
      });
    } catch (e) {
      _logger.warn('Could not discard tracking events of previous identity', e);
    }
  }

  /// Starts background delivery, respecting both retry deadlines.
  void start() => unawaited(_runFlush(probe: false));

  /// Attempts delivery early while respecting the server deadline.
  Future<void> flush() => _runFlush(probe: true);

  Future<void> _runFlush({required bool probe}) {
    if (_disposed) return Future.value();
    return _flush ??= _drain(probe: probe).whenComplete(() {
      _flush = null;
      if (_enqueuedDuringFlush) {
        _enqueuedDuringFlush = false;
        start();
      }
    });
  }

  Future<void> _drain({required bool probe}) async {
    _timer?.cancel();
    try {
      while (!_disposed) {
        final event = await _withStorage(() async {
          final next = _unexpired();
          final excess = next.length - _remote.config.eventQueueLimit;
          if (excess > 0) next.removeRange(0, excess);
          if (next.length != _events.length) await _save(next, _backoff);
          if (next.isEmpty) return null;

          final now = _clock.nowUtc();
          final deadline = probe ? _backoff.serverUntil : _backoff.retryAt;
          if (deadline != null && deadline.isAfter(now)) {
            final expiry =
                next.first.createdAt.add(_remote.config.eventQueueTtl);
            final wake = deadline.isBefore(expiry) ? deadline : expiry;
            _schedule(wake.difference(now));
            return null;
          }
          return next.first;
        });
        if (event == null || _disposed) return;
        probe = false;

        final result = event.redirect
            ? await _remote.postSearchRedirect(event.body)
            : await _remote.postEvents([event.body]);
        final error = result.errorOrNull;
        final status = error is ApiError ? error.statusCode : 0;
        final retry = error is NetworkError ||
            status == 408 ||
            status == 429 ||
            (status >= 500 && status < 600);

        await _withStorage(() async {
          if (_disposed) return;
          if (retry) {
            final now = _clock.nowUtc();
            final attempt = min(_backoff.attempt + 1, 9);
            final baseMs = min(300000, 2000 * (1 << (attempt - 1)));
            final delay = Duration(
              milliseconds: min(
                300000,
                (baseMs * (0.75 + _random.nextDouble() / 2)).round(),
              ),
            );
            final serverUntil = _parseRetryAfter(
              error is ApiError ? error.retryAfter : null,
              now,
            );
            final retryAt = now.add(delay);
            await _save(
              _events,
              _Backoff(
                attempt: attempt,
                serverUntil: serverUntil,
                retryAt: serverUntil != null && serverUntil.isAfter(retryAt)
                    ? serverUntil
                    : retryAt,
              ),
            );
          } else {
            if (error != null) {
              _logger.warn('Discarded tracking event (HTTP $status)');
            }
            // The event may already have been evicted by a concurrent enqueue.
            await _save(
              _events.where((item) => item != event).toList(),
              const _Backoff(),
            );
          }
        });
      }
    } catch (e) {
      _logger.warn('Could not flush tracking queue', e);
      _schedule(const Duration(seconds: 2));
    }
  }

  List<_QueuedEvent> _unexpired() {
    final cutoff = _clock.nowUtc().subtract(_remote.config.eventQueueTtl);
    return _events
        .where(
          (event) =>
              event.createdAt.isAfter(cutoff) &&
              !_revoked.contains(event.body['anonymous_id']),
        )
        .toList();
  }

  Future<T> _withStorage<T>(Future<T> Function() operation) {
    final task = _storageTail.then((_) async {
      if (!_loaded) {
        final raw = await _storage.read(_key);
        if (raw != null) {
          try {
            final snapshot = jsonDecode(raw) as Map<String, Object?>;
            final events = (snapshot['events'] as List<Object?>)
                .cast<Map<String, Object?>>()
                .map(_QueuedEvent.fromJson)
                .toList();
            _backoff = _Backoff.fromJson(snapshot);
            _events = events;
          } on FormatException {
            _logger.warn('Ignoring invalid tracking queue data');
          } on TypeError {
            _logger.warn('Ignoring invalid tracking queue data');
          }
        }
        _loaded = true;
      }
      return operation();
    });
    _storageTail =
        task.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return task;
  }

  Future<void> _save(List<_QueuedEvent> events, _Backoff backoff) async {
    await _storage.write(
      _key,
      jsonEncode({
        'events': events.map((event) => event.toJson()).toList(growable: false),
        'attempt': backoff.attempt,
        'retry_at': backoff.retryAt?.toIso8601String(),
        'server_until': backoff.serverUntil?.toIso8601String(),
      }),
    );
    _events = events;
    _backoff = backoff;
  }

  void _schedule(Duration delay) {
    if (_disposed) return;
    _timer?.cancel();
    _timer = Timer(delay, start);
  }

  /// Stops retries and prevents further sends.
  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }

  static DateTime? _parseRetryAfter(String? raw, DateTime now) {
    if (raw == null) return null;
    final value = raw.trim();
    final seconds = int.tryParse(value);
    if (seconds != null && seconds >= 0) {
      final maxDate = DateTime.fromMillisecondsSinceEpoch(
        8640000000000000,
        isUtc: true,
      );
      return now.add(
        Duration(seconds: min(seconds, maxDate.difference(now).inSeconds)),
      );
    }

    try {
      return parseHttpDate(value);
    } on FormatException {
      return null;
    }
  }
}

class _QueuedEvent {
  const _QueuedEvent({
    required this.body,
    required this.createdAt,
    required this.redirect,
  });

  factory _QueuedEvent.fromJson(Map<String, Object?> json) => _QueuedEvent(
        body: json['body'] as Map<String, Object?>,
        createdAt: DateTime.parse(json['created_at'] as String),
        redirect: json['redirect'] as bool,
      );

  final Map<String, Object?> body;
  final DateTime createdAt;
  final bool redirect;

  Map<String, Object?> toJson() => {
        'body': body,
        'created_at': createdAt.toIso8601String(),
        'redirect': redirect,
      };
}

class _Backoff {
  const _Backoff({this.attempt = 0, this.retryAt, this.serverUntil});

  factory _Backoff.fromJson(Map<String, Object?> json) => _Backoff(
        attempt: json['attempt'] as int,
        retryAt: _time(json['retry_at'] as String?),
        serverUntil: _time(json['server_until'] as String?),
      );

  static DateTime? _time(String? value) =>
      value == null ? null : DateTime.parse(value);

  final int attempt;
  final DateTime? retryAt;
  final DateTime? serverUntil;
}
