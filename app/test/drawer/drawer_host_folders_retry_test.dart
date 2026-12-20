// Host-backed drawer folders: a temporary failure to read the Host's folder
// view must not leave the drawer without folders until the app restarts.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../workspace/support.dart' show FakeWorkspaceHost;

const _foldersPath = '/dsh-go/v1/session-folders';
const _applyPath = '$_foldersPath/apply';

class _SwitchableHost extends ActiveHostController {
  _SwitchableHost(this.initial);
  final HostRef initial;
  @override
  HostRef build() => initial;
  @override
  void select(HostRef host) => state = host;
}

class _ConnCtrl extends Notifier<AsyncValue<HostConnection?>> {
  @override
  AsyncValue<HostConnection?> build() => const AsyncLoading();
  void put(HostConnection? c) => state = AsyncData<HostConnection?>(c);
}

final _connProvider = NotifierProvider<_ConnCtrl, AsyncValue<HostConnection?>>(_ConnCtrl.new);

class _Wire {
  _Wire(this.handler);
  Future<DshHttpResponse> Function(String method, String path, Object? body) handler;
  final List<String> calls = [];
  int reads = 0;
  Future<DshHttpResponse> call(String method, String path, Object? body) {
    calls.add('$method $path');
    if (method == 'GET' && path == _foldersPath) reads++;
    return handler(method, path, body);
  }
}

class _FakeConnection extends DshConnection {
  _FakeConnection(this.wire) : super(Uri.parse('http://127.0.0.1:9'));
  final _Wire wire;
  @override
  Future<DshHttpResponse> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    bool followRedirects = true,
    int? maxResponseBytes,
  }) => wire.call('GET', path, null);
  @override
  Future<DshHttpResponse> postJson(String path, Object? body, {Duration? timeout}) => wire.call('POST', path, body);
}

DshHttpResponse _json(Object body, {int status = 200}) =>
    DshHttpResponse(status, 'application/json', Uint8List.fromList(utf8.encode(jsonEncode(body))));

Map<String, Object?> _snap(int revision, List<Map<String, Object?>> folders) => {
  'revision': revision,
  'view': {'folders': folders, 'sort': 'activity'},
};

Map<String, Object?> _folder(String id, String name, [List<String> sessions = const []]) => {
  'id': id,
  'name': name,
  'sessions': sessions,
};

HostConnection _hostConn(_Wire wire, {HostRef host = HostRef.local}) => HostConnection(
  client: DshClient.withCarrier(DshHttpCarrier(_FakeConnection(wire))),
  label: host.isLocal ? '本机' : '电脑',
  isLocal: host.isLocal,
  kind: host.kind,
  hostId: host.isLocal ? null : host.id,
);

