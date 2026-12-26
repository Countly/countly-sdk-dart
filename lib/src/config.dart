import 'dart:async';
import 'package:meta/meta.dart';

import 'networking.dart';
import 'platform_environment.dart';

/// Storage mode for the SDK. Persistent uses platform storage, memory is ephemeral.
enum StorageMode { persistent, memory }

/// Logging levels ordered by verbosity.
enum LogLevel { error, warning, info, debug, verbose }

/// User provided custom storage method signatures.
typedef StorageReadFn = FutureOr<String?> Function(String key);
typedef StorageWriteFn = FutureOr<void> Function(String key, String value);
typedef StorageRemoveFn = FutureOr<void> Function(String key);
typedef StorageKeysFn = FutureOr<List<String>> Function();

/// Wrapper of custom storage methods.
class CustomStorageMethods {
  final StorageReadFn? read;
  final StorageWriteFn? write;
  final StorageRemoveFn? remove;
  final StorageKeysFn? keys;

  const CustomStorageMethods({this.read, this.write, this.remove, this.keys});

  bool get hasAny => read != null || write != null || remove != null || keys != null;
}

/// Immutable configuration for an SDK instance.
@immutable
class CountlyConfig {
  /// Application key (mandatory)
  final String appKey;

  /// Base server URL without trailing slash. (mandatory)
  final String serverUrl;

  /// Optional device id.
  final String? deviceId;

  /// Optional initial user properties.
  final Map<String, dynamic>? userProperties;

  /// Storage mode selection. If null, engine falls back to memory in storage layer.
  final StorageMode? storageMode;

  /// Custom storage overrides (optional).
  final CustomStorageMethods? storageMethods;

  /// Logging level (verbose by default).
  final LogLevel logLevel;

  /// Optional custom logger implementing [SdkLogger] interface.
  final SdkLogger? logger;

  /// SDK internal logging. (disabled by default)
  final bool enableSDKLogs;

  /// Internal: If true, visual warnings (toasts) will be shown for SDK errors and warnings. (default: false)
  final bool enableVisualWarnings;

  /// If true, consent will be given to SDK to enable features requiring consent. (default: false)
  final bool giveConsent;

  /// If true, SDK will start with consent granted however it will restrain from sending data until explicit consent is given. (default: false)
  final bool startWithUnknownConsent;

  /// Optional custom request headers to be applied to every network request.
  /// Header names are case-insensitive per HTTP spec. Values must be String.
  /// SDK will merge these with its own required headers (Content-Type, Accept)
  /// with custom values taking precedence if they collide (except Content-Type
  /// which will only be overridden if explicitly provided).
  final Map<String, String>? customRequestHeaders;

  /// Optional override for SDK detected device metrics.
  /// Used only during initial metrics collection on SDK init.
  final Map<String, dynamic>? deviceMetricOverrides;

  /// Maximum length of all string keys: event keys, view names, segmentation keys and custom user property keys.
  /// Longer keys are truncated. Values below 1 are ignored. A key length limit from SDK Behavior Settings
  /// ('lkl') takes precedence over this value. (default: 128 chars)
  final int? maxKeyLength;

  /// Maximum length of string values: segmentation values and user properties, except the picture. Longer values are
  /// truncated. Values below 1 are ignored. A value size limit from SDK Behavior Settings ('lvs') takes precedence over
  /// this value. (default: 256 chars)
  final int? maxValueSize;

  /// Maximum length of the user property 'picture', which is a URL. A longer one is truncated. Values below 1 are
  /// ignored. (default: 4096 chars)
  final int? maxValueSizePicture;

  /// Maximum number of segmentation entries of an event or view. Entries over the limit are dropped. Values below 1 are
  /// ignored. A segmentation limit from SDK Behavior Settings ('lsv') takes precedence over this value. (default: 100)
  final int? maxSegmentationValues;

  /// Number of events that go into one request. When this many events wait, the next one moves them to the request
  /// queue. Values below 1 are ignored. An event queue size from SDK Behavior Settings ('eqs') takes precedence over
  /// this value. (default: 100)
  final int? eventQueueSizeToSend;

  /// Maximum number of requests that wait to be sent. When the queue is full, the oldest request is removed. Values
  /// below 1 are ignored. A request queue size from SDK Behavior Settings ('rqs') takes precedence over this value.
  /// (default: 1000)
  final int? maxRequestQueueSize;

  /// Interval of the update timer in seconds. On every tick, the recorded events, user properties and requests are sent.
  /// Values below 1 are ignored. An interval from SDK Behavior Settings ('sui') takes precedence over this value.
  /// (default: 60)
  final int? updateSessionTimerDelay;

  /// Time in seconds that a request waits for the server. After it, the request counts as failed and is sent again later.
  /// Values below 1 are ignored. (default: 60)
  final int? requestTimeoutDuration;

  /// SBS data to be used in first init.
  final Map<String, dynamic> sbs;

  /// Internal: Disable migration of data from native SDKs (Android/iOS).
  final bool disableOldDataMigration;

