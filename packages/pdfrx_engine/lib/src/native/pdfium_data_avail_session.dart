import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;
import 'package:pdfium_dart/pdfium_dart.dart' as pdfium_bindings;
import 'package:synchronized/extension.dart';

import '../pdf_exception.dart';
import 'pdfium.dart';
import 'worker.dart';

/// Session wrapper for PDFium `FPDF_AVAIL` APIs.
///
/// The worker-side state owns:
/// - `FPDF_FILEACCESS`
/// - `FX_FILEAVAIL`
/// - `FX_DOWNLOADHINTS`
/// - `FPDF_AVAIL`
///
/// Network I/O is intentionally performed outside callback functions. Callback
/// handlers only inspect cache state or enqueue hinted byte segments.
class PdfiumDataAvailSession {
  PdfiumDataAvailSession._(this._stateId, {required this.fileSize});

  final int _stateId;
  final int fileSize;
  final Object _sync = Object();
  bool _disposed = false;
  bool _formReady = false;

  bool get isDisposed => _disposed;

  static const _defaultChunkSize = 64 * 1024;

  static Future<({PdfiumDataAvailSession? session, String? fallbackReason})> createForUri(
    Uri uri, {
    Map<String, String>? headers,
    Duration? timeout,
    int chunkSize = _defaultChunkSize,
  }) async {
    final result = await BackgroundWorker.compute(_workerCreateUriSession, (
      uri: uri.toString(),
      headers: headers,
      timeoutMs: timeout?.inMilliseconds,
      chunkSize: chunkSize,
    ));
    if (result.stateId == 0) {
      return (session: null, fallbackReason: result.fallbackReason);
    }
    return (session: PdfiumDataAvailSession._(result.stateId, fileSize: result.fileSize), fallbackReason: null);
  }

  Future<({int documentAddress, int errorCode})> openDocument({String? password}) async {
    return await _sync.synchronized(() async {
      _throwIfDisposed();
      return await BackgroundWorker.compute(_workerOpenDocument, (stateId: _stateId, password: password));
    });
  }

  Future<void> ensureFormReady() async {
    return await _sync.synchronized(() async {
      _throwIfDisposed();
      if (_formReady) return;
      await BackgroundWorker.compute(_workerEnsureFormReady, (stateId: _stateId));
      _formReady = true;
    });
  }

  Future<void> ensurePageReady(int zeroBasedPageIndex) async {
    return await _sync.synchronized(() async {
      _throwIfDisposed();
      await BackgroundWorker.compute(_workerEnsurePageReady, (stateId: _stateId, pageIndex: zeroBasedPageIndex));
    });
  }

  Future<void> dispose() async {
    await _sync.synchronized(() async {
      if (_disposed) return;
      _disposed = true;
      await BackgroundWorker.compute(_workerDisposeSession, (stateId: _stateId));
    });
  }

  void _throwIfDisposed() {
    if (_disposed) {
      throw StateError('PdfiumDataAvailSession already disposed.');
    }
  }
}

class _WorkerRange {
  _WorkerRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start;
}

class _WorkerSparseChunkCache {
  _WorkerSparseChunkCache({required this.fileSize, required this.chunkSize, required this.raf})
    : _chunkBits = Uint8List(((max(1, (fileSize + chunkSize - 1) ~/ chunkSize)) + 7) >> 3);

  final int fileSize;
  final int chunkSize;
  final RandomAccessFile raf;
  final Uint8List _chunkBits;

  int get chunkCount => max(1, (fileSize + chunkSize - 1) ~/ chunkSize);

  bool isRangeAvailable(int offset, int size) {
    if (size <= 0) return true;
    if (offset < 0 || offset + size > fileSize) return false;
    final startChunk = offset ~/ chunkSize;
    final endChunk = (offset + size - 1) ~/ chunkSize;
    for (var i = startChunk; i <= endChunk; i++) {
      if (!_isChunkCached(i)) return false;
    }
    return true;
  }

  int copyTo(int offset, Pointer<Uint8> target, int size) {
    if (!isRangeAvailable(offset, size)) return 0;
    raf.setPositionSync(offset);
    final read = raf.readIntoSync(target.asTypedList(size), 0, size);
    return read == size ? 1 : 0;
  }

