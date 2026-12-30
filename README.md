# besh24_sdk

Typed Dart/Flutter client for the **Besh24** tracking, recommendations and
search backend — the mobile counterpart of the web `window.besh24` JS shim. It
mirrors the same HTTP contract (`/api/v1/*`), so analytics, recommendations and
search behave identically across web and app.

- **Identity handled for you** — bootstraps and persists the anonymous id via
  `shared_preferences`, rotates the session after idle, and stamps every event.
- **Resilient by design** — no public method throws for a server/transport
  failure. Read methods return a typed error through `Result`.
- **Clean architecture** — domain / data / core layers, dependencies pointing
  inward, everything injectable and testable.

## Installation

This package is distributed as a Git dependency:

```yaml
dependencies:
  besh24_sdk:
    git:
      url: https://github.com/besh24/besh24_flutter_sdk.git
      ref: v0.1.0
```

Then:

```bash
flutter pub get
```

## Quickstart

```dart
import 'package:besh24_sdk/besh24_sdk.dart';

final client = Besh24Client();

await client.init(
  Besh24Config(
    baseUrl: 'https://besh24.example.com/api/v1', // must include /api/v1
    siteKey: 'bsk_demo_9f3c1a2b', // tenant key, sent as X-Besh24-Site-Key
    defaultCityId: '1',
    source: 'app', // free-form analytics label: 'app', 'ios', 'testweb', …
    lang: 'ru', // search language: 'ru' | 'kk'
  ),
);

// Tracking (fire-and-forget; errors are logged, never thrown).
await client.trackView('SKU-123', available: true);
await client.trackCart('SKU-123', amount: 1, price: 4990);
await client.trackPurchase(
  orderId: 'ORDER-1',
  total: 4990,
  products: const [PurchaseItem(id: 'SKU-123', price: 4990, amount: 1)],
);

// Recommendations — returns an ordered list of product ids. An empty list is
// a normal, successful result (no candidates matched), not an error.
final recs = await client.recommend('popular', limit: 8);
final ids = recs.valueOrNull?.itemIds ?? const [];

// extended: true inlines catalog fields (price, availability, stock, ...) —
// skip a second lookup call.
final extended = await client.recommend('popular', limit: 8, extended: true);
final product = extended.valueOrNull?.products?['SKU-123'];

// Array context: cart items / several categories / the search query of the
// current page (for `search_also_bought` blocks). Blank values are dropped.
final alsoBought = await client.recommend(
  'search_also_bought',
  itemIds: ['SKU-1', 'SKU-2'], // alias: cartItemIds
  categoryIds: ['10', '11'],
  searchQuery: 'телефон',
);

// Batch — resolve several blocks (e.g. a whole page) in one round trip.
final batch = await client.recommendBatch(
  const [
    RecommendationBlockRequest(blockCode: 'popular'),
    RecommendationBlockRequest(blockCode: 'also_bought', itemId: 'SKU-123'),
  ],
  cityId: '1',
);
final popularIds = batch.valueOrNull?.blocks['popular']?.itemIds ?? const [];

// Search.
final page = await client.search('телефон', cityId: '1', sort: 'price_asc');
final instant = await client.searchInstant('теле', cityId: '1');

// Facets on `page.valueOrNull` let the app render filter chips and narrow
// the next search by product characteristic — brand/category filters use
// `brand`/`category` above, not `paramFilters`.
final colorFacets =
    page.valueOrNull?.paramFacets.where((f) => f.name == 'Цвет');
final narrowed = await client.search(
  'телефон',
  cityId: '1',
  paramFilters: {'Цвет': ['Чёрный']},
);

// Several brands / categories at once (merged with `brand`/`category`;
// sent as a repeated query key).
final multi = await client.search(
  'телевизор',
  cityId: '1',
  brands: ['Samsung', 'LG'],
  categories: ['15', '16'],
);

// Switch the runtime default language when the user changes locale — no
// per-call override needed afterwards.
client.setLang('kk');

// Profile + restock subscription.
await client.setProfile(ProfileInput(email: 'a@b.c', gender: Gender.male));

// Account lifecycle: rotate the anonymous identity when the user signs out.
// Idempotent, never throws; returns Err if the rotation failed (tracking is
// paused until the next logout()/setProfile(userId: ...)).
await client.logout();
// Switching accounts needs no explicit logout: setProfile with a different
// userId rotates the identity BEFORE sending /profile.
await client.setProfile(const ProfileInput(userId: 'user-42'));
final subscription = await client.subscribeRestock(
  const RestockInput(itemId: 'SKU-123', email: 'a@b.c'),
);

if (subscription case Err(:final error)) {
  final reason = switch (error) {
    ApiError(:final reason) => reason,
    ValidationError(:final reason) => reason,
    _ => null,
  };
  // Use reason for UI behavior, e.g. 'invalid_email' or 'rate_limited'.
  // Use error.message for human-readable feedback.
}

// Push token registration (see "Push-уведомления (FCM)" below for the flow).
await client.registerPushToken(token: fcmToken, platform: 'android');
await client.unregisterPushToken(fcmToken);
```

