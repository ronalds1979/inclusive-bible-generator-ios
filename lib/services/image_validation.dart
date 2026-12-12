import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

const int maxImageDimension = 16384;
const int maxImagePixels = 64000000;

final RegExp _androidUserRootRegExp = RegExp(r'^/data/user/\d+$');
final RegExp _androidEmulatedRootRegExp = RegExp(r'^/storage/emulated/\d+$');

/// Returns true if [path] is a known OS-managed root directory or system
/// symlink mountpoint (e.g. macOS/iOS `/var -> /private/var`, `/tmp -> /private/tmp`,
/// or Android `/data/user/0 -> /data/data`).
///
/// Only used for ancestor directories during lineage checks—never for the
/// target leaf file itself.
bool isSystemManagedAncestorPath(String path) {
  final String posix = path.replaceAll('\\', '/');
  if (posix == '/data/data' ||
      posix == '/data/user' ||
      posix == '/data' ||
      posix == '/sdcard' ||
      posix == '/mnt/sdcard' ||
      posix == '/storage/self/primary' ||
      posix == '/storage/emulated' ||
      posix == '/storage' ||
      posix == '/mnt' ||
      _androidUserRootRegExp.hasMatch(posix) ||
      _androidEmulatedRootRegExp.hasMatch(posix)) {
    return true;
  }
  if ((Platform.isMacOS || Platform.isIOS) &&
      (posix == '/var' || posix == '/tmp' || posix == '/etc')) {
    return true;
  }
  return false;
}

/// Returns true if [path] or any non-system ancestor directory is a symbolic
/// link, or if [path] uses unsafe UNC/device syntax.
Future<bool> hasSymbolicLinkInLineage(String path) async {
  final String trimmed = path.trim();
  if (trimmed.isEmpty || trimmed.contains('\x00')) return true;
  // 🛡️ Sentinel: Reject UNC/device prefixes before filesystem syscalls
  final String normalized = trimmed.replaceAll('/', '\\');
  if (normalized.startsWith(r'\\') || normalized.startsWith(r'\??\')) {
    return true;
  }
  try {
    FileSystemEntity current = File(trimmed).absolute;
    final Set<String> visited = <String>{};
    bool isAncestor = false;
    while (visited.add(current.path)) {
      if (isAncestor && isSystemManagedAncestorPath(current.path)) {
        break;
      }
      final FileSystemEntityType type = await FileSystemEntity.type(
        current.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.link) {
        return true;
      }
      final Directory parent = current.parent;
      if (parent.path == current.path) {
        break;
      }
      current = parent;
      isAncestor = true;
    }
    return false;
  } catch (_) {
    return true;
  }
}

/// Returns true when raster image dimensions are positive and bounded against pixel-bomb OOMs.
bool isSafeImageDimensions(int width, int height) {
  if (width <= 0 || height <= 0) return false;
  if (width > maxImageDimension || height > maxImageDimension) return false;
  return width <= maxImagePixels ~/ height;
}

/// Inspects an encoded image header without decoding pixels and checks dimension bounds.
Future<bool> hasSafeImageDimensionsFile(String path) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  try {
    buffer = await ui.ImmutableBuffer.fromFilePath(path);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    return isSafeImageDimensions(descriptor.width, descriptor.height);
  } catch (_) {
    return false;
  } finally {
    descriptor?.dispose();
    buffer?.dispose();
  }
}

/// Verifies PNG, JPEG, WebP, or iPhone/iPad HEIC/HEIF raster image magic bytes
/// before decoding or saving.
bool isValidRasterImageBytes(Uint8List bytes) {
  // PNG: 89 50 4E 47
  if (bytes.length >= 4 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return true;
  }
  // JPEG: FF D8 FF
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return true;
  }
  // WebP: "RIFF" .... "WEBP"
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return true;
  }
  // ISO-BMFF HEIC / HEIF (standard iPhone/iPad Camera Roll format):
  // bytes[4..7] == "ftyp" and major brand in {heic, heix, hevc, hevx, mif1, msf1}
  if (bytes.length >= 12 &&
      bytes[4] == 0x66 &&
      bytes[5] == 0x74 &&
      bytes[6] == 0x79 &&
      bytes[7] == 0x70) {
    final String brand = String.fromCharCodes(bytes.sublist(8, 12));
    if (brand == 'heic' ||
        brand == 'heix' ||
        brand == 'hevc' ||
        brand == 'hevx' ||
        brand == 'mif1' ||
        brand == 'msf1') {
      return true;
    }
  }
  return false;
}
