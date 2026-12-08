import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flame/camera.dart';
import 'package:flame/events.dart';
import 'package:flame/game.dart';
import 'package:flame/sprite.dart' show SpriteBatch;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:love2d/src/flutter_material.dart';
import 'package:flutter/services.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

import '../love_runtime.dart';
import '../renderer/renderer.dart';
import '../video/love_media_kit_video_frame_provider.dart';
import 'love_flame_host.dart';
import 'love_registered_fragment_shader_cache.dart';
import 'love_flame_viewport_geometry.dart';

final Map<LoveImage, ui.Image> _staticShaderSamplerImages =
    <LoveImage, ui.Image>{};
final Set<LoveImage> _pendingStaticShaderSamplerImages = <LoveImage>{};
final Map<LoveCanvas, ui.Image> _liveCanvasShaderSamplerImages =
    <LoveCanvas, ui.Image>{};
final Set<LoveCanvas> _pendingLiveCanvasShaderSamplerImages = <LoveCanvas>{};
final Map<ui.Image, SpriteBatch> _flameAtlasSpriteBatchCache =
    <ui.Image, SpriteBatch>{};
const int _loveCanvasSnapshotPictureCacheCapacity = 128;
const int _loveTextPainterCacheCapacity = 256;
const int _loveGlyphAtlasLayoutCacheCapacity = 256;
const bool _loveUseFreeTypeTextSpacing = bool.fromEnvironment(
  'LOVE_FREETYPE_TEXT_SPACING',
  defaultValue: true,
);
const bool _loveCanvasRoughLinePixelSnap = bool.fromEnvironment(
  'LOVE_CANVAS_ROUGH_LINE_PIXEL_SNAP',
  defaultValue: true,
);
const bool _loveCanvasRoughCurveTessellation = bool.fromEnvironment(
  'LOVE_CANVAS_ROUGH_CURVE_TESSELLATION',
  defaultValue: true,
);
const bool _loveCanvasStraightAlphaTextures = bool.fromEnvironment(
  'LOVE_CANVAS_STRAIGHT_ALPHA_TEXTURES',
  defaultValue: false,
);
const bool loveCanvasSupportsRuntimeStraightAlphaTextureTuning =
    bool.fromEnvironment(
      'LOVE_CANVAS_RUNTIME_STRAIGHT_ALPHA_TEXTURE_TUNING',
      defaultValue: false,
    );
bool _loveCanvasRuntimeStraightAlphaTextures = _loveCanvasStraightAlphaTextures;
const String _loveStraightAlphaImageShaderAsset =
    'packages/love2d/shaders/love_straight_alpha_image.frag';
const int _loveStraightAlphaRgbMaxDimension = int.fromEnvironment(
  'LOVE_CANVAS_STRAIGHT_ALPHA_RGB_MAX_DIMENSION',
  defaultValue: 512,
);
const int _loveStraightAlphaMinProjectedDimension = int.fromEnvironment(
  'LOVE_CANVAS_STRAIGHT_ALPHA_MIN_PROJECTED_DIMENSION',
  defaultValue: 80,
);
const bool loveCanvasSupportsRuntimeRoughCurveTuning = bool.fromEnvironment(
  'LOVE_CANVAS_RUNTIME_ROUGH_CURVE_TUNING',
  defaultValue: false,
);
bool _loveCanvasRuntimeRoughCurveTessellation =
    _loveCanvasRoughCurveTessellation;

/// Whether Canvas rasterizes rough circles and arcs as native-style polygons.
bool get loveCanvasUsesRoughCurveTessellation =>
    loveCanvasSupportsRuntimeRoughCurveTuning
    ? _loveCanvasRuntimeRoughCurveTessellation
    : _loveCanvasRoughCurveTessellation;

/// Selects the Canvas rough-curve path in diagnostic A/B builds.
void setLoveCanvasRoughCurveTessellationForDiagnostics(bool enabled) {
  if (!loveCanvasSupportsRuntimeRoughCurveTuning) {
    throw StateError('runtime Canvas rough-curve tuning is not enabled');
  }
  _loveCanvasRuntimeRoughCurveTessellation = enabled;
}

/// Whether Canvas separates straight RGB and alpha while filtering textures.
bool get loveCanvasUsesStraightAlphaTextures =>
    loveCanvasSupportsRuntimeStraightAlphaTextureTuning
    ? _loveCanvasRuntimeStraightAlphaTextures
    : _loveCanvasStraightAlphaTextures;

/// Selects straight-alpha Canvas texture filtering in diagnostic A/B builds.
void setLoveCanvasStraightAlphaTexturesForDiagnostics(bool enabled) {
  if (!loveCanvasSupportsRuntimeStraightAlphaTextureTuning) {
    throw StateError('runtime Canvas straight-alpha tuning is not enabled');
  }
  _loveCanvasRuntimeStraightAlphaTextures = enabled;
}

const int _loveFrameTimingHistoryCapacity = 240;
const int _love120HzCpuBudgetMicros = 8333;
const int _love60HzCpuBudgetMicros = 16667;
final LinkedHashMap<_LoveTextPainterCacheKey, TextPainter>
_loveTextPainterCache = LinkedHashMap<_LoveTextPainterCacheKey, TextPainter>();
final LinkedHashMap<_LoveGlyphAtlasLayoutCacheKey, _LoveGlyphAtlasLayout>
_loveGlyphAtlasLayoutCache =
    LinkedHashMap<_LoveGlyphAtlasLayoutCacheKey, _LoveGlyphAtlasLayout>();
final Expando<double> _loveTextHorizontalScales = Expando<double>();
final LinkedHashMap<LoveCanvasSnapshot, ui.Picture>
_loveCanvasSnapshotPictures = LinkedHashMap<LoveCanvasSnapshot, ui.Picture>();

/// Reusable [Paint] instances for the single-threaded Canvas replay path.
///
/// Flutter consumes paint configuration during draw calls synchronously, so
/// reusing these objects across consecutive commands avoids per-draw
/// allocations in dense shape loops.
final Paint _loveShapePaint = Paint();
final Paint _lovePointsPaint = Paint()..style = PaintingStyle.fill;
final Paint _loveImagePaint = Paint();
final Paint _loveImageDataPaint = Paint();
final Paint _loveStraightAlphaImagePaint = Paint()
  ..isAntiAlias = false
  ..blendMode = BlendMode.srcOver;
final Path _lovePath = Path();
final Map<int, Path> _loveUnitCirclePathCache = <int, Path>{};
final Map<int, Map<double, Path>> _loveUnitArcPathCache =
    <int, Map<double, Path>>{};
int _loveUnitArcPathCacheEntries = 0;
final Paint _loveClearPaint = Paint();
final Paint _loveEmptyLayerPaint = Paint();
final Paint _loveSrcLayerPaint = Paint()..blendMode = BlendMode.src;
final Paint _loveDstInLayerPaint = Paint()..blendMode = BlendMode.dstIn;
ui.FragmentProgram? _loveStraightAlphaImageProgram;
Future<ui.FragmentProgram?>? _loveStraightAlphaImageProgramFuture;
final Map<LoveImage, _LoveStraightAlphaImageBinding>
_loveStraightAlphaImageBindings = <LoveImage, _LoveStraightAlphaImageBinding>{};
final Set<LoveImage> _pendingLoveStraightAlphaImageBindings = <LoveImage>{};
final Set<LoveImage> _unsupportedLoveStraightAlphaImages = <LoveImage>{};

/// Number of direct images with a ready straight-alpha Canvas binding.
int get loveCanvasStraightAlphaTextureBindingCount =>
    _loveStraightAlphaImageBindings.length;

/// Approximate resident bytes for opaque-RGB base levels and generated mips.
int get loveCanvasStraightAlphaTextureEstimatedBytes {
  var baseBytes = 0;
  for (final binding in _loveStraightAlphaImageBindings.values) {
    baseBytes += binding.opaqueRgb.width * binding.opaqueRgb.height * 4;
  }
  return ((baseBytes * 4) / 3).ceil();
}

final class _LoveStraightAlphaImageBinding {
  const _LoveStraightAlphaImageBinding({
    required this.opaqueRgb,
    required this.shader,
  });

  final ui.Image opaqueRgb;
  final ui.FragmentShader shader;
}

/// Per-frame counters for the LOVE-to-Flame renderer's major hot paths.
class LoveFlameRenderStats {
  const LoveFlameRenderStats({
    this.renderedCommands = 0,
    this.hybridFallbackCommands = 0,
    this.softwareSurfaceFallbacks = 0,
    this.atlasBatchCommands = 0,
    this.atlasBatchItems = 0,
    this.textPainterCacheHits = 0,
    this.textPainterCacheMisses = 0,
    this.textLayoutDuration = Duration.zero,
    this.surfaceClearLayers = 0,
    this.commandBlendLayers = 0,
    this.commandShaderLayers = 0,
    this.commandRadialMaskLayers = 0,
    this.imageRadialOverlayLayers = 0,
    this.meshCompositeLayers = 0,
    this.meshAlphaMaskLayers = 0,
  });

  final int renderedCommands;
  final int hybridFallbackCommands;
  final int softwareSurfaceFallbacks;
  final int atlasBatchCommands;
  final int atlasBatchItems;
  final int textPainterCacheHits;
  final int textPainterCacheMisses;
  final Duration textLayoutDuration;
  final int surfaceClearLayers;
  final int commandBlendLayers;
  final int commandShaderLayers;
  final int commandRadialMaskLayers;
  final int imageRadialOverlayLayers;
  final int meshCompositeLayers;
  final int meshAlphaMaskLayers;

  int get totalSaveLayers =>
      surfaceClearLayers +
      commandBlendLayers +
      commandShaderLayers +
      commandRadialMaskLayers +
      imageRadialOverlayLayers +
      meshCompositeLayers +
      meshAlphaMaskLayers;
}

class _LoveFlameRenderStatsAccumulator {
  int renderedCommands = 0;
  int hybridFallbackCommands = 0;
  int softwareSurfaceFallbacks = 0;
  int atlasBatchCommands = 0;
  int atlasBatchItems = 0;
  int textPainterCacheHits = 0;
  int textPainterCacheMisses = 0;
  int textLayoutMicros = 0;
  int surfaceClearLayers = 0;
  int commandBlendLayers = 0;
  int commandShaderLayers = 0;
  int commandRadialMaskLayers = 0;
  int imageRadialOverlayLayers = 0;
  int meshCompositeLayers = 0;
  int meshAlphaMaskLayers = 0;

  LoveFlameRenderStats snapshot() {
    return LoveFlameRenderStats(
      renderedCommands: renderedCommands,
      hybridFallbackCommands: hybridFallbackCommands,
      softwareSurfaceFallbacks: softwareSurfaceFallbacks,
      atlasBatchCommands: atlasBatchCommands,
      atlasBatchItems: atlasBatchItems,
      textPainterCacheHits: textPainterCacheHits,
      textPainterCacheMisses: textPainterCacheMisses,
      textLayoutDuration: Duration(microseconds: textLayoutMicros),
      surfaceClearLayers: surfaceClearLayers,
      commandBlendLayers: commandBlendLayers,
      commandShaderLayers: commandShaderLayers,
      commandRadialMaskLayers: commandRadialMaskLayers,
      imageRadialOverlayLayers: imageRadialOverlayLayers,
      meshCompositeLayers: meshCompositeLayers,
      meshAlphaMaskLayers: meshAlphaMaskLayers,
    );
  }
}

/// A single recorded frame with CPU-side update/render timings.
class LoveFlameFrameTimingSample {
  const LoveFlameFrameTimingSample({
    this.deltaSeconds = 0,
    this.updateDuration = Duration.zero,
    this.runtimeFrameDuration = Duration.zero,
    this.renderDuration = Duration.zero,
    this.renderStats = const LoveFlameRenderStats(),
  });

  /// The simulation delta Flame passed into `update`.
  final double deltaSeconds;

  /// The CPU time spent awaiting the game's `love.update` callback.
  final Duration updateDuration;

  /// The complete asynchronous LOVE frame cost through draw-list commit.
  final Duration runtimeFrameDuration;

  /// The CPU time spent inside `LoveFlameHarnessGame.render`.
  final Duration renderDuration;

  /// The renderer counters recorded for this frame.
  final LoveFlameRenderStats renderStats;

  /// The combined LOVE runtime and host-renderer CPU cost.
  Duration get cpuFrameDuration => runtimeFrameDuration + renderDuration;
}

/// A rolling summary of recently recorded Flame frame timings.
class LoveFlameFrameTimingStats {
  const LoveFlameFrameTimingStats({
    this.sampleCount = 0,
    this.averageDeltaSeconds = 0,
    this.p95DeltaSeconds = 0,
    this.p99DeltaSeconds = 0,
    this.maxDeltaSeconds = 0,
    this.averageUpdateDuration = Duration.zero,
    this.p95UpdateDuration = Duration.zero,
    this.p99UpdateDuration = Duration.zero,
    this.maxUpdateDuration = Duration.zero,
    this.averageRuntimeFrameDuration = Duration.zero,
    this.p95RuntimeFrameDuration = Duration.zero,
    this.p99RuntimeFrameDuration = Duration.zero,
    this.maxRuntimeFrameDuration = Duration.zero,
    this.averageRenderDuration = Duration.zero,
    this.p95RenderDuration = Duration.zero,
    this.p99RenderDuration = Duration.zero,
    this.maxRenderDuration = Duration.zero,
    this.averageCpuFrameDuration = Duration.zero,
    this.p95CpuFrameDuration = Duration.zero,
    this.p99CpuFrameDuration = Duration.zero,
    this.maxCpuFrameDuration = Duration.zero,
    this.cpuFramesOver120HzBudget = 0,
    this.cpuFramesOver60HzBudget = 0,
    this.averageRenderedCommands = 0,
    this.maxRenderedCommands = 0,
    this.averageAtlasBatchCommands = 0,
    this.maxAtlasBatchCommands = 0,
    this.averageAtlasBatchItems = 0,
    this.maxAtlasBatchItems = 0,
    this.averageTextPainterCacheHits = 0,
    this.maxTextPainterCacheHits = 0,
    this.averageTextPainterCacheMisses = 0,
    this.maxTextPainterCacheMisses = 0,
    this.averageTextLayoutDuration = Duration.zero,
    this.maxTextLayoutDuration = Duration.zero,
    this.averageSaveLayers = 0,
    this.maxSaveLayers = 0,
    this.averageSoftwareSurfaceFallbacks = 0,
    this.maxSoftwareSurfaceFallbacks = 0,
    this.lastFrame = const LoveFlameFrameTimingSample(),
  });

  /// The number of samples represented by this summary.
  final int sampleCount;

  /// The average recorded frame delta in seconds.
  final double averageDeltaSeconds;

  /// The p95 recorded frame delta in seconds.
  final double p95DeltaSeconds;

  /// The p99 recorded frame delta in seconds.
  final double p99DeltaSeconds;

  /// The maximum recorded frame delta in seconds.
  final double maxDeltaSeconds;

  /// The average CPU time spent updating each sampled frame.
  final Duration averageUpdateDuration;

  /// The p95 CPU time spent updating sampled frames.
  final Duration p95UpdateDuration;

  /// The p99 CPU time spent updating sampled frames.
  final Duration p99UpdateDuration;

  /// The maximum CPU time spent updating a sampled frame.
  final Duration maxUpdateDuration;

  /// The average complete asynchronous LOVE frame cost.
  final Duration averageRuntimeFrameDuration;

  /// The p95 complete asynchronous LOVE frame cost.
  final Duration p95RuntimeFrameDuration;

  /// The p99 complete asynchronous LOVE frame cost.
  final Duration p99RuntimeFrameDuration;

  /// The maximum complete asynchronous LOVE frame cost.
  final Duration maxRuntimeFrameDuration;

  /// The average CPU time spent rendering each sampled frame.
  final Duration averageRenderDuration;

  /// The p95 CPU time spent rendering sampled frames.
  final Duration p95RenderDuration;

  /// The p99 CPU time spent rendering sampled frames.
  final Duration p99RenderDuration;

  /// The maximum CPU time spent rendering a sampled frame.
  final Duration maxRenderDuration;

  /// The average combined LOVE runtime and host-render time per sampled frame.
  final Duration averageCpuFrameDuration;

  /// The p95 combined LOVE runtime and host-render time across sampled frames.
  final Duration p95CpuFrameDuration;

  /// The p99 combined LOVE runtime and host-render time across sampled frames.
  final Duration p99CpuFrameDuration;

  /// The maximum combined LOVE runtime and host-render time across samples.
  final Duration maxCpuFrameDuration;

  /// Sampled CPU frames that exceeded the 8.333 ms budget for 120 Hz.
  final int cpuFramesOver120HzBudget;

  /// Sampled CPU frames that exceeded the 16.667 ms budget for 60 Hz.
  final int cpuFramesOver60HzBudget;

  /// The average number of renderer commands processed per sampled frame.
  final double averageRenderedCommands;

  /// The maximum number of renderer commands processed in a sampled frame.
  final int maxRenderedCommands;

  /// The average number of atlas-batched commands processed per sampled frame.
  final double averageAtlasBatchCommands;

  /// The maximum number of atlas-batched commands processed in a sampled frame.
  final int maxAtlasBatchCommands;

  /// The average number of atlas-batched items processed per sampled frame.
  final double averageAtlasBatchItems;

  /// The maximum number of atlas-batched items processed in a sampled frame.
  final int maxAtlasBatchItems;

  /// The average number of cached text painter hits per sampled frame.
  final double averageTextPainterCacheHits;

  /// The maximum number of cached text painter hits in a sampled frame.
  final int maxTextPainterCacheHits;

  /// The average number of text painter cache misses per sampled frame.
  final double averageTextPainterCacheMisses;

  /// The maximum number of text painter cache misses in a sampled frame.
  final int maxTextPainterCacheMisses;

  /// The average CPU time spent laying out uncached text painters per frame.
  final Duration averageTextLayoutDuration;

  /// The maximum CPU time spent laying out uncached text painters in one frame.
  final Duration maxTextLayoutDuration;

  /// The average number of `saveLayer` calls recorded per sampled frame.
  final double averageSaveLayers;

  /// The maximum number of `saveLayer` calls recorded in a sampled frame.
  final int maxSaveLayers;

  /// The average number of software-surface fallbacks per sampled frame.
  final double averageSoftwareSurfaceFallbacks;

  /// The maximum number of software-surface fallbacks in a sampled frame.
  final int maxSoftwareSurfaceFallbacks;