String _localRaw(String name) => jsonEncode({
  'folders': [
    {'id': 'old', 'name': name, 'sessions': <String>[]},
  ],
  'sort': 'activity',
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ProviderContainer start(HostConnection? conn, {HostRef host = HostRef.local}) {
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _SwitchableHost(host)),
        activeConnectionProvider.overrideWith((ref) => ref.watch(_connProvider)),
      ],
    );
    addTearDown(container.dispose);
    container.read(_connProvider.notifier).put(conn);
    container.listen(drawerViewProvider, (_, _) {});
    return container;
  }

  List<String> names(ProviderContainer c) => [for (final f in c.read(drawerViewProvider).folders) f.name];

  testWidgets('a transient failure keeps the local copy and recovers by retry, without a restart', (tester) async {
    SharedPreferences.setMockInitialValues({DrawerViewController.keyFor(HostRef.local): _localRaw('旧副本')});
    var attempts = 0;
    final wire = _Wire((method, path, body) async {
      if (method != 'GET' || path != _foldersPath) throw StateError('unexpected $method $path');
      attempts++;
      if (attempts == 1) throw TimeoutException('engine still starting');
      return _json(_snap(95, [_folder('f1', '主机文件夹', ['s1'])]));
    });
    final c = start(_hostConn(wire));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(names(c), ['旧副本'], reason: 'old local copy is shown meanwhile');
    expect(attempts, 1);

    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 20));
    expect(names(c), ['主机文件夹'], reason: 'first retry (250ms) adopts the host view');
    expect(attempts, 2);

    await tester.pump(const Duration(seconds: 20));
    expect(attempts, 2, reason: 'no more reads after success');
    expect(names(c), ['主机文件夹']);
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString(DrawerViewController.keyFor(HostRef.local))!)['folders'][0]['name'], '旧副本',
        reason: 'the old prefs backup is never overwritten by a host read');
  });

  testWidgets('no client yet: falls back to prefs, then adopts the host once the client arrives', (tester) async {
    SharedPreferences.setMockInitialValues({DrawerViewController.keyFor(HostRef.local): _localRaw('旧副本')});
    final wire = _Wire((method, path, body) async => _json(_snap(95, [_folder('f1', '主机文件夹')])));
    final c = start(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(names(c), ['旧副本']);
    expect(wire.reads, 0);

    c.read(_connProvider.notifier).put(_hostConn(wire));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(names(c), ['主机文件夹']);
    expect(wire.reads, 1);
  });

  testWidgets('a 404 without an error code is a permanent unsupported host: no retry', (tester) async {
    SharedPreferences.setMockInitialValues({DrawerViewController.keyFor(HostRef.local): _localRaw('旧副本')});
    final wire = _Wire((method, path, body) async => _json({'ok': false}, status: 404));
    final c = start(_hostConn(wire));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(names(c), ['旧副本']);
    expect(wire.reads, 1);
    await tester.pump(const Duration(seconds: 20));
    expect(wire.reads, 1);
    expect(names(c), ['旧副本']);
  });

  testWidgets('a relay host (carrier cannot reach the bridge) never retries', (tester) async {
    const host = HostRef.relay('r1');
    SharedPreferences.setMockInitialValues({DrawerViewController.keyFor(host): _localRaw('旧副本')});
    final carrier = FakeWorkspaceHost();
    final conn = HostConnection(
      client: DshClient.withCarrier(carrier),
      label: 'relay',
      isLocal: false,
      kind: HostKind.relay,
      hostId: 'r1',
    );
    final c = start(conn, host: host);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(names(c), ['旧副本']);
    await tester.pump(const Duration(seconds: 20));
    expect(names(c), ['旧副本']);
    expect(carrier.calls.where((e) => e.$1.contains('folders')), isEmpty);
  });

  testWidgets('switching host cancels the pending retry and never lets an old host overwrite the new view', (tester) async {
    SharedPreferences.setMockInitialValues({
      DrawerViewController.keyFor(HostRef.local): _localRaw('本机旧副本'),
      DrawerViewController.keyFor(const HostRef.ssh('pc')): _localRaw('电脑旧副本'),
    });
    final localWire = _Wire((method, path, body) async => throw TimeoutException('local engine starting'));
    final pcWire = _Wire((method, path, body) async => _json(_snap(7, [_folder('pc1', 'PC文件夹')])));
    final c = start(_hostConn(localWire));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(names(c), ['本机旧副本']);
    expect(localWire.reads, 1);

    c.read(_connProvider.notifier).put(_hostConn(pcWire, host: const HostRef.ssh('pc')));
    c.read(activeHostProvider.notifier).select(const HostRef.ssh('pc'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(names(c), ['PC文件夹']);

    await tester.pump(const Duration(seconds: 20));
    expect(localWire.reads, 1, reason: 'the local retry timer was cancelled on host switch');
    expect(names(c), ['PC文件夹']);
    expect(pcWire.reads, 1);
  });

  testWidgets('after a successful host load, folder edits still apply on the host and never touch prefs', (tester) async {
    final raw = _localRaw('旧副本');
    SharedPreferences.setMockInitialValues({DrawerViewController.keyFor(HostRef.local): raw});
    Map<String, Object?> view = {'folders': [_folder('f1', '主机文件夹', ['s1'])], 'sort': 'activity'};
    var revision = 95;
    final wire = _Wire((method, path, body) async {
      if (method == 'GET' && path == _foldersPath) return _json({'revision': revision, 'view': view});
      if (method == 'POST' && path == _applyPath) {
        final map = body! as Map;
        if (map['baseRevision'] != revision) throw StateError('stale baseRevision ${map['baseRevision']}');
        final ops = (map['operations'] as List).cast<Map>();
        for (final op in ops) {
          if (op['op'] == 'createFolder') {
            (view['folders']! as List).insert(0, _folder(op['id'] as String, op['name'] as String,
                (op['sessions'] as List?)?.cast<String>() ?? const []));
          }
        }
        revision++;
        return _json({'revision': revision, 'view': view, 'created': const [], 'warnings': const []});
      }
      throw StateError('unexpected $method $path');
    });
    final c = start(_hostConn(wire));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(names(c), ['主机文件夹']);

    final id = await c.read(drawerViewProvider.notifier).createFolder('新文件夹');
    await tester.pump();
    expect(id, isNotNull);
    expect(names(c), ['新文件夹', '主机文件夹']);
    expect(wire.calls.where((e) => e.startsWith('POST $_applyPath')).length, 1);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(DrawerViewController.keyFor(HostRef.local)), raw,
        reason: 'host-backed writes never fall back to prefs');
  });

  testWidgets('a host empty view with local folders still migrates them up once', (tester) async {
    SharedPreferences.setMockInitialValues({DrawerViewController.keyFor(HostRef.local): _localRaw('要迁移的')});
    var revision = 1;
    Map<String, Object?> view = {'folders': <Object?>[], 'sort': 'activity'};
    final wire = _Wire((method, path, body) async {
      if (method == 'POST' && path == _applyPath) {
        final map = body! as Map;
        if (map['baseRevision'] != revision) throw StateError('stale baseRevision ${map['baseRevision']}');
        for (final op in (map['operations'] as List).cast<Map>()) {
          if (op['op'] == 'createFolder') {
            (view['folders']! as List).insert(0, _folder(op['id'] as String, op['name'] as String));
          }
        }
        revision++;
        return _json({'revision': revision, 'view': view, 'created': const [], 'warnings': const []});
      }
      return _json({'revision': revision, 'view': view});
    });
    final c = start(_hostConn(wire));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(names(c), ['要迁移的']);
    expect(wire.calls.where((e) => e.startsWith('POST $_applyPath')).length, 1);
  });
}
