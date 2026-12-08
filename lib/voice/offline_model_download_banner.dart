import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'package:mulit_ai_flutter/i18n/strings.dart';
import 'package:mulit_ai_flutter/ui/ios_style.dart';
import 'package:mulit_ai_flutter/voice/system_voice.dart';

class OfflineModelDownloadBanner extends StatelessWidget {
  const OfflineModelDownloadBanner({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: SystemVoice.offlineDownloads,
    child: child,
    builder: (context, downloads, child) => Column(
      children: [
        if (downloads.isNotEmpty)
          Material(
            color: IosColors.surface,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  children: [
                    for (final MapEntry(:key, :value) in downloads.entries)
                      _DownloadProgress(pack: key, download: value),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: MediaQuery(
            data: MediaQuery.of(context)
                .removePadding(removeTop: downloads.isNotEmpty),
            child: child!,
          ),
        ),
      ],
    ),
  );
}

class _DownloadProgress extends StatelessWidget {
  const _DownloadProgress({required this.pack, required this.download});

  final OfflineModelPack pack;
  final OfflineModelDownload download;

  @override
  Widget build(BuildContext context) {
    final progress = download.progress;
    final fraction = progress?.fraction;
    final rate = download.bytesPerSecond;
    final status = switch ((progress, fraction)) {
      (null, _) => T('i18n.offline_model_download_preparing'),
      (OfflineModelProgress(verifying: true), _) => T(
        'i18n.offline_model_download_checking',
      ),
      (_, final double fraction) => [
        '${(fraction * 100).floor()}%',
        if (rate != null) formatOfflineModelSpeed(rate),
      ].join(' · '),
      _ => T('i18n.offline_model_download_preparing'),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Column(
        children: [
          Row(
            children: [
              Icon(
                CupertinoIcons.arrow_down_circle,
                size: 16,
                color: IosColors.blue,
              ),
              const SizedBox(width: 7),
              Expanded(
                flex: 4,
                child: Text(
                  pack.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: IosColors.label,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 3,
                child: Text(
                  status,
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: IosColors.label, fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          LinearProgressIndicator(
            value: fraction ?? 0,
            minHeight: 3,
            color: IosColors.blue,
            backgroundColor: IosColors.separator,
            borderRadius: BorderRadius.circular(2),
            semanticsLabel: pack.label,
          ),
        ],
      ),
    );
  }
}
