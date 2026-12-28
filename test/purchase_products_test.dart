import 'dart:convert';

import 'package:besh24_sdk/besh24_sdk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';

/// `trackPurchase` must deliver every line item it was given.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  var online = true;
  late RecordingHttpClient http;

  RecordingHttpClient backend() => RecordingHttpClient(
        responder: (req) {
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
        },
      );

  Future<Besh24Client> start({bool queue = true}) async {
    http = backend();
    final client = Besh24Client(httpClient: http, logger: CapturingLogger());
    addTearDown(client.dispose);
    await client.init(
      Besh24Config(
        baseUrl: 'https://sdk.test/api/v1',
        siteKey: 'test',
        offlineEventQueue: queue,
      ),
    );
    return client;
  }

  Object? sentProducts() {
    final request =
        http.requests.lastWhere((r) => r.url.path == '/api/v1/events');
    final event = ((jsonDecode(request.body!) as Map)['events'] as List).single;
    return ((event as Map)['payload'] as Map)['products'];
  }

  List<PurchaseItem> items(int count) => [
        for (var i = 0; i < count; i++)
          PurchaseItem(id: 'sku-$i', price: 100.5 + i, amount: i + 1),
      ];

  List<Map<String, Object?>> wire(int count) =>
      [for (final item in items(count)) item.toJson()];

  setUp(() => online = true);

  for (final queue in [true, false]) {
    test('sends every position (offline queue: $queue)', () async {
      final client = await start(queue: queue);
      await client.trackPurchase(
        orderId: 'order',
        total: 1,
        products: items(120),
      );
      await client.flush();
      expect(sentProducts(), wire(120));
    });
  }

  test('keeps every position through the offline queue and a restart',
      () async {
    online = false;
    final first = await start();
    await first.trackPurchase(orderId: 'order', total: 1, products: items(120));
    await first.flush();
    first.dispose();

    online = true;
    final restarted = await start();
    await restarted.flush();
    expect(sentProducts(), wire(120));
  });

  test('copies the list during the call: clearing the cart right after is safe',
      () async {
    final client = await start();
    final cart = items(3);
    final tracked = client.trackPurchase(
      orderId: 'order',
      total: 1,
      products: cart,
    );
    cart.clear(); // not awaited on purpose: the usual checkout code
    await tracked;
    await client.flush();
    expect(sentProducts(), wire(3));
  });

  test('a list that is already empty at call time is sent as empty', () async {
    final client = await start();
    final cart = items(3)..clear();
    await client.trackPurchase(orderId: 'order', total: 1, products: cart);
    await client.flush();
    expect(sentProducts(), isEmpty);
  });

  test('an unencodable price rejects the whole event, never strips positions',
      () async {
    final client = await start();
    final result = await client.trackPurchase(
      orderId: 'order',
      total: 1,
      products: const [
        PurchaseItem(id: 'ok', price: 1),
        PurchaseItem(id: 'bad', price: double.nan),
      ],
    );
    await client.flush();
    expect(result.errorOrNull, isA<SerializationError>());
    expect(http.requests.where((r) => r.url.path == '/api/v1/events'), isEmpty);
  });
}
