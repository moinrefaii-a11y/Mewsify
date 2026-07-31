import 'package:flutter/material.dart';

/// A single-line text that gently scrolls end-to-end when it's too wide
/// to fit, then eases back — the way Spotify's Now Playing title marches
/// long track names across the screen. When the text fits, it renders as
/// a plain [Text] with no animation (and no idle ticker cost).
///
/// The scroll is a slow, pausing loop: hold at the start, drift to the
/// end, hold, drift back. One [AnimationController] drives a
/// [Transform.translate]; nothing rebuilds the text itself.
class MarqueeText extends StatefulWidget {
  final String text;
  final TextStyle? style;

  /// Pixels-per-second the text drifts while scrolling.
  final double velocity;

  /// Pause held at each end before reversing, in milliseconds.
  final int pauseMs;

  const MarqueeText(
    this.text, {
    super.key,
    this.style,
    this.velocity = 26.0,
    this.pauseMs = 1200,
  });

  @override
  State<MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<MarqueeText>
    with SingleTickerProviderStateMixin {
  final ScrollController _scroll = ScrollController();
  AnimationController? _ctrl;

  @override
  void didUpdateWidget(covariant MarqueeText old) {
    super.didUpdateWidget(old);
    // New title → restart the scroll cycle from the beginning.
    if (old.text != widget.text) {
      _ctrl?.dispose();
      _ctrl = null;
      if (_scroll.hasClients) _scroll.jumpTo(0);
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeStart());
    }
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Kick off the loop once we know the real overflow extent. Only runs
  /// if the text actually overflows its box.
  void _maybeStart() {
    if (!mounted || !_scroll.hasClients) return;
    final max = _scroll.position.maxScrollExtent;
    if (max <= 0) return; // fits — stay a static Text.

    final travelMs = (max / widget.velocity * 1000).round();
    final ctrl = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: travelMs + widget.pauseMs * 2),
    );
    _ctrl = ctrl;

    // Timeline: [pause] → drift out → [pause] → drift back, looping.
    final total = travelMs + widget.pauseMs * 2;
    final pauseFrac = widget.pauseMs / total;
    final anim = TweenSequence<double>([
      TweenSequenceItem(
        tween: ConstantTween(0.0),
        weight: pauseFrac,
      ),
      TweenSequenceItem(
        tween: Tween(begin: 0.0, end: 1.0)
            .chain(CurveTween(curve: Curves.easeInOut)),
        weight: 1 - pauseFrac * 2,
      ),
      TweenSequenceItem(
        tween: ConstantTween(1.0),
        weight: pauseFrac,
      ),
    ]).animate(ctrl);

    anim.addListener(() {
      if (!_scroll.hasClients) return;
      _scroll.jumpTo(anim.value * _scroll.position.maxScrollExtent);
    });
    ctrl.repeat(reverse: true);
  }

  @override
  Widget build(BuildContext context) {
    // Measure/refresh after layout so a title that fits never scrolls.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_ctrl == null) _maybeStart();
    });
    // RepaintBoundary isolates the per-frame scroll repaint so it doesn't
    // invalidate the surrounding title/artist subtree every tick while a
    // long title marches across the Now Playing screen.
    return RepaintBoundary(
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        physics: const NeverScrollableScrollPhysics(),
        child: Text(widget.text, maxLines: 1, style: widget.style),
      ),
    );
  }
}
