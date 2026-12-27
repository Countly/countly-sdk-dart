library sdk_instance_lib;

import 'dart:async';
import 'dart:convert';
import 'package:meta/meta.dart';

import 'package:uuid/uuid.dart';

import 'config.dart';
import 'networking.dart';
import 'platform_environment.dart';
import 'storage/storage.dart';
import 'migration/migration.dart';
import 'logging/logging_helper.dart';
import 'constants.dart';

part 'modules/events_module.dart';
part 'modules/users_module.dart';
part 'modules/consents_module.dart';
part 'modules/views_module.dart';
part 'modules/behavior_module.dart';
part 'modules/device_id_module.dart';
part 'testing_utils.dart';

class CountlyInstance {
  CountlyConfig _config;
  final String instanceKey; // default instance == 'default'.

  /// Configuration of this instance, with the server URL and app key currently in use.
  CountlyConfig get config => _config;

  final List<Map<String, dynamic>> _eventQueue = [];
  final List<Map<String, dynamic>> _requestQueue = [];
  final Map<String, dynamic> _userPropertiesNamedCache = {};
  final Map<String, dynamic> _customUserPropertiesCache = {};
  Map<String, dynamic> deviceMetrics = {};
  bool _consentGranted = false;

  // Health check counters
  int _logErrorCount = 0;
  int _logWarningCount = 0;
  int? _lastFailedStatusCode;
  String? _lastFailedErrorMessage;
  bool _didSendHealthCheckThisInit = false;

  String? _deviceId;
  int? _deviceIdType;

  Timer? _internalTimer;
  Timer? _serverConfigTimer;
  bool _suspended = false; // for request backoff
  DateTime? _suspendUntil;

  Future<void> _queueLock = Future.value();

  // ignore: invalid_use_of_visible_for_testing_member
  String get _sdkVersion => config.sdkVersionOverride ?? SdkInternal.sdkVersion;
  // ignore: invalid_use_of_visible_for_testing_member
  String get _sdkName => config.sdkNameOverride ?? SdkInternal.sdkName;

  late final StorageFacade _storage;
  late NetworkClient _network;
  late final MigrationService _migration;
  late final SdkLogger _logger;
  late final InstanceLogger L;

  EventsModule? _eventsModule;
  UsersModule? _usersModule;
  ConsentsModule? _consentsModule;
  ViewsModule? _viewsModule;
  BehaviorModule? _sbs;
  DeviceIdModule? _deviceIdModule;

  String? _activeViewName;
  DateTime? _activeViewStart;
  String? _previousEventKey;
  String _previousEventId = '';
  String _currentViewId = '';
  String _previousViewId = '';
  int _lastEventTimeMs = 0;
  late final DateTime _sdkStartTime;
  bool _isInBackground = false;
  void Function()? _disposeLifecycleListener;
  bool _isInUnknownConsentState = false;
  late final CountlyPlatformEnvironment _platformEnvironment;
  late final int _pictureSizeLimit;

  CountlyInstance._(this._config, this.instanceKey);

  static Future<CountlyInstance> create(CountlyConfig config, {String instanceKey = 'default'}) async {
    final inst = CountlyInstance._(config, instanceKey);
    await inst._init();
    return inst;
  }

