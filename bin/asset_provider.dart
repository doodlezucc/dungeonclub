import 'dart:io';
import 'dart:math';

import 'package:dungeonclub/actions.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;

/// Assets are static images stored in "web/images/assets/".
///
/// HTTP redirects (301) should be used to access these assets by their index,
/// for example: "http://localhost:7070/asset/scene/0" redirects to the first
/// scene asset (sorted by file name from A to Z).

final _pathRegex = RegExp(r'^asset/([^/]+)(?:/(\d+))?/?$');

final _dirAssets = <String, List<FileSystemEntity>>{};

Future<void> resizeAll(String dirPath, {int size = 2000}) async {
  var directory = Directory(dirPath);

  for (var f in await directory.list().toList()) {
    final ext = p.extension(f.path).toLowerCase();

    if (ext == '.png' || ext == '.jpg') {
      final file = f as File;

      var img = image.decodeImage(await file.readAsBytes())!;

      if (img.width != size && img.height != size) {
        print('Resizing ${f.path}');
        var useWidth = img.width >= img.height;

        img = image.copyResize(img,
            width: useWidth ? size : null,
            height: useWidth ? null : size,
            interpolation: image.Interpolation.average);

        await file.writeAsBytes(image.encodeJpg(img, quality: 90));
      }
    }
  }
  print('Resized images in $dirPath');
}

Future<void> createAssetPreview(
  String assetType, {
  int tileSize = 192,
  bool zoomIn = false,
}) async {
  final dirPath = ASSET_DIRECTORIES[assetType];
  final directory = Directory('web/$dirPath');

  final filePath = ASSET_PREVIEWS[assetType]!;
  final file = File('web/$filePath');

  if (await file.exists() || !await directory.exists()) return;

  print('Writing asset preview ${file.path}...');

  var sources = await directory.list().where((f) {
    var ext = p.extension(f.path).toLowerCase();
    return ext == '.png' || ext == '.jpg';
  }).toList()
    ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));

  if (sources.isEmpty) return null;

  var img = image.Image(
    width: tileSize,
    height: sources.length * tileSize,
    numChannels: 4, // RGB + alpha
  );

  for (var i = 0; i < sources.length; i++) {
    final src = sources[i] as File;
    var srcImg = image.decodeImage(await src.readAsBytes())!;

    if (zoomIn) {
      var cx = srcImg.width ~/ 2;
      var cy = srcImg.height ~/ 2;
      var size = (srcImg.height * 0.6).round();
      var inset = size ~/ 2;

      srcImg = image.copyCrop(
        srcImg,
        x: cx - inset,
        y: cy - inset,
        width: size,
        height: size,
      );

      srcImg = image.copyResize(
        srcImg,
        width: tileSize,
        height: tileSize,
        interpolation: image.Interpolation.average,
      );
    } else {
      srcImg = image.copyResizeCropSquare(srcImg, size: tileSize);
    }

    img = image.compositeImage(img, srcImg, dstY: tileSize * i);
  }

  final usePng = filePath.endsWith('.png');
  var bytes = usePng ? image.encodePng(img) : image.encodeJpg(img, quality: 90);

  await file.writeAsBytes(bytes);
  print('Wrote ${bytes.length ~/ 1000} KB!');
}

String getAssetDirectoryPath(String assetType) {
  return 'web/images/assets/$assetType/';
}

Future<List<FileSystemEntity>> _getSortedAssetsIn(String dirPath) async {
  if (_dirAssets[dirPath] == null) {
    _dirAssets[dirPath] = await Directory(dirPath).list().toList()
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
  }

  return _dirAssets[dirPath]!;
}

Future<String> resolveIndexedAsset(
  String assetPath, {
  bool pickRandom = false,
  bool fullPath = false,
}) async {
  assetPath = assetPath.replaceAll(r'\', '/');
  final match = _pathRegex.firstMatch(assetPath);

  if (match == null) {
    throw FormatException('Invalid asset path');
  }

  final assetType = match[1]!;
  if (!ASSET_DIRECTORIES.containsKey(assetType)) {
    throw FormatException('Unknown asset type');
  }

  final dirPath = getAssetDirectoryPath(assetType);
  final assetsRoot =
      await Directory('web/images/assets').resolveSymbolicLinks();
  final resolvedDir = await Directory(dirPath).resolveSymbolicLinks();
  if (!p.equals(p.join(assetsRoot, assetType), resolvedDir)) {
    throw FormatException('Asset directory is outside the assets root');
  }

  final assets = await _getSortedAssetsIn(dirPath);

  if (assets.isEmpty) {
    throw StateError('No assets found for $assetType');
  }
  if (!pickRandom && match[2] == null) {
    throw FormatException('Asset index is required');
  }

  final assetIndex =
      pickRandom ? Random().nextInt(assets.length) : int.parse(match[2]!);
  if (assetIndex < 0 || assetIndex >= assets.length) {
    throw RangeError.index(assetIndex, assets, 'assetIndex');
  }

  final file = assets[assetIndex];
  final fileName = p.basename(file.path);

  var resultDirectory = assetType;
  if (fullPath) {
    resultDirectory = 'images/assets/$resultDirectory';
  }

  return p.join(resultDirectory, fileName);
}
