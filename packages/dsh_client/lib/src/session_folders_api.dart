/// Bridge-backed drawer folders (`/dsh-go/v1/session-folders`): the drawer
/// view lives on the Host so the App, agent plugins and host backups share one
/// source of truth.
///
/// * `GET  /dsh-go/v1/session-folders`       -> { revision, view }
/// * `POST /dsh-go/v1/session-folders/apply` -> { baseRevision, dryRun?, operations }
///   answers { revision, view, created, warnings, dryRun }; a stale
///   [baseRevision] is refused with 409 `revision-conflict`.
/// * `GET  /dsh-go/v1/session-folders/follow` -> SSE (not read here yet).
///
/// Hosts without the routes (404 / an older bridge) and the relay tunnel
/// (`!canReachDshGo`) yield null from [readSessionFolders]: the caller keeps
/// its local copy.
library;

import 'carrier.dart';
import 'connection.dart';
import 'dsh_go_api.dart';
import 'errors.dart';
import 'json.dart';
import 'session_api.dart';

const dshGoSessionFoldersPath = '/dsh-go/v1/session-folders';
const dshGoSessionFoldersApplyPath = '$dshGoSessionFoldersPath/apply';

/// One snapshot of the Host's drawer view: [revision] for optimistic writes,
/// [view] in the App's DrawerView JSON shape.
class SessionFoldersSnapshot {
  const SessionFoldersSnapshot({required this.revision, required this.view});

  final int revision;
  final Map<String, Object?> view;

  static SessionFoldersSnapshot? fromJson(Object? json) {
    final map = asMap(json);
    final revision = asInt(map?['revision']);
    final view = asMap(map?['view']);
    if (map == null || revision == null || view == null) return null;
    return SessionFoldersSnapshot(revision: revision, view: view);
  }
}

Map<String, Object?>? _errorOf(DshHttpResponse response) {
  final body = asMap(tryDecodeJson(response.text));
  return asMap(body?['error']) ?? body;
}

DshRemoteException _foldersError(String path, DshHttpResponse response) {
  final error = _errorOf(response);
  final code = asString(error?['code']);
  return DshRemoteException(
    code == null ? 'session-folders/http-${response.statusCode}' : 'session-folders/$code',
    asString(error?['message']) ?? '$path: HTTP ${response.statusCode}',
    {'route': path, 'status': response.statusCode},
  );
}

extension SessionFoldersBridgeApi on DshClient {
  DshConnection get _foldersBridge => (carrier as DshHttpCarrier).connection;

  /// `GET /dsh-go/v1/session-folders`; null when the Host has no such routes
  /// (404: no bridge or an older one) or this carrier cannot reach the bridge.
  Future<SessionFoldersSnapshot?> readSessionFolders({Duration timeout = const Duration(seconds: 10)}) async {
    if (!canReachDshGo) return null;
    final response = await _foldersBridge.get(dshGoSessionFoldersPath, timeout: timeout);
    if (response.statusCode == 404 && _errorOf(response)?['code'] == null) return null;
    if (response.statusCode != 200) throw _foldersError(dshGoSessionFoldersPath, response);
    final snapshot = SessionFoldersSnapshot.fromJson(tryDecodeJson(response.text));
    if (snapshot == null) throw const DshProtocolException('$dshGoSessionFoldersPath: not a folders snapshot');
    return snapshot;
  }

  /// `POST /dsh-go/v1/session-folders/apply`; throws [DshRemoteException]
  /// `session-folders/revision-conflict` when [baseRevision] is stale.
  Future<SessionFoldersSnapshot> applySessionFolders({
    required int baseRevision,
    required List<Map<String, Object?>> operations,
    bool dryRun = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final response = await _foldersBridge.postJson(
      dshGoSessionFoldersApplyPath,
      {
        'baseRevision': baseRevision,
        if (dryRun) 'dryRun': true,
        'operations': operations,
      },
      timeout: timeout,
    );
    if (response.statusCode != 200) throw _foldersError(dshGoSessionFoldersApplyPath, response);
    final snapshot = SessionFoldersSnapshot.fromJson(tryDecodeJson(response.text));
    if (snapshot == null) throw const DshProtocolException('$dshGoSessionFoldersApplyPath: not a folders snapshot');
    return snapshot;
  }
}