  /// The most recently recorded frame sample.
  final LoveFlameFrameTimingSample lastFrame;
}

class _LoveFlameFrameTimingRecorder {
  _LoveFlameFrameTimingRecorder({required this.capacity});

  final int capacity;
  final ListQueue<LoveFlameFrameTimingSample> _samples =
      ListQueue<LoveFlameFrameTimingSample>();

  List<LoveFlameFrameTimingSample> get samples =>
      List<LoveFlameFrameTimingSample>.unmodifiable(_samples);

  void clear() => _samples.clear();

  void add(LoveFlameFrameTimingSample sample) {
    if (_samples.length == capacity) {
      _samples.removeFirst();
    }
    _samples.addLast(sample);
  }

  LoveFlameFrameTimingStats snapshot() {
    if (_samples.isEmpty) {
      return const LoveFlameFrameTimingStats();
    }

    final samples = _samples.toList(growable: false);
    var totalDeltaSeconds = 0.0;
    var totalUpdateMicros = 0;
    var totalRuntimeFrameMicros = 0;
    var totalRenderMicros = 0;
    var totalCpuFrameMicros = 0;
    var totalRenderedCommands = 0;
    var totalAtlasBatchCommands = 0;
    var totalAtlasBatchItems = 0;
    var totalTextPainterCacheHits = 0;
    var totalTextPainterCacheMisses = 0;
    var totalTextLayoutMicros = 0;
    var totalSaveLayers = 0;
    var totalSoftwareSurfaceFallbacks = 0;
    var cpuFramesOver120HzBudget = 0;
    var cpuFramesOver60HzBudget = 0;
    var maxRenderedCommands = 0;
    var maxAtlasBatchCommands = 0;
    var maxAtlasBatchItems = 0;
    var maxTextPainterCacheHits = 0;
    var maxTextPainterCacheMisses = 0;
    var maxTextLayoutMicros = 0;
    var maxSaveLayers = 0;
    var maxSoftwareSurfaceFallbacks = 0;
    final deltaSeconds = <double>[];
    final updateMicros = <int>[];
    final runtimeFrameMicros = <int>[];
    final renderMicros = <int>[];
    final cpuFrameMicros = <int>[];

    for (final sample in samples) {
      final sampleUpdateMicros = sample.updateDuration.inMicroseconds;
      final sampleRuntimeFrameMicros =
          sample.runtimeFrameDuration.inMicroseconds;
      final sampleRenderMicros = sample.renderDuration.inMicroseconds;
      final sampleCpuFrameMicros = sample.cpuFrameDuration.inMicroseconds;
      final sampleSaveLayers = sample.renderStats.totalSaveLayers;
      final sampleRenderedCommands = sample.renderStats.renderedCommands;
      final sampleAtlasBatchCommands = sample.renderStats.atlasBatchCommands;
      final sampleAtlasBatchItems = sample.renderStats.atlasBatchItems;
      final sampleTextPainterCacheHits =
          sample.renderStats.textPainterCacheHits;
      final sampleTextPainterCacheMisses =
          sample.renderStats.textPainterCacheMisses;
      final sampleTextLayoutMicros =
          sample.renderStats.textLayoutDuration.inMicroseconds;
      final sampleSoftwareSurfaceFallbacks =
          sample.renderStats.softwareSurfaceFallbacks;

      totalDeltaSeconds += sample.deltaSeconds;
      totalUpdateMicros += sampleUpdateMicros;
      totalRuntimeFrameMicros += sampleRuntimeFrameMicros;
      totalRenderMicros += sampleRenderMicros;
      totalCpuFrameMicros += sampleCpuFrameMicros;
      totalRenderedCommands += sampleRenderedCommands;
      totalAtlasBatchCommands += sampleAtlasBatchCommands;
      totalAtlasBatchItems += sampleAtlasBatchItems;
      totalTextPainterCacheHits += sampleTextPainterCacheHits;
      totalTextPainterCacheMisses += sampleTextPainterCacheMisses;
      totalTextLayoutMicros += sampleTextLayoutMicros;
      totalSaveLayers += sampleSaveLayers;
      totalSoftwareSurfaceFallbacks += sampleSoftwareSurfaceFallbacks;
      if (sampleCpuFrameMicros > _love120HzCpuBudgetMicros) {
        cpuFramesOver120HzBudget++;
      }
      if (sampleCpuFrameMicros > _love60HzCpuBudgetMicros) {
        cpuFramesOver60HzBudget++;
      }
      maxRenderedCommands = math.max(
        maxRenderedCommands,
        sampleRenderedCommands,
      );
      maxAtlasBatchCommands = math.max(
        maxAtlasBatchCommands,
        sampleAtlasBatchCommands,
      );
      maxAtlasBatchItems = math.max(maxAtlasBatchItems, sampleAtlasBatchItems);
      maxTextPainterCacheHits = math.max(
        maxTextPainterCacheHits,
        sampleTextPainterCacheHits,
      );
      maxTextPainterCacheMisses = math.max(
        maxTextPainterCacheMisses,
        sampleTextPainterCacheMisses,
      );
      maxTextLayoutMicros = math.max(
        maxTextLayoutMicros,
        sampleTextLayoutMicros,
      );
      maxSaveLayers = math.max(maxSaveLayers, sampleSaveLayers);
      maxSoftwareSurfaceFallbacks = math.max(
        maxSoftwareSurfaceFallbacks,
        sampleSoftwareSurfaceFallbacks,
      );
      deltaSeconds.add(sample.deltaSeconds);
      updateMicros.add(sampleUpdateMicros);
      runtimeFrameMicros.add(sampleRuntimeFrameMicros);
      renderMicros.add(sampleRenderMicros);
      cpuFrameMicros.add(sampleCpuFrameMicros);
    }

    deltaSeconds.sort();
    updateMicros.sort();
    runtimeFrameMicros.sort();
    renderMicros.sort();
    cpuFrameMicros.sort();

    return LoveFlameFrameTimingStats(
      sampleCount: samples.length,
      averageDeltaSeconds: totalDeltaSeconds / samples.length,
      p95DeltaSeconds: _percentileDouble(deltaSeconds, 0.95),
      p99DeltaSeconds: _percentileDouble(deltaSeconds, 0.99),
      maxDeltaSeconds: deltaSeconds.last,
      averageUpdateDuration: _averageDuration(
        totalMicroseconds: totalUpdateMicros,
        sampleCount: samples.length,
      ),
      p95UpdateDuration: _durationFromMicroseconds(
        _percentileInt(updateMicros, 0.95),
      ),
      p99UpdateDuration: _durationFromMicroseconds(
        _percentileInt(updateMicros, 0.99),
      ),
      maxUpdateDuration: _durationFromMicroseconds(updateMicros.last),
      averageRuntimeFrameDuration: _averageDuration(
        totalMicroseconds: totalRuntimeFrameMicros,
        sampleCount: samples.length,
      ),
      p95RuntimeFrameDuration: _durationFromMicroseconds(
        _percentileInt(runtimeFrameMicros, 0.95),
      ),
      p99RuntimeFrameDuration: _durationFromMicroseconds(
        _percentileInt(runtimeFrameMicros, 0.99),
      ),
      maxRuntimeFrameDuration: _durationFromMicroseconds(
        runtimeFrameMicros.last,
      ),
      averageRenderDuration: _averageDuration(
        totalMicroseconds: totalRenderMicros,
        sampleCount: samples.length,
      ),
      p95RenderDuration: _durationFromMicroseconds(
        _percentileInt(renderMicros, 0.95),
      ),
      p99RenderDuration: _durationFromMicroseconds(
        _percentileInt(renderMicros, 0.99),
      ),
      maxRenderDuration: _durationFromMicroseconds(renderMicros.last),
      averageCpuFrameDuration: _averageDuration(
        totalMicroseconds: totalCpuFrameMicros,
        sampleCount: samples.length,
      ),
      p95CpuFrameDuration: _durationFromMicroseconds(
        _percentileInt(cpuFrameMicros, 0.95),
      ),
      p99CpuFrameDuration: _durationFromMicroseconds(
        _percentileInt(cpuFrameMicros, 0.99),
      ),
      maxCpuFrameDuration: _durationFromMicroseconds(cpuFrameMicros.last),
      cpuFramesOver120HzBudget: cpuFramesOver120HzBudget,
      cpuFramesOver60HzBudget: cpuFramesOver60HzBudget,
      averageRenderedCommands: totalRenderedCommands / samples.length,
      maxRenderedCommands: maxRenderedCommands,
      averageAtlasBatchCommands: totalAtlasBatchCommands / samples.length,
      maxAtlasBatchCommands: maxAtlasBatchCommands,
      averageAtlasBatchItems: totalAtlasBatchItems / samples.length,
      maxAtlasBatchItems: maxAtlasBatchItems,
      averageTextPainterCacheHits: totalTextPainterCacheHits / samples.length,
      maxTextPainterCacheHits: maxTextPainterCacheHits,
      averageTextPainterCacheMisses:
          totalTextPainterCacheMisses / samples.length,
      maxTextPainterCacheMisses: maxTextPainterCacheMisses,
      averageTextLayoutDuration: _averageDuration(
        totalMicroseconds: totalTextLayoutMicros,
        sampleCount: samples.length,
      ),
      maxTextLayoutDuration: Duration(microseconds: maxTextLayoutMicros),
      averageSaveLayers: totalSaveLayers / samples.length,
      maxSaveLayers: maxSaveLayers,
      averageSoftwareSurfaceFallbacks:
          totalSoftwareSurfaceFallbacks / samples.length,
      maxSoftwareSurfaceFallbacks: maxSoftwareSurfaceFallbacks,
      lastFrame: samples.last,
    );
  }
}

/// Reads one unwrapped global from the currently mounted LOVE runtime.
typedef LoveRuntimeGlobalReader = Object? Function(String name);

/// Flame game host that presents a LOVE surface through the compatibility harness.
class LoveFlameHarnessGame extends FlameGame with KeyboardEvents {
  LoveFlameHarnessGame({
    this.audioBackendFactory,
    LoveVideoFrameProviderFactory? videoFrameProviderFactory,
    AssetBundle? assetBundle,
    LoveRenderBackend? renderBackend,
    this.runtimeGlobalReader,
    this.usesExternalRuntimeFrameTiming = false,
  }) : _assetBundle = assetBundle,
       _videoFrameProviderFactory =
           videoFrameProviderFactory ?? _defaultVideoFrameProviderFactory(),
       _renderBackend = renderBackend ?? LoveCanvasRenderBackend(),
       super(
         camera: CameraComponent.withFixedResolution(
           width: const LoveWindowMetrics().width.toDouble(),
           height: const LoveWindowMetrics().height.toDouble(),
         ),
       ) {
    syncPresentationCamera(windowMetrics: const LoveWindowMetrics());
  }

  final LoveAudioBackendFactory? audioBackendFactory;
  final LoveRuntimeGlobalReader? runtimeGlobalReader;
  final bool usesExternalRuntimeFrameTiming;
  final AssetBundle? _assetBundle;
  final LoveVideoFrameProviderFactory? _videoFrameProviderFactory;

  late final LoveFlameHost host = LoveFlameHost(
    game: this,
    assetBundle: _assetBundle,
    audioBackendFactory: audioBackendFactory,
    videoFrameProviderFactory: _videoFrameProviderFactory,
    onWindowMetricsChanged: (windowMetrics) =>
        syncPresentationCamera(windowMetrics: windowMetrics),
  );
  late LoveGraphicsSurfaceSnapshot _presentedFrame = host.graphics
      .snapshotScreenSurface();
  late final ValueNotifier<LoveGraphicsSurfaceSnapshot>
  presentedFrameListenable = ValueNotifier<LoveGraphicsSurfaceSnapshot>(
    _presentedFrame,
  );
  bool _presentationNotifierDisposed = false;

  LoveRenderBackend _renderBackend;

  /// The active render backend used to replay draw commands.
  LoveRenderBackend get renderBackend => _renderBackend;

  /// Reads a game global for diagnostics without exposing the runtime itself.
  ///
  /// Returns null before startup completes, after teardown, or when [name] is
  /// absent. Benchmark tools should expose only small scalar values; unwrapping
  /// a large Lua table can allocate a corresponding Dart object graph.
  Object? readRuntimeGlobal(String name) => runtimeGlobalReader?.call(name);

  /// Replaces the renderer without restarting the LOVE runtime.
  ///
  /// Renderer comparison tools can switch Canvas, GPU, and mirrored output
  /// while preserving one simulation, asset set, and input state. Recreating
  /// the harness for a renderer-only change would decode every image and
  /// rebuild every mip chain again.
  void setRenderBackend(LoveRenderBackend? backend) {
    final next = backend ?? LoveCanvasRenderBackend();
    if (identical(next, _renderBackend)) {
      return;
    }
    _renderBackend = next;
    syncPresentationCamera();
  }

  void Function(double dt)? onTick;
  KeyEventResult Function(KeyEvent event, Set<LogicalKeyboardKey> keysPressed)?
  onKeyEventHandler;
  LoveFlameRenderStats _lastRenderStats = const LoveFlameRenderStats();
  final Stopwatch _updateStopwatch = Stopwatch();
  final Stopwatch _renderStopwatch = Stopwatch();
  final _LoveFlameFrameTimingRecorder _frameTimingRecorder =
      _LoveFlameFrameTimingRecorder(capacity: _loveFrameTimingHistoryCapacity);
  double _lastUpdateDeltaSeconds = 0;
  Duration _lastUpdateDuration = Duration.zero;
  Duration _lastRuntimeFrameDuration = Duration.zero;
  int _runtimeFrameSequence = 0;
  int _lastRecordedRuntimeFrameSequence = 0;

  LoveGraphicsSurfaceSnapshot get presentedFrame => _presentedFrame;
  LoveFlameRenderStats get lastRenderStats => _lastRenderStats;

  /// Returns a rolling timing summary for recently rendered frames.
  LoveFlameFrameTimingStats get frameTimingStats =>
      _frameTimingRecorder.snapshot();

  /// Returns the recorded recent frame samples used to build [frameTimingStats].
  List<LoveFlameFrameTimingSample> get recentFrameTimingSamples =>
      _frameTimingRecorder.samples;

  /// Clears the rolling frame-timing window.
  void resetFrameTimingStats() {
    _frameTimingRecorder.clear();
    _lastUpdateDeltaSeconds = 0;
    _lastUpdateDuration = Duration.zero;
    _lastRuntimeFrameDuration = Duration.zero;
    _lastRecordedRuntimeFrameSequence = _runtimeFrameSequence;
  }

  /// Records one fully awaited LOVE runtime frame for the next host render.
  void recordRuntimeFrameTiming({
    required double deltaSeconds,
    required Duration updateDuration,
    required Duration runtimeFrameDuration,
  }) {
    _lastUpdateDeltaSeconds = deltaSeconds;
    _lastUpdateDuration = updateDuration;
    _lastRuntimeFrameDuration = runtimeFrameDuration;
    _runtimeFrameSequence += 1;
  }

  /// Returns the current logical presentation geometry for the LOVE surface.
  LoveFlamePresentationGeometry get presentationGeometry =>
      loveFlamePresentationGeometry(
        windowMetrics: host.windowMetrics,
        viewportSize: hasLayout ? Size(canvasSize.x, canvasSize.y) : Size.zero,
        camera: camera,
      );

  /// Synchronizes Flame's fixed-resolution camera to the active LOVE surface.
  void syncPresentationCamera({LoveWindowMetrics? windowMetrics}) {
    final metrics = windowMetrics ?? host.windowMetrics;
    if (_renderBackend case final LoveWindowMetricsAwareRenderBackend backend) {
      backend.updateLoveWindowMetrics(metrics);
    }
    final viewportSize = hasLayout
        ? Size(canvasSize.x, canvasSize.y)
        : Size.zero;
    final logicalSize = loveLogicalViewportSize(
      windowMetrics: metrics,
      viewportSize: viewportSize,
    );
    final width = logicalSize.width;
    final height = logicalSize.height;
    if (width <= 0 || height <= 0) {
      return;
    }

    final viewport = camera.viewport;
    if (viewport is! FixedResolutionViewport ||
        viewport.resolution.x != width ||
        viewport.resolution.y != height) {
      camera.viewport = FixedResolutionViewport(
        resolution: Vector2(width, height),
      );
    }
    camera.viewfinder.position.setValues(width / 2, height / 2);
  }

  void presentFrame(LoveGraphicsSurfaceSnapshot frame) {
    _presentedFrame = frame;
    if (_presentationNotifierDisposed) {
      return;
    }
    presentedFrameListenable.value = frame;
  }

  void disposePresentationNotifier() {
    if (_presentationNotifierDisposed) {
      return;
    }
    _presentationNotifierDisposed = true;
    presentedFrameListenable.dispose();
  }

  @override
  Color backgroundColor() => const Color(0xFF050816);

  @override
  void onDispose() {
    disposePresentationNotifier();
    super.onDispose();
  }

  @override
  void update(double dt) {
    _updateStopwatch
      ..reset()
      ..start();
    try {
      super.update(dt);
      onTick?.call(dt);
    } finally {
      _updateStopwatch.stop();
      if (!usesExternalRuntimeFrameTiming) {
        _lastUpdateDeltaSeconds = dt;
        _lastUpdateDuration = _updateStopwatch.elapsed;
        _lastRuntimeFrameDuration = _updateStopwatch.elapsed;
        _runtimeFrameSequence += 1;
      }
    }
  }

  @override
  KeyEventResult onKeyEvent(
    KeyEvent event,
    Set<LogicalKeyboardKey> keysPressed,
  ) {
    return onKeyEventHandler?.call(event, keysPressed) ??
        KeyEventResult.ignored;
  }

  @override
  void onGameResize(Vector2 size) {
    super.onGameResize(size);
    syncPresentationCamera();
  }