  Future<void> _init() async {
    _platformEnvironment = config.platformEnvironment;
    _sdkStartTime = DateTime.now();
    _logger = config.logger ?? DefaultSdkLogger(config.logLevel);
    L = InstanceLogger(
      _logger,
      enabled: config.enableSDKLogs,
      enableVisualWarnings: config.enableVisualWarnings,
      warningPresenter: _platformEnvironment.warningPresenter,
      instanceKey: instanceKey,
      onLog: (lvl) {
        if (lvl == LogLevel.error) {
          _logErrorCount++;
        } else if (lvl == LogLevel.warning) {
          _logWarningCount++;
        }
      },
    );

    _storage = StorageFacade(config, instanceKey, L: L);
    final requestTimeout =
        _configuredValue('requestTimeoutDuration', config.requestTimeoutDuration, SdkInternal.requestTimeoutSeconds);
    // ignore: invalid_use_of_visible_for_testing_member
    _network = config.networkClientOverride ??
        NetworkClient(config.serverUrl,
            L: L, requestTimeout: requestTimeout, customHeaders: config.customRequestHeaders);
    _network.requestCompressionEnabled = config.enableRequestCompression;
    // Default instance only migration
    _migration = MigrationService(
      _storage,
      enabled:
          instanceKey == 'default' && config.storageMode == StorageMode.persistent && !config.disableOldDataMigration,
      L: L,
      nativeBridge: _platformEnvironment.legacyMigrationAdapter,
    );

    _pictureSizeLimit =
        _configuredValue('maxValueSizePicture', config.maxValueSizePicture, SdkInternal.pictureSizeLimit);
    _sbs = BehaviorModule(this);
    await _sbs!.init();

    L.i('init: instanceKey=[$instanceKey] appKey=[${config.appKey}] serverUrl=[${config.serverUrl}]');
    L.d('config: deviceIdProvided=[${config.deviceId != null}] consentGiven=[${config.giveConsent}] startWithUnknownConsent=[${config.startWithUnknownConsent}]');
    L.d('config: internalTimerInterval=[${_sbs?.internalTimerInterval}s] eventQueueSize=[${_sbs?.eventQueueSize}] requestQueueSize=[${_sbs?.requestQueueSize}]');
    L.d('config: storageMode=[${config.storageMode?.name ?? 'unspecified'}] customStorageOverrides=[${config.storageMethods?.hasAny == true}]');
    L.d('config: disableOldDataMigration=[${config.disableOldDataMigration}]');
    L.d('config: enableRequestCompression=[${config.enableRequestCompression}]');
    L.d('config: loggingEnabled=[${config.enableSDKLogs}] logLevel=[${config.logLevel.name}] customLogger=[${config.logger != null}]');

    if (config.giveConsent || config.startWithUnknownConsent) {
      _consentGranted = true;
    }

    _eventsModule = EventsModule(this);
    _usersModule = UsersModule(this);
    _consentsModule = ConsentsModule(this);
    _viewsModule = ViewsModule(this);
    _deviceIdModule = DeviceIdModule(this);

    // Migration only for default instance
    if (instanceKey == 'default') {
      await _migration.migrateIfNeeded();
    }

    await _loadPersistedState();
    await _initializeDeviceId();
    await _viewsModule?.recoverView(); // TODO: should use old device id

    // Here we send all data we have from past state before proceeding.
    await processEventsAndRequests();
    if (config.startWithUnknownConsent) {
      _isInUnknownConsentState = true;
      L.i('SDK started in unknown consent state, restraining from sending data until explicit consent is given');
    }

    // Initial user properties if any and consent given.
    if (config.userProperties != null && config.userProperties!.isNotEmpty && _consentGranted) {
      await _ingestUserProperties(config.userProperties!);
      await _enqueueUserPropertiesCache();
    }

    // Timers
    _startTimer();
    _startServerConfigTimer();

    // Record initial consent status
    await _recordConsentRequest();
    // Record location request
    final locationReq = _prepareRequest({'location': ''});
    if (locationReq != null) await _addToRequestQueue(locationReq);

    L.i('SDK instance initialized successfully');

    // Lifecycle listeners
    try {
      _disposeLifecycleListener = _platformEnvironment.lifecycleAdapter.listen(
        onBackground: () {
          _isInBackground = true;
          L.d('App going to background, processing queues');
          // ignore: discarded_futures
          processEventsAndRequests();
        },
        onForeground: () {
          _isInBackground = false;
        },
      );
    } catch (_) {}

    if (config.deviceMetricOverrides?.isNotEmpty == true) {
      deviceMetrics = config.deviceMetricOverrides!;
    }
    await _eventsModule?.recordMetrics(metricOverride: deviceMetrics);

    if (!_isInUnknownConsentState) {
      // ignore: discarded_futures
      _sbs!.fetchAndApply();
      // ignore: discarded_futures
      _attemptHealthCheck();
    }
    L.v('SDK init time: ${DateTime.now().difference(_sdkStartTime).inMilliseconds} ms');
  }

  /// Returns the [value] given for a config option, or the [fallback] when it is not given. A value below 1 is ignored
  /// with a warning.
  int _configuredValue(String option, int? value, int fallback) {
    if (value == null) return fallback;
    if (value < 1) {
      L.w("config: provided '$option' is less than '1', using the default:[$fallback]");
      return fallback;
    }
    L.i("config: provided '$option' override:[$value]");
    return value;
  }

  /// Checks storage for data from previous runs and loads into memory.
  Future<void> _loadPersistedState() async {
    if (config.storageMode != StorageMode.persistent && !(config.storageMethods?.hasAny ?? false)) {
      L.v('No storage, skipping checking for stored data');
      return;
    }
    final rq = await _storage.readJson<List<dynamic>>(StorageSubKeys.requestQueue);
    if (rq is List) {
      L.v('Loading persisted request queue with [${rq.length}] items');
      for (final item in rq) {
        if (item is Map<String, dynamic>) {
          _requestQueue.add(item);
        } else if (item is String) {
          final parsed = _parsePersistedRequestQueueItem(item);
          if (parsed != null) {
            _requestQueue.add(parsed);
          } else {
            L.w('Dropped unparseable request queue item: $item');
          }
        } else {
          L.w('Dropped request queue item with unexpected type: ${item.runtimeType}');
        }
      }
    } else {
      L.v('No persisted request queue found');
    }
    final eq = await _storage.readJson<List<dynamic>>(StorageSubKeys.eventQueue);
    if (eq is List) {
      L.v('Loading persisted event queue with ${eq.length} items');
      for (final item in eq) {
        if (item is Map<String, dynamic>) {
          _eventQueue.add(item);
        } else if (item is String) {
          try {
            final d = jsonDecode(item);
            if (d is Map<String, dynamic>) _eventQueue.add(d);
          } catch (e) {
            L.w('Dropped unparseable event queue item: $e');
          }
        } else {
          L.w('Dropped event queue item with unexpected type: ${item.runtimeType}');
        }
      }
    } else {
      L.v('No persisted event queue found');
    }
  }

  /// Parses a persisted request queue item which can be either a JSON string or a legacy query string.
  Map<String, dynamic>? _parsePersistedRequestQueueItem(String item) {
    try {
      final decoded = jsonDecode(item);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } catch (_) {}

    if (!item.contains('=')) {
      return null;
    }

    try {
      final query = Uri.splitQueryString(item, encoding: utf8);
      if (query.isEmpty) {
        return null;
      }

      final parsed = <String, dynamic>{};
      query.forEach((key, value) {
        parsed[key] = _coerceLegacyQueryValue(value);
      });
      return parsed;
    } catch (_) {
      return null;
    }
  }

