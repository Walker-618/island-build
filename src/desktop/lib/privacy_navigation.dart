import 'package:flutter/widgets.dart';

/// Remove modal routes immediately when locking, including while background
/// frames are suspended. Reverse animations could reveal an album on resume.
class PrivacyNavigatorObserver extends NavigatorObserver {
  final List<Route<dynamic>> _routes = [];
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute == null) return;
    final index = _routes.indexOf(oldRoute);
    if (index >= 0) {
      if (newRoute == null) {
        _routes.removeAt(index);
      } else {
        _routes[index] = newRoute;
      }
    }
  }

  void dismissOverlays() {
    for (final route in _routes.reversed.toList()) {
      if (!route.isFirst) navigator?.removeRoute(route);
    }
  }
}