  /// If true, request bodies between 1 KB and 1 MB are sent gzip-compressed, once the server's SDK Behavior Settings
  /// answer says it reads them. A compressed request that the server, or something in front of it, answers without
  /// accepting it stops compression until the next SDK Behavior Settings answer says again that the server reads
  /// compressed bodies. Browsers without CompressionStream keep sending plain bodies. (default: false)
  final bool enableRequestCompression;

  /// Internal: Platform environment adapters.
  final CountlyPlatformEnvironment platformEnvironment;

  /// Internal: SDK version override for request payloads.
  @visibleForTesting
  final String? sdkVersionOverride;

  /// Internal: SDK name override for request payloads.
  @visibleForTesting
  final String? sdkNameOverride;

  /// Internal: Testing related network client injection used for SDK tests only.
  @visibleForTesting
  final NetworkClient? networkClientOverride;

  const CountlyConfig._({
    required this.appKey,
    required this.serverUrl,
    required this.deviceId,
    required this.userProperties,
    required this.storageMode,
    required this.storageMethods,
    required this.startWithUnknownConsent,
    required this.logLevel,
    required this.logger,
    required this.giveConsent,
    required this.enableSDKLogs,
    required this.enableVisualWarnings,
    required this.customRequestHeaders,
    required this.deviceMetricOverrides,
    required this.maxKeyLength,
    required this.maxValueSize,
    required this.maxValueSizePicture,
    required this.maxSegmentationValues,
    required this.eventQueueSizeToSend,
    required this.maxRequestQueueSize,
    required this.updateSessionTimerDelay,
    required this.requestTimeoutDuration,
    required this.sbs,
    required this.disableOldDataMigration,
    required this.enableRequestCompression,
    required this.platformEnvironment,
    required this.sdkVersionOverride,
    required this.sdkNameOverride,
    required this.networkClientOverride,
  });

  factory CountlyConfig({
    required String appKey,
    required String serverUrl,
    String? deviceId,
    Map<String, dynamic>? userProperties,
    @visibleForTesting StorageMode? storageMode,
    @visibleForTesting CustomStorageMethods? storageMethods,
    bool startWithUnknownConsent = false,
    LogLevel logLevel = LogLevel.verbose,
    Map<String, dynamic>? deviceMetricOverrides,
    SdkLogger? logger,
    bool enableSDKLogs = false,
    bool enableVisualWarnings = false,
    bool giveConsent = false,
    Map<String, String>? customRequestHeaders,
    int? maxKeyLength,
    int? maxValueSize,
    int? maxValueSizePicture,
    int? maxSegmentationValues,
    int? eventQueueSizeToSend,
    int? maxRequestQueueSize,
    int? updateSessionTimerDelay,
    int? requestTimeoutDuration,
    Map<String, dynamic> sbs = const {},
    bool disableOldDataMigration = false,
    bool enableRequestCompression = false,
    CountlyPlatformEnvironment platformEnvironment = const CountlyPlatformEnvironment(),
    String? sdkVersionOverride,
    String? sdkNameOverride,
    @visibleForTesting NetworkClient? networkClientOverride,
  }) {
    if (appKey.isEmpty || appKey.trim().isEmpty) {
      throw ArgumentError('app_key cannot be empty');
    }
    if (serverUrl.isEmpty) {
      throw ArgumentError('server_url cannot be empty');
    }
    if (!serverUrl.startsWith('http://') && !serverUrl.startsWith('https://')) {
      /// TODO: too strict?
      throw ArgumentError('server_url must start with http:// or https://');
    }
    if (customRequestHeaders != null) {
      for (final e in customRequestHeaders.entries) {
        if (e.key.trim().isEmpty) {
          throw ArgumentError('customRequestHeaders contains empty header name');
        }
        if (e.value.trim().isEmpty) {
          throw ArgumentError('customRequestHeaders header [${e.key}] has empty value');
        }
      }
    }
    if (sdkVersionOverride != null && sdkVersionOverride.trim().isEmpty) {
      throw ArgumentError('sdkVersionOverride cannot be empty');
    }
    if (sdkNameOverride != null && sdkNameOverride.trim().isEmpty) {
      throw ArgumentError('sdkNameOverride cannot be empty');
    }

    /// remove trailing slashes
    final normalized = serverUrl.replaceFirst(RegExp(r'/+$'), '');
    final trimmedAppKey = appKey.trim();

    return CountlyConfig._(
        appKey: trimmedAppKey,
        serverUrl: normalized,
        deviceId: deviceId,
        userProperties: userProperties == null ? null : Map.unmodifiable(Map.of(userProperties)),
        storageMode: storageMode,
        storageMethods: storageMethods,
        startWithUnknownConsent: startWithUnknownConsent,
        logLevel: logLevel,
        logger: logger,
        giveConsent: giveConsent,
        enableSDKLogs: enableSDKLogs,
        enableVisualWarnings: enableVisualWarnings,
        customRequestHeaders: customRequestHeaders == null ? null : Map.unmodifiable(Map.of(customRequestHeaders)),
        deviceMetricOverrides: deviceMetricOverrides == null ? null : Map.unmodifiable(Map.of(deviceMetricOverrides)),
        maxKeyLength: maxKeyLength,
        maxValueSize: maxValueSize,
        maxValueSizePicture: maxValueSizePicture,
        maxSegmentationValues: maxSegmentationValues,
        eventQueueSizeToSend: eventQueueSizeToSend,
        maxRequestQueueSize: maxRequestQueueSize,
        updateSessionTimerDelay: updateSessionTimerDelay,
        requestTimeoutDuration: requestTimeoutDuration,
        sbs: Map.of(sbs),
        disableOldDataMigration: disableOldDataMigration,
        enableRequestCompression: enableRequestCompression,
        platformEnvironment: platformEnvironment,
        sdkVersionOverride: sdkVersionOverride?.trim(),
        sdkNameOverride: sdkNameOverride?.trim(),
        networkClientOverride: networkClientOverride);
  }

