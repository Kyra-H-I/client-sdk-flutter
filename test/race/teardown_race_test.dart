// Probe: can the livekit_client Dart layer produce an overlapping / double teardown?
//
// Drives the REAL Room + REAL Engine (mock signal socket + mock peer connection),
// and observes teardown ordering through:
//   (a) livekit's own log stream — Engine.cleanUp()/Room._cleanUp() entry
//       (engine.dart:287, room.dart:1054), Disposable dispose() (disposable.dart:38)
//       and the built-in double-dispose tell 'unnecessary dispose() called.'
//       (disposable.dart:55);
//   (b) a tracing RTCPeerConnection that records close/dispose ENTER+EXIT and can be
//       made to take N event-loop turns, modelling the real iOS close() which BLOCKS
//       (the crash log shows thread 0 parked inside -[RTCPeerConnection close]).
//
// Overlap criterion: any teardown event observed BETWEEN a `pc.close ENTER` and its
// matching `pc.close EXIT` means a second teardown ran while the first was in flight.

@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/core/transport.dart' show PeerConnectionCreate;
import 'package:livekit_client/src/types/internal.dart';
import 'package:livekit_client/src/internal/events.dart';

import '../core/signal_client_test.dart' show joinResponse, offerResponse, exampleUri, token;
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

// ---------------------------------------------------------------- trace

final List<String> trace = <String>[];
int _seq = 0;
void rec(String s) => trace.add('${(_seq++).toString().padLeft(3)}  $s');

void dumpTrace(String title) {
  // ignore: avoid_print
  print('\n===== $title =====');
  for (final t in trace) {
    // ignore: avoid_print
    print(t);
  }
  // ignore: avoid_print
  print('===== end $title =====\n');
}

/// Teardown events that occur strictly between `pc.close ENTER` and `pc.close EXIT`.
List<String> eventsDuringNativeClose() {
  final out = <String>[];
  var depth = 0;
  for (final t in trace) {
    final isEnter = t.contains('pc.close   ENTER');
    final isExit = t.contains('pc.close   EXIT');
    if (isEnter) {
      depth++;
      continue;
    }
    if (isExit) {
      depth--;
      continue;
    }
    if (depth > 0 && _isTeardownEvent(t)) out.add(t);
  }
  return out;
}

bool _isTeardownEvent(String t) =>
    t.contains('cleanUp()') ||
    t.contains('unnecessary dispose') ||
    t.contains('pc.dispose') ||
    t.contains('Transport#') && t.contains('dispose()');

int countMatching(String needle) => trace.where((t) => t.contains(needle)).length;

/// Peak number of peer connections inside close() simultaneously.
/// 1 == strictly sequential teardown. >1 == concurrent native close.
int maxConcurrentPcClose() {
  var depth = 0, peak = 0;
  for (final t in trace) {
    if (t.contains('pc.close   ENTER')) {
      depth++;
      if (depth > peak) peak = depth;
    } else if (t.contains('pc.close   EXIT')) {
      depth--;
    }
  }
  return peak;
}

void report(String tag) {
  // ignore: avoid_print
  print('[$tag] maxConcurrentPcClose=${maxConcurrentPcClose()}  '
      'unnecessaryDispose=${countMatching('unnecessary dispose')}  '
      'eventsDuringNativeClose=${eventsDuringNativeClose().length}');
}

// ---------------------------------------------------------------- tracing pc

/// Number of event-loop turns `close()` / `dispose()` occupy. Models the real
/// iOS close(), which blocks the calling thread while WebRTC threads are joined.
int pcCloseTurns = 0;

class TracingPeerConnection extends MockPeerConnection {
  final String name;
  TracingPeerConnection(this.name);