  @override
  void render(Canvas canvas) {
    _renderStopwatch
      ..reset()
      ..start();
    var recordedFrame = false;
    try {
      final frame = _presentedFrame;
      super.render(canvas);
      final presentation = presentationGeometry;
      final destinationRect = presentation.destinationRect;
      final logicalViewportSize = presentation.logicalSize;
      if (destinationRect.width <= 0 ||
          destinationRect.height <= 0 ||
          logicalViewportSize.width <= 0 ||
          logicalViewportSize.height <= 0) {
        return;
      }

      canvas.save();
      canvas.clipRect(destinationRect);
      canvas.translate(destinationRect.left, destinationRect.top);
      canvas.scale(
        destinationRect.width / logicalViewportSize.width,
        destinationRect.height / logicalViewportSize.height,
      );
      final renderStats = LoveRenderStatsAccumulator();
      _renderBackend.renderSurface(
        canvas,
        frame,
        logicalViewportSize,
        stats: renderStats,
      );
      _lastRenderStats = _convertRenderStats(renderStats.snapshot());
      canvas.restore();
      recordedFrame = true;
    } finally {
      _renderStopwatch.stop();
      if (recordedFrame &&
          _lastRecordedRuntimeFrameSequence != _runtimeFrameSequence) {
        _lastRecordedRuntimeFrameSequence = _runtimeFrameSequence;
        _frameTimingRecorder.add(
          LoveFlameFrameTimingSample(
            deltaSeconds: _lastUpdateDeltaSeconds,
            updateDuration: _lastUpdateDuration,
            runtimeFrameDuration: _lastRuntimeFrameDuration,
            renderDuration: _renderStopwatch.elapsed,
            renderStats: _lastRenderStats,
          ),
        );
      }
    }
  }

  static LoveFlameRenderStats _convertRenderStats(LoveRenderStats stats) {
    return LoveFlameRenderStats(
      renderedCommands: stats.renderedCommands,
      hybridFallbackCommands: stats.hybridFallbackCommands,
      softwareSurfaceFallbacks: stats.softwareSurfaceFallbacks,
      atlasBatchCommands: stats.atlasBatchCommands,
      atlasBatchItems: stats.atlasBatchItems,
      textPainterCacheHits: stats.textPainterCacheHits,
      textPainterCacheMisses: stats.textPainterCacheMisses,
      textLayoutDuration: stats.textLayoutDuration,
      surfaceClearLayers: stats.surfaceClearLayers,
      commandBlendLayers: stats.commandBlendLayers,
      commandShaderLayers: stats.commandShaderLayers,
      commandRadialMaskLayers: stats.commandRadialMaskLayers,
      imageRadialOverlayLayers: stats.imageRadialOverlayLayers,
      meshCompositeLayers: stats.meshCompositeLayers,
      meshAlphaMaskLayers: stats.meshAlphaMaskLayers,
    );
  }
}

class LoveSurfaceSnapshotPainter extends CustomPainter {
  const LoveSurfaceSnapshotPainter({
    required this.snapshot,
    required this.viewportSize,
  });

  final LoveGraphicsSurfaceSnapshot snapshot;
  final Size viewportSize;

  @override
  void paint(Canvas canvas, Size size) {
    _renderSurfaceSnapshot(canvas, snapshot, viewportSize);
  }

  @override
  bool shouldRepaint(covariant LoveSurfaceSnapshotPainter oldDelegate) {
    return !identical(oldDelegate.snapshot, snapshot) ||
        oldDelegate.viewportSize != viewportSize;
  }
}

LoveVideoFrameProviderFactory? _defaultVideoFrameProviderFactory() {
  if (kIsWeb) {
    return null;
  }
  return loveMediaKitVideoFrameProviderFactory();
}

Duration _averageDuration({
  required int totalMicroseconds,
  required int sampleCount,
}) {
  if (sampleCount <= 0) {
    return Duration.zero;
  }
  return _durationFromMicroseconds(totalMicroseconds / sampleCount);
}

Duration _durationFromMicroseconds(num microseconds) {
  return Duration(microseconds: microseconds.round());
}

double _percentileDouble(List<double> sortedValues, double percentile) {
  return sortedValues[_percentileIndex(sortedValues.length, percentile)];
}

int _percentileInt(List<int> sortedValues, double percentile) {
  return sortedValues[_percentileIndex(sortedValues.length, percentile)];
}

bool _approximatelyEqual(double left, double right, [double epsilon = 1e-6]) {
  return (left - right).abs() <= epsilon;
}

int _percentileIndex(int length, double percentile) {
  final rawIndex = (length * percentile).ceil() - 1;
  return math.max(0, math.min(length - 1, rawIndex));
}

Rect _rectForScissor(LoveScissorRect scissor) {
  return Rect.fromLTWH(scissor.x, scissor.y, scissor.width, scissor.height);
}

void _buildEllipsePointPath(
  Path path,
  double centerX,
  double centerY,
  double radiusX,
  double radiusY,
  int requestedPoints,
) {
  final points = math.max(requestedPoints, 1);
  final angleStep = math.pi * 2 / points;
  path
    ..reset()
    ..moveTo(centerX + radiusX, centerY);
  for (var index = 1; index < points; index++) {
    final angle = angleStep * index;
    path.lineTo(
      centerX + radiusX * math.cos(angle),
      centerY + radiusY * math.sin(angle),
    );
  }
  path.close();
}

void _buildArcPointPath(Path path, LoveArcCommand arc, int pointCount) {
  final angleStep = (arc.angle2 - arc.angle1) / pointCount;
  if (arc.arcMode == LoveGraphicsArcMode.pie) {
    path.moveTo(arc.x, arc.y);
    path.lineTo(
      arc.x + arc.radius * math.cos(arc.angle1),
      arc.y + arc.radius * math.sin(arc.angle1),
    );
  } else {
    path.moveTo(
      arc.x + arc.radius * math.cos(arc.angle1),
      arc.y + arc.radius * math.sin(arc.angle1),
    );
  }
  for (var index = 1; index <= pointCount; index++) {
    final angle = arc.angle1 + angleStep * index;
    path.lineTo(
      arc.x + arc.radius * math.cos(angle),
      arc.y + arc.radius * math.sin(angle),
    );
  }
  if (arc.arcMode != LoveGraphicsArcMode.open ||
      arc.drawMode == LoveGraphicsDrawMode.fill) {
    path.close();
  }
}

bool _drawRoughCircleStroke(
  Canvas canvas,
  LoveCircleCommand circle,
  Paint paint,
) {
  if (!loveCanvasUsesRoughCurveTessellation ||
      circle.mode != LoveGraphicsDrawMode.line ||
      circle.lineStyle != LoveGraphicsLineStyle.rough ||
      circle.shader != null ||
      circle.radius <= 0 ||
      circle.lineWidth <= 0) {
    return false;
  }
  final pointCount =
      circle.pointCount ??
      math.max(
        8,
        math
            .sqrt(
              circle.radius * 20 * _loveTransformPixelScale(circle.transform),
            )
            .floor(),
      );
  if (pointCount < 3) {
    return false;
  }

  // LOVE chooses a transform-aware point count and strokes the generated
  // polygon. Avoid Canvas.drawCircle's analytically smooth rough outline while
  // retaining a single centerline path for inexpensive Canvas rasterization.
  final path = _loveUnitCirclePath(pointCount);
  canvas.save();
  canvas.translate(circle.x, circle.y);
  canvas.scale(circle.radius, circle.radius);
  paint.strokeWidth = circle.lineWidth / circle.radius;
  canvas.drawPath(path, paint);
  canvas.restore();
  return true;
}

Path _loveUnitCirclePath(int pointCount) {
  final cached = _loveUnitCirclePathCache[pointCount];
  if (cached != null) {
    return cached;
  }
  if (_loveUnitCirclePathCache.length >= 128) {
    _loveUnitCirclePathCache.clear();
  }
  final path = Path()..moveTo(1, 0);
  for (var index = 1; index < pointCount; index++) {
    final angle = math.pi * 2 * index / pointCount;
    path.lineTo(math.cos(angle), math.sin(angle));
  }
  path.close();
  _loveUnitCirclePathCache[pointCount] = path;
  return path;
}

Path _loveUnitArcPath(int steps, double sweep) {
  final pathsForSteps = _loveUnitArcPathCache[steps];
  final cached = pathsForSteps?[sweep];
  if (cached != null) {
    return cached;
  }
  if (_loveUnitArcPathCacheEntries >= 128) {
    _loveUnitArcPathCache.clear();
    _loveUnitArcPathCacheEntries = 0;
  }
  final path = Path()..moveTo(1, 0);
  for (var index = 1; index <= steps; index++) {
    final angle = sweep * index / steps;
    path.lineTo(math.cos(angle), math.sin(angle));
  }
  final target = _loveUnitArcPathCache.putIfAbsent(
    steps,
    () => <double, Path>{},
  );
  target[sweep] = path;
  _loveUnitArcPathCacheEntries++;
  return path;
}

bool _drawRoughOpenArcStroke(Canvas canvas, LoveArcCommand arc, Paint paint) {
  if (!loveCanvasUsesRoughCurveTessellation ||
      arc.drawMode != LoveGraphicsDrawMode.line ||
      arc.arcMode != LoveGraphicsArcMode.open ||
      arc.lineStyle != LoveGraphicsLineStyle.rough ||
      arc.lineJoin != LoveGraphicsLineJoin.miter ||
      arc.shader != null ||
      arc.radius <= 0 ||
      arc.lineWidth <= 0) {
    return false;
  }
  var sweep = arc.angle2 - arc.angle1;
  if (sweep.abs() > math.pi * 2) {
    sweep = sweep.sign * math.pi * 2;
  }
  final automaticEllipsePoints = math.max(
    8,
    math
        .sqrt(arc.radius * 20 * _loveTransformPixelScale(arc.transform))
        .floor(),
  );
  final automaticSteps = sweep.abs() < math.pi * 2
      ? (automaticEllipsePoints * sweep.abs() / (math.pi * 2) + 0.5).floor()
      : automaticEllipsePoints;
  final steps = arc.pointCount ?? automaticSteps;
  if (sweep == 0 || steps <= 0) {
    return false;
  }

  final path = _loveUnitArcPath(steps, sweep);
  canvas.save();
  canvas.translate(arc.x, arc.y);
  canvas.rotate(arc.angle1);
  canvas.scale(arc.radius, arc.radius);
  paint.strokeWidth = arc.lineWidth / arc.radius;
  canvas.drawPath(path, paint);
  canvas.restore();
  return true;
}

double _loveTransformPixelScale(vm.Matrix4 transform) {
  final matrix = transform.storage;
  final scaleX = math.sqrt(matrix[0] * matrix[0] + matrix[1] * matrix[1]);
  final scaleY = math.sqrt(matrix[4] * matrix[4] + matrix[5] * matrix[5]);
  final scale = (scaleX + scaleY) * 0.5;
  return scale.isFinite && scale > 1e-6 ? scale : 1;
}

void _buildRoundedRectanglePointPath(Path path, LoveRectangleCommand command) {
  var radiusX = command.cornerRadiusX;
  var radiusY = command.cornerRadiusY;
  final meanRadius =
      (math.min(radiusX, (command.width * 0.5).abs()) +
          math.min(radiusY, (command.height * 0.5).abs())) *
      0.5;
  final automaticPointCount = math.max(
    math
        .sqrt(meanRadius * 20 * _loveTransformPixelScale(command.transform))
        .floor(),
    8,
  );
  final pointsPerCorner = math.max(
    (command.pointCount ?? automaticPointCount) ~/ 4,
    1,
  );
  if (command.width >= 0.02) {
    radiusX = math.min(radiusX, command.width * 0.5 - 0.01);
  }
  if (command.height >= 0.02) {
    radiusY = math.min(radiusY, command.height * 0.5 - 0.01);
  }
  final angleStep = (math.pi * 0.5) / (pointsPerCorner + 1);
  path.reset();
  var first = true;

  void addCorner(double centerX, double centerY, double startAngle) {
    for (var index = 0; index <= pointsPerCorner + 1; index++) {
      final angle = startAngle + angleStep * index;
      final x = centerX + math.cos(angle) * radiusX;
      final y = centerY + math.sin(angle) * radiusY;
      if (first) {
        path.moveTo(x, y);
        first = false;
      } else {
        path.lineTo(x, y);
      }
    }
  }

  addCorner(command.x + radiusX, command.y + radiusY, math.pi);
  addCorner(
    command.x + command.width - radiusX,
    command.y + radiusY,
    math.pi * 1.5,
  );
  addCorner(
    command.x + command.width - radiusX,
    command.y + command.height - radiusY,
    0,
  );
  addCorner(
    command.x + radiusX,
    command.y + command.height - radiusY,
    math.pi * 0.5,
  );
  path.close();
}

void _paintRoundedRectangleRoughRuns(
  Canvas canvas,
  LoveRectangleCommand command,
) {
  if (command.mode != LoveGraphicsDrawMode.line ||
      command.lineStyle != LoveGraphicsLineStyle.rough ||
      (command.lineWidth - 1).abs() > 1e-6) {
    return;
  }
  final matrix = command.transform.storage;
  if ((matrix[0] - 1).abs() > 1e-6 ||
      matrix[1].abs() > 1e-6 ||
      matrix[4].abs() > 1e-6 ||
      (matrix[5] - 1).abs() > 1e-6 ||
      (matrix[12] - matrix[12].round()).abs() > 1e-6 ||
      (matrix[13] - matrix[13].round()).abs() > 1e-6) {
    return;
  }
  if ((command.x - command.x.round()).abs() > 1e-6 ||
      (command.y - command.y.round()).abs() > 1e-6 ||
      (command.width - command.width.round()).abs() > 1e-6 ||
      (command.height - command.height.round()).abs() > 1e-6) {
    return;
  }

  var radiusX = command.cornerRadiusX;
  var radiusY = command.cornerRadiusY;
  if (command.width >= 0.02) {
    radiusX = math.min(radiusX, command.width * 0.5 - 0.01);
  }
  if (command.height >= 0.02) {
    radiusY = math.min(radiusY, command.height * 0.5 - 0.01);
  }
  final horizontalLength = command.width - radiusX * 2;
  final verticalLength = command.height - radiusY * 2;
  if (horizontalLength <= 0 || verticalLength <= 0) return;

  final paint = _lovePointsPaint
    ..color = _toFlutterColor(command.color)
    ..isAntiAlias = false;
  canvas.drawRect(
    Rect.fromLTWH(command.x + radiusX, command.y - 1, horizontalLength, 1),
    paint,
  );
  canvas.drawRect(
    Rect.fromLTWH(
      command.x + radiusX,
      command.y + command.height - 1,
      horizontalLength,
      1,
    ),
    paint,
  );
  canvas.drawRect(
    Rect.fromLTWH(command.x - 1, command.y + radiusY, 1, verticalLength),
    paint,
  );
  canvas.drawRect(
    Rect.fromLTWH(
      command.x + command.width - 1,
      command.y + radiusY,
      1,
      verticalLength,
    ),
    paint,
  );
}

