import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import '../../core/services/address_formatter_service.dart';
import '../../core/services/osm_places_service.dart';
import '../../core/services/places_service.dart';
import '../../core/data/ci_popular_places.dart';
import '../../core/services/popular_destinations_store.dart';
import '../../core/models/places_models.dart';
import 'location_provider.dart';
import 'places_local_suggestions.dart';
import 'places_suggestion_utils.dart';

part 'places_provider.g.dart';

@riverpod
PlacesService placesService(Ref ref) {
  return PlacesService();
}

enum SearchType { pickup, destination }

@Riverpod(keepAlive: true)
class ActiveSearchType extends _$ActiveSearchType {
  @override
  SearchType build() => SearchType.destination;

  void setType(SearchType type) => state = type;
}

@riverpod
class SearchQuery extends _$SearchQuery {
  /// Délai avant de lancer la recherche LOCALE (récents, favoris, lieux populaires) : courte, car
  /// gratuite. L'appel Google, lui, attend [placesGoogleExtraDelay] de plus.
  static const debounce = Duration(milliseconds: 250);

  Timer? _debounceTimer;

  @override
  String build() {
    ref.onDispose(() {
      _debounceTimer?.cancel();
    });
    return '';
  }

  void updateQuery(String query) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () {
      state = query;
    });
  }

  void clear() {
    _debounceTimer?.cancel();
    state = '';
  }
}

/// Pause supplémentaire avant d'interroger Google, une fois les résultats locaux affichés. Elle évite
/// les requêtes payantes pendant que le passager tape encore : si la saisie change, la recherche en
/// cours est abandonnée avant tout appel. Modifiable pour les tests.
Duration placesGoogleExtraDelay = const Duration(milliseconds: 450);

@riverpod
Stream<List<PlaceSuggestion>> placeSuggestions(Ref ref) async* {
  // Met à jour en arrière-plan la liste des destinations fréquentes (au plus une fois par semaine).
  unawaited(PopularDestinationsStore.instance.refreshIfStale());
  final query = ref.watch(searchQueryProvider);
  // Annule la requête Google en cours dès que la frappe change (le provider est
  // reconstruit à chaque nouvelle requête). Enregistré avant tout `await`.
  final cancelToken = CancelToken();
  ref.onDispose(() {
    if (!cancelToken.isCancelled) cancelToken.cancel('query changed');
  });
  if (query.isEmpty) {
    yield [];
    return;
  }
  final normalizedQuery = normalizePlaceSearchQuery(query);
  if (normalizedQuery.isEmpty) {
    yield [];
    return;
  }

  // Base locale : lieux récents / favoris / enregistrés (Domicile, Travail…)
  // puis lieux populaires d'Abidjan. Aucun appel Google pour ceux-ci.
  final localResults = _withPopularPlaces(
    await localPlaceSuggestions(ref, normalizedQuery),
    normalizedQuery,
  );
  if (localResults.isNotEmpty) {
    yield localResults;
  }

  if (normalizedQuery.length < PlacesService.minAutocompleteQueryLength) {
    if (localResults.isNotEmpty) {
      final position = await ref.read(passengerLocationSnapshotProvider.future);
      final localWithDistance = await localPlaceSuggestions(
        ref,
        normalizedQuery,
        originLat: position?.latitude,
        originLng: position?.longitude,
      );
      if (!samePlaceSuggestionList(localResults, localWithDistance)) {
        yield localWithDistance;
      }
    }
    if (localResults.isEmpty) yield [];
    return;
  }

  // `read` (pas `watch`) : la position sert d'origine pour la distance mais ne
  // doit pas relancer la recherche à chaque tick GPS.
  final position = await ref.read(passengerLocationSnapshotProvider.future);
  final localWithDistance = localResults.isEmpty
      ? localResults
      : _withPopularPlaces(
          await localPlaceSuggestions(
            ref,
            normalizedQuery,
            originLat: position?.latitude,
            originLng: position?.longitude,
          ),
          normalizedQuery,
          originLat: position?.latitude,
          originLng: position?.longitude,
        );
  if (localResults.isNotEmpty &&
      !samePlaceSuggestionList(localResults, localWithDistance)) {
    yield localWithDistance;
  }

  // Assez de lieux locaux dont le NOM correspond : Google ne sert qu'en secours.
  if (strongLocalMatchCount(localWithDistance, normalizedQuery) >=
      localSufficientCount) {
    return;
  }

  // Le passager tape peut-être encore : on attend avant de payer un appel.
  if (placesGoogleExtraDelay > Duration.zero) {
    await Future<void>.delayed(placesGoogleExtraDelay);
  }
  if (!ref.mounted || cancelToken.isCancelled) return;

  // Avant Google : la recherche OpenStreetMap du serveur (gratuite). Si elle suffit, Google n'est pas appelé.
  var withOsm = localWithDistance;
  if (!_looksLikeNumberedAddress(normalizedQuery)) {
    final osmResults = await ref
        .read(osmPlacesServiceProvider)
        .search(
          normalizedQuery,
          originLat: position?.latitude,
          originLng: position?.longitude,
          cancelToken: cancelToken,
        );
    if (!ref.mounted || cancelToken.isCancelled) return;
    if (osmResults.isNotEmpty) {
      withOsm = mergePlaceSuggestions(localWithDistance, osmResults);
      if (!samePlaceSuggestionList(localWithDistance, withOsm)) yield withOsm;
      if (strongLocalMatchCount(withOsm, normalizedQuery) >=
          osmSufficientCount) {
        return;
      }
    }
  }

  final service = ref.read(placesServiceProvider);
  final remoteResults = await service.getAutocompleteSuggestions(
    normalizedQuery,
    originLat: position?.latitude,
    originLng: position?.longitude,
    cancelToken: cancelToken,
  );
  final merged = mergePlaceSuggestions(withOsm, remoteResults);
  if (withOsm.isEmpty || !samePlaceSuggestionList(withOsm, merged)) {
    yield merged;
  }
}

