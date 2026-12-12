import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';

/// The identity of a transcript. Cloud providers get separate versions per model.
class RecordingTextVersion {
  const RecordingTextVersion._(
    this.name, {
    this.providerId,
    this.model,
    this.displayName,
  });

  static const local = RecordingTextVersion._('local');
  static const qwen = RecordingTextVersion._('qwen');
  static const corrected = RecordingTextVersion._('corrected');
  static const cloud = RecordingTextVersion._('cloud');
  static const values = [local, qwen, corrected, cloud];

  factory RecordingTextVersion.cloudModel({
    required String providerId,
    required String model,
    required String label,
  }) {
    final key = sha256.convert(utf8.encode(jsonEncode([providerId, model])));
    return RecordingTextVersion._(
      'cloud-$key',
      providerId: providerId,
      model: model,
      displayName: label,
    );
  }

  final String name;
  final String? providerId;
  final String? model;
  final String? displayName;

  bool get isCloudModel => providerId != null;
  bool get isAsrModel => this == local || this == qwen || isCloudModel;

  String get label =>
      displayName ??
      T(switch (this) {
        local => 'SenseVoiceSmall',
        qwen => 'i18n.quick_version_qwen',
        corrected => 'i18n.quick_version_corrected',
        _ => 'i18n.quick_version_cloud',
      });

  String get modelLabel => switch (this) {
    local => 'SenseVoiceSmall',
    qwen => 'Qwen',
    _ => label,
  };

  Object toJson() => isCloudModel
      ? {'providerId': providerId, 'model': model, 'label': displayName}
      : name;

  static RecordingTextVersion? fromJson(Object? value) {
    if (value
        case {
          'providerId': final String id,
          'model': final String model,
          'label': final String label,
        }
        when id.isNotEmpty && label.isNotEmpty) {
      return RecordingTextVersion.cloudModel(
        providerId: id,
        model: model,
        label: label,
      );
    }
    return values.where((version) => version.name == value).firstOrNull;
  }

  @override
  bool operator ==(Object other) =>
      other is RecordingTextVersion && other.name == name;

  @override
  int get hashCode => name.hashCode;
}

class RecordingAsrDefault {
  const RecordingAsrDefault(this.sinceMs, this.model);

  final int sinceMs;
  final RecordingTextVersion model;

  Map<String, Object> toJson() => {'since': sinceMs, 'model': model.toJson()};

  static RecordingAsrDefault? fromJson(Object? value) {
    if (value case {'since': final int since, 'model': final Object model}) {
      final parsed = RecordingTextVersion.fromJson(model);
      if (parsed != null && parsed.isAsrModel) {
        return RecordingAsrDefault(since, parsed);
      }
    }
    return null;
  }
}
