import 'dart:async';
import 'dart:convert';

import 'package:besh24_sdk/besh24_sdk.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

const _offline = Err<Besh24HttpResponse>(NetworkError('offline'));

Result<Besh24HttpResponse> _ok(String body, [int status = 200]) =>
    Ok(Besh24HttpResponse(statusCode: status, body: body));

/// Fake backend: identity + programmable rotate + switchable event delivery.
class _Http extends RecordingHttpClient {
  _Http() {
    responder = _handle;
  }

  /// Bodies returned by successive `/identity/rotate` calls.
  final List<Result<Besh24HttpResponse>> rotateResponses = [
    _ok('{"anonymous_id":"anon-2","session_id":"sess-2"}'),
    _ok('{"anonymous_id":"anon-3","session_id":"sess-3"}'),
    _ok('{"anonymous_id":"anon-4","session_id":"sess-4"}'),
  ];
  Completer<void>? rotateGate;
  bool eventsOnline = true;

  Result<Besh24HttpResponse> _handle(RecordedRequest req) =>
      switch (req.url.path) {
        '/api/v1/identity' =>
          _ok('{"anonymous_id":"anon-1","session_id":"sess-1"}'),
        '/api/v1/events' => eventsOnline ? _ok('{}', 202) : _offline,
        _ => _ok('{}'),
      };

  @override
  Future<Result<Besh24HttpResponse>> post(
    Uri url, {
    Map<String, String>? headers,
    String? body,
  }) async {
    if (url.path == '/api/v1/identity/rotate') {
      requests.add(
        RecordedRequest(method: 'POST', url: url, headers: headers, body: body),
      );
      await rotateGate?.future;
      return rotateResponses.removeAt(0);
    }
    return super.post(url, headers: headers, body: body);
  }

  List<String> get paths => [for (final r in requests) r.url.path];

  int get rotateCalls =>
      paths.where((p) => p.endsWith('/identity/rotate')).length;

  /// anonymous_id of every event delivered to `/events`.
  List<String> get deliveredEventIds => [
        for (final r in requests.where((r) => r.url.path == '/api/v1/events'))
          for (final e in (jsonDecode(r.body!) as Map)['events'] as List)
            (e as Map)['anonymous_id'] as String,
      ];

  Map<String, Object?> profileBody() => jsonDecode(
        requests.lastWhere((r) => r.url.path == '/api/v1/profile').body!,
      ) as Map<String, Object?>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Http http;
  late InMemoryStorage storage;

  Future<Besh24Client> create({bool queue = false}) async {
    http = _Http();
    storage = InMemoryStorage();
    final client = Besh24Client(
      httpClient: http,
      storage: storage,
      clock: FixedClock(DateTime.utc(2026, 12, 20, 12)),
      logger: CapturingLogger(),
    );
    addTearDown(client.dispose);
    await client.init(
      Besh24Config(
        baseUrl: 'https://x.test/api/v1',
        siteKey: 'bsk_test',
        offlineEventQueue: queue,
      ),
    );
    return client;
  }

  test('logout rotates identity and persists the new pair', () async {
    final client = await create();
    expect(client.identity?.anonymousId, 'anon-1');

    final result = await client.logout();

    expect(result.isOk, isTrue);
    expect(client.identity?.anonymousId, 'anon-2');
    expect(client.identity?.sessionId, 'sess-2');
    expect(await storage.read('anonymous_id'), 'anon-2');
    expect(await storage.read('session_id'), 'sess-2');
    expect((await client.ensureIdentity()).anonymousId, 'anon-2');

    await client.trackView('SKU-1');
    expect(http.deliveredEventIds, ['anon-2']);
  });

  test('logout forgets the user: later events carry no user_id', () async {
    final client = await create();
    await client.setProfile(const ProfileInput(userId: 'A'));
    await client.logout();
    await client.trackView('SKU-1');
    final body = jsonDecode(
      http.requests.lastWhere((r) => r.url.path == '/api/v1/events').body!,
    ) as Map;
    expect((body['events'] as List).single, isNot(contains('user_id')));
  });

  test('repeated logout without setProfile is a no-op', () async {
    final client = await create();
    expect((await client.logout()).isOk, isTrue);
    expect((await client.logout()).isOk, isTrue);
    expect(http.rotateCalls, 1);
    expect(client.identity?.anonymousId, 'anon-2');

    await client.setProfile(const ProfileInput(userId: 'A'));
    await client.logout();
    expect(http.rotateCalls, 2);
  });

  test('concurrent logout calls rotate once', () async {
    final client = await create();
    final results = await Future.wait([client.logout(), client.logout()]);
    expect(results.every((r) => r.isOk), isTrue);
    expect(http.rotateCalls, 1);
  });