  void writeBytes(int offset, Uint8List bytes) {
    if (bytes.isEmpty) return;
    if (offset < 0 || offset >= fileSize) return;
    final writable = min(bytes.length, fileSize - offset);
    raf.setPositionSync(offset);
    raf.writeFromSync(bytes, 0, writable);
    _markChunkRange(offset, writable);
  }

  List<_WorkerRange> missingChunkRanges(_WorkerRange hint) {
    if (hint.length <= 0) return const [];
    final startChunk = hint.start ~/ chunkSize;
    final endChunk = (hint.end - 1) ~/ chunkSize;
    final ranges = <_WorkerRange>[];
    int? runStartChunk;
    for (var chunk = startChunk; chunk <= endChunk; chunk++) {
      final missing = !_isChunkCached(chunk);
      if (missing) {
        runStartChunk ??= chunk;
      } else if (runStartChunk != null) {
        ranges.add(_chunkRunToRange(runStartChunk, chunk - 1));
        runStartChunk = null;
      }
    }
    if (runStartChunk != null) {
      ranges.add(_chunkRunToRange(runStartChunk, endChunk));
    }
    return ranges;
  }

  _WorkerRange _chunkRunToRange(int fromChunk, int toChunk) {
    final start = fromChunk * chunkSize;
    final end = min(fileSize, (toChunk + 1) * chunkSize);
    return _WorkerRange(start, end);
  }

  bool _isChunkCached(int chunkIndex) {
    return (_chunkBits[chunkIndex >> 3] & (1 << (chunkIndex & 7))) != 0;
  }

  void _markChunkRange(int offset, int size) {
    final startChunk = offset ~/ chunkSize;
    final endChunk = (offset + size - 1) ~/ chunkSize;
    for (var i = startChunk; i <= endChunk; i++) {
      _chunkBits[i >> 3] |= 1 << (i & 7);
    }
  }
}

typedef _NativeGetBlockCallable =
    NativeCallable<
      Int Function(Pointer<Void> param, UnsignedLong position, Pointer<UnsignedChar> pBuf, UnsignedLong size)
    >;
typedef _NativeIsDataAvailCallable =
    NativeCallable<Int Function(Pointer<pdfium_bindings.FX_FILEAVAIL> pThis, Size offset, Size size)>;
typedef _NativeAddSegmentCallable =
    NativeCallable<Void Function(Pointer<pdfium_bindings.FX_DOWNLOADHINTS> pThis, Size offset, Size size)>;

class _WorkerPdfiumDataAvailState {
  _WorkerPdfiumDataAvailState({
    required this.stateId,
    required this.uri,
    required this.fileSize,
    required this.headers,
    required this.timeout,
    required this.chunkSize,
    required this.client,
    required this.cacheFile,
    required this.cacheDir,
    required this.cache,
  });

  final int stateId;
  final Uri uri;
  final int fileSize;
  final Map<String, String>? headers;
  final Duration? timeout;
  final int chunkSize;
  final http.Client client;
  final File cacheFile;
  final Directory cacheDir;
  final _WorkerSparseChunkCache cache;

  final pendingHints = <_WorkerRange>[];
  _NativeGetBlockCallable? _nativeGetBlock;
  _NativeIsDataAvailCallable? _nativeIsDataAvail;
  _NativeAddSegmentCallable? _nativeAddSegment;
  Pointer<pdfium_bindings.FPDF_FILEACCESS>? fileAccess;
  Pointer<pdfium_bindings.FX_FILEAVAIL>? fileAvail;
  Pointer<pdfium_bindings.FX_DOWNLOADHINTS>? downloadHints;
  pdfium_bindings.FPDF_AVAIL avail = nullptr;
  pdfium_bindings.FPDF_DOCUMENT document = nullptr;