void _renderRecordedCommand(
  Canvas canvas,
  LoveDrawCommand command, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  stats?.renderedCommands++;
  canvas.save();
  final scissor = command.scissor;
  if (scissor != null) {
    canvas.clipRect(_rectForScissor(scissor));
  }
  final layerPaint = _layerPaintForCommand(command);
  final shaderLayerPaint = _shaderLayerPaintForCommand(command);
  final radialGradientMaskPaint = _radialGradientMaskPaintForCommand(command);
  if (layerPaint != null) {
    stats?.commandBlendLayers++;
    canvas.saveLayer(null, layerPaint);
  }
  if (shaderLayerPaint != null) {
    stats?.commandShaderLayers++;
    canvas.saveLayer(null, shaderLayerPaint);
  }
  if (radialGradientMaskPaint != null) {
    stats?.commandRadialMaskLayers++;
    canvas.saveLayer(null, _loveEmptyLayerPaint);
  }
  canvas.save();
  if (command case final LoveLineCommand line) {
    if (_loveCanvasRoughLinePixelSnap) {
      final snapAxes = loveRoughLinePixelSnapAxes(
        line.lineStyle,
        line.lineWidth,
        line.points,
        line.transform,
      );
      canvas.translate(
        snapAxes & loveRoughLinePixelSnapX == 0 ? 0 : -0.5,
        snapAxes & loveRoughLinePixelSnapY == 0 ? 0 : -0.5,
      );
    }
  }
  canvas.transform(command.transform.storage);

  switch (command) {
    case final LoveColorClearCommand clear:
      canvas.drawRect(
        Rect.fromLTWH(-1000000, -1000000, 2000000, 2000000),
        _loveClearPaint..color = _toFlutterColor(clear.color),
      );
    case LoveStencilClearCommand():
      break;
    case final LoveParticleSystemCommand particleSystem:
      _renderParticleSystemCommand(canvas, particleSystem, stats: stats);
    case final LoveRectangleCommand rectangle:
      final paint = _configureShapePaint(
        _loveShapePaint,
        color: rectangle.color,
        style: _shapeStyle(rectangle.mode, rectangle.wireframe),
        lineWidth: rectangle.lineWidth,
        lineJoin: rectangle.lineJoin,
        lineStyle: rectangle.lineStyle,
        command: rectangle,
      );
      final rect = Rect.fromLTWH(
        rectangle.x,
        rectangle.y,
        rectangle.width,
        rectangle.height,
      );

      if (rectangle.cornerRadiusX > 0 && rectangle.cornerRadiusY > 0) {
        _buildRoundedRectanglePointPath(_lovePath, rectangle);
        canvas.drawPath(_lovePath, paint);
        _paintRoundedRectangleRoughRuns(canvas, rectangle);
      } else {
        canvas.drawRect(rect, paint);
      }
    case final LoveCircleCommand circle:
      final paint = _configureShapePaint(
        _loveShapePaint,
        color: circle.color,
        style: _shapeStyle(circle.mode, circle.wireframe),
        lineWidth: circle.lineWidth,
        lineJoin: circle.lineJoin,
        lineStyle: circle.lineStyle,
        command: circle,
      );
      if (_drawRoughCircleStroke(canvas, circle, paint)) {
        break;
      }
      if (circle.pointCount case final pointCount?) {
        _buildEllipsePointPath(
          _lovePath,
          circle.x,
          circle.y,
          circle.radius,
          circle.radius,
          pointCount,
        );
        canvas.drawPath(_lovePath, paint);
      } else {
        canvas.drawCircle(Offset(circle.x, circle.y), circle.radius, paint);
      }
    case final LoveLineCommand line:
      final paint = _configureShapePaint(
        _loveShapePaint,
        color: line.color,
        style: PaintingStyle.stroke,
        lineWidth: line.lineWidth,
        lineJoin: line.lineJoin,
        lineStyle: line.lineStyle,
        strokeCap: StrokeCap.round,
      );
      final path = _lovePath
        ..reset()
        ..moveTo(line.points.first.x, line.points.first.y);
      for (var i = 1; i < line.points.length; i++) {
        final point = line.points[i];
        path.lineTo(point.x, point.y);
      }
      canvas.drawPath(path, paint);
    case final LovePolygonCommand polygon:
      final paint = _configureShapePaint(
        _loveShapePaint,
        color: polygon.color,
        style: _shapeStyle(polygon.mode, polygon.wireframe),
        lineWidth: polygon.lineWidth,
        lineJoin: polygon.lineJoin,
        lineStyle: polygon.lineStyle,
        command: polygon,
      );
      final path = _lovePath
        ..reset()
        ..moveTo(polygon.points.first.x, polygon.points.first.y);
      for (var i = 1; i < polygon.points.length; i++) {
        final point = polygon.points[i];
        path.lineTo(point.x, point.y);
      }
      path.close();
      canvas.drawPath(path, paint);
    case final LovePointsCommand points:
      final paint = _lovePointsPaint
        ..isAntiAlias = _isAntiAliasForLove(points.lineStyle);
      final halfSize = points.pointSize / 2;
      final pointSize = points.pointSize;
      for (final point in points.points) {
        paint.color = _toFlutterColor(point.color ?? points.color);
        canvas.drawRect(
          Rect.fromLTWH(
            point.x - halfSize,
            point.y - halfSize,
            pointSize,
            pointSize,
          ),
          paint,
        );
      }
    case final LoveEllipseCommand ellipse:
      final paint = _configureShapePaint(
        _loveShapePaint,
        color: ellipse.color,
        style: _shapeStyle(ellipse.mode, ellipse.wireframe),
        lineWidth: ellipse.lineWidth,
        lineJoin: ellipse.lineJoin,
        lineStyle: ellipse.lineStyle,
        command: ellipse,
      );
      if (ellipse.pointCount case final pointCount?) {
        _buildEllipsePointPath(
          _lovePath,
          ellipse.x,
          ellipse.y,
          ellipse.radiusX,
          ellipse.radiusY,
          pointCount,
        );
        canvas.drawPath(_lovePath, paint);
      } else {
        canvas.drawOval(
          Rect.fromCenter(
            center: Offset(ellipse.x, ellipse.y),
            width: ellipse.radiusX * 2,
            height: ellipse.radiusY * 2,
          ),
          paint,
        );
      }
    case final LoveArcCommand arc:
      final paint = _configureShapePaint(
        _loveShapePaint,
        color: arc.color,
        style: _shapeStyle(arc.drawMode, arc.wireframe),
        lineWidth: arc.lineWidth,
        lineJoin: arc.lineJoin,
        lineStyle: arc.lineStyle,
        command: arc,
      );
      if (_drawRoughOpenArcStroke(canvas, arc, paint)) {
        break;
      }
      final rect = Rect.fromCircle(
        center: Offset(arc.x, arc.y),
        radius: arc.radius,
      );
      final sweepAngle = arc.angle2 - arc.angle1;
      final path = _lovePath..reset();

      if (arc.pointCount case final pointCount?) {
        if (pointCount <= 0 || sweepAngle == 0) {
          break;
        }
        if (sweepAngle.abs() >= math.pi * 2) {
          _buildEllipsePointPath(
            path,
            arc.x,
            arc.y,
            arc.radius,
            arc.radius,
            pointCount,
          );
        } else {
          _buildArcPointPath(path, arc, pointCount);
        }
        canvas.drawPath(path, paint);
        break;
      }

      switch (arc.arcMode) {
        case LoveGraphicsArcMode.open:
          path.addArc(rect, arc.angle1, sweepAngle);
        case LoveGraphicsArcMode.closed:
          path.arcTo(rect, arc.angle1, sweepAngle, true);
          path.close();
        case LoveGraphicsArcMode.pie:
          path.moveTo(arc.x, arc.y);
          path.arcTo(rect, arc.angle1, sweepAngle, false);
          path.close();
      }

      canvas.drawPath(path, paint);
    case final LoveTextCommand text:
      final wrapWidth = text.limit != null && text.limit! > 0
          ? text.limit!
          : null;
      canvas.transform(text.textTransform.storage);
      if (!_paintLoveGlyphAtlas(
        canvas,
        spans: text.spans,
        baseColor: text.color,
        font: text.font,
        align: text.align,
        wrapWidth: wrapWidth,
        stats: stats,
      )) {
        final painter = _textPainterForSpans(
          spans: text.spans,
          baseColor: text.color,
          font: text.font,
          align: text.align,
          wrapWidth: wrapWidth,
          stats: stats,
        );
        _paintLoveTextPainter(canvas, painter);
      }
    case final LoveTextObjectCommand text:
      _renderTextObjectCommand(canvas, text, stats: stats);
    case final LoveImageCommand image:
      _renderImageCommand(canvas, image, stats: stats);
    case LoveVideoCommand():
      break;
    case final LoveSpriteBatchCommand spriteBatch:
      _renderSpriteBatchCommand(canvas, spriteBatch, stats: stats);
    case final LoveMeshCommand mesh:
      _renderMeshCommand(canvas, mesh, stats: stats);
  }

  canvas.restore();
  if (radialGradientMaskPaint != null) {
    canvas.drawPaint(radialGradientMaskPaint);
    canvas.restore();
  }
  if (shaderLayerPaint != null) {
    canvas.restore();
  }
  if (layerPaint != null) {
    canvas.restore();
  }
  canvas.restore();
}

void _renderTextObjectCommand(
  Canvas canvas,
  LoveTextObjectCommand text, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  for (final entry in text.textObject.entries) {
    if (entry.spans.isEmpty) {
      continue;
    }

    final wrapWidth = entry.wrapLimit != null && entry.wrapLimit! > 0
        ? entry.wrapLimit!
        : null;
    canvas.save();
    canvas.transform(text.drawTransform.storage);
    canvas.transform(entry.transform.storage);
    if (!_paintLoveGlyphAtlas(
      canvas,
      spans: entry.spans,
      baseColor: text.color,
      font: text.textObject.font,
      align: entry.align,
      wrapWidth: wrapWidth,
      stats: stats,
    )) {
      final painter = _textPainterForSpans(
        spans: entry.spans,
        baseColor: text.color,
        font: text.textObject.font,
        align: entry.align,
        wrapWidth: wrapWidth,
        stats: stats,
      );
      _paintLoveTextPainter(canvas, painter);
    }
    canvas.restore();
  }
}

bool _paintLoveGlyphAtlas(
  Canvas canvas, {
  required List<LoveTextSpan> spans,
  required LoveColor baseColor,
  required LoveFont font,
  required String align,
  required double? wrapWidth,
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final atlas = font.glyphAtlas;
  final rawImage = atlas?.image.nativeImage;
  if (!loveFreeTypeGlyphAtlasEnabled ||
      atlas == null ||
      rawImage is! ui.Image ||
      wrapWidth != null ||
      align != 'left' ||
      font.fallbacks.isNotEmpty) {
    return false;
  }

  final segments = spans
      .map(
        (segment) => _LoveTextPainterSegmentKey(
          text: segment.text,
          colorArgb: _toFlutterColor(
            baseColor.modulate(segment.color ?? LoveColor.white),
          ).toARGB32(),
        ),
      )
      .toList(growable: false);
  final cacheKey = _LoveGlyphAtlasLayoutCacheKey(
    atlasIdentity: identityHashCode(atlas),
    baseline: font.baseline,
    height: font.height,
    lineHeight: font.lineHeight,
    dpiScale: font.dpiScale,
    glyphKerningsIdentity: identityHashCode(font.glyphKernings),
    segments: segments,
  );
  var layout = _loveGlyphAtlasLayoutCache.remove(cacheKey);
  if (layout == null) {
    layout = _buildLoveGlyphAtlasLayout(
      atlas: atlas,
      font: font,
      segments: segments,
    );
    if (layout == null) {
      return false;
    }
  }
  _loveGlyphAtlasLayoutCache[cacheKey] = layout;
  if (_loveGlyphAtlasLayoutCache.length > _loveGlyphAtlasLayoutCacheCapacity) {
    _loveGlyphAtlasLayoutCache.remove(_loveGlyphAtlasLayoutCache.keys.first);
  }

  if (layout.rects.isNotEmpty) {
    stats?.atlasBatchCommands++;
    stats?.atlasBatchItems += layout.rects.length;
    canvas.drawAtlas(
      rawImage,
      layout.transforms,
      layout.rects,
      layout.colors,
      BlendMode.modulate,
      null,
      _loveImagePaint
        ..shader = null
        ..colorFilter = null
        ..filterQuality = _filterQualityForLove(atlas.image.filter),
    );
  }
  return true;
}

_LoveGlyphAtlasLayout? _buildLoveGlyphAtlasLayout({
  required LoveFontGlyphAtlas atlas,
  required LoveFont font,
  required List<_LoveTextPainterSegmentKey> segments,
}) {
  final transforms = <ui.RSTransform>[];
  final rects = <Rect>[];
  final colors = <Color>[];
  final dpiScale = font.dpiScale <= 0 ? 1.0 : font.dpiScale;
  final glyphScale = 1.0 / dpiScale;
  final baseline = font.baseline.roundToDouble();
  final lineAdvance = font.height * font.lineHeight;
  var penX = 0.0;
  var lineY = 0.0;
  int? previous;

  for (final segment in segments) {
    final color = Color(segment.colorArgb);
    for (final codepoint in segment.text.runes) {
      if (codepoint == 0x0d) {
        continue;
      }
      if (codepoint == 0x0a) {
        penX = 0;
        lineY += lineAdvance;
        previous = null;
        continue;
      }
      final glyph = atlas.glyphs[codepoint];
      if (glyph == null) {
        return null;
      }
      if (previous != null) {
        penX += font.getKerning(previous, codepoint);
      }
      if (glyph.width > 0 && glyph.height > 0) {
        final quad = loveFontAtlasGlyphQuad(
          atlas: atlas,
          glyph: glyph,
          penX: penX,
          lineY: lineY,
          baseline: baseline,
          dpiScale: dpiScale,
        );
        transforms.add(
          ui.RSTransform.fromComponents(
            rotation: 0,
            scale: glyphScale,
            anchorX: 0,
            anchorY: 0,
            translateX: quad.left,
            translateY: quad.top,
          ),
        );
        rects.add(
          Rect.fromLTWH(
            quad.sourceX,
            quad.sourceY,
            quad.sourceWidth,
            quad.sourceHeight,
          ),
        );
        colors.add(color);
      }
      penX += glyph.advance * glyphScale;
      previous = codepoint;
    }
  }

  return _LoveGlyphAtlasLayout(
    transforms: List<ui.RSTransform>.unmodifiable(transforms),
    rects: List<Rect>.unmodifiable(rects),
    colors: List<Color>.unmodifiable(colors),
  );
}

void _paintLoveTextPainter(Canvas canvas, TextPainter painter) {
  final horizontalScale = _loveTextHorizontalScales[painter] ?? 1.0;
  if ((horizontalScale - 1.0).abs() > 1e-9) {
    canvas.scale(horizontalScale, 1.0);
  }
  painter.paint(canvas, Offset.zero);
}

TextPainter _textPainterForSpans({
  required List<LoveTextSpan> spans,
  required LoveColor baseColor,
  required LoveFont font,
  required String align,
  required double? wrapWidth,
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final resolvedWrapWidth = wrapWidth != null && wrapWidth > 0
      ? wrapWidth
      : null;
  final textAlign = _textAlignForLove(align);
  final family = font.family ?? 'monospace';
  final segments = spans
      .map(
        (segment) => _LoveTextPainterSegmentKey(
          text: segment.text,
          colorArgb: _toFlutterColor(
            baseColor.modulate(segment.color ?? LoveColor.white),
          ).toARGB32(),
        ),
      )
      .toList(growable: false);
  final cacheKey = _LoveTextPainterCacheKey(
    family: family,
    size: font.size,
    lineHeight: font.lineHeight,
    hinting: font.hinting,
    dpiScale: font.dpiScale,
    glyphAdvancesIdentity: identityHashCode(font.glyphAdvances),
    glyphKerningsIdentity: identityHashCode(font.glyphKernings),
    align: textAlign,
    wrapWidth: resolvedWrapWidth,
    segments: segments,
  );
  final cached = _loveTextPainterCache.remove(cacheKey);
  if (cached != null) {
    stats?.textPainterCacheHits++;
    _loveTextPainterCache[cacheKey] = cached;
    return cached;
  }
  stats?.textPainterCacheMisses++;
  final layoutStopwatch = Stopwatch()..start();

  final painter =
      TextPainter(
        text: TextSpan(
          children: segments
              .map(
                (segment) => TextSpan(
                  text: segment.text,
                  style: TextStyle(
                    color: Color(segment.colorArgb),
                    fontSize: font.size,
                    height: font.lineHeight,
                    fontFamily: family,
                  ),
                ),
              )
              .toList(growable: false),
        ),
        textDirection: TextDirection.ltr,
        textAlign: textAlign,
        maxLines: null,
      )..layout(
        minWidth: resolvedWrapWidth ?? 0.0,
        maxWidth: resolvedWrapWidth ?? double.infinity,
      );
  if (_loveUseFreeTypeTextSpacing &&
      resolvedWrapWidth == null &&
      font.dataType == LoveFont.trueTypeFontType &&
      font.family != null &&
      painter.width > 0) {
    final plainText = segments.map((segment) => segment.text).join();
    final targetWidth = font.measureWidth(plainText);
    if (targetWidth > 0) {
      _loveTextHorizontalScales[painter] = targetWidth / painter.width;
    }
  }
  layoutStopwatch.stop();
  stats?.textLayoutMicros += layoutStopwatch.elapsedMicroseconds;
  _loveTextPainterCache[cacheKey] = painter;
  if (_loveTextPainterCache.length > _loveTextPainterCacheCapacity) {
    final eldestKey = _loveTextPainterCache.keys.first;
    _loveTextPainterCache.remove(eldestKey)?.dispose();
  }
  return painter;
}

class _LoveTextPainterSegmentKey {
  const _LoveTextPainterSegmentKey({
    required this.text,
    required this.colorArgb,
  });

  final String text;
  final int colorArgb;

  @override
  bool operator ==(Object other) {
    return other is _LoveTextPainterSegmentKey &&
        other.text == text &&
        other.colorArgb == colorArgb;
  }

  @override
  int get hashCode => Object.hash(text, colorArgb);
}

class _LoveGlyphAtlasLayout {
  const _LoveGlyphAtlasLayout({
    required this.transforms,
    required this.rects,
    required this.colors,
  });

  final List<ui.RSTransform> transforms;
  final List<Rect> rects;
  final List<Color> colors;
}

class _LoveGlyphAtlasLayoutCacheKey {
  const _LoveGlyphAtlasLayoutCacheKey({
    required this.atlasIdentity,
    required this.baseline,
    required this.height,
    required this.lineHeight,
    required this.dpiScale,
    required this.glyphKerningsIdentity,
    required this.segments,
  });

  final int atlasIdentity;
  final double baseline;
  final double height;
  final double lineHeight;
  final double dpiScale;
  final int glyphKerningsIdentity;
  final List<_LoveTextPainterSegmentKey> segments;

  @override
  bool operator ==(Object other) {
    return other is _LoveGlyphAtlasLayoutCacheKey &&
        other.atlasIdentity == atlasIdentity &&
        other.baseline == baseline &&
        other.height == height &&
        other.lineHeight == lineHeight &&
        other.dpiScale == dpiScale &&
        other.glyphKerningsIdentity == glyphKerningsIdentity &&
        _listEquals(other.segments, segments);
  }

  @override
  int get hashCode => Object.hash(
    atlasIdentity,
    baseline,
    height,
    lineHeight,
    dpiScale,
    glyphKerningsIdentity,
    Object.hashAll(segments),
  );
}

class _LoveTextPainterCacheKey {
  const _LoveTextPainterCacheKey({
    required this.family,
    required this.size,
    required this.lineHeight,
    required this.hinting,
    required this.dpiScale,
    required this.glyphAdvancesIdentity,
    required this.glyphKerningsIdentity,
    required this.align,
    required this.wrapWidth,
    required this.segments,
  });

  final String family;
  final double size;
  final double lineHeight;
  final String hinting;
  final double dpiScale;
  final int glyphAdvancesIdentity;
  final int glyphKerningsIdentity;
  final TextAlign align;
  final double? wrapWidth;
  final List<_LoveTextPainterSegmentKey> segments;

  @override
  bool operator ==(Object other) {
    return other is _LoveTextPainterCacheKey &&
        other.family == family &&
        other.size == size &&
        other.lineHeight == lineHeight &&
        other.hinting == hinting &&
        other.dpiScale == dpiScale &&
        other.glyphAdvancesIdentity == glyphAdvancesIdentity &&
        other.glyphKerningsIdentity == glyphKerningsIdentity &&
        other.align == align &&
        other.wrapWidth == wrapWidth &&
        _listEquals(other.segments, segments);
  }

  @override
  int get hashCode => Object.hash(
    family,
    size,
    lineHeight,
    hinting,
    dpiScale,
    glyphAdvancesIdentity,
    glyphKerningsIdentity,
    align,
    wrapWidth,
    Object.hashAll(segments),
  );
}

bool _listEquals<T>(List<T> left, List<T> right) {
  if (identical(left, right)) {
    return true;
  }
  if (left.length != right.length) {
    return false;
  }
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) {
      return false;
    }
  }
  return true;
}

class _FlameAtlasBatchEntrySpec {
  const _FlameAtlasBatchEntrySpec({
    required this.transform,
    required this.tint,
    this.quad,
    this.layer,
  });

  final vm.Matrix4 transform;
  final LoveColor tint;
  final LoveQuad? quad;
  final int? layer;
}

class _FlameAtlasBatchItem {
  const _FlameAtlasBatchItem({
    required this.source,
    required this.transform,
    required this.color,
  });

  final Rect source;
  final ui.RSTransform transform;
  final Color color;
}

class _FlameAtlasBatchPlan {
  const _FlameAtlasBatchPlan({
    required this.atlas,
    required this.filterQuality,
    required this.items,
  });

  final ui.Image atlas;
  final FilterQuality filterQuality;
  final List<_FlameAtlasBatchItem> items;
}

void _renderImageCommand(
  Canvas canvas,
  LoveImageCommand image, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  _renderResolvedImage(
    canvas,
    command: image,
    image: image.image,
    quad: image.quad,
    layer: image.layer,
    drawTransform: image.drawTransform,
    tint: image.color.clamped(),
    stats: stats,
  );
}

