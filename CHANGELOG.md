# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/) and the project adheres to
[Semantic Versioning](https://semver.org/).

## 0.17.0 — 2026-12-28

- Tracking events (`POST /events`) carry the optional top-level fields
  `app_version`, `app_build` and `platform`.
- Added optional `Besh24Config.appVersion`, `appBuild` and `platform`. Existing
  initialization code compiles unchanged. The SDK does not read the app version
  itself — pass it from the app. `platform` is detected as `ios`/`android` when
  omitted (never on web); an explicit value wins. Blank values and values longer
  than 32 characters are not sent; the event itself is still delivered.
- The fields are stamped when the event is created and stored with it in the
  offline queue, so an event delivered after an app update keeps the old
  version. Events queued by 0.16.0 are delivered unchanged, without the fields.

## 0.16.0 — 2026-12-21

- Added `client.logout()` (`Future<Result<void>>`): call it when the storefront
  user signs out. It rotates the anonymous identity via
  `POST /identity/rotate`, persists the new pair, forgets the current
  `userId`/`cityId`, and drops queued offline events of the previous owner so
  they are never sent under the new id. Idempotent (a repeat without an
  intermediate `setProfile` is a no-op) and never throws. On failure it returns
  `Err`, keeps the old identity and quarantines tracking until the next
  `logout()` or `setProfile(userId: …)`.
- `setProfile` now rotates the identity before `POST /profile` when the user id
  differs from the known current one (account switch A → B). The same user id,
  or the first user id of a guest, does not rotate. Rotation and profile
  updates are serialized, and requests issued during a rotation wait for it.
- Parity with the web shim: `action:logout`, `behavior:identity_transition_ordering`.

## 0.15.0 — 2026-12-17

- Added persistent offline tracking for events and search redirects, enabled by default.
  Retries preserve the original event ID and timestamp where the endpoint accepts one.
- Tracking still returns `Result<void>`. With the queue enabled, `Ok` means the
  event was accepted for delivery. Added queue configuration and `client.flush()`.
- Queue delivery retries on network failures, timeouts, 408, 429 and 5xx and honors
  `Retry-After`, using FIFO with a default 500-event limit and 72-hour TTL.

## 0.14.0 — 2026-12-17

- Added `trackSearchRedirect` for confirmed redirects from instant search.

## 0.13.2 — 2026-12-17

- Restock errors expose the server's rejection code in `ApiError.reason` and
  its localized text in `ApiError.message`. Local missing contact validation
  exposes `ValidationError.reason == 'missing_contact'`.

## 0.13.1 — 2026-12-16

- Full search exposes the server redirect as `SearchResult.redirectUrl`.
  The field is `null` when no usable URL is returned.

## 0.13.0 — 2026-12-14

### Breaking

- `recommend`, `recommendBatch`, `search` and `searchInstant` return `Err` for transport, timeout, HTTP and response decoding failures. A successful empty result remains `Ok`.
- `searchInstant` returns `Result<InstantSearchResult>`. Read the former product list from `products`. Categories, query suggestions, brands and response metadata are also available.

```dart
switch (await client.searchInstant(query)) {
  case Ok(:final value):
    renderSuggestions(value.products, value.categories, value.queries, value.brands);
  case Err(:final error):
    showFallback(error);
}
```

### Added

- `ProfileInput.identityToken` forwards the merchant-issued signed user ID in the profile request.

## 0.12.0 — 2026-12-07

### Added
- `search`: typed `sortMode` (`SearchSort` enum: relevance, price_asc,
  price_desc, new, discount_desc, rating_desc, popular). It takes precedence
  over the raw string `sort`, which keeps working.
- `search`: `brandLimit` / `categoryLimit` (integers >= 0, server ceiling
  300) cap the brand/category facet lists; negative values are dropped.
  Omitted parameters leave the request unchanged. Facet lists are never
  truncated on the client.

## 0.11.0 — 2026-10-20

### Added
- `category_filter` tracking event (parity with the web shim):
  `TrackEventType.categoryFilter` (wire `category_filter`) and
  `trackCategoryFilter(categoryId, {filters, priceFrom, priceTo, sort})`.
  `categoryId` is required (empty → `Err(ValidationError)` without a request).
  `filters` is name → values: strings trimmed and capped at 64, blanks and the
  reserved names `__proto__`/`constructor`/`prototype` dropped, at most 20
  parameters and 20 values each; an empty map is valid (filter reset).
  Negative/non-finite prices and a blank `sort` are dropped. No PII.

## 0.10.0 — 2026-10-17

### Added
- Five checkout tracking events (parity with the web shim, J2 contract):
  `TrackEventType.checkoutStart` / `checkoutStep` / `checkoutError` /
  `paymentError` / `outOfStockOnAdd` (wire `checkout_start`, `checkout_step`,
  `checkout_error`, `payment_error`, `out_of_stock_on_add`) and typed methods
  `trackCheckoutStart({itemsCount, cartTotal})`,
  `trackCheckoutStep(step, {stepIndex})`,
  `trackCheckoutError({step, code, message})`,
  `trackPaymentError({orderId, method, code})`,
  `trackOutOfStockOnAdd(itemId, {price})`.
  Payload is a strict whitelist: strings trimmed and capped (64; `message` and
  `order_id`/`item_id` 200), numbers must be non-negative (invalid ones are
  dropped), no PII is accepted. `step` and `itemId` are required — an empty
  value returns `Err(ValidationError)` without a request.

## 0.9.0 — 2026-10-07

### Added
- `recommend`: array context `itemIds` (alias `cartItemIds`), `categoryIds`
  and `searchQuery` (for `search_also_bought` blocks). Arrays are sent as
  comma-joined lists; blank values are dropped and nothing is sent for an
  empty list. `RecommendationBlockRequest` gains the `cartItemIds` alias and
  `recommendBatch` now drops blank ids from `itemIds`/`categoryIds`.
- `search`: multi-value `brands` and `categories`. They are merged with the
  single `brand`/`category` (no duplicates, blanks dropped); several values
  are sent as a repeated query key, one value as a plain scalar. Existing
  `brand`/`category` calls are unchanged.

### Changed
- `trackPageOpen` now follows the same route rule table as the web SDK: the
  path is normalized (absolute URL reduced to its path, query/hash cut,
  repeated slashes collapsed, leading `/` ensured); routes carrying secrets
  (`reset-password`, `auth`, ... as a path segment) are not reported at all
  — the call returns `Ok` without a request; `/smart-gifts/receive/<token>`
  is cut to `/smart-gifts/receive`.

## 0.8.0 — 2026-09-10

### Added
- Three tracking events added by the S2 contract change: `visit`, `page_open`,
  `review`.
  - `Besh24Client.trackVisit({cityId})` — session start, empty payload.
  - `Besh24Client.trackPageOpen(path, {cityId})` — opened a page. `path` has
    any query string/hash stripped locally before sending; if the result is
    empty, returns `Err(ValidationError)` without a request, mirroring the
    server's own rejection rule.
  - `Besh24Client.trackReview(itemId, {rating, cityId})` — left a review.
    `rating` must be `1`..`5`; an out-of-range value is dropped from the
    payload but the event is still sent, matching the web shim's behavior.

## 0.7.0 — 2026-09-06

### Added
- `Besh24Client.trackRecommendationClick({block, itemId, cityId})` and the
  `recommendation_click` event type — a click on a product inside a
  recommendation block, feeding the block's click statistics. `block` is the
  identifier passed to `recommend`, `item_id` the clicked product. An empty or
  blank `block`/`itemId` returns `Err(ValidationError)` without a request,
  mirroring the web shim.

## 0.6.0 — 2026-08-25

### Added
- `SearchResult` gained typed facet fields, parsed from `GET /api/v1/search`'s
  `facets`: `brandFacets` (`List<SearchBrandFacet>`), `categoryFacets`
  (`List<SearchCategoryFacet>`, now id/parent/url-aware, not just a name),
  `priceRangeMin`/`priceRangeMax`/`priceMedian`, `priceRanges`
  (`List<SearchPriceRangeBucket>`), and `paramFacets`
  (`List<SearchParamFacet>` — product characteristics with per-value counts,
  optional priority and numeric range). The raw `facets` map is kept
  unchanged as an escape hatch. New entities: `SearchBrandFacet`,
  `SearchCategoryFacet`, `SearchPriceRangeBucket`, `SearchParamFacet`.
- `Besh24Client.search(..., paramFilters: {...})`: narrows full-page search
  by product characteristic (name → selected values, OR within one name,
  AND across names), sent as repeated `filters[<name>]` query keys —
  mirrors the backend's characteristic filter contract (Besh24-293). Use a
  prior `SearchResult.paramFacets` entry's `name` as the key.

### Changed
- Re-verified against a live backend response that an empty `itemIds` from
  `recommend`/`recommendBatch` remains a normal, successful result (no
  server-side padding) — doc comments and `docs/contract-mapping.md` already
  reflected this from 0.5.0; unchanged in this release.

## 0.5.0 — 2026-08-25

### Added
- `Besh24Client.recommend(..., extended: true)`: opts into the backend's
  `extended` recommendations mode, inlining catalog fields (`price`,
  `oldPrice`, `discountPercent`, `available`, `fromDc`, `stock`, `rating`,
  `imageUrl`, ...) for every recommended product directly in the response's
  `products` map — no second lookup call needed. Fields are city-aware,
  resolved against the request's `city_id`. New entity
  `RecommendationEnrichedItem`. `RecommendationResult` gained `title`, `url`
  and `products` fields (all additive/optional).
- `Besh24Client.recommendBatch(blocks, {cityId, extended})`: resolves N
  recommendation blocks in a single `POST /recommendations/batch` round
  trip instead of N calls to `recommend` — the path the web frontend already
  uses for pages with several recommendation widgets. New entities
  `RecommendationBlockRequest` and `RecommendationBatchResult`.
- `Besh24Client.search(..., sort: ...)`: forwards the backend's `sort` query
  param (`relevance` (default), `price_asc`, `price_desc`, `new`), previously
  unreachable from the SDK.

### Changed
- Documented that an empty or short `itemIds`/`items` list from `recommend`,
  `recommendBatch` or `search` is a normal, successful result — the backend
  no longer pads recommendation blocks out to the requested limit. This was
  already the SDK's runtime behavior (it never treated an empty list as an
  error); this release makes the contract explicit in doc comments and
  `docs/contract-mapping.md`.

