import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  runApp(const RoutePlannerApp());
}

class RoutePlannerApp extends StatelessWidget {
  const RoutePlannerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Построение маршрута',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        useMaterial3: true,
      ),
      home: const RouteMapScreen(),
    );
  }
}

class RouteMapScreen extends StatefulWidget {
  const RouteMapScreen({super.key});

  @override
  State<RouteMapScreen> createState() => _RouteMapScreenState();
}

class _RouteMapScreenState extends State<RouteMapScreen> {
  static const String _historyKey = 'route_history_entries';
  static const int _maxHistoryEntries = 50;
  static final LatLng _defaultCenter = LatLng(55.751244, 37.618423);

  final MapController _mapController = MapController();
  final List<RouteHistoryEntry> _history = <RouteHistoryEntry>[];

  LatLng? _currentLocation;
  LatLng? _startPoint;
  LatLng? _endPoint;
  List<LatLng> _routePoints = <LatLng>[];

  String _startAddress = 'Не выбрано';
  String _endAddress = 'Не выбрано';
  String _routeDistanceText = '-';
  String _routeDurationText = '-';
  String? _statusMessage;
  bool _isLoading = false;
  PointSelectionMode _selectionMode = PointSelectionMode.start;

  @override
  void initState() {
    super.initState();
    _loadHistory();
    unawaited(_resolveCurrentLocation(animate: false));
  }