void _renderSpriteBatchCommand(
  Canvas canvas,
  LoveSpriteBatchCommand spriteBatchCommand, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final entries = spriteBatchCommand.spriteBatch.spritesToDraw();
  if (entries.isEmpty) {
    return;
  }

  canvas.save();
  canvas.transform(spriteBatchCommand.drawTransform.storage);
  final atlasBatchPlan =
      spriteBatchCommand.spriteBatch.attachedAttributes.isEmpty
      ? _flameAtlasBatchPlan(
          command: spriteBatchCommand,
          image: spriteBatchCommand.spriteBatch.texture,
          entries: entries
              .map(
                (entry) => _FlameAtlasBatchEntrySpec(
                  transform: entry.transform,
                  quad: entry.quad,
                  layer: entry.layer,
                  tint: entry.color == null
                      ? spriteBatchCommand.color
                      : spriteBatchCommand.color.modulate(entry.color!),
                ),
              )
              .toList(growable: false),
        )
      : null;
  if (atlasBatchPlan != null) {
    _renderFlameAtlasBatch(canvas, atlasBatchPlan, stats: stats);
    canvas.restore();
    return;
  }

  for (final entry in entries) {
    _renderResolvedImage(
      canvas,
      command: spriteBatchCommand,
      image: spriteBatchCommand.spriteBatch.texture,
      quad: entry.quad,
      layer: entry.layer,
      drawTransform: entry.transform,
      tint: entry.color == null
          ? spriteBatchCommand.color
          : spriteBatchCommand.color.modulate(entry.color!),
      stats: stats,
    );
  }
  canvas.restore();
}

void _renderParticleSystemCommand(
  Canvas canvas,
  LoveParticleSystemCommand particleSystemCommand, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final particles = particleSystemCommand.particleSystem.particles;
  if (particles.isEmpty) {
    return;
  }

  canvas.save();
  canvas.transform(particleSystemCommand.drawTransform.storage);
  final atlasBatchPlan = _flameAtlasBatchPlan(
    command: particleSystemCommand,
    image: particleSystemCommand.particleSystem.texture,
    entries: particles
        .map(
          (particle) => _FlameAtlasBatchEntrySpec(
            transform: particle.transform,
            quad: particle.quad,
            tint: particleSystemCommand.color.modulate(particle.color),
          ),
        )
        .toList(growable: false),
  );
  if (atlasBatchPlan != null) {
    _renderFlameAtlasBatch(canvas, atlasBatchPlan, stats: stats);
    canvas.restore();
    return;
  }

  for (final particle in particles) {
    _renderResolvedImage(
      canvas,
      command: particleSystemCommand,
      image: particleSystemCommand.particleSystem.texture,
      quad: particle.quad,
      drawTransform: particle.transform,
      tint: particleSystemCommand.color.modulate(particle.color),
      stats: stats,
    );
  }
  canvas.restore();
}

_FlameAtlasBatchPlan? _flameAtlasBatchPlan({
  required LoveDrawCommand command,
  required LoveImage image,
  required List<_FlameAtlasBatchEntrySpec> entries,
}) {
  if (entries.isEmpty || image.textureType != '2d') {
    return null;
  }
  if (_radialGradientImageOverlayPaintForCommand(command) != null) {
    return null;
  }

  ui.Image? atlas;
  FilterQuality? filterQuality;
  final items = <_FlameAtlasBatchItem>[];
  for (final entry in entries) {
    final resolvedImage = resolveDrawableImageForLayer(
      image,
      layer: entry.layer,
    );
    if (resolvedImage == null || resolvedImage is LoveCanvasSnapshot) {
      return null;
    }
    final rawImage = resolvedImage.nativeImage;
    // Some LOVE images keep imageData rendering enabled for parity, but if a
    // decoded ui.Image is also available we can still batch them efficiently.
    if (rawImage is! ui.Image) {
      return null;
    }
    if (_registeredFragmentPaintForCommand(
          command,
          sourceImage: resolvedImage,
        ) !=
        null) {
      return null;
    }

    final batchTransform = _flameAtlasBatchTransform(entry.transform);
    if (batchTransform == null) {
      return null;
    }

    final sourceRect = entry.quad == null
        ? Rect.fromLTWH(
            0,
            0,
            resolvedImage.width.toDouble(),
            resolvedImage.height.toDouble(),
          )
        : Rect.fromLTWH(
            entry.quad!.x,
            entry.quad!.y,
            entry.quad!.width,
            entry.quad!.height,
          );
    if (sourceRect.isEmpty) {
      continue;
    }

    final resolvedFilterQuality = _filterQualityForImage(resolvedImage);
    if (atlas == null) {
      atlas = rawImage;
      filterQuality = resolvedFilterQuality;
    } else if (!identical(atlas, rawImage) ||
        filterQuality != resolvedFilterQuality) {
      return null;
    }

    items.add(
      _FlameAtlasBatchItem(
        source: sourceRect,
        transform: batchTransform,
        color: _toFlutterColor(entry.tint),
      ),
    );
  }

  if (atlas == null || filterQuality == null || items.isEmpty) {
    return null;
  }

  return _FlameAtlasBatchPlan(
    atlas: atlas,
    filterQuality: filterQuality,
    items: items,
  );
}

ui.RSTransform? _flameAtlasBatchTransform(vm.Matrix4 matrix) {
  final storage = matrix.storage;
  if (storage[2] != 0 ||
      storage[3] != 0 ||
      storage[6] != 0 ||
      storage[7] != 0 ||
      storage[8] != 0 ||
      storage[9] != 0 ||
      storage[10] != 1 ||
      storage[11] != 0 ||
      storage[14] != 0 ||
      storage[15] != 1) {
    return null;
  }

  final a = storage[0];
  final b = storage[1];
  final c = storage[4];
  final d = storage[5];
  if (!_approximatelyEqual(c, -b) || !_approximatelyEqual(d, a)) {
    return null;
  }

  final scale = math.sqrt((a * a) + (b * b));
  if (scale <= 1e-9 || (a * d) - (b * c) <= 0) {
    return null;
  }

  return ui.RSTransform(a, b, storage[12], storage[13]);
}

void _renderFlameAtlasBatch(
  Canvas canvas,
  _FlameAtlasBatchPlan batch, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final spriteBatch = _flameAtlasSpriteBatchCache.putIfAbsent(
    batch.atlas,
    () => SpriteBatch(batch.atlas, defaultBlendMode: BlendMode.modulate),
  );
  spriteBatch.clear();
  for (final item in batch.items) {
    spriteBatch.addTransform(
      source: item.source,
      transform: item.transform,
      color: item.color,
    );
  }

  stats?.atlasBatchCommands++;
  stats?.atlasBatchItems += batch.items.length;
  spriteBatch.render(
    canvas,
    paint: _loveImagePaint
      ..shader = null
      ..colorFilter = null
      ..filterQuality = batch.filterQuality,
  );
  spriteBatch.clear();
}

bool _drawStraightAlphaImage(
  Canvas canvas, {
  required LoveDrawCommand command,
  required LoveImage image,
  required ui.Image nativeImage,
  required Rect sourceRect,
  required Rect destinationRect,
  required vm.Matrix4 drawTransform,
  required LoveColor tint,
}) {
  if (!loveCanvasUsesStraightAlphaTextures ||
      image.mipmapCount <= 1 ||
      image.mipmapFilter != LoveGraphicsFilterMode.linear ||
      image.filter.min != LoveGraphicsFilterMode.linear ||
      image.filter.mag != LoveGraphicsFilterMode.linear) {
    return false;
  }

  final commandMatrix = command.transform.storage;
  final drawMatrix = drawTransform.storage;
  final combined00 =
      commandMatrix[0] * drawMatrix[0] + commandMatrix[4] * drawMatrix[1];
  final combined10 =
      commandMatrix[1] * drawMatrix[0] + commandMatrix[5] * drawMatrix[1];
  final combined01 =
      commandMatrix[0] * drawMatrix[4] + commandMatrix[4] * drawMatrix[5];
  final combined11 =
      commandMatrix[1] * drawMatrix[4] + commandMatrix[5] * drawMatrix[5];
  final outputWidth =
      sourceRect.width *
      math.sqrt(combined00 * combined00 + combined10 * combined10);
  final outputHeight =
      sourceRect.height *
      math.sqrt(combined01 * combined01 + combined11 * combined11);
  if (math.max(outputWidth, outputHeight) <
          _loveStraightAlphaMinProjectedDimension ||
      outputWidth > _loveStraightAlphaRgbMaxDimension + 1e-6 ||
      outputHeight > _loveStraightAlphaRgbMaxDimension + 1e-6) {
    return false;
  }

  final binding = _loveStraightAlphaImageBindings[image];
  if (binding == null) {
    _prepareStraightAlphaImageBinding(image, nativeImage);
    return false;
  }
  if (outputWidth > binding.opaqueRgb.width + 1e-6 ||
      outputHeight > binding.opaqueRgb.height + 1e-6) {
    return false;
  }

  final shader = binding.shader;
  var floatIndex = 0;
  void write(double value) => shader.setFloat(floatIndex++, value);

  write(image.width.toDouble());
  write(image.height.toDouble());
  write(sourceRect.left);
  write(sourceRect.top);
  write(sourceRect.width);
  write(sourceRect.height);
  write(destinationRect.left);
  write(destinationRect.top);
  write(destinationRect.width);
  write(destinationRect.height);
  write(tint.r);
  write(tint.g);
  write(tint.b);
  write(tint.a);

  _loveStraightAlphaImagePaint.shader = shader;
  canvas.drawRect(destinationRect, _loveStraightAlphaImagePaint);
  return true;
}

void _prepareStraightAlphaImageBinding(LoveImage image, ui.Image nativeImage) {
  if (_pendingLoveStraightAlphaImageBindings.contains(image) ||
      _unsupportedLoveStraightAlphaImages.contains(image)) {
    return;
  }
  final imageData = image.imageData;
  if (imageData == null) {
    _unsupportedLoveStraightAlphaImages.add(image);
    return;
  }

  _pendingLoveStraightAlphaImageBindings.add(image);
  Future.wait<Object?>(<Future<Object?>>[
        _loadStraightAlphaImageProgram(),
        _decodeOpaqueRgbImage(image),
      ])
      .then((results) {
        final program = results[0];
        final opaqueRgb = results[1];
        if (program is! ui.FragmentProgram || opaqueRgb is! ui.Image) {
          _unsupportedLoveStraightAlphaImages.add(image);
          return;
        }
        final shader = program.fragmentShader();
        shader
          ..setImageSampler(0, opaqueRgb, filterQuality: FilterQuality.medium)
          ..setImageSampler(
            1,
            nativeImage,
            filterQuality: FilterQuality.medium,
          );
        _loveStraightAlphaImageBindings[image] = _LoveStraightAlphaImageBinding(
          opaqueRgb: opaqueRgb,
          shader: shader,
        );
      })
      .catchError((Object _) {
        _unsupportedLoveStraightAlphaImages.add(image);
      })
      .whenComplete(() {
        _pendingLoveStraightAlphaImageBindings.remove(image);
      });
}

Future<ui.FragmentProgram?> _loadStraightAlphaImageProgram() {
  final loaded = _loveStraightAlphaImageProgram;
  if (loaded != null) return Future<ui.FragmentProgram?>.value(loaded);
  return _loveStraightAlphaImageProgramFuture ??=
      _loadStraightAlphaImageProgramAsset();
}

Future<ui.FragmentProgram?> _loadStraightAlphaImageProgramAsset() async {
  try {
    final program = await ui.FragmentProgram.fromAsset(
      _loveStraightAlphaImageShaderAsset,
    );
    _loveStraightAlphaImageProgram = program;
    return program;
  } catch (_) {
    return null;
  }
}

Future<ui.Image?> _decodeOpaqueRgbImage(LoveImage image) async {
  final baseImageData = image.imageData;
  if (baseImageData == null) return null;
  LoveImageData imageData = baseImageData;
  final mipmaps = image.imageDataMipmaps;
  if (mipmaps != null) {
    for (final mipmap in mipmaps) {
      if (math.max(mipmap.width, mipmap.height) <=
          _loveStraightAlphaRgbMaxDimension) {
        imageData = mipmap;
        break;
      }
    }
  }
  final source = imageData.toRgbaBytes();
  var hasTransparency = false;
  for (var offset = 3; offset < source.length; offset += 4) {
    if (source[offset] != 255) {
      hasTransparency = true;
      break;
    }
  }
  if (!hasTransparency) return null;

  final opaque = Uint8List(source.length);
  for (var offset = 0; offset < source.length; offset += 4) {
    opaque[offset] = source[offset];
    opaque[offset + 1] = source[offset + 1];
    opaque[offset + 2] = source[offset + 2];
    opaque[offset + 3] = 255;
  }
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    opaque,
    imageData.width,
    imageData.height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}

