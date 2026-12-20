import 'dart:async';
import 'dart:math' as math;

import 'package:dartchess/dartchess.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lichess_mobile/src/model/common/id.dart';
import 'package:lichess_mobile/src/model/game/game_controller.dart';

const _kUciMethodChannel = MethodChannel('mobile.lichess.org/live_uci');
const _kUciEventChannel = EventChannel('mobile.lichess.org/live_uci/events');
const _kDepthOptions = <int>[3, 5, 12, 20, 28];

class _UciEngineItem {
  const _UciEngineItem({
    required this.id,
    required this.name,
    required this.rating,
  });

  final String id;
  final String name;
  final String rating;

  String get label => '$name ($rating)';
}

class _UciAnalysisState {
  const _UciAnalysisState({
    this.scoreText = '0.00',
    this.evalWhiteCp = 0,
    this.depth = 0,
    this.targetDepth = 12,
    this.bestMove,
    this.ponderMove,
    this.pv = '',
    this.nps = 0,
    this.isFinal = false,
  });

  final String scoreText;
  final int evalWhiteCp;
  final int depth;
  final int targetDepth;
  final String? bestMove;
  final String? ponderMove;
  final String pv;
  final int nps;
  final bool isFinal;
}

/// Live UCI Engine Trainer overlay attached directly inside [GameBody].
///
/// Reads the exact board [Rect] via [boardKey] and tracks [GameState.currentPosition.fen]
/// automatically on every move without altering [GameLayout] or [GameController].
class LiveUciTrainerOverlay extends ConsumerStatefulWidget {
  const LiveUciTrainerOverlay({
    super.key,
    required this.gameId,
    required this.boardKey,
    required this.orientation,
  });

  final GameFullId gameId;
  final GlobalKey boardKey;
  final Side orientation;

  @override
  ConsumerState<LiveUciTrainerOverlay> createState() => _LiveUciTrainerOverlayState();
}

class _LiveUciTrainerOverlayState extends ConsumerState<LiveUciTrainerOverlay> {
  final GlobalKey _overlayKey = GlobalKey();
  StreamSubscription<dynamic>? _eventSub;

  List<_UciEngineItem> _engines = const [];
  String? _selectedEngineId;
  int _selectedDepth = 12;

  bool _enabled = false;
  bool _collapsed = true;
  bool _showTextPanel = true;
  bool _showArrows = true;

  String _statusText = 'Nonaktif (ketuk ON untuk mulai)';
  _UciAnalysisState _analysis = const _UciAnalysisState();
  String? _lastAnalyzedFen;

  Offset _panelPos = const Offset(10, 76);
  Rect? _boardRect;