  Future<void> initFromBootstrap(Uint8List bootstrapBytes) async {
    cache.writeBytes(0, bootstrapBytes);
    _nativeGetBlock = _NativeGetBlockCallable.isolateLocal((
      Pointer<Void> param,
      int position,
      Pointer<UnsignedChar> pBuf,
      int size,
    ) {
      return cache.copyTo(position, pBuf.cast<Uint8>(), size);
    }, exceptionalReturn: 0);
    _nativeIsDataAvail = _NativeIsDataAvailCallable.isolateLocal((
      Pointer<pdfium_bindings.FX_FILEAVAIL> pThis,
      int offset,
      int size,
    ) {
      return cache.isRangeAvailable(offset, size) ? 1 : 0;
    }, exceptionalReturn: 0);
    _nativeAddSegment = _NativeAddSegmentCallable.isolateLocal((
      Pointer<pdfium_bindings.FX_DOWNLOADHINTS> pThis,
      int offset,
      int size,
    ) {
      _enqueueHint(offset, size);
    });

    fileAccess = malloc<pdfium_bindings.FPDF_FILEACCESS>();
    fileAccess!.ref.m_FileLen = fileSize;
    fileAccess!.ref.m_Param = nullptr;
    fileAccess!.ref.m_GetBlock = _nativeGetBlock!.nativeFunction;

    fileAvail = malloc<pdfium_bindings.FX_FILEAVAIL>();
    fileAvail!.ref.version = 1;
    fileAvail!.ref.IsDataAvail = _nativeIsDataAvail!.nativeFunction;

    downloadHints = malloc<pdfium_bindings.FX_DOWNLOADHINTS>();
    downloadHints!.ref.version = 1;
    downloadHints!.ref.AddSegment = _nativeAddSegment!.nativeFunction;

    avail = pdfium.FPDFAvail_Create(fileAvail!, fileAccess!);
    if (avail == nullptr) {
      throw const PdfException('Failed to create FPDFAvail session.');
    }
  }

  int get linearizationStatus => pdfium.FPDFAvail_IsLinearized(avail);

  Future<({int documentAddress, int errorCode})> openDocument(String? password) async {
    if (document != nullptr) {
      return (documentAddress: document.address, errorCode: 0);
    }
    await ensureDocReady();
    final loadedDoc = using((arena) {
      final passwordPtr = password?.toNativeUtf8(allocator: arena).cast<Char>() ?? nullptr;
      return pdfium.FPDFAvail_GetDocument(avail, passwordPtr);
    });
    if (loadedDoc == nullptr) {
      return (documentAddress: 0, errorCode: pdfium.FPDF_GetLastError());
    }
    document = loadedDoc;
    return (documentAddress: loadedDoc.address, errorCode: 0);
  }

  Future<void> ensureDocReady() async {
    await _ensureDataReady(
      checkAvailability: () => pdfium.FPDFAvail_IsDocAvail(avail, downloadHints!),
      what: 'document',
    );
  }

  Future<void> ensureFormReady() async {
    if (document == nullptr) {
      throw const PdfException('Document is not opened yet.');
    }
    for (var i = 0; i < 10000; i++) {
      final status = pdfium.FPDFAvail_IsFormAvail(avail, downloadHints!);
      if (status == pdfium_bindings.PDF_FORM_AVAIL || status == pdfium_bindings.PDF_FORM_NOTEXIST) {
        return;
      }
      if (status == pdfium_bindings.PDF_FORM_ERROR) {
        throw const PdfException('PDFium form availability failed.');
      }
      final fetched = await _fetchPendingHints();
      if (!fetched) {
        final bootstrapped = await _fetchBootstrapChunkIfNeeded();
        if (!bootstrapped) {
          throw const PdfException('PDFium form availability stalled without download hints.');
        }
      }
    }
    throw const PdfException('PDFium form availability exceeded retry limit.');
  }

  Future<void> ensurePageReady(int pageIndex) async {
    if (document == nullptr) {
      throw const PdfException('Document is not opened yet.');
    }
    await _ensureDataReady(
      checkAvailability: () => pdfium.FPDFAvail_IsPageAvail(avail, pageIndex, downloadHints!),
      what: 'page $pageIndex',
    );
  }

