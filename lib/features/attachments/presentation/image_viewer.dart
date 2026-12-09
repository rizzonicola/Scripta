import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../../../core/l10n/attachment_strings.dart';

/// Decodifica un'immagine limitando il lato lungo a [maxSide] pixel, così una
/// foto da 100 megapixel non occupa centinaia di MB di memoria GPU.
/// VERIFY: API `dart:ui` (`ImmutableBuffer.fromFilePath`,
/// `ImageDescriptor.encoded`, `instantiateCodec(targetWidth:, targetHeight:)`).
Future<ui.Image> _decodeBounded(File file, {int maxSide = 4096}) async {
  final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      final w = descriptor.width;
      final h = descriptor.height;
      final longest = w > h ? w : h;
      int? tw;
      int? th;
      if (longest > maxSide) {
        final scale = maxSide / longest;
        tw = (w * scale).round().clamp(1, maxSide);
        th = (h * scale).round().clamp(1, maxSide);
      }
      final codec = await descriptor.instantiateCodec(
        targetWidth: tw,
        targetHeight: th,
      );
      try {
        final frame = await codec.getNextFrame();
        return frame.image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}

/// Visualizzatore di immagini (JPEG/PNG/WebP/GIF): zoom con pinch, doppio tap
/// 1× ↔ 2,5×. Le GIF usano `Image.file` (animazione); le altre una
/// decodifica limitata a 4096 px sul lato lungo.
class ImageViewerView extends StatefulWidget {
  const ImageViewerView({
    super.key,
    required this.file,
    this.isGif = false,
    this.onSaveCopy,
  });

  final File file;
  final bool isGif;

  /// "Salva una copia" mostrato nello stato di errore di decodifica.
  final VoidCallback? onSaveCopy;

  @override
  State<ImageViewerView> createState() => _ImageViewerViewState();
}

class _ImageViewerViewState extends State<ImageViewerView> {
  final TransformationController _controller = TransformationController();
  ui.Image? _image;
  bool _failed = false;
  Offset _doubleTapPosition = Offset.zero;

  @override
  void initState() {
    super.initState();
    if (!widget.isGif) _load();
  }

  Future<void> _load() async {
    try {
      final image = await _decodeBounded(widget.file);
      if (!mounted) {
        image.dispose();
        return;
      }
      setState(() => _image = image);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _image?.dispose();
    super.dispose();
  }

  void _toggleZoom() {
    if (_controller.value.getMaxScaleOnAxis() > 1.01) {
      _controller.value = Matrix4.identity();
      return;
    }
    const s = 2.5;
    final p = _doubleTapPosition;
    // Ingrandisce attorno al punto toccato (matrice colonna-maggiore).
    _controller.value = Matrix4(
      s, 0, 0, 0, //
      0, s, 0, 0, //
      0, 0, 1, 0, //
      -p.dx * (s - 1), -p.dy * (s - 1), 0, 1,
    );
  }

  Widget _error(BuildContext context) {
    final strings = AttachmentStrings.of(context);
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withValues(alpha: 0.08),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.broken_image_outlined,
                size: 28,
                color: theme.colorScheme.primary.withValues(alpha: 0.85),
              ),
            ),
            const SizedBox(height: 16),
            Text(strings.unsupportedFormat, textAlign: TextAlign.center),
            if (widget.onSaveCopy != null) ...[
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed: widget.onSaveCopy,
                child: Text(strings.saveCopy),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return _error(context);

    final Widget content;
    if (widget.isGif) {
      content = Image.file(
        widget.file,
        fit: BoxFit.contain,
        errorBuilder: (context, error, stack) => _error(context),
      );
    } else if (_image == null) {
      content = const Center(child: CircularProgressIndicator());
    } else {
      content = RawImage(image: _image, fit: BoxFit.contain);
    }

    return GestureDetector(
      onDoubleTapDown: (d) => _doubleTapPosition = d.localPosition,
      onDoubleTap: _toggleZoom,
      child: InteractiveViewer(
        transformationController: _controller,
        minScale: 1,
        maxScale: 6,
        child: SizedBox.expand(child: content),
      ),
    );
  }
}