  @override
  Future<void> close() async {
    rec('pc.close   ENTER  [$name]');
    for (var i = 0; i < pcCloseTurns; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    closed = true;
    rec('pc.close   EXIT   [$name]');
  }

  // NOTE: on iOS `peerConnectionDispose` and `peerConnectionClose` are handled by the
  // SAME native branch (FlutterWebRTCPlugin.m:897-898), so dispose() is a second close.
  @override
  Future<void> dispose() async {
    rec('pc.dispose ENTER  [$name]');
    for (var i = 0; i < pcCloseTurns; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    rec('pc.dispose EXIT   [$name]');
  }
}

int _pcCount = 0;
Future<rtc.RTCPeerConnection> tracingPcCreate(
  Map<String, dynamic> configuration, [
  Map<String, dynamic>? constraints,
]) async =>
    TracingPeerConnection('pc${_pcCount++}');

// ---------------------------------------------------------------- container

class Probe {
  late MockWebSocketConnector ws;
  late SignalClient client;
  late Engine engine;
  late Room room;

  Probe({PeerConnectionCreate? pcCreate}) {
    ws = MockWebSocketConnector();
    client = SignalClient(ws.connect);
    engine = Engine(
      connectOptions: const ConnectOptions(),
      roomOptions: const RoomOptions(),
      signalClient: client,
      peerConnectionCreate: pcCreate ?? tracingPcCreate,
    );
    room = Room(engine: engine);
  }

  Future<void> connect() async {
    final f = room.connect(exampleUri, token);
    Future<void>.delayed(const Duration(milliseconds: 1), () {
      ws.onData(joinResponse.writeToBuffer());
      ws.onData(offerResponse.writeToBuffer());
    });
    await f;
  }
}

// ---------------------------------------------------------------- harness

StreamSubscription<LogRecord>? _logSub;

void startLogCapture() {
  Logger.root.level = Level.ALL;
  _logSub = Logger.root.onRecord.listen((r) {
    final m = r.message;
    if (m.contains('cleanUp()')) {
      rec('LOG  $m');
    } else if (m.contains('unnecessary dispose() called.')) {
      rec('LOG  !! $m');
    } else if (m.endsWith('dispose()') && (m.contains('Transport#') || m.contains('Engine#') || m.contains('Room#'))) {
      rec('LOG  $m');
    }
  });
}

Future<void> stopLogCapture() async {
  await _logSub?.cancel();
  _logSub = null;
}

Future<void> settle([int ms = 250]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    trace.clear();
    _seq = 0;
    _pcCount = 0;
    pcCloseTurns = 0;
    resetMockDataChannels();
    startLogCapture();
  });

  tearDown(() async {
    await stopLogCapture();
  });

  // ==========================================================================
  // POSITIVE CONTROLS — prove the instrument can SEE an overlap when one exists,
  // and reports none when it does not.
  // ==========================================================================

  // ------------------------------------------------------------------
  // DETECTOR CONTROL. Validates the instrument itself against synthetic
  // traces, so a clean result from the scenarios below cannot be confused
  // with an instrument that is simply pointed the wrong way.
  // ------------------------------------------------------------------

  test('DETECTOR CONTROL: reports overlap on an interleaved trace, none on a sequential one', () {
    trace
      ..clear()
      ..addAll([
        '  0  LOG  [Engine#1] cleanUp()',
        '  1  LOG  [Transport#1] dispose()',
        '  2  pc.close   ENTER  [pc0]',
        '  3  LOG  [Engine#1] cleanUp()',
        '  4  LOG  !! [Transport#1] unnecessary dispose() called.',
        '  5  pc.close   ENTER  [pc1]',
        '  6  pc.close   EXIT   [pc0]',
        '  7  pc.close   EXIT   [pc1]',
      ]);
    expect(maxConcurrentPcClose(), 2, reason: 'detector must see two overlapping closes');
    expect(eventsDuringNativeClose(), isNotEmpty, reason: 'detector must see events inside the close window');
    expect(countMatching('unnecessary dispose'), 1);

    trace
      ..clear()
      ..addAll([
        '  0  LOG  [Engine#1] cleanUp()',
        '  1  LOG  [Transport#1] dispose()',
        '  2  pc.close   ENTER  [pc0]',
        '  3  pc.close   EXIT   [pc0]',
        '  4  LOG  [Transport#2] dispose()',
        '  5  pc.close   ENTER  [pc1]',
        '  6  pc.close   EXIT   [pc1]',
      ]);
    expect(maxConcurrentPcClose(), 1, reason: 'sequential trace must not report overlap');
    expect(eventsDuringNativeClose(), isEmpty);
    expect(countMatching('unnecessary dispose'), 0);
    trace.clear();
  });

  // ------------------------------------------------------------------
  // SDK PROBE (report-only). Two concurrent Engine.cleanUp() calls.
  // On unpatched v2.11.0 this interleaves and double-disposes; with the
  // serialization fix it does not. Reported, not asserted, precisely
  // because its correct value differs between the two trees.
  // ------------------------------------------------------------------