  Future<void> _ensureDataReady({required int Function() checkAvailability, required String what}) async {
    for (var i = 0; i < 10000; i++) {
      final status = checkAvailability();
      if (status == pdfium_bindings.PDF_DATA_AVAIL) {
        return;
      }
      if (status == pdfium_bindings.PDF_DATA_ERROR) {
        throw PdfException('PDFium availability failed for $what.');
      }
      final fetched = await _fetchPendingHints();
      if (!fetched) {
        final bootstrapped = await _fetchBootstrapChunkIfNeeded();
        if (!bootstrapped) {
          throw PdfException('PDFium availability stalled for $what without download hints.');
        }
      }
    }
    throw PdfException('PDFium availability exceeded retry limit for $what.');
  }

  void _enqueueHint(int offset, int size) {
    if (size <= 0) return;
    final clampedStart = offset.clamp(0, fileSize);
    final clampedEnd = min(fileSize, clampedStart + size);
    if (clampedStart >= clampedEnd) return;
    final range = _WorkerRange(clampedStart, clampedEnd);
    _mergePendingRange(range);
  }

  void _mergePendingRange(_WorkerRange range) {
    pendingHints.add(range);
    pendingHints.sort((a, b) => a.start.compareTo(b.start));
    final merged = <_WorkerRange>[];
    for (final current in pendingHints) {
      if (merged.isEmpty || current.start > merged.last.end) {
        merged.add(current);
      } else {
        final last = merged.removeLast();
        merged.add(_WorkerRange(last.start, max(last.end, current.end)));
      }
    }
    pendingHints
      ..clear()
      ..addAll(merged);
  }

  Future<bool> _fetchPendingHints() async {
    if (pendingHints.isEmpty) return false;
    final hints = List<_WorkerRange>.from(pendingHints);
    pendingHints.clear();
    var fetched = false;
    for (final hint in hints) {
      final missing = cache.missingChunkRanges(hint);
      for (final range in missing) {
        await _fetchRange(range.start, range.end);
        fetched = true;
      }
    }
    return fetched;
  }

  Future<bool> _fetchBootstrapChunkIfNeeded() async {
    final firstChunk = _WorkerRange(0, min(fileSize, chunkSize));
    final missing = cache.missingChunkRanges(firstChunk);
    if (missing.isEmpty) return false;
    for (final range in missing) {
      await _fetchRange(range.start, range.end);
    }
    return true;
  }

  Future<void> _fetchRange(int start, int endExclusive) async {
    if (start >= endExclusive) return;
    final inclusiveEnd = endExclusive - 1;
    final requestHeaders = <String, String>{if (headers != null) ...headers!, 'Range': 'bytes=$start-$inclusiveEnd'};
    final response = timeout == null
        ? await client.get(uri, headers: requestHeaders)
        : await client.get(uri, headers: requestHeaders).timeout(timeout!);
    if (response.statusCode != HttpStatus.partialContent) {
      throw PdfException('Range request failed for $uri: status=${response.statusCode} range=$start-$inclusiveEnd');
    }
    final contentRange = response.headers['content-range'];
    final parsed = _parseContentRange(contentRange);
    if (parsed == null) {
      throw PdfException('Missing/invalid Content-Range for $uri: $contentRange');
    }
    cache.writeBytes(parsed.start, response.bodyBytes);
  }

  Future<void> dispose() async {
    if (avail != nullptr) {
      pdfium.FPDFAvail_Destroy(avail);
      avail = nullptr;
    }
    _nativeGetBlock?.close();
    _nativeGetBlock = null;
    _nativeIsDataAvail?.close();
    _nativeIsDataAvail = null;
    _nativeAddSegment?.close();
    _nativeAddSegment = null;
    if (fileAccess != null) {
      malloc.free(fileAccess!);
      fileAccess = null;
    }
    if (fileAvail != null) {
      malloc.free(fileAvail!);
      fileAvail = null;
    }
    if (downloadHints != null) {
      malloc.free(downloadHints!);
      downloadHints = null;
    }
    client.close();
    try {
      await cache.raf.close();
    } catch (_) {}
    try {
      await cacheFile.delete();
    } catch (_) {}
    try {
      await cacheDir.delete(recursive: true);
    } catch (_) {}
  }
}

({int start, int end, int total})? _parseContentRange(String? contentRange) {
  if (contentRange == null) return null;
  final m = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(contentRange);
  if (m == null) return null;
  final start = int.parse(m.group(1)!);
  final end = int.parse(m.group(2)!);
  final total = int.parse(m.group(3)!);
  if (start < 0 || end < start || total <= end) return null;
  return (start: start, end: end, total: total);
}

