import '../../core/result.dart';
import '../../domain/entities/instant_search_item.dart';
import '../../domain/entities/search_result.dart';
import '../../domain/repositories/search_repository.dart';
import '../datasources/besh24_remote_data_source.dart';
import '../datasources/offline_event_queue.dart';

/// [SearchRepository] mapping search/instant queries and response models.
class SearchRepositoryImpl implements SearchRepository {
  /// Creates the repository.
  SearchRepositoryImpl(this._remote, {OfflineEventQueue? queue})
      : _queue = queue;

  final Besh24RemoteDataSource _remote;
  final OfflineEventQueue? _queue;

  @override
  Future<Result<SearchResult>> search({
    required String query,
    required String cityId,
    required String source,
    String? anonymousId,
    String? userId,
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
    int? brandLimit,
    int? categoryLimit,
    Map<String, List<String>>? paramFilters,
  }) async {
    final res = await _remote.getSearch(
      {
        'q': query,
        'city_id': cityId,
        'source': source,
        'anonymous_id': anonymousId,
        'user_id': userId,
        'page': page?.toString(),
        'per_page': perPage?.toString(),
        'price_min': priceMin?.toString(),
        'price_max': priceMax?.toString(),
        'lang': lang,
        'sort': sort,
        'brand_limit': brandLimit?.toString(),
        'category_limit': categoryLimit?.toString(),
      },
      paramFilters: paramFilters,
      multiParams: {
        'brand': _merge(brand, brands),
        'category': _merge(category, categories),
      },
    );
    return res.map((m) => m.toEntity());
  }

  /// Merges the single value and its plural alias into one list without
  /// duplicates, dropping blanks (same semantics as the web shim).
  static List<String> _merge(String? single, List<String>? many) {
    final out = <String>[];
    for (final v in [if (single != null) single, ...?many]) {
      final t = v.trim();
      if (t.isNotEmpty && !out.contains(t)) out.add(t);
    }
    return out;
  }

  /// Records a redirect followed instead of full search.
  Future<Result<void>> redirect({
    required String query,
    required String url,
    required String cityId,
    required String eventId,
    required String source,
    required String anonymousId,
    String? userId,
  }) {
    final body = <String, Object?>{
      'q': query,
      'url': url,
      'event_id': eventId,
      'city_id': cityId,
      'source': source,
      'anonymous_id': anonymousId,
      if (userId != null) 'user_id': userId,
    };
    return _queue?.enqueue([body], redirect: true) ??
        _remote.postSearchRedirect(body);
  }

  @override
  Future<Result<InstantSearchResult>> instant({
    required String query,
    required String cityId,
    required String source,
    String? anonymousId,
    String? userId,
    int? limit,
    String? lang,
  }) async {
    return _remote.getInstant({
      'q': query,
      'city_id': cityId,
      'source': source,
      'anonymous_id': anonymousId,
      'user_id': userId,
      'limit': limit?.toString(),
      'lang': lang,
    });
  }
}