## 0.4.1 — 2026-07-16

### Changed
- Removed references to a specific client host/name from examples and docs
  (README, getting-started guide, example app, doc comments); replaced with
  the neutral `https://besh24.example.com` placeholder.

## 0.4.0 — 2026-07-16

### Added
- `Besh24Client.registerPushToken({token, platform, userId})`: registers a
  device FCM push token via `POST /push/tokens`. Idempotent upsert on the
  backend, safe to call again (e.g. on `onTokenRefresh`). Returns `Err` on
  failure, never throws.
- `Besh24Client.unregisterPushToken(token)`: revokes a push token via
  `DELETE /push/tokens`, e.g. on logout.
- The SDK does **not** integrate Firebase — the host app obtains the token from
  `FirebaseMessaging` and passes it through as a string. See the README's
  "Push-уведомления (FCM)" section for the full flow.
- `Besh24HttpClient.delete(...)`: new transport method backing the above
  (implemented on `HttpBesh24HttpClient`; custom transports must add it).

## 0.3.0 — 2026-07-14

### Added
- `Besh24Client.setLang(String lang)`: changes the runtime default search
  language (`ru`/`kk`) without re-creating the client. Unsupported values are
  ignored. `Besh24Client.lang` exposes the current effective value. Per-call
  `lang` overrides on `search`/`searchInstant` still take precedence.