  dynamic _coerceLegacyQueryValue(String value) {
    if (value.isEmpty) return value;

    final lower = value.toLowerCase();
    if (lower == 'true') return true;
    if (lower == 'false') return false;

    final intValue = int.tryParse(value);
    if (intValue != null) return intValue;

    final doubleValue = double.tryParse(value);
    if (doubleValue != null) return doubleValue;

    final firstChar = value[0];
    if (firstChar == '{' || firstChar == '[') {
      try {
        return jsonDecode(value);
      } catch (_) {
        return value;
      }
    }

    return value;
  }

  /// Initializes device id: loads from storage if any, else uses provided or generates new.
  Future<void> _initializeDeviceId() async {
    final hasPersistentStorage =
        config.storageMode == StorageMode.persistent || (config.storageMethods?.hasAny ?? false);
    if (hasPersistentStorage) {
      final stored = await _storage.readString(StorageSubKeys.deviceId);
      final storedType = await _storage.readString(StorageSubKeys.deviceIdType);
      if (stored != null) {
        L.d('Loaded deviceId from storage: [$stored], type: [$storedType]');
        _deviceId = stored;
        _deviceIdType = int.tryParse(storedType ?? '') ?? DeviceIdType.provided;
        return;
      }
      L.v('No persisted deviceId found in storage, proceeding with provided/generated deviceId');
    } else {
      L.v('Persistent/custom storage unavailable, skipping persisted deviceId lookup');
    }
    if (config.deviceId != null) {
      _deviceId = config.deviceId;
      _deviceIdType = DeviceIdType.provided;
      L.d('Using provided deviceId: [$_deviceId]');
    } else {
      _deviceId = const Uuid().v4();
      _deviceIdType = DeviceIdType.generated;
      L.d('Generated new deviceId: [$_deviceId]');
    }

    await _persistDeviceIdState();
  }

  /// Updates in-memory device id and type, then persists when storage is available.
  Future<void> _setDeviceIdInternal(String newDeviceId, {required int type}) async {
    _deviceId = newDeviceId;
    _deviceIdType = type;
    await _persistDeviceIdState();
  }

  /// Persists the current device id and type if storage is enabled.
  Future<void> _persistDeviceIdState() async {
    if (config.storageMode != StorageMode.persistent && !(config.storageMethods?.hasAny ?? false)) {
      L.v('Skipping deviceId persistence: storage mode is not persistent and no custom storage methods are provided');
      return;
    }
    if (_deviceId == null || _deviceIdType == null) {
      L.v('Skipping deviceId persistence: deviceId or deviceIdType is null');
      return;
    }
    await _storage.writeString(StorageSubKeys.deviceId, _deviceId!);
    await _storage.writeString(StorageSubKeys.deviceIdType, _deviceIdType.toString());
  }

  /// Starts the internal timer for periodic processing.
  void _startTimer() {
    _internalTimer?.cancel();
    final interval = _sbs?.internalTimerInterval ?? SBSDefaults.sui;
    _internalTimer = Timer.periodic(Duration(seconds: interval), (_) async {
      L.d('Internal timer tick: processing events and requests');
      await processEventsAndRequests();
    });
  }

  /// Fetches SBS for pure dart backend use cases
  void _startServerConfigTimer() {
    _serverConfigTimer?.cancel();
    final intervalSeconds = _sbs?.serverConfigUpdateInterval ?? SBSDefaults.scui;

    L.d('Starting server config timer with interval: [${intervalSeconds / 3600}]h');
    _serverConfigTimer = Timer.periodic(Duration(seconds: intervalSeconds), (_) async {
      L.d('Server config timer tick: fetching latest SBS configuration');
      try {
        await _sbs?.fetchAndApply();
      } catch (e, st) {
        L.e('Failed to fetch server config update', error: e, stack: st);
      }
    });
  }

  /// Flushes events to request queue then attempts sending.
  @visibleForTesting
  Future<void> processEventsAndRequests() async {
    await _runQueueLocked(() async {
      L.d('Triggered processing event and request queues');
      await _bundleEventQueue();
      if (_userPropertiesNamedCache.isNotEmpty || _customUserPropertiesCache.isNotEmpty) {
        L.d('Enqueuing user properties request cache: named=${_userPropertiesNamedCache.keys.length} custom=${_customUserPropertiesCache.keys.length}');
        await _enqueueUserPropertiesCache();
      }
      await _processRequestQueue();
    });
  }

  Future<void> _runQueueLocked(Future<void> Function() action) {
    _queueLock = _queueLock.then((_) => action()).catchError((e, st) {
      L.e('Queue lock action failed', error: e, stack: st as StackTrace);
    });
    return _queueLock;
  }

  /// Persists event queue to storage if enabled.
  Future<void> _persistEventQueue() async {
    if (_isInUnknownConsentState) {
      L.v('In unknown consent state, skipping persisting event queue');
      return;
    }
    await _storage.writeJson(StorageSubKeys.eventQueue, _eventQueue);
  }

  /// Persists request queue to storage if enabled.
  Future<void> _persistRequestQueue() async {
    if (_isInUnknownConsentState) {
      L.v('In unknown consent state, skipping persisting request queue');
      return;
    }
    await _storage.writeJson(StorageSubKeys.requestQueue, _requestQueue);
  }