## App version

Pass the version of your app so that events can be told apart by release. The
SDK has no dependency for reading it; with
[`package_info_plus`](https://pub.dev/packages/package_info_plus) added to your
app:

```dart
import 'package:package_info_plus/package_info_plus.dart';

final info = await PackageInfo.fromPlatform();

await client.init(Besh24Config(
  baseUrl: 'https://besh24.example.com/api/v1',
  siteKey: siteKey,
  appVersion: info.version, // sent as app_version, e.g. '2.4.1'
  appBuild: info.buildNumber, // sent as app_build, e.g. '317'
  // platform: 'ios' | 'android' is detected automatically.
));
```

The three fields go into every `POST /events` event and are fixed when the event
is created: an event queued offline before an app update keeps the old version.
Blank values and values longer than 32 characters are omitted.

## Offline tracking

Tracking methods return `Future<Result<void>>`. With the queue enabled, `Ok` means the SDK
accepted the event into local storage for delivery. HTTP acceptance may happen later.
A persistence failure returns `Err`. Use `offlineEventQueue: false` for direct
delivery, where `Ok` means HTTP success.

The queue uses the same `shared_preferences` dependency as identity storage and
survives app restarts. It stores a bounded snapshot for each API base and site.
Use one active client per API base and site in the app. Events are sent FIFO, up to
500 pending events and 72 hours by default. New events evict the oldest when the
queue fills. Retried `POST /events` requests retain the original `event_id` and
`ts`, so delivery after a lost response can be deduplicated by the server.

Network failures, timeouts, HTTP 408, 429 and 5xx are retried with exponential
backoff and jitter (about 2 seconds initially, capped at 5 minutes, with longer
server `Retry-After` delays honored). Other 4xx are discarded with a diagnostic
log. The SDK attempts delivery at startup, on app resume, after successful HTTP
requests and on the retry timer. Call `await client.flush()` to trigger an
attempt explicitly. It can complete with pending events still queued, for
example during a server rate limit. Call `client.dispose()` when retiring a client.

`trackSearchRedirect` is also queued because it records navigation statistics and
the endpoint deduplicates by `event_id`. Recommendations, search, instant
search, profile, push registration and restock subscriptions run directly.

```dart
await client.init(Besh24Config(
  baseUrl: 'https://example.com/api/v1',
  siteKey: siteKey,
  eventQueueLimit: 250,
  eventQueueTtl: const Duration(hours: 24),
));
final result = await client.trackView('SKU-1');
if (result.isOk) {
  // The event is accepted for delivery.
}
await client.flush();
```

## Methods

| Method | Endpoint | Notes |
| --- | --- | --- |
| `init(config)` | `GET /identity` | Builds the graph and bootstraps identity. |
| `ensureIdentity()` | `GET /identity` | Cached; runs at most once per instance. |
| `track(type, payload)` | `POST /events` | Generic; prefer the typed shortcuts. |
| `trackView` / `trackCategory` / `trackCart` / `trackRemoveFromCart` / `trackWish` / `trackRemoveWish` / `trackPurchase` / `trackSearch` | `POST /events` | Typed event helpers. |
| `trackRecommendationClick({block, itemId})` | `POST /events` | Click on a product inside a recommendation block; empty `block`/`itemId` is rejected locally. |
| `trackVisit()` | `POST /events` | Session start; no payload. |
| `trackPageOpen(path)` | `POST /events` | Opened a page. `path` is normalized locally (query/hash stripped, absolute URL reduced to its path); a path that's empty afterwards is rejected locally. Routes that carry secrets in the path (`reset-password`, `auth`, ...) are not reported, and `/smart-gifts/receive/<token>` is cut to `/smart-gifts/receive`. |
| `trackReview(itemId, {rating})` | `POST /events` | Left a review. `rating` must be `1`..`5`; an out-of-range value is dropped from the payload but the event is still sent. |
| `trackCheckoutStart({itemsCount, cartTotal})` | `POST /events` | Checkout started. Negative numbers are dropped. |
| `trackCheckoutStep(step, {stepIndex})` | `POST /events` | Moved to a checkout step (free-form, ≤64 chars). Empty `step` is rejected locally. |
| `trackCheckoutError({step, code, message})` | `POST /events` | Checkout error; `step`/`code` ≤64, `message` ≤200. Don't put user-entered data in `message`. |
| `trackPaymentError({orderId, method, code})` | `POST /events` | Payment error; `orderId` ≤200, `method`/`code` ≤64. |
| `trackOutOfStockOnAdd(itemId, {price})` | `POST /events` | Tried to add an out-of-stock product (in addition to, not instead of, `trackCart`). Empty `itemId` is rejected locally. |
| `trackCategoryFilter(categoryId, {filters, priceFrom, priceTo, sort})` | `POST /events` | Filters applied on a category listing. `filters`: name → values (≤20 × ≤20, ≤64 chars, reserved names dropped); empty map = reset. Empty `categoryId` is rejected locally. |
| `setProfile(input)` | `POST /profile` | Remembers `user_id`/`city_id`. A different `userId` than the current one (A → B) first rotates the identity (`POST /identity/rotate`), then sends the profile. |
| `logout()` | `POST /identity/rotate` | Rotates the anonymous identity, forgets `user_id`/`city_id`, drops queued events of the previous owner. Idempotent; `Err` on failure (tracking quarantined until the next `logout()`/`setProfile(userId)`). |
| `recommend(blockCode, …)` | `GET /recommendations` | `blockCode` → `besh24_block_id`. `extended: true` inlines catalog fields (price, availability, stock, ...) in `products`. |
| `recommendBatch(blocks, …)` | `POST /recommendations/batch` | N blocks in one round trip; results keyed by block code. |
| `search(query, …)` | `GET /search` | `query` → `q`. Accepts typed `sortMode` (`SearchSort`: relevance, price_asc, price_desc, new, discount_desc, rating_desc, popular; the raw `sort` string still works), `brandLimit`/`categoryLimit` (facet list caps, ≤300) and `paramFilters` (product characteristic name → selected values) to narrow by facets from a prior `SearchResult.paramFacets`. On success, read `SearchResult.redirectUrl` for the configured redirect, or `null` when absent or empty. |
| `trackSearchRedirect(query, url: url, cityId: cityId)` | `POST /search/redirect` | Call once when following an instant redirect without full search. The queue preserves the UUID across retries. |
| `searchInstant(query, cityId)` | `GET /search/instant` | `city_id` mandatory. |
| `subscribeRestock(input)` | `POST /subscriptions/restock` | Requires email or phone. |
| `setLang(lang)` | — | Changes the runtime default `lang` (`ru`/`kk`) used by `search`/`searchInstant` when no per-call override is given. Unsupported values are ignored. |
| `registerPushToken({token, platform, userId})` | `POST /push/tokens` | Idempotent upsert; safe to call again on `onTokenRefresh`. |
| `unregisterPushToken(token)` | `DELETE /push/tokens` | Revokes a token, e.g. on logout. |

See [`docs/contract-mapping.md`](docs/contract-mapping.md) for the full
method → endpoint → payload table, and [`docs/events.md`](docs/events.md) for
event payload shapes.

## Configuration

| `Besh24Config` field | Default | Purpose |
| --- | --- | --- |
| `baseUrl` | — (required) | Full API base incl. `/api/v1`. |
| `siteKey` | — (required) | Tenant key, sent as `X-Besh24-Site-Key` on every request. |
| `defaultCityId` | `'1'` | City used when a call omits `cityId`. |
| `source` | `'app'` | Analytics channel stamped on every event/query. |
| `appVersion` | — | App version, sent as `app_version` with every event. |
| `appBuild` | — | App build number, sent as `app_build` with every event. |
| `platform` | auto | `ios`/`android`, sent as `platform` with every event; not detected on web. |
| `lang` | `'ru'` | Search language (`ru`/`kk`), sent as `lang` on `search`/`searchInstant`; overridable per call. |
| `timeout` | `10s` | Per-request network timeout. |
| `sessionIdleTimeout` | `30m` | Idle window before the session id rotates. |
| `sendCookies` | `true` | Resend `besh24_aid`/`besh24_sid` on `GET /identity`. |

## Push-уведомления (FCM)

The SDK does **not** depend on `firebase_messaging` or integrate Firebase in
any way — it only exposes the two backend calls that register/revoke a
device's push token. Your app is responsible for obtaining the token from
Firebase and feeding it to the SDK:

```dart
import 'package:firebase_messaging/firebase_messaging.dart';

// 1. Get the current token from Firebase and register it with Besh24.
final token = await FirebaseMessaging.instance.getToken();
if (token != null) {
  await client.registerPushToken(
    token: token,
    platform: 'android', // or 'ios'
    userId: currentUserId, // optional, if the visitor is authenticated
  );
}

// 2. Firebase rotates tokens occasionally — re-register on refresh.
FirebaseMessaging.instance.onTokenRefresh.listen((newToken) {
  client.registerPushToken(token: newToken, platform: 'android');
});

// 3. On logout, revoke the token so the device stops receiving pushes tied
//    to the previous visitor.
await client.unregisterPushToken(token);
```

`registerPushToken` is an idempotent upsert on the backend, so calling it
again with the same token (e.g. on every app start) is safe. Both calls
follow the SDK's resilience contract — `Err` on failure, never throws.

## Why `package:http`?

The SDK's transport needs are a handful of GET/POST calls, and `http` ships an
official `MockClient` (`package:http/testing`) that makes request-shape
assertions trivial in tests. The transport is abstracted behind
`Besh24HttpClient`, so you can inject a `dio`-based implementation if you prefer
— pass it to `Besh24Client(httpClient: …)`.

## Error handling

Every call returns a `Result<T>` (`Ok` / `Err`). Failures are values:

```dart
final res = await client.recommend('popular');
switch (res) {
  case Ok(:final value):
    render(value.itemIds); // A successful response may contain zero matches.
  case Err(:final error):
    showFallback(error);
}
```

Use `instant.valueOrNull?.products`, `.categories`, `.queries` and `.brands` for autocomplete. Pass a server-issued signed identity to `setProfile(ProfileInput(identityToken: token))`.

## Development

```bash
flutter pub get
dart analyze
flutter test
dart format --output=none --set-exit-if-changed .
```

## License

MIT © Besh24 — see [LICENSE](LICENSE).
