import 'dart:convert';

import 'package:besh24_sdk/besh24_sdk.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// Routes responses by path so the whole graph runs against a fake transport.
Result<Besh24HttpResponse> _route(
  RecordedRequest req, {
  Map<String, Result<Besh24HttpResponse>>? overrides,
}) {
  final path = req.url.path;
  final override = overrides?[path];
  if (override != null) return override;
  final body = switch (path) {
    '/api/v1/identity' => '{"anonymous_id":"srv-anon","session_id":"srv-sess"}',
    '/api/v1/recommendations' => '{"items":["1","2"],"request_id":"req-9"}',
    '/api/v1/recommendations/batch' => '{"request_id":"req-batch","blocks":'
        '{"popular":{"items":["1"]},"basket":{"items":["2","3"]}}}',
    '/api/v1/search' =>
      '{"items":[{"id":"1","name":"A","price":10}],"total":1,"page":1}',
    '/api/v1/search/instant' =>
      '{"search_query":"ph","search_query_original":"ph","products_total":1,"categories":[{"id":"c","name":"Phones","url":"/c","url_handle":"c","count":1}],"queries":[{"name":"phone","url":"/q","url_handle":"q","score":2}],"brands":[{"name":"A","url":"/a","url_handle":"a","count":1}],"products":[{"id":"1","name":"A","price":10,"image_url":"i"}]}',
    _ => '{}',
  };
  final status = switch (path) {
    '/api/v1/events' => 202,
    '/api/v1/subscriptions/restock' => 201,
    '/api/v1/push/tokens' when req.method == 'POST' => 201,
    _ => 200,
  };
  return Ok(Besh24HttpResponse(statusCode: status, body: body));
}

Future<(Besh24Client, RecordingHttpClient, CapturingLogger)> _client({
  String source = 'app',
  Map<String, Result<Besh24HttpResponse>>? overrides,
}) async {
  final http = RecordingHttpClient(
    responder: (req) => _route(req, overrides: overrides),
  );
  final logger = CapturingLogger();
  final client = Besh24Client(
    httpClient: http,
    storage: InMemoryStorage(),
    clock: FixedClock(DateTime.utc(2026, 7, 14, 12)),
    uuid: SequenceUuid(['evt-1', 'evt-2', 'evt-3', 'evt-4']),
    logger: logger,
  );
  await client.init(
    Besh24Config(
      baseUrl: 'https://x.test/api/v1',
      siteKey: 'bsk_test',
      source: source,
      offlineEventQueue: false,
    ),
  );
  return (client, http, logger);
}

Map<String, Object?> _lastPostBody(RecordingHttpClient http, String path) {
  final req = http.requests.lastWhere((r) => r.url.path == path);
  return jsonDecode(req.body!) as Map<String, Object?>;
}

