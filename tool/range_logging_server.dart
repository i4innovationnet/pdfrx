import 'dart:io';

void main(List<String> args) async {
  final config = _Config.parse(args);
  final file = File(config.filePath);
  if (!await file.exists()) {
    stderr.writeln('File not found: ${config.filePath}');
    exitCode = 2;
    return;
  }

  final fileSize = await file.length();
  final server = await HttpServer.bind(
    InternetAddress.loopbackIPv4,
    config.port,
  );

  stdout.writeln(
    'Range logging server listening on http://${server.address.address}:${server.port}${config.path}',
  );
  stdout.writeln('Serving file: ${file.path}');
  stdout.writeln('File size: $fileSize bytes');
  stdout.writeln('Single-range only; multi-range requests are rejected.');

  await for (final request in server) {
    final sw = Stopwatch()..start();
    final method = request.method;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    var status = HttpStatus.internalServerError;
    var bytesServed = 0;

    try {
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, 'application/pdf');
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');

      if (request.requestedUri.path != config.path) {
        status = HttpStatus.notFound;
        response.statusCode = status;
        response.write('Not Found');
        await response.close();
        continue;
      }

      if (method != 'GET' && method != 'HEAD') {
        status = HttpStatus.methodNotAllowed;
        response.statusCode = status;
        response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
        response.write('Method Not Allowed');
        await response.close();
        continue;
      }

      if (rangeHeader == null || rangeHeader.isEmpty) {
        status = HttpStatus.ok;
        bytesServed = fileSize;
        response.statusCode = status;
        response.headers.set(
          HttpHeaders.contentLengthHeader,
          fileSize.toString(),
        );
        if (method != 'HEAD') {
          await response.addStream(file.openRead());
        }
        await response.close();
        continue;
      }

      if (rangeHeader.contains(',')) {
        // Explicitly reject multi-range requests to keep behavior visible.
        status = HttpStatus.badRequest;
        response.statusCode = status;
        response.write(
          'Multi-range requests are not supported by this harness.',
        );
        await response.close();
        continue;
      }

      final parsed = _parseRangeHeader(rangeHeader, fileSize);
      if (parsed == null) {
        status = HttpStatus.requestedRangeNotSatisfiable;
        response.statusCode = status;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$fileSize',
        );
        await response.close();
        continue;
      }

      final start = parsed.$1;
      final endInclusive = parsed.$2;
      final contentLength = endInclusive - start + 1;

      status = HttpStatus.partialContent;
      bytesServed = contentLength;
      response.statusCode = status;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$endInclusive/$fileSize',
      );
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        contentLength.toString(),
      );

      if (method != 'HEAD') {
        await response.addStream(file.openRead(start, endInclusive + 1));
      }
      await response.close();
    } catch (error, stackTrace) {
      status = HttpStatus.internalServerError;
      stderr.writeln('Request handling failed: $error');
      stderr.writeln(stackTrace);
      try {
        request.response.statusCode = status;
      } catch (_) {
        // Ignore "headers already sent" style failures during error handling.
      }
      await request.response.close();
    } finally {
      sw.stop();
      stdout.writeln(
        '${DateTime.now().toIso8601String()} '
        '$method ${request.requestedUri.path} '
        'range=${rangeHeader ?? '-'} '
        'status=$status '
        'bytes=$bytesServed '
        'elapsedMs=${sw.elapsedMilliseconds}',
      );
    }
  }
}

(int, int)? _parseRangeHeader(String header, int fileSize) {
  final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
  if (match == null) {
    return null;
  }

  final startText = match.group(1) ?? '';
  final endText = match.group(2) ?? '';

  // bytes=-N (suffix bytes)
  if (startText.isEmpty && endText.isNotEmpty) {
    final suffixLength = int.tryParse(endText);
    if (suffixLength == null || suffixLength <= 0) {
      return null;
    }
    final start = fileSize > suffixLength ? fileSize - suffixLength : 0;
    final end = fileSize - 1;
    if (start > end) return null;
    return (start, end);
  }

  final start = int.tryParse(startText);
  if (start == null || start < 0 || start >= fileSize) {
    return null;
  }

  final end = endText.isEmpty ? fileSize - 1 : int.tryParse(endText);
  if (end == null) {
    return null;
  }

  final clampedEnd = end >= fileSize ? fileSize - 1 : end;
  if (clampedEnd < start) {
    return null;
  }
  return (start, clampedEnd);
}

final class _Config {
  const _Config({
    required this.filePath,
    required this.port,
    required this.path,
  });

  final String filePath;
  final int port;
  final String path;

  static _Config parse(List<String> args) {
    String? filePath;
    var port = 8088;
    var path = '/test.pdf';

    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (arg == '--help' || arg == '-h') {
        _printUsage();
        exit(0);
      }
      if (arg == '--file' && i + 1 < args.length) {
        filePath = args[++i];
        continue;
      }
      if (arg.startsWith('--file=')) {
        filePath = arg.substring('--file='.length);
        continue;
      }
      if (arg == '--port' && i + 1 < args.length) {
        port = int.parse(args[++i]);
        continue;
      }
      if (arg.startsWith('--port=')) {
        port = int.parse(arg.substring('--port='.length));
        continue;
      }
      if (arg == '--path' && i + 1 < args.length) {
        path = args[++i];
        continue;
      }
      if (arg.startsWith('--path=')) {
        path = arg.substring('--path='.length);
        continue;
      }
    }

    if (filePath == null || filePath.isEmpty) {
      _printUsage();
      stderr.writeln('Missing required argument: --file');
      exit(64);
    }
    if (port <= 0 || port > 65535) {
      stderr.writeln('Invalid --port: $port');
      exit(64);
    }
    if (!path.startsWith('/')) {
      path = '/$path';
    }

    return _Config(filePath: filePath, port: port, path: path);
  }

  static void _printUsage() {
    stdout.writeln(
      'Usage: dart run tool/range_logging_server.dart --file <pdf-path> [--port 8088] [--path /test.pdf]\n'
      '\n'
      'Example:\n'
      '  dart run tool/range_logging_server.dart \\\n'
      '    --file "/Users/iaezzy/Downloads/Quran-e-Majeed - Indo-Pak.pdf" \\\n'
      '    --port 8088 \\\n'
      '    --path /test.pdf',
    );
  }
}