  /// Converts batched events into a request and sends to request queue.
  Future<void> _bundleEventQueue() async {
    if (_eventQueue.isEmpty) {
      L.v('Event Bundler: No events to bundle');
      return;
    }
    final batch = List<Map<String, dynamic>>.from(_eventQueue);
    _eventQueue.clear();
    // Prepared before the storage write, so an app key change during that write cannot move these events to the new app.
    final request = _prepareRequest({'events': jsonEncode(batch)});
    await _persistEventQueue();

    if (request == null) {
      L.v('Event Bundler: prepared request is null, skipping queue enqueue');
      return;
    }
    L.d('Event Bundler: Flushed events to request queue');
    await _addToRequestQueue(request);
  }

  /// Adds necessary common fields to request data.
  /// Returns null if device ID is not set, preventing invalid requests from being queued.
  Map<String, dynamic>? _prepareRequest(Map<String, dynamic> data) {
    if (_deviceId == null) {
      L.e('prepareRequest called with null deviceId, dropping request');
      return null;
    }
    if (config.appKey.isEmpty) {
      L.e('prepareRequest called with empty appKey, dropping request');
      return null;
    }
    return {
      'app_key': config.appKey,
      'device_id': _deviceId,
      't': _deviceIdType.toString(), // the server takes the number 0 for no value
      'sdk_version': _sdkVersion,
      'sdk_name': _sdkName,
      'av': SdkInternal.appVersion,
      ...data
    };
  }

  /// Attach time and optionally rr
  void _attachDynamicRequestMeta(Map<String, dynamic> req, {bool includeRR = false}) {
    final now = DateTime.now();
    req['timestamp'] = now.millisecondsSinceEpoch;
    req['hour'] = now.hour;
    req['dow'] = now.weekday % 7;
    req['tz'] = now.timeZoneOffset.inMinutes;
    if (includeRR) {
      req['rr'] = _requestQueue.length;
    }
  }

  /// Adds a request to the request queue with overflow handling.
  /// If sending nested data, ensure to use Map&lt;String, dynamic&gt; copies to avoid mutation issues.
  /// example:
  ///
  /// ```dart
  /// final inner = <String,dynamic>{'name': 'Alice'};
  /// final req = _prepareRequest({'user_details': inner});
  /// ```
  Future<void> _addToRequestQueue(Map<String, dynamic> request) async {
    if (!(_sbs?.trackingEnabled ?? true)) {
      L.d('Tracking disabled (SBS), dropping request');
      return;
    }

    final max = _sbs?.requestQueueSize ?? SBSDefaults.rqs;
    if (max <= 0) {
      L.w('Request queue size is non-positive, dropping request');
      return;
    }
    if (_requestQueue.length >= max) {
      L.w('Request queue full, removing oldest request');
      _requestQueue.removeAt(0);
    }
    L.d('To request queue: Enqueuing request');
    _requestQueue.add(request);
    await _persistRequestQueue();
  }

  /// Adds an event to the event queue with bundling handling.
  Future<void> _addToEventQueue(Map<String, dynamic> event) async {
    if (!(_sbs?.trackingEnabled ?? true)) {
      L.d('Tracking disabled (SBS), dropping event');
      return;
    }
    final max = _sbs?.eventQueueSize ?? SBSDefaults.eqs;
    if (_eventQueue.length >= max) {
      L.d('Event queue full, bundling events');
      await _bundleEventQueue();
    }
    final key = event['key'];
    if (key is String && _previousEventKey == key) {
      L.w('Duplicate event key [$key] recorded consecutively');
    }
    L.d('To event queue: Enqueuing event');
    _eventQueue.add(event);
    await _persistEventQueue();
  }

  /// Attempts sending requests in the request queue with backoff handling.
  Future<void> _processRequestQueue() async {
    // Backoff check.
    if (_suspended) {
      if (_suspendUntil != null && DateTime.now().isAfter(_suspendUntil!)) {
        L.i('Resuming request processing after suspension');
        _suspended = false;
      } else {
        L.i('Request processing suspended until [$_suspendUntil]');
        return;
      }
    }

    if (!(_sbs?.networkingEnabled ?? true)) {
      L.d('Networking disabled (SBS), skipping request processing');
      return;
    }

    if (_requestQueue.isEmpty) {
      L.d('No requests to send');
      return;
    }

    // Iterate snapshot to avoid mutation issues while sending.
    final rqSnapshot = List<Map<String, dynamic>>.from(_requestQueue);
    for (final req in rqSnapshot) {
      // The queue can be flushed or filtered while an earlier request is on its way.
      if (!_requestQueue.any((r) => identical(r, req))) continue;
      final ok = await _sendRequest(req);
      if (!ok) {
        final backoffDuration = _sbs?.internalTimerInterval ?? SBSDefaults.sui;
        L.w('Request failed, backing off for $backoffDuration seconds');
        _suspended = true;
        _suspendUntil = DateTime.now().add(Duration(seconds: backoffDuration));
        break;
      } else {
        L.i('Request sent successfully, removing from queue');
        _requestQueue.removeWhere((r) => identical(r, req));
        await _persistRequestQueue();
      }
    }
  }

  /// Sends a single request and returns true if successful.
  Future<bool> _sendRequest(Map<String, dynamic> req) async {
    if (_isInUnknownConsentState) {
      L.v('In unknown consent state, skipping sending request');
      return false;
    }
    try {
      _attachDynamicRequestMeta(req, includeRR: true);
      final resp = await _network.makeSelectiveRequest(req);
      L.i('Received response: status=[${resp.statusCode}], body=[${resp.body}]');
      final ok = _network.isResponseValid(resp, acceptJSON: false);
      if (!ok) {
        _lastFailedStatusCode = resp.statusCode;
        _lastFailedErrorMessage = 'HTTP ${resp.statusCode}';
      }
      return ok;
    } catch (e, st) {
      L.e('Request failed', error: e, stack: st);
      return false; // Network / other error.
    }
  }