  Future<void> _loadHistory() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final List<String> raw = prefs.getStringList(_historyKey) ?? <String>[];
    final List<RouteHistoryEntry> parsed = raw
        .map((String item) => RouteHistoryEntry.fromJson(jsonDecode(item)))
        .toList();
    if (!mounted) {
      return;
    }
    setState(() {
      _history
        ..clear()
        ..addAll(parsed);
    });
  }

  Future<void> _saveHistory() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final List<String> serialized =
        _history.map((RouteHistoryEntry e) => jsonEncode(e.toJson())).toList();
    await prefs.setStringList(_historyKey, serialized);
  }

  Future<void> _resolveCurrentLocation({bool animate = true}) async {
    setState(() {
      _statusMessage = null;
    });
    try {
      final bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        _setError('Служба геолокации выключена.');
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        _setError('Нет доступа к местоположению.');
        return;
      }

      final Position position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      final LatLng location = LatLng(position.latitude, position.longitude);
      if (!mounted) {
        return;
      }
      setState(() {
        _currentLocation = location;
      });
      if (animate) {
        _mapController.move(location, 14);
      }
    } on Exception {
      _setError('Не удалось определить местоположение.');
    }
  }

  void _setError(String message) {
    setState(() {
      _statusMessage = message;
      _isLoading = false;
    });
  }

  Future<String> _reverseGeocode(LatLng point) async {
    final Uri uri = Uri.parse(
      'https://nominatim.openstreetmap.org/reverse'
      '?format=jsonv2&lat=${point.latitude}&lon=${point.longitude}',
    );
    final http.Response response = await _requestJson(
      uri,
      headers: <String, String>{'User-Agent': 'prakt10-flutter-app'},
      timeoutMessage: 'Не удалось получить адрес (проблема с интернетом).',
    );
    if (response.statusCode != 200) {
      throw Exception('Reverse geocoding failed');
    }
    final Map<String, dynamic> json = jsonDecode(response.body);
    return (json['display_name'] as String?)?.trim().isNotEmpty == true
        ? json['display_name'] as String
        : 'Адрес не найден';
  }

  Future<RouteInfo> _fetchRoute(LatLng start, LatLng end) async {
    final Uri uri = Uri.parse(
      'https://router.project-osrm.org/route/v1/driving/'
      '${start.longitude},${start.latitude};${end.longitude},${end.latitude}'
      '?overview=full&geometries=geojson',
    );
    final http.Response response = await _requestJson(
      uri,
      timeoutMessage: 'Сервис маршрутов недоступен. Проверьте интернет.',
    );
    if (response.statusCode != 200) {
      throw Exception('Routing service unavailable');
    }
    final Map<String, dynamic> json = jsonDecode(response.body);
    final List<dynamic>? routes = json['routes'] as List<dynamic>?;
    if (routes == null || routes.isEmpty) {
      throw Exception('Маршрут не построен');
    }
    final Map<String, dynamic> firstRoute = routes.first as Map<String, dynamic>;
    final double distance = (firstRoute['distance'] as num).toDouble();
    final double duration = (firstRoute['duration'] as num).toDouble();
    final List<LatLng> routePoints = _parseGeoJsonCoordinates(firstRoute);
    if (routePoints.isEmpty) {
      throw Exception('Маршрут не построен');
    }
    return RouteInfo(
      points: routePoints,
      distanceMeters: distance,
      durationSeconds: duration,
    );
  }

  Future<void> _buildRoute() async {
    if (_startPoint == null || _endPoint == null) {
      _setError('Выберите начальную и конечную точки.');
      return;
    }
    setState(() {
      _isLoading = true;
      _statusMessage = null;
    });
    try {
      final List<dynamic> results = await Future.wait<dynamic>(<Future<dynamic>>[
        _reverseGeocode(_startPoint!),
        _reverseGeocode(_endPoint!),
        _fetchRoute(_startPoint!, _endPoint!),
      ]);
      final String startAddress = results[0] as String;
      final String endAddress = results[1] as String;
      final RouteInfo routeInfo = results[2] as RouteInfo;

      final RouteHistoryEntry entry = RouteHistoryEntry(
        startAddress: startAddress,
        endAddress: endAddress,
        distanceKm: routeInfo.distanceMeters / 1000,
        durationMinutes: routeInfo.durationSeconds / 60,
        builtAt: DateTime.now(),
        startLatitude: _startPoint!.latitude,
        startLongitude: _startPoint!.longitude,
        endLatitude: _endPoint!.latitude,
        endLongitude: _endPoint!.longitude,
      );

      if (!mounted) {
        return;
      }
      setState(() {
        _startAddress = startAddress;
        _endAddress = endAddress;
        _routePoints = routeInfo.points;
        _routeDistanceText = '${(routeInfo.distanceMeters / 1000).toStringAsFixed(2)} км';
        _routeDurationText = '${(routeInfo.durationSeconds / 60).round()} мин';
        _history.insert(0, entry);
        if (_history.length > _maxHistoryEntries) {
          _history.removeRange(_maxHistoryEntries, _history.length);
        }
        _isLoading = false;
      });

      await _saveHistory();
      _fitRouteBounds(_routePoints);
    } on TimeoutException {
      _setError('Превышено время ожидания. Проверьте подключение к интернету.');
    } on Exception catch (error) {
      _setError(error.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> _routeFromCurrentLocation() async {
    if (_endPoint == null) {
      _setError('Сначала выберите точку назначения.');
      return;
    }
    if (_currentLocation == null) {
      await _resolveCurrentLocation();
      if (_currentLocation == null) {
        return;
      }
    }
    setState(() {
      _startPoint = _currentLocation;
    });
    await _buildRoute();
  }

  void _onMapTap(TapPosition _, LatLng point) {
    setState(() {
      _statusMessage = null;
      if (_selectionMode == PointSelectionMode.start) {
        _startPoint = point;
      } else {
        _endPoint = point;
      }
      _routePoints.clear();
      _startAddress = 'Не выбрано';
      _endAddress = 'Не выбрано';
      _routeDistanceText = '-';
      _routeDurationText = '-';
    });
  }

  void _resetRoute() {
    setState(() {
      _startPoint = null;
      _endPoint = null;
      _routePoints = <LatLng>[];
      _startAddress = 'Не выбрано';
      _endAddress = 'Не выбрано';
      _routeDistanceText = '-';
      _routeDurationText = '-';
      _statusMessage = null;
      _selectionMode = PointSelectionMode.start;
    });
  }

  void _swapPoints() {
    if (_startPoint == null || _endPoint == null) {
      _setError('Для обмена сначала выберите обе точки.');
      return;
    }
    setState(() {
      final LatLng? oldStart = _startPoint;
      _startPoint = _endPoint;
      _endPoint = oldStart;
      _routePoints = <LatLng>[];
      _startAddress = 'Не выбрано';
      _endAddress = 'Не выбрано';
      _routeDistanceText = '-';
      _routeDurationText = '-';
      _statusMessage = null;
    });
  }

  Future<void> _restoreHistoryEntry(RouteHistoryEntry entry) async {
    final LatLng? startPoint = entry.startPoint;
    final LatLng? endPoint = entry.endPoint;
    if (startPoint == null || endPoint == null) {
      _setError('Для этой записи нет координат. Постройте маршрут заново.');
      return;
    }
    setState(() {
      _startPoint = startPoint;
      _endPoint = endPoint;
      _selectionMode = PointSelectionMode.end;
      _statusMessage = null;
    });
    await _buildRoute();
  }

  Future<void> _deleteHistoryEntry(RouteHistoryEntry entry) async {
    setState(() {
      _history.remove(entry);
    });
    await _saveHistory();
  }

  Future<void> _openHistoryScreen() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => HistoryScreen(
          history: _history,
          onClearAll: _clearHistory,
          onRestore: _restoreHistoryEntry,
          onDeleteEntry: _deleteHistoryEntry,
        ),
      ),
    );
  }

  Future<void> _clearHistory() async {
    setState(() {
      _history.clear();
    });
    await _saveHistory();
  }

  void _fitRouteBounds(List<LatLng> points) {
    if (points.length < 2) {
      return;
    }
    final double minLat = points.map((LatLng p) => p.latitude).reduce(min);
    final double maxLat = points.map((LatLng p) => p.latitude).reduce(max);
    final double minLng = points.map((LatLng p) => p.longitude).reduce(min);
    final double maxLng = points.map((LatLng p) => p.longitude).reduce(max);
    _mapController.fitCamera(
      CameraFit.bounds(
        bounds: LatLngBounds(
          LatLng(minLat, minLng),
          LatLng(maxLat, maxLng),
        ),
        padding: const EdgeInsets.all(48),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final List<Marker> markers = <Marker>[
      if (_currentLocation != null)
        Marker(
          width: 40,
          height: 40,
          point: _currentLocation!,
          child: const Icon(Icons.my_location, color: Colors.blue, size: 28),
        ),
      if (_startPoint != null)
        Marker(
          width: 44,
          height: 44,
          point: _startPoint!,
          child: const Icon(Icons.location_on, color: Colors.green, size: 34),
        ),
      if (_endPoint != null)
        Marker(
          width: 44,
          height: 44,
          point: _endPoint!,
          child: const Icon(Icons.flag, color: Colors.red, size: 32),
        ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Построение маршрута'),
        actions: <Widget>[
          IconButton(
            icon: const Icon(Icons.history),
            onPressed: _openHistoryScreen,
            tooltip: 'История маршрутов',
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          Expanded(
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: _currentLocation ?? _defaultCenter,
                initialZoom: 10,
                onTap: _onMapTap,
              ),
              children: <Widget>[
                TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.example.prakt10',
                ),
                if (_routePoints.isNotEmpty)
                  PolylineLayer(
                    polylines: <Polyline>[
                      Polyline(
                        points: _routePoints,
                        color: Colors.blue,
                        strokeWidth: 5,
                      ),
                    ],
                  ),
                MarkerLayer(markers: markers),
              ],
            ),
          ),
          _buildInfoPanel(),
        ],
      ),
      floatingActionButton: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        children: <Widget>[
          FloatingActionButton.small(
            heroTag: 'current_location',
            onPressed: _resolveCurrentLocation,
            tooltip: 'Текущее местоположение',
            child: const Icon(Icons.my_location),
          ),
          const SizedBox(height: 12),
          FloatingActionButton.small(
            heroTag: 'reset_route',
            onPressed: _resetRoute,
            tooltip: 'Сбросить маршрут',
            child: const Icon(Icons.refresh),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoPanel() {
    return ColoredBox(
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              'Тап по карте установит: '
              '${_selectionMode == PointSelectionMode.start ? 'старт' : 'финиш'}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            SegmentedButton<PointSelectionMode>(
              segments: const <ButtonSegment<PointSelectionMode>>[
                ButtonSegment<PointSelectionMode>(
                  value: PointSelectionMode.start,
                  icon: Icon(Icons.play_arrow),
                  label: Text('Старт'),
                ),
                ButtonSegment<PointSelectionMode>(
                  value: PointSelectionMode.end,
                  icon: Icon(Icons.flag),
                  label: Text('Финиш'),
                ),
              ],
              selected: <PointSelectionMode>{_selectionMode},
              onSelectionChanged: (Set<PointSelectionMode> value) {
                setState(() {
                  _selectionMode = value.first;
                });
              },
            ),
            const SizedBox(height: 8),
            Text('Старт: $_startAddress', maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 4),
            Text('Финиш: $_endAddress', maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 6),
            Row(
              children: <Widget>[
                Text('Расстояние: $_routeDistanceText'),
                const SizedBox(width: 16),
                Text('Время: $_routeDurationText'),
              ],
            ),
            if (_statusMessage != null) ...<Widget>[
              const SizedBox(height: 6),
              Text(_statusMessage!, style: const TextStyle(color: Colors.red)),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                ElevatedButton.icon(
                  onPressed: _isLoading ? null : _buildRoute,
                  icon: _isLoading
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.alt_route),
                  label: const Text('Построить'),
                ),
                ElevatedButton.icon(
                  onPressed: _isLoading ? null : _routeFromCurrentLocation,
                  icon: const Icon(Icons.navigation),
                  label: const Text('От меня'),
                ),
                OutlinedButton.icon(
                  onPressed: _isLoading ? null : _swapPoints,
                  icon: const Icon(Icons.swap_vert),
                  label: const Text('Поменять'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

enum PointSelectionMode { start, end }

class RouteInfo {
  const RouteInfo({
    required this.points,
    required this.distanceMeters,
    required this.durationSeconds,
  });

  final List<LatLng> points;
  final double distanceMeters;
  final double durationSeconds;
}

class RouteHistoryEntry {
  const RouteHistoryEntry({
    required this.startAddress,
    required this.endAddress,
    required this.distanceKm,
    required this.durationMinutes,
    required this.builtAt,
    this.startLatitude,
    this.startLongitude,
    this.endLatitude,
    this.endLongitude,
  });

  final String startAddress;
  final String endAddress;
  final double distanceKm;
  final double durationMinutes;
  final DateTime builtAt;
  final double? startLatitude;
  final double? startLongitude;
  final double? endLatitude;
  final double? endLongitude;

  LatLng? get startPoint =>
      startLatitude != null && startLongitude != null
          ? LatLng(startLatitude!, startLongitude!)
          : null;

  LatLng? get endPoint =>
      endLatitude != null && endLongitude != null
          ? LatLng(endLatitude!, endLongitude!)
          : null;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'startAddress': startAddress,
      'endAddress': endAddress,
      'distanceKm': distanceKm,
      'durationMinutes': durationMinutes,
      'builtAt': builtAt.toIso8601String(),
      'startLatitude': startLatitude,
      'startLongitude': startLongitude,
      'endLatitude': endLatitude,
      'endLongitude': endLongitude,
    };
  }

  factory RouteHistoryEntry.fromJson(Map<String, dynamic> json) {
    return RouteHistoryEntry(
      startAddress: json['startAddress'] as String,
      endAddress: json['endAddress'] as String,
      distanceKm: (json['distanceKm'] as num).toDouble(),
      durationMinutes: (json['durationMinutes'] as num).toDouble(),
      builtAt: DateTime.parse(json['builtAt'] as String),
      startLatitude: (json['startLatitude'] as num?)?.toDouble(),
      startLongitude: (json['startLongitude'] as num?)?.toDouble(),
      endLatitude: (json['endLatitude'] as num?)?.toDouble(),
      endLongitude: (json['endLongitude'] as num?)?.toDouble(),
    );
  }
}

class HistoryScreen extends StatelessWidget {
  const HistoryScreen({
    super.key,
    required this.history,
    required this.onClearAll,
    required this.onRestore,
    required this.onDeleteEntry,
  });

  final List<RouteHistoryEntry> history;
  final Future<void> Function() onClearAll;
  final Future<void> Function(RouteHistoryEntry entry) onRestore;
  final Future<void> Function(RouteHistoryEntry entry) onDeleteEntry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('История маршрутов'),
        actions: <Widget>[
          if (history.isNotEmpty)
            IconButton(
              onPressed: () async {
                final bool? confirmed = await showDialog<bool>(
                  context: context,
                  builder: (BuildContext dialogContext) {
                    return AlertDialog(
                      title: const Text('Очистить историю?'),
                      content: const Text('Все сохраненные маршруты будут удалены.'),
                      actions: <Widget>[
                        TextButton(
                          onPressed: () => Navigator.of(dialogContext).pop(false),
                          child: const Text('Отмена'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.of(dialogContext).pop(true),
                          child: const Text('Очистить'),
                        ),
                      ],
                    );
                  },
                );
                if (confirmed == true) {
                  await onClearAll();
                }
              },
              tooltip: 'Очистить историю',
              icon: const Icon(Icons.delete_outline),
            ),
        ],
      ),
      body: history.isEmpty
          ? const Center(child: Text('История пока пуста'))
          : ListView.separated(
              itemBuilder: (BuildContext context, int index) {
                final RouteHistoryEntry item = history[index];
                return Dismissible(
                  key: ValueKey<String>(
                    '${item.builtAt.toIso8601String()}_${item.startAddress}',
                  ),
                  direction: DismissDirection.endToStart,
                  onDismissed: (DismissDirection direction) async {
                    await onDeleteEntry(item);
                  },
                  background: Container(
                    color: Colors.red,
                    alignment: Alignment.centerRight,
                    padding: const EdgeInsets.only(right: 16),
                    child: const Icon(Icons.delete, color: Colors.white),
                  ),
                  child: ListTile(
                    leading: const Icon(Icons.route),
                    title: Text(
                      '${item.distanceKm.toStringAsFixed(2)} км • '
                      '${item.durationMinutes.round()} мин',
                    ),
                    subtitle: Text(
                      'Старт: ${item.startAddress}\n'
                      'Финиш: ${item.endAddress}\n'
                      'Дата: ${DateFormat('dd.MM.yyyy HH:mm').format(item.builtAt)}',
                    ),
                    isThreeLine: true,
                    onTap: () async {
                      Navigator.of(context).pop();
                      await onRestore(item);
                    },
                  ),
                );
              },
              separatorBuilder: (BuildContext context, int index) =>
                  const Divider(height: 1),
              itemCount: history.length,
            ),
    );
  }
}

Future<http.Response> _requestJson(
  Uri uri, {
  Map<String, String>? headers,
  required String timeoutMessage,
}) async {
  try {
    return await http
        .get(uri, headers: headers)
        .timeout(const Duration(seconds: 12));
  } on TimeoutException {
    throw Exception(timeoutMessage);
  } on http.ClientException {
    throw Exception(timeoutMessage);
  }
}

List<LatLng> _parseGeoJsonCoordinates(Map<String, dynamic> routeJson) {
  final Map<String, dynamic>? geometry =
      routeJson['geometry'] as Map<String, dynamic>?;
  final List<dynamic>? coordinates = geometry?['coordinates'] as List<dynamic>?;
  if (coordinates == null || coordinates.isEmpty) {
    return <LatLng>[];
  }
  return coordinates
      .whereType<List<dynamic>>()
      .where((List<dynamic> point) => point.length >= 2)
      .map((List<dynamic> point) => LatLng(
            (point[1] as num).toDouble(),
            (point[0] as num).toDouble(),
          ))
      .toList();
}
