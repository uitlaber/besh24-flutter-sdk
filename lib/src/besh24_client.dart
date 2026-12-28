import 'dart:async';

import 'package:flutter/widgets.dart';

import 'core/clock.dart';
import 'core/config.dart';
import 'core/http/besh24_http_client.dart';
import 'core/http/http_besh24_http_client.dart';
import 'core/logger.dart';
import 'core/result.dart';
import 'core/storage/besh24_storage.dart';
import 'core/storage/shared_preferences_storage.dart';
import 'core/uuid_gen.dart';
import 'data/datasources/besh24_remote_data_source.dart';
import 'data/datasources/identity_local_data_source.dart';
import 'data/datasources/offline_event_queue.dart';
import 'data/repositories/identity_repository_impl.dart';
import 'data/repositories/profile_repository_impl.dart';
import 'data/repositories/push_token_repository_impl.dart';
import 'core/page_path_rules.dart';
import 'data/repositories/recommendation_repository_impl.dart';
import 'data/repositories/search_repository_impl.dart';
import 'data/repositories/subscription_repository_impl.dart';
import 'data/repositories/tracking_repository_impl.dart';
import 'domain/entities/identity.dart';
import 'domain/entities/instant_search_item.dart';
import 'domain/entities/profile_input.dart';
import 'domain/entities/push_token_input.dart';
import 'domain/entities/recommendation_batch.dart';
import 'domain/entities/recommendation_result.dart';
import 'domain/entities/restock_input.dart';
import 'domain/entities/search_result.dart';
import 'domain/entities/search_sort.dart';
import 'domain/entities/track_event.dart';
import 'domain/usecases/ensure_identity.dart';
import 'domain/usecases/get_recommendations.dart';
import 'domain/usecases/get_recommendations_batch.dart';
import 'domain/usecases/register_push_token.dart';
import 'domain/usecases/rotate_identity.dart';
import 'domain/usecases/search_instant.dart';
import 'domain/usecases/search_usecase.dart';
import 'domain/usecases/set_profile.dart';
import 'domain/usecases/subscribe_restock.dart';
import 'domain/usecases/track_event_usecase.dart';
import 'domain/usecases/unregister_push_token.dart';

/// The public entry point of the Besh24 mobile SDK.
///
/// A thin facade that assembles the clean-architecture graph (core → data →
/// domain use-cases) via constructor injection and delegates every call to a
/// single use-case. Internal layers are not exported.
///
/// Lifecycle:
/// ```dart
/// final client = Besh24Client();
/// await client.init(Besh24Config(
///   baseUrl: 'https://besh24.example.com/api/v1',
///   siteKey: 'bsk_demo_9f3c1a2b',
/// ));
/// await client.trackView('SKU-1');
/// ```
///
/// ### Resilience contract
/// No public method throws for a server/transport failure. Every request is
/// bounded by [Besh24Config.timeout] (default 10s). On any failure — 4xx/5xx,
/// timeout, dropped connection, malformed/empty JSON — the SDK degrades:
///  * [track] / [setProfile] / [subscribeRestock] return an `Err` [Result] and
///    log via the injected [Besh24Logger] (fire-and-forget: the caller need not
///    await, and nothing propagates to the host app).
///  * Read methods return typed errors and preserve successful empty results.
///
/// The only exception a public method throws is a [StateError] when called
/// before [init] — a programming error, not a runtime failure.
class Besh24Client {
  /// Creates an un-initialized client. Optional dependencies are injected for
  /// testing; production code passes nothing and calls [init].
  Besh24Client({
    Besh24HttpClient? httpClient,
    Besh24Storage? storage,
    Clock clock = const SystemClock(),
    UuidGenerator? uuid,
    Besh24Logger logger = const DefaultBesh24Logger(),
  })  : _httpOverride = httpClient,
        _storageOverride = storage,
        _clock = clock,
        _uuid = uuid ?? UuidV4Generator(),
        _logger = logger;

  final Besh24HttpClient? _httpOverride;
  final Besh24Storage? _storageOverride;
  final Clock _clock;
  final UuidGenerator _uuid;
  final Besh24Logger _logger;

  Besh24Config? _config;
  Besh24HttpClient? _ownedHttp;
  OfflineEventQueue? _eventQueue;
  _QueueLifecycleObserver? _lifecycle;