  // --- For Test (read-only) ---
  @visibleForTesting
  List<Map<String, dynamic>> get debugEventQueueSnapshot => List.unmodifiable(_eventQueue);

  @visibleForTesting
  List<Map<String, dynamic>> get debugRequestQueueSnapshot => List.unmodifiable(_requestQueue);

  @visibleForTesting
  int get debugEventQueueLength => _eventQueue.length;

  @visibleForTesting
  int get debugRequestQueueLength => _requestQueue.length;

  @visibleForTesting
  set debugOverrideNetworkClient(NetworkClient client) {
    _network.close();
    _network = client; // ignore: invalid_use_of_visible_for_testing_member
  }

  @visibleForTesting
  String? get debugActiveViewName => _activeViewName;

  @visibleForTesting
  bool get debugIsInBackground => _isInBackground;

  @visibleForTesting
  bool get isTimerActive => _internalTimer?.isActive == true;

  /// Exposes current device id (read-only public accessor).
  String? get deviceId => _deviceId;
  int? get deviceIdType => _deviceIdType;

  /// Helper guarding public calls after disposal.
  bool _guardDisposed(String action) {
    if (_disposed) {
      L.w('Action ["$action"] ignored: instance disposed key=[$instanceKey]');
      return true;
    }
    return false;
  }

  /// Checks if consent is granted.
  bool hasConsentInternal() {
    return _consentGranted;
  }

  /// Bundles event queue and then adds user properties request to request queue if any.
  Future<void> _enqueueUserPropertiesCache() async {
    if (_userPropertiesNamedCache.isEmpty && _customUserPropertiesCache.isEmpty) {
      L.v('User properties cache empty, skipping enqueue');
      return;
    }
    final userDetails = <String, dynamic>{};
    if (_userPropertiesNamedCache.isNotEmpty) {
      userDetails.addAll(_userPropertiesNamedCache);
    }
    if (_customUserPropertiesCache.isNotEmpty) {
      userDetails['custom'] = Map<String, dynamic>.from(_customUserPropertiesCache);
    }
    final request = _prepareRequest({'user_details': userDetails});
    if (request == null) {
      L.v('Skipping enqueueing user properties: prepared request is null');
      return;
    }
    L.d('Enqueuing user properties request: named=${_userPropertiesNamedCache.keys.length} custom=${_customUserPropertiesCache.keys.length}');
    // before the wait, as properties set meanwhile are not in this request
    _userPropertiesNamedCache.clear();
    _customUserPropertiesCache.clear();
    await _addToRequestQueue(request);
  }

  /// Adds user properties to the cache of the named or of the custom ones, where they wait for their request. A change that
  /// cannot be combined with the one that waits for the same property is queued behind it: what waits goes into a request
  /// first.
  Future<void> _ingestUserProperties(Map<String, dynamic> props) async {
    const named = {
      NamedUserProperty.name,
      NamedUserProperty.username,
      NamedUserProperty.email,
      NamedUserProperty.organization,
      NamedUserProperty.phone,
      NamedUserProperty.picture,
      NamedUserProperty.gender,
      NamedUserProperty.byear
    };
    if (props.isEmpty) {
      L.v('User properties payload is empty, skipping ingest');
      return;
    }
    // not waited for one by one, so that the changes of calls that are not awaited keep their order
    final requests = <Future<void>>[];
    props.forEach((key, given) {
      final value = _encodable(given);
      if (value == null) {
        L.w('User property [$key] dropped: it is null or has no value that can be sent');
        return;
      }
      if (_sbs!.userPropertiesWhitelist.isNotEmpty) {
        if (!_sbs!.userPropertiesWhitelist.contains(key)) {
          L.w('User property [$key] dropped: not in whitelist');
          return;
        }
      } else if (_sbs!.userPropertiesBlacklist.contains(key)) {
        L.w('User property [$key] dropped: blacklisted key');
        return;
      }
      var k = key;
      dynamic v = value;
      if (v is String) {
        final limit = k == NamedUserProperty.picture ? _pictureSizeLimit : _sbs!.valueSizeLimit;
        if (v.length > limit) {
          L.w('User property value for key [$k] too long truncating');
          v = v.substring(0, limit);
        }
      } else if (v is Map) {
        v = _sanitizeSegmentation(v as Map<String, dynamic>);
      }
      if (named.contains(k)) {
        _userPropertiesNamedCache[k] = v;
      } else {
        k = _truncateKeyIfNeeded(k);
        final pending = _customUserPropertiesCache[k];
        final combined = UserData.combine(pending, v);
        if (combined == null) {
          requests.add(_enqueueUserPropertiesCache());
        }
        _customUserPropertiesCache[k] = combined ?? v;
      }
    });
    await Future.wait(requests);
  }

