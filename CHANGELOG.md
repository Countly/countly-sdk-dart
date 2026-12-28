## XX.XX.XX

* ! Minor breaking change ! Objects in the segmentation of events and views are now removed with a warning, as the dashboard cannot show them. Use strings, numbers, booleans or lists of them.
* ! Minor breaking change ! A user property with the value `null` is now ignored with a warning, before it was deleted on the server. Use an empty string to delete a property.

* Added `multiply(key, value)` to the Users Module (sdk.users) to multiply a numeric custom user property by the given value
* Added `maxKeyLength` to `CountlyConfig` to limit the length of all string keys (default 128 chars). A key length limit from SDK Behavior Settings takes precedence over it.
* Added `maxValueSize`, `maxValueSizePicture` and `maxSegmentationValues` to `CountlyConfig` to change the other size limits. The defaults stay the same.
* Added `eventQueueSizeToSend`, `maxRequestQueueSize`, `updateSessionTimerDelay` and `requestTimeoutDuration` to `CountlyConfig` to change the queue sizes, the send interval and the request timeout. The defaults stay the same.
* Added `changeServerUrl(serverUrl)` to the SDK instance to change the server URL after init
* Added `changeAppKey(appKey)` to the SDK instance to change the app key after init
* Added `flushQueues()`, `replaceAllAppKeysInQueueWithCurrentAppKey()` and `removeDifferentAppKeysFromQueue()` to the SDK instance to manage the request queue
* Added `enableRequestCompression` to `CountlyConfig`. Request bodies between 1 KB and 1 MB are then sent gzip-compressed, once the server's SDK Behavior Settings answer says it reads them. Browsers without `CompressionStream` keep sending plain bodies.
* Views are now recorded as soon as they start, and their duration follows when they end. Each view sends two events instead of one.
* Events and views now carry IDs that link them to the view and the custom event before them
* Mitigated an issue where a queued request could be lost if the request queue overflowed during a send
* Mitigated an issue where users whose device ID the app provides were not counted as identified on the dashboard
* Mitigated an issue where a view that was open when consent was revoked was later reported with the time after it
* Mitigated an issue where events recorded in the same millisecond could be counted as one event by the server
* Mitigated an issue where a user property that cannot be sent, such as `NaN`, made every later call throw an exception and stopped all sending until the next start
* Mitigated an issue where `NaN` or infinity as the sum or duration of an event threw an exception into the app
* Mitigated an issue where an event with a count below 1 or a negative duration was sent with these values. A count of 1 and no duration are used now.
* Mitigated an issue where only the last of several changes of a user property was sent. `pushToArray`, `addToSet` and `pullFromArray` now collect their values, `multiply` calls multiply, and different changes are sent one after the other.
* Mitigated an issue where user properties that were not sent yet were sent when the consent was revoked

## 26.1.0

* Initial SDK release with the following functionalities:

* Initialization:
  * `Countly.init(config)` - Initialize the SDK with configuration
  * `Countly.defaultInstance` - Access the default SDK instance
  * `Countly.instance(key)` - Access a specific SDK instance by key
  * `Countly.disposeInstance(key)` - Dispose a specific SDK instance
  * `Countly.disposeAll()` - Dispose all SDK instances
  * Multi-instance support with unique instance keys

* Configuration Options (CountlyConfig)
  * `appKey` (required) - Application key
  * `serverUrl` (required) - Server URL (http:// or https://)
  * `deviceId` - Custom device ID (auto-generated if not provided)
  * `userProperties` - Initial user properties to set
  * `storageMode` - Storage mode (persistent or memory)
  * `storageMethods` - Custom storage implementation
  * `startWithUnknownConsent` - Start in unknown consent mode
  * `giveConsent` - Grant consent at initialization
  * `logLevel` - Logging verbosity level (error, warning, info, debug, verbose)
  * `logger` - Custom logger implementation (SdkLogger interface)
  * `enableSDKLogs` - Enable SDK internal logging
  * `customRequestHeaders` - Custom HTTP headers for requests
  * `deviceMetricOverrides` - Override collected device metrics
  * `sbs` - Initial SDK Behavior Settings

* Events Module (sdk.events)
  * `record(key, count, sum, dur, segmentation)` - Record custom events with optional parameters
  * `recordMetrics(metricOverride)` - Record device metrics with optional overrides
  * Segmentation support for strings, numbers, booleans, and lists

* Views Module (sdk.views)
  * `startAutoStoppedView(viewName, {segmentation})` - Start an auto-stopped view
  * `endActiveView({segmentation})` - End the currently active view
  * Automatic view duration tracking with heartbeat mechanism
  * View state recovery after app restart

* Users Module (sdk.users)
  * `setProperties(props)` - Set user properties (named and custom)
  * `pushToArray(key, values)` - Add values to array property (allows duplicates)
  * `addToSet(key, values)` - Add unique values to array property
  * `pullFromArray(key, values)` - Remove values from array property
  * Named properties: name, username, email, organization, phone, picture, gender, byear

* Consents Module (sdk.consents)
  * `giveConsent()` - Grant consent for data collection
  * `revokeConsent()` - Revoke consent and clear data
  * Unknown consent state support

* Device ID Module (sdk.id)
  * `changeWithMerge(newDeviceId)` - Change device ID with server-side merge
  * `changeWithoutMerge(newDeviceId)` - Change device ID without merge (new user)
  * `deviceId` - Read-only access to current device ID
  * `deviceIdType` - Read-only access to device ID type (provided/generated)

* SDK Behavior Settings (SBS)
  * Server-side configuration support
  * Automatic SBS fetching and caching
  * Queue size limits (event/request queues)
  * Key/value length limits
  * Tracking control (global, events, views)
  * Event blacklist/whitelist filtering
  * User properties blacklist/whitelist filtering
  * Segmentation blacklist/whitelist filtering
  * Event-specific segmentation filtering

* Storage
  * Persistent storage support
  * Memory-only storage mode for pure Dart
  * Custom storage methods override

* Networking
  * Automatic request queuing and retry
  * Request backoff mechanism
  * Custom HTTP headers support
  * Health check reporting

* Logging
  * Configurable log levels
  * Custom logger implementation support
  