  late EnsureIdentity _ensureIdentityUseCase;
  late RotateIdentity _rotateIdentityUseCase;
  late TrackEventUsecase _trackUseCase;
  late SetProfile _setProfileUseCase;
  late GetRecommendations _recommendUseCase;
  late GetRecommendationsBatch _recommendBatchUseCase;
  late SearchUsecase _searchUseCase;
  late SearchRepositoryImpl _searchRepository;
  late SearchInstant _instantUseCase;
  late SubscribeRestock _restockUseCase;
  late RegisterPushToken _registerPushTokenUseCase;
  late UnregisterPushToken _unregisterPushTokenUseCase;

  Future<Identity>? _identityFuture;
  Identity? _identity;
  String? _userId;
  String? _cityId;
  String? _lang;

  // Identity transitions (logout / account switch). They are serialized through
  // [_transitionTail]; every identity read waits for it, so requests issued
  // after a boundary never observe the previous owner's identity.
  Future<void> _transitionTail = Future.value();
  int _generation = 0;
  bool _lastWasLogout = false;
  // Set when a rotation failed: the stored identity still belongs to the
  // previous owner, so tracking is refused until the next logout/setProfile(userId).
  bool _identityBlocked = false;

  /// `true` once [init] has completed.
  bool get isInitialized => _config != null;

  /// The current anonymous identity, or `null` before the first
  /// [ensureIdentity].
  Identity? get identity => _identity;

  /// The current source label from [Besh24Config].
  String get source => _config!.source;

  /// The current search language, updated at runtime via [setLang] and
  /// defaulting to [Besh24Config.lang] until then.
  String get lang => _lang ?? _config!.lang;

  /// Changes the runtime default search language (`ru` or `kk`) used by
  /// [search]/[searchInstant] when no per-call `lang` is given. Unsupported
  /// values are ignored, leaving the previous value in place.
  ///
  /// ```dart
  /// client.setLang('kk');
  /// ```
  void setLang(String lang) {
    final trimmed = lang.trim().toLowerCase();
    if (supportedLangs.contains(trimmed)) {
      _lang = trimmed;
    }
  }

  /// Builds the dependency graph from [config] and bootstraps the identity.
  ///
  /// Safe to call once; subsequent calls just re-resolve the identity. Returns
  /// the resolved [Identity].
  Future<Identity> init(Besh24Config config) async {
    if (_config != null) return ensureIdentity();

    _config = config;
    _cityId = config.defaultCityId;

    final http = _httpOverride ??
        (_ownedHttp = HttpBesh24HttpClient(timeout: config.timeout));
    final storage =
        _storageOverride ?? SharedPreferencesStorage(logger: _logger);

    final remote = Besh24RemoteDataSource(
      http: http,
      config: config,
      logger: _logger,
      onSuccess: () => unawaited(flush()),
    );
    if (config.offlineEventQueue) {
      _eventQueue = OfflineEventQueue(
        remote: remote,
        storage: _storageOverride ??
            SharedPreferencesStorage(logger: _logger, reportFailures: true),
        clock: _clock,
        logger: _logger,
      );
      try {
        final binding = WidgetsBinding.instance;
        _lifecycle = _QueueLifecycleObserver(binding, () => unawaited(flush()));
      } on FlutterError {
        // Headless callers can still use the timer and explicit flush.
      }
    }
    final local = IdentityLocalDataSource(storage: storage, clock: _clock);
    final identityRepo = IdentityRepositoryImpl(remote: remote, local: local);

    _ensureIdentityUseCase = EnsureIdentity(
      repository: identityRepo,
      clock: _clock,
      uuid: _uuid,
      sessionIdleTimeout: config.sessionIdleTimeout,
    );
    _rotateIdentityUseCase = RotateIdentity(
      identityRepo,
      onRotated: (previous) async =>
          _eventQueue?.discardForIdentity(previous.anonymousId),
    );
    _trackUseCase = TrackEventUsecase(
      repository: TrackingRepositoryImpl(remote, queue: _eventQueue),
      clock: _clock,
      uuid: _uuid,
      appVersion: config.appVersion,
      appBuild: config.appBuild,
      platform: config.platform,
    );
    _setProfileUseCase = SetProfile(ProfileRepositoryImpl(remote));
    final recommendationRepo = RecommendationRepositoryImpl(remote);
    _recommendUseCase = GetRecommendations(recommendationRepo);
    _recommendBatchUseCase = GetRecommendationsBatch(recommendationRepo);
    _searchRepository = SearchRepositoryImpl(remote, queue: _eventQueue);
    _searchUseCase = SearchUsecase(_searchRepository);
    _instantUseCase = SearchInstant(_searchRepository);
    _restockUseCase = SubscribeRestock(
      SubscriptionRepositoryImpl(remote: remote, config: config),
    );
    final pushTokenRepo = PushTokenRepositoryImpl(remote);
    _registerPushTokenUseCase = RegisterPushToken(pushTokenRepo);
    _unregisterPushTokenUseCase = UnregisterPushToken(pushTokenRepo);

    _eventQueue?.start();
    return ensureIdentity();
  }

