part of '../main.dart';

class EventsModule {
  final CountlyInstance _i;
  EventsModule(this._i);

  /// Records an event with the given parameters.
  /// The [key] must be non-empty and is the only required parameter.
  /// The [count] defaults to 1 if not provided.
  /// The [sum] and [dur] are optional double values.
  /// The [segmentation] is an optional map of key-value pairs: strings, numbers, booleans or lists of them.
  /// Other values are removed.
  Future<void> record(
      {required String key, int? count, double? sum, double? dur, Map<String, dynamic>? segmentation}) async {
    if (_i._guardDisposed('events.record')) return;
    if (!_i.hasConsentInternal()) {
      _i.L.w('Event ["$key"] dropped: missing consent');
      return;
    }
    if (_i._sbs!.isCustomEventTrackingAllowed == false) {
      _i.L.d('Event tracking disabled (SBS), skipping event record');
      return;
    }
    if (key.isEmpty) {
      _i.L.e('events.record called with empty key');
      return;
    }
    if (_i._sbs!.eventBlacklist.contains(key)) {
      _i.L.w('Event ["$key"] dropped: blacklisted key');
      return;
    } else if (_i._sbs!.eventWhitelist.isNotEmpty) {
      if (!_i._sbs!.eventWhitelist.contains(key)) {
        _i.L.w('Event ["$key"] dropped: not in whitelist');
        return;
      }
    }

    if (count != null && count < 1) {
      _i.L.w('Event ["$key"]: the count [$count] is below 1, 1 is used');
      count = 1;
    }
    if (sum != null && !sum.isFinite) {
      _i.L.w('Event ["$key"]: the sum [$sum] is not a finite number, it is ignored');
      sum = null;
    }
    if (dur != null && (dur < 0 || !dur.isFinite)) {
      _i.L.w('Event ["$key"]: the duration [$dur] is negative or not a finite number, it is ignored');
      dur = null;
    }

    segmentation = _i.removeGraylistedSegmentation(segmentation, key); // both whitelist and blacklist
    key = _i._truncateKeyIfNeeded(key);
    final ts = _i._nextEventTime();
    Map<String, dynamic> segOut = {};
    if (segmentation != null && segmentation.isNotEmpty) {
      segOut.addAll(_i._sanitizeSegmentation(_i._supportedSegmentation(segmentation)));
    }

    final evt = <String, dynamic>{
      'key': key,
      'count': count ?? 1,
      if (sum != null) 'sum': sum,
      if (dur != null) 'dur': dur,
      if (segOut.isNotEmpty) 'segmentation': segOut,
      'timestamp': ts.millisecondsSinceEpoch,
      'hour': ts.hour,
      'dow': ts.weekday % 7,
      ..._linksOf(key),
    };
    _i.L.d(
        'Recording event key=[$key] count=[${count ?? 1}] sum=[${sum ?? 'n/a'}] dur=[${dur ?? 'n/a'}] segmentation=[${segmentation != null ? segmentation.toString() : 'n/a'}]');
    await _i._enqueueUserPropertiesCache();
    await _i._addToEventQueue(evt);
    _i._previousEventKey = key;
  }

  /// Gives an event its ID and links it to the current view. A custom event is also linked to the custom event
  /// recorded before it.
  Map<String, dynamic> _linksOf(String key) {
    final id = const Uuid().v4();
    final links = <String, dynamic>{'id': id, 'cvid': _i._currentViewId};
    if (!key.startsWith('[CLY]_')) {
      links['peid'] = _i._previousEventId;
      _i._previousEventId = id;
    }
    return links;
  }

  /// Collects device metrics and adds a request to request queue.
  /// The provided [metricOverride] map is shallow-merged onto collected values (overriding conflicts).
  Future<void> recordMetrics({Map<String, dynamic>? metricOverride}) async {
    if (_i._guardDisposed('events.recordMetrics')) return;
    if (!_i.hasConsentInternal()) {
      _i.L.v('Metrics collection skipped: missing consent');
      return;
    }
    final metrics = _i._platformEnvironment.metricsAdapter.collectMetrics();
    if (metricOverride != null && metricOverride.isNotEmpty) {
      metrics.addAll(_i._sanitizeSegmentation(metricOverride));
    }
    final req = _i._prepareRequest({'metrics': metrics});
    if (req == null) return;
    await _i._enqueueUserPropertiesCache();
    await _i._addToRequestQueue(req);
    _i.L.d('Recorded metrics request: [${metrics.toString()}]');
  }
}
