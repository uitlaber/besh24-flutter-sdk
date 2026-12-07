/// Sort order accepted by `GET /search`.
enum SearchSort {
  /// Relevance (server default).
  relevance('relevance'),

  /// Price, ascending.
  priceAsc('price_asc'),

  /// Price, descending.
  priceDesc('price_desc'),

  /// Newest first.
  newest('new'),

  /// Largest discount first.
  discountDesc('discount_desc'),

  /// Highest rating first.
  ratingDesc('rating_desc'),

  /// Most popular first.
  popular('popular');

  const SearchSort(this.wire);

  /// Value sent in the `sort` query parameter.
  final String wire;
}
