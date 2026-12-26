part of '../main.dart';

class ViewsModule {
  final CountlyInstance _inst;
  ViewsModule(this._inst);

  static const String _viewEventKey = '[CLY]_view';
  static const Set<String> _internalViewSegmentationKeys = {'name', 'visit', 'recovered'};
  static const int _heartbeatInterval = 15; // seconds
  Timer? _heartbeatTimer;
  int _viewTime = 0; // ms
  DateTime? _lastBeatTime;
  Map<String, dynamic>? _activeViewSegmentation;

  /// Starts a view that ends automatically when another view is started or on dispose.
  /// The view is recorded now, and again with its duration when it ends.
  /// [viewName] must be non-empty.
  Future<void> startAutoStoppedView(String viewName, {Map<String, dynamic>? segmentation}) async {
    if (_inst._guardDisposed('views.startAutoStoppedView')) return;

    if (!(_inst._sbs?.isViewTrackingAllowed == true)) {
      _inst.L.d('View tracking disabled (SBS), skipping view start');
      return;
    }

    if (viewName.isEmpty) {
      _inst.L.e('views.startAutoStoppedView called with empty viewName');
      return;
    }
    if (!_inst.hasConsentInternal()) {
      _inst.L.v('View ["$viewName"] dropped: missing consent');
      return;
    }

    final endOfPreviousView = _closeActiveView();
    final now = _inst._nextEventTime();
    final name = _inst._truncateKeyIfNeeded(viewName);
    final viewSegmentation = _prepareViewSegmentation(segmentation);
    _inst._activeViewName = name;
    _inst._activeViewStart = now;
    _inst._previousViewId = _inst._currentViewId;
    _inst._currentViewId = const Uuid().v4();
    _activeViewSegmentation = viewSegmentation;
    _lastBeatTime = now;
    _viewTime = 0;
    _startHeartbeat();
    final startOfView = _viewEvent(now, {...viewSegmentation, 'name': name, 'visit': 1});
    _inst.L.d('Started view name=[$viewName] at [$now]');

    await _recordViewEvents([if (endOfPreviousView != null) endOfPreviousView, startOfView]);
    if (endOfPreviousView != null) await _clearPersistedActiveViewState();
    await _persistActiveViewState();
  }

  /// Ends currently active view if any.
  Future<void> endActiveView({Map<String, dynamic>? segmentation}) async {
    if (_inst._guardDisposed('views.endActiveView')) return;
    await _endIfActive(endSegmentation: segmentation);
  }

  /// Ends currently active view if any. Used on dispose.
  Future<void> _endIfActive({Map<String, dynamic>? endSegmentation}) async {
    final endOfView = _closeActiveView(endSegmentation: endSegmentation);
    if (endOfView == null) return;
    await _recordViewEvents([endOfView]);
    await _clearPersistedActiveViewState();
  }

  /// Closes the active view at once and returns its end event, or null if there is no view to end.
  Map<String, dynamic>? _closeActiveView({Map<String, dynamic>? endSegmentation}) {
    if (!(_inst._sbs?.isViewTrackingAllowed == true)) {
      _inst.L.v('View tracking disabled (SBS), skipping view end');
      return null;
    }

    final name = _inst._activeViewName;
    final start = _inst._activeViewStart;
    if (name == null || start == null || !_inst.hasConsentInternal()) return null;

    final now = _inst._nextEventTime();
    int durMs = now.difference(start).inMilliseconds;
    if (durMs < 0) durMs = 0;
    final segmentation = {...?_activeViewSegmentation, ..._prepareViewSegmentation(endSegmentation), 'name': name};
    final endOfView = _viewEvent(now, segmentation, durMs: durMs);
    _inst.L.d('Ended view name=[$name] durMs=[$durMs] mode=direct-diff');
    _inst._activeViewName = null;
    _inst._activeViewStart = null;
    _viewTime = 0;
    _lastBeatTime = null;
    _activeViewSegmentation = null;
    _cancelHeartbeat();
    return endOfView;
  }

  /// Creates a view event, by default for the current view.
  Map<String, dynamic> _viewEvent(DateTime time, Map<String, dynamic> segmentation,
      {int? durMs, String? id, String? previousId}) {
    return <String, dynamic>{
      'key': _viewEventKey,
      'count': 1,
      if (durMs != null) 'dur': durMs / 1000.0,
      'segmentation': segmentation,
      'timestamp': time.millisecondsSinceEpoch,
      'hour': time.hour,
      'dow': time.weekday % 7,
      'id': id ?? _inst._currentViewId,
      'pvid': previousId ?? _inst._previousViewId,
    };
  }