  /// Keeps what JSON can carry. A value that it cannot carry as a whole loses NaN, infinity and objects without a JSON
  /// form, also inside lists and maps. Returns null for null, for a value that contains itself, and when nothing is left.
  Object? _encodable(Object? value) {
    try {
      jsonEncode(value);
      return value;
    } on JsonCyclicError {
      return null;
    } on JsonUnsupportedObjectError {
      if (value is List) {
        final kept = value.map(_encodable).where((item) => item != null).toList();
        return kept.isEmpty ? null : kept;
      }
      if (value is Map) {
        final kept = <String, dynamic>{};
        value.forEach((key, item) {
          final encodable = _encodable(item);
          if (encodable != null) kept['$key'] = encodable;
        });
        return kept.isEmpty ? null : kept;
      }
      return null;
    }
  }

  /// HC request
  Future<void> _attemptHealthCheck() async {
    L.d('Attempting health check request');
    if (_didSendHealthCheckThisInit) {
      L.v('Did already sent HC request at init, skipping.');
      return;
    }
    if (!(_sbs?.networkingEnabled ?? true)) {
      L.d('Networking disabled (SBS), skipping HC request');
      return;
    }
    _didSendHealthCheckThisInit = true;
    try {
      final hc = <String, dynamic>{
        'el': _logErrorCount,
        'wl': _logWarningCount,
        'sc': _lastFailedStatusCode ?? "",
        'em': _lastFailedErrorMessage ?? ""
      };
      final metrics = {'_app_version': SdkInternal.appVersion};
      final req = _prepareRequest({'hc': hc, 'metrics': metrics});
      if (req == null) {
        L.v('Health check request payload could not be prepared, skipping send');
        return;
      }
      _attachDynamicRequestMeta(req);
      final resp = await _network.makeRequest(req, Endpoints.i);
      final ok = _network.isResponseValid(resp, acceptJSON: false);
      if (ok) {
        _logErrorCount = 0;
        _logWarningCount = 0;
        _lastFailedStatusCode = null;
        _lastFailedErrorMessage = null;
        L.i('Health check request sent successfully and counters reset');
      } else {
        L.w('Health check failed');
      }
    } catch (e, st) {
      L.w('Health check request attempt error:', error: e, stack: st);
    }
  }

  Future<void> _recordConsentRequest() async {
    final consentMap = <String, bool>{};
    final consentTypes = ['events', 'users', 'feedback', 'metrics', 'views'];
    if (_consentGranted) {
      for (final ct in consentTypes) {
        consentMap[ct] = true;
      }
    } else {
      for (final ct in consentTypes) {
        consentMap[ct] = false;
      }
    }
    final req = _prepareRequest({'consent': consentMap});
    if (req == null) {
      L.v('Consent request payload could not be prepared, skipping enqueue');
      return;
    }
    await _addToRequestQueue(req);
    L.d('Recorded consent request:[$consentMap]');
  }

  /// Clears all in-memory data queues and caches and persists the empty state.
  /// Used when data for the current device/user must be fully discarded.
  Future<void> _clearAllDataQueuesAndCaches() async {
    await _runQueueLocked(() async {
      _eventQueue.clear();
      _requestQueue.clear();
      _userPropertiesNamedCache.clear();
      _customUserPropertiesCache.clear();
      _forgetEventLinks();
      await _persistEventQueue();
      await _persistRequestQueue();
    });
  }

