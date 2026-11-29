// Read state as the Host remembers it, so a conversation read on another
// device stops asking for attention here (and the other way round).
//
// Source: the optional `sessionStatus` Remote namespace served by the
// `dsh-session-status-persist` plugin (DSH 0.2.2+). Hosts without it answer
// 404 and the drawer keeps its own memory (`DrawerSeen`) — see
// [hostReadProvider] and `unreadSessionIdsProvider`.
//
// Flow:
// * `snapshot` once per connection: capability probe plus the stored records;
// * `follow` afterwards: a baseline that replaces everything, then changes;
// * opening or leaving a conversation acknowledges through its finished turn,
//   queued (and persisted) until a baseline is known or the Host answers;
// * after a baseline the local drawer memory catches up for what the Host
//   already read, so falling back later does not resurrect old badges.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connection_state.dart';
import 'hosts_state.dart';
import 'session_attention_state.dart' show drawerSeenProvider;
import 'sessions_state.dart';

/// What one Host says about its conversations' read state.
@immutable
class HostReadState {
  const HostReadState({
    this.supported = false,
    this.persistent = false,
    this.loaded = false,
    this.records = const {},
    this.error,
  });

  /// The Host serves `sessionStatus` (whether or not it stores on disk).
  final bool supported;

  /// Records survive Host restarts (`snapshot.persistent`).
  final bool persistent;

  /// A baseline for the current connection arrived.
  final bool loaded;

  final Map<String, SessionReadState> records;

  /// Last failure while the Host does support the service, for diagnostics.
  final Object? error;

  /// Whether the drawer should trust [records] instead of its local memory.
  bool get usable => supported && loaded;

  SessionReadState? recordOf(String sessionId) => records[sessionId];

  HostReadState copyWith({
    bool? supported,
    bool? persistent,
    bool? loaded,
    Map<String, SessionReadState>? records,
    Object? error = _unchanged,
  }) => HostReadState(
    supported: supported ?? this.supported,
    persistent: persistent ?? this.persistent,
    loaded: loaded ?? this.loaded,
    records: records ?? this.records,
    error: identical(error, _unchanged) ? this.error : error,
  );
}

const Object _unchanged = Object();

/// One controller per host; only the active one keeps a connection open.
class HostReadController extends Notifier<HostReadState> with WidgetsBindingObserver {
  HostReadController(this.host);

  final HostRef host;

  DshSessionStatusApi? _api;
  StreamSubscription<SessionStatusFrame>? _follow;
  Timer? _retry;
  int _generation = 0;
  bool _flushing = false;

  /// Conversations opened before the first baseline; acknowledged once their
  /// record arrives.
  final Set<String> _awaitingBaseline = {};

  /// Acknowledged turns the Host has not confirmed yet, persisted by key.
  final Map<String, int> _pending = {};

  /// Highest turn already accepted by this Host in this process.
  final Map<String, int> _acked = {};
  HostReadState _last = const HostReadState();

  int _failures = 0;

  String get _pendingKey => 'host.read.pending.${host.kind.name}.${host.id}';

  @override
  HostReadState build() {
    final generation = ++_generation;
    unawaited(_follow?.cancel());
    _follow = null;
    _retry?.cancel();
    _retry = null;
    _api = null;
    unawaited(_loadPending());
    final active = ref.watch(activeHostProvider) == host;
    final client = active ? ref.watch(activeConnectionProvider).value?.client : null;
    ref.listen(currentSessionProvider, (previous, next) {
      if (!ref.mounted || ref.read(activeHostProvider) != host) return;
      if (previous != null) acknowledge(previous);
      if (next != null) acknowledge(next);
    });
    WidgetsBinding.instance.addObserver(this);
    ref.onDispose(() {
      WidgetsBinding.instance.removeObserver(this);
      _generation++;
      _follow?.cancel();
      _retry?.cancel();
    });
    if (client != null) {
      _api = DshSessionStatusApi(client);
      unawaited(_attach(generation));
    }
    return _last;
  }

  /// Only a resumed app counts as "on screen": Home / lock screen can leave the
  /// lifecycle at `inactive` on OHOS, which must not acknowledge a finished turn.
  bool get _onScreen {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _afterBaseline();
  }

  bool _current(int generation) => ref.mounted && generation == _generation;

  /// 3s, 6s, ... capped at 30s: a Host that is off must not be polled hot.
  Duration _retryDelay() {
    final seconds = 3 * (_failures < 10 ? _failures : 10);
    return Duration(seconds: seconds < 3 ? 3 : seconds);
  }

  Future<void> _attach(int generation) async {
    final api = _api;
    if (api == null) return;
    try {
      final snapshot = await api.snapshot();
      if (!_current(generation)) return;
      _failures = 0;
      _last = state = HostReadState(
        supported: true,
        persistent: snapshot.persistent,
        loaded: true,
        records: {for (final item in snapshot.items) item.sessionId: item},
      );
      await _follow?.cancel();
      _follow = api.follow().listen(_onFrame, onError: (Object error) => _onError(error, generation));
      _afterBaseline();
    } on Object catch (error) {
      if (!_current(generation)) return;
      if (DshSessionStatusApi.unsupported(error)) {
        // No service on this Host: the drawer keeps its local memory.
        _last = state = const HostReadState(supported: false);
        return;
      }
      _last = state = state.copyWith(error: error);
      _failures += 1;
      _retry = Timer(_retryDelay(), () {
        if (!_current(generation)) return;
        unawaited(_attach(generation));
      });
    }
  }

