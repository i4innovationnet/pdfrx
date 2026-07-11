import 'dart:async';
import 'dart:math';

import 'package:file_selector/file_selector.dart' as fs;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:pdfrx/pdfrx.dart';
import 'package:url_launcher/url_launcher.dart';

import 'markers_view.dart';
import 'noto_google_fonts.dart';
import 'outline_view.dart';
import 'password_dialog.dart';
import 'search_view.dart';
import 'thumbnails_view.dart';

const _pdfUrlEnv = String.fromEnvironment('PDF_URL');
const _preferRangeAccessEnv = bool.fromEnvironment(
  'PREFER_RANGE_ACCESS',
  defaultValue: false,
);
const _preferPageAvailabilityEnv = bool.fromEnvironment(
  'PREFER_PAGE_AVAILABILITY',
  defaultValue: false,
);
const _useProgressiveLoadingEnv = bool.fromEnvironment(
  'USE_PROGRESSIVE_LOADING',
  defaultValue: true,
);
const _autoJumpPagesEnv = String.fromEnvironment('AUTO_JUMP_PAGES');

void main(List<String> args) {
  runApp(MyApp(fileOrUri: args.isNotEmpty ? args[0] : null));
}

class MyApp extends StatelessWidget {
  const MyApp({this.fileOrUri, super.key});

  final String? fileOrUri;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pdfrx example',
      home: MainPage(fileOrUri: fileOrUri),
    );
  }
}

class MainPage extends StatefulWidget {
  const MainPage({this.fileOrUri, super.key});

  final String? fileOrUri;

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  final documentRef = ValueNotifier<PdfDocumentRef?>(null);
  final controller = PdfViewerController();
  final showLeftPane = ValueNotifier<bool>(false);
  final outline = ValueNotifier<List<PdfOutlineNode>?>(null);
  final textSearcher = ValueNotifier<PdfTextSearcher?>(null);
  final _markers = <int, List<Marker>>{};
  List<PdfPageTextRange>? textSelections;

  bool _isDraggingHandle = false;
  // Magnifier animation controller
  late final AnimationController _magnifierAnimController = AnimationController(
    duration: const Duration(milliseconds: 250),
    vsync: this,
  );
  late final List<int> _autoJumpPages = _parseAutoJumpPages(_autoJumpPagesEnv);
  bool _autoJumpExecuted = false;

