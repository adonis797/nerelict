import 'proxy_diagnostics.dart';

enum PlaybackFallbackAction { fallbackDirect, showError }

String composePlaybackErrorMessage(
  String summary, {
  String? proxyReason,
  required bool fellBackToDirect,
}) {
  final reason = cleanProxyReason(proxyReason);
  if (reason == null) return summary;
  final source = reason.startsWith('启动失败') ? '代理$reason' : '代理回源 $reason';
  final detail = fellBackToDirect ? '$source（已回退直连仍失败）' : source;
  return '$detail · $summary';
}

class PlaybackFallback {
  bool _usingProxy = false;
  bool _proxyDisabled = false;
  String? _proxyFailure;

  bool get usingProxy => _usingProxy;
  bool get proxyDisabled => _proxyDisabled;
  String? get proxyFailure => _proxyFailure;
  bool get canUseProxy => !_proxyDisabled;

  void startProxyAttempt() {
    _usingProxy = true;
  }

  void startDirectAttempt() {
    _usingProxy = false;
  }

  void markProxyStartFailure(Object error) {
    _proxyFailure = describeProxySetupFailure(error);
    _proxyDisabled = true;
    _usingProxy = false;
  }

  PlaybackFallbackAction onFailure({String? liveProxyError}) {
    if (_usingProxy && !_proxyDisabled) {
      _proxyFailure = cleanProxyReason(liveProxyError) ?? _proxyFailure;
      _proxyDisabled = true;
      _usingProxy = false;
      return PlaybackFallbackAction.fallbackDirect;
    }
    return PlaybackFallbackAction.showError;
  }

  String? reasonForFailure(String? liveProxyError) {
    if (_usingProxy) return cleanProxyReason(liveProxyError);
    return cleanProxyReason(_proxyFailure);
  }

  String formatError(String summary, {String? liveProxyError}) {
    final reason = reasonForFailure(liveProxyError);
    return composePlaybackErrorMessage(
      summary,
      proxyReason: reason,
      fellBackToDirect: !_usingProxy && _proxyDisabled && reason != null,
    );
  }

  void directStartedSuccessfully() {
    if (!_usingProxy) _proxyFailure = null;
  }

  void manualRetry() {
    _proxyDisabled = false;
    _proxyFailure = null;
    _usingProxy = false;
  }
}
