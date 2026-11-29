import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import 'attachment_files_ohos.dart';

/// The native copy ceilings (`AttachmentFileRequest.parse`,
/// `AttachmentFileStore.ets`): one file, all files in one pick, and the picker's
/// slot count. Passing more is rejected before a dialog opens.
const int pickFileBytesCeiling = 200 * 1024 * 1024;
const int pickFileTotalCeiling = 400 * 1024 * 1024;
const int pickFileLimit = 9;

/// A selection the app can read: its own copy, and the name the picker showed.
class PickedLocalFile {
  const PickedLocalFile(this.file, this.name, this.size);

  final File file;
  final String name;
  final int size;
}

/// A pick that failed after the picker answered. Cancellation is `null`, not
/// this: callers keep their existing wording for both.
class FilePickException implements Exception {
  const FilePickException(this.reason);

  /// The native problem: `file_too_large`, `total_too_large`, `too_many`,
  /// `empty`, or `unreadable`.
  final String reason;

  bool get tooLarge => reason == 'file_too_large' || reason == 'total_too_large';

  @override
  String toString() => 'FilePickException($reason)';
}

bool get _isOhos => !kIsWeb && Platform.operatingSystem == 'ohos';

/// Picks one file and copies it to the file [target] names; null when the person
/// backs out.
///
/// [target] runs only after something was picked, so backing out touches no
/// directory. OH document grants are not file paths (see
/// `docs/design/harmonyos/attachment-files.md`), so OH reads the app's private
/// copy through `dsh/attachment-files` instead of `file_picker`. Other platforms
/// keep `file_picker` and its type filters; the OH system picker cannot restrict
/// suffixes, so a filter is a hint there and the importer still validates.
Future<PickedLocalFile?> pickFileInto(
  Future<File> Function() target, {
  FileType type = FileType.any,
  List<String>? allowedExtensions,
  int maxFileBytes = pickFileBytesCeiling,
}) async {
  if (_isOhos) return _consumeOne(target, maxFileBytes: maxFileBytes);
  final picked = await FilePicker.pickFile(type: type, allowedExtensions: allowedExtensions);
  if (picked == null) return null;
  final file = await target();
  final size = await _copyInto(file, picked.readAsByteStream());
  return PickedLocalFile(file, picked.name, size);
}

/// Picks one or more files into the directory [directory] answers; empty when
/// the person backs out.
///
/// [directory] runs only after something was picked. OH keeps at most
/// [pickFileLimit] entries (the native slot count); asking for more is a
/// [FilePickException] rather than a silent cut.
Future<List<PickedLocalFile>> pickFilesInto(
  Future<Directory> Function() directory, {
  required String prefix,
  int limit = pickFileLimit,
  FileType type = FileType.any,
  List<String>? allowedExtensions,
  int maxFileBytes = pickFileBytesCeiling,
}) async {
  final count = limit.clamp(1, pickFileLimit);
  if (_isOhos) return _consumeMany(directory, prefix, count, maxFileBytes);
  final picked = await FilePicker.pickFiles(type: type, allowedExtensions: allowedExtensions);
  if (picked.isEmpty) return const [];
  final folder = await directory();
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final result = <PickedLocalFile>[];
  for (final (index, file) in picked.indexed) {
    final target = File('${folder.path}/$prefix-$stamp-$index${_extensionOf(file.name)}');
    final size = await _copyInto(target, file.readAsByteStream());
    result.add(PickedLocalFile(target, file.name, size));
  }
  return result;
}

Future<PickedLocalFile?> _consumeOne(
  Future<File> Function() target, {
  required int maxFileBytes,
}) => const OhosAttachmentFiles().consume<PickedLocalFile?>(
  limit: 1,
  maxFileBytes: maxFileBytes.clamp(0, pickFileBytesCeiling),
  maxTotalBytes: maxFileBytes.clamp(0, pickFileBytesCeiling),
  maxImageBytes: 0,
  allowEmpty: false,
  use: (entries) async {
    // The native side owns the cache only until this returns: copy here.
    if (entries.isEmpty) return null;
    final entry = entries.first;
    if (entry.problem != null) throw FilePickException(entry.problem!);
    final file = await target();
    final size = await _copyInto(file, entry.readAsByteStream());
    return PickedLocalFile(file, entry.name, size);
  },
);

Future<List<PickedLocalFile>> _consumeMany(
  Future<Directory> Function() directory,
  String prefix,
  int limit,
  int maxFileBytes,
) async {
  if (limit <= 0) return const [];
  final total = (maxFileBytes * limit).clamp(0, pickFileTotalCeiling);
  return const OhosAttachmentFiles().consume<List<PickedLocalFile>>(
    limit: limit,
    maxFileBytes: maxFileBytes.clamp(0, pickFileBytesCeiling),
    maxTotalBytes: total,
    maxImageBytes: 0,
    allowEmpty: false,
    use: (entries) async {
      if (entries.isEmpty) return const [];
      for (final entry in entries) {
        if (entry.problem != null) throw FilePickException(entry.problem!);
      }
      final folder = await directory();
      await folder.create(recursive: true);
      final stamp = DateTime.now().microsecondsSinceEpoch;
      final result = <PickedLocalFile>[];
      for (final (index, entry) in entries.indexed) {
        final target = File('${folder.path}/$prefix-$stamp-$index${_extensionOf(entry.name)}');
        final size = await _copyInto(target, entry.readAsByteStream());
        result.add(PickedLocalFile(target, entry.name, size));
      }
      return result;
    },
  );
}

/// Copies [chunks] to [target] and answers how many bytes landed.
Future<int> _copyInto(File target, Stream<List<int>> chunks) async {
  final sink = target.openWrite();
  try {
    await sink.addStream(chunks);
  } finally {
    await sink.close();
  }
  return target.length();
}

/// A suffix safe to build a private path from, or empty.
String _extensionOf(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '';
  final extension = name.substring(dot).toLowerCase();
  return RegExp(r'^\.[a-z0-9]{1,8}$').hasMatch(extension) ? extension : '';
}
