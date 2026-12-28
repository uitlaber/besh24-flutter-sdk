import 'dart:convert';

import 'package:besh24_sdk/besh24_sdk.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';

const _baseUrl = 'https://sdk.test/api/v1';

/// Fake backend with switchable event delivery.
class _Http extends RecordingHttpClient {
  _Http({this.online = true}) {
    responder = (req) {
      if (req.url.path == '/api/v1/identity') {
        return const Ok(
          Besh24HttpResponse(
            statusCode: 200,
            body: '{"anonymous_id":"anon","session_id":"session"}',
          ),
        );
      }
      return online
          ? const Ok(Besh24HttpResponse(statusCode: 202, body: '{}'))
          : const Err(NetworkError('offline'));
    };
  }

  final bool online;

  /// Events of every `POST /events` request, in order.
  List<Map<String, Object?>> get events => [
        for (final r in requests.where((r) => r.url.path == '/api/v1/events'))
          ...((jsonDecode(r.body!) as Map)['events'] as List)
              .cast<Map<String, Object?>>(),
      ];
}

Besh24Config _config({
  String? appVersion,
  String? appBuild,
  String? platform,
  bool queue = true,
}) =>
    Besh24Config(
      baseUrl: _baseUrl,
      siteKey: 'test',
      appVersion: appVersion,
      appBuild: appBuild,
      platform: platform,
      offlineEventQueue: queue,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  /// Default storage is `shared_preferences`, so a second client created by
  /// this helper behaves like the app after a restart.
  Future<Besh24Client> start(_Http http, Besh24Config config) async {
    final client = Besh24Client(httpClient: http, logger: CapturingLogger());
    addTearDown(client.dispose);
    await client.init(config);
    return client;
  }

  group('config', () {
    test('detects ios and android, nothing elsewhere', () {
      for (final (target, expected) in const [
        (TargetPlatform.iOS, 'ios'),
        (TargetPlatform.android, 'android'),
        (TargetPlatform.macOS, null),
        (TargetPlatform.windows, null),
        (TargetPlatform.linux, null),
        (TargetPlatform.fuchsia, null),
      ]) {
        debugDefaultTargetPlatformOverride = target;
        expect(_config().platform, kIsWeb ? null : expected, reason: '$target');
      }
    });

    test('an explicit platform wins and is lower-cased', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(_config(platform: ' iOS ').platform, 'ios');
    });

    test('trims; drops blank values and values longer than 32', () {
      final max = 'x' * 32;
      expect(_config(appVersion: ' $max ').appVersion, max);
      expect(_config(appBuild: max).appBuild, max);
      for (final bad in ['', '   ', 'x' * 33]) {
        final config = _config(appVersion: bad, appBuild: bad, platform: bad);
        expect(config.appVersion, isNull);
        expect(config.appBuild, isNull);
        expect(config.platform, isNull);
      }
    });
  });

  group('events', () {
    test('carry app_version, app_build and platform next to source', () async {
      for (final queue in [true, false]) {
        final http = _Http();
        final client = await start(
          http,
          _config(
            appVersion: '2.4.1',
            appBuild: '317',
            platform: 'ios',
            queue: queue,
          ),
        );
        await client.trackView('item');
        await client.flush();

        final event = http.events.single;
        expect(event['source'], 'app');
        expect(event['app_version'], '2.4.1');
        expect(event['app_build'], '317');
        expect(event['platform'], 'ios');
      }
    });

    test('invalid values are omitted and the event is still sent', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final http = _Http();
      final client = await start(
        http,
        _config(appVersion: 'x' * 33, appBuild: ' '),
      );
      await client.trackView('item');
      await client.flush();

      final event = http.events.single;
      expect(event.keys, isNot(contains('app_version')));
      expect(event.keys, isNot(contains('app_build')));
      expect(event.keys, isNot(contains('platform')));
    });

    test('an event queued before an app update keeps the old version',
        () async {
      final before = _Http(online: false);
      final old = await start(
        before,
        _config(appVersion: '1.0.0', appBuild: '10', platform: 'android'),
      );
      await old.trackView('item');
      await old.flush();
      old.dispose();

      final after = _Http();
      final updated = await start(
        after,
        _config(appVersion: '2.0.0', appBuild: '20', platform: 'android'),
      );
      await updated.flush();

      expect(after.events.single['app_version'], '1.0.0');
      expect(after.events.single['app_build'], '10');
    });

    test('an event queued by 0.16.0 is delivered unchanged', () async {
      final ts = DateTime.now().toUtc().toIso8601String();
      final body = <String, Object?>{
        'event_id': '00000000-0000-4000-8000-000000000001',
        'type': 'view',
        'anonymous_id': 'anon',
        'session_id': 'session',
        'ts': ts,
        'source': 'app',
        'city_id': '1',
        'payload': {'item_id': 'item', 'available': true},
      };
      final storage = InMemoryStorage();
      await storage.write(
        'event_queue.v1.${jsonEncode([_baseUrl, 'test'])}',
        jsonEncode({
          'events': [
            {'body': body, 'created_at': ts, 'redirect': false},
          ],
          'attempt': 0,
          'retry_at': null,
          'server_until': null,
        }),
      );

      final http = _Http();
      final logger = CapturingLogger();
      final client = Besh24Client(
        httpClient: http,
        storage: storage,
        logger: logger,
      );
      addTearDown(client.dispose);
      await client.init(_config(appVersion: '2.0.0', platform: 'ios'));
      await client.flush();

      expect(http.events, [body]);
      expect(logger.messages, isEmpty);
    });
  });
}