  /// Attempts delivery of pending events, respecting server Retry-After.
  /// Concurrent flushes share the same attempt. A retryable failure can leave
  /// events queued when this future completes.
  Future<void> flush() async {
    await _eventQueue?.flush();
  }

  /// Resolves (and caches) the anonymous identity. The underlying `GET
  /// /identity` runs at most once per client instance; the session id is
  /// rotated on the next call after the configured idle window. Never throws —
  /// falls back to a locally generated identity if the graph misbehaves.
  Future<Identity> ensureIdentity() async {
    _assertInitialized();
    // Wait for an in-flight logout/account switch (no-op when idle).
    await _transitionTail;
    return _resolveIdentity();
  }

  Future<Identity> _resolveIdentity() {
    return _identityFuture ??= _ensureIdentityUseCase.call().then((result) {
      final id = result.valueOrNull ??
          Identity(anonymousId: _uuid.v4(), sessionId: _uuid.v4());
      _identity = id;
      return id;
    }).catchError((Object e) {
      _logger.warn('ensureIdentity degraded to local identity', e);
      final id = Identity(anonymousId: _uuid.v4(), sessionId: _uuid.v4());
      _identity = id;
      return id;
    });
  }

  // --- tracking ----------------------------------------------------------

  /// Tracks an arbitrary event by [type] with a raw [payload]. Prefer the typed
  /// shortcuts below. With the offline queue enabled, Ok means the event was
  /// accepted for delivery. With the queue disabled, Ok means HTTP success.
  Future<Result<void>> track(
    TrackEventType type,
    Map<String, Object?> payload, {
    String? cityId,
  }) {
    return _guard('track:${type.wire}', () async {
      final timestamp = _clock.nowUtc();
      final id = await _stableIdentity();
      if (_identityBlocked) return const Err(_blockedError);
      return _trackUseCase.call(
        type: type,
        payload: payload,
        timestamp: timestamp,
        identity: id,
        source: source,
        cityId: _resolveCity(cityId),
        userId: _userId,
      );
    });
  }

  /// Tracks a product view. [available] mirrors the shim's `stock`/`available`.
  Future<Result<void>> trackView(
    String itemId, {
    bool available = true,
    String? cityId,
  }) {
    return track(
      TrackEventType.view,
      {'item_id': itemId, 'available': available},
      cityId: cityId,
    );
  }

  /// Tracks a category view.
  Future<Result<void>> trackCategory(String categoryId, {String? cityId}) {
    return track(
      TrackEventType.category,
      {'category_id': categoryId},
      cityId: cityId,
    );
  }

  /// Tracks an add-to-cart.
  Future<Result<void>> trackCart(
    String itemId, {
    num? amount,
    num? price,
    String? cityId,
  }) {
    return track(
      TrackEventType.cart,
      _cartPayload(itemId, amount, price),
      cityId: cityId,
    );
  }

  /// Tracks a remove-from-cart.
  Future<Result<void>> trackRemoveFromCart(
    String itemId, {
    num? amount,
    num? price,
    String? cityId,
  }) {
    return track(
      TrackEventType.removeFromCart,
      _cartPayload(itemId, amount, price),
      cityId: cityId,
    );
  }

  /// Tracks an add-to-wishlist.
  Future<Result<void>> trackWish(String itemId, {String? cityId}) {
    return track(TrackEventType.wish, {'item_id': itemId}, cityId: cityId);
  }