void _renderResolvedImage(
  Canvas canvas, {
  required LoveDrawCommand command,
  required LoveImage image,
  required LoveQuad? quad,
  int? layer,
  required vm.Matrix4 drawTransform,
  required LoveColor tint,
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final resolvedImage = resolveDrawableImageForLayer(image, layer: layer);
  if (resolvedImage == null) {
    return;
  }

  final sourceRect = quad == null
      ? Rect.fromLTWH(
          0,
          0,
          resolvedImage.width.toDouble(),
          resolvedImage.height.toDouble(),
        )
      : Rect.fromLTWH(quad.x, quad.y, quad.width, quad.height);
  final destinationRect = Rect.fromLTWH(
    0,
    0,
    sourceRect.width,
    sourceRect.height,
  );

  canvas.save();
  canvas.transform(drawTransform.storage);
  final radialGradientOverlayPaint = _radialGradientImageOverlayPaintForCommand(
    command,
  );
  final registeredShaderPaint = _registeredFragmentPaintForCommand(
    command,
    sourceImage: resolvedImage,
  );
  if (radialGradientOverlayPaint != null) {
    stats?.imageRadialOverlayLayers++;
    canvas.saveLayer(destinationRect, _loveEmptyLayerPaint);
  }
  if (registeredShaderPaint != null) {
    canvas.drawRect(destinationRect, registeredShaderPaint);
    if (radialGradientOverlayPaint != null) {
      canvas.restore();
    }
    canvas.restore();
    return;
  }

  switch (resolvedImage) {
    case final LoveCanvasSnapshot snapshot:
      final picture = _pictureForCanvasSnapshot(snapshot);
      canvas.save();
      canvas.clipRect(destinationRect);
      canvas.translate(-sourceRect.left, -sourceRect.top);
      if (tint != LoveColor.white) {
        canvas.saveLayer(
          destinationRect,
          _loveImagePaint
            ..shader = null
            ..filterQuality = FilterQuality.low
            ..colorFilter = ColorFilter.mode(
              _toFlutterColor(tint),
              BlendMode.modulate,
            ),
        );
      }
      canvas.drawPicture(picture);
      if (tint != LoveColor.white) {
        canvas.restore();
      }
      canvas.restore();
    default:
      final rawImage = resolvedImage.nativeImage;
      final imageData = resolvedImage.imageData;
      final shouldRenderImageData =
          imageData != null &&
          (resolvedImage.preferImageDataRendering || rawImage is! ui.Image);
      if (shouldRenderImageData) {
        final resolvedImageData = imageData;
        final left = sourceRect.left.round();
        final top = sourceRect.top.round();
        final width = sourceRect.width.round();
        final height = sourceRect.height.round();

        for (var y = 0; y < height; y++) {
          for (var x = 0; x < width; x++) {
            final color = resolvedImageData.getPixel(left + x, top + y);
            final paint = _loveImageDataPaint
              ..shader = null
              ..colorFilter = null
              ..filterQuality = FilterQuality.none
              ..color = _toFlutterColor(_modulateLoveColor(color, tint));
            canvas.drawRect(
              Rect.fromLTWH(x.toDouble(), y.toDouble(), 1, 1),
              paint,
            );
          }
        }
      } else if (rawImage is ui.Image) {
        if (!_drawStraightAlphaImage(
          canvas,
          command: command,
          image: resolvedImage,
          nativeImage: rawImage,
          sourceRect: sourceRect,
          destinationRect: destinationRect,
          drawTransform: drawTransform,
          tint: tint,
        )) {
          final paint = _loveImagePaint
            ..shader = null
            ..filterQuality = _filterQualityForImage(resolvedImage)
            ..colorFilter = tint == LoveColor.white
                ? null
                : ColorFilter.mode(_toFlutterColor(tint), BlendMode.modulate);
          canvas.drawImageRect(rawImage, sourceRect, destinationRect, paint);
        }
      }
  }
  if (radialGradientOverlayPaint != null) {
    canvas.drawRect(destinationRect, radialGradientOverlayPaint);
    canvas.restore();
  }
  canvas.restore();
}

void _renderMeshCommand(
  Canvas canvas,
  LoveMeshCommand mesh, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final vertices = mesh.mesh.verticesForDraw();
  if (vertices.isEmpty || mesh.instanceCount <= 0) {
    return;
  }

  final combinedTransform = vm.Matrix4.copy(mesh.transform)
    ..multiply(mesh.drawTransform);
  final effectiveMode =
      mesh.mesh.drawMode == LoveMeshDrawMode.points ||
          mesh.cullMode == LoveGraphicsCullMode.none
      ? mesh.mesh.drawMode
      : LoveMeshDrawMode.triangles;
  final effectiveVertices =
      mesh.mesh.drawMode == LoveMeshDrawMode.points ||
          mesh.cullMode == LoveGraphicsCullMode.none
      ? vertices
      : _meshVerticesAfterCulling(mesh, vertices, combinedTransform);
  if (effectiveVertices.isEmpty) {
    return;
  }

  final meshBounds = _meshLocalBounds(effectiveVertices);
  final positions = Float32List(effectiveVertices.length * 2);
  final textureImage = _resolvedMeshTextureImage(mesh.mesh);
  if (mesh.wireframe || effectiveMode == LoveMeshDrawMode.points) {
    _renderSoftwareMeshCommand(
      canvas,
      mesh: mesh,
      effectiveMode: effectiveMode,
      effectiveVertices: effectiveVertices,
      meshBounds: meshBounds,
      textureImage: textureImage,
    );
    return;
  }
  final rawTextureImage = _resolvedMeshTextureNativeImage(textureImage);
  final texturedModulationColors = textureImage == null
      ? null
      : _texturedMeshModulationColors(mesh, effectiveVertices);
  final uniformTexturedTint = texturedModulationColors == null
      ? null
      : _uniformTexturedMeshTint(texturedModulationColors);
  final texturedVertexRgbTintColors =
      texturedModulationColors == null || uniformTexturedTint != null
      ? null
      : _texturedMeshRgbModulationColors(texturedModulationColors);
  final texturedVertexAlphaTintColors =
      texturedModulationColors == null || uniformTexturedTint != null
      ? null
      : _texturedMeshAlphaModulationColors(texturedModulationColors);
  if (textureImage != null && rawTextureImage is! ui.Image) {
    _renderSoftwareMeshCommand(
      canvas,
      mesh: mesh,
      effectiveMode: effectiveMode,
      effectiveVertices: effectiveVertices,
      meshBounds: meshBounds,
      textureImage: textureImage,
    );
    return;
  }

  canvas.transform(mesh.drawTransform.storage);
  final colors = rawTextureImage is ui.Image && textureImage != null
      ? null
      : Int32List(effectiveVertices.length);
  final textureCoordinates = rawTextureImage is ui.Image
      ? Float32List(effectiveVertices.length * 2)
      : null;
  for (var index = 0; index < effectiveVertices.length; index++) {
    final vertex = effectiveVertices[index];
    positions[index * 2] = vertex.x;
    positions[(index * 2) + 1] = vertex.y;
    if (colors != null) {
      colors[index] = _toFlutterColor(
        _modulateLoveColor(vertex.color, mesh.color),
      ).toARGB32();
    }
    if (textureCoordinates != null && textureImage != null) {
      textureCoordinates[index * 2] = vertex.u * textureImage.width;
      textureCoordinates[(index * 2) + 1] = vertex.v * textureImage.height;
    }
  }

  final uiVertices = ui.Vertices.raw(
    _vertexModeForLove(effectiveMode),
    positions,
    textureCoordinates: textureCoordinates,
    colors: colors,
  );
  final texturedRgbTintVertices = texturedVertexRgbTintColors == null
      ? null
      : ui.Vertices.raw(
          _vertexModeForLove(effectiveMode),
          positions,
          colors: texturedVertexRgbTintColors,
        );
  final texturedAlphaTintVertices = texturedVertexAlphaTintColors == null
      ? null
      : ui.Vertices.raw(
          _vertexModeForLove(effectiveMode),
          positions,
          colors: texturedVertexAlphaTintColors,
        );
  final paint = Paint()
    ..color = const Color(0xFFFFFFFF)
    ..style = mesh.wireframe ? PaintingStyle.stroke : PaintingStyle.fill
    ..strokeWidth = mesh.lineWidth
    ..strokeJoin = _strokeJoinForLove(mesh.lineJoin)
    ..isAntiAlias = _isAntiAliasForLove(mesh.lineStyle);
  final texturedRgbTintOverlayPaint =
      rawTextureImage is ui.Image &&
          uniformTexturedTint != null &&
          !_isWhiteRgb(uniformTexturedTint)
      ? (Paint()
          ..color = _toFlutterColor(
            LoveColor(
              uniformTexturedTint.r,
              uniformTexturedTint.g,
              uniformTexturedTint.b,
              1,
            ),
          )
          ..blendMode = BlendMode.modulate
          ..isAntiAlias = false)
      : null;
  final texturedAlphaTintOverlayPaint =
      rawTextureImage is ui.Image &&
          uniformTexturedTint != null &&
          uniformTexturedTint.a < 0.999999
      ? (Paint()
          ..color = _toFlutterColor(LoveColor(1, 1, 1, uniformTexturedTint.a))
          ..blendMode = BlendMode.dstIn
          ..isAntiAlias = false)
      : null;
  final texturedVertexRgbTintOverlayPaint = texturedRgbTintVertices == null
      ? null
      : (Paint()
          ..color = const Color(0xFFFFFFFF)
          ..isAntiAlias = false);
  final texturedVertexAlphaTintOverlayPaint = texturedAlphaTintVertices == null
      ? null
      : (Paint()
          ..color = const Color(0xFFFFFFFF)
          ..isAntiAlias = false);
  final radialGradientOverlayPaint = rawTextureImage is ui.Image
      ? _radialGradientImageOverlayPaintForCommand(mesh)
      : null;
  if (rawTextureImage is ui.Image) {
    paint.shader = ui.ImageShader(
      rawTextureImage,
      ui.TileMode.clamp,
      ui.TileMode.clamp,
      Float64List.fromList(vm.Matrix4.identity().storage),
    );
  } else {
    _configureShaderPaint(paint, mesh);
  }

  if ((texturedRgbTintOverlayPaint != null ||
          texturedAlphaTintOverlayPaint != null ||
          texturedVertexRgbTintOverlayPaint != null ||
          texturedVertexAlphaTintOverlayPaint != null ||
          radialGradientOverlayPaint != null) &&
      meshBounds != null) {
    for (var instance = 0; instance < mesh.instanceCount; instance++) {
      stats?.meshCompositeLayers++;
      canvas.saveLayer(meshBounds, _loveEmptyLayerPaint);
      canvas.drawVertices(uiVertices, ui.BlendMode.srcOver, paint);
      if (texturedRgbTintOverlayPaint != null) {
        canvas.drawRect(meshBounds, texturedRgbTintOverlayPaint);
      }
      if (texturedVertexRgbTintOverlayPaint != null &&
          texturedRgbTintVertices != null) {
        canvas.drawVertices(
          texturedRgbTintVertices,
          ui.BlendMode.modulate,
          texturedVertexRgbTintOverlayPaint,
        );
      }
      if (texturedAlphaTintOverlayPaint != null) {
        canvas.drawRect(meshBounds, texturedAlphaTintOverlayPaint);
      }
      if (texturedVertexAlphaTintOverlayPaint != null &&
          texturedAlphaTintVertices != null) {
        stats?.meshAlphaMaskLayers++;
        canvas.saveLayer(meshBounds, _loveDstInLayerPaint);
        canvas.drawVertices(
          texturedAlphaTintVertices,
          ui.BlendMode.srcOver,
          texturedVertexAlphaTintOverlayPaint,
        );
        canvas.restore();
      }
      if (radialGradientOverlayPaint != null) {
        canvas.drawRect(meshBounds, radialGradientOverlayPaint);
      }
      canvas.restore();
    }
    return;
  }

  for (var instance = 0; instance < mesh.instanceCount; instance++) {
    canvas.drawVertices(uiVertices, ui.BlendMode.srcOver, paint);
  }
}

void _renderSoftwareMeshCommand(
  Canvas canvas, {
  required LoveMeshCommand mesh,
  required LoveMeshDrawMode effectiveMode,
  required List<LoveMeshVertex> effectiveVertices,
  required Rect? meshBounds,
  LoveImage? textureImage,
}) {
  final localBounds = switch (effectiveMode) {
    LoveMeshDrawMode.points => meshBounds?.inflate(
      math.max(0.5, mesh.pointSize * 0.5),
    ),
    _ when mesh.wireframe => meshBounds?.inflate(
      math.max(0.5, mesh.lineWidth * 0.5),
    ),
    _ => meshBounds,
  };
  if (localBounds == null) {
    return;
  }

  final pixelWidth = math.max(1, localBounds.width.ceil());
  final pixelHeight = math.max(1, localBounds.height.ceil());
  final fallbackMesh = LoveMesh(
    vertices: effectiveVertices,
    drawMode: effectiveMode,
    usage: mesh.mesh.usage,
    vertexFormat: mesh.mesh.vertexFormat,
  );
  if (textureImage != null) {
    fallbackMesh.setImageTexture(textureImage);
  }
  final fallbackCommand = LoveMeshCommand(
    color: mesh.color,
    lineWidth: mesh.lineWidth,
    lineStyle: mesh.lineStyle,
    lineJoin: mesh.lineJoin,
    blendMode: LoveGraphicsBlendMode.replace,
    blendAlphaMode: LoveGraphicsBlendAlphaMode.alphaMultiply,
    colorMask: LoveGraphicsColorMask.all,
    wireframe: mesh.wireframe,
    scissor: null,
    shader: _softwareMeshShader(mesh.shader, localBounds),
    transform: vm.Matrix4.translationValues(
      -localBounds.left,
      -localBounds.top,
      0,
    ),
    drawTransform: vm.Matrix4.identity(),
    mesh: fallbackMesh,
    pointSize: mesh.pointSize,
    frontFaceWinding: mesh.frontFaceWinding,
    cullMode: LoveGraphicsCullMode.none,
  );
  final rasterized = LoveCanvasRasterizer.rasterizeSurface(
    pixelWidth: pixelWidth,
    pixelHeight: pixelHeight,
    format: 'rgba8',
    snapshot: LoveGraphicsSurfaceSnapshot(
      clearColor: const LoveColor(0, 0, 0, 0),
      clearColorMask: LoveGraphicsColorMask.all,
      clearStencil: 0,
      clearScissor: null,
      commands: <LoveDrawCommand>[fallbackCommand],
    ),
  );

  canvas.save();
  canvas.transform(mesh.drawTransform.storage);
  canvas.translate(localBounds.left, localBounds.top);
  for (var instance = 0; instance < mesh.instanceCount; instance++) {
    _renderImageData(canvas, rasterized);
  }
  canvas.restore();
}

LoveImage? _resolvedMeshTextureImage(LoveMesh mesh) {
  return switch (mesh.textureObject) {
    final LoveCanvas canvas => canvas.snapshot(),
    final LoveImage image => image,
    _ => null,
  };
}

Object? _resolvedMeshTextureNativeImage(LoveImage? image) {
  return switch (image) {
    LoveCanvasSnapshot() => null,
    _ => image?.nativeImage,
  };
}

List<LoveColor> _texturedMeshModulationColors(
  LoveMeshCommand mesh,
  List<LoveMeshVertex> vertices,
) {
  return List<LoveColor>.generate(
    vertices.length,
    (index) => _modulateLoveColor(vertices[index].color, mesh.color),
    growable: false,
  );
}

LoveColor? _uniformTexturedMeshTint(List<LoveColor> modulationColors) {
  LoveColor? uniformColor;
  for (final modulationColor in modulationColors) {
    if (uniformColor == null) {
      uniformColor = modulationColor;
      continue;
    }
    if (modulationColor != uniformColor) {
      return null;
    }
  }

  return uniformColor ?? LoveColor.white;
}

Int32List? _texturedMeshRgbModulationColors(List<LoveColor> modulationColors) {
  final colors = Int32List(modulationColors.length);
  const defaultColor = Color(0xFFFFFFFF);
  var anyNonWhite = false;
  for (var index = 0; index < modulationColors.length; index++) {
    final modulationColor = modulationColors[index];
    final rgbColor = LoveColor(
      modulationColor.r,
      modulationColor.g,
      modulationColor.b,
      1,
    );
    colors[index] = _isWhiteRgb(modulationColor)
        ? defaultColor.toARGB32()
        : _toFlutterColor(rgbColor).toARGB32();
    if (!_isWhiteRgb(modulationColor)) {
      anyNonWhite = true;
    }
  }

  return anyNonWhite ? colors : null;
}

Int32List? _texturedMeshAlphaModulationColors(
  List<LoveColor> modulationColors,
) {
  final colors = Int32List(modulationColors.length);
  const defaultColor = Color(0xFFFFFFFF);
  var anyNonOpaque = false;
  for (var index = 0; index < modulationColors.length; index++) {
    final modulationColor = modulationColors[index];
    colors[index] = modulationColor.a >= 0.999999
        ? defaultColor.toARGB32()
        : _toFlutterColor(LoveColor(1, 1, 1, modulationColor.a)).toARGB32();
    if (modulationColor.a < 0.999999) {
      anyNonOpaque = true;
    }
  }

  return anyNonOpaque ? colors : null;
}

bool _isWhiteRgb(LoveColor color) {
  return color.r >= 0.999999 && color.g >= 0.999999 && color.b >= 0.999999;
}

Rect? _meshLocalBounds(List<LoveMeshVertex> vertices) {
  if (vertices.isEmpty) {
    return null;
  }

  var minX = vertices.first.x;
  var maxX = vertices.first.x;
  var minY = vertices.first.y;
  var maxY = vertices.first.y;
  for (final vertex in vertices.skip(1)) {
    if (vertex.x < minX) {
      minX = vertex.x;
    }
    if (vertex.x > maxX) {
      maxX = vertex.x;
    }
    if (vertex.y < minY) {
      minY = vertex.y;
    }
    if (vertex.y > maxY) {
      maxY = vertex.y;
    }
  }

  return Rect.fromLTRB(minX, minY, maxX, maxY);
}

LoveShader? _softwareMeshShader(LoveShader? shader, Rect localBounds) {
  if (shader == null) {
    return null;
  }

  return switch (shader.kind) {
    LoveShaderKind.radialGradient => _shiftedRadialGradientShader(
      shader,
      x: -localBounds.left,
      y: -localBounds.top,
    ),
    _ => null,
  };
}

LoveShader _shiftedRadialGradientShader(
  LoveShader shader, {
  required double x,
  required double y,
}) {
  final shifted = shader.snapshot();
  final center = loveShaderVectorUniform(shader, 'center', 2);
  if (center != null) {
    shifted.send('center', <Object?>[center[0] + x, center[1] + y]);
  }
  return shifted;
}

List<LoveMeshVertex> _meshVerticesAfterCulling(
  LoveMeshCommand mesh,
  List<LoveMeshVertex> vertices,
  vm.Matrix4 combinedTransform,
) {
  final output = <LoveMeshVertex>[];

  void addTriangle(LoveMeshVertex a, LoveMeshVertex b, LoveMeshVertex c) {
    if (_meshTriangleIsCulled(mesh, a, b, c, combinedTransform)) {
      return;
    }
    output.addAll(<LoveMeshVertex>[a, b, c]);
  }

  switch (mesh.mesh.drawMode) {
    case LoveMeshDrawMode.triangles:
      for (var i = 0; i + 2 < vertices.length; i += 3) {
        addTriangle(vertices[i], vertices[i + 1], vertices[i + 2]);
      }
    case LoveMeshDrawMode.fan:
      for (var i = 1; i + 1 < vertices.length; i++) {
        addTriangle(vertices[0], vertices[i], vertices[i + 1]);
      }
    case LoveMeshDrawMode.strip:
      for (var i = 0; i + 2 < vertices.length; i++) {
        final even = i.isEven;
        addTriangle(
          even ? vertices[i] : vertices[i + 1],
          even ? vertices[i + 1] : vertices[i],
          vertices[i + 2],
        );
      }
    case LoveMeshDrawMode.points:
      return vertices;
  }

  return output;
}

bool _meshTriangleIsCulled(
  LoveMeshCommand mesh,
  LoveMeshVertex a,
  LoveMeshVertex b,
  LoveMeshVertex c,
  vm.Matrix4 combinedTransform,
) {
  if (mesh.cullMode == LoveGraphicsCullMode.none) {
    return false;
  }

  final pa = _transformMeshVertex(combinedTransform, a);
  final pb = _transformMeshVertex(combinedTransform, b);
  final pc = _transformMeshVertex(combinedTransform, c);
  final signedArea =
      ((pb.x - pa.x) * (pc.y - pa.y)) - ((pb.y - pa.y) * (pc.x - pa.x));
  if (signedArea.abs() < 1e-10) {
    return true;
  }

  final isFrontFacing = switch (mesh.frontFaceWinding) {
    LoveGraphicsVertexWinding.ccw => signedArea < 0,
    LoveGraphicsVertexWinding.cw => signedArea > 0,
  };

  return switch (mesh.cullMode) {
    LoveGraphicsCullMode.none => false,
    LoveGraphicsCullMode.front => isFrontFacing,
    LoveGraphicsCullMode.back => !isFrontFacing,
  };
}

({double x, double y}) _transformMeshVertex(
  vm.Matrix4 transform,
  LoveMeshVertex vertex,
) {
  final point = transform.transformed3(vm.Vector3(vertex.x, vertex.y, 0));
  return (x: point.x, y: point.y);
}

LoveColor _modulateLoveColor(LoveColor color, LoveColor tint) {
  return LoveColor(
    color.r * tint.r,
    color.g * tint.g,
    color.b * tint.b,
    color.a * tint.a,
  ).clamped();
}

Paint _configureShapePaint(
  Paint paint, {
  required LoveColor color,
  required PaintingStyle style,
  required double lineWidth,
  required LoveGraphicsLineJoin lineJoin,
  required LoveGraphicsLineStyle lineStyle,
  StrokeCap strokeCap = StrokeCap.butt,
  LoveDrawCommand? command,
}) {
  paint
    ..shader = null
    ..color = _toFlutterColor(color)
    ..style = style
    ..strokeWidth = lineWidth
    ..strokeCap = strokeCap
    ..strokeJoin = _strokeJoinForLove(lineJoin)
    ..isAntiAlias = _isAntiAliasForLove(lineStyle);
  if (command != null) {
    _configureShaderPaint(paint, command);
  }
  return paint;
}

void _configureShaderPaint(Paint paint, LoveDrawCommand command) {
  final binding = _registeredFragmentShaderBindingForCommand(command);
  final registeredShader = binding?.boundShader;
  if (registeredShader != null) {
    _assignRegisteredFragmentShaderToPaint(paint, registeredShader, binding!);
    return;
  }

  final shader = _radialGradientShaderForCommand(command);
  if (shader == null) {
    return;
  }

  paint.shader = shader;
}

ui.Shader? _radialGradientShaderForCommand(LoveDrawCommand command) {
  final shader = command.shader;
  if (shader == null || shader.kind != LoveShaderKind.radialGradient) {
    return null;
  }

  final center = loveShaderVectorUniform(shader, 'center', 2);
  final innerRadius = loveShaderNumberUniform(shader, 'innerRadius') ?? 0;
  final outerRadius = loveShaderNumberUniform(shader, 'outerRadius') ?? 0;
  final colorInner =
      loveShaderColorUniform(shader, 'colorInner') ?? command.color;
  final colorOuter =
      loveShaderColorUniform(shader, 'colorOuter') ?? command.color;

  if (center == null || outerRadius <= 0) {
    return null;
  }

  final innerStop = (innerRadius / outerRadius).clamp(0.0, 1.0);
  return ui.Gradient.radial(
    Offset(center[0], center[1]),
    outerRadius,
    <Color>[
      _toFlutterColor(colorInner),
      _toFlutterColor(colorInner),
      _toFlutterColor(colorOuter),
    ],
    <double>[0.0, innerStop, 1.0],
  );
}

/// Builds a [Paint] for the registered fragment shader bound to [command].
///
/// Returns `null` while the backing fragment program is still warming or if
/// one of its sampler inputs cannot be resolved yet.
Paint? _registeredFragmentPaintForCommand(
  LoveDrawCommand command, {
  LoveImage? sourceImage,
}) {
  final binding = _registeredFragmentShaderBindingForCommand(
    command,
    sourceImage: sourceImage,
  );
  final shader = binding?.boundShader;
  if (shader == null) {
    return null;
  }

  final paint = _loveImagePaint
    ..shader = null
    ..colorFilter = null
    ..isAntiAlias = false;
  _assignRegisteredFragmentShaderToPaint(paint, shader, binding!);
  return paint;
}

/// Resolves a registered fragment shader binding for [command].
_RegisteredFragmentShaderBinding? _registeredFragmentShaderBindingForCommand(
  LoveDrawCommand command, {
  LoveImage? sourceImage,
}) {
  final shader = command.shader;
  final assetKey = shader?.flutterFragmentAssetKey;
  if (shader == null || assetKey == null) {
    return null;
  }

  final fragmentShader = loveFlameRegisteredFragmentShaderCache.shaderForAsset(
    assetKey,
  );
  if (fragmentShader == null) {
    return null;
  }

  return _bindRegisteredFragmentShaderUniforms(
    fragmentShader,
    shader,
    assetKey: assetKey,
    sourceImage: sourceImage,
  );
}

/// Copies the current [LoveShader] uniform state into [fragmentShader].
///
/// If the shader declares exactly one sampler and no explicit sampler uniform
/// value has been sent, [sourceImage] is used as the implicit input texture.
_RegisteredFragmentShaderBinding _bindRegisteredFragmentShaderUniforms(
  ui.FragmentShader fragmentShader,
  LoveShader shader, {
  required String assetKey,
  LoveImage? sourceImage,
}) {
  var floatIndex = 0;
  var samplerIndex = 0;
  final declarations = shader.uniformDeclarations.entries.toList(
    growable: false,
  );
  final declarationSummaries = <String>[
    for (final entry in declarations) '${entry.key}:${entry.value.typeName}',
  ];
  final samplerBindings = <String>[];
  final samplerCount = declarations
      .where(
        (entry) => entry.value.valueKind == LoveShaderUniformValueKind.sampler,
      )
      .length;

  for (final entry in declarations) {
    final name = entry.key;
    final declaration = entry.value;
    if (declaration.valueKind == LoveShaderUniformValueKind.sampler) {
      final explicitSamplerImage = loveShaderSamplerUniformImage(shader, name);
      final samplerImage =
          explicitSamplerImage ?? (samplerCount == 1 ? sourceImage : null);
      final samplerOrigin = switch ((explicitSamplerImage, samplerCount == 1)) {
        (final LoveImage _, _) => 'uniform',
        (null, true) => 'sourceImage',
        _ => 'missing',
      };
      final resolvedSampler = _resolveRegisteredFragmentSamplerImage(
        samplerImage,
      );
      if (resolvedSampler == null) {
        samplerBindings.add(
          '$name[$samplerOrigin]=${_describeRegisteredFragmentLoveImage(samplerImage)} -> unresolved',
        );
        return _RegisteredFragmentShaderBinding(
          assetKey: assetKey,
          shader: fragmentShader,
          bound: false,
          declarationSummaries: declarationSummaries,
          samplerBindings: samplerBindings,
          boundFloatCount: floatIndex,
          boundSamplerCount: samplerIndex,
          unresolvedSamplerName: name,
        );
      }
      fragmentShader.setImageSampler(samplerIndex, resolvedSampler);
      samplerBindings.add(
        '$name[$samplerOrigin]=${_describeRegisteredFragmentLoveImage(samplerImage)} -> ${_describeRegisteredFragmentUiImage(resolvedSampler)}',
      );
      samplerIndex++;
      continue;
    }

    final values = _registeredFragmentNumericPayload(
      shader.uniform(name),
      declaration,
    );
    for (final value in values) {
      fragmentShader.setFloat(floatIndex, value);
      floatIndex++;
    }
  }

  return _RegisteredFragmentShaderBinding(
    assetKey: assetKey,
    shader: fragmentShader,
    bound: true,
    declarationSummaries: declarationSummaries,
    samplerBindings: samplerBindings,
    boundFloatCount: floatIndex,
    boundSamplerCount: samplerIndex,
  );
}

/// Assigns [shader] to [paint] and augments Flutter validation failures with
/// LOVE-specific binding diagnostics.
void _assignRegisteredFragmentShaderToPaint(
  Paint paint,
  ui.FragmentShader shader,
  _RegisteredFragmentShaderBinding binding,
) {
  try {
    paint.shader = shader;
  } catch (error, stackTrace) {
    Error.throwWithStackTrace(
      StateError(
        'Invalid FragmentShader ${binding.assetKey}: $error\n'
        '${binding.describe()}',
      ),
      stackTrace,
    );
  }
}

/// The result of binding LOVE uniform state to a registered fragment shader.
class _RegisteredFragmentShaderBinding {
  const _RegisteredFragmentShaderBinding({
    required this.assetKey,
    required this.shader,
    required this.bound,
    required this.declarationSummaries,
    required this.samplerBindings,
    required this.boundFloatCount,
    required this.boundSamplerCount,
    this.unresolvedSamplerName,
  });

  final String assetKey;
  final ui.FragmentShader shader;
  final bool bound;
  final List<String> declarationSummaries;
  final List<String> samplerBindings;
  final int boundFloatCount;
  final int boundSamplerCount;
  final String? unresolvedSamplerName;

  ui.FragmentShader? get boundShader => bound ? shader : null;

  String describe() {
    final declarations = declarationSummaries.isEmpty
        ? '(none)'
        : declarationSummaries.join(', ');
    final samplers = samplerBindings.isEmpty
        ? '(none)'
        : samplerBindings.join('; ');
    final unresolved = unresolvedSamplerName == null
        ? 'none'
        : unresolvedSamplerName!;
    return 'LOVE binding diagnostics: '
        'declarations=[$declarations], '
        'boundFloats=$boundFloatCount, '
        'boundSamplers=$boundSamplerCount, '
        'unresolvedSampler=$unresolved, '
        'samplers=[$samplers]';
  }
}

String _describeRegisteredFragmentLoveImage(LoveImage? image) {
  if (image == null) {
    return 'null';
  }
  return '${image.runtimeType}(source=${image.source}, '
      'size=${image.width}x${image.height}, '
      'pixels=${image.pixelWidth}x${image.pixelHeight})';
}

String _describeRegisteredFragmentUiImage(ui.Image image) {
  return 'ui.Image(${image.width}x${image.height})';
}

List<double> _registeredFragmentNumericPayload(
  Object? value,
  LoveShaderUniformDescriptor declaration,
) {
  final expectedLength = _registeredFragmentExpectedFloatCount(declaration);
  final values = <double>[];
  _appendRegisteredFragmentNumericValues(values, value);

  if (expectedLength == 0) {
    return values;
  }

  if (values.length < expectedLength) {
    values.addAll(List<double>.filled(expectedLength - values.length, 0.0));
  } else if (values.length > expectedLength) {
    values.removeRange(expectedLength, values.length);
  }

  return values;
}

int _registeredFragmentExpectedFloatCount(
  LoveShaderUniformDescriptor declaration,
) {
  final arrayMultiplier = declaration.arrayLength ?? 1;
  if (declaration.squareMatrixDimension case final int dimension) {
    return dimension * dimension * arrayMultiplier;
  }
  if (declaration.componentCount case final int componentCount) {
    return componentCount * arrayMultiplier;
  }
  return 0;
}

void _appendRegisteredFragmentNumericValues(
  List<double> target,
  Object? value,
) {
  switch (value) {
    case final num number:
      target.add(number.toDouble());
    case final bool flag:
      target.add(flag ? 1.0 : 0.0);
    case final List<Object?> values:
      for (final entry in values) {
        _appendRegisteredFragmentNumericValues(target, entry);
      }
    case _:
      break;
  }
}

ui.Image? _resolveRegisteredFragmentSamplerImage(LoveImage? image) {
  if (image == null) {
    return null;
  }

  return switch (image) {
    final LoveCanvas canvas => _liveCanvasShaderSamplerImage(canvas),
    _ => _staticShaderSamplerImage(image),
  };
}

ui.Image? _staticShaderSamplerImage(LoveImage image) {
  final rawImage = image.nativeImage;
  if (rawImage is ui.Image) {
    return rawImage;
  }

  final cached = _staticShaderSamplerImages[image];
  if (cached != null) {
    return cached;
  }
  if (_pendingStaticShaderSamplerImages.contains(image)) {
    return null;
  }

  final imageData =
      image.imageData ??
      switch (image.compressedImageData) {
        final LoveCompressedImageData compressed =>
          rasterizeCompressedImageData(compressed, mipmap: 1),
        null => null,
      };
  if (imageData == null) {
    return null;
  }

  _pendingStaticShaderSamplerImages.add(image);
  _imageDataToUiImage(imageData)
      .then((resolvedImage) {
        _staticShaderSamplerImages[image] = resolvedImage;
      })
      .whenComplete(() {
        _pendingStaticShaderSamplerImages.remove(image);
      });
  return null;
}

ui.Image? _liveCanvasShaderSamplerImage(LoveCanvas canvas) {
  final cached = _liveCanvasShaderSamplerImages[canvas];
  if (_pendingLiveCanvasShaderSamplerImages.contains(canvas)) {
    return cached;
  }

  _pendingLiveCanvasShaderSamplerImages.add(canvas);
  final snapshot = canvas.snapshot();
  _canvasSnapshotToUiImage(snapshot)
      .then((resolvedImage) {
        final previous = _liveCanvasShaderSamplerImages[canvas];
        if (previous != null && !identical(previous, resolvedImage)) {
          previous.dispose();
        }
        _liveCanvasShaderSamplerImages[canvas] = resolvedImage;
      })
      .whenComplete(() {
        _pendingLiveCanvasShaderSamplerImages.remove(canvas);
      });
  return cached;
}

Future<ui.Image> _imageDataToUiImage(LoveImageData imageData) {
  final pixels = Uint8List(imageData.width * imageData.height * 4);
  for (var y = 0; y < imageData.height; y++) {
    for (var x = 0; x < imageData.width; x++) {
      final color = imageData.getPixel(x, y).clamped();
      final offset = ((y * imageData.width) + x) * 4;
      pixels[offset] = (color.r * 255).round();
      pixels[offset + 1] = (color.g * 255).round();
      pixels[offset + 2] = (color.b * 255).round();
      pixels[offset + 3] = (color.a * 255).round();
    }
  }

  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    pixels,
    imageData.width,
    imageData.height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}

Future<ui.Image> _canvasSnapshotToUiImage(LoveCanvasSnapshot snapshot) async {
  final logicalPicture = _pictureForCanvasSnapshot(snapshot);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  if (snapshot.width > 0 && snapshot.height > 0) {
    canvas.scale(
      snapshot.pixelWidth / snapshot.width,
      snapshot.pixelHeight / snapshot.height,
    );
  }
  canvas.drawPicture(logicalPicture);
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(snapshot.pixelWidth, snapshot.pixelHeight);
  } finally {
    picture.dispose();
  }
}

