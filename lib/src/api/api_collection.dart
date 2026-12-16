import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../realtime/resource_watch.dart';
import 'api_helpers.dart';
import 'api_holders.dart';
import 'api_model.dart';
import 'api_query.dart';
import 'base_model.dart';
import 'data_availability.dart';
import 'local_writes.dart';
import 'list_sort.dart';
import 'pagination_result.dart';
import 'read_cache.dart';

/// The rows of a model, read a page at a time and followed as they change.
///
/// Its writes, [updateItem], [deleteItem] and [createItem], show before the
/// server answers, on every holder of the record ([LocalWrites]); the echo of
/// its own write is not read.
class ApiCollection<T extends BaseModel<T>> extends ChangeNotifier
    with DataAvailabilityState<T>, LocalWrites<T>
    implements ApiHolder, ActiveHolder {
  ApiCollection(
    this.api, {
    dynamic fields,
    dynamic orderBy,
    this._limit,
    bool autoRefreshOnChange = true,
    this.refreshDelay = const Duration(milliseconds: 250),
    this._watchFields,
    bool Function(ResourceChangedEvent event)? where,
    this.cacheKey,
    this.staleAfter = const Duration(minutes: 5),
  }) : _configFields = fields,
       _configOrderBy = orderBy {
    if (autoRefreshOnChange) {
      // Its own collapse rather than the watch's: a delete removes its row at
      // once instead of after the burst.
      _watch = watchResource(
        api,
        _onResourceChanged,
        where: where,
        refreshDelay: Duration.zero,
      );
      followPatches();
    }

    listenAvailability();
  }

  /// Tells "not provided" from "set to null" in [refine].
  static const Object _unset = Object();

  @override
  final ApiModel<T> api;
  final dynamic _configFields;
  final dynamic _configOrderBy;

  /// What a write has to touch for these rows to be worth re-reading, as the
  /// holder declares it:
  ///
  /// - `true` — whatever [fields] asks for, which is the usual case: a list
  ///   that reads what it shows depends on what it reads.
  /// - a list of names — for a holder reading more than it depends on. A model
  ///   replicated in part comes back with a null column for anything left out
  ///   of the read, so a field is often carried for the mirror alone and is no
  ///   reason to go back to the server.
  /// - null — every write re-reads, which is the safe answer.
  final Object? _watchFields;

  /// [_watchFields] resolved. Empty stands for everything, which is what
  /// [ResourceChangedEvent.touches] makes of a holder that declared nothing.
  List<String> get _watched {
    final declared = _watchFields;

    if (declared == true) {
      return ApiHelpers.encodeFields(fields)
          .split(',')
          .where((one) => one.isNotEmpty)
          .toList();
    }

    return declared is Iterable<String> ? declared.toList() : const [];
  }

  /// The key the rows last read are kept under ([ReadCache]), for
  /// [loadCached] to show them at once; null keeps nothing. The query is
  /// added to it: name in it whom the rows are read for.
  final String? cacheKey;

  /// How old the kept rows may be before [loadCached] reads them again.
  final Duration staleAfter;

  /// The rows last written to the [ReadCache], not to be written again.
  List<T>? _kept;

  /// How long a burst of writes is collapsed before the rows re-read.
  ///
  /// A field saved on a timer fires one event per tick, and re-reading the
  /// whole loaded range on each of them was a request per keystroke settled.
  /// The same collapse [GroupedApiCollection] already runs on its buckets.
  final Duration refreshDelay;

  ResourceWatch? _watch;
  Timer? _refresh;
  int _writing = 0;

  /// The changes heard while the collection wrote: read once it is over.
  final _owed = <ResourceChangedEvent>[];

  /// How many reads were sent, and the count each row taken out left at: a
  /// read sent before still answers with it.
  int _reads = 0;
  final _leftAt = <Object?, int>{};

  /// The rows a burst of updates asks to read again, alone.
  final _rowsToRead = <Object?>{};
  Timer? _rowsRefresh;

  /// Whether its screen can be seen: off screen, what changes is owed as one
  /// read when it is shown again.
  @override
  bool get active => _watch?.active ?? true;

  @override
  set active(bool value) => _watch?.active = value;

  List<T> _items = [];
  bool _isLoading = false;
  bool _isLoadingMore = false;
  bool _loaded = false;
  Object? _error;
  bool _disposed = false;

  /// Whether the collection already holds loaded data. A screen can read this
  /// before [load] to decide whether to play its entry animation (skip it when
  /// the collection — kept alive by a durable holder — is already populated).
  @override
  bool get isLoaded => _loaded;

  /// Last known scroll offset of the list bound to this collection. The screen
  /// wires its [ScrollController] to it (initialScrollOffset + a listener that
  /// writes back). It survives navigation with the collection instance, so the
  /// scroll position is restored without any global cache.
  double scrollOffset = 0;

  ListQuery? _query;
  int? _limit;
  int _page = 1;

  /// First page of the rows held, [page] being the last: the page a read put in
  /// place of the rows ([setPage], [nextPage], [previousPage]), 1 when they run
  /// from the start ([loadThroughPage], a seed). [loadMore] only moves [page].
  /// The range a silent re-read reads again.
  int _firstPage = 1;
  int _total = 0;
  int _totalPages = 0;
  ListSort _sort = ListSort.empty;

  /// Bumped by every read that replaces the list. A response carrying an older
  /// generation lost the race — typing in a search field fires one request per
  /// keystroke, and the last one to *answer* is not the last one asked.
  int _generation = 0;

  @override
  bool get hasData => _items.isNotEmpty;

  @override
  void notifyAvailability() => _safeNotify();

  /// True when the read settled and brought nothing back: an empty state is
  /// honest here, unlike [requiresConnection]. Pair it with [isIncomplete] to
  /// soften the wording when the mirror only holds part of the model.
  bool get isEmpty =>
      !hasData &&
      (availability == DataAvailability.live ||
          availability == DataAvailability.cached);

  List<T> get items => _items;
  @override
  bool get isLoading => _isLoading;
  bool get isLoadingMore => _isLoadingMore;
  @override
  Object? get error => _error;
  int get page => _page;

  /// First page of the rows held, [page] being the last.
  int get firstPage => _firstPage;

  int get total => _total;
  int get totalPages => _totalPages;
  int? get limit => _limit;
  bool get hasNextPage => _page < _totalPages;
  bool get hasPreviousPage => _page > 1;
  bool get hasMore => hasNextPage;

  /// Ordering the header is driving, empty when the server's own default
  /// applies. Only [sortBy] and [cycleSort] set it: an `orderBy` passed to
  /// [refine] or [load] bypasses the header and clears it.
  ListSort get sort => _sort;

  /// Effective request parts, each falling back to what the constructor
  /// declared. Read by every fetch path so a refine on one of them cannot drop
  /// the others.
  dynamic get fields => _query?.fields ?? _configFields;
  dynamic get orderBy => _query?.orderBy ?? _configOrderBy;
  dynamic get filter => _query?.filter;
  Map<String, String>? get params => _query?.params;

  @override
  T? byId(Object? id) {
    for (final e in _items) {
      if (e.id == id) return e;
    }
    return null;
  }

  /// [load] from the rows last read for [query] under [cacheKey]: shown at
  /// once, without a loader, and read again only once older than
  /// [staleAfter], or when [force]d. Without a cacheKey, or anything kept,
  /// a plain [load].
  Future<bool> loadCached({ListQuery? query, bool force = false}) async {
    final key = _cacheKeyOf(query);
    final kept = key == null
        ? null
        : ReadCache.peek(key) ?? await ReadCache.read(key);
    final value = kept?.value;

    if (kept == null || value is! Map || value['items'] is! List) {
      return load(query: query);
    }

    final seed = <T>[
      for (final row in value['items'] as List)
        if (row is Map) api.fromJson(Map<String, dynamic>.from(row)),
    ];
    _kept = seed;

    return load(
      query: query,
      seed: seed,
      seedTotal: value['total'] is int ? value['total'] as int : null,
      reread: force || kept.isStale(staleAfter),
    );
  }

  String? _cacheKeyOf(ListQuery? query) {
    final key = cacheKey;

    return key == null
        ? null
        : '$key:${jsonEncode([ApiHelpers.encodeFields(query?.fields), query?.filter, query?.orderBy, query?.size ?? query?.limit])}';
  }

  @override
  void notifyListeners() {
    _keep();
    super.notifyListeners();
  }

  void _keep() {
    final key = _cacheKeyOf(_query);

    if (key == null || !_loaded || _isLoading || identical(_items, _kept)) {
      return;
    }

    _kept = _items;
    unawaited(
      ReadCache.write(key, {
        'items': [for (final row in _items) row.toJson()],
        'total': _total,
      }),
    );
  }

  /// Reads the first page of [query].
  ///
  /// A [seed] is the rows the caller already holds, [seedTotal] their total
  /// when it is more than the rows: they are shown at once, without a loader,
  /// then the range they cover is read again silently unless [reread] is false.
  Future<bool> load({
    ListQuery? query,
    List<T>? seed,
    int? seedTotal,
    bool reread = true,
  }) async {
    _query = query;
    _sort = ListSort.empty;
    _loaded = true;
    final size = query?.size ?? query?.limit;
    if (size != null) _limit = size;

    if (seed != null) {
      final pageSize = _limit;

      _generation++;
      _items = seed;
      _total = seedTotal ?? seed.length;
      _page = pageSize != null && pageSize > 0 && seed.length > pageSize
          ? (seed.length / pageSize).ceil()
          : 1;
      _firstPage = 1;
      _totalPages = pageSize != null && pageSize > 0
          ? (_total / pageSize).ceil()
          : (_total > 0 ? 1 : 0);
      _isLoading = false;
      _error = null;
      resolveRead(fromCache: false);
      _safeNotify();

      if (reread) {
        await _refreshLoadedRange();
      } else {
        await resolveModelFacts();
      }

      return true;
    }

    return _fetch(1, append: false);
  }

  /// Loads pages 1..[page] in a single request (offset 0, limit = pageSize ×
  /// page) so a screen can restore its previous pagination depth — and thus its
  /// scroll position — at once. Falls back to a normal first-page load when the
  /// page size is unknown or [page] <= 1.
  ///
  /// A [query] replaces the current one; without it the collection keeps the
  /// parts it already had.
  Future<bool> loadThroughPage(int page, {ListQuery? query}) {
    if (query != null) {
      _query = query;
      _sort = ListSort.empty;
      final size = query.size ?? query.limit;
      if (size != null) _limit = size;
    }

    _loaded = true;

    return _fetch(page, append: false, through: true);
  }

  /// Changes part of the query and re-reads from [page] (first page by
  /// default), in a single request: an argument left out keeps its current
  /// value, passing null clears it.
  ///
  /// What is on screen — items, total, availability — stays until the response
  /// lands, so a filter typed letter by letter does not blink through an empty
  /// list.
  Future<bool> refine({
    Object? filter = _unset,
    Object? orderBy = _unset,
    Object? fields = _unset,
    Object? limit = _unset,
    Object? params = _unset,
    ListSort? sort,
    int? page,
  }) {
    if (sort != null) {
      // Both in one request: restoring a filter and an ordering from a URL must
      // not cost two reads, and the intermediate one would show the wrong order.
      _sort = sort;
      orderBy = sort.isEmpty ? null : sort.toOrderBy();
    } else if (!identical(orderBy, _unset)) {
      _sort = ListSort.empty;
    }

    return _refine(
      filter: filter,
      orderBy: orderBy,
      fields: fields,
      limit: limit,
      params: params,
      page: page,
    );
  }

  /// Applies [sort] as the ordering and returns to the first page — a new
  /// ordering makes the current page number meaningless. An empty sort sends no
  /// `order_by` at all, which is how the server is asked for its own default.
  Future<bool> sortBy(ListSort sort) {
    _sort = sort;

    return _refine(orderBy: sort.isEmpty ? null : sort.toOrderBy());
  }

  /// Advances [field]'s ordering phase, as a click on its column header does
  /// (see [ListSort.cycle]).
  Future<bool> cycleSort(String field, {bool additive = false}) =>
      sortBy(_sort.cycle(field, additive: additive));

  Future<bool> _refine({
    Object? filter = _unset,
    Object? orderBy = _unset,
    Object? fields = _unset,
    Object? limit = _unset,
    Object? params = _unset,
    int? page,
  }) {
    _query = ListQuery(
      fields: identical(fields, _unset) ? _query?.fields : fields,
      orderBy: identical(orderBy, _unset) ? _query?.orderBy : orderBy,
      filter: identical(filter, _unset) ? _query?.filter : filter,
      params: identical(params, _unset)
          ? _query?.params
          : params as Map<String, String>?,
    );

    if (!identical(limit, _unset)) {
      _limit = limit as int?;
    }

    _loaded = true;

    return _fetch(page ?? 1, append: false, through: (page ?? 1) > 1);
  }

  @override
  Future<bool> reload() => _fetch(1, append: false);

  /// Reads pages [from] to [to] in one request, in place of the rows held:
  /// one page, every page up to one, or the pages held read again
  /// ([firstPage] to [page]). A [query] replaces the current one, its size
  /// setting the page size. Without a known page size, page [from] alone is
  /// read.
  Future<bool> readPages(int from, int to, {ListQuery? query}) {
    if (query != null) {
      _query = query;
      _sort = ListSort.empty;
      final size = query.size ?? query.limit;
      if (size != null) _limit = size;
    }

    _loaded = true;

    return _fetch(to, append: false, from: from);
  }

  /// Forgets the rows, as a collection never read: a read in flight lands
  /// nowhere, and a change announced before the next read reads nothing.
  void reset() {
    _generation++;
    _refresh?.cancel();
    _items = [];
    _total = 0;
    _totalPages = 0;
    _page = 1;
    _firstPage = 1;
    _loaded = false;
    _isLoading = false;
    _isLoadingMore = false;
    _error = null;
    _safeNotify();
  }

  /// Applies a new item order in place (optimistic reorder) — no fetch, no
  /// loading state. Pair it with a server resequence; the follow-up refresh
  /// returns the same order, so the list does not flicker or jump back.
  void reorder(List<T> ordered) {
    for (final row in ordered) {
      _leftAt.remove(row.id);
    }

    _items = ordered;
    _safeNotify();
  }

  /// Drops the row [id] and adjusts the totals, without a request — what a
  /// `deleted` event costs when the collection is told about it rather than
  /// re-reading its page. Returns whether the collection held that row.
  bool removeLocal(Object? id) {
    _leftAt[id] = _reads;

    final before = _items.length;
    _items = _items.where((e) => e.id != id).toList();

    if (_items.length == before) {
      return false;
    }

    if (_total > 0) _total -= 1;

    if (_limit != null && _limit! > 0) {
      _totalPages = (_total / _limit!).ceil();
    }

    _safeNotify();

    return true;
  }

  /// Puts [item] in place of the row holding its id, or adds it at the start
  /// when [prepend] is set and at the end otherwise, without a request: what a
  /// row that arrived whole costs, a message pushed by another device for one.
  /// Returns whether the row is new to the collection.
  @override
  bool upsertLocal(T item, {bool prepend = false}) {
    _leftAt.remove(item.id);

    final index = _items.indexWhere((e) => e.id == item.id);

    if (index != -1) {
      _items = [..._items]..[index] = item;
      _safeNotify();

      return false;
    }

    _items = prepend ? [item, ..._items] : [..._items, item];
    _total += 1;

    if (_limit != null && _limit! > 0) {
      _totalPages = (_total / _limit!).ceil();
    }

    _safeNotify();

    return true;
  }

  /// Takes the row [id] out, giving what puts it back at its place.
  @override
  VoidCallback? takeLocal(Object? id) {
    final index = _items.indexWhere((e) => e.id == id);

    if (index == -1) {
      return null;
    }

    final item = _items[index];

    removeLocal(id);

    return () {
      if (_disposed || byId(id) != null) {
        return;
      }

      _leftAt.remove(id);
      _items = [..._items]..insert(index.clamp(0, _items.length), item);
      _total += 1;

      if (_limit != null && _limit! > 0) {
        _totalPages = (_total / _limit!).ceil();
      }

      _safeNotify();
    };
  }

  @override
  dynamic get writeFields => fields;

  /// Runs [write], whose echo the rows read once it is over, a single time
  /// however many writes ran meanwhile.
  @override
  Future<R> writing<R>(Future<R> Function() write) async {
    _writing += 1;

    try {
      return await write();
    } finally {
      // An api hands what a write announces to the bus on a timer, once the
      // write returned to its caller: the changes are read again after it.
      Timer.run(() {
        _writing -= 1;

        if (_writing == 0 && _owed.isNotEmpty && !_disposed) {
          final owed = [..._owed];

          _owed.clear();
          owed.forEach(hear);
        }
      });
    }
  }

  /// Reads the row [id] with the fields of this collection, without putting it
  /// in place: a row announced by its id alone (a push from another device)
  /// then goes through [upsertLocal], or through an animated insertion.
  Future<T> readItem(Object id) => api.get(
    id,
    options: fields == null ? null : FieldsOptions(fields: fields),
  );

  /// Tells the collection it reads again on its own: what it heard so far, and
  /// the writes of this instance announced on the next timer, are answered by
  /// that read.
  void caughtUp() => _watch?.caughtUp();

  /// Re-reads the loaded range without a loading state, keeping the current
  /// rows if it fails. The refresh path of a holder driven from outside (a
  /// mutation elsewhere, connectivity coming back).
  Future<void> refreshQuietly() => _refreshLoadedRange();

  /// Hears [event] as the watch of the collection does: what a holder of
  /// these rows, which watches for them, hands on.
  void hear(ResourceChangedEvent event) => unawaited(_onResourceChanged(event));

  Future<void> _onResourceChanged(ResourceChangedEvent event) async {
    if (!_loaded || _disposed) return;

    if (_writing > 0) {
      _owed.add(event);

      return;
    }
    // A delete naming no record, a truncated one, has no row to remove. One
    // outside the loaded range still moves the total, a count read on a single
    // row for one, so a partial collection reads its range again.
    if (event.type == ResourceChangeType.deleted && event.id != null) {
      if (removeLocal(event.id) || _items.length >= _total) {
        return;
      }
    } else if (!event.touches(_watched)) {
      // A write that touched nothing these rows depend on is news to somebody
      // else. Only what the holder declared counts: what it reads says nothing
      // about what would change on screen.
      return;
    }

    if (_readsRowAlone(event)) {
      _rowsToRead.add(event.id);
      _rowsRefresh?.cancel();
      _rowsRefresh = Timer(refreshDelay, () => unawaited(_refreshRows()));

      return;
    }

    _scheduleRefresh();
  }

  /// Whether [event] changes a row held without moving it among the others:
  /// an update naming it whose columns leave the order alone. Anything else, a
  /// row appearing, columns nobody named, reads the whole range again.
  bool _readsRowAlone(ResourceChangedEvent event) {
    final moved = event.fields;

    if (event.type != ResourceChangeType.updated ||
        event.id == null ||
        moved == null ||
        moved.isEmpty ||
        byId(event.id) == null) {
      return false;
    }

    final ordered = ApiHelpers.orderFieldsOf(orderBy);

    return !moved.any((field) => ordered.contains(field.split('.').first));
  }

  void _scheduleRefresh() {
    _rowsRefresh?.cancel();
    _rowsToRead.clear();
    _refresh?.cancel();
    _refresh = Timer(refreshDelay, () => unawaited(_refreshLoadedRange()));
  }

  /// Reads again the rows a burst of updates named, alone, under the filter of
  /// the collection: a row it no longer holds leaves.
  Future<void> _refreshRows() async {
    final ids = [..._rowsToRead];

    _rowsToRead.clear();

    if (_disposed || ids.isEmpty) return;

    final generation = _generation;
    final sent = ++_reads;

    try {
      final result = await api.list(
        query: ListQuery(
          fields: fields,
          filter: ApiHelpers.withRule(filter, ['id', 'in', ids]),
          params: params,
          limit: ids.length,
        ),
      );

      if (_disposed || generation != _generation) return;

      final read = {for (final row in result.items) '${row.id}': row};

      for (final id in ids) {
        if (_leftSince(sent, id)) continue;

        final row = read['$id'];

        if (row == null) {
          removeLocal(id);
        } else {
          upsertLocal(row);
        }
      }
    } catch (_) {
      // A row that failed to read keeps what it showed: the next change reads
      // it again.
    }
  }

  Future<void> _refreshLoadedRange() async {
    if (_disposed) return;
    final pageSize = _limit;
    final generation = _generation;
    final sent = ++_reads;
    try {
      final result = await api.list(
        query: ListQuery(
          fields: fields,
          orderBy: orderBy,
          filter: filter,
          params: params,
          limit: pageSize != null ? pageSize * (_page - _firstPage + 1) : null,
          offset: pageSize != null ? pageSize * (_firstPage - 1) : 0,
        ),
      );
      if (_disposed || generation != _generation) return;
      _items = _rowsOf(result, sent);
      _total = result.total - (result.items.length - _items.length);
      _totalPages = _pagesOf(result, pageSize);
      _error = null;
      resolveRead(fromCache: result.fromCache);
      await resolveModelFacts();
      _safeNotify();
    } catch (_) {
      // A silent refresh that fails leaves the availability alone: what is on
      // screen did not change, and claiming a missing connection while showing
      // rows would contradict requiresConnection.
    }
  }

  /// Silently re-reads the loaded range — the recovery path when connectivity
  /// comes back on a collection that fell back to the mirror or found nothing
  /// to fall back on.
  @override
  Future<void> healAvailability() async {
    if (!_loaded || _disposed || _isLoading || _isLoadingMore) return;
    await _refreshLoadedRange();
  }

  Future<bool> setPage(int page) => _fetch(page, append: false);

  Future<bool> nextPage() =>
      hasNextPage ? _fetch(_page + 1, append: false) : Future.value(false);

  Future<bool> previousPage() =>
      hasPreviousPage ? _fetch(_page - 1, append: false) : Future.value(false);

  /// Whether the row [id] was taken out since the [read]th read was sent.
  bool _leftSince(int read, Object? id) => (_leftAt[id] ?? -1) >= read;

  /// The rows [result] holds, without those taken out since its read was sent.
  List<T> _rowsOf(PaginationResult<T> result, int sent) => [
    for (final row in result.items)
      if (!_leftSince(sent, row.id)) row,
  ];

  /// How many pages [result] makes, counted from its total and the page size,
  /// the one asked for or the one it answers with, as the data iterator
  /// counts; what it says otherwise.
  static int _pagesOf(PaginationResult<dynamic> result, int? pageSize) {
    final size = pageSize != null && pageSize > 0 ? pageSize : result.limit;

    return size > 0 ? (result.total / size).ceil() : result.totalPages;
  }

  Future<bool> loadMore() {
    if (_isLoadingMore || _isLoading || !hasNextPage) {
      return Future.value(false);
    }
    return _fetch(_page + 1, append: true);
  }

  Future<bool> setLimit(int? limit) {
    _limit = limit;
    return _fetch(1, append: false);
  }

  /// Reads one page, or the pages [from] to [page] at once: [through] reads
  /// them from the first (see [loadThroughPage]). Several pages need the page
  /// size, without which [from] alone is read.
  Future<bool> _fetch(
    int page, {
    required bool append,
    bool through = false,
    int? from,
  }) async {
    final pageSize = _limit;
    final first = from ?? (through ? 1 : page);
    final spansPages = first < page && pageSize != null && pageSize > 0;
    // Without a known page size there is no offset to compute, so a read of
    // several pages can only be the first of them.
    final target = spansPages || first == page ? page : first;

    if (append) {
      _isLoadingMore = true;
    } else {
      _isLoading = true;
      // The rows read anew make a quiet refresh waiting to run pointless.
      _refresh?.cancel();
      _refresh = null;
    }

    final generation = append ? _generation : ++_generation;
    final sent = ++_reads;
    _error = null;
    beginRead();
    _safeNotify();
    try {
      final result = await api.list(
        query: spansPages
            ? _rangeQuery(first, target, pageSize)
            : _pageQuery(target),
      );
      if (_disposed || generation != _generation) return false;
      _page = target;
      if (!append) _firstPage = spansPages ? first : target;
      final rows = _rowsOf(result, sent);
      _total = result.total - (result.items.length - rows.length);
      if (spansPages) {
        _totalPages = (result.total / pageSize).ceil();
      } else {
        _totalPages = _pagesOf(result, pageSize);
        if (result.limit > 0) _limit = result.limit;
      }
      if (append) {
        final existingIds = {for (final e in _items) e.id};
        _items = [..._items, ...rows.where((e) => !existingIds.contains(e.id))];
      } else {
        _items = rows;
      }
      resolveRead(fromCache: result.fromCache);
      return true;
    } catch (e) {
      if (_disposed || generation != _generation) return false;
      _error = e;
      failRead(e);
      return false;
    } finally {
      // A response that lost the race leaves every bit of state to the read
      // that superseded it, the loading flag included: that one is still in
      // flight and owns it.
      if (!_disposed && generation == _generation) {
        await resolveModelFacts();
        if (append) {
          _isLoadingMore = false;
        } else {
          _isLoading = false;
        }
        _safeNotify();
      }
    }
  }

  ListQuery _pageQuery(int page) => ListQuery(
    fields: fields,
    orderBy: orderBy,
    filter: filter,
    params: params,
    limit: _limit,
    offset: _limit != null ? (page - 1) * _limit! : null,
  );

  ListQuery _rangeQuery(int first, int last, int pageSize) => ListQuery(
    fields: fields,
    orderBy: orderBy,
    filter: filter,
    params: params,
    limit: pageSize * (last - first + 1),
    offset: pageSize * (first - 1),
  );

  void _safeNotify() {
    if (_disposed) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _watch?.cancel();
    stopFollowingPatches();
    _refresh?.cancel();
    _rowsRefresh?.cancel();
    disposeAvailability();
    super.dispose();
  }
}