Future<({int stateId, int fileSize, String? fallbackReason})> _workerCreateUriSession(
  ({String uri, Map<String, String>? headers, int? timeoutMs, int chunkSize}) params,
) async {
  final uri = Uri.parse(params.uri);
  final timeout = params.timeoutMs == null ? null : Duration(milliseconds: params.timeoutMs!);
  final client = http.Client();
  File? cacheFile;
  Directory? cacheDir;
  RandomAccessFile? raf;
  try {
    final bootstrapRangeEnd = params.chunkSize - 1;
    final bootstrapHeaders = <String, String>{
      if (params.headers != null) ...params.headers!,
      'Range': 'bytes=0-$bootstrapRangeEnd',
    };
    final bootstrapResponse = timeout == null
        ? await client.get(uri, headers: bootstrapHeaders)
        : await client.get(uri, headers: bootstrapHeaders).timeout(timeout);
    if (bootstrapResponse.statusCode != HttpStatus.partialContent) {
      client.close();
      return (stateId: 0, fileSize: 0, fallbackReason: 'range-not-supported status=${bootstrapResponse.statusCode}');
    }
    final parsed = _parseContentRange(bootstrapResponse.headers['content-range']);
    if (parsed == null) {
      client.close();
      return (stateId: 0, fileSize: 0, fallbackReason: 'missing-content-range');
    }

    cacheDir = await Directory.systemTemp.createTemp('pdfrx-avail-');
    cacheFile = File('${cacheDir.path}/cache.bin');
    raf = await cacheFile.open(mode: FileMode.write);
    await raf.truncate(parsed.total);
    final state = _WorkerPdfiumDataAvailState(
      stateId: _workerNextStateId++,
      uri: uri,
      fileSize: parsed.total,
      headers: params.headers,
      timeout: timeout,
      chunkSize: params.chunkSize,
      client: client,
      cacheFile: cacheFile,
      cacheDir: cacheDir,
      cache: _WorkerSparseChunkCache(fileSize: parsed.total, chunkSize: params.chunkSize, raf: raf),
    );
    await state.initFromBootstrap(bootstrapResponse.bodyBytes);

    final linearized = state.linearizationStatus;
    if (linearized != pdfium_bindings.PDF_LINEARIZED) {
      await state.dispose();
      return (stateId: 0, fileSize: 0, fallbackReason: 'non-linearized status=$linearized');
    }

    _workerSessions[state.stateId] = state;
    return (stateId: state.stateId, fileSize: state.fileSize, fallbackReason: null);
  } catch (e) {
    client.close();
    try {
      await raf?.close();
    } catch (_) {}
    try {
      await cacheFile?.delete();
    } catch (_) {}
    try {
      await cacheDir?.delete(recursive: true);
    } catch (_) {}
    return (stateId: 0, fileSize: 0, fallbackReason: 'availability-init-error: $e');
  }
}

Future<({int documentAddress, int errorCode})> _workerOpenDocument(({int stateId, String? password}) params) async {
  final state = _workerSessions[params.stateId];
  if (state == null) {
    return (documentAddress: 0, errorCode: pdfium_bindings.FPDF_ERR_FILE);
  }
  return await state.openDocument(params.password);
}

Future<void> _workerEnsureFormReady(({int stateId}) params) async {
  final state = _workerSessions[params.stateId];
  if (state == null) {
    throw const PdfException('Availability session not found.');
  }
  await state.ensureFormReady();
}

Future<void> _workerEnsurePageReady(({int stateId, int pageIndex}) params) async {
  final state = _workerSessions[params.stateId];
  if (state == null) {
    throw const PdfException('Availability session not found.');
  }
  await state.ensurePageReady(params.pageIndex);
}

Future<void> _workerDisposeSession(({int stateId}) params) async {
  final state = _workerSessions.remove(params.stateId);
  await state?.dispose();
}

int _workerNextStateId = 1;
final Map<int, _WorkerPdfiumDataAvailState> _workerSessions = {};
