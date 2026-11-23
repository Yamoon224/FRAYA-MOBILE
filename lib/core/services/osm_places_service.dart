import 'package:dio/dio.dart';

import '../../data/sources/api_client.dart';
import '../models/places_models.dart';
import '../utils/logger.dart';

final _log = AppLogger.instance;

/// Préfixe des identifiants de lieux OpenStreetMap : ils n'existent pas chez Google.
const osmPlaceIdPrefix = 'osm:';

bool isOsmPlaceId(String placeId) => placeId.startsWith(osmPlaceIdPrefix);

/// Autocomplétion gratuite via le serveur Fraya (Photon / OpenStreetMap).
///
/// Chaque suggestion arrive avec ses coordonnées (`localDetails`) : la sélectionner n'appelle ni Place
/// Details ni Google. Toute indisponibilité (serveur, session, fonction désactivée côté serveur) rend une
/// liste vide, et l'appelant retombe sur Google comme avant.
class OsmPlacesService {
  OsmPlacesService({Dio? dio}) : _dio = dio;

  final Dio? _dio;

  Future<List<PlaceSuggestion>> search(
    String query, {
    double? originLat,
    double? originLng,
    CancelToken? cancelToken,
  }) async {
    try {
      final dio = _dio ?? ApiClient.instance.dio;
      final response = await dio.get(
        '/rides/maps/places-search',
        queryParameters: {
          'input': query,
          if (originLat != null && originLng != null) ...{
            'currentLat': originLat,
            'currentLng': originLng,
          },
        },
        cancelToken: cancelToken,
      );
      if (response.statusCode != 200) return const [];
      return parse(response.data);
    } catch (e) {
      if (e is DioException && CancelToken.isCancel(e)) return const [];
      _log.warning('OsmPlacesService.search: $e');
      return const [];
    }
  }

  /// Réponse parfois enveloppée : `{ data: [...] }`.
  static List<PlaceSuggestion> parse(Object? body) {
    var current = body;
    for (var depth = 0; depth < 3 && current is Map; depth++) {
      current = current['data'];
    }
    if (current is! List) return const [];

    final suggestions = <PlaceSuggestion>[];
    for (final item in current) {
      if (item is! Map) continue;
      final placeId = (item['placeId'] ?? '').toString();
      final lat = (item['latitude'] as num?)?.toDouble();
      final lng = (item['longitude'] as num?)?.toDouble();
      final mainText = (item['mainText'] ?? '').toString().trim();
      if (!isOsmPlaceId(placeId) || lat == null || lng == null) continue;
      if (mainText.isEmpty) continue;

      final secondary = (item['secondaryText'] ?? '').toString().trim();
      final description = (item['description'] ?? mainText).toString();
      suggestions.add(
        PlaceSuggestion(
          placeId: placeId,
          description: secondary.isNotEmpty ? secondary : mainText,
          mainText: mainText,
          secondaryText: secondary,
          distanceMeters: (item['distanceMeters'] as num?)?.toInt(),
          localDetails: PlaceDetails(
            placeId: placeId,
            name: mainText,
            address: description,
            latitude: lat,
            longitude: lng,
            types:
                (item['types'] as List?)?.map((e) => '$e').toList() ?? const [],
            localityLabel: secondary.isEmpty ? null : secondary,
          ),
        ),
      );
    }
    return suggestions;
  }
}