  void _onFrame(SessionStatusFrame frame) {
    if (!ref.mounted) return;
    switch (frame) {
      case SessionStatusBaseline(:final items):
        _last = state = HostReadState(
          supported: true,
          persistent: state.persistent,
          loaded: true,
          records: {for (final item in items) item.sessionId: item},
        );
        _afterBaseline();
      case SessionStatusChanged(state: final next):
        _last = state = state.copyWith(records: {...state.records, next.sessionId: next}, loaded: true);
        // A turn that ended while its conversation is on screen is read here.
        if (ref.read(currentSessionProvider) == next.sessionId &&
            _onScreen) {
          _ack(next.sessionId, next);
        }
    }
  }

  void _onError(Object error, int generation) {
    if (!_current(generation)) return;
    if (DshSessionStatusApi.unsupported(error)) {
      _last = state = const HostReadState(supported: false);
      unawaited(_follow?.cancel());
      _follow = null;
      return;
    }
    _last = state = state.copyWith(error: error, loaded: false);
    _retry?.cancel();
    _failures += 1;
    _retry = Timer(_retryDelay(), () {
      if (!_current(generation)) return;
      unawaited(_attach(generation));
    });
  }

  /// A baseline replaced the records: catch the local drawer memory up for
  /// what the Host already read, then deliver queued acknowledgements.
  void _afterBaseline() {
    // Background turns must not be acknowledged: a red dot is the only cue
    // that something finished while the app was elsewhere.
    if (!_onScreen) return;
    // Only the host whose drawer is showing owns the local memory; another
    // host's baseline must not mark conversations of this one as seen.
    if (ref.read(activeHostProvider) == host) {
      final seen = ref.read(drawerSeenProvider.notifier);
      for (final record in state.records.values) {
        if (!record.unread) seen.markSeen(record.sessionId);
      }
    }
    final open = ref.read(currentSessionProvider);
    if (open != null) {
      final record = state.records[open];
      if (record != null) _ack(open, record);
    }
    final awaiting = _awaitingBaseline.toList();
    _awaitingBaseline.clear();
    for (final sessionId in awaiting) {
      final record = state.records[sessionId];
      if (record != null) _ack(sessionId, record);
    }
    unawaited(_flush());
  }

  /// The person opened or left [sessionId]: read it through its finished turn.
  void acknowledge(String sessionId) {
    if (!state.supported) return;
    final record = state.records[sessionId];
    if (record == null) {
      _awaitingBaseline.add(sessionId);
      return;
    }
    _ack(sessionId, record);
  }

  void _ack(String sessionId, SessionReadState record) {
    final throughTurn = record.completedTurn;
    // An explicit unread mark on a conversation with no finished turn still has
    // to be cleared by opening it, so the zero-turn case is not a no-op.
    if (throughTurn <= 0 && !record.manualUnread) return;
    if ((_acked[sessionId] ?? -1) >= throughTurn) return;
    if ((_pending[sessionId] ?? -1) >= throughTurn) {
      unawaited(_flush());
      return;
    }
    _pending[sessionId] = throughTurn;
    unawaited(_savePending());
    unawaited(_flush());
  }

  Future<void> _flush() async {
    if (_flushing || !state.loaded) return;
    final api = _api;
    if (api == null || _pending.isEmpty) return;
    _flushing = true;
    try {
      for (final MapEntry(key: sessionId, value: throughTurn) in _pending.entries.toList()) {
        final record = state.records[sessionId];
        final action = record?.manualUnread ?? false
            ? SessionReadRead(throughTurn: throughTurn)
            : SessionReadAcknowledge(throughTurn: throughTurn);
        try {
          await api.mark(sessionId, action);
        } on DshRemoteException catch (error) {
          if (error.code == 'session-status/not-found') {
            // The conversation is gone; stop retrying it.
            _pending.remove(sessionId);
            unawaited(_savePending());
            continue;
          }
          if (DshSessionStatusApi.unsupported(error)) {
            _last = state = const HostReadState(supported: false);
            return;
          }
          rethrow;
        }
        _pending.remove(sessionId);
        _acked[sessionId] = throughTurn;
        // The Host publishes `changed` after every mark, but this device may have
        // acknowledged before its follow stream was ready. Clearing the record
        // locally keeps the drawer honest until the next baseline arrives.
        final answered = state.records[sessionId];
        if (answered != null) {
          _last = state = state.copyWith(
            records: {
              ...state.records,
              sessionId: SessionReadState(
                sessionId: answered.sessionId,
                completedTurn: answered.completedTurn,
                failed: answered.failed,
                readTurn: throughTurn > answered.readTurn ? throughTurn : answered.readTurn,
                manualUnread: false,
              ),
            },
          );
        }
      }
      unawaited(_savePending());
    } on Object catch (error) {
      if (DshSessionStatusApi.unsupported(error)) {
        _last = state = const HostReadState(supported: false);
        return;
      }
      _last = state = state.copyWith(error: error);
    } finally {
      _flushing = false;
    }
  }

  Future<void> _loadPending() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingKey);
      if (raw == null) return;
      final map = jsonDecode(raw);
      if (map is! Map) return;
      for (final MapEntry(:key, :value) in map.entries) {
        if (key is String && value is int && value > 0) _pending[key] = value;
      }
      if (state.loaded) unawaited(_flush());
    } catch (_) {
      // A broken queue costs at worst one more badge.
    }
  }

  Future<void> _savePending() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_pending.isEmpty) {
        await prefs.remove(_pendingKey);
      } else {
        await prefs.setString(_pendingKey, jsonEncode(_pending));
      }
    } catch (_) {
      // Retried on the next success.
    }
  }
}

/// Host read state; only the active host opens a connection.
final hostReadProvider = NotifierProvider.autoDispose.family<HostReadController, HostReadState, HostRef>(
  HostReadController.new,
);