## 0.2.0 — 2026-07-14

### Added
- `Besh24Config.siteKey` (required): sent as `X-Besh24-Site-Key` on every
  outbound request, resolving the multi-tenant contract on the public
  `/api/v1/*` endpoints.
- `Besh24Config.lang` (default `ru`): sent as the `lang` query parameter on
  `search`/`searchInstant`. `Besh24Client.search`/`searchInstant` accept an
  optional per-call `lang` override.

## 0.1.0 — 2026-07-14

Initial release.

### Added
- `Besh24Client` facade with `init`, `ensureIdentity`, `track` (+ typed
  shortcuts `trackView` / `trackCategory` / `trackCart` / `trackRemoveFromCart`
  / `trackWish` / `trackRemoveWish` / `trackPurchase` / `trackSearch`),
  `setProfile`, `recommend`, `search`, `searchInstant`, `subscribeRestock`.
- Anonymous identity bootstrap over `GET /identity`, persisted via
  `shared_preferences`, with session rotation after a configurable idle window
  and cookie replay to reuse the anonymous id across launches.
- `source` analytics channel (free-form string, default `app`) stamped into
  every event body and sent as the `source` query parameter on
  recommend/search/instant.
- Clean-architecture layering (domain / data / core), `Result`-based error
  handling, and full dependency injection.
- Resilience contract: no public method throws for a server/transport failure;
  recommend/search/instant degrade to empty results, per-request timeouts.
- Example app and documentation (`docs/`).
