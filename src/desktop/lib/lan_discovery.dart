import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:nsd/nsd.dart' as nsd;

class NearbyDevice {
  final String id;
  final String name;
  final NearbyEndpoint endpoint;
  const NearbyDevice(this.id, this.name, this.endpoint);
}

class LanDiscovery extends ChangeNotifier {
  static const serviceType = '_lanchat._tcp';
  final DeviceSession session;
  nsd.Discovery? _browser;
  nsd.Registration? _registration;
  String? _advertisedIpv4;
  Future<void>? _starting;
  bool _disposed = false;
  int _scan = 0;
  List<NearbyDevice> devices = [];
  String? error;

  LanDiscovery(this.session);

  Future<void> refresh() => _starting ??= _start().whenComplete(() => _starting = null);

  Future<void> _start() async {
    if (_disposed || session.port == 0) return;
    error = null;
    await session.refreshLanAddresses();
    if (_disposed) return;
    await Future.wait([_advertise(), _browse()]);
    if (!_disposed) await _resolveServices();
  }

  Future<void> _advertise() async {
    final ipv4 = session.addresses.take(8).join(',');
    if (_registration != null && ipv4 == _advertisedIpv4) return;
    try {
      if (_registration case final previous?) {
        _registration = null;
        await nsd.unregister(previous);
      }
      if (_disposed) return;
      final registration = await nsd.register(
        nsd.Service(
          name: 'LanChat-${session.deviceId.substring(0, 16)}',
          type: serviceType,
          port: session.port,
          txt: {
            'id': Uint8List.fromList(utf8.encode(session.deviceId)),
            'name': Uint8List.fromList(utf8.encode(session.deviceName)),
            'ipv4': Uint8List.fromList(utf8.encode(ipv4)),
          },
        ),
      );
      if (_disposed) {
        await nsd.unregister(registration);
      } else {
        _registration = registration;
        _advertisedIpv4 = ipv4;
      }
    } catch (_) {
      error = '无法发布本机。请检查本地网络权限，也可以让对方手动输入本机 IP。';
    }
  }

  Future<void> _browse() async {
    if (_browser != null) return;
    try {
      final browser = await nsd.startDiscovery(serviceType, autoResolve: false);
      if (_disposed) {
        await nsd.stopDiscovery(browser);
      } else {
        _browser = browser;
        browser.addListener(_servicesChanged);
      }
    } catch (_) {
      error = '无法自动发现。请检查本地网络权限，或手动输入对方 IP。';
    }
  }

  void _servicesChanged() => unawaited(_resolveServices());

  Future<void> _resolveServices() async {
    final scan = ++_scan;
    final found = _browser?.services.where((service) => service.name?.startsWith('LanChat-') ?? false) ?? const <nsd.Service>[];
    final resolved = await Future.wait(found.take(24).map(_resolve));
    if (_disposed || scan != _scan) return;
    final unique = {for (final device in resolved.nonNulls) device.id: device};
    devices = unique.values.toList()..sort((a, b) => a.name.compareTo(b.name));
    session.updateNearbyEndpoints({for (final device in devices) device.id: device.endpoint});
    notifyListeners();
  }

  Future<NearbyDevice?> _resolve(nsd.Service discovered) async {
    try {
      final service = await nsd.resolve(discovered).timeout(const Duration(seconds: 4));
      String txt(String key) => utf8.decode(service.txt?[key] ?? const [], allowMalformed: true);
      final id = txt('id');
      final port = service.port;
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id) || id == session.deviceId || port == null || port < 1 || port > 65535) return null;
      final addresses = <InternetAddress>{...?service.addresses};
      final host = service.host;
      if (addresses.where(isLanAddress).isEmpty && host != null && RegExp(r'^[a-zA-Z0-9_.-]+\.local\.?$').hasMatch(host)) {
        try {
          addresses.addAll(await InternetAddress.lookup(host, type: InternetAddressType.IPv4).timeout(const Duration(seconds: 2)));
        } catch (_) {
          // Some Windows and Wi-Fi configurations only return TXT addresses.
        }
      }
      for (final value in txt('ipv4').split(',').take(8)) {
        final address = InternetAddress.tryParse(value);
        if (address != null) addresses.add(address);
      }
      final hosts = addresses.where(isLanAddress).map((address) => address.address).take(8).toList();
      if (hosts.isEmpty) return null;
      final name = txt('name').trim();
      return NearbyDevice(id, name.isEmpty ? 'Island ${id.substring(0, 8)}' : String.fromCharCodes(name.runes.take(80)), NearbyEndpoint(hosts, port));
    } catch (_) {
      return null;
    }
  }

  Future<void> _release() async {
    try {
      if (_browser case final browser?) await nsd.stopDiscovery(browser);
    } catch (_) {
      // Native discovery might already have been stopped.
    }
    try {
      if (_registration case final registration?) await nsd.unregister(registration);
    } catch (_) {
      // The native registration may have expired when the network changed.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _browser?.removeListener(_servicesChanged);
    session.updateNearbyEndpoints({});
    unawaited(_release());
    super.dispose();
  }
}
