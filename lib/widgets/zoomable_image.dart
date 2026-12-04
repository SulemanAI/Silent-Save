import 'package:flutter/material.dart';

/// Displays [child] inside a full-bleed viewport supporting both 2-finger
/// pinch-to-zoom / pan and animated double-tap zoom.
class ZoomableImage extends StatefulWidget {
  final Widget child;
  final double minScale;
  final double maxScale;
  final double doubleTapScale;
  final TransformationController? controller;
  final ValueChanged<bool>? onInteractionLockChanged;
  final VoidCallback? onSingleTap;

  const ZoomableImage({
    super.key,
    required this.child,
    this.minScale = 1.0,
    this.maxScale = 5.0,
    this.doubleTapScale = 2.5,
    this.controller,
    this.onInteractionLockChanged,
    this.onSingleTap,
  });

  @override
  State<ZoomableImage> createState() => _ZoomableImageState();
}

class _ZoomableImageState extends State<ZoomableImage>
    with SingleTickerProviderStateMixin {
  late TransformationController _controller;
  late bool _ownsController;
  late final AnimationController _animationController;
  Animation<Matrix4>? _matrixAnimation;
  TapDownDetails? _doubleTapDetails;
  final Set<int> _activePointers = <int>{};
  bool _isZoomed = false;
  bool _lastReportedLock = false;

  @override
  void initState() {
    super.initState();
    _initController(widget.controller);
    _animationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(_onAnimationTick);
  }

  void _initController(TransformationController? external) {
    if (external != null) {
      _controller = external;
      _ownsController = false;
    } else {
      _controller = TransformationController();
      _ownsController = true;
    }
    _controller.addListener(_syncZoomState);
    _isZoomed = _controller.value.getMaxScaleOnAxis() > 1.02;
    _lastReportedLock = _isZoomed;
  }

  @override
  void didUpdateWidget(covariant ZoomableImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      _controller.removeListener(_syncZoomState);
      if (_ownsController) {
        _controller.dispose();
      }
      _initController(widget.controller);
      _notifyLockIfChanged();
    }
  }

  @override
  void dispose() {
    _animationController.removeListener(_onAnimationTick);
    _animationController.dispose();
    _controller.removeListener(_syncZoomState);
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  void _onAnimationTick() {
    final matrix = _matrixAnimation?.value;
    if (matrix != null) {
      _controller.value = matrix;
    }
  }

  void _stopAnimation() {
    if (_animationController.isAnimating) {
      _animationController.stop();
    }
    _matrixAnimation = null;
  }

  void _syncZoomState() {
    final scale = _controller.value.getMaxScaleOnAxis();
    final nextZoomed = scale > 1.02;
    if (nextZoomed != _isZoomed && mounted) {
      setState(() {
        _isZoomed = nextZoomed;
      });
    } else {
      _isZoomed = nextZoomed;
    }
    _notifyLockIfChanged();
  }

  void _notifyLockIfChanged() {
    final shouldLock = _isZoomed || _activePointers.length >= 2;
    if (shouldLock != _lastReportedLock) {
      _lastReportedLock = shouldLock;
      widget.onInteractionLockChanged?.call(shouldLock);
    }
  }

  void _animateTo(Matrix4 target) {
    _stopAnimation();
    _matrixAnimation = Matrix4Tween(
      begin: _controller.value.clone(),
      end: target,
    ).animate(
      CurvedAnimation(
        parent: _animationController,
        curve: Curves.easeOutCubic,
      ),
    );
    _animationController.forward(from: 0.0);
  }

  void _handleDoubleTap(Size viewportSize) {
    if (viewportSize.isEmpty) return;

    if (_controller.value.getMaxScaleOnAxis() > 1.05) {
      _animateTo(Matrix4.identity());
      return;
    }

    final double s =
        widget.doubleTapScale.clamp(widget.minScale, widget.maxScale);
    final Offset pos = _doubleTapDetails?.localPosition ??
        Offset(viewportSize.width / 2, viewportSize.height / 2);
    final double tx =
        (-pos.dx * (s - 1)).clamp(-viewportSize.width * (s - 1), 0.0);
    final double ty =
        (-pos.dy * (s - 1)).clamp(-viewportSize.height * (s - 1), 0.0);

    final Matrix4 end = Matrix4.identity()
      ..setEntry(0, 0, s)
      ..setEntry(1, 1, s)
      ..setEntry(0, 3, tx)
      ..setEntry(1, 3, ty);

    _animateTo(end);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportSize = constraints.biggest;
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (event) {
            _activePointers.add(event.pointer);
            _notifyLockIfChanged();
          },
          onPointerUp: (event) {
            _activePointers.remove(event.pointer);
            _notifyLockIfChanged();
          },
          onPointerCancel: (event) {
            _activePointers.remove(event.pointer);
            _notifyLockIfChanged();
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTapDown: (details) {
              _doubleTapDetails = details;
            },
            onDoubleTap: () => _handleDoubleTap(viewportSize),
            onTap: widget.onSingleTap == null
                ? null
                : () {
                    if (!_isZoomed) {
                      widget.onSingleTap!();
                    }
                  },
            child: InteractiveViewer(
              transformationController: _controller,
              minScale: widget.minScale,
              maxScale: widget.maxScale,
              panEnabled: _isZoomed,
              scaleEnabled: true,
              onInteractionStart: (_) => _stopAnimation(),
              onInteractionUpdate: (_) => _syncZoomState(),
              onInteractionEnd: (_) => _syncZoomState(),
              child: SizedBox(
                width: viewportSize.width,
                height: viewportSize.height,
                child: Center(child: widget.child),
              ),
            ),
          ),
        );
      },
    );
  }
}
