/*
 * Copyright Krafter SAS <developer@krafter.io>
 * MIT License (see LICENSE file).
 */

import 'dart:async';

import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:logging/logging.dart';

import 'app_info/models.dart';
import 'app_info/user_agent.dart';
import 'container/container.dart';
import 'i18n/i18n.dart';
import 'logging/logger.dart';
import 'auth/auth_events.dart';
import 'auth/auth_provider.dart';
import 'auth/default_auth_provider.dart';
import 'auth/token_storage.dart';
import 'fetcher/client.dart';
import 'fetcher/interceptors/user_agent_interceptor.dart';
import 'fetcher/timezone_provider.dart';
import 'bus/bus.dart';
import 'metadata/metadata_provider.dart';
import 'metadata/default_metadata_provider.dart';
import 'image/image_cache.dart';

import 'package:connectivity_plus/connectivity_plus.dart';

import 'api/api_model_engine.dart';
import 'api/record_form.dart';
import 'api/record_form_controller.dart' show RecordFormErrorReader;
import 'query/registry.dart';
import 'offline/offline_api_model_engine.dart';
import 'offline/filesystem_local_image_store.dart';
import 'offline/drift_local_store.dart';
import 'offline/conflict_store.dart';
import 'offline/offline_context_params.dart';
import 'offline/local_image_store.dart';
import 'offline/local_sequence.dart';
import 'offline/local_store.dart';
import 'offline/offline_mode.dart';
import 'offline/sync_state.dart';
import 'offline/offline_database.dart';
import 'offline/outbox.dart';
import 'offline/pending_upload_store.dart';
import 'offline/reference_resolver.dart';
import 'offline/sync_lock.dart';
import 'offline/replica.dart';
import 'offline/replica_store.dart';
import 'offline/sync_engine.dart';
import 'sync/connectivity_watch.dart';
import 'sync/sync_status.dart';
import 'storage/storage_downloader.dart';
import 'storage/storage_uploader.dart';
import 'realtime/realtime_socket.dart';

