import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dungeonclub/actions.dart';
import 'package:dungeonclub/environment.dart';
import 'package:graceful/graceful.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_web_socket/shelf_web_socket.dart' as ws;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'asset_provider.dart';
import 'audio.dart';
import 'autosave.dart';
import 'config.dart';
import 'connections.dart';
import 'data.dart';
import 'entry_parser.dart';
import 'mail.dart';
import 'maintenance.dart';
import 'recovery_handler.dart';
import 'safe_path.dart';
import 'untaint.dart';

const _hostname = '0.0.0.0';
const githubUrl =
    'https://raw.githubusercontent.com/doodlezucc/dungeonclub/master';

const wsPing = Duration(seconds: 15);

const SERVE_PORT = 'port';
const SERVE_BOOTSTRAP = 'bootstrap';
const SERVE_BOOTSTRAP_NONE = 'none';
const SERVE_BOOTSTRAP_LOGGING = 'logging';
const SERVE_BOOTSTRAP_ALL = 'all';
const SERVE_BOOTSTRAP_ALLOWED = [
  SERVE_BOOTSTRAP_NONE,
  SERVE_BOOTSTRAP_LOGGING,
  SERVE_BOOTSTRAP_ALL,
];

final httpClient = http.Client();

void main(List<String> args, [SendPort? signalsToParent]) async {
  resetCurrentWorkingDir();
  final server = Server();

  // Handle "mail" argument
  final runMailSetup = args.contains('mail');
  if (runMailSetup) {
    return await setupMailAuth();
  }

  // Check for maintenance file
  if (await server.maintainer.file.exists()) {
    print('Server restart blocked by maintenance file!');
    await Future.delayed(Duration(seconds: 5));
    exit(1);
  }

  // Start server in given bootstrap mode
  final D = Server.argParser.tryArgParse(args);
  final bootstrapMode = D[SERVE_BOOTSTRAP];

  final logFile = 'logs/latest.log';
  final enableLogging = bootstrapMode != SERVE_BOOTSTRAP_NONE;
  final enableChildProcess =
      bootstrapMode == SERVE_BOOTSTRAP_ALL || Environment.isCompiled;

  final signalsFromParent = ReceivePort();
  signalsFromParent.first.then((_) async {
    await server.shutdown();

    // Notify the development launch script that the server has exited
    signalsToParent!.send(null);
    Isolate.current.kill(); // Kill any dangling asynchronous futures
  });

  return bootstrap(
    (args) async {
      await server.start(args);

      if (signalsToParent != null) {
        // Notify the development launch script that the server
        // is now started
        signalsToParent.send(signalsFromParent.sendPort);
      }
    },
    args: args,
    fileOut: logFile,
    fileErr: logFile,
    enableLogFiles: enableLogging,
    enableChildProcess: enableChildProcess,
    onExit: server.onExit,
    exitAfterBody: false,
  );
}

void resetCurrentWorkingDir() {
  var exe = Platform.script.toFilePath();
  var root = p.dirname(exe);
  if (p.extension(exe) == '.dart') root = p.dirname(root);
  Directory.current = root;
}

class Server {
  String? _address;
  String? get address => _address;

  late final ServerData data;
  late final AutoSaver autoSaver;
  late final Maintainer maintainer;
  late final AccountMaintainer accountMaintainer;

  late final HttpServer httpServer;

  Server() {
    data = ServerData(this);
    autoSaver = AutoSaver(data);
    maintainer = Maintainer(this, 'maintenance');
    accountMaintainer = AccountMaintainer(this, 'account');
  }

  Future<void> start(List<String> args) async {
    var D = argParser.tryArgParse(args);
    Environment.applyConfig(D);

    print('Starting server...');

    var portStr = D[SERVE_PORT] ?? Platform.environment['PORT'] ?? '7070';
    var port = int.parse(portStr);

    unawaited(data.init().then((_) {
      if (Environment.enableMockAccount) loadMockAccounts();
    }));

    Response _cors(Response response) => response.change(headers: {
          'Access-Control-Allow-Origin': '*',
          'Access-Control-Allow-Methods': 'GET, POST',
          'Access-Control-Allow-Headers': 'Origin, Content-Type, X-Auth-Token',
        });

    var _fixCORS = createMiddleware(responseHandler: _cors);

    var handler =
        const Pipeline().addMiddleware(_fixCORS).addHandler(_handleRequest);

    httpServer = await io.serve(handler, _hostname, port);

    var config = File('config');
    if (await config.exists()) {
      _address = await config.readAsString();
    }

    var servePort = httpServer.port;
    _address = _address?.trim() ?? 'http://${await _getNetworkIP()}:$servePort';

    await initializeMailServer();
    autoSaver.init();
    RecoveryHandler.init();
    maintainer.autoCheckForFile();
    accountMaintainer.autoCheckForFile();

    await createAssetPreview(IMAGE_TYPE_PC, tileSize: 240);
    await createAssetPreview(IMAGE_TYPE_ENTITY, tileSize: 240);
    await createAssetPreview(IMAGE_TYPE_SCENE, zoomIn: true);

    if (Environment.enableMusic) {
      await loadAmbience();
      print('Loaded music playlists');
    } else {
      print('Music playlists not enabled');
    }

    print('''\nDungeon Club is ready!
  - Local:   http://localhost:$servePort
  - Network: $address
''');
  }