ui.Picture _pictureForCanvasSnapshot(LoveCanvasSnapshot snapshot) {
  final cached = _loveCanvasSnapshotPictures.remove(snapshot);
  if (cached != null) {
    _loveCanvasSnapshotPictures[snapshot] = cached;
    return cached;
  }

  final picture = _recordCanvasSnapshotPicture(snapshot);
  _loveCanvasSnapshotPictures[snapshot] = picture;
  if (_loveCanvasSnapshotPictures.length >
      _loveCanvasSnapshotPictureCacheCapacity) {
    final eldestKey = _loveCanvasSnapshotPictures.keys.first;
    _loveCanvasSnapshotPictures.remove(eldestKey)?.dispose();
  }
  return picture;
}

ui.Picture _recordCanvasSnapshotPicture(LoveCanvasSnapshot snapshot) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  _renderSurfaceSnapshot(
    canvas,
    snapshot.surface,
    Size(snapshot.width.toDouble(), snapshot.height.toDouble()),
  );
  return recorder.endRecording();
}

Paint? _radialGradientImageOverlayPaintForCommand(LoveDrawCommand command) {
  if (!_usesImageRadialGradientPath(command)) {
    return null;
  }

  final shader = _radialGradientShaderForCommand(command);
  if (shader == null) {
    return null;
  }

  return Paint()
    ..shader = shader
    ..blendMode = BlendMode.modulate
    ..isAntiAlias = false;
}

bool _usesImageRadialGradientPath(LoveDrawCommand command) {
  return switch (command) {
    LoveImageCommand() ||
    LoveSpriteBatchCommand() ||
    LoveParticleSystemCommand() => true,
    final LoveMeshCommand mesh => _resolvedMeshTextureImage(mesh.mesh) != null,
    _ => false,
  };
}

Paint? _radialGradientMaskPaintForCommand(LoveDrawCommand command) {
  if (!_usesMaskRadialGradientPath(command)) {
    return null;
  }

  final shader = _radialGradientShaderForCommand(command);
  if (shader == null) {
    return null;
  }

  return Paint()
    ..shader = shader
    ..blendMode = BlendMode.srcIn
    ..isAntiAlias = false;
}

bool _usesMaskRadialGradientPath(LoveDrawCommand command) {
  return switch (command) {
    LoveLineCommand() ||
    LovePointsCommand() ||
    LoveTextCommand() ||
    LoveTextObjectCommand() => true,
    _ => false,
  };
}

ui.ColorFilter? _desaturationTintColorFilter(LoveShader shader) {
  final tint = loveShaderColorUniform(shader, 'tint');
  final strength = loveShaderNumberUniform(shader, 'strength');
  if (tint == null || strength == null) {
    return null;
  }

  const lumaR = 0.299;
  const lumaG = 0.587;
  const lumaB = 0.114;
  final base = 1.0 - strength;

  return ui.ColorFilter.matrix(<double>[
    base + (strength * tint.r * lumaR),
    strength * tint.r * lumaG,
    strength * tint.r * lumaB,
    0,
    0,
    strength * tint.g * lumaR,
    base + (strength * tint.g * lumaG),
    strength * tint.g * lumaB,
    0,
    0,
    strength * tint.b * lumaR,
    strength * tint.b * lumaG,
    base + (strength * tint.b * lumaB),
    0,
    0,
    strength * tint.a * lumaR,
    strength * tint.a * lumaG,
    strength * tint.a * lumaB,
    base,
    0,
  ]);
}

void _renderSurfaceSnapshot(
  Canvas canvas,
  LoveGraphicsSurfaceSnapshot surface,
  Size viewportSize, {
  _LoveFlameRenderStatsAccumulator? stats,
}) {
  final softwareFallbackPlan = _softwareFallbackPlan(surface, viewportSize);
  if (softwareFallbackPlan.requiresFullFallback) {
    stats?.softwareSurfaceFallbacks++;
    final pixelWidth = viewportSize.width.ceil();
    final pixelHeight = viewportSize.height.ceil();
    if (pixelWidth <= 0 || pixelHeight <= 0) {
      return;
    }

    final imageData = LoveCanvasRasterizer.rasterizeSurface(
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
      format: 'rgba8',
      snapshot: surface,
    );
    _renderImageData(canvas, imageData);
    return;
  }
  final softwarePatchRect = softwareFallbackPlan.patchRect;

  if (viewportSize.width > 0 && viewportSize.height > 0) {
    final clearRect = surface.clearScissor == null
        ? Offset.zero & viewportSize
        : _rectForScissor(surface.clearScissor!);
    final clearLayerPaint = _layerPaintForBlendAndMask(
      blendMode: LoveGraphicsBlendMode.alpha,
      colorMask: surface.clearColorMask,
    );
    if (clearLayerPaint != null) {
      stats?.surfaceClearLayers++;
      canvas.saveLayer(clearRect, clearLayerPaint);
    }
    canvas.drawRect(
      clearRect,
      Paint()..color = _toFlutterColor(surface.clearColor),
    );
    if (clearLayerPaint != null) {
      canvas.restore();
    }
  }

  for (final command in surface.commands) {
    if (softwarePatchRect != null &&
        _commandRequiresSoftwareFallback(command)) {
      continue;
    }
    _renderRecordedCommand(canvas, command, stats: stats);
  }

  if (softwarePatchRect case final Rect patchRect) {
    _renderSoftwarePatchSurface(canvas, surface, patchRect);
  }
}

({Rect? patchRect, bool requiresFullFallback}) _softwareFallbackPlan(
  LoveGraphicsSurfaceSnapshot surface,
  Size viewportSize,
) {
  if (!surface.clearColorMask.allEnabled) {
    return (patchRect: null, requiresFullFallback: true);
  }

  Rect? patchRect;
  for (final command in surface.commands) {
    if (command is LoveStencilClearCommand ||
        command.writesStencil ||
        command.stencilCompare != LoveGraphicsCompareMode.always) {
      return (patchRect: null, requiresFullFallback: true);
    }

    if (!_commandRequiresSoftwareFallback(command)) {
      continue;
    }

    if (_softwareFallbackRectForCommand(command, viewportSize)
        case final Rect fallbackRect) {
      patchRect = patchRect == null
          ? fallbackRect
          : patchRect.expandToInclude(fallbackRect);
      continue;
    }

    return (patchRect: null, requiresFullFallback: true);
  }

  return (patchRect: patchRect, requiresFullFallback: false);
}

bool _commandRequiresSoftwareFallback(LoveDrawCommand command) {
  return command.blendMode == LoveGraphicsBlendMode.add ||
      command.blendMode == LoveGraphicsBlendMode.subtract ||
      command.blendMode == LoveGraphicsBlendMode.multiply ||
      command.blendMode == LoveGraphicsBlendMode.screen ||
      command.blendMode == LoveGraphicsBlendMode.none ||
      command.blendAlphaMode == LoveGraphicsBlendAlphaMode.premultiplied ||
      _commandUsesTransformedRadialGradientShader(command) ||
      !command.colorMask.allEnabled;
}