  test('A→B rotates before /profile and profile goes to the new id', () async {
    final client = await create();
    await client.setProfile(const ProfileInput(userId: 'A'));
    expect(http.rotateCalls, 0, reason: 'first user id of a guest');

    await client.setProfile(const ProfileInput(userId: 'B'));

    final paths = http.paths;
    final rotateAt = paths.indexOf('/api/v1/identity/rotate');
    final profileCalls = [
      for (var i = 0; i < paths.length; i++)
        if (paths[i] == '/api/v1/profile') i,
    ];
    expect(profileCalls, hasLength(2));
    expect(rotateAt, greaterThan(profileCalls.first));
    expect(rotateAt, lessThan(profileCalls.last));
    expect(http.profileBody()['anonymous_id'], 'anon-2');
    expect(http.profileBody()['user_id'], 'B');
    expect(await storage.read('anonymous_id'), 'anon-2');
  });

  test('A→A does not rotate', () async {
    final client = await create();
    await client.setProfile(const ProfileInput(userId: 'A'));
    await client.setProfile(const ProfileInput(userId: 'A', cityId: '2'));
    await client.setProfile(const ProfileInput(cityId: '3'));
    expect(http.rotateCalls, 0);
    expect(client.identity?.anonymousId, 'anon-1');
  });

  test('rotate error: Err, old id not passed off, tracking quarantined',
      () async {
    final client = await create();
    http.rotateResponses.insert(0, _offline);

    final result = await client.logout();

    expect(result.isErr, isTrue);
    expect(await storage.read('anonymous_id'), 'anon-1');
    await client.trackView('SKU-1');
    expect(http.deliveredEventIds, isEmpty);
    expect((await client.trackView('SKU-1')).isErr, isTrue);

    // Quarantine is lifted by the next logout.
    expect((await client.logout()).isOk, isTrue);
    expect(http.rotateCalls, 2);
    await client.trackView('SKU-1');
    expect(http.deliveredEventIds, ['anon-2']);
  });

  test('rotate error on A→B: profile is not sent; retry by setProfile',
      () async {
    final client = await create();
    await client.setProfile(const ProfileInput(userId: 'A'));
    http.rotateResponses.insert(0, _offline);

    final failed = await client.setProfile(const ProfileInput(userId: 'B'));
    expect(failed.isErr, isTrue);
    expect(
      http.paths.where((p) => p == '/api/v1/profile'),
      hasLength(1),
      reason: 'B profile must not land on A anonymous id',
    );
    expect(
      (await client.setProfile(const ProfileInput(cityId: '2'))).isErr,
      isTrue,
    );

    final ok = await client.setProfile(const ProfileInput(userId: 'B'));
    expect(ok.isOk, isTrue);
    expect(http.profileBody()['anonymous_id'], 'anon-2');
  });

  test('bot response {} is an error, identity unchanged', () async {
    final client = await create();
    http.rotateResponses.insert(0, _ok('{}'));
    final result = await client.logout();
    expect(result.isErr, isTrue);
    expect(client.identity?.anonymousId, 'anon-1');
    expect(await storage.read('anonymous_id'), 'anon-1');
  });

  test('server returning the same ids is an error', () async {
    final client = await create();
    http.rotateResponses
        .insert(0, _ok('{"anonymous_id":"anon-1","session_id":"sess-9"}'));
    expect((await client.logout()).isErr, isTrue);
    expect(client.identity?.anonymousId, 'anon-1');
  });

  test('requests issued during rotation wait for the new identity', () async {
    final client = await create();
    http.rotateGate = Completer<void>();
    final logout = client.logout();
    await Future<void>.delayed(Duration.zero);
    final tracked = client.trackView('SKU-1');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(http.deliveredEventIds, isEmpty);

    http.rotateGate!.complete();
    await logout;
    await tracked;
    expect(http.deliveredEventIds, ['anon-2']);
  });

  test('queued events of the previous owner are dropped, not re-sent',
      () async {
    final client = await create(queue: true);
    http.eventsOnline = false;
    await client.trackView('OLD-1');
    await client.trackView('OLD-2');

    expect((await client.logout()).isOk, isTrue);
    http.eventsOnline = true;
    await client.trackView('NEW-1');
    await client.flush();

    final delivered = http.deliveredEventIds;
    expect(delivered.where((id) => id == 'anon-2'), isNotEmpty);
    final oldCount = delivered.where((id) => id == 'anon-1').length;
    expect(oldCount, lessThanOrEqualTo(2), reason: 'only offline attempts');
    // After rotation nothing is delivered under the old id.
    final afterRotate = http.requests
        .skipWhile((r) => !r.url.path.endsWith('/identity/rotate'))
        .where((r) => r.url.path == '/api/v1/events')
        .map((r) => r.body!)
        .toList();
    expect(afterRotate, isNotEmpty);
    expect(afterRotate.any((b) => b.contains('"anon-1"')), isFalse);
    expect(afterRotate.any((b) => b.contains('OLD-')), isFalse);
  });
}