void main() {
  test('init resolves and persists the server identity', () async {
    final (client, _, _) = await _client();
    expect(client.identity?.anonymousId, 'srv-anon');
    expect(client.identity?.sessionId, 'srv-sess');
  });

  test('calling before init throws StateError', () {
    expect(() => Besh24Client().trackView('x'), throwsStateError);
  });

  group('tracking', () {
    test('trackView sends a batch of one with identity, source and ISO ts',
        () async {
      final (client, http, _) = await _client();
      await client.trackView('SKU', available: false, cityId: '7');

      final body = _lastPostBody(http, '/api/v1/events');
      final events = body['events'] as List;
      expect(events.length, 1);
      final ev = events.single as Map<String, Object?>;
      expect(ev['type'], 'view');
      expect(ev['anonymous_id'], 'srv-anon');
      expect(ev['session_id'], 'srv-sess');
      expect(ev['source'], 'app');
      expect(ev['city_id'], '7');
      expect((ev['ts'] as String).endsWith('Z'), isTrue);
      expect(ev['payload'], {'item_id': 'SKU', 'available': false});
    });

    test('a custom source lands in the event body', () async {
      final (client, http, _) = await _client(source: 'testweb');
      await client.trackCart('SKU', amount: 2, price: 99);

      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['source'], 'testweb');
      expect(ev['payload'], {'item_id': 'SKU', 'amount': 2, 'price': 99});
    });

    test('trackPurchase serializes products', () async {
      final (client, http, _) = await _client();
      await client.trackPurchase(
        orderId: 'o-1',
        total: 300,
        products: const [
          PurchaseItem(id: 'a', price: 100, amount: 1),
          PurchaseItem(id: 'b', price: 200, amount: 1),
        ],
        phone: '+7700',
      );

      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      final payload = ev['payload'] as Map<String, Object?>;
      expect(payload['order_id'], 'o-1');
      expect(payload['total'], 300);
      expect((payload['products'] as List).length, 2);
      expect(payload['phone'], '+7700');
    });

    test('trackRecommendationClick sends block + item_id', () async {
      final (client, http, _) = await _client();
      final res = await client.trackRecommendationClick(
        block: '5c1a2b3c9f',
        itemId: '42',
        cityId: '7',
      );

      expect(res, isA<Ok<void>>());
      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['type'], 'recommendation_click');
      expect(ev['city_id'], '7');
      expect(ev['payload'], {'block': '5c1a2b3c9f', 'item_id': '42'});
    });

    test('trackRecommendationClick rejects empty block/item without a request',
        () async {
      final (client, http, _) = await _client();

      for (final args in const [
        ('', '42'),
        ('block', ''),
        ('   ', '42'),
        ('block', '   '),
      ]) {
        final res = await client.trackRecommendationClick(
          block: args.$1,
          itemId: args.$2,
        );
        expect((res as Err).error, isA<ValidationError>());
      }

      expect(
        http.requests.any((r) => r.url.path == '/api/v1/events'),
        isFalse,
      );
    });

    group('checkout events', () {
      Future<Map<String, Object?>> lastEvent(RecordingHttpClient http) async =>
          (_lastPostBody(http, '/api/v1/events')['events'] as List).single
              as Map<String, Object?>;

      Future<void> expectNoEvents(RecordingHttpClient http) async {
        expect(
          http.requests.any((r) => r.url.path == '/api/v1/events'),
          isFalse,
        );
      }

      test('checkout_start: valid payload', () async {
        final (client, http, _) = await _client();
        final res =
            await client.trackCheckoutStart(itemsCount: 3, cartTotal: 1990.5);
        expect(res, isA<Ok<void>>());
        final ev = await lastEvent(http);
        expect(ev['type'], 'checkout_start');
        expect(ev['payload'], {'items_count': 3, 'cart_total': 1990.5});
      });

      test('checkout_start: negative values dropped, empty payload sent',
          () async {
        final (client, http, _) = await _client();
        final res =
            await client.trackCheckoutStart(itemsCount: -1, cartTotal: -5);
        expect(res, isA<Ok<void>>());
        final ev = await lastEvent(http);
        expect(ev['type'], 'checkout_start');
        expect(ev['payload'], <String, Object?>{});
      });

      test('checkout_step: trims and caps step at 64, adds step_index',
          () async {
        final (client, http, _) = await _client();
        final res =
            await client.trackCheckoutStep('  ${'a' * 80}  ', stepIndex: 2);
        expect(res, isA<Ok<void>>());
        final ev = await lastEvent(http);
        expect(ev['type'], 'checkout_step');
        expect(ev['payload'], {'step': 'a' * 64, 'step_index': 2});
      });

      test('checkout_step: empty step rejected locally', () async {
        final (client, http, _) = await _client();
        for (final step in const ['', '   ']) {
          final res = await client.trackCheckoutStep(step);
          expect((res as Err).error, isA<ValidationError>());
        }
        await expectNoEvents(http);
      });

      test('checkout_error: slices fields by limits, drops blanks', () async {
        final (client, http, _) = await _client();
        final res = await client.trackCheckoutError(
          step: ' payment ',
          code: 'c' * 100,
          message: 'm' * 300,
        );
        expect(res, isA<Ok<void>>());
        final ev = await lastEvent(http);
        expect(ev['type'], 'checkout_error');
        expect(
          ev['payload'],
          {'step': 'payment', 'code': 'c' * 64, 'message': 'm' * 200},
        );
      });

      test('checkout_error: all-empty gives empty payload', () async {
        final (client, http, _) = await _client();
        await client.trackCheckoutError(step: ' ', code: '');
        final ev = await lastEvent(http);
        expect(ev['payload'], <String, Object?>{});
      });

      test('payment_error: slices fields by limits', () async {
        final (client, http, _) = await _client();
        final res = await client.trackPaymentError(
          orderId: ' ${'o' * 250}',
          method: ' card ',
          code: 'x' * 70,
        );
        expect(res, isA<Ok<void>>());
        final ev = await lastEvent(http);
        expect(ev['type'], 'payment_error');
        expect(
          ev['payload'],
          {'order_id': 'o' * 200, 'method': 'card', 'code': 'x' * 64},
        );
      });

      test('payment_error: all-empty gives empty payload', () async {
        final (client, http, _) = await _client();
        await client.trackPaymentError(orderId: '  ');
        final ev = await lastEvent(http);
        expect(ev['type'], 'payment_error');
        expect(ev['payload'], <String, Object?>{});
      });

      test('out_of_stock_on_add: valid payload with price', () async {
        final (client, http, _) = await _client();
        final res = await client.trackOutOfStockOnAdd(' SKU-1 ', price: 990);
        expect(res, isA<Ok<void>>());
        final ev = await lastEvent(http);
        expect(ev['type'], 'out_of_stock_on_add');
        expect(ev['payload'], {'item_id': 'SKU-1', 'price': 990});
      });

      test('out_of_stock_on_add: negative price dropped', () async {
        final (client, http, _) = await _client();
        await client.trackOutOfStockOnAdd('SKU-1', price: -1);
        final ev = await lastEvent(http);
        expect(ev['payload'], {'item_id': 'SKU-1'});
      });

      test('out_of_stock_on_add: empty item id rejected locally', () async {
        final (client, http, _) = await _client();
        for (final id in const ['', '  ']) {
          final res = await client.trackOutOfStockOnAdd(id);
          expect((res as Err).error, isA<ValidationError>());
        }
        await expectNoEvents(http);
      });

      group('category_filter', () {
        test('valid payload', () async {
          final (client, http, _) = await _client();
          final res = await client.trackCategoryFilter(
            ' 12 ',
            filters: {
              'brand': ['Apple', ' Samsung ', ''],
              ' ': ['x'],
              'empty': ['', ' '],
            },
            priceFrom: 100,
            priceTo: 500.5,
            sort: ' price_asc ',
          );
          expect(res, isA<Ok<void>>());
          final ev = await lastEvent(http);
          expect(ev['type'], 'category_filter');
          expect(ev['payload'], {
            'category_id': '12',
            'filters': {
              'brand': ['Apple', 'Samsung'],
            },
            'price_from': 100,
            'price_to': 500.5,
            'sort': 'price_asc',
          });
        });

        test('empty filters is a valid reset', () async {
          final (client, http, _) = await _client();
          final res = await client.trackCategoryFilter('12');
          expect(res, isA<Ok<void>>());
          final ev = await lastEvent(http);
          expect(ev['payload'], {'category_id': '12', 'filters': {}});
        });

        test('limits: 20 params and 20 values', () async {
          final (client, http, _) = await _client();
          await client.trackCategoryFilter(
            '12',
            filters: {
              for (var i = 0; i < 30; i++)
                'p$i': [for (var j = 0; j < 30; j++) 'v$j'],
            },
          );
          final f =
              ((await lastEvent(http))['payload'] as Map)['filters'] as Map;
          expect(f.length, 20);
          expect((f['p0'] as List).length, 20);
        });

        test('caps name/value/sort/category at 64', () async {
          final (client, http, _) = await _client();
          final long = 'a' * 100;
          await client.trackCategoryFilter(
            long,
            filters: {
              long: [long],
            },
            sort: long,
          );
          final p = (await lastEvent(http))['payload'] as Map;
          final short = 'a' * 64;
          expect(p['category_id'], short);
          expect(p['filters'], {
            short: [short],
          });
          expect(p['sort'], short);
        });

        test('reserved names dropped', () async {
          final (client, http, _) = await _client();
          await client.trackCategoryFilter(
            '12',
            filters: {
              '__proto__': ['x'],
              'constructor': ['x'],
              'prototype': ['x'],
              'ok': ['y'],
            },
          );
          final p = (await lastEvent(http))['payload'] as Map;
          expect(p['filters'], {
            'ok': ['y'],
          });
        });

        test('negative/non-finite prices and blank sort dropped', () async {
          final (client, http, _) = await _client();
          await client.trackCategoryFilter(
            '12',
            priceFrom: -1,
            priceTo: double.infinity,
            sort: '  ',
          );
          final p = (await lastEvent(http))['payload'] as Map;
          expect(p, {'category_id': '12', 'filters': {}});
        });

        test('empty category id rejected locally', () async {
          final (client, http, _) = await _client();
          for (final id in const ['', '  ']) {
            final res = await client.trackCategoryFilter(id);
            expect((res as Err).error, isA<ValidationError>());
          }
          await expectNoEvents(http);
        });
      });

      test('wire names round-trip', () {
        for (final (t, w) in const [
          (TrackEventType.checkoutStart, 'checkout_start'),
          (TrackEventType.checkoutStep, 'checkout_step'),
          (TrackEventType.checkoutError, 'checkout_error'),
          (TrackEventType.paymentError, 'payment_error'),
          (TrackEventType.outOfStockOnAdd, 'out_of_stock_on_add'),
          (TrackEventType.categoryFilter, 'category_filter'),
        ]) {
          expect(t.wire, w);
          expect(TrackEventType.fromWire(w), t);
        }
      });
    });

    test('trackVisit sends an empty payload', () async {
      final (client, http, _) = await _client();
      final res = await client.trackVisit(cityId: '7');

      expect(res, isA<Ok<void>>());
      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['type'], 'visit');
      expect(ev['payload'], <String, Object?>{});
    });

    test('trackPageOpen strips query/hash before sending', () async {
      final (client, http, _) = await _client();
      final res = await client.trackPageOpen('/catalog/42?ref=x#top');

      expect(res, isA<Ok<void>>());
      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['type'], 'page_open');
      expect(ev['payload'], {'path': '/catalog/42'});
    });

    test('trackPageOpen rejects a path that is empty after stripping query',
        () async {
      final (client, http, _) = await _client();

      for (final path in const ['', '   ', '?ref=x', '#top']) {
        final res = await client.trackPageOpen(path);
        expect((res as Err).error, isA<ValidationError>());
      }

      expect(
        http.requests.any((r) => r.url.path == '/api/v1/events'),
        isFalse,
      );
    });

    test('trackReview sends item_id and a valid rating', () async {
      final (client, http, _) = await _client();
      final res = await client.trackReview('SKU', rating: 5, cityId: '7');

      expect(res, isA<Ok<void>>());
      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['type'], 'review');
      expect(ev['payload'], {'item_id': 'SKU', 'rating': 5});
    });

    test('trackReview without a rating omits the key', () async {
      final (client, http, _) = await _client();
      await client.trackReview('SKU');

      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['payload'], {'item_id': 'SKU'});
    });

    test('trackReview drops an out-of-range rating but still sends the event',
        () async {
      final (client, http, _) = await _client();
      final res = await client.trackReview('SKU', rating: 6);

      expect(res, isA<Ok<void>>());
      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['type'], 'review');
      expect(ev['payload'], {'item_id': 'SKU'});
    });
  });

  group('recommend / search / instant', () {
    test('recommend sends besh24_block_id + source and parses ids', () async {
      final (client, http, _) = await _client(source: 'ios');
      final res = await client.recommend('popular', cityId: '2', limit: 5);

      final q = http.requests
          .lastWhere((r) => r.url.path == '/api/v1/recommendations')
          .query;
      expect(q['besh24_block_id'], 'popular');
      expect(q['city_id'], '2');
      expect(q['source'], 'ios');
      expect(q['anonymous_id'], 'srv-anon');
      expect(q['limit'], '5');
      expect((res as Ok).value.itemIds, ['1', '2']);
    });

    test(
        'recommend with extended=true sends extended=true and parses '
        'the products map', () async {
      const extendedBody = Besh24HttpResponse(
        statusCode: 200,
        body: '{"items":["1"],"request_id":"req-9","title":"Хиты",'
            '"products":{"1":{"name":"Phone","price":100,"oldPrice":150,'
            '"available":true,"fromDc":false,"stock":3}}}',
      );
      final (client, http, _) = await _client(
        overrides: {'/api/v1/recommendations': const Ok(extendedBody)},
      );
      final res =
          await client.recommend('popular', cityId: '2', extended: true);

      final q = http.requests
          .lastWhere((r) => r.url.path == '/api/v1/recommendations')
          .query;
      expect(q['extended'], 'true');
      final value = (res as Ok).value;
      expect(value.title, 'Хиты');
      final product = value.products!['1']!;
      expect(product.name, 'Phone');
      expect(product.price, 100);
      expect(product.oldPrice, 150);
      expect(product.available, isTrue);
      expect(product.stock, 3);
    });

    test(
        'recommend without extended omits the extended param and leaves '
        'products null', () async {
      final (client, http, _) = await _client();
      final res = await client.recommend('popular', cityId: '2');

      final q = http.requests
          .lastWhere((r) => r.url.path == '/api/v1/recommendations')
          .query;
      expect(q.containsKey('extended'), isFalse);
      expect((res as Ok).value.products, isNull);
    });

    test('recommendBatch posts blocks/city_id and keys results by block_id',
        () async {
      final (client, http, _) = await _client();
      final res = await client.recommendBatch(
        const [
          RecommendationBlockRequest(blockCode: 'popular'),
          RecommendationBlockRequest(blockCode: 'basket', itemIds: ['a', 'b']),
        ],
        cityId: '2',
      );

      final body = _lastPostBody(http, '/api/v1/recommendations/batch');
      final blocks = body['blocks'] as List;
      expect(blocks, hasLength(2));
      expect(blocks[0], {'block_id': 'popular'});
      expect(blocks[1], {
        'block_id': 'basket',
        'item_ids': ['a', 'b'],
      });
      expect(body['city_id'], '2');

      final value = (res as Ok).value;
      expect(value.requestId, 'req-batch');
      expect(value.blocks['popular']!.itemIds, ['1']);
      expect(value.blocks['basket']!.itemIds, ['2', '3']);
      // Batch blocks share the batch-level request id (no per-block id on
      // the wire).
      expect(value.blocks['popular']!.requestId, 'req-batch');
    });

    test('recommendBatch returns HTTP status on a 500', () async {
      final (client, _, _) = await _client(
        overrides: {
          '/api/v1/recommendations/batch':
              const Ok(Besh24HttpResponse(statusCode: 500, body: 'x')),
        },
      );
      final res = await client.recommendBatch(
        const [RecommendationBlockRequest(blockCode: 'popular')],
        cityId: '2',
      );
      expect((res.errorOrNull as ApiError).statusCode, 500);
    });

    test('search sends q + source and parses items/total', () async {
      final (client, http, _) = await _client();
      final res = await client.search('phone', cityId: '3');

      final req =
          http.requests.lastWhere((r) => r.url.path == '/api/v1/search');
      final q = req.query;
      expect(q['q'], 'phone');
      expect(q['source'], 'app');
      expect(q['lang'], 'ru');
      expect(req.headers?['X-Besh24-Site-Key'], 'bsk_test');
      final value = (res as Ok).value;
      expect(value.total, 1);
      expect(value.items.single.id, '1');
    });

    test('search forwards an explicit sort', () async {
      final (client, http, _) = await _client();
      await client.search('phone', cityId: '3', sort: 'price_asc');

      final q =
          http.requests.lastWhere((r) => r.url.path == '/api/v1/search').query;
      expect(q['sort'], 'price_asc');
    });

    group('search sortMode / facet limits', () {
      Future<Map<String, String?>> q(
        Future<void> Function(Besh24Client c) call,
      ) async {
        final (client, http, _) = await _client();
        await call(client);
        return http.requests
            .lastWhere((r) => r.url.path == '/api/v1/search')
            .query;
      }

      test('every SearchSort serializes to the API string', () async {
        const expected = {
          SearchSort.relevance: 'relevance',
          SearchSort.priceAsc: 'price_asc',
          SearchSort.priceDesc: 'price_desc',
          SearchSort.newest: 'new',
          SearchSort.discountDesc: 'discount_desc',
          SearchSort.ratingDesc: 'rating_desc',
          SearchSort.popular: 'popular',
        };
        expect(SearchSort.values.length, 7);
        for (final e in expected.entries) {
          final query = await q(
            (c) => c.search('x', cityId: '3', sortMode: e.key),
          );
          expect(query['sort'], e.value);
        }
      });

      test('sortMode wins over the raw sort string', () async {
        final query = await q(
          (c) => c.search(
            'x',
            cityId: '3',
            sort: 'new',
            sortMode: SearchSort.popular,
          ),
        );
        expect(query['sort'], 'popular');
      });

      test('brandLimit/categoryLimit are sent, 0 included', () async {
        final query = await q(
          (c) => c.search('x', cityId: '3', brandLimit: 300, categoryLimit: 0),
        );
        expect(query['brand_limit'], '300');
        expect(query['category_limit'], '0');
      });

      test('negative limits are dropped', () async {
        final query = await q(
          (c) => c.search('x', cityId: '3', brandLimit: -1, categoryLimit: -5),
        );
        expect(query.containsKey('brand_limit'), isFalse);
        expect(query.containsKey('category_limit'), isFalse);
      });

      test('no new params = previous behaviour', () async {
        final query = await q((c) => c.search('x', cityId: '3'));
        expect(query.containsKey('sort'), isFalse);
        expect(query.containsKey('brand_limit'), isFalse);
        expect(query.containsKey('category_limit'), isFalse);
      });

      test('300 brand/category facets are not truncated client-side', () async {
        final brands = List.generate(
          300,
          (i) => '{"value":"b$i","count":1}',
        ).join(',');
        final cats = List.generate(
          300,
          (i) => '{"id":"$i","value":"c$i","count":1}',
        ).join(',');
        final (client, _, _) = await _client(
          overrides: {
            '/api/v1/search': Ok(
              Besh24HttpResponse(
                statusCode: 200,
                body: '{"items":[],"total":0,"page":1,"facets":'
                    '{"brand":[$brands],"category":[$cats]}}',
              ),
            ),
          },
        );
        final res = await client.search('x', cityId: '3', brandLimit: 300);
        final v = (res as Ok<SearchResult>).value;
        expect(v.brandFacets.length, 300);
        expect(v.categoryFacets.length, 300);
      });
    });

    test('search sends an explicit lang override', () async {
      final (client, http, _) = await _client();
      await client.search('phone', cityId: '3', lang: 'kk');

      final q =
          http.requests.lastWhere((r) => r.url.path == '/api/v1/search').query;
      expect(q['lang'], 'kk');
    });

    test('setLang changes the runtime default lang', () async {
      final (client, http, _) = await _client();
      client.setLang('kk');
      await client.search('phone', cityId: '3');

      final q =
          http.requests.lastWhere((r) => r.url.path == '/api/v1/search').query;
      expect(q['lang'], 'kk');
      expect(client.lang, 'kk');
    });

    test('an explicit lang override wins over setLang', () async {
      final (client, http, _) = await _client();
      client.setLang('kk');
      await client.search('phone', cityId: '3', lang: 'ru');

      final q =
          http.requests.lastWhere((r) => r.url.path == '/api/v1/search').query;
      expect(q['lang'], 'ru');
    });

    test('setLang ignores unsupported values', () async {
      final (client, _, _) = await _client();
      client.setLang('kk');
      client.setLang('fr');

      expect(client.lang, 'kk');
    });

    test('reports a confirmed redirect without full search', () async {
      final (client, http, _) = await _client();
      const id = '91287ddd-1b91-42d6-86d6-861bbd304ee8';
      final result = await client.trackSearchRedirect(
        'sale',
        url: '/sale',
        cityId: '9',
        eventId: id,
      );
      expect(result, isA<Ok<void>>());
      expect(_lastPostBody(http, '/api/v1/search/redirect'), {
        'q': 'sale',
        'url': '/sale',
        'city_id': '9',
        'source': 'app',
        'anonymous_id': 'srv-anon',
        'event_id': id,
      });
      expect(http.requests.any((r) => r.url.path == '/api/v1/search'), isFalse);
    });

    test('searchInstant requires city and parses products', () async {
      final (client, http, _) = await _client();
      final res = await client.searchInstant('ph', cityId: '9');

      final q = http.requests
          .lastWhere((r) => r.url.path == '/api/v1/search/instant')
          .query;
      expect(q['city_id'], '9');
      expect(q['q'], 'ph');
      final instant = res.valueOrNull!;
      expect(instant.categories.single.id, 'c');
      expect(instant.queries.single.score, 2);
      expect(instant.brands.single.name, 'A');
      final items = instant.products;
      expect(items.single.image, 'i');
    });
  });

  group('profile / restock', () {
    test('setProfile maps gender and remembers user/city', () async {
      final (client, http, _) = await _client();
      await client.setProfile(
        const ProfileInput(
          identityToken: 'u%2E5.123.k.sig',
          userId: 'u-5',
          gender: Gender.male,
          cityId: '4',
        ),
      );

      final body = _lastPostBody(http, '/api/v1/profile');
      expect(body['anonymous_id'], 'srv-anon');
      expect(body['user_id'], 'u-5');
      expect(body['identity'], {'token': 'u%2E5.123.k.sig'});
      expect(body['gender'], 'male');

      // Remembered user/city are applied to subsequent events.
      await client.trackWish('SKU');
      final ev = (_lastPostBody(http, '/api/v1/events')['events'] as List)
          .single as Map<String, Object?>;
      expect(ev['user_id'], 'u-5');
      expect(ev['city_id'], '4');
    });

    test('subscribeRestock with a contact posts and succeeds', () async {
      final (client, http, _) = await _client();
      final res = await client.subscribeRestock(
        const RestockInput(itemId: 'p-1', email: 'a@b.c'),
      );
      expect(res, isA<Ok<void>>());
      final body = _lastPostBody(http, '/api/v1/subscriptions/restock');
      expect(body['item_id'], 'p-1');
      expect(body['city_id'], '1'); // default city
      expect(body['email'], 'a@b.c');
    });

    for (final (status, reason) in [
      (400, 'invalid_email'),
      (401, 'site_key_invalid'),
      (403, 'origin_not_allowed'),
      (429, 'rate_limited'),
      (400, null),
      (502, null),
    ]) {
      test('subscribeRestock preserves HTTP $status and reason $reason',
          () async {
        const message = 'Отказ в подписке';
        final body = reason != null
            ? jsonEncode({'reason': reason, 'message': message})
            : status == 400
                ? '{"message":[{"code":"invalid_type"}]}'
                : 'Bad Gateway';
        final (client, _, _) = await _client(
          overrides: {
            '/api/v1/subscriptions/restock': Ok(
              Besh24HttpResponse(statusCode: status, body: body),
            ),
          },
        );
        final result = await client.subscribeRestock(
          const RestockInput(itemId: 'p-1', email: 'a@b.c'),
        );
        final error = (result as Err<void>).error as ApiError;
        expect(error.statusCode, status);
        expect(error.body, body);
        expect(error.reason, reason);
        expect(error.message, reason == null ? 'besh24 api $status' : message);
      });
    }

    test('subscribeRestock without a contact fails without a request',
        () async {
      final (client, http, _) = await _client();
      final res = await client.subscribeRestock(
        const RestockInput(itemId: 'p-1'),
      );
      expect(
        ((res as Err<void>).error as ValidationError).reason,
        'missing_contact',
      );
      expect(
        http.requests.any(
          (r) => r.url.path == '/api/v1/subscriptions/restock',
        ),
        isFalse,
      );
    });
  });

  group('push tokens', () {
    test('registerPushToken posts token/platform/anonymousId', () async {
      final (client, http, _) = await _client();
      final res = await client.registerPushToken(
        token: 'tok-1',
        platform: 'android',
      );

      expect(res, isA<Ok<void>>());
      final req =
          http.requests.lastWhere((r) => r.url.path == '/api/v1/push/tokens');
      expect(req.method, 'POST');
      final body = jsonDecode(req.body!) as Map<String, Object?>;
      expect(body['token'], 'tok-1');
      expect(body['platform'], 'android');
      expect(body['anonymousId'], 'srv-anon');
    });

    test('unregisterPushToken sends a DELETE with the token', () async {
      final (client, http, _) = await _client();
      final res = await client.unregisterPushToken('tok-1');

      expect(res, isA<Ok<void>>());
      final req =
          http.requests.lastWhere((r) => r.url.path == '/api/v1/push/tokens');
      expect(req.method, 'DELETE');
      final body = jsonDecode(req.body!) as Map<String, Object?>;
      expect(body['token'], 'tok-1');
    });

    test('a 500 on registerPushToken returns Err and does not throw', () async {
      final (client, _, logger) = await _client(
        overrides: {
          '/api/v1/push/tokens':
              const Ok(Besh24HttpResponse(statusCode: 500, body: 'boom')),
        },
      );
      final res = await client.registerPushToken(
        token: 'tok-1',
        platform: 'android',
      );
      expect(res, isA<Err<void>>());
      expect(logger.messages, isNotEmpty);
    });
  });

  group('resilience — server failures never crash the host', () {
    test('a 500 on events returns Err, does not throw, and logs', () async {
      final (client, _, logger) = await _client(
        overrides: {
          '/api/v1/events':
              const Ok(Besh24HttpResponse(statusCode: 500, body: 'boom')),
        },
      );
      final res = await client.trackView('SKU');
      expect(res, isA<Err<void>>());
      expect(logger.messages, isNotEmpty);
    });

    test('a transport timeout/loss returns Err from track', () async {
      final (client, _, _) = await _client(
        overrides: {
          '/api/v1/events': const Err(NetworkError('timeout')),
        },
      );
      final res = await client.trackView('SKU');
      expect(res, isA<Err<void>>());
    });

    test('recommend returns HTTP status on a 500', () async {
      final (client, _, _) = await _client(
        overrides: {
          '/api/v1/recommendations':
              const Ok(Besh24HttpResponse(statusCode: 500, body: 'x')),
        },
      );
      final res = await client.recommend('popular');
      expect((res.errorOrNull as ApiError).statusCode, 500);
    });

    test('empty 200 search is successful', () async {
      final (client, _, _) = await _client(
        overrides: {
          '/api/v1/search': const Ok(
            Besh24HttpResponse(statusCode: 200, body: '{"items":[],"total":0}'),
          ),
        },
      );
      final res = await client.search('x');
      expect(res.valueOrNull!.items, isEmpty);
    });
    test('search returns a parse error on malformed JSON', () async {
      final (client, _, _) = await _client(
        overrides: {
          '/api/v1/search':
              const Ok(Besh24HttpResponse(statusCode: 200, body: 'not json')),
        },
      );
      final res = await client.search('x');
      expect(res.errorOrNull, isA<SerializationError>());
    });

    test('searchInstant preserves network errors', () async {
      final (client, _, _) = await _client(
        overrides: {
          '/api/v1/search/instant': const Err(NetworkError('down')),
        },
      );
      final res = await client.searchInstant('x', cityId: '1');
      expect(res.errorOrNull, isA<NetworkError>());
    });
  });
}