  /// The time for a new event or view. It is always later than the one before, because the server can take two events
  /// with the same time for one.
  DateTime _nextEventTime() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _lastEventTimeMs = nowMs > _lastEventTimeMs ? nowMs : _lastEventTimeMs + 1;
    return DateTime.fromMillisecondsSinceEpoch(_lastEventTimeMs);
  }

  /// Forgets the last event and views, so that what is recorded next is not linked to them.
  void _forgetEventLinks() {
    _previousEventId = '';
    _currentViewId = '';
    _previousViewId = '';
  }

  Future<void> _getOutOfUnknownConsentState(bool granted) async {
    if (!_isInUnknownConsentState) {
      L.v('Not in unknown consent state, nothing to do');
      return;
    }
    L.i('Exiting unknown consent state');
    _isInUnknownConsentState = false;
    // ignore: discarded_futures
    _sbs?.fetchAndApply();
    // ignore: discarded_futures
    _attemptHealthCheck();
    if (granted) {
      L.i('Consent granted upon exiting unknown consent state, resuming normal operations');
      _viewsModule?._persistActiveViewState();
      await processEventsAndRequests();
    } else {
      L.i('Consent not granted upon exiting unknown consent state, data will be removed');
      await _clearAllDataQueuesAndCaches();
    }

    // At the end we want to report consent status regardless.
    await _recordConsentRequest();
  }

  /// Changes the server URL. Every request sent from now on goes to [serverUrl], including the requests already
  /// queued. It must be an http or https URL with a host; trailing "/" characters are removed. An invalid URL is
  /// ignored. The URL is kept in memory only: the next init uses the URL from the config again.
  /// After the change, the consent state is queued and the SDK behavior settings are fetched from the new server.
  Future<void> changeServerUrl(String serverUrl) async {
    if (_guardDisposed('changeServerUrl')) return;
    final String newServerUrl;
    try {
      newServerUrl = config.copyWith(serverUrl: serverUrl).serverUrl;
    } on ArgumentError catch (e) {
      L.e('changeServerUrl called with an invalid server URL [$serverUrl]: ${e.message}');
      return;
    }
    if ((Uri.tryParse(newServerUrl)?.host ?? '').isEmpty) {
      L.e('changeServerUrl called with a server URL without a host [$serverUrl]');
      return;
    }
    L.i('Changing server URL from [${config.serverUrl}] to [$newServerUrl]');
    _config = config.copyWith(serverUrl: newServerUrl);
    _network.baseUrl = newServerUrl;
    await _catchUpAfterTargetChange();
  }

  /// Changes the app key. New requests carry [appKey], while the requests already queued keep their app key
  /// (see [replaceAllAppKeysInQueueWithCurrentAppKey] and [removeDifferentAppKeysFromQueue]).
  /// Before the change, the active view is ended and pending events and user properties are queued with the old key.
  /// An empty key or the "YOUR_APP_KEY" placeholder is ignored, and so is the current key. The key is kept in memory
  /// only: the next init uses the key from the config again.
  /// After the change, the consent state is queued and the SDK behavior settings are fetched for the new app.
  Future<void> changeAppKey(String appKey) async {
    if (_guardDisposed('changeAppKey')) return;
    final String newAppKey;
    try {
      newAppKey = config.copyWith(appKey: appKey).appKey;
    } on ArgumentError catch (e) {
      L.e('changeAppKey called with an invalid app key [$appKey]: ${e.message}');
      return;
    }
    if (newAppKey == 'YOUR_APP_KEY') {
      L.e('changeAppKey called with the placeholder app key [$appKey]');
      return;
    }
    if (newAppKey == config.appKey) {
      L.d('changeAppKey called with the current app key, no change needed');
      return;
    }
    L.i('Changing app key from [${config.appKey}] to [$newAppKey]');
    await _viewsModule?._endIfActive();
    await _bundleEventQueue();
    await _enqueueUserPropertiesCache();
    _forgetEventLinks();
    _config = config.copyWith(appKey: newAppKey);
    await _catchUpAfterTargetChange();
  }

  /// Tells a new server or app what it needs right after [changeServerUrl] or [changeAppKey]: queues the consent
  /// state and fetches the SDK behavior settings, while the stored settings stay in use until the answer arrives.
  Future<void> _catchUpAfterTargetChange() async {
    await _recordConsentRequest();
    // ignore: discarded_futures
    _sbs?.fetchAndApply();
  }

  /// Removes every event and request that is queued but not sent yet. A request already on its way is not stopped.
  /// The active view, pending user properties and the health check counters stay as they are.
  Future<void> flushQueues() async {
    if (_guardDisposed('flushQueues')) return;
    L.i('Flushing queues: removing [${_eventQueue.length}] events and [${_requestQueue.length}] requests');
    _eventQueue.clear();
    _requestQueue.clear();
    await _persistEventQueue();
    await _persistRequestQueue();
  }

  /// Sets the app key of every queued request to the current app key, so that they are sent to the current app.
  Future<void> replaceAllAppKeysInQueueWithCurrentAppKey() async {
    if (_guardDisposed('replaceAllAppKeysInQueueWithCurrentAppKey')) return;
    L.i('Replacing the app key of [${_requestQueue.length}] queued requests with [${config.appKey}]');
    for (final request in _requestQueue) {
      request['app_key'] = config.appKey;
    }
    await _persistRequestQueue();
  }

  /// Removes every queued request whose app key differs from the current app key.
  Future<void> removeDifferentAppKeysFromQueue() async {
    if (_guardDisposed('removeDifferentAppKeysFromQueue')) return;
    final queuedBefore = _requestQueue.length;
    // Requests stored in the legacy query string format can load the app key as a number.
    _requestQueue.removeWhere((request) => request['app_key']?.toString() != config.appKey);
    L.i('Removed [${queuedBefore - _requestQueue.length}] queued requests with an app key other than the current one');
    await _persistRequestQueue();
  }

  bool _disposed = false;

  /// Disposes this instance: cancels timer, optionally flushes pending events & requests, closes network client.
  Future<void> dispose({bool flush = true}) async {
    if (_disposed) {
      L.v('Dispose called on an already disposed instance, skipping');
      return;
    }
    _internalTimer?.cancel();
    _internalTimer = null;
    _serverConfigTimer?.cancel();
    _serverConfigTimer = null;

    // End active view before flushing so duration is captured.
    try {
      await _viewsModule?._endIfActive();
    } catch (_) {}
    // Ensure heartbeat is cancelled even if _endIfActive returned early.
    _viewsModule?._cancelHeartbeat();
    if (flush) {
      try {
        // Ensure any remaining events & user properties become requests.
        await processEventsAndRequests();
      } catch (e, st) {
        L.e('Dispose flush failed', error: e, stack: st);
      }
    }
    _disposed = true;
    try {
      _disposeLifecycleListener?.call();
      _disposeLifecycleListener = null;
    } catch (_) {}
    try {
      _network.close();
    } catch (e, st) {
      L.e('Network client close failed', error: e, stack: st);
    }
    L.i('Disposed SDK instance key=[$instanceKey]');
  }

  /// Helper guarding public calls after disposal.
  bool get isDisposed => _disposed;

  // Namespaced public accessors
  EventsModule get events => _eventsModule ??= EventsModule(this);
  UsersModule get users => _usersModule ??= UsersModule(this);
  ConsentsModule get consents => _consentsModule ??= ConsentsModule(this);
  ViewsModule get views => _viewsModule ??= ViewsModule(this);
  DeviceIdModule get id => _deviceIdModule ??= DeviceIdModule(this);

  /// Keeps the values a segmentation can have: strings, finite numbers, booleans and lists of them.
  /// Everything else is removed with a warning, also from a list. A list that has nothing else is removed as a whole.
  Map<String, dynamic> _supportedSegmentation(Map<String, dynamic> input) {
    bool isSupported(Object? value) => value is String || value is bool || (value is num && value.isFinite);
    final out = <String, dynamic>{};
    input.forEach((key, value) {
      final given = value is List ? value : [value];
      final supported = given.where(isSupported).toList();
      if (supported.length < given.length) {
        L.w('Segmentation value for key [$key] has an unsupported type, it is removed');
      }
      if (supported.isNotEmpty || given.isEmpty) {
        out[key] = value is List ? supported : value;
      }
    });
    return out;
  }

  Map<String, dynamic> _sanitizeSegmentation(Map<String, dynamic> input) {
    final out = <String, dynamic>{};
    if (input.isEmpty) return out;
    int added = 0;
    input.forEach((k, v) {
      if (added >= _sbs!.segmentationValuesLimit) return;
      var key = _truncateKeyIfNeeded(k);
      dynamic value = v;
      if (value is String) {
        value = _truncateValueIfNeeded(value);
      }
      // nested map or list
      if (value is Map || value is List) {
        if (value is Map) {
          if (value.length > _sbs!.segmentationValuesLimit) {
            L.w('Segmentation value for key [$key] too long, truncating');
            value = _truncateValueIfNeeded(value.toString()); // TODO: too much?
          }
        } else if (value is List) {
          if (value.length > _sbs!.segmentationValuesLimit) {
            L.w('Segmentation value for key [$key] too long, truncating');
            value = value.sublist(0, _sbs!.segmentationValuesLimit);
          }
        }
      }

      out[key] = value;
      added++;
    });
    return out;
  }

  String _truncateKeyIfNeeded(String key) {
    if (key.length > _sbs!.keyLengthLimit) {
      L.w('Key too long truncating [$key]');
      return key.substring(0, _sbs!.keyLengthLimit);
    }
    return key;
  }

  String _truncateValueIfNeeded(String value) {
    if (value.length > _sbs!.valueSizeLimit) {
      L.w('Value too long truncating [$value]');
      return value.substring(0, _sbs!.valueSizeLimit);
    }
    return value;
  }

  Map<String, dynamic>? removeGraylistedSegmentation(Map<String, dynamic>? segmentation, String? eventKey) {
    if (segmentation != null && segmentation.isNotEmpty) {
      final keysToRemove = <String>{};
      segmentation.forEach((k, v) {
        if (_sbs!.segmentationWhitelist.isNotEmpty) {
          if (!_sbs!.segmentationWhitelist.contains(k)) {
            keysToRemove.add(k);
            L.w('Seg ["$k"] dropped: not in whitelist');
          }
        } else if (_sbs!.segmentationBlacklist.contains(k)) {
          keysToRemove.add(k);
          L.w('Seg ["$k"] dropped: blacklisted segmentation key');
        }

        if (_sbs!.eventSegmentationWhitelist.isNotEmpty) {
          if (eventKey != null && _sbs!.eventSegmentationWhitelist.containsKey(eventKey)) {
            final eventWhitelist = _sbs!.eventSegmentationWhitelist[eventKey];
            if (eventWhitelist is List && !eventWhitelist.contains(k)) {
              keysToRemove.add(k);
              L.w('Seg ["$k"] dropped: not in whitelist for event [$eventKey]');
            } else if (eventWhitelist is List && eventWhitelist.contains(k)) {
              if (keysToRemove.contains(k)) {
                keysToRemove.remove(k);
                L.d('Seg ["$k"] re-added: whitelisted for event [$eventKey]');
              }
            }
          }
        } else if (eventKey != null && _sbs!.eventSegmentationBlacklist.containsKey(eventKey)) {
          final eventBlacklist = _sbs!.eventSegmentationBlacklist[eventKey];
          if (eventBlacklist is List && eventBlacklist.contains(k)) {
            keysToRemove.add(k);
            L.w('Seg ["$k"] dropped: blacklisted segmentation for key [$eventKey]');
          }
        }
      });
      for (final key in keysToRemove) {
        segmentation.remove(key);
      }
    }
    return segmentation;
  }
}