  /// Tracks a remove-from-wishlist.
  Future<Result<void>> trackRemoveWish(String itemId, {String? cityId}) {
    return track(
      TrackEventType.removeWish,
      {'item_id': itemId},
      cityId: cityId,
    );
  }

  /// Tracks a completed purchase.
  Future<Result<void>> trackPurchase({
    required String orderId,
    required num total,
    required List<PurchaseItem> products,
    String? phone,
    String? cityId,
  }) {
    return track(
      TrackEventType.purchase,
      {
        'order_id': orderId,
        'total': total,
        'products': products.map((p) => p.toJson()).toList(growable: false),
        if (phone != null && phone.isNotEmpty) 'phone': phone,
      },
      cityId: cityId,
    );
  }

  /// Tracks a search event (query + result count).
  Future<Result<void>> trackSearch(
    String query,
    int resultsCount, {
    String? cityId,
  }) {
    return track(
      TrackEventType.search,
      {'query': query, 'results_count': resultsCount},
      cityId: cityId,
    );
  }

  /// Tracks a click on a product inside a recommendation block — the signal
  /// behind the block's own click-through statistics.
  ///
  /// [block] is the same block identifier passed to [recommend], [itemId] the
  /// clicked product exactly as it came back in the block's result. Both are
  /// required: an empty [block] or [itemId] is rejected locally with a
  /// [ValidationError] and no request is sent, mirroring the web shim — a
  /// click on an unmarked card must not produce wire noise.
  ///
  /// ```dart
  /// await client.trackRecommendationClick(block: 'popular', itemId: 'SKU-1');
  /// ```
  Future<Result<void>> trackRecommendationClick({
    required String block,
    required String itemId,
    String? cityId,
  }) {
    _assertInitialized();
    final trimmedBlock = block.trim();
    final trimmedItemId = itemId.trim();
    if (trimmedBlock.isEmpty || trimmedItemId.isEmpty) {
      return Future.value(
        const Err(
          ValidationError(
            'recommendation click requires a block and an item id',
          ),
        ),
      );
    }
    return track(
      TrackEventType.recommendationClick,
      {'block': trimmedBlock, 'item_id': trimmedItemId},
      cityId: cityId,
    );
  }

  /// Tracks a visit (session start). No product/page context — the base
  /// event fields (`source`/`session_id`/`ts`) already carry everything
  /// meaningful, so the payload is empty.
  Future<Result<void>> trackVisit({String? cityId}) {
    return track(TrackEventType.visit, const {}, cityId: cityId);
  }

  /// Tracks opening a page identified by [path].
  ///
  /// The server strips any query string/hash from `path` and rejects the
  /// event if nothing is left afterwards, so the SDK normalizes locally and
  /// rejects the same way *before* sending — an empty path is not wire
  /// noise worth a round trip. Mirrors [trackRecommendationClick]'s local
  /// validation.
  Future<Result<void>> trackPageOpen(String path, {String? cityId}) {
    _assertInitialized();
    final normalized = normalizePagePath(path);
    if (normalized.isEmpty) {
      return Future.value(
        const Err(ValidationError('page open requires a non-empty path')),
      );
    }
    final ruled = applyPagePathRules(normalized);
    // Routes carrying secrets in the path are never reported (same table as
    // the web shim): nothing is sent and the call succeeds silently.
    if (ruled == null) return Future.value(const Ok(null));
    return track(
      TrackEventType.pageOpen,
      {'path': ruled},
      cityId: cityId,
    );
  }

  /// Tracks a review left on [itemId]. [rating], if given, must be an
  /// integer 1..5 — matching the web shim, an out-of-range [rating] is
  /// dropped from the payload rather than blocking the whole event, since
  /// the review itself is still a real signal worth sending.
  Future<Result<void>> trackReview(
    String itemId, {
    int? rating,
    String? cityId,
  }) {
    final validRating = rating != null && rating >= 1 && rating <= 5;
    return track(
      TrackEventType.review,
      {
        'item_id': itemId,
        if (validRating) 'rating': rating,
      },
      cityId: cityId,
    );
  }

  // --- checkout events (J2) ---------------------------------------------
  //
  // Payload is a strict whitelist, same as the web shim: strings are trimmed
  // and capped (64 / 200), numbers must be non-negative, unknown fields are
  // never accepted, and no PII (email/phone/address/name) is ever sent.