  test('SDK PROBE: two concurrent Engine.cleanUp()', () async {
    pcCloseTurns = 3;
    final p = Probe();
    await p.connect();
    expect(p.engine.publisher != null || p.engine.subscriber != null, isTrue,
        reason: 'probe needs at least one live Transport to tear down');

    rec('>>> firing two concurrent engine.cleanUp()');
    await Future.wait([p.engine.cleanUp(), p.engine.cleanUp()]);
    rec('<<< both engine.cleanUp() returned');
    await settle();
    dumpTrace('SDK PROBE concurrent cleanUp');
    report('PROBE');
    await p.room.dispose();
  });

  // ==========================================================================
  // THE HYPOTHESIS
  // ==========================================================================

  test('S1: attemptReconnect give-up branch (cleanUp then emit)', () async {
    pcCloseTurns = 3;
    final p = Probe();
    await p.connect();

    p.ws.connectError = CertificatePinningException('pin mismatch', host: 'www.example.com');
    p.engine.fullReconnectOnNext = true;

    rec('>>> attemptReconnect (non-recoverable -> give-up branch)');
    await p.engine.attemptReconnect(ClientDisconnectReason.reconnectRetry);
    rec('<<< attemptReconnect returned');
    await settle();
    dumpTrace('S1 give-up branch');

    report('S1');
    expect(maxConcurrentPcClose(), lessThanOrEqualTo(1),
        reason: 'two peer connections must never be inside close() at once');
    expect(countMatching('unnecessary dispose'), 0,
        reason: 'no object may be torn down twice');
    await p.room.dispose();
  });

  test('S2: give-up branch racing an app-initiated room.dispose()', () async {
    pcCloseTurns = 3;
    final p = Probe();
    await p.connect();

    p.ws.connectError = CertificatePinningException('pin mismatch', host: 'www.example.com');
    p.engine.fullReconnectOnNext = true;

    rec('>>> attemptReconnect (give-up) || room.dispose()');
    final r = p.engine.attemptReconnect(ClientDisconnectReason.reconnectRetry);
    final d = p.room.dispose();
    await Future.wait([r, d]);
    rec('<<< both returned');
    await settle();
    dumpTrace('S2 give-up || room.dispose');
    report('S2');
    expect(maxConcurrentPcClose(), lessThanOrEqualTo(1),
        reason: 'two peer connections must never be inside close() at once');
    expect(countMatching('unnecessary dispose'), 0,
        reason: 'no object may be torn down twice');
  });

  test('S3: pending reconnect + room.disconnect() -> two Room._cleanUp()', () async {
    pcCloseTurns = 3;
    final p = Probe();
    await p.connect();

    // Put the engine into a pending-reconnect state (schedules the retry timer),
    // which is what an app that backgrounds mid-reconnect is sitting in.
    await p.engine.handleReconnect(ClientDisconnectReason.signal);
    expect(p.engine.isPendingReconnect, isTrue,
        reason: 'S3 needs engine.isPendingReconnect == true to exercise room.dart:727/733');

    rec('>>> room.disconnect() while pending reconnect');
    await p.room.disconnect();
    rec('<<< room.disconnect() returned');
    await settle();
    dumpTrace('S3 pending-reconnect disconnect');
    report('S3');
    expect(maxConcurrentPcClose(), lessThanOrEqualTo(1),
        reason: 'two peer connections must never be inside close() at once');
    expect(countMatching('unnecessary dispose'), 0,
        reason: 'no object may be torn down twice');
  });

  test('S4: two EngineDisconnectedEvents -> unsynchronized Room handler runs twice', () async {
    pcCloseTurns = 3;
    final p = Probe();
    await p.connect();

    rec('>>> emitting two EngineDisconnectedEvent back to back');
    p.engine.events.emit(EngineDisconnectedEvent(reason: DisconnectReason.disconnected));
    p.engine.events.emit(EngineDisconnectedEvent(reason: DisconnectReason.disconnected));
    await settle();
    rec('<<< settled');
    dumpTrace('S4 double engine-disconnected');
    report('S4');
    expect(maxConcurrentPcClose(), lessThanOrEqualTo(1),
        reason: 'two peer connections must never be inside close() at once');
    expect(countMatching('unnecessary dispose'), 0,
        reason: 'no object may be torn down twice');
  });
}
