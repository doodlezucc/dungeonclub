import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../bin/safe_path.dart';

void main() {
  group('Uri.getSafePathSegments()', () {
    test('Rejects encoded separators and traversal segments', () {
      for (final path in [
        '/asset%2F..%2F0',
        '/game%2F..%2Ffile.json',
        '/game/%5c..%5cfile.json',
      ]) {
        expect(
            () => Uri.parse(path).getSafePathSegments(), throwsFormatException,
            reason: path);
      }
    });

    test('URI-normalized dot segments do not remain in the path', () {
      final segments = Uri.parse('/game/../file.json').getSafePathSegments();

      expect(segments, isNot(contains('..')));
    });

    test('Does not decode a path segment more than once', () {
      expect(
        Uri.parse('/game/%252e%252e/file.json').getSafePathSegments(),
        equals(['game', '%2e%2e', 'file.json']),
      );
    });
  });

  test('SafePath.resolveFile rejects paths outside its root', () async {
    final temp = await Directory.systemTemp.createTemp('safe-path-test-');
    addTearDown(() => temp.delete(recursive: true));

    final root = await Directory(p.join(temp.path, 'root')).create();
    final inside = File(p.join(root.path, 'inside.txt'))
      ..writeAsStringSync('inside');

    expect(
      await SafePath.resolveFile(root.path, segments: ['..', 'outside.txt']),
      isNull,
    );
    expect(
      (await SafePath.resolveFile(root.path, segments: ['inside.txt']))?.path,
      equals(await inside.resolveSymbolicLinks()),
    );
  });

  test('SafePath.resolveFile rejects symlinks that escape its root', () async {
    final temp = await Directory.systemTemp.createTemp('safe-path-test-');
    addTearDown(() => temp.delete(recursive: true));

    final root = await Directory(p.join(temp.path, 'root')).create();
    final outside = File(p.join(temp.path, 'outside.txt'))
      ..writeAsStringSync('outside');
    final link = Link(p.join(root.path, 'linked.txt'));

    await link.create(outside.path);
    expect(
      await SafePath.resolveFile(root.path, segments: ['linked.txt']),
      isNull,
    );
  });
}