  CountlyConfig copyWith({
    String? appKey,
    String? serverUrl,
    String? deviceId,
    Map<String, dynamic>? userProperties,
    StorageMode? storageMode,
    CustomStorageMethods? storageMethods,
    bool? startWithUnknownConsent,
    LogLevel? logLevel,
    Map<String, dynamic>? deviceMetricOverrides,
    SdkLogger? logger,
    bool? enableSDKLogs,
    bool? enableVisualWarnings,
    bool? giveConsent,
    Map<String, String>? customRequestHeaders,
    int? maxKeyLength,
    int? maxValueSize,
    int? maxValueSizePicture,
    int? maxSegmentationValues,
    int? eventQueueSizeToSend,
    int? maxRequestQueueSize,
    int? updateSessionTimerDelay,
    int? requestTimeoutDuration,
    Map<String, dynamic>? sbs,
    bool? disableOldDataMigration,
    bool? enableRequestCompression,
    CountlyPlatformEnvironment? platformEnvironment,
    String? sdkVersionOverride,
    String? sdkNameOverride,
    @visibleForTesting NetworkClient? networkClientOverride,
  }) {
    return CountlyConfig(
      appKey: appKey ?? this.appKey,
      serverUrl: serverUrl ?? this.serverUrl,
      deviceId: deviceId ?? this.deviceId,
      userProperties: userProperties ?? this.userProperties,
      storageMode: storageMode ?? this.storageMode,
      storageMethods: storageMethods ?? this.storageMethods,
      startWithUnknownConsent: startWithUnknownConsent ?? this.startWithUnknownConsent,
      logLevel: logLevel ?? this.logLevel,
      deviceMetricOverrides: deviceMetricOverrides ?? this.deviceMetricOverrides,
      logger: logger ?? this.logger,
      enableSDKLogs: enableSDKLogs ?? this.enableSDKLogs,
      enableVisualWarnings: enableVisualWarnings ?? this.enableVisualWarnings,
      giveConsent: giveConsent ?? this.giveConsent,
      customRequestHeaders: customRequestHeaders ?? this.customRequestHeaders,
      maxKeyLength: maxKeyLength ?? this.maxKeyLength,
      maxValueSize: maxValueSize ?? this.maxValueSize,
      maxValueSizePicture: maxValueSizePicture ?? this.maxValueSizePicture,
      maxSegmentationValues: maxSegmentationValues ?? this.maxSegmentationValues,
      eventQueueSizeToSend: eventQueueSizeToSend ?? this.eventQueueSizeToSend,
      maxRequestQueueSize: maxRequestQueueSize ?? this.maxRequestQueueSize,
      updateSessionTimerDelay: updateSessionTimerDelay ?? this.updateSessionTimerDelay,
      requestTimeoutDuration: requestTimeoutDuration ?? this.requestTimeoutDuration,
      sbs: sbs ?? this.sbs,
      disableOldDataMigration: disableOldDataMigration ?? this.disableOldDataMigration,
      enableRequestCompression: enableRequestCompression ?? this.enableRequestCompression,
      platformEnvironment: platformEnvironment ?? this.platformEnvironment,
      sdkVersionOverride: sdkVersionOverride ?? this.sdkVersionOverride,
      sdkNameOverride: sdkNameOverride ?? this.sdkNameOverride,
      networkClientOverride: networkClientOverride ?? this.networkClientOverride,
    );
  }
}

abstract class SdkLogger {
  bool isEnabled(LogLevel level);
  void log(LogLevel level, String message, {Object? error, StackTrace? stack});
}

class DefaultSdkLogger implements SdkLogger {
  final LogLevel level;
  DefaultSdkLogger(this.level);
  @override
  bool isEnabled(LogLevel l) => l.index <= level.index;
  @override
  void log(LogLevel level, String message, {Object? error, StackTrace? stack}) {
    if (!isEnabled(level)) return;
    final prefix = level.name.toUpperCase();
    final buffer = StringBuffer('[c][$prefix] $message');
    if (error != null) buffer.write(' | error=$error');
    if (stack != null) buffer.write('\n$stack');
    // ignore: avoid_print
    print(buffer.toString());
  }
}
