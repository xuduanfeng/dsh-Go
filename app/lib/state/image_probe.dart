import 'dart:typed_data';

/// Provider hard limit: neither side of one request image may exceed this.
///
/// The DeepSeek Messages route rejects the whole request with a 400 when one
/// side is longer (`The image is too large to process: its width and height
/// must each be at most 8192 pixels`), and a durable oversized attachment makes
/// every later replay fail the same way. The composer therefore refuses such a
/// pick with an actionable message instead of letting it become history.
const maxProviderImageSide = 8192;

/// Pixel dimensions read from an image container header.
class ImageSize {
  const ImageSize(this.width, this.height);

  final int width;
  final int height;

  /// Width or height, whichever is longer.
  int get longestSide => width > height ? width : height;

  @override
  String toString() => '${width}x$height';
}

const List<int> _pngSignature = [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
];
const List<int> _jpegSignature = [0xFF, 0xD8, 0xFF];
const List<int> _gifSignature = [0x47, 0x49, 0x46, 0x38];
const List<int> _riffSignature = [0x52, 0x49, 0x46, 0x46];
const List<int> _webpSignature = [0x57, 0x45, 0x42, 0x50];
const List<int> _ihdrSignature = [0x49, 0x48, 0x44, 0x52];
const List<int> _vp8Signature = [0x56, 0x50, 0x38, 0x20];
const List<int> _vp8lSignature = [0x56, 0x50, 0x38, 0x4C];
const List<int> _vp8xSignature = [0x56, 0x50, 0x38, 0x58];
const List<int> _vp8StartCode = [0x9D, 0x01, 0x2A];

/// Reads the pixel dimensions from a PNG, JPEG, GIF or WebP header.
///
/// Only container headers are inspected: no pixel is decoded and no allocation
/// depends on the image size, so a 100 MP screenshot costs the same as a
/// thumbnail. Returns null for an unknown or truncated container.
ImageSize? probeImageSize(Uint8List bytes) {
  if (_startsWith(bytes, 0, _pngSignature)) return _pngSize(bytes);
  if (_startsWith(bytes, 0, _jpegSignature)) return _jpegSize(bytes);
  if (_startsWith(bytes, 0, _gifSignature)) return _gifSize(bytes);
  if (_startsWith(bytes, 0, _riffSignature) &&
      _startsWith(bytes, 8, _webpSignature)) {
    return _webpSize(bytes);
  }
  return null;
}

bool _startsWith(Uint8List bytes, int offset, List<int> signature) {
  if (offset < 0 || bytes.length < offset + signature.length) return false;
  for (var i = 0; i < signature.length; i++) {
    if (bytes[offset + i] != signature[i]) return false;
  }
  return true;
}

int _be16(Uint8List b, int i) => (b[i] << 8) | b[i + 1];
int _be32(Uint8List b, int i) =>
    (b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3];
int _le16(Uint8List b, int i) => b[i] | (b[i + 1] << 8);
int _le24(Uint8List b, int i) => b[i] | (b[i + 1] << 8) | (b[i + 2] << 16);
int _le32(Uint8List b, int i) =>
    b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24);

ImageSize? _pngSize(Uint8List b) {
  // 8-byte signature, 4-byte IHDR length, then the chunk type and its payload.
  if (b.length < 24) return null;
  if (!_startsWith(b, 12, _ihdrSignature)) return null;
  return _size(_be32(b, 16), _be32(b, 20));
}

ImageSize? _gifSize(Uint8List b) {
  // GIF87a/GIF89a store the logical screen size little-endian at offset 6.
  if (b.length < 10) return null;
  return _size(_le16(b, 6), _le16(b, 8));
}

ImageSize? _jpegSize(Uint8List b) {
  // Walk the marker segments up to the first SOF: that frame header carries
  // the codestream size. APPn/EXIF/ICC payloads are skipped by their length.
  var offset = 2;
  while (offset + 1 < b.length) {
    if (b[offset] != 0xFF) return null;
    var marker = b[offset + 1];
    while (marker == 0xFF && offset + 2 < b.length) {
      offset++;
      marker = b[offset + 1];
    }
    // Standalone markers carry no length: TEM and the restart markers.
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
      offset += 2;
      continue;
    }
    // EOI, or the scan that follows the frame header we failed to read.
    if (marker == 0xD9 || marker == 0xDA) return null;
    if (offset + 3 >= b.length) return null;
    final segment = _be16(b, offset + 2);
    if (segment < 2) return null;
    // SOF0-3/5-7/9-11/13-15; C4 (DHT), C8 (JPG) and CC (DAC) are not frames.
    final isFrame = marker >= 0xC0 &&
        marker <= 0xCF &&
        marker != 0xC4 &&
        marker != 0xC8 &&
        marker != 0xCC;
    if (isFrame) {
      if (offset + 9 > b.length) return null;
      // One precision byte, then height and width big-endian.
      return _size(_be16(b, offset + 7), _be16(b, offset + 5));
    }
    offset += 2 + segment;
  }
  return null;
}

ImageSize? _webpSize(Uint8List b) {
  if (b.length < 16) return null;
  if (_startsWith(b, 12, _vp8Signature)) {
    // Lossy: 3-byte frame tag, 3-byte start code, 14-bit sides.
    if (b.length < 30) return null;
    if (!_startsWith(b, 23, _vp8StartCode)) return null;
    return _size(_le16(b, 26) & 0x3FFF, _le16(b, 28) & 0x3FFF);
  }
  if (_startsWith(b, 12, _vp8lSignature)) {
    // Lossless: 0x2F signature, then 14-bit width and height minus one.
    if (b.length < 25 || b[20] != 0x2F) return null;
    final bits = _le32(b, 21);
    return _size((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1);
  }
  if (_startsWith(b, 12, _vp8xSignature)) {
    // Extended: canvas size minus one, 24-bit little-endian each.
    if (b.length < 30) return null;
    return _size(_le24(b, 24) + 1, _le24(b, 27) + 1);
  }
  return null;
}

ImageSize? _size(int width, int height) =>
    width > 0 && height > 0 ? ImageSize(width, height) : null;
