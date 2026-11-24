import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Availability state of on-device Alt-Text image description:
/// - iOS: Apple Vision (`VNClassifyImageRequest` + CoreGraphics palette/lighting)
/// - Android: ML Kit GenAI Image Description (`Gemini Nano` via AICore)
enum GeminiNanoAvailability {
  available,
  downloadable,
  downloading,
  unavailable;

  /// Returns `true` when the device hardware/OS supports local image description
  /// (ready now, downloadable on demand, or currently downloading).
  bool get isCompatible => this != GeminiNanoAvailability.unavailable;

  static GeminiNanoAvailability fromChannelValue(String? value) {
    switch (value?.trim().toLowerCase()) {
      case 'available':
        return GeminiNanoAvailability.available;
      case 'downloadable':
        return GeminiNanoAvailability.downloadable;
      case 'downloading':
        return GeminiNanoAvailability.downloading;
      default:
        return GeminiNanoAvailability.unavailable;
    }
  }
}

class GeminiNanoDescriptionResult {
  final String? description;
  final String? errorCode;

  const GeminiNanoDescriptionResult({this.description, this.errorCode});

  bool get isSuccess => description != null && description!.trim().isNotEmpty;
}

/// Flutter bridge for zero-cost, 100% local on-device Alt-Text image description
/// powered by Apple Vision on iOS (`OnDeviceImageDescriber.swift`) and Gemini Nano
/// on compatible Android devices.
class GeminiNanoService {
  static const MethodChannel _defaultChannel = MethodChannel(
    'com.ronalds1979.inclusivebible/gemini_nano',
  );

  final MethodChannel _channel;
  final bool? _isSupportedPlatformOverride;

  const GeminiNanoService({
    MethodChannel? channel,
    @visibleForTesting bool? isAndroidOverride,
    @visibleForTesting bool? isSupportedPlatformOverride,
  }) : _channel = channel ?? _defaultChannel,
       _isSupportedPlatformOverride =
           isSupportedPlatformOverride ?? isAndroidOverride;

  bool get _isSupportedPlatform =>
      _isSupportedPlatformOverride ??
      (!kIsWeb && (Platform.isIOS || Platform.isAndroid));

  /// Checks whether the current device supports on-device image description.
  Future<GeminiNanoAvailability> checkAvailability() async {
    if (!_isSupportedPlatform) {
      return GeminiNanoAvailability.unavailable;
    }
    try {
      final String? status = await _channel.invokeMethod<String>(
        'checkAvailability',
      );
      return GeminiNanoAvailability.fromChannelValue(status);
    } on MissingPluginException {
      return GeminiNanoAvailability.unavailable;
    } on PlatformException {
      return GeminiNanoAvailability.unavailable;
    } catch (_) {
      return GeminiNanoAvailability.unavailable;
    }
  }

  /// Generates an on-device Alt-Text description from raw image bytes
  /// (for example, a built-in background asset).
  Future<GeminiNanoDescriptionResult> describeImageBytes(
    Uint8List imageBytes, {
    String? targetLanguage,
  }) async {
    if (!_isSupportedPlatform) {
      return const GeminiNanoDescriptionResult(errorCode: 'unavailable');
    }
    return _invokeDescribe({
      'imageBytes': imageBytes,
      if (targetLanguage != null && targetLanguage.trim().isNotEmpty)
        'targetLanguage': targetLanguage.trim(),
    });
  }

  /// Generates an on-device Alt-Text description from a local image file path
  /// (for example, a stock photo or custom gallery image).
  Future<GeminiNanoDescriptionResult> describeImageFile(
    String imagePath, {
    String? targetLanguage,
  }) async {
    if (!_isSupportedPlatform) {
      return const GeminiNanoDescriptionResult(errorCode: 'unavailable');
    }
    return _invokeDescribe({
      'imagePath': imagePath,
      if (targetLanguage != null && targetLanguage.trim().isNotEmpty)
        'targetLanguage': targetLanguage.trim(),
    });
  }

  Future<GeminiNanoDescriptionResult> _invokeDescribe(
    Map<String, Object> arguments,
  ) async {
    try {
      final String? result = await _channel.invokeMethod<String>(
        'describeImage',
        arguments,
      );
      final String trimmed = (result ?? '').trim();
      if (trimmed.isEmpty) {
        return const GeminiNanoDescriptionResult(errorCode: 'empty_result');
      }
      return GeminiNanoDescriptionResult(description: trimmed);
    } on PlatformException catch (e) {
      return GeminiNanoDescriptionResult(errorCode: e.code);
    } on MissingPluginException {
      return const GeminiNanoDescriptionResult(errorCode: 'unavailable');
    } catch (_) {
      return const GeminiNanoDescriptionResult(errorCode: 'inference_error');
    }
  }
}