  static Future<String> _getNetworkIP() async {
    final available =
        await NetworkInterface.list(type: InternetAddressType.IPv4);
    return available[0].addresses[0].address;
  }

  static final argParser = EntryParser(Environment.defaultConfigServe,
      prepend: (argParser, addFlag) {
    argParser.addCommand('mail');
    argParser.addOption(
      SERVE_PORT,
      abbr: 'p',
      help: 'Specifies the server port.\n(defaults to 7070)',
    );

    var defaultBoot = SERVE_BOOTSTRAP_LOGGING;
    if (Environment.isCompiled) {
      defaultBoot = SERVE_BOOTSTRAP_ALL;
    } else if (isDebugMode) {
      defaultBoot = SERVE_BOOTSTRAP_NONE;
    }

    argParser.addOption(
      SERVE_BOOTSTRAP,
      aliases: ['boot'],
      allowed: SERVE_BOOTSTRAP_ALLOWED,
      defaultsTo: defaultBoot,
      allowedHelp: {
        SERVE_BOOTSTRAP_NONE: 'Run without additional functionality',
        SERVE_BOOTSTRAP_LOGGING: 'Enable log files',
        SERVE_BOOTSTRAP_ALL:
            'Enable log files and graceful exits (launches in a detached process)'
      },
      help: 'Which parts to enable in the bootstrapper.',
    );
  });

  /// Shuts down the server gracefully.
  Future<void> shutdown() async => await onExit();

  /// Handles server shutdown gracefully and returns an exit code.
  Future<int> onExit() async {
    try {
      httpClient.close();
      await Future.wait([
        data.save(),
        sendPendingFeedback(),
        closeMailServer(),
        httpServer.close(),
        RecoveryHandler.save(),
      ]);
    } finally {
      // Wait so users can read exit messages
      if (Environment.isCompiled) {
        await Future.delayed(Duration(seconds: 1));
      }

      return 0;
    }
  }

  Future<void> loadMockAccounts() async {
    var separator = ': ';
    var file = File('login.yaml');

    if (await file.exists()) {
      var lines = await file.readAsLines();
      for (var line in lines) {
        if (line.trimLeft().startsWith('#')) continue;

        var index = line.indexOf(separator);
        if (index > 0) {
          var name = line.substring(0, index).trim();
          var password = line.substring(index + 2).trim();

          var acc = data.getAccount(name);
          if (acc != null) {
            acc.setPassword(password);
          } else {
            data.accounts.add(Account(data, name, password));
            print('Registered mock account "$name"');
          }
        }
      }
    }
  }

  String getMimeType(File f) {
    switch (p.extension(f.path)) {
      case '.html':
        return 'text/html';
      case '.css':
        return 'text/css';
      case '.md':
        return 'text/markdown';
      case '.js':
        return 'text/javascript';
      case '.png':
        return 'image/png';
      case '.jpg':
        return 'image/jpeg';
      case '.svg':
        return 'image/svg+xml';

      // Legacy: In the past, uploaded game image assets didn't have a file
      // extension, although always being JPEGs.
      case '':
        return 'image/jpeg';

      default:
        return 'text/plain';
    }
  }

  void _onWebSocketConnect(WebSocketChannel ws) => onConnect(this, ws);

