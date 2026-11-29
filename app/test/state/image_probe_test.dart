// Image container headers carry the pixel size, so the composer can refuse an
// oversized screenshot without decoding a single pixel of it.

import 'dart:typed_data';

import 'package:dsh_app/state/image_probe.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _bytes(List<int> head) => Uint8List.fromList(head);

List<int> _be16(int v) => [(v >> 8) & 0xFF, v & 0xFF];

List<int> _be32(int v) => [
  (v >> 24) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 8) & 0xFF,
  v & 0xFF,
];

List<int> _le16(int v) => [v & 0xFF, (v >> 8) & 0xFF];

List<int> _le24(int v) => [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF];

List<int> _le32(int v) => [
  v & 0xFF,
  (v >> 8) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 24) & 0xFF,
];

Uint8List _png(int width, int height) => _bytes([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // signature
  ..._be32(13),
  0x49, 0x48, 0x44, 0x52, // IHDR
  ..._be32(width),
  ..._be32(height),
  0x08, 0x03, 0x00, 0x00, 0x00,
]);

Uint8List _gif(int width, int height) => _bytes([
  0x47, 0x49, 0x46, 0x38, 0x39, 0x61, // GIF89a
  ..._le16(width),
  ..._le16(height),
  0x00, 0x00,
]);

/// SOI, one APP0 segment to skip, then the frame header.
Uint8List _jpeg(int width, int height, {bool progressive = false}) => _bytes([
  0xFF, 0xD8, // SOI
  0xFF, 0xE0, 0x00, 0x10, // APP0, 16-byte segment
  0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00,
  0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
  0xFF, progressive ? 0xC2 : 0xC0, 0x00, 0x11, 0x08, // SOF0 or SOF2
  ..._be16(height),
  ..._be16(width),
  0x03, 0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
]);

Uint8List _webpExtended(int width, int height) => _bytes([
  0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00,
  0x57, 0x45, 0x42, 0x50, // WEBP
  0x56, 0x50, 0x38, 0x58, 0x0A, 0x00, 0x00, 0x00, // VP8X, 10 bytes
  0x10, 0x00, 0x00, 0x00, // alpha flag, then reserved
  ..._le24(width - 1),
  ..._le24(height - 1),
]);

Uint8List _webpLossy(int width, int height) => _bytes([
  0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00,
  0x57, 0x45, 0x42, 0x50, // WEBP
  0x56, 0x50, 0x38, 0x20, 0x00, 0x00, 0x00, 0x00, // VP8
  0x00, 0x00, 0x00, // frame tag
  0x9D, 0x01, 0x2A, // start code
  ..._le16(width & 0x3FFF),
  ..._le16(height & 0x3FFF),
]);

Uint8List _webpLossless(int width, int height) => _bytes([
  0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00,
  0x57, 0x45, 0x42, 0x50, // WEBP
  0x56, 0x50, 0x38, 0x4C, 0x00, 0x00, 0x00, 0x00, // VP8L
  0x2F, // signature
  ..._le32(((width - 1) & 0x3FFF) | (((height - 1) & 0x3FFF) << 14)),
]);

void main() {
  test('PNG IHDR gives both sides', () {
    final size = probeImageSize(_png(180, 361));
    expect(size?.width, 180);
    expect(size?.height, 361);
    expect(size?.longestSide, 361);
  });

  test('GIF logical screen gives both sides', () {
    final size = probeImageSize(_gif(336, 352));
    expect(size?.width, 336);
    expect(size?.height, 352);
  });

  test('JPEG frame header is read after APP0 is skipped', () {
    final size = probeImageSize(_jpeg(493, 312));
    expect(size?.width, 493);
    expect(size?.height, 312);
  });

  test('progressive JPEG SOF2 is a frame', () {
    final size = probeImageSize(_jpeg(1260, 8208, progressive: true));
    expect(size?.width, 1260);
    expect(size?.height, 8208);
    expect(size!.longestSide > maxProviderImageSide, isTrue);
  });

  test('WebP extended, lossy and lossless headers are read', () {
    expect(probeImageSize(_webpExtended(576, 576))?.toString(), '576x576');
    expect(probeImageSize(_webpLossy(2400, 1500))?.toString(), '2400x1500');
    expect(probeImageSize(_webpLossless(64, 33))?.toString(), '64x33');
  });

  test('truncated containers return null', () {
    expect(probeImageSize(_png(180, 361).sublist(0, 20)), isNull);
    expect(probeImageSize(_gif(336, 352).sublist(0, 9)), isNull);
    expect(probeImageSize(_jpeg(493, 312).sublist(0, 4)), isNull);
    expect(probeImageSize(_webpExtended(576, 576).sublist(0, 22)), isNull);
  });

  test('foreign bytes and empty input return null', () {
    final foreign = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
    expect(probeImageSize(foreign), isNull);
    expect(probeImageSize(Uint8List(0)), isNull);
  });

  test('a zero side is treated as unknown', () {
    expect(probeImageSize(_gif(0, 352)), isNull);
    expect(probeImageSize(_png(180, 0)), isNull);
  });
}
