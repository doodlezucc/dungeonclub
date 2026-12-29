import 'dart:io';

import 'package:path/path.dart' as p;

class SafePath {
  static Future<File?> resolveFile(String root,
      {required List<String> segments}) async {
    final canonicalRoot = await _resolvePath(root);
    final candidatePath = p.normalize(p.joinAll([canonicalRoot, ...segments]));
    if (!_isWithin(canonicalRoot, candidatePath)) return null;

    final resolvedPath = await _resolvePath(candidatePath);
    if (!_isWithin(canonicalRoot, resolvedPath)) return null;

    final file = File(resolvedPath);
    return await file.exists() ? file : null;
  }

  static bool _isWithin(String root, String candidate) =>
      p.equals(root, candidate) || p.isWithin(root, candidate);

  static Future<String> _resolvePath(String path) async {
    var current = p.normalize(p.absolute(path));
    final missingSegments = <String>[];

    while (await FileSystemEntity.type(current, followLinks: false) ==
        FileSystemEntityType.notFound) {
      final parent = p.dirname(current);
      if (parent == current) return current;
      missingSegments.insert(0, p.basename(current));
      current = parent;
    }

    final type = await FileSystemEntity.type(current, followLinks: false);
    late final String resolved;
    if (type == FileSystemEntityType.file) {
      resolved = await File(current).resolveSymbolicLinks();
    } else if (type == FileSystemEntityType.directory) {
      resolved = await Directory(current).resolveSymbolicLinks();
    } else if (type == FileSystemEntityType.link) {
      resolved = await Link(current).resolveSymbolicLinks();
    } else {
      resolved = current;
    }
    return p.normalize(p.joinAll([resolved, ...missingSegments]));
  }
}

extension UriSegments on Uri {
  List<String> getSafePathSegments() {
    for (final rawSegment in path.split('/')) {
      final String segment = Uri.decodeComponent(rawSegment);

      if (_isUnsafeSegment(segment)) {
        throw FormatException('Unsafe path segment "$segment"');
      }
    }

    final segments = pathSegments;
    if (segments.any(_isUnsafeSegment)) {
      throw FormatException('Uri "$this" contains unsafe path segments');
    }
    return segments;
  }

  static bool _isUnsafeSegment(String segment) =>
      segment == '.' ||
      segment == '..' ||
      segment.contains('/') ||
      segment.contains('\\') ||
      segment.contains(':') ||
      segment.contains('\u0000');
}