void _renderSoftwarePatchSurface(
  Canvas canvas,
  LoveGraphicsSurfaceSnapshot surface,
  Rect patchRect,
) {
  final patchBounds = _pixelAlignedRect(patchRect);
  if (patchBounds == null) {
    return;
  }

  final imageData = LoveCanvasRasterizer.rasterizeSurfaceRegion(
    left: patchBounds.left.round(),
    top: patchBounds.top.round(),
    pixelWidth: patchBounds.width.round(),
    pixelHeight: patchBounds.height.round(),
    format: 'rgba8',
    snapshot: surface,
  );
  canvas.saveLayer(patchBounds, _loveSrcLayerPaint);
  canvas.translate(patchBounds.left, patchBounds.top);
  _renderImageData(canvas, imageData);
  canvas.restore();
}

Rect? _pixelAlignedRect(Rect rect) {
  final left = rect.left.floor();
  final top = rect.top.floor();
  final right = rect.right.ceil();
  final bottom = rect.bottom.ceil();
  if (right <= left || bottom <= top) {
    return null;
  }

  return Rect.fromLTWH(
    left.toDouble(),
    top.toDouble(),
    (right - left).toDouble(),
    (bottom - top).toDouble(),
  );
}

Rect? _softwareFallbackRectForCommand(
  LoveDrawCommand command,
  Size viewportSize,
) {
  Rect? bounds = switch (command) {
    final LoveRectangleCommand rectangle => _transformedBounds(
      command.transform,
      <Offset>[
        Offset(rectangle.x, rectangle.y),
        Offset(rectangle.x + rectangle.width, rectangle.y),
        Offset(rectangle.x + rectangle.width, rectangle.y + rectangle.height),
        Offset(rectangle.x, rectangle.y + rectangle.height),
      ],
      expandBy:
          rectangle.mode == LoveGraphicsDrawMode.line || rectangle.wireframe
          ? rectangle.lineWidth / 2
          : 0,
    ),
    final LoveCircleCommand circle => _transformedBounds(
      command.transform,
      <Offset>[
        Offset(circle.x - circle.radius, circle.y - circle.radius),
        Offset(circle.x + circle.radius, circle.y - circle.radius),
        Offset(circle.x + circle.radius, circle.y + circle.radius),
        Offset(circle.x - circle.radius, circle.y + circle.radius),
      ],
      expandBy: circle.mode == LoveGraphicsDrawMode.line || circle.wireframe
          ? circle.lineWidth / 2
          : 0,
    ),
    final LoveEllipseCommand ellipse => _transformedBounds(
      command.transform,
      <Offset>[
        Offset(ellipse.x - ellipse.radiusX, ellipse.y - ellipse.radiusY),
        Offset(ellipse.x + ellipse.radiusX, ellipse.y - ellipse.radiusY),
        Offset(ellipse.x + ellipse.radiusX, ellipse.y + ellipse.radiusY),
        Offset(ellipse.x - ellipse.radiusX, ellipse.y + ellipse.radiusY),
      ],
      expandBy: ellipse.mode == LoveGraphicsDrawMode.line || ellipse.wireframe
          ? ellipse.lineWidth / 2
          : 0,
    ),
    final LoveArcCommand arc => _transformedBounds(command.transform, <Offset>[
      Offset(arc.x - arc.radius, arc.y - arc.radius),
      Offset(arc.x + arc.radius, arc.y - arc.radius),
      Offset(arc.x + arc.radius, arc.y + arc.radius),
      Offset(arc.x - arc.radius, arc.y + arc.radius),
    ], expandBy: arc.lineWidth / 2),
    final LoveLineCommand line => _transformedBounds(
      command.transform,
      line.points
          .map((point) => Offset(point.x, point.y))
          .toList(growable: false),
      expandBy: line.lineWidth / 2,
    ),
    final LovePolygonCommand polygon => _transformedBounds(
      command.transform,
      polygon.points
          .map((point) => Offset(point.x, point.y))
          .toList(growable: false),
      expandBy: polygon.mode == LoveGraphicsDrawMode.line || polygon.wireframe
          ? polygon.lineWidth / 2
          : 0,
    ),
    final LovePointsCommand points => _transformedBounds(
      command.transform,
      points.points
          .map((point) => Offset(point.x, point.y))
          .toList(growable: false),
      expandBy: points.pointSize / 2,
    ),
    _ => null,
  };

  if (command.scissor case final LoveScissorRect scissor) {
    final scissorRect = _rectForScissor(scissor);
    bounds = bounds?.intersect(scissorRect) ?? scissorRect;
  }

  if (bounds == null) {
    return null;
  }

  final clippedBounds = bounds.intersect(Offset.zero & viewportSize);
  return clippedBounds.isEmpty ? null : clippedBounds;
}

Rect? _transformedBounds(
  vm.Matrix4 transform,
  List<Offset> points, {
  double expandBy = 0,
}) {
  if (points.isEmpty) {
    return null;
  }

  var minX = double.infinity;
  var minY = double.infinity;
  var maxX = double.negativeInfinity;
  var maxY = double.negativeInfinity;
  for (final point in points) {
    final mapped = transform.transformed3(vm.Vector3(point.dx, point.dy, 0));
    if (mapped.x < minX) {
      minX = mapped.x;
    }
    if (mapped.y < minY) {
      minY = mapped.y;
    }
    if (mapped.x > maxX) {
      maxX = mapped.x;
    }
    if (mapped.y > maxY) {
      maxY = mapped.y;
    }
  }

  return Rect.fromLTRB(
    minX - expandBy,
    minY - expandBy,
    maxX + expandBy,
    maxY + expandBy,
  );
}

bool _commandUsesTransformedRadialGradientShader(LoveDrawCommand command) {
  final shader = command.shader;
  if (shader == null || shader.kind != LoveShaderKind.radialGradient) {
    return false;
  }

  if (!_isIdentityMatrix(command.transform)) {
    return true;
  }

  return switch (command) {
    final LoveTextCommand text => !_isIdentityMatrix(text.textTransform),
    final LoveTextObjectCommand text =>
      !_isIdentityMatrix(text.drawTransform) ||
          text.textObject.entries.any(
            (entry) => !_isIdentityMatrix(entry.transform),
          ),
    final LoveImageCommand image => !_isIdentityMatrix(image.drawTransform),
    final LoveSpriteBatchCommand spriteBatch =>
      !_isIdentityMatrix(spriteBatch.drawTransform) ||
          spriteBatch.spriteBatch.spritesToDraw().any(
            (sprite) => !_isIdentityMatrix(sprite.transform),
          ),
    final LoveParticleSystemCommand particleSystem =>
      !_isIdentityMatrix(particleSystem.drawTransform) ||
          particleSystem.particleSystem.particles.any(
            (particle) => !_isIdentityMatrix(particle.transform),
          ),
    final LoveMeshCommand mesh => !_isIdentityMatrix(mesh.drawTransform),
    _ => false,
  };
}

bool _isIdentityMatrix(vm.Matrix4 matrix) {
  final storage = matrix.storage;
  return storage[0] == 1 &&
      storage[1] == 0 &&
      storage[2] == 0 &&
      storage[3] == 0 &&
      storage[4] == 0 &&
      storage[5] == 1 &&
      storage[6] == 0 &&
      storage[7] == 0 &&
      storage[8] == 0 &&
      storage[9] == 0 &&
      storage[10] == 1 &&
      storage[11] == 0 &&
      storage[12] == 0 &&
      storage[13] == 0 &&
      storage[14] == 0 &&
      storage[15] == 1;
}

void _renderImageData(Canvas canvas, LoveImageData imageData) {
  final paint = Paint()
    ..style = PaintingStyle.fill
    ..isAntiAlias = false;

  for (var y = 0; y < imageData.height; y++) {
    LoveColor? runColor;
    var runStart = 0;

    void flushRun(int endX) {
      final color = runColor;
      if (color == null || color.a <= 0) {
        return;
      }

      paint.color = _toFlutterColor(color);
      canvas.drawRect(
        Rect.fromLTWH(
          runStart.toDouble(),
          y.toDouble(),
          (endX - runStart).toDouble(),
          1,
        ),
        paint,
      );
    }

    for (var x = 0; x < imageData.width; x++) {
      final color = imageData.getPixel(x, y);
      if (runColor == null) {
        runColor = color;
        runStart = x;
        continue;
      }

      if (color == runColor) {
        continue;
      }

      flushRun(x);
      runColor = color;
      runStart = x;
    }

    flushRun(imageData.width);
  }
}

Color _toFlutterColor(LoveColor color) {
  final clamped = color.clamped();
  return Color.fromRGBO(
    (clamped.r * 255).round(),
    (clamped.g * 255).round(),
    (clamped.b * 255).round(),
    clamped.a,
  );
}

PaintingStyle _shapeStyle(LoveGraphicsDrawMode mode, bool wireframe) {
  return wireframe || mode == LoveGraphicsDrawMode.line
      ? PaintingStyle.stroke
      : PaintingStyle.fill;
}

Paint? _layerPaintForCommand(LoveDrawCommand command) {
  return _layerPaintForBlendAndMask(
    blendMode: command.blendMode,
    colorMask: command.colorMask,
  );
}

Paint? _shaderLayerPaintForCommand(LoveDrawCommand command) {
  final shader = command.shader;
  if (shader == null) {
    return null;
  }

  return switch (shader.kind) {
    LoveShaderKind.desaturationTint => switch (_desaturationTintColorFilter(
      shader,
    )) {
      final ui.ColorFilter filter =>
        _loveImagePaint
          ..shader = null
          ..filterQuality = FilterQuality.low
          ..colorFilter = filter,
      null => null,
    },
    _ => null,
  };
}

Paint? _layerPaintForBlendAndMask({
  required LoveGraphicsBlendMode blendMode,
  required LoveGraphicsColorMask colorMask,
}) {
  final resolvedBlendMode = _blendModeForLove(blendMode);
  final colorFilter = _colorFilterForMask(colorMask);
  if (resolvedBlendMode == ui.BlendMode.srcOver && colorFilter == null) {
    return null;
  }

  return _loveImagePaint
    ..shader = null
    ..filterQuality = FilterQuality.low
    ..blendMode = resolvedBlendMode
    ..colorFilter = colorFilter;
}

ui.BlendMode _blendModeForLove(LoveGraphicsBlendMode mode) {
  return switch (mode) {
    LoveGraphicsBlendMode.alpha => ui.BlendMode.srcOver,
    LoveGraphicsBlendMode.add => ui.BlendMode.plus,
    LoveGraphicsBlendMode.subtract => ui.BlendMode.srcOver,
    LoveGraphicsBlendMode.multiply => ui.BlendMode.multiply,
    LoveGraphicsBlendMode.lighten => ui.BlendMode.lighten,
    LoveGraphicsBlendMode.darken => ui.BlendMode.darken,
    LoveGraphicsBlendMode.screen => ui.BlendMode.screen,
    LoveGraphicsBlendMode.replace => ui.BlendMode.src,
    LoveGraphicsBlendMode.none => ui.BlendMode.src,
  };
}

ui.ColorFilter? _colorFilterForMask(LoveGraphicsColorMask mask) {
  if (mask.allEnabled) {
    return null;
  }

  return ui.ColorFilter.matrix(<double>[
    mask.red ? 1 : 0,
    0,
    0,
    0,
    0,
    0,
    mask.green ? 1 : 0,
    0,
    0,
    0,
    0,
    0,
    mask.blue ? 1 : 0,
    0,
    0,
    0,
    0,
    0,
    mask.alpha ? 1 : 0,
    0,
  ]);
}

FilterQuality _filterQualityForLove(LoveGraphicsDefaultFilter filter) {
  return switch ((filter.min, filter.mag)) {
    (LoveGraphicsFilterMode.nearest, LoveGraphicsFilterMode.nearest) =>
      FilterQuality.none,
    _ => FilterQuality.low,
  };
}

FilterQuality _filterQualityForImage(LoveImage image) {
  final baseQuality = _filterQualityForLove(image.filter);
  if (baseQuality != FilterQuality.low ||
      image.mipmapCount <= 1 ||
      image.mipmapFilter != LoveGraphicsFilterMode.linear) {
    return baseQuality;
  }
  return FilterQuality.medium;
}

/// Resolves Flutter's sampling quality for a LOVE image.
///
/// Linear mip chains use Flutter's mipmapped sampling path. Images without a
/// mip chain retain the existing nearest or bilinear behavior.
FilterQuality loveFilterQualityForImage(LoveImage image) {
  return _filterQualityForImage(image);
}

FilterQuality loveFilterQualityForGraphicsDefaultFilter(
  LoveGraphicsDefaultFilter filter,
) {
  return _filterQualityForLove(filter);
}

/// Replays selected commands over an existing frame without clearing it.
///
/// Hybrid renderers use this after presenting their primary surface. Common
/// Canvas-supported commands are drawn directly so a text-only fallback does
/// not allocate another command snapshot or full-viewport save layer. Rare
/// command states that rely on the software surface path still use a temporary
/// transparent snapshot to preserve LOVE semantics.
void renderSurfaceCommandSubsetOverlay(
  ui.Canvas canvas,
  LoveGraphicsSurfaceSnapshot surface,
  ui.Size viewportSize,
  List<int> commandIndices, {
  LoveRenderStatsAccumulator? stats,
}) {
  if (commandIndices.isEmpty) {
    return;
  }

  final internalStats = stats != null
      ? _LoveFlameRenderStatsAccumulator()
      : null;
  var requiresSurfaceReplay = false;
  for (final index in commandIndices) {
    final command = surface.commands[index];
    if (command is LoveStencilClearCommand ||
        command.writesStencil ||
        command.stencilCompare != LoveGraphicsCompareMode.always ||
        _commandRequiresSoftwareFallback(command)) {
      requiresSurfaceReplay = true;
      break;
    }
  }

  if (requiresSurfaceReplay) {
    final commands = commandIndices
        .map((index) => surface.commands[index])
        .toList(growable: false);
    canvas.saveLayer(ui.Offset.zero & viewportSize, ui.Paint());
    try {
      _renderSurfaceSnapshot(
        canvas,
        LoveGraphicsSurfaceSnapshot(
          clearColor: const LoveColor(0, 0, 0, 0),
          clearColorMask: LoveGraphicsColorMask.all,
          clearStencil: 0,
          clearScissor: null,
          commands: commands,
        ),
        viewportSize,
        stats: internalStats,
      );
    } finally {
      canvas.restore();
    }
  } else {
    for (final index in commandIndices) {
      _renderRecordedCommand(
        canvas,
        surface.commands[index],
        stats: internalStats,
      );
    }
  }

  if (stats != null && internalStats != null) {
    stats.renderedCommands += internalStats.renderedCommands;
    stats.softwareSurfaceFallbacks += internalStats.softwareSurfaceFallbacks;
    stats.atlasBatchCommands += internalStats.atlasBatchCommands;
    stats.atlasBatchItems += internalStats.atlasBatchItems;
    stats.textPainterCacheHits += internalStats.textPainterCacheHits;
    stats.textPainterCacheMisses += internalStats.textPainterCacheMisses;
    stats.textLayoutDuration += Duration(
      microseconds: internalStats.textLayoutMicros,
    );
    stats.surfaceClearLayers += internalStats.surfaceClearLayers;
    stats.commandBlendLayers += internalStats.commandBlendLayers;
    stats.commandShaderLayers += internalStats.commandShaderLayers;
    stats.commandRadialMaskLayers += internalStats.commandRadialMaskLayers;
    stats.imageRadialOverlayLayers += internalStats.imageRadialOverlayLayers;
    stats.meshCompositeLayers += internalStats.meshCompositeLayers;
    stats.meshAlphaMaskLayers += internalStats.meshAlphaMaskLayers;
  }
}

TextAlign _textAlignForLove(String align) {
  return switch (align) {
    'center' => TextAlign.center,
    'right' => TextAlign.right,
    'justify' => TextAlign.justify,
    _ => TextAlign.left,
  };
}

StrokeJoin _strokeJoinForLove(LoveGraphicsLineJoin join) {
  return switch (join) {
    LoveGraphicsLineJoin.none => StrokeJoin.bevel,
    LoveGraphicsLineJoin.miter => StrokeJoin.miter,
    LoveGraphicsLineJoin.bevel => StrokeJoin.bevel,
  };
}

bool _isAntiAliasForLove(LoveGraphicsLineStyle style) {
  return switch (style) {
    LoveGraphicsLineStyle.smooth => true,
    LoveGraphicsLineStyle.rough => false,
  };
}

ui.VertexMode _vertexModeForLove(LoveMeshDrawMode mode) {
  return switch (mode) {
    LoveMeshDrawMode.fan => ui.VertexMode.triangleFan,
    LoveMeshDrawMode.strip => ui.VertexMode.triangleStrip,
    LoveMeshDrawMode.triangles => ui.VertexMode.triangles,
    LoveMeshDrawMode.points => ui.VertexMode.triangles,
  };
}

/// Public entry point for rendering a surface snapshot onto a canvas.
///
/// This delegates to the internal render pipeline and is used by
/// [LoveCanvasRenderBackend]. External callers that need per-frame
/// statistics should use [LoveFlameHarnessGame.lastRenderStats] instead.
void renderSurfaceSnapshot(
  ui.Canvas canvas,
  LoveGraphicsSurfaceSnapshot surface,
  ui.Size viewportSize, {
  LoveRenderStatsAccumulator? stats,
}) {
  final internalStats = stats != null
      ? _LoveFlameRenderStatsAccumulator()
      : null;
  _renderSurfaceSnapshot(canvas, surface, viewportSize, stats: internalStats);
  if (stats != null && internalStats != null) {
    stats.renderedCommands = internalStats.renderedCommands;
    stats.hybridFallbackCommands = internalStats.hybridFallbackCommands;
    stats.softwareSurfaceFallbacks = internalStats.softwareSurfaceFallbacks;
    stats.atlasBatchCommands = internalStats.atlasBatchCommands;
    stats.atlasBatchItems = internalStats.atlasBatchItems;
    stats.textPainterCacheHits = internalStats.textPainterCacheHits;
    stats.textPainterCacheMisses = internalStats.textPainterCacheMisses;
    stats.textLayoutDuration = Duration(
      microseconds: internalStats.textLayoutMicros,
    );
    stats.surfaceClearLayers = internalStats.surfaceClearLayers;
    stats.commandBlendLayers = internalStats.commandBlendLayers;
    stats.commandShaderLayers = internalStats.commandShaderLayers;
    stats.commandRadialMaskLayers = internalStats.commandRadialMaskLayers;
    stats.imageRadialOverlayLayers = internalStats.imageRadialOverlayLayers;
    stats.meshCompositeLayers = internalStats.meshCompositeLayers;
    stats.meshAlphaMaskLayers = internalStats.meshAlphaMaskLayers;
  }
}
