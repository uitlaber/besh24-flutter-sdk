import 'dart:async';
import 'dart:convert';

import 'package:besh24_sdk/besh24_sdk.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';

const _offline = Err<Besh24HttpResponse>(NetworkError('offline'));
const _accepted = Ok(Besh24HttpResponse(statusCode: 202, body: '{}'));

class _QueueHttp extends RecordingHttpClient {
  _QueueHttp()
      : super(
          responder: (req) => switch (req.url.path) {
            '/api/v1/identity' => const Ok(
                Besh24HttpResponse(
                  statusCode: 200,
                  body: '{"anonymous_id":"anon","session_id":"session"}',
                ),
              ),
            '/api/v1/recommendations' => const Ok(
                Besh24HttpResponse(
                  statusCode: 200,
                  body: '{"items":[]}',
                ),
              ),
            _ => _offline,
          },
        );

  Result<Besh24HttpResponse> delivery = _offline;
  Completer<Result<Besh24HttpResponse>>? pending;
  final sent = <Map<String, Object?>>[];

  @override
  Future<Result<Besh24HttpResponse>> post(
    Uri url, {
    Map<String, String>? headers,
    String? body,
  }) async {
    if (url.path == '/api/v1/events' || url.path == '/api/v1/search/redirect') {
      final payload = jsonDecode(body!) as Map<String, Object?>;
      sent.add(
        url.path.endsWith('/events')
            ? (payload['events'] as List).single as Map<String, Object?>
            : payload,
      );
      return pending == null ? delivery : await pending!.future;
    }
    return super.post(url, headers: headers, body: body);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final began = DateTime.utc(2026, 12, 17, 12);
  late FixedClock clock;
  late _QueueHttp http;
  late CapturingLogger logger;
  late InMemoryStorage storage;

  setUp(() {
    clock = FixedClock(began);
    http = _QueueHttp();
    logger = CapturingLogger();
    storage = InMemoryStorage();
    SharedPreferences.setMockInitialValues({});
  });

  Future<Besh24Client> create({
    bool usePreferences = false,
    int limit = 500,
  }) async {
    final client = Besh24Client(
      clock: clock,
      httpClient: http,
      logger: logger,
      storage: usePreferences ? null : storage,
    );
    addTearDown(client.dispose);
    await client.init(
      Besh24Config(
        baseUrl: 'https://sdk.test/api/v1',
        siteKey: 'test',
        eventQueueLimit: limit,
      ),
    );
    return client;
  }

  test('offline acceptance and repeated flush preserve event_id and ts',
      () async {
    final client = await create();
    expect((await client.trackView('item')).isOk, isTrue);
    await client.flush();
    final original = http.sent.single;

    clock.now = began.add(const Duration(seconds: 3));
    http.delivery = _accepted;
    await client.flush();
    await client.flush();

    expect(http.sent, [original, original]);
    expect(original['event_id'], isNotEmpty);
    expect(original['ts'], began.toIso8601String());
  });

  test('shared preferences retain redirect and original event across restart',
      () async {
    final first = await create(usePreferences: true);
    expect(
      (await first.trackRecommendationClick(block: 'block', itemId: 'item'))
          .isOk,
      isTrue,
    );
    await first.flush();
    final original = http.sent.single;
    await first.trackSearchRedirect('phones', url: '/phones');
    first.dispose();

    final restoredHttp = http = _QueueHttp()..delivery = _accepted;
    final restored = await create(usePreferences: true);
    await restored.flush();

    expect(restoredHttp.sent, hasLength(2));
    expect(restoredHttp.sent.first, original);
    expect(restoredHttp.sent.last['q'], 'phones');
    expect(restoredHttp.sent.last['event_id'], isNot(original['event_id']));
  });

  test('TTL removes expired events before delivery', () async {
    final client = await create();
    await client.trackView('expired');
    await client.flush();
    http.sent.clear();
    http.delivery = _accepted;

    clock.now = began.add(const Duration(hours: 72));
    await client.flush();
    expect(http.sent, isEmpty);
  });

  test('capacity evicts oldest and drains surviving events in FIFO order',
      () async {
    final client = await create(limit: 2);
    await client.trackView('evicted');
    await client.flush();
    await client.trackView('first');
    await client.trackView('second');

    http.sent.clear();
    http.delivery = _accepted;
    clock.now = began.add(const Duration(seconds: 3));
    await client.flush();
    expect(
      http.sent.map((event) => (event['payload'] as Map)['item_id']),
      ['first', 'second'],
    );
  });

  test('permanent 4xx is dropped and logged, then FIFO continues', () async {
    final client = await create();
    http.delivery = const Ok(Besh24HttpResponse(statusCode: 400, body: '{}'));
    await client.trackView('rejected');
    await client.flush();
    http.delivery = _accepted;
    await client.trackView('next');
    await client.flush();
    expect(
      http.sent.map((event) => (event['payload'] as Map)['item_id']),
      ['rejected', 'next'],
    );
    expect(logger.messages, contains('Discarded tracking event (HTTP 400)'));
  });

  for (final header in ['30', 'Thu, 17 Dec 2026 12:00:30 GMT']) {
    test('429 respects Retry-After ($header), including after restart',
        () async {
      http.delivery = Ok(
        Besh24HttpResponse(
          statusCode: 429,
          body: '{}',
          headers: {'retry-after': header},
        ),
      );
      final first = await create();
      await first.trackView('limited');
      await first.flush();
      final original = http.sent.single;
      first.dispose();

      final restoredHttp = http = _QueueHttp()..delivery = _accepted;
      final restored = await create();
      clock.now = began.add(const Duration(seconds: 29));
      await restored.recommend('block');
      await restored.flush();
      expect(restoredHttp.sent, isEmpty);

      clock.now = began.add(const Duration(seconds: 30));
      await restored.flush();
      expect(restoredHttp.sent, [original]);
    });
  }

  test('a successful request probes an offline queue', () async {
    final client = await create();
    await client.trackView('item');
    await client.flush();
    http.delivery = _accepted;
    expect((await client.recommend('block')).isOk, isTrue);
    // Let the automatic drain finish without explicitly asking for a retry.
    await Future<void>.delayed(Duration.zero);
    expect(http.sent, hasLength(2));
  });

  testWidgets('408 retries on the timer with the same wire payload',
      (tester) async {
    http.delivery = const Ok(Besh24HttpResponse(statusCode: 408, body: '{}'));
    final client = await create();
    await client.trackView('item');
    await client.flush();
    final original = http.sent.single;

    http.delivery = _accepted;
    clock.now = began.add(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(http.sent, [original]);

    clock.now = began.add(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 2));
    expect(http.sent, [original, original]);
  });

  testWidgets('resuming the app probes immediately after loss', (tester) async {
    final client = await create();
    await client.trackView('item');
    await client.flush();
    http.delivery = _accepted;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(http.sent, hasLength(2));
  });

  test('concurrent flushes share one request while track can enqueue',
      () async {
    final client = await create();
    final response = http.pending = Completer<Result<Besh24HttpResponse>>();
    await client.trackView('first');

    final one = client.flush();
    final two = client.flush();
    await client.trackView('second');
    expect(http.sent, hasLength(1));
    http.pending = null;
    http.delivery = _accepted;
    response.complete(_accepted);
    await Future.wait([one, two]);
    expect(
      http.sent.map((event) => (event['payload'] as Map)['item_id']),
      ['first', 'second'],
    );
  });

  test('non-tracking requests retain their direct failure behavior', () async {
    final client = await create();
    expect((await client.search('phone')).isErr, isTrue);
    expect((await client.searchInstant('phone')).isErr, isTrue);
    await client.flush();
    expect(http.sent, isEmpty);
  });
}
