/// Read state of conversations, shared between every device that opens the
/// same Host: the native counterpart of the official `sessionStatus` Remote
/// service (`@deepseek-ai/dsh-client-ui-session-status`, DSH 0.2.2+).
///
/// * `sessionStatus/snapshot` — capability probe plus every stored record.
///   `persistent: true` means the Host keeps them across restarts; hosts
///   without the service answer 404 and callers fall back to the local
///   drawer memory.
/// * `sessionStatus/follow` — one `baseline` frame that replaces earlier
///   state, then one `changed` frame per record.
/// * `sessionStatus/mark` — `unread`, `read` or `acknowledge` through a turn.
///
/// The Host keeps `completedTurn` (from its `turn/end` event), `failed`,
/// `readTurn` and `manualUnread` per Session. Reading a conversation
/// acknowledges through `completedTurn`, so another device stops marking it
/// unread without receiving a timestamp from this one.
library;

import 'dart:async';

import 'errors.dart';
import 'json.dart';
import 'mux.dart';
import 'session_api.dart';

/// Record JSON shape: the Host rejects unknown fields, so callers must send
/// exactly the documented `type` and `throughTurn`.
const String sessionStatusNamespace = 'sessionStatus';

/// One conversation's durable read state.
class SessionReadState {
  const SessionReadState({
    required this.sessionId,
    required this.completedTurn,
    required this.failed,
    required this.readTurn,
    required this.manualUnread,
  });

  factory SessionReadState.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return SessionReadState(
      sessionId: asString(map['sessionId']) ?? '',
      completedTurn: asInt(map['completedTurn']) ?? 0,
      failed: asBool(map['failed']) ?? false,
      readTurn: asInt(map['readTurn']) ?? 0,
      manualUnread: asBool(map['manualUnread']) ?? false,
    );
  }

  final String sessionId;

  /// Turns that finished on the Host (its `turn/end` counter).
  final int completedTurn;

  /// The last completed turn failed.
  final bool failed;

  /// Highest turn the person read on any device.
  final int readTurn;

  /// Explicitly marked unread after the last read.
  final bool manualUnread;

  /// Whether this conversation asks for attention: a finished turn past the
  /// read mark, or an explicit unread mark.
  bool get unread => manualUnread || completedTurn > readTurn;

  @override
  String toString() => 'SessionReadState($sessionId, completed: $completedTurn, read: $readTurn, '
      'failed: $failed, manualUnread: $manualUnread)';
}

/// One `sessionStatus/mark` instruction.
sealed class SessionReadAction {
  const SessionReadAction();

  JsonMap toJson();
}

/// Marks the conversation unread on every device.
final class SessionReadUnread extends SessionReadAction {
  const SessionReadUnread();

  @override
  JsonMap toJson() => const {'type': 'unread'};
}

/// Marks every completed turn read up to [throughTurn].
final class SessionReadRead extends SessionReadAction {
  const SessionReadRead({required this.throughTurn});

  final int throughTurn;

  @override
  JsonMap toJson() => {'type': 'read', 'throughTurn': throughTurn};
}

/// Acknowledges a conversation on screen: reads through [throughTurn] and
/// keeps an explicit unread mark untouched.
final class SessionReadAcknowledge extends SessionReadAction {
  const SessionReadAcknowledge({required this.throughTurn});

  final int throughTurn;

  @override
  JsonMap toJson() => {'type': 'acknowledge', 'throughTurn': throughTurn};
}

/// One `sessionStatus/follow` frame.
sealed class SessionStatusFrame {
  const SessionStatusFrame();
}

/// Every visible record; replaces state collected from earlier generations.
final class SessionStatusBaseline extends SessionStatusFrame {
  const SessionStatusBaseline(this.items);

  final List<SessionReadState> items;
}

/// One record changed.
final class SessionStatusChanged extends SessionStatusFrame {
  const SessionStatusChanged(this.state);

  final SessionReadState state;
}

/// `sessionStatus/snapshot` result.
class SessionStatusSnapshot {
  const SessionStatusSnapshot({
    required this.persistent,
    required this.protocol,
    this.file,
    this.items = const [],
  });

  factory SessionStatusSnapshot.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return SessionStatusSnapshot(
      persistent: asBool(map['persistent']) ?? false,
      protocol: asInt(map['protocol']) ?? 0,
      file: asString(map['file']),
      items: [for (final item in asListOrEmpty(map['items'])) SessionReadState.fromJson(item)],
    );
  }

  /// The Host stores records on disk (rather than only in process memory).
  final bool persistent;

  /// Host protocol version; 1 is the only one defined so far.
  final int protocol;

  /// State file path, for diagnostics.
  final String? file;

  final List<SessionReadState> items;
}

/// Parses one `follow` frame.
SessionStatusFrame parseSessionStatusFrame(Object? value) {
  final map = asMapOrEmpty(value);
  switch (map['type']) {
    case 'baseline':
      return SessionStatusBaseline([
        for (final item in asListOrEmpty(map['items'])) SessionReadState.fromJson(item),
      ]);
    case 'changed':
      return SessionStatusChanged(SessionReadState.fromJson(map['state']));
  }
  throw DshProtocolException('unknown $sessionStatusNamespace frame: ${map['type']}');
}

/// Typed calls to the optional `sessionStatus` namespace.
///
/// A Host without the service answers 404 on `snapshot`/`mark` and the mux
/// rejects `follow` the same way; [unsupported] recognizes both.
class DshSessionStatusApi {
  const DshSessionStatusApi(this._client);

  final DshClient _client;

  /// Every stored record, or a failure when the Host has no service.
  Future<SessionStatusSnapshot> snapshot() async => SessionStatusSnapshot.fromJson(
    await _client.rpc.call('$sessionStatusNamespace/snapshot'),
  );

  /// Sends one instruction; failures surface as [DshRemoteException].
  Future<void> mark(String sessionId, SessionReadAction action) async {
    await _client.rpc.call('$sessionStatusNamespace/mark', {
      'sessionId': sessionId,
      'action': action.toJson(),
    });
  }

  /// `follow`, reopened on every new mux generation (each generation starts
  /// with a [SessionStatusBaseline]).
  Stream<SessionStatusFrame> follow() {
    late final StreamController<SessionStatusFrame> controller;
    var stopped = false;
    MuxStream? current;
    Future<void> run() async {
      while (!stopped) {
        try {
          await _client.mux.ready();
        } on Object catch (error) {
          if (!stopped) controller.addError(error);
          break;
        }
        if (stopped) break;
        try {
          final stream = _client.mux.open('$sessionStatusNamespace/follow', const {});
          current = stream;
          await for (final item in stream.items) {
            if (stopped) break;
            controller.add(parseSessionStatusFrame(item));
          }
          if (stopped) break;
          await Future<void>.delayed(const Duration(milliseconds: 500));
        } on DshCarrierLostException {
          continue;
        } on DshClosedException {
          break;
        } on Object catch (error) {
          if (!stopped) controller.addError(error);
          break;
        }
      }
      if (!controller.isClosed) await controller.close();
    }

    controller = StreamController<SessionStatusFrame>(
      onListen: () => unawaited(run()),
      onCancel: () async {
        stopped = true;
        await current?.cancel();
      },
    );
    return controller.stream;
  }

  /// Whether [error] means this Host has no `sessionStatus` service at all
  /// (fall back to the local drawer memory) rather than a transient failure.
  static bool unsupported(Object error) => switch (error) {
    DshHttpException(statusCode: 404) => true,
    DshRemoteException(isGatewayError: true) => true,
    _ => false,
  };
}