/// Nombre de résultats locaux à partir duquel on n'interroge pas Google.
const localSufficientCount = 3;

/// Nombre de résultats OpenStreetMap dont le NOM correspond à la saisie à partir duquel Google n'est pas
/// appelé. Prudent au départ : à baisser à 1 si les chiffres de la page maps-usage le permettent.
const osmSufficientCount = 2;

final osmPlacesServiceProvider = Provider<OsmPlacesService>(
  (ref) => OsmPlacesService(),
);

/// « 479 rue Docteur Soltié » : l'adressage numéroté d'Abidjan est connu de Google et quasi absent
/// d'OpenStreetMap (comparaison sur 188 adresses réelles). Ces saisies vont directement à Google.
bool _looksLikeNumberedAddress(String query) =>
    RegExp(r'^\d+\s*[a-zA-Zéèêàâîôûç]').hasMatch(query);

List<PlaceSuggestion> _withPopularPlaces(
  List<PlaceSuggestion> local,
  String query, {
  double? originLat,
  double? originLng,
}) {
  final popular = popularPlaceSuggestions(
    query,
    originLat: originLat,
    originLng: originLng,
  );
  if (popular.isEmpty) return local;
  return mergePlaceSuggestions(local, popular).take(5).toList();
}

/// Détails d'une suggestion déjà présents en cache local, pour afficher la
/// commune exacte. N'appelle JAMAIS Google : un Place Details par suggestion
/// affichée casserait la session d'autocomplete et serait facturé à chaque
/// frappe. Le détail est récupéré une seule fois, à la sélection du lieu.
final suggestionDetailsProvider = FutureProvider.family<PlaceDetails?, String>((
  ref,
  placeId,
) async {
  if (placeId.isEmpty) return null;
  return ref.read(placesServiceProvider).getCachedPlaceDetails(placeId);
});

@Riverpod(keepAlive: true)
class SelectedPickup extends _$SelectedPickup {
  static const _addressFormatter = AddressFormatterService();

  @override
  PlaceDetails? build() {
    return null;
  }

  Future<bool> selectPlace(String placeId) async {
    final service = ref.read(placesServiceProvider);
    final details = await service.getPlaceDetails(placeId);
    // Échec réseau : on garde le lieu déjà choisi au lieu de l'effacer.
    if (details == null) return false;
    state = details.copyWith(
      address: _addressFormatter.normalize(details.address),
    );
    return true;
  }

  void setPlace(PlaceDetails details) {
    state = details.copyWith(
      address: _addressFormatter.normalize(details.address),
    );
  }

  void clear() {
    state = null;
  }
}

@Riverpod(keepAlive: true)
class SelectedDestination extends _$SelectedDestination {
  static const _addressFormatter = AddressFormatterService();

  @override
  PlaceDetails? build() {
    return null;
  }

  Future<bool> selectPlace(String placeId) async {
    final service = ref.read(placesServiceProvider);
    final details = await service.getPlaceDetails(placeId);
    // Échec réseau : on garde le lieu déjà choisi au lieu de l'effacer.
    if (details == null) return false;
    state = details.copyWith(
      address: _addressFormatter.normalize(details.address),
    );
    return true;
  }

  void setPlace(PlaceDetails details) {
    state = details.copyWith(
      address: _addressFormatter.normalize(details.address),
    );
  }

  void clear() {
    state = null;
  }
}

int _landmarkPriority(PlaceDetails p) {
  const loisirs = {
    'park',
    'amusement_park',
    'tourist_attraction',
    'stadium',
    'museum',
    'aquarium',
    'zoo',
    'movie_theater',
    'spa',
    'gym',
    'bowling_alley',
    'casino',
    'night_club',
  };
  const restos = {
    'restaurant',
    'cafe',
    'bar',
    'bakery',
    'meal_takeaway',
    'meal_delivery',
    'food',
  };
  const hopitaux = {
    'hospital',
    'doctor',
    'dentist',
    'pharmacy',
    'health',
    'physiotherapist',
  };
  const marches = {
    'supermarket',
    'shopping_mall',
    'grocery_or_supermarket',
    'store',
    'market',
    'convenience_store',
    'department_store',
  };

  if (p.types.any(loisirs.contains)) return 1;
  if (p.types.any(restos.contains)) return 2;
  if (p.types.any(hopitaux.contains)) return 3;
  if (p.types.any(marches.contains)) return 4;
  return 5;
}

@riverpod
Future<List<PlaceDetails>> nearbyLandmarks(Ref ref) async {
  unawaited(PopularDestinationsStore.instance.refreshIfStale());
  final service = ref.read(placesServiceProvider);
  final location = await ref.watch(passengerLocationSnapshotProvider.future);
  final results = await service.getNearbyPlaces(
    lat: location?.latitude ?? 5.3245,
    lng: location?.longitude ?? -4.0201,
  );

  return [...results]
    ..sort((a, b) => _landmarkPriority(a).compareTo(_landmarkPriority(b)));
}