  /// Tracks the start of checkout. [itemsCount] and [cartTotal] are optional
  /// and dropped when negative (or non-finite).
  Future<Result<void>> trackCheckoutStart({
    int? itemsCount,
    num? cartTotal,
    String? cityId,
  }) {
    return track(
      TrackEventType.checkoutStart,
      {
        if (itemsCount != null && itemsCount >= 0) 'items_count': itemsCount,
        if (_nonNeg(cartTotal) != null) 'cart_total': cartTotal,
      },
      cityId: cityId,
    );
  }

  /// Tracks moving to checkout [step] (free-form, 1..64 chars after trim).
  /// An empty [step] is rejected locally with a [ValidationError].
  Future<Result<void>> trackCheckoutStep(
    String step, {
    int? stepIndex,
    String? cityId,
  }) {
    _assertInitialized();
    final name = _cleanStr(step, 64);
    if (name == null) {
      return Future.value(
        const Err(ValidationError('checkout step requires a non-empty step')),
      );
    }
    return track(
      TrackEventType.checkoutStep,
      {'step': name, if (stepIndex != null) 'step_index': stepIndex},
      cityId: cityId,
    );
  }

  /// Tracks a checkout error. All fields optional; [message] is capped at 200
  /// chars, [step]/[code] at 64. Never put user-entered values in [message].
  Future<Result<void>> trackCheckoutError({
    String? step,
    String? code,
    String? message,
    String? cityId,
  }) {
    final s = _cleanStr(step, 64);
    final c = _cleanStr(code, 64);
    final m = _cleanStr(message, 200);
    return track(
      TrackEventType.checkoutError,
      {
        if (s != null) 'step': s,
        if (c != null) 'code': c,
        if (m != null) 'message': m,
      },
      cityId: cityId,
    );
  }

  /// Tracks a payment error. All fields optional; [orderId] capped at 200,
  /// [method]/[code] at 64.
  Future<Result<void>> trackPaymentError({
    String? orderId,
    String? method,
    String? code,
    String? cityId,
  }) {
    final o = _cleanStr(orderId, 200);
    final m = _cleanStr(method, 64);
    final c = _cleanStr(code, 64);
    return track(
      TrackEventType.paymentError,
      {
        if (o != null) 'order_id': o,
        if (m != null) 'method': m,
        if (c != null) 'code': c,
      },
      cityId: cityId,
    );
  }

  /// Tracks an attempt to add [itemId] to the cart when it is out of stock
  /// (in addition to, not instead of, [trackCart]). An empty [itemId] is
  /// rejected locally with a [ValidationError]; a negative [price] is dropped.
  Future<Result<void>> trackOutOfStockOnAdd(
    String itemId, {
    num? price,
    String? cityId,
  }) {
    _assertInitialized();
    final id = _cleanStr(itemId, 200);
    if (id == null) {
      return Future.value(
        const Err(ValidationError('out of stock event requires an item id')),
      );
    }
    return track(
      TrackEventType.outOfStockOnAdd,
      {'item_id': id, if (_nonNeg(price) != null) 'price': price},
      cityId: cityId,
    );
  }

  /// Tracks filters applied on a category listing. [categoryId] is required
  /// (empty → [ValidationError], no request). [filters] maps a parameter name
  /// to its values: names/values are trimmed and capped at 64 chars, blanks
  /// and the reserved names `__proto__`/`constructor`/`prototype` are dropped,
  /// at most 20 parameters and 20 values each. An empty map is valid (reset).
  /// Negative/non-finite [priceFrom]/[priceTo] and blank [sort] are dropped.
  Future<Result<void>> trackCategoryFilter(
    String categoryId, {
    Map<String, List<String>> filters = const {},
    num? priceFrom,
    num? priceTo,
    String? sort,
    String? cityId,
  }) {
    _assertInitialized();
    final cat = _cleanStr(categoryId, 64);
    if (cat == null) {
      return Future.value(
        const Err(ValidationError('category filter requires a category id')),
      );
    }
    const reserved = {'__proto__', 'constructor', 'prototype'};
    final out = <String, List<String>>{};
    for (final entry in filters.entries) {
      if (out.length >= 20) break;
      final name = _cleanStr(entry.key, 64);
      if (name == null || reserved.contains(name)) continue;
      final vals = <String>[];
      for (final v in entry.value) {
        if (vals.length >= 20) break;
        final c = _cleanStr(v, 64);
        if (c != null) vals.add(c);
      }
      if (vals.isEmpty) continue;
      out[name] = vals;
    }
    final s = _cleanStr(sort, 64);
    return track(
      TrackEventType.categoryFilter,
      {
        'category_id': cat,
        'filters': out,
        if (_nonNeg(priceFrom) != null) 'price_from': priceFrom,
        if (_nonNeg(priceTo) != null) 'price_to': priceTo,
        if (s != null) 'sort': s,
      },
      cityId: cityId,
    );
  }