/// Global manager for multi-instance support with dispose handling.
class Countly {
  static final Map<String, CountlyInstance> _instances = {};

  /// Returns default instance if already initialized, else null.
  static CountlyInstance? get defaultInstance => _instances['default'];

  static Future<CountlyInstance> init(CountlyConfig config, {String instanceKey = 'default'}) async {
    final existing = _instances[instanceKey];
    if (existing != null) {
      existing.L.w('Replacing existing SDK instance key=[$instanceKey], disposing old instance');
      await existing.dispose(flush: true);
      _instances.remove(instanceKey);
    }
    final inst = await CountlyInstance.create(config, instanceKey: instanceKey);
    _instances[instanceKey] = inst;
    return inst;
  }

  static CountlyInstance? instance(String key) => _instances[key];

  /// Disposes a specific instance by key; returns true if disposed.
  static Future<bool> disposeInstance(String key, {bool flush = true}) async {
    final inst = _instances.remove(key);
    if (inst == null) return false;
    await inst.dispose(flush: flush);
    return true;
  }

  /// Disposes all instances.
  static Future<void> disposeAll({bool flush = true}) async {
    final entries = List<MapEntry<String, CountlyInstance>>.from(_instances.entries);
    _instances.clear();
    for (final e in entries) {
      await e.value.dispose(flush: flush);
    }
  }
}