  void _update() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    controller.addListener(_update);
    openInitialFile();
  }

  @override
  void dispose() {
    _magnifierAnimController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    textSearcher.value?.dispose();
    textSearcher.dispose();
    showLeftPane.dispose();
    outline.dispose();
    documentRef.dispose();
    controller.removeListener(_update);
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (mounted) setState(() {});
  }

  static bool determineWhetherMobileDeviceOrNot() {
    final data = MediaQueryData.fromView(
      WidgetsBinding.instance.platformDispatcher.views.single,
    );
    return data.size.shortestSide < 600;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.menu),
          onPressed: () {
            showLeftPane.value = !showLeftPane.value;
          },
        ),
        title: ValueListenableBuilder(
          valueListenable: documentRef,
          builder: (context, documentRef, child) {
            final isMobileDevice = determineWhetherMobileDeviceOrNot();
            final visualDensity = isMobileDevice ? VisualDensity.compact : null;
            return Row(
              children: [
                if (!isMobileDevice) ...[
                  Expanded(
                    child: Text(
                      _fileName(documentRef?.key.sourceName) ??
                          'No document loaded',
                    ),
                  ),
                  SizedBox(width: 10),
                  FilledButton(
                    onPressed: () => openFile(
                      useProgressiveLoading: _useProgressiveLoadingEnv,
                    ),
                    child: Text('Open File'),
                  ),
                  SizedBox(width: 20),
                  FilledButton(
                    onPressed: () => openUri(
                      useProgressiveLoading: _useProgressiveLoadingEnv,
                    ),
                    child: Text('Open URL'),
                  ),
                  Spacer(),
                ],
                IconButton(
                  visualDensity: visualDensity,
                  onPressed: documentRef == null
                      ? null
                      : () => _changeLayoutType(),
                  icon: Icon(Icons.pages),
                ),
                IconButton(
                  visualDensity: visualDensity,
                  icon: const Icon(Icons.circle, color: Colors.red),
                  onPressed: documentRef == null
                      ? null
                      : () => _addCurrentSelectionToMarkers(Colors.red),
                ),
                IconButton(
                  visualDensity: visualDensity,
                  icon: const Icon(Icons.circle, color: Colors.green),
                  onPressed: documentRef == null
                      ? null
                      : () => _addCurrentSelectionToMarkers(Colors.green),
                ),
                IconButton(
                  visualDensity: visualDensity,
                  icon: const Icon(Icons.circle, color: Colors.orangeAccent),
                  onPressed: documentRef == null
                      ? null
                      : () =>
                            _addCurrentSelectionToMarkers(Colors.orangeAccent),
                ),
                IconButton(
                  visualDensity: visualDensity,
                  icon: const Icon(Icons.zoom_in),
                  onPressed: documentRef == null
                      ? null
                      : () {
                          if (controller.isReady) controller.zoomUp();
                        },
                ),
                IconButton(
                  visualDensity: visualDensity,
                  icon: const Icon(Icons.zoom_out),
                  onPressed: documentRef == null
                      ? null
                      : () {
                          if (controller.isReady) controller.zoomDown();
                        },
                ),
                TextButton(
                  onPressed: documentRef == null
                      ? null
                      : () {
                          if (controller.isReady)
                            controller.goToPage(pageNumber: 1);
                        },
                  child: const Text('P1'),
                ),
                TextButton(
                  onPressed: documentRef == null
                      ? null
                      : () {
                          if (controller.isReady)
                            controller.goToPage(
                              pageNumber: min(99, controller.pageCount),
                            );
                        },
                  child: const Text('P99'),
                ),
                TextButton(
                  onPressed: documentRef == null
                      ? null
                      : () {
                          if (controller.isReady)
                            controller.goToPage(
                              pageNumber: min(500, controller.pageCount),
                            );
                        },
                  child: const Text('P500'),
                ),
                IconButton(
                  visualDensity: visualDensity,
                  icon: const Icon(Icons.first_page),
                  onPressed: documentRef == null
                      ? null
                      : () {
                          if (controller.isReady)
                            controller.goToPage(pageNumber: 1);
                        },
                ),
                IconButton(
                  visualDensity: visualDensity,
                  icon: const Icon(Icons.last_page),
                  onPressed: documentRef == null
                      ? null
                      : () {
                          if (controller.isReady) {
                            controller.goToPage(
                              pageNumber: controller.pageCount,
                            );
                          }
                        },
                ),
              ],
            );
          },
        ),
      ),
      body: Row(
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 300),
            child: ValueListenableBuilder(
              valueListenable: showLeftPane,
              builder: (context, isLeftPaneShown, child) {
                final isMobileDevice = determineWhetherMobileDeviceOrNot();
                return SizedBox(
                  width: isLeftPaneShown ? 300 : 0,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(1, 0, 4, 0),
                    child: DefaultTabController(
                      length: 4,
                      child: Column(
                        children: [
                          if (isMobileDevice)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8.0,
                              ),
                              child: Row(
                                children: [
                                  ValueListenableBuilder(
                                    valueListenable: documentRef,
                                    builder: (context, documentRef, child) =>
                                        Expanded(
                                          child: Text(
                                            _fileName(
                                                  documentRef?.key.sourceName,
                                                ) ??
                                                'No document loaded',
                                            softWrap: false,
                                          ),
                                        ),
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.file_open),
                                    onPressed: () {
                                      showLeftPane.value = false;
                                      openFile(
                                        useProgressiveLoading:
                                            _useProgressiveLoadingEnv,
                                      );
                                    },
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.http),
                                    onPressed: () {
                                      showLeftPane.value = false;
                                      openUri(
                                        useProgressiveLoading:
                                            _useProgressiveLoadingEnv,
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ClipRect(
                            // NOTE: without ClipRect, TabBar shown even if the width is 0
                            child: const TabBar(
                              tabs: [
                                Tab(icon: Icon(Icons.search), text: 'Search'),
                                Tab(icon: Icon(Icons.menu_book), text: 'TOC'),
                                Tab(icon: Icon(Icons.image), text: 'Pages'),
                                Tab(
                                  icon: Icon(Icons.bookmark),
                                  text: 'Markers',
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: TabBarView(
                              children: [
                                ValueListenableBuilder(
                                  valueListenable: textSearcher,
                                  builder: (context, textSearcher, child) {
                                    if (textSearcher == null) return SizedBox();
                                    return TextSearchView(
                                      textSearcher: textSearcher,
                                    );
                                  },
                                ),
                                ValueListenableBuilder(
                                  valueListenable: outline,
                                  builder: (context, outline, child) =>
                                      OutlineView(
                                        outline: outline,
                                        controller: controller,
                                      ),
                                ),
                                ValueListenableBuilder(
                                  valueListenable: documentRef,
                                  builder: (context, documentRef, child) =>
                                      ThumbnailsView(
                                        documentRef: documentRef,
                                        controller: controller,
                                      ),
                                ),
                                MarkersView(
                                  markers: _markers.values
                                      .expand((e) => e)
                                      .toList(),
                                  onTap: (marker) {
                                    final rect = controller
                                        .calcRectForRectInsidePage(
                                          pageNumber:
                                              marker.range.pageText.pageNumber,
                                          rect: marker.range.bounds,
                                        );
                                    controller.ensureVisible(rect);
                                  },
                                  onDeleteTap: (marker) {
                                    _markers[marker.range.pageNumber]!.remove(
                                      marker,
                                    );
                                    setState(() {});
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          Expanded(
            child: Stack(
              children: [
                ValueListenableBuilder(
                  valueListenable: documentRef,
                  builder: (context, docRef, child) {
                    if (docRef == null) {
                      return const Center(
                        child: Text(
                          'No document loaded',
                          style: TextStyle(fontSize: 20),
                        ),
                      );
                    }
                    return PdfViewer(
                      docRef,
                      // PdfViewer.asset(
                      //   'assets/hello.pdf',
                      // PdfViewer.file(
                      //   r"D:\pdfrx\example\assets\hello.pdf",
                      // PdfViewer.uri(
                      //   Uri.parse(
                      //       'https://opensource.adobe.com/dc-acrobat-sdk-docs/pdfstandards/PDF32000_2008.pdf'),
                      // Set password provider to show password dialog
                      //passwordProvider: () => passwordDialog(context),
                      controller: controller,
                      params: PdfViewerParams(
                        layoutPages: _layoutPages[_layoutTypeIndex],
                        scrollHorizontallyByMouseWheel: isHorizontalLayout,
                        pageAnchor: isHorizontalLayout
                            ? PdfPageAnchor.left
                            : PdfPageAnchor.top,
                        pageAnchorEnd: isHorizontalLayout
                            ? PdfPageAnchor.right
                            : PdfPageAnchor.bottom,
                        textSelectionParams: PdfTextSelectionParams(
                          onTextSelectionChange: (textSelection) async {
                            textSelections = await textSelection
                                .getSelectedTextRanges();
                          },
                          // magnifier: PdfViewerSelectionMagnifierParams(
                          //   shouldShowMagnifierForAnchor: (textAnchor, controller, params) => true,
                          //   getMagnifierRectForAnchor: (textAnchor, params, clampedPointerPosition) {
                          //     final c = textAnchor.page.charRects[textAnchor.index];
                          //     final baseUnit = switch (textAnchor.direction) {
                          //       PdfTextDirection.ltr || PdfTextDirection.rtl || PdfTextDirection.unknown => c.height,
                          //       PdfTextDirection.vrtl => c.width,
                          //     };

                          //     // Convert clamped pointer position from viewport to document coordinates
                          //     final pointerInDocument = controller.localToDocument(clampedPointerPosition);
                          //     return Rect.fromLTRB(
                          //       pointerInDocument.dx - baseUnit * 2.5,
                          //       textAnchor.rect.top - baseUnit * 0.5,
                          //       pointerInDocument.dx + baseUnit * 2.5,
                          //       textAnchor.rect.bottom + baseUnit * 0.5,
                          //     );
                          //   },
                          //   builder:
                          //       (
                          //         context,
                          //         textAnchor,
                          //         params,
                          //         magnifierContent,
                          //         magnifierContentSize,
                          //         pointerPosition,
                          //         magnifierPosition,
                          //       ) {
                          //         // calculate the scale to fit the magnifier content fit into 80x80 box
                          //         final contentScale =
                          //             80 / math.min(magnifierContentSize.width, magnifierContentSize.height);

                          //         // Calculate the actual magnifier widget size (with border radius padding)
                          //         final magnifierWidgetSize = Size(
                          //           magnifierContentSize.width * contentScale,
                          //           magnifierContentSize.height * contentScale,
                          //         );

                          //         // Start animation when magnifier first appears and capture initial pointer position
                          //         if (_magnifierAnimController.status == AnimationStatus.dismissed) {
                          //           _magnifierAnimController.forward();
                          //         }

                          //         final centeredStartOffset =
                          //             pointerPosition -
                          //             Offset(magnifierWidgetSize.width / 2, magnifierWidgetSize.height / 2);
                          //         final delta = centeredStartOffset - magnifierPosition;

                          //         return AnimatedBuilder(
                          //           animation: _magnifierAnimController,
                          //           builder: (context, child) {
                          //             final currentProgress = _magnifierAnimController.value;
                          //             return Transform.translate(
                          //               offset: delta * (1 - currentProgress),
                          //               child: Transform.scale(
                          //                 scale: currentProgress,
                          //                 alignment: Alignment.center,
                          //                 child: child!,
                          //               ),
                          //             );
                          //           },
                          //           child: Container(
                          //             decoration: BoxDecoration(
                          //               borderRadius: BorderRadius.circular(25),
                          //               boxShadow: [BoxShadow(color: Colors.black26, blurRadius: 8, spreadRadius: 2)],
                          //             ),
                          //             child: ClipRRect(
                          //               borderRadius: BorderRadius.circular(25),
                          //               child: SizedBox(
                          //                 width: magnifierContentSize.width * contentScale,
                          //                 height: magnifierContentSize.height * contentScale,
                          //                 child: magnifierContent,
                          //               ),
                          //             ),
                          //           ),
                          //         );
                          //       },
                          //   calcPosition:
                          //       (
                          //         widgetSize,
                          //         anchorLocalRect,
                          //         handleLocalRect,
                          //         textAnchor,
                          //         pointerPosition, {
                          //         margin = 10.0,
                          //         marginOnTop,
                          //         marginOnBottom,
                          //       }) {
                          //         if (widgetSize == null) return null;

                          //         final viewSize = controller.viewSize;

                          //         // Center magnifier horizontally on pointer for smooth tracking
                          //         var left = pointerPosition.dx - widgetSize.width / 2;

                          //         // Clamp to viewport bounds
                          //         if (left < margin) {
                          //           left = margin;
                          //         } else if (left + widgetSize.width + margin > viewSize.width) {
                          //           left = viewSize.width - widgetSize.width - margin;
                          //         }

                          //         var top = anchorLocalRect.top - widgetSize.height - (marginOnTop ?? margin);

                          //         // If too close to top, place below instead
                          //         if (top < margin) {
                          //           top = anchorLocalRect.bottom + (marginOnBottom ?? margin);
                          //         }

                          //         return Offset(left, top);
                          //       },
                          //   shouldShowMagnifier: () =>
                          //       _isDraggingHandle ||
                          //       _magnifierAnimController.status == AnimationStatus.reverse ||
                          //       _magnifierAnimController.status == AnimationStatus.forward,
                          //   animationDuration: Duration.zero,
                          // ),
                          onSelectionHandlePanStart: (anchor) {
                            setState(() {
                              _isDraggingHandle = true;
                            });
                          },

                          onSelectionHandlePanEnd: (anchor) {
                            // Animate out, then reset for next drag
                            if (mounted) {
                              setState(() {
                                _isDraggingHandle = false;
                              });
                            }
                            _magnifierAnimController.reverse().then((_) {
                              _magnifierAnimController.reset();
                            });
                          },
                        ),
                        keyHandlerParams: PdfViewerKeyHandlerParams(
                          autofocus: true,
                        ),
                        maxScale: 8,
                        //scrollPhysics: PdfViewerParams.getScrollPhysics(context),
                        //pageTransition: PageTransition.discrete,
                        customizeContextMenuItems: (params, items) {
                          // Example: add custom menu item to search selected text on web
                          items.add(
                            ContextMenuButtonItem(
                              type: ContextMenuButtonType.searchWeb,
                              onPressed: () async {
                                final text = await controller
                                    .textSelectionDelegate
                                    .getSelectedText();
                                if (text.isNotEmpty) {
                                  final shortened = text.length > 100
                                      ? text.substring(0, 100)
                                      : text;
                                  await launchUrl(
                                    Uri.parse(
                                      'https://www.google.com/search?q=${Uri.encodeComponent(shortened)}',
                                    ),
                                  );
                                }
                              },
                            ),
                          );
                        },
                        //pageTransition: PageTransition.discrete,
                        viewerOverlayBuilder: (context, size, handleLinkTap) => [
                          //
                          // Example use of GestureDetector to handle custom gestures
                          //
                          // GestureDetector(
                          //   behavior: HitTestBehavior.translucent,
                          //   // If you use GestureDetector on viewerOverlayBuilder, it breaks link-tap handling
                          //   // and you should manually handle it using onTapUp callback
                          //   onTapUp: (details) {
                          //     handleLinkTap(details.localPosition);
                          //   },
                          //   onDoubleTap: () {
                          //     controller.zoomUp(loop: true);
                          //   },
                          //   // Make the GestureDetector covers all the viewer widget's area
                          //   // but also make the event go through to the viewer.
                          //   child: IgnorePointer(
                          //     child:
                          //         SizedBox(width: size.width, height: size.height),
                          //   ),
                          // ),
                          //
                          // Scroll-thumbs example
                          //
                          // Show vertical scroll thumb on the right; it has page number on it
                          PdfViewerScrollThumb(
                            controller: controller,
                            orientation: ScrollbarOrientation.right,
                            thumbSize: const Size(40, 25),
                            thumbBuilder:
                                (
                                  context,
                                  thumbSize,
                                  showRange,
                                  pageRange,
                                  controller,
                                ) => Container(
                                  color: Colors.black,
                                  child: isHorizontalLayout
                                      ? null
                                      : Center(
                                          child: Text(
                                            pageRange?.label ?? '',
                                            style: const TextStyle(
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                ),
                          ),
                          // Just a simple horizontal scroll thumb on the bottom
                          PdfViewerScrollThumb(
                            controller: controller,
                            orientation: ScrollbarOrientation.bottom,
                            thumbSize: const Size(40, 25),
                            thumbBuilder:
                                (
                                  context,
                                  thumbSize,
                                  showRange,
                                  pageRange,
                                  controller,
                                ) => Container(
                                  color: Colors.black,
                                  child: !isHorizontalLayout
                                      ? null
                                      : Center(
                                          child: Text(
                                            pageRange?.label ?? '',
                                            style: const TextStyle(
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                ),
                          ),
                        ],
                        //
                        // Loading progress indicator example
                        //
                        loadingBannerBuilder:
                            (context, bytesDownloaded, totalBytes) => Center(
                              child: CircularProgressIndicator(
                                value: totalBytes != null
                                    ? bytesDownloaded / totalBytes
                                    : null,
                                backgroundColor: Colors.grey,
                              ),
                            ),
                        //
                        // Link handling example
                        //
                        linkHandlerParams: PdfLinkHandlerParams(
                          onLinkTap: (link) {
                            if (link.url != null) {
                              navigateToUrl(link.url!);
                            } else if (link.dest != null) {
                              controller.goToDest(link.dest);
                            }
                          },
                        ),
                        pagePaintCallbacks: [
                          if (textSearcher.value != null)
                            textSearcher.value!.pageTextMatchPaintCallback,
                          _paintMarkers,
                        ],
                        onDocumentChanged: (document) async {
                          if (document == null) {
                            textSearcher.value?.dispose();
                            textSearcher.value = null;
                            outline.value = null;
                            textSelections = null;
                            _markers.clear();
                          }
                        },
                        onViewerReady: (document, controller) async {
                          outline.value = await document.loadOutline();
                          textSearcher.value = PdfTextSearcher(controller)
                            ..addListener(_update);
                          controller.requestFocus();
                          unawaited(_runAutoJumpSequence(controller));
                          controller.document.events.listen((event) {
                            if (event is PdfDocumentMissingFontsEvent) {
                              Future.microtask(() async {
                                // NOTE: This is just an example of downloading missing fonts from Google Fonts.
                                // In real-world use cases, you might want to have a more sophisticated
                                // mechanism to manage the fonts.
                                debugPrint(
                                  'Missing fonts: ${event.missingFonts.map((f) => f.toString()).join(', ')}',
                                );
                                int count = 0;
                                for (final font in event.missingFonts) {
                                  final gf = getGoogleFontsUriFromFontQuery(
                                    font,
                                  );
                                  if (gf != null) {
                                    debugPrint(
                                      'Downloading font "${gf.faceName}" from ${gf.uri}...',
                                    );
                                    final downloaded = (await http.get(
                                      gf.uri,
                                    )).bodyBytes;
                                    debugPrint(
                                      '  Downloaded ${downloaded.length} bytes',
                                    );
                                    await PdfrxEntryFunctions.instance
                                        .addFontData(
                                          face: font.face,
                                          data: downloaded,
                                        );
                                    count++;
                                  }
                                }
                                if (count > 0) {
                                  await PdfrxEntryFunctions.instance
                                      .reloadFonts();
                                  await controller.documentRef
                                      .resolveListenable()
                                      .load(forceReload: true);
                                }
                              });
                            }
                          });
                        },
                      ),
                    );
                  },
                ),
                Positioned(
                  top: 12,
                  right: 12,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.72),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      child: Text(
                        _viewerStatusText(),
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _paintMarkers(Canvas canvas, Rect pageRect, PdfPage page) {
    final markers = _markers[page.pageNumber];
    if (markers == null) {
      return;
    }
    for (final marker in markers) {
      final paint = Paint()
        ..color = marker.color.withAlpha(100)
        ..style = PaintingStyle.fill;

      canvas.drawRect(
        marker.range.bounds.toRectInDocument(page: page, pageRect: pageRect),
        paint,
      );
    }
  }

  int _layoutTypeIndex = 0;

  /// Change the layout logic; see [_layoutPages] for the logics
  void _changeLayoutType() {
    setState(() {
      _layoutTypeIndex = (_layoutTypeIndex + 1) % _layoutPages.length;
    });
  }

  bool get isHorizontalLayout => _layoutTypeIndex == 1 || _layoutTypeIndex == 3;

  /// Page reading order; true to L-to-R that is commonly used by books like manga or such
  var isRightToLeftReadingOrder = false;

  late final List<PdfPageLayoutFunction?> _layoutPages = [
    null,
    // Horizontal layout (using built-in layout class)
    (pages, params, helper) => SequentialPagesLayout.fromPages(
      pages,
      params,
      helper: helper,
      scrollDirection: Axis.horizontal,
    ),

    // Facing pages layout (using built-in layout class)
    (pages, params, helper) => FacingPagesLayout.fromPages(
      pages,
      params,
      helper: helper,
      firstPageIsCoverPage: true,
      isRightToLeftReadingOrder: isRightToLeftReadingOrder,
    ),

    // Custom layout example - horizontal strip layout
    (pages, params, helper) {
      final height =
          pages.fold(0.0, (prev, page) => max(prev, page.height)) +
          params.margin * 2;
      final pageLayouts = <Rect>[];
      double x = params.margin;
      for (var page in pages) {
        pageLayouts.add(
          Rect.fromLTWH(x, (height - page.height) / 2, page.width, page.height),
        );
        x += page.width + params.margin;
      }
      return PdfPageLayout(
        pageLayouts: pageLayouts,
        documentSize: Size(x, height),
      );
    },
  ];

  void _addCurrentSelectionToMarkers(Color color) {
    if (controller.isReady && textSelections != null) {
      for (final selectedText in textSelections!) {
        _markers
            .putIfAbsent(selectedText.pageNumber, () => [])
            .add(Marker(color, selectedText));
      }
      setState(() {});
    }
  }

  Future<void> navigateToUrl(Uri url) async {
    if (await shouldOpenUrl(context, url)) {
      await launchUrl(url);
    }
  }

  Future<bool> shouldOpenUrl(BuildContext context, Uri url) async {
    final result = await showDialog<bool?>(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return AlertDialog(
          title: const Text('Navigate to URL?'),
          content: SelectionArea(
            child: Text.rich(
              TextSpan(
                children: [
                  const TextSpan(
                    text:
                        'Do you want to navigate to the following location?\n',
                  ),
                  TextSpan(
                    text: url.toString(),
                    style: const TextStyle(color: Colors.blue),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Go'),
            ),
          ],
        );
      },
    );
    return result ?? false;
  }

  Future<void> openInitialFile({
    bool useProgressiveLoading = _useProgressiveLoadingEnv,
  }) async {
    final fileOrUri =
        widget.fileOrUri ?? (_pdfUrlEnv.isNotEmpty ? _pdfUrlEnv : null);
    if (fileOrUri != null) {
      if (fileOrUri.startsWith('https://') || fileOrUri.startsWith('http://')) {
        documentRef.value = _buildUriDocumentRef(
          uri: Uri.parse(fileOrUri),
          useProgressiveLoading: useProgressiveLoading,
        );
        return;
      }

      documentRef.value = PdfDocumentRefFile(
        fileOrUri,
        passwordProvider: () => passwordDialog(context),
        useProgressiveLoading: useProgressiveLoading,
      );
      return;
    }

    documentRef.value = PdfDocumentRefAsset(
      'assets/hello.pdf',
      useProgressiveLoading: useProgressiveLoading,
    );
  }

  Future<void> openFile({
    bool useProgressiveLoading = _useProgressiveLoadingEnv,
  }) async {
    final file = await fs.openFile(
      acceptedTypeGroups: [
        fs.XTypeGroup(
          label: 'PDF files',
          extensions: <String>['pdf'],
          uniformTypeIdentifiers: ['com.adobe.pdf'],
        ),
      ],
    );
    if (file == null) return;
    if (kIsWeb) {
      final bytes = await file.readAsBytes();
      documentRef.value = PdfDocumentRefData(
        bytes,
        sourceName: file.name,
        passwordProvider: () => passwordDialog(context),
        useProgressiveLoading: useProgressiveLoading,
      );
    } else {
      documentRef.value = PdfDocumentRefFile(
        file.path,
        passwordProvider: () => passwordDialog(context),
        useProgressiveLoading: useProgressiveLoading,
      );
    }
  }

  Future<void> openUri({
    bool useProgressiveLoading = _useProgressiveLoadingEnv,
  }) async {
    final result = await showDialog<String?>(
      context: context,
      builder: (context) {
        final controller = TextEditingController();
        controller.text = _pdfUrlEnv.isNotEmpty
            ? _pdfUrlEnv
            : 'https://opensource.adobe.com/dc-acrobat-sdk-docs/pdfstandards/PDF32000_2008.pdf';
        return AlertDialog(
          title: const Text('Open URL'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (kIsWeb)
                const Text(
                  'Note: The URL must be CORS-enabled.',
                  style: TextStyle(color: Colors.red),
                ),
              TextField(
                controller: controller,
                decoration: const InputDecoration(hintText: 'URL'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(controller.text),
              child: const Text('Open'),
            ),
          ],
        );
      },
    );
    if (result == null) return;
    final uri = Uri.parse(result);
    documentRef.value = _buildUriDocumentRef(
      uri: uri,
      useProgressiveLoading: useProgressiveLoading,
    );
  }

  PdfDocumentRefUri _buildUriDocumentRef({
    required Uri uri,
    required bool useProgressiveLoading,
  }) {
    if (_preferPageAvailabilityEnv) {
      debugPrint(
        'PREFER_PAGE_AVAILABILITY=true requested, but this branch does not expose '
        'native page-availability loading yet. Falling back to preferRangeAccess=$_preferRangeAccessEnv.',
      );
    }
    return PdfDocumentRefUri(
      uri,
      passwordProvider: () => passwordDialog(context),
      useProgressiveLoading: useProgressiveLoading,
      preferRangeAccess: _preferRangeAccessEnv,
    );
  }

  String _viewerStatusText() {
    if (!controller.isReady) {
      return 'ready=false page=- zoom=-\n'
          'range=$_preferRangeAccessEnv avail=$_preferPageAvailabilityEnv prog=$_useProgressiveLoadingEnv';
    }
    final currentPage = controller.pageNumber;
    final pageCount = controller.pageCount;
    final zoom = controller.currentZoom.toStringAsFixed(2);
    return 'ready=true page=$currentPage/$pageCount zoom=${zoom}x\n'
        'range=$_preferRangeAccessEnv avail=$_preferPageAvailabilityEnv prog=$_useProgressiveLoadingEnv';
  }

  Future<void> _runAutoJumpSequence(
    PdfViewerController viewerController,
  ) async {
    if (_autoJumpExecuted ||
        _autoJumpPages.isEmpty ||
        !viewerController.isReady) {
      return;
    }
    _autoJumpExecuted = true;
    debugPrint('AUTO_JUMP_PAGES active: ${_autoJumpPages.join(",")}');

    await Future.delayed(const Duration(milliseconds: 800));
    for (final requestedPage in _autoJumpPages) {
      final targetPage = requestedPage < 1
          ? 1
          : (requestedPage > viewerController.pageCount
                ? viewerController.pageCount
                : requestedPage);
      debugPrint('AUTO_JUMP goToPage($targetPage) requested=$requestedPage');
      await viewerController.goToPage(pageNumber: targetPage);
      await Future.delayed(const Duration(seconds: 2));
    }
  }

  static List<int> _parseAutoJumpPages(String raw) {
    if (raw.trim().isEmpty) return const [];
    final pages = <int>[];
    for (final token in raw.split(',')) {
      final parsed = int.tryParse(token.trim());
      if (parsed != null && parsed > 0) {
        pages.add(parsed);
      }
    }
    return pages;
  }

  static String? _fileName(String? path) {
    if (path == null) return null;
    final parts = path.split(RegExp(r'[\\/]'));
    return parts.isEmpty ? path : parts.last;
  }
}