/// Initialize FastEdgy with default configuration
///
/// This function initializes:
/// - Environment variables from .env file
/// - Dependency injection container
/// - Logger system
/// - Internationalization (i18n)
/// - All core services (Bus, TokenStorage, etc.)
/// - Authentication provider (default or custom)
///
/// Factory functions are called in order, allowing dependencies to be resolved.
///
/// Example:
/// ```dart
/// // Default usage
/// await initializeFastEdgy();
///
/// // With custom API interceptors
/// await initializeFastEdgy(
///   apiInterceptors: [
///     InterceptorConfig(MyCustomInterceptor(), priority: 100),
///     OtherCustomInterceptor(), // priority = 100 by default
///   ],
/// );
///
/// // With custom services
/// await initializeFastEdgy(
///   busFactory: () => MyCustomBus(),
///   tokenStorageFactory: () => MyCustomTokenStorage(),
///   authProviderFactory: () => MyCustomAuthProvider(),
/// );
/// ```
Future<void> initializeFastEdgy({
  String? envFile,
  Level? logLevel,

  // API interceptors (List<InterceptorConfig> or List<Interceptor>)
  List<dynamic>? apiInterceptors,

  // Image cache configuration
  int? imageCacheMaxEntries,
  int? imageCacheMaxSizeBytes,

  bool enableUserAgent = true,

  String? storagePrefix,

  // The live half of the API (opt-in): one socket following the session, the
  // lifecycle and the scope the application names, feeding the resource events.
  bool realtime = false,

  // Offline local store (opt-in): when enabled, server records (and the
  // images their declared fields reference) can be mirrored locally through
  // a synchronizable ApiModel and read without connectivity.
  bool offline = false,
  String? offlineDbName,
  String? offlineImagesDbName,
  String? replicaDbName,
  LocalStore Function()? localStoreFactory,
  LocalImageStore Function()? localImageStoreFactory,
  ReplicaStore Function()? replicaStoreFactory,

  // Guards the outbox replay across processes: required only when several
  // instances of the app can run against the same offline database.
  SyncLock? syncLock,

  // Core services factories (overridable)
  Bus Function()? busFactory,
  TokenStorage Function()? tokenStorageFactory,
  Fetcher Function()? fetcherFactory,
  AuthProvider Function()? authProviderFactory,
  MetadataProvider Function()? metadataProviderFactory,
  ApiImageCache Function()? imageCacheFactory,
  StorageDownloader Function()? storageDownloaderFactory,
  StorageUploader Function()? storageUploaderFactory,
}) async {
  await dotenv.load(fileName: envFile ?? '.env');

  // Initialize container
  initializeContainer();

  // Register core services in order (respecting dependencies)

  // Bus
  if (!hasService<Bus>()) {
    container.registerSingleton<Bus>(busFactory?.call() ?? Bus());
  }

  // TokenStorage
  if (!hasService<TokenStorage>()) {
    container.registerSingleton<TokenStorage>(
      tokenStorageFactory?.call() ?? const TokenStorage(),
    );
  }

  // AuthProvider (registered BEFORE Fetcher to break circular dependency)
  // The AuthProvider will retrieve the Fetcher from the container when needed
  if (!hasService<AuthProvider>()) {
    container.registerSingleton<AuthProvider>(
      authProviderFactory?.call() ??
          DefaultAuthProvider(
            null, // Fetcher will be retrieved from container
            getService<TokenStorage>(),
            getService<Bus>(),
          ),
    );
  }

  // AppInfo (loaded once from the platform and exposed via the container so
  // any consumer can access version/build info synchronously after init).
  if (!hasService<AppInfo>()) {
    container.registerSingleton<AppInfo>(await AppInfo.fromPlatform());
  }
  final appInfo = getService<AppInfo>();

  // UserAgent: standalone service built once from AppInfo + platform, registered
  // even when the interceptor is disabled so non-Dio transports (e.g. a WebSocket
  // handshake) can read the same header via getService<UserAgent>().
  if (!hasService<UserAgent>()) {
    container.registerSingleton<UserAgent>(UserAgent.fromAppInfo(appInfo));
  }
  final userAgent = getService<UserAgent>();

  // User-Agent interceptor (consumes the UserAgent service): registered in the
  // container so custom fetcherFactory callers (and any other consumer) pick it
  // up automatically via Fetcher.create.
  UserAgentInterceptor? userAgentInterceptor;
  if (enableUserAgent && !hasService<UserAgentInterceptor>()) {
    userAgentInterceptor = UserAgentInterceptor(userAgent);
    container.registerSingleton<UserAgentInterceptor>(userAgentInterceptor);
  } else if (hasService<UserAgentInterceptor>()) {
    userAgentInterceptor = getService<UserAgentInterceptor>();
  }

  // TimezoneProvider (read before the Fetcher, so its first request already
  // carries the device timezone)
  if (!hasService<TimezoneProvider>()) {
    container.registerSingleton<TimezoneProvider>(TimezoneProvider());
  }
  await getService<TimezoneProvider>().initialize();

  // Fetcher (can now use AuthProvider for refresh token interceptor)
  if (!hasService<Fetcher>()) {
    container.registerSingleton<Fetcher>(
      fetcherFactory?.call() ??
          Fetcher.create(
            customInterceptors: apiInterceptors,
            userAgentInterceptor: userAgentInterceptor,
          ),
    );
  }

  // i18n
  initializeLogger(logLevel: logLevel);
  await initializeI18n();
  readAgainOnLocaleChange(getService<Bus>());

  // MetadataProvider
  if (!hasService<MetadataProvider>()) {
    container.registerSingleton<MetadataProvider>(
      metadataProviderFactory?.call() ??
          DefaultMetadataProvider(
            getService<Fetcher>(),
            getService<AuthProvider>(),
            getService<Bus>(),
          ),
    );
  }

  // The registries an application and the packages of inputs fill
  if (!hasService<ValueSources>()) {
    container.registerSingleton<ValueSources>(ValueSources());
  }

  if (!hasService<RecordFormInputs>()) {
    container.registerSingleton<RecordFormInputs>(RecordFormInputs());
  }

  if (!hasService<RecordFormErrorReader>()) {
    container.registerSingleton<RecordFormErrorReader>(
      const RecordFormErrorReader(),
    );
  }

  if (!hasService<RecordFormFeedback>()) {
    container.registerSingleton<RecordFormFeedback>(const RecordFormFeedback());
  }

  // ApiImageCache
  if (!hasService<ApiImageCache>()) {
    container.registerSingleton<ApiImageCache>(
      imageCacheFactory?.call() ??
          ApiImageCache(
            getService<Bus>(),
            maxCacheEntries: imageCacheMaxEntries ?? 150,
            maxCacheSizeBytes: imageCacheMaxSizeBytes ?? 50 * 1024 * 1024,
          ),
    );
  }

  // StorageDownloader
  if (!hasService<StorageDownloader>()) {
    container.registerSingleton<StorageDownloader>(
      storageDownloaderFactory?.call() ??
          StorageDownloader(getService<Fetcher>(), prefix: storagePrefix ?? ''),
    );
  }

  // Single SQLite database for all offline data — records/outbox/conflicts,
  // replica tables (`r_<model>`) and the image index — in one file. A replica
  // rebuild only DROPs its own tables, so it never touches the outbox, and
  // cross-store reads can join. Image bytes live on disk (not here).
  OfflineDatabase? offlineDb;
  OfflineDatabase sharedDb() =>
      offlineDb ??= OfflineDatabase.open(offlineDbName ?? 'data.db');
  closeOnExit(() => offlineDb);

  // A store that holds its bytes in a file of its own opens a second database,
  // which drift reads as this class built twice.
  OfflineDatabase.allowMultipleInstances();

  // Live switch of the local layer: registered first so every offline service
  // below reads the same state.
  if (offline && !hasService<OfflineMode>()) {
    container.registerSingleton<OfflineMode>(OfflineMode());
  }

  // How much each replicated model holds server-side, in one request: what
  // lets a sync skip the models nothing has touched.
  if (offline && !hasService<SyncStateProbe>()) {
    container.registerSingleton<SyncStateProbe>(SyncStateProbe());
  }

  // Offline context registry: apps register resolvers providing the values
  // of the params their resource paths declare (replica scoping, buffered
  // writes).
  if (offline && !hasService<OfflineContextParams>()) {
    container.registerSingleton<OfflineContextParams>(OfflineContextParams());
  }

  // LocalStore (opt-in): opened eagerly so offline reads work from the first
  // frame; cached records are purged on logout.
  if ((offline || localStoreFactory != null) && !hasService<LocalStore>()) {
    final localStore =
        localStoreFactory?.call() ?? DriftLocalStore(databaseOpener: sharedDb);
    await localStore.open();
    container.registerSingleton<LocalStore>(localStore);
    getService<Bus>().on<AuthLogoutEvent>().listen(
      (_) => localStore.clearAll(),
    );
  }

  // LocalSequence (opt-in, alongside LocalStore): the temporary ids of
  // optimistic offline creates and the counters of the placeholder templates;
  // reset on logout with the records they numbered.
  if (offline && !hasService<LocalSequence>()) {
    final localSequence = LocalSequence(databaseOpener: sharedDb);
    await localSequence.open();
    container.registerSingleton<LocalSequence>(localSequence);
    getService<Bus>().on<AuthLogoutEvent>().listen(
      (_) => localSequence.clearAll(),
    );
  }

  // PendingUploadStore (opt-in, alongside LocalStore): files produced offline,
  // waiting for their upload. Owned by the outbox, so only a replay (or a
  // logout) reclaims them.
  if (offline && !hasService<PendingUploadStore>()) {
    final pendingUploads = PendingUploadStore(databaseOpener: sharedDb);
    await pendingUploads.open();
    container.registerSingleton<PendingUploadStore>(pendingUploads);
    getService<Bus>().on<AuthLogoutEvent>().listen(
      (_) => pendingUploads.clearAll(),
    );
  }

  // LocalImageStore (opt-in, alongside LocalStore): persists the images
  // referenced by synced records (bytes on disk, index in SQLite); purged on
  // logout like the record cache.
  if ((offline || localImageStoreFactory != null) &&
      !hasService<LocalImageStore>()) {
    final localImageStore =
        localImageStoreFactory?.call() ??
        FilesystemLocalImageStore(databaseOpener: sharedDb);
    await localImageStore.open();
    container.registerSingleton<LocalImageStore>(localImageStore);
    getService<Bus>().on<AuthLogoutEvent>().listen(
      (_) => localImageStore.clear(),
    );
  }

  // ReplicaStore + Replica (opt-in, alongside LocalStore): normalized model
  // replication with server-parity offline queries; purged on logout.
  if ((offline || replicaStoreFactory != null) && !hasService<ReplicaStore>()) {
    final replicaStore =
        replicaStoreFactory?.call() ?? ReplicaStore(databaseOpener: sharedDb);
    await replicaStore.open();
    container.registerSingleton<ReplicaStore>(replicaStore);
    container.registerSingleton<Replica>(
      Replica(replicaStore, getService<MetadataProvider>()),
    );
    container.registerSingleton<ReferenceResolver>(ReferenceResolver());
    getService<Bus>().on<AuthLogoutEvent>().listen(
      (_) => getService<Replica>().clearAll(),
    );
  }

  // Outbox + SyncEngine (opt-in): offline writes are buffered in the local
  // store and replayed in order when connectivity comes back.
  if (offline && hasService<LocalStore>() && !hasService<Outbox>()) {
    final initialOnline = _hasConnectivity(
      await Connectivity().checkConnectivity(),
    );
    final status = SyncStatus(getService<Bus>(), online: initialOnline);
    container.registerSingleton<SyncStatus>(status);

    final outbox = Outbox(
      getService<LocalStore>(),
      onChanged: status.setPending,
    );
    container.registerSingleton<Outbox>(outbox);
    status.setPending((await outbox.all()).length);

    final conflicts = ConflictStore(
      getService<LocalStore>(),
      onChanged: status.setConflicts,
    );
    container.registerSingleton<ConflictStore>(conflicts);
    status.setConflicts((await conflicts.all()).length);

    final engine = SyncEngine(
      outbox,
      getService<Fetcher>(),
      getService<Bus>(),
      localStore: getService<LocalStore>(),
      replica: hasService<Replica>() ? getService<Replica>() : null,
      status: status,
      conflicts: conflicts,
      lock: syncLock,
      // Resolves the target model of each payload field, so a temporary id is
      // only substituted within the model it was allocated for.
      metadatas: getService<MetadataProvider>(),
      uploads: hasService<PendingUploadStore>()
          ? getService<PendingUploadStore>()
          : null,
      images: hasService<LocalImageStore>()
          ? getService<LocalImageStore>()
          : null,
      online: watchConnectivity(
        changes: Connectivity().onConnectivityChanged.map(_hasConnectivity),
        resumes: _appResumes(),
        check: () async =>
            _hasConnectivity(await Connectivity().checkConnectivity()),
      ),
    );
    container.registerSingleton<SyncEngine>(engine);
    engine.start();
  }

  if (offline && !hasService<ApiModelEngineProvider>()) {
    container.registerSingleton<ApiModelEngineProvider>(
      const OfflineApiModelEngineProvider(),
    );
  }

  if (offline) {
    // What the layer actually mounted: a store short-circuited by a hasService
    // leaves the mode looking enabled while it is not.
    getLogger('initializer').info(
      'Offline stores: ${[if (hasService<LocalStore>()) 'cache', if (hasService<ReplicaStore>()) 'replica', if (hasService<Outbox>()) 'outbox', if (hasService<ConflictStore>()) 'conflicts', if (hasService<SyncEngine>()) 'sync', if (hasService<PendingUploadStore>()) 'uploads', if (hasService<LocalImageStore>()) 'images', if (hasService<LocalSequence>()) 'sequence'].join(', ')}',
    );
  }

  // StorageUploader: registered after the offline stores so it can buffer an
  // upload the server cannot receive, instead of failing.
  if (!hasService<StorageUploader>()) {
    container.registerSingleton<StorageUploader>(
      storageUploaderFactory?.call() ??
          StorageUploader(
            getService<Fetcher>(),
            prefix: storagePrefix ?? '',
            outbox: hasService<Outbox>() ? getService<Outbox>() : null,
            uploads: hasService<PendingUploadStore>()
                ? getService<PendingUploadStore>()
                : null,
            sequence: hasService<LocalSequence>()
                ? getService<LocalSequence>()
                : null,
            // Resolves a model's api_name for the buffered operation's path.
            metadatas: getService<MetadataProvider>(),
            // Keeps a buffered image displayable while it waits.
            images: hasService<LocalImageStore>()
                ? getService<LocalImageStore>()
                : null,
          ),
    );
  }

  if (realtime) {
    if (!hasService<RealtimeSocket>()) {
      container.registerSingleton<RealtimeSocket>(RealtimeSocket());
    }

    await getService<RealtimeSocket>().start();
  }
}

bool _hasConnectivity(List<ConnectivityResult> results) =>
    results.any((result) => result != ConnectivityResult.none);

Stream<void> _appResumes() {
  final resumes = StreamController<void>.broadcast();
  AppLifecycleListener(onResume: () => resumes.add(null));
  return resumes.stream;
}
