import 'dart:convert';
import 'dart:io' show HttpServer, InternetAddress;

import 'package:countly_sdk_dart_core/countly_sdk_dart_core.dart';
import 'package:countly_sdk_dart_core/src/networking.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../helper/helper.dart' as helper;

class TestLogger implements SdkLogger {
  final List<String> logs = [];
  @override
  bool isEnabled(LogLevel level) => true;
  @override
  void log(LogLevel level, String message, {Object? error, StackTrace? stack}) {
    logs.add('[${level.name}] $message');
  }
}

class RecordingNetworkClient extends NetworkClient {
  final List<Map<String, dynamic>> sent = [];
  RecordingNetworkClient() : super('https://example.com');
  @override
  Future<http.Response> makeRequest(Map<String, dynamic> data, String endPoint) async {
    sent.add(Map<String, dynamic>.from(data));
    return http.Response(data['method'] == 'sc' ? '{"c":{}}' : '{"result":"Success"}', 200);
  }
}

/// Starts the SDK with the given options, without a real server unless [serverUrl] is given.
Future<CountlyInstance> _createInstance({
  int? eventQueueSizeToSend,
  int? maxRequestQueueSize,
  int? updateSessionTimerDelay,
  int? requestTimeoutDuration,
  int? maxKeyLength,
  int? maxValueSize,
  int? maxValueSizePicture,
  int? maxSegmentationValues,
  Map<String, dynamic> settings = const {},
  RecordingNetworkClient? network,
  TestLogger? logger,
  String? serverUrl,
}) async {
  final sdk = await Countly.init(CountlyConfig(
    appKey: 'app-key',
    serverUrl: serverUrl ?? 'https://example.com',
    deviceId: 'test-device',
    storageMode: StorageMode.memory,
    giveConsent: true,
    enableSDKLogs: true,
    logger: logger ?? TestLogger(),
    networkClientOverride: serverUrl == null ? (network ?? RecordingNetworkClient()) : null,
    sbs: settings.isEmpty ? const {} : {'c': settings},
    eventQueueSizeToSend: eventQueueSizeToSend,
    maxRequestQueueSize: maxRequestQueueSize,
    updateSessionTimerDelay: updateSessionTimerDelay,
    requestTimeoutDuration: requestTimeoutDuration,
    maxKeyLength: maxKeyLength,
    maxValueSize: maxValueSize,
    maxValueSizePicture: maxValueSizePicture,
    maxSegmentationValues: maxSegmentationValues,
  ));
  addTearDown(Countly.disposeAll);
  return sdk;
}

/// The names of the custom events that wait in the request queue, one list for each request.
List<List<String>> _queuedEventKeys(CountlyInstance sdk) => sdk.debugRequestQueueSnapshot
    .where((request) => request.containsKey('events'))
    .map((request) => [for (final event in jsonDecode(request['events'] as String) as List) event['key'] as String])
    .toList();