  @override
  void initState() {
    super.initState();
    _initChannel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshBoardRect();
    });
  }

  Future<void> _initChannel() async {
    _eventSub = _kUciEventChannel.receiveBroadcastStream().listen(
      (dynamic raw) {
        if (!mounted || raw is! Map) return;
        final type = raw['type']?.toString();
        if (type == 'status') {
          setState(() {
            _statusText = raw['message']?.toString() ?? _statusText;
          });
        } else if (type == 'info' || type == 'bestmove') {
          final depth = (raw['depth'] as num?)?.toInt() ?? _analysis.depth;
          final targetDepth = (raw['targetDepth'] as num?)?.toInt() ?? _selectedDepth;
          final scoreText = raw['scoreText']?.toString() ?? _analysis.scoreText;
          final evalWhiteCp = (raw['evalWhiteCp'] as num?)?.toInt() ?? _analysis.evalWhiteCp;
          final bestMove = raw['bestMove']?.toString();
          final ponderMove = raw['ponderMove']?.toString();
          final pv = raw['pv']?.toString() ?? '';
          final nps = (raw['nps'] as num?)?.toInt() ?? 0;
          final isFinal = raw['isFinal'] == true;
          setState(() {
            _analysis = _UciAnalysisState(
              scoreText: scoreText,
              evalWhiteCp: evalWhiteCp,
              depth: depth,
              targetDepth: targetDepth,
              bestMove: bestMove,
              ponderMove: ponderMove,
              pv: pv,
              nps: nps,
              isFinal: isFinal,
            );
            if (isFinal) {
              _statusText = '${raw['engine'] ?? 'UCI'} selesai (d$depth)';
            }
          });
        }
      },
      onError: (_) {},
    );

    try {
      final rawList = await _kUciMethodChannel.invokeMethod<List<dynamic>>('listEngines');
      if (!mounted) return;
      final parsed = <_UciEngineItem>[];
      if (rawList != null) {
        for (final item in rawList) {
          if (item is Map) {
            parsed.add(
              _UciEngineItem(
                id: item['id']?.toString() ?? '',
                name: item['name']?.toString() ?? 'UCI',
                rating: item['rating']?.toString() ?? 'UCI',
              ),
            );
          }
        }
      }
      setState(() {
        _engines = parsed;
        if (parsed.isNotEmpty) {
          _selectedEngineId = parsed.first.id;
          _statusText = 'Siap • ${parsed.length} engine (2000–2200 Elo)';
        } else {
          _statusText = 'Engine UCI belum ditemukan di APK';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusText = 'Channel UCI tidak tersedia';
      });
    }
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    _kUciMethodChannel.invokeMethod<void>('stopSearch').catchError((_) {});
    super.dispose();
  }

  void _refreshBoardRect() {
    if (!mounted) return;
    final boardObj = widget.boardKey.currentContext?.findRenderObject();
    final overlayObj = _overlayKey.currentContext?.findRenderObject();
    if (boardObj is! RenderBox || overlayObj is! RenderBox) return;
    if (!boardObj.hasSize || !overlayObj.hasSize || !boardObj.attached || !overlayObj.attached) {
      return;
    }
    final boardGlobal = boardObj.localToGlobal(Offset.zero);
    final localTopLeft = overlayObj.globalToLocal(boardGlobal);
    final nextRect = localTopLeft & boardObj.size;
    if (nextRect.width >= 60 && nextRect.height >= 60 && nextRect != _boardRect) {
      setState(() {
        _boardRect = nextRect;
      });
    }
  }

  Future<void> _setEnabled(bool nextEnabled) async {
    setState(() {
      _enabled = nextEnabled;
      if (!nextEnabled) {
        _analysis = const _UciAnalysisState();
        _statusText = 'Analisa dihentikan';
      }
    });
    if (!nextEnabled) {
      await _kUciMethodChannel.invokeMethod<void>('stopSearch').catchError((_) {});
      return;
    }
    if (_engines.isEmpty) {
      setState(() {
        _statusText = 'Engine tidak ditemukan di perangkat';
      });
      return;
    }
    final engineId = _selectedEngineId ?? _engines.first.id;
    await _kUciMethodChannel.invokeMethod<bool>('startEngine', {'engineId': engineId});
    _triggerAnalyzeCurrentFen(force: true);
  }

  Future<void> _selectEngine(String engineId) async {
    if (_selectedEngineId == engineId) return;
    setState(() {
      _selectedEngineId = engineId;
      _analysis = const _UciAnalysisState();
    });
    if (_enabled) {
      await _kUciMethodChannel.invokeMethod<bool>('startEngine', {'engineId': engineId});
      _triggerAnalyzeCurrentFen(force: true);
    }
  }

  void _selectDepth(int depth) {
    if (_selectedDepth == depth) return;
    setState(() {
      _selectedDepth = depth;
    });
    if (_enabled) {
      _triggerAnalyzeCurrentFen(force: true);
    }
  }

  void _triggerAnalyzeCurrentFen({bool force = false, String? explicitFen}) {
    if (!_enabled) return;
    final fen = explicitFen ??
        ref.read(gameControllerProvider(widget.gameId)).value?.currentPosition.fen;
    if (fen == null || fen.isEmpty) return;
    if (!force && fen == _lastAnalyzedFen) return;
    _lastAnalyzedFen = fen;
    _refreshBoardRect();
    _kUciMethodChannel
        .invokeMethod<bool>('analyze', {'fen': fen, 'depth': _selectedDepth})
        .catchError((_) => false);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String?>(
      gameControllerProvider(widget.gameId).select((s) => s.value?.currentPosition.fen),
      (prev, next) {
        if (next != null && next != prev && _enabled) {
          _triggerAnalyzeCurrentFen(force: true, explicitFen: next);
        }
      },
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshBoardRect();
    });

    final screenSize = MediaQuery.sizeOf(context);
    final panelWidth = _collapsed ? 52.0 : 292.0;
    final double clampedX = _panelPos.dx
        .clamp(6.0, math.max(6.0, screenSize.width - panelWidth - 6.0))
        .toDouble();
    final double clampedY = _panelPos.dy
        .clamp(36.0, math.max(36.0, screenSize.height - 120.0))
        .toDouble();

    return DefaultTextStyle(
      style: const TextStyle(
        decoration: TextDecoration.none,
        color: Color(0xFFE6EDF3),
        fontSize: 12,
        fontWeight: FontWeight.w500,
      ),
      child: Stack(
        key: _overlayKey,
        children: [
          if (_enabled && _showArrows && _boardRect != null && _analysis.bestMove != null)
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _LiveUciArrowPainter(
                    boardRect: _boardRect!,
                    whiteAtBottom: widget.orientation == Side.white,
                    bestMoveUci: _analysis.bestMove,
                    ponderMoveUci: _analysis.ponderMove,
                  ),
                ),
              ),
            ),
          Positioned(
            left: clampedX,
            top: clampedY,
            child: _collapsed ? _buildBubble(screenSize) : _buildExpandedPanel(screenSize),
          ),
        ],
      ),
    );
  }

  Widget _buildBubble(Size screenSize) {
    return GestureDetector(
      onPanUpdate: (d) {
        setState(() {
          _panelPos = Offset(
            (_panelPos.dx + d.delta.dx)
                .clamp(6.0, math.max(6.0, screenSize.width - 58.0))
                .toDouble(),
            (_panelPos.dy + d.delta.dy)
                .clamp(36.0, math.max(36.0, screenSize.height - 96.0))
                .toDouble(),
          );
        });
      },
      onTap: () {
        setState(() {
          _collapsed = false;
        });
      },
      child: Container(
        width: 48,
        height: 48,
        decoration: BoxDecoration(
          color: _enabled ? const Color(0xE810B981) : const Color(0xE0161B22),
          shape: BoxShape.circle,
          border: Border.all(
            color: _enabled ? const Color(0xFFFFFFFF) : const Color(0xFF38BDF8),
            width: 1.8,
          ),
          boxShadow: const [
            BoxShadow(
              color: Color(0x66000000),
              blurRadius: 8,
              offset: Offset(0, 3),
            ),
          ],
        ),
        alignment: Alignment.center,
        child: const Text(
          '\u265E',
          style: TextStyle(fontSize: 22, color: Color(0xFFFFFFFF), height: 1.0),
        ),
      ),
    );
  }

  Widget _buildExpandedPanel(Size screenSize) {
    final int clampedCp = _analysis.evalWhiteCp.clamp(-800, 800).toInt();
    final double whiteRatio = ((clampedCp + 800) / 1600.0).clamp(0.05, 0.95).toDouble();
    final scoreColor = _analysis.evalWhiteCp >= 80
        ? const Color(0xFF10B981)
        : _analysis.evalWhiteCp <= -80
            ? const Color(0xFFF87171)
            : const Color(0xFFE5E7EB);
    final npsLabel = _analysis.nps >= 1000
        ? '${(_analysis.nps / 1000).round()}k'
        : '${_analysis.nps}';

    return Container(
      width: 292,
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: const Color(0xEB161B22),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: const Color(0xFF30363D), width: 1.1),
        boxShadow: const [
          BoxShadow(
            color: Color(0x88000000),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Drag handle & header
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (d) {
              setState(() {
                _panelPos = Offset(
                  (_panelPos.dx + d.delta.dx)
                      .clamp(6.0, math.max(6.0, screenSize.width - 298.0))
                      .toDouble(),
                  (_panelPos.dy + d.delta.dy)
                      .clamp(36.0, math.max(36.0, screenSize.height - 140.0))
                      .toDouble(),
                );
              });
            },
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    '\u265E Live UCI (2000–2200)',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFFFFFFF),
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                _pillBtn(
                  label: _enabled ? 'ON' : 'OFF',
                  bg: _enabled ? const Color(0xFF10B981) : const Color(0xFF484F58),
                  onTap: () => _setEnabled(!_enabled),
                  horizontalPad: 9,
                ),
                const SizedBox(width: 5),
                _pillBtn(
                  label: '—',
                  bg: const Color(0xFF30363D),
                  onTap: () => setState(() => _collapsed = true),
                  horizontalPad: 8,
                ),
              ],
            ),
          ),
          const SizedBox(height: 3),
          Text(
            _statusText,
            style: const TextStyle(fontSize: 10, color: Color(0xFF8B949E)),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 6),

          // Display toggles (Text & Arrow can be turned off individually)
          Row(
            children: [
              Expanded(
                child: _pillBtn(
                  label: _showTextPanel ? 'Teks: ON' : 'Teks: OFF',
                  bg: _showTextPanel ? const Color(0xFF059669) : const Color(0xFF21262D),
                  onTap: () => setState(() => _showTextPanel = !_showTextPanel),
                ),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: _pillBtn(
                  label: _showArrows ? 'Panah: ON' : 'Panah: OFF',
                  bg: _showArrows ? const Color(0xFF0284C7) : const Color(0xFF21262D),
                  onTap: () => setState(() => _showArrows = !_showArrows),
                ),
              ),
            ],
          ),

          // Live text analysis card
          if (_showTextPanel) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.all(7),
              decoration: BoxDecoration(
                color: const Color(0xFF0D1117),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF21262D)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: SizedBox(
                      height: 6,
                      child: Row(
                        children: [
                          Expanded(
                            flex: (whiteRatio * 1000).round(),
                            child: const ColoredBox(color: Color(0xFFF3F4F6)),
                          ),
                          Expanded(
                            flex: ((1.0 - whiteRatio) * 1000).round(),
                            child: const ColoredBox(color: Color(0xFF374151)),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      Text(
                        _analysis.scoreText,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: scoreColor,
                          fontFamily: 'monospace',
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _analysis.bestMove ?? '—',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFFFFFFF),
                          ),
                        ),
                      ),
                      Text(
                        _analysis.isFinal
                            ? 'd${_analysis.depth} \u2713'
                            : 'd${_analysis.depth}/$_selectedDepth • $npsLabel',
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: Color(0xFF38BDF8),
                          fontFamily: 'monospace',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    _analysis.pv.isEmpty ? 'PV: —' : 'PV: ${_analysis.pv}',
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: Color(0xFFC9D1D9),
                      fontFamily: 'monospace',
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],

          // Engine selector (2000-2200 Elo)
          if (_engines.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                for (int i = 0; i < _engines.length; i++) ...[
                  if (i > 0) const SizedBox(width: 5),
                  Expanded(
                    child: _pillBtn(
                      label: _engines[i].label,
                      bg: _selectedEngineId == _engines[i].id
                          ? const Color(0xFF1F6FEB)
                          : const Color(0xFF21262D),
                      borderColor: _selectedEngineId == _engines[i].id
                          ? const Color(0xFF58A6FF)
                          : const Color(0xFF30363D),
                      onTap: () => _selectEngine(_engines[i].id),
                    ),
                  ),
                ],
              ],
            ),
          ],

          // Depth selector: 3, 5, 12, 20, 28
          const SizedBox(height: 6),
          Row(
            children: [
              const Text(
                'Depth:',
                style: TextStyle(fontSize: 10.5, color: Color(0xFF8B949E)),
              ),
              const SizedBox(width: 5),
              for (int i = 0; i < _kDepthOptions.length; i++) ...[
                if (i > 0) const SizedBox(width: 4),
                Expanded(
                  child: _pillBtn(
                    label: '${_kDepthOptions[i]}',
                    bg: _selectedDepth == _kDepthOptions[i]
                        ? const Color(0xFF10B981)
                        : const Color(0xFF21262D),
                    borderColor: _selectedDepth == _kDepthOptions[i]
                        ? const Color(0xFFFFFFFF)
                        : const Color(0xFF30363D),
                    onTap: () => _selectDepth(_kDepthOptions[i]),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _pillBtn({
    required String label,
    required Color bg,
    required VoidCallback onTap,
    Color borderColor = const Color(0xFF30363D),
    double horizontalPad = 5,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: horizontalPad, vertical: 5),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: borderColor, width: 0.9),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: const TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            color: Color(0xFFFFFFFF),
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }
}

class _LiveUciArrowPainter extends CustomPainter {
  const _LiveUciArrowPainter({
    required this.boardRect,
    required this.whiteAtBottom,
    required this.bestMoveUci,
    required this.ponderMoveUci,
  });

  final Rect boardRect;
  final bool whiteAtBottom;
  final String? bestMoveUci;
  final String? ponderMoveUci;

  @override
  void paint(Canvas canvas, Size size) {
    if (ponderMoveUci != null) {
      _drawArrow(canvas, ponderMoveUci!, isPrimary: false);
    }
    if (bestMoveUci != null) {
      _drawArrow(canvas, bestMoveUci!, isPrimary: true);
    }
  }

  void _drawArrow(Canvas canvas, String uci, {required bool isPrimary}) {
    if (uci.length < 4) return;
    final fromSq = _parseSquare(uci.substring(0, 2));
    final toSq = _parseSquare(uci.substring(2, 4));
    if (fromSq == null || toSq == null || fromSq == toSq) return;

    final p1 = _squareCenter(fromSq);
    final p2 = _squareCenter(toSq);
    final sqSize = math.min(boardRect.width, boardRect.height) / 8.0;

    final dx = p2.dx - p1.dx;
    final dy = p2.dy - p1.dy;
    final dist = math.sqrt(dx * dx + dy * dy);
    if (dist < 4.0) return;

    final angle = math.atan2(dy, dx);
    final cosA = math.cos(angle);
    final sinA = math.sin(angle);
    final perpX = -sinA;
    final perpY = cosA;

    final headLen = sqSize * (isPrimary ? 0.44 : 0.34);
    final headHalfW = sqSize * (isPrimary ? 0.28 : 0.20);
    final shaftHalfW = sqSize * (isPrimary ? 0.11 : 0.07);

    final startOffset = sqSize * 0.14;
    final endOffset = sqSize * 0.06;

    final sx = p1.dx + cosA * startOffset;
    final sy = p1.dy + sinA * startOffset;
    final ex = p2.dx - cosA * endOffset;
    final ey = p2.dy - sinA * endOffset;
    final bx = ex - cosA * headLen;
    final by = ey - sinA * headLen;

    final path = Path()
      ..moveTo(sx + perpX * shaftHalfW, sy + perpY * shaftHalfW)
      ..lineTo(bx + perpX * shaftHalfW, by + perpY * shaftHalfW)
      ..lineTo(bx + perpX * headHalfW, by + perpY * headHalfW)
      ..lineTo(ex, ey)
      ..lineTo(bx - perpX * headHalfW, by - perpY * headHalfW)
      ..lineTo(bx - perpX * shaftHalfW, by - perpY * shaftHalfW)
      ..lineTo(sx - perpX * shaftHalfW, sy - perpY * shaftHalfW)
      ..close();

    final fillPaint = Paint()
      ..color = isPrimary ? const Color(0xD210B981) : const Color(0x9638BDF8)
      ..style = PaintingStyle.fill;
    canvas.drawPath(path, fillPaint);

    if (isPrimary) {
      final borderPaint = Paint()
        ..color = const Color(0xE6064E3B)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0;
      canvas.drawPath(path, borderPaint);
    }
  }

  int? _parseSquare(String alg) {
    if (alg.length < 2) return null;
    final c = alg.codeUnitAt(0) - 97; // 'a'
    final r = 56 - alg.codeUnitAt(1); // '8'
    if (r < 0 || r > 7 || c < 0 || c > 7) return null;
    return r * 8 + c;
  }

  Offset _squareCenter(int sq) {
    final bRow = sq ~/ 8;
    final bCol = sq % 8;
    final visRow = whiteAtBottom ? bRow : (7 - bRow);
    final visCol = whiteAtBottom ? bCol : (7 - bCol);
    final sqW = boardRect.width / 8.0;
    final sqH = boardRect.height / 8.0;
    return Offset(
      boardRect.left + (visCol + 0.5) * sqW,
      boardRect.top + (visRow + 0.5) * sqH,
    );
  }

  @override
  bool shouldRepaint(covariant _LiveUciArrowPainter oldDelegate) {
    return oldDelegate.boardRect != boardRect ||
        oldDelegate.whiteAtBottom != whiteAtBottom ||
        oldDelegate.bestMoveUci != bestMoveUci ||
        oldDelegate.ponderMoveUci != ponderMoveUci;
  }
}