  static String? _cleanStr(String? v, int max) {
    final t = v?.trim() ?? '';
    if (t.isEmpty) return null;
    return t.length > max ? t.substring(0, max) : t;
  }

  static num? _nonNeg(num? v) => v != null && v.isFinite && v >= 0 ? v : null;

  Map<String, Object?> _cartPayload(String itemId, num? amount, num? price) => {
        'item_id': itemId,
        if (amount != null) 'amount': amount,
        if (price != null) 'price': price,
      };

  // --- profile -----------------------------------------------------------

  /// Upserts the visitor profile. Remembers `user_id`/`city_id` for subsequent
  /// calls, mirroring the shim's stateful `doProfileSet`. Returns `Err` on
  /// failure, never throws.
  ///
  /// Account switch: when [ProfileInput.userId] differs from the known current
  /// user (A → B) the identity is rotated first, strictly before `/profile`, so
  /// B's profile never lands on A's anonymous id. The same user id, or the first
  /// user id of a guest, does not rotate. A failed rotation returns `Err`
  /// without sending the profile.
  Future<Result<void>> setProfile(ProfileInput input) {
    return _guard('setProfile', () {
      return _serial(() async {
        final userId = input.userId;
        final hasUser = userId != null && userId.isNotEmpty;
        _lastWasLogout = false;
        if (_identityBlocked && !hasUser) return const Err(_blockedError);
        if (_identityBlocked ||
            (hasUser && _userId != null && userId != _userId)) {
          final rotated = await _rotate();
          if (rotated.isErr) return rotated;
        }
        final id = await _resolveIdentity();
        if (hasUser) _userId = userId;
        if (input.cityId != null && input.cityId!.isNotEmpty) {
          _cityId = input.cityId;
        }
        return _setProfileUseCase.call(id, input);
      });
    });
  }

  /// Call after the storefront user logs out. Rotates the anonymous identity
  /// (`POST /identity/rotate`), persists the new pair, forgets the user/city and
  /// drops queued events of the previous owner, so nothing is attributed to the
  /// new anonymous visitor.
  ///
  /// Idempotent: repeating it without an intermediate [setProfile] is a no-op
  /// (`Ok`). Never throws. On failure returns `Err`, keeps the old identity
  /// (never passed off as new) and quarantines tracking until the next
  /// successful `logout()` or `setProfile(userId: …)`.
  Future<Result<void>> logout() {
    return _guard('logout', () {
      return _serial(() async {
        if (_lastWasLogout && !_identityBlocked) return const Ok(null);
        _lastWasLogout = true;
        return _rotate();
      });
    });
  }

  static const _blockedError = ValidationError(
    'identity rotation failed; retry logout() or setProfile(userId)',
    reason: 'identity_blocked',
  );

