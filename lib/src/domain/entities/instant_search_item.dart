/// A suggestion item from instant (autocomplete) search.
/// Common card attributes are typed. All wire attributes are available in [fields].
class InstantSearchItem {
  /// Creates an instant search item.
  const InstantSearchItem({
    required this.id,
    required this.name,
    required this.price,
    this.fields = const {},
    this.image,
    this.url,
  });

  /// Complete server card including pricing, stock and nested categories.
  final Map<String, Object?> fields;

  /// Product id.
  final String id;

  /// Display name.
  final String name;

  /// Price (city-specific).
  final num price;

  /// Image URL, if any (`image_url` on the wire).
  final String? image;

  /// Product page URL, if any.
  final String? url;
}

/// InstantSearchResult from the instant search response.
class InstantSearchResult {
  /// Creates an InstantSearchResult.
  const InstantSearchResult({
    required this.products,
    required this.categories,
    required this.queries,
    required this.brands,
    required this.searchQuery,
    required this.searchQueryOriginal,
    required this.productsTotal,
    required this.productsSource,
    required this.redirectUrl,
    required this.locations,
    required this.collections,
  });

  /// Server field `products`.
  final List<InstantSearchItem> products;

  /// Server field `categories`.
  final List<InstantCategory> categories;

  /// Server field `queries`.
  final List<InstantQuery> queries;

  /// Server field `brands`.
  final List<InstantBrand> brands;

  /// Server field `search_query`.
  final String searchQuery;

  /// Server field `search_query_original`.
  final String searchQueryOriginal;

  /// Server field `products_total`.
  final int productsTotal;

  /// Server field `products_source`.
  final String? productsSource;

  /// Server field `redirect.url`.
  final String? redirectUrl;

  /// Server field `locations`.
  final List<Object?> locations;

  /// Server field `collections`.
  final List<Object?> collections;
}

/// InstantCategory from the instant search response.
class InstantCategory {
  /// Creates an InstantCategory.
  const InstantCategory({
    required this.id,
    required this.name,
    required this.parent,
    required this.url,
    required this.urlHandle,
    required this.count,
  });

  /// Server field `id`.
  final String id;

  /// Server field `name`.
  final String name;

  /// Server field `parent`.
  final String? parent;

  /// Server field `url`.
  final String url;

  /// Server field `url_handle`.
  final String urlHandle;

  /// Server field `count`.
  final int count;
}

/// InstantQuery from the instant search response.
class InstantQuery {
  /// Creates an InstantQuery.
  const InstantQuery({
    required this.name,
    required this.url,
    required this.urlHandle,
    required this.score,
  });

  /// Server field `name`.
  final String name;

  /// Server field `url`.
  final String url;

  /// Server field `url_handle`.
  final String urlHandle;

  /// Server field `score`.
  final num score;
}

/// InstantBrand from the instant search response.
class InstantBrand {
  /// Creates an InstantBrand.
  const InstantBrand({
    required this.name,
    required this.url,
    required this.urlHandle,
    required this.count,
  });

  /// Server field `name`.
  final String name;

  /// Server field `url`.
  final String url;

  /// Server field `url_handle`.
  final String urlHandle;

  /// Server field `count`.
  final int count;
}