  Future<Response> _handleRequest(Request request) async {
    if (!Bootstrapper.isRunning) {
      return Response.forbidden('Server is shutting down.');
    }

    late List<String> segments;

    try {
      segments = request.url.getSafePathSegments();
    } catch (_) {
      return Response.badRequest(body: 'Invalid path.');
    }

    if (segments.isEmpty) {
      return _serveIndexHtml();
    }

    if (segments[0] == 'home') {
      return _serveIndexHtml();
    }

    if (segments[0] == 'privacy') {
      return _serveFile(File('web/privacy.html'), mimeType: 'text/html');
    }

    if (segments.first == 'ws') {
      return await ws.webSocketHandler(
        _onWebSocketConnect,
        pingInterval: wsPing,
      )(request);
    }

    // Redirect MP4 file requests to their location on GitHub (bad practice!)
    else if (segments.last.endsWith('.mp4')) {
      return Response.seeOther(
        '$githubUrl/web/videos/${segments.last}',
        headers: {'Set-Cookie': ''},
      );
    }

    // Expose connection counts on /online
    else if (segments.first == 'online') {
      final count = connections.length;
      final loggedIn = connections.where((e) => e.account != null).length;
      return Response.ok('Connections: $count\nLogged in: $loggedIn');
    }

    // Circumvent forbidden canvas embedding of external images on /untaint
    else if (segments.isNotEmpty && segments[0] == 'untaint') {
      return untaint(request);
    }

    // Serve indexed assets on /asset/.../<index>
    else if (segments[0] == 'asset') {
      try {
        final assetPath = path.joinAll(segments);
        final redirect = await resolveIndexedAsset(assetPath, fullPath: true);
        return Response.movedPermanently('/$redirect');
      } catch (_) {
        return Response.badRequest(body: 'Invalid asset path.');
      }
    } else if (segments.length >= 2) {
      // Serve game assets
      if (segments[0] == 'database' && segments[1] == 'games') {
        if (segments.last == 'pc') {
          return Response.seeOther('$address/images/assets/default_pc.jpg');
        }

        return _serveFileWithin(
          path.join(DungeonClubConfig.databasePath, 'database', 'games'),
          segments: segments.skip(2).toList(),
        );
      }

      // Serve audio files
      else if (segments[0] == 'ambience') {
        return _serveFileWithin(
          path.join(DungeonClubConfig.databasePath, 'ambience'),
          segments: segments.skip(1).toList(),
        );
      }
    }

    // Serve default files from the web/ directory
    final isGameRoute = segments[0] == 'game' && segments.length >= 2;
    final isGamePageHtml =
        isGameRoute && segments.length == 2 && !segments[1].contains('.');

    if (isGamePageHtml) {
      return _serveIndexHtml();
    }

    final webSegments = isGameRoute ? segments.skip(1).toList() : segments;
    return _serveFileWithin('web', segments: webSegments);
  }

  Future<Response> _serveIndexHtml() async {
    final indexHtmlFile = File('web/index.html');

    if (Environment.isCompiled) {
      final htmlBody = await indexHtmlFile.readAsString();
      final htmlBodyInjected = injectEnvironmentInFrontend(htmlBody);
      final htmlBodyInjectedBytes = utf8.encode(htmlBodyInjected);

      return _serveFileBody(
        body: htmlBodyInjectedBytes,
        length: htmlBodyInjectedBytes.lengthInBytes,
        mimeType: 'text/html',
      );
    }

    return _serveFile(indexHtmlFile, mimeType: 'text/html');
  }

  Future<Response> _serveFileWithin(
    String root, {
    required List<String> segments,
  }) async {
    final file = await SafePath.resolveFile(root, segments: segments);

    if (file == null) return _notFound();

    final mimeType = getMimeType(file);
    return _serveFile(file, mimeType: mimeType);
  }

  Future<Response> _serveFile(File file, {required String mimeType}) async {
    final body = await file.readAsBytes();
    final length = body.lengthInBytes;

    return _serveFileBody(body: body, length: length, mimeType: mimeType);
  }

  Response _serveFileBody({
    required Object? body,
    required int length,
    required String mimeType,
  }) {
    return Response(
      200,
      body: body,
      headers: {
        'Content-Type': mimeType,
        'Content-Length': '$length',
        'Content-Range': 'bytes */$length',
        'Accept-Ranges': 'bytes',
      },
    );
  }

  String injectEnvironmentInFrontend(String indexHtml) {
    // Matches the inner HTML of a <script> with the "data-environment" attribute.
    final regex = RegExp(r'(?<=<script data-environment>).*?(?=<\/script>)');

    final envJson = jsonEncode(Environment.frontendInjectionEntries);
    return indexHtml.replaceFirst(regex, 'window.ENV = $envJson');
  }

  static Response _notFound() => Response.notFound('Not found.');
}