  /// Runs [action] after all earlier identity transitions finished.
  Future<T> _serial<T>(Future<T> Function() action) {
    final run = _transitionTail.then((_) => action());
    _transitionTail = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  /// Resolves the identity, retrying if a rotation happened meanwhile.
  Future<Identity> _stableIdentity() async {
    while (true) {
      final generation = _generation;
      final id = await ensureIdentity();
      if (generation == _generation) return id;
    }
  }

  /// Rotates the identity. Must run inside [_serial].
  Future<Result<void>> _rotate() async {
    final previous = await _resolveIdentity();
    _generation++;
    final result = await _rotateIdentityUseCase.call(previous);
    switch (result) {
      case Ok<Identity>(:final value):
        _identity = value;
        _identityFuture = Future.value(value);
        _userId = null;
        _cityId = null;
        _identityBlocked = false;
        return const Ok(null);
      case Err<Identity>(:final error):
        _identityBlocked = true;
        return Err(error);
    }
  }

  // --- recommendations ---------------------------------------------------

  /// Fetches a recommendation block by [blockCode] (sent as `besh24_block_id`).
  /// Returns an [Err] on failure.
  ///
  /// An empty [RecommendationResult.itemIds] in a successful (`Ok`) result is
  /// normal — a block can legitimately have no candidates; it does not mean
  /// the request failed. Set [extended] to receive inline catalog fields
  /// (price, availability, stock, ...) in the result's `products` map,
  /// avoiding a second lookup call.
  Future<Result<RecommendationResult>> recommend(
    String blockCode, {
    String? cityId,
    String? itemId,
    String? categoryId,
    String? brand,
    List<String>? itemIds,
    List<String>? cartItemIds,
    List<String>? categoryIds,
    String? searchQuery,
    int? limit,
    bool extended = false,
  }) {
    return _guard<RecommendationResult>(
      'recommend:$blockCode',
      () async {
        final id = await ensureIdentity();
        return _recommendUseCase.call(
          blockCode: blockCode,
          identity: id,
          cityId: _resolveCity(cityId),
          source: source,
          userId: _userId,
          itemId: itemId,
          categoryId: categoryId,
          brand: brand,
          itemIds: itemIds ?? cartItemIds,
          categoryIds: categoryIds,
          searchQuery: searchQuery,
          limit: limit,
          extended: extended,
        );
      },
    );
  }

  /// Resolves [blocks] in one round trip instead of N calls to [recommend] —
  /// e.g. rendering a page with several recommendation widgets at once.
  /// Returns an [Err] on failure. [extended]
  /// applies to every block in the batch.
  ///
  /// As with [recommend], an empty or short `itemIds` list on any block is
  /// normal, not an error.
  Future<Result<RecommendationBatchResult>> recommendBatch(
    List<RecommendationBlockRequest> blocks, {
    String? cityId,
    bool extended = false,
  }) {
    return _guard<RecommendationBatchResult>(
      'recommendBatch',
      () async {
        final id = await ensureIdentity();
        return _recommendBatchUseCase.call(
          blocks: blocks,
          identity: id,
          cityId: _resolveCity(cityId),
          source: source,
          userId: _userId,
          extended: extended,
        );
      },
    );
  }

  // --- search ------------------------------------------------------------

  /// Full-page search for [query]. Returns an [Err] on failure.
  /// [sortMode] is the typed sort order ([SearchSort]: relevance, price_asc,
  /// price_desc, new, discount_desc, rating_desc, popular); it takes
  /// precedence over the raw string [sort]. [brandLimit]/[categoryLimit] cap
  /// the number of brand/category facet entries returned (integers >= 0; the
  /// server ceiling is 300); negative values are dropped. Omitted = server
  /// defaults.
  ///
  /// [paramFilters] narrows by product characteristics, e.g.
  /// `{'Цвет': ['Белый', 'Чёрный']}` — values of one characteristic are
  /// OR'd, different characteristics are AND'd. Use the [SearchResult]'s
  /// `paramFacets` from a prior call to discover valid characteristic
  /// names/values for the current query.
  Future<Result<SearchResult>> search(
    String query, {
    String? cityId,
    String? brand,
    String? category,
    List<String>? brands,
    List<String>? categories,
    int? page,
    int? perPage,
    int? priceMin,
    int? priceMax,
    String? lang,
    String? sort,
    SearchSort? sortMode,
    int? brandLimit,
    int? categoryLimit,
    Map<String, List<String>>? paramFilters,
  }) {
    return _guard<SearchResult>(
      'search',
      () async {
        final id = await ensureIdentity();
        return _searchUseCase.call(
          query: query,
          identity: id,
          cityId: _resolveCity(cityId),
          source: source,
          userId: _userId,
          brand: brand,
          category: category,
          brands: brands,
          categories: categories,
          page: page,
          perPage: perPage,
          priceMin: priceMin,
          priceMax: priceMax,
          lang: lang ?? this.lang,
          sort: sortMode?.wire ?? sort,
          brandLimit: _limit(brandLimit),
          categoryLimit: _limit(categoryLimit),
          paramFilters: paramFilters,
        );
      },
    );
  }

  static int? _limit(int? v) => (v == null || v < 0) ? null : v;

  /// Report a confirmed instant redirect only when skipping full search.
  /// Supply the same UUID [eventId] on retries of one navigation.
  Future<Result<void>> trackSearchRedirect(
    String query, {
    required String url,
    String? cityId,
    String? eventId,
  }) {
    return _guard('trackSearchRedirect', () async {
      final id = await _stableIdentity();
      if (_identityBlocked) return const Err(_blockedError);
      return _searchRepository.redirect(
        query: query,
        url: url,
        cityId: _resolveCity(cityId),
        eventId: eventId ?? _uuid.v4(),
        source: source,
        anonymousId: id.anonymousId,
        userId: _userId,
      );
    });
  }

  /// Instant autocomplete for [query]. [cityId] is mandatory on the wire and
  /// defaults to the configured city. Returns an [Err] on failure.
  Future<Result<InstantSearchResult>> searchInstant(
    String query, {
    String? cityId,
    int? limit,
    String? lang,
  }) {
    return _guard<InstantSearchResult>(
      'searchInstant',
      () async {
        final id = await ensureIdentity();
        return _instantUseCase.call(
          query: query,
          identity: id,
          cityId: _resolveCity(cityId),
          source: source,
          userId: _userId,
          limit: limit,
          lang: lang ?? this.lang,
        );
      },
    );
  }

  // --- subscriptions -----------------------------------------------------

  /// Subscribes to restock notifications for a product. Requires an email or
  /// phone contact. Returns `Err` on failure, never throws.
  Future<Result<void>> subscribeRestock(RestockInput input) {
    return _guard('subscribeRestock', () async {
      final id = await ensureIdentity();
      return _restockUseCase.call(id, input);
    });
  }

  // --- push tokens ---------------------------------------------------------

  /// Registers a device push [token] obtained from `FirebaseMessaging` for
  /// this identity. Idempotent — safe to call again on `onTokenRefresh`.
  /// Returns `Err` on failure, never throws.
  Future<Result<void>> registerPushToken({
    required String token,
    required String platform,
    String? userId,
  }) {
    return _guard('registerPushToken', () async {
      final id = await ensureIdentity();
      return _registerPushTokenUseCase.call(
        id,
        PushTokenInput(token: token, platform: platform, userId: userId),
      );
    });
  }

  /// Revokes a previously registered push [token], e.g. on logout. Returns
  /// `Err` on failure, never throws.
  Future<Result<void>> unregisterPushToken(String token) {
    return _guard('unregisterPushToken', () {
      return _unregisterPushTokenUseCase.call(token);
    });
  }

  /// Stops queue retries and releases the owned HTTP client.
  void dispose() {
    _lifecycle?.dispose();
    _lifecycle = null;
    _eventQueue?.dispose();
    _ownedHttp?.close();
    _ownedHttp = null;
  }

  // --- internals ---------------------------------------------------------

  /// Logs failures and preserves typed errors.
  Future<Result<T>> _guard<T>(
    String op,
    Future<Result<T>> Function() run,
  ) async {
    _assertInitialized();
    try {
      final result = await run();
      if (result.isErr) {
        _logger.warn('$op failed: ${result.errorOrNull}');
      }
      return result;
    } catch (e) {
      _logger.warn('$op threw unexpectedly', e);
      return Err(NetworkError('$op failed', cause: e));
    }
  }

  /// Effective city id: explicit [cityId] › profile city › config default.
  String _resolveCity(String? cityId) =>
      cityId ?? _cityId ?? _config!.defaultCityId;

  void _assertInitialized() {
    if (_config == null) {
      throw StateError('Besh24Client.init(config) must be called first');
    }
  }
}

class _QueueLifecycleObserver with WidgetsBindingObserver {
  _QueueLifecycleObserver(this._binding, this._onResume) {
    _binding.addObserver(this);
  }

  final WidgetsBinding _binding;
  final VoidCallback _onResume;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _onResume();
  }

  void dispose() => _binding.removeObserver(this);
}

/// One line item of a purchase event.
class PurchaseItem {
  /// Creates a purchase line item.
  const PurchaseItem({required this.id, this.price = 0, this.amount = 1});

  /// Product id.
  final String id;

  /// Unit price.
  final num price;

  /// Quantity.
  final num amount;

  /// Serializes to the `products[]` wire shape.
  Map<String, Object?> toJson() => {
        'id': id,
        'price': price,
        'amount': amount,
      };
}