  /// Records view events after the pending user properties. All of them enter the queue at once, so the events of
  /// calls that are not awaited keep their order.
  Future<void> _recordViewEvents(List<Map<String, dynamic>> events) async {
    await _inst._enqueueUserPropertiesCache();
    await Future.wait(events.map(_inst._addToEventQueue));
  }

  // storage of active view state for crash recovery
  Future<void> _persistActiveViewState() async {
    try {
      final name = _inst._activeViewName;
      final start = _inst._activeViewStart;
      if (name == null || start == null) return;
      if (_inst._isInUnknownConsentState) {
        _inst.L.v('In unknown consent state, skipping persisting active view state');
        return;
      }
      await _inst._storage.writeJson('COUNTLY_ACTIVE_VIEW', {
        'n': name,
        'ts': start.millisecondsSinceEpoch,
        'd': _viewTime,
        'id': _inst._currentViewId,
        'pvid': _inst._previousViewId,
        if ((_activeViewSegmentation?.isNotEmpty ?? false)) 's': _activeViewSegmentation,
      });
    } catch (_) {}
  }

  Future<void> recoverView() async {
    try {
      final data = await _inst._storage.readJson<Map<String, dynamic>>('COUNTLY_ACTIVE_VIEW');
      if (data == null) return;
      _inst.L.d('Recovered view data: [$data]');
      final name = data['n'] as String;
      final startMs = data['ts'] as int;
      final time = data['d'] as int;
      final id = data['id'] as String?;
      final recoveredUserSegmentation =
          _prepareViewSegmentation(data['s'] is Map ? Map<String, dynamic>.from(data['s'] as Map) : null);
      int durMs = time;
      if (durMs < 0) durMs = 0;

      // A view that an older version stored has no ID. Its start was not recorded, so this event is its visit too.
      final event = _viewEvent(
        DateTime.fromMillisecondsSinceEpoch(id == null ? startMs : startMs + durMs),
        {...recoveredUserSegmentation, 'name': name, if (id == null) 'visit': 1, 'recovered': 1},
        durMs: durMs,
        id: id ?? const Uuid().v4(),
        previousId: data['pvid'] as String? ?? '',
      );

      await _inst._addToEventQueue(event); // TODO: request queue?
      _inst.L.i('Recovered unended view name=[$name] durMs=[$durMs]');
      await _clearPersistedActiveViewState();
    } catch (error) {
      _inst.L.e('Error recovering view', error: error);
    }
  }

  Future<void> _clearPersistedActiveViewState() async {
    try {
      await _inst._storage.remove('COUNTLY_ACTIVE_VIEW');
    } catch (_) {}
  }

  void _startHeartbeat() {
    _cancelHeartbeat();
    _heartbeatTimer = Timer.periodic(Duration(seconds: _heartbeatInterval), (_) => _onHeartbeat());
  }

  void _cancelHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  Future<void> _onHeartbeat() async {
    if (_inst._activeViewName == null || _inst._activeViewStart == null) {
      _cancelHeartbeat();
      return;
    }
    if (_lastBeatTime == null) {
      _lastBeatTime = DateTime.now();
      return;
    }
    final now = DateTime.now();
    final beatDur = now.difference(_lastBeatTime!).inMilliseconds;
    if (beatDur > 0) {
      _viewTime += beatDur;
      _lastBeatTime = now;
      await _persistActiveViewState();
      _inst.L.v('Heartbeat view=[${_inst._activeViewName}] cumulative time=[$_viewTime]');
    }
  }

  @visibleForTesting
  void testSetupActiveViewForHeartbeat(String name, {int startOffsetMs = 0}) {
    _inst.L.v('Test setup active view for heartbeat with name=[$name] startOffsetMs=[$startOffsetMs]');
    _inst._activeViewName = _inst._truncateKeyIfNeeded(name);
    _inst._activeViewStart = DateTime.now().subtract(Duration(milliseconds: startOffsetMs));
    // leave _lastBeatTime null so the first heartbeat call sets it
    _lastBeatTime = null;
    _viewTime = 0;
  }

  @visibleForTesting
  Future<void> testHeartbeatOnce() async => await _onHeartbeat();

  Map<String, dynamic> _prepareViewSegmentation(Map<String, dynamic>? segmentation) {
    if (segmentation == null || segmentation.isEmpty) {
      return <String, dynamic>{};
    }

    final userSegmentation = Map<String, dynamic>.from(segmentation);
    userSegmentation.removeWhere((key, _) => _internalViewSegmentationKeys.contains(key));

    final filtered = _inst.removeGraylistedSegmentation(userSegmentation, _viewEventKey);
    if (filtered == null || filtered.isEmpty) {
      return <String, dynamic>{};
    }

    return _inst._sanitizeSegmentation(_inst._supportedSegmentation(filtered));
  }
}