void main() {
  test('maxValueSize, maxValueSizePicture and maxSegmentationValues limit what is recorded', () async {
    final network = RecordingNetworkClient();
    final sdk = await _createInstance(
      maxValueSize: 5,
      maxValueSizePicture: 24,
      maxSegmentationValues: 2,
      network: network,
    );

    await sdk.events
        .record(key: 'long_event_key', segmentation: {'first': 'overlong', 'second': 1234567, 'third': 'no'});
    await sdk.users
        .setProperties({'name': 'John Doe', 'picture': 'https://example.com/picture.png', 'plan': 'enterprise'});
    await sdk.processEventsAndRequests();

    final event = network.sent.expand(helper.deconstructEventsRequest).single;
    expect(event['key'], 'long_event_key');
    expect(event['segmentation'], {'first': 'overl', 'second': 1234567});
    expect(network.sent.singleWhere((request) => request.containsKey('user_details'))['user_details'], {
      'name': 'John ',
      'picture': 'https://example.com/pict',
      'custom': {'plan': 'enter'},
    });
  });

  test('eventQueueSizeToSend sets how many events go into one request', () async {
    final sdk = await _createInstance(eventQueueSizeToSend: 2, settings: {'networking': false});

    for (final key in ['a', 'b', 'c', 'd', 'e']) {
      await sdk.events.record(key: key);
    }

    expect(_queuedEventKeys(sdk), [
      ['a', 'b'],
      ['c', 'd'],
    ]);
    expect(sdk.debugEventQueueSnapshot.map((event) => event['key']), ['e']);
  });

  test('maxRequestQueueSize keeps the newest requests', () async {
    final sdk = await _createInstance(
      eventQueueSizeToSend: 1,
      maxRequestQueueSize: 2,
      settings: {'networking': false},
    );

    for (final key in ['a', 'b', 'c', 'd']) {
      await sdk.events.record(key: key);
    }

    expect(sdk.debugRequestQueueLength, 2);
    expect(_queuedEventKeys(sdk), [
      ['b'],
      ['c'],
    ]);
  });

  test('updateSessionTimerDelay sets how often the queues are sent', () async {
    final network = RecordingNetworkClient();
    final sdk = await _createInstance(updateSessionTimerDelay: 1, network: network);
    await sdk.events.record(key: 'waits_for_the_timer');
    expect(network.sent.expand(helper.deconstructEventsRequest), isEmpty);

    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (network.sent.every((request) => !request.containsKey('events')) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    expect(network.sent.expand(helper.deconstructEventsRequest).map((event) => event['key']), ['waits_for_the_timer']);
  });

  test('requestTimeoutDuration ends a request that the server does not answer, and keeps it in the queue', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var received = 0;
    server.listen((_) => received++);
    final sdk = await _createInstance(serverUrl: 'http://127.0.0.1:${server.port}', requestTimeoutDuration: 1);
    await sdk.events.record(key: 'unanswered');

    final watch = Stopwatch()..start();
    await sdk.processEventsAndRequests();

    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 1)));
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(received, greaterThan(0));
    expect(_queuedEventKeys(sdk), [
      ['unanswered'],
    ]);
  });

  test('a value below 1 is ignored with a warning and the default is used', () async {
    final logger = TestLogger();
    final network = RecordingNetworkClient();
    final sdk = await _createInstance(
      eventQueueSizeToSend: 0,
      maxRequestQueueSize: -1,
      updateSessionTimerDelay: 0,
      requestTimeoutDuration: 0,
      maxValueSize: 0,
      maxValueSizePicture: -5,
      maxSegmentationValues: 0,
      logger: logger,
      network: network,
    );
    await sdk.events.record(key: 'event', segmentation: {'long': 'x' * 300, for (var i = 0; i < 150; i++) 'key$i': i});
    await sdk.users.setProperties({'picture': 'p' * 5000});
    await sdk.processEventsAndRequests();

    for (final option in [
      'eventQueueSizeToSend',
      'maxRequestQueueSize',
      'updateSessionTimerDelay',
      'requestTimeoutDuration',
      'maxValueSize',
      'maxValueSizePicture',
      'maxSegmentationValues',
    ]) {
      expect(logger.logs.where((log) => log.startsWith('[warning]') && log.contains("'$option' is less than '1'")),
          hasLength(1),
          reason: option);
    }
    expect(
        logger.logs
            .any((log) => log.contains('internalTimerInterval=[60s] eventQueueSize=[100] requestQueueSize=[1000]')),
        isTrue);
    final segmentation = network.sent.expand(helper.deconstructEventsRequest).single['segmentation'] as Map;
    expect(segmentation['long'], 'x' * 256);
    expect(segmentation, hasLength(100));
    final userRequest = network.sent.singleWhere((request) => request.containsKey('user_details'));
    expect(userRequest['user_details'], {'picture': 'p' * 4096});
  });

  test('SDK Behavior Settings take precedence over the options', () async {
    final logger = TestLogger();
    final sdk = await _createInstance(
      eventQueueSizeToSend: 11,
      maxRequestQueueSize: 12,
      updateSessionTimerDelay: 13,
      maxValueSize: 14,
      maxSegmentationValues: 15,
      settings: {'eqs': 21, 'rqs': 22, 'sui': 23, 'lvs': 3, 'lsv': 1},
      logger: logger,
    );
    await sdk.events.record(key: 'event', segmentation: {'first': 'overlong', 'second': 'dropped'});

    expect(
        logger.logs.any((log) => log.contains('internalTimerInterval=[23s] eventQueueSize=[21] requestQueueSize=[22]')),
        isTrue);
    expect(sdk.debugEventQueueSnapshot.single['segmentation'], {'first': 'ove'});
  });

  test('copyWith keeps the options and can change them', () {
    final config = CountlyConfig(
      appKey: 'app-key',
      serverUrl: 'https://example.com',
      eventQueueSizeToSend: 1,
      maxRequestQueueSize: 2,
      updateSessionTimerDelay: 3,
      requestTimeoutDuration: 4,
      maxValueSize: 5,
      maxValueSizePicture: 6,
      maxSegmentationValues: 7,
    );
    List<int?> optionsOf(CountlyConfig config) => [
          config.eventQueueSizeToSend,
          config.maxRequestQueueSize,
          config.updateSessionTimerDelay,
          config.requestTimeoutDuration,
          config.maxValueSize,
          config.maxValueSizePicture,
          config.maxSegmentationValues,
        ];

    expect(optionsOf(config.copyWith(appKey: 'other-key')), [1, 2, 3, 4, 5, 6, 7]);
    expect(
        optionsOf(config.copyWith(
          eventQueueSizeToSend: 11,
          maxRequestQueueSize: 12,
          updateSessionTimerDelay: 13,
          requestTimeoutDuration: 14,
          maxValueSize: 15,
          maxValueSizePicture: 16,
          maxSegmentationValues: 17,
        )),
        [11, 12, 13, 14, 15, 16, 17]);
  });
}
