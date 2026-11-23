import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fraya_mobile/core/services/osm_places_service.dart';

class _FakeDio implements Dio {
  _FakeDio(this._body, {this.fail = false});

  final Object? _body;
  final bool fail;
  Map<String, dynamic>? lastQuery;

  @override
  Future<Response<T>> get<T>(
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
    Options? options,
    ProgressCallback? onReceiveProgress,
  }) async {
    lastQuery = queryParameters;
    if (fail) throw DioException(requestOptions: RequestOptions(path: path));
    return Response<T>(
      data: _body as T,
      statusCode: 200,
      requestOptions: RequestOptions(path: path),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _item({
  String placeId = 'osm:N42',
  String mainText = 'Marché Gouro',
}) => {
  'placeId': placeId,
  'mainText': mainText,
  'secondaryText': 'Saint-Michel, Adjamé',
  'description': '$mainText, Saint-Michel, Adjamé',
  'latitude': 5.3397,
  'longitude': -4.0267,
  'types': ['amenity', 'marketplace'],
  'distanceMeters': 820,
};

void main() {
  test('convertit une réponse en suggestions avec coordonnées locales', () {
    final result = OsmPlacesService.parse([_item()]);

    expect(result, hasLength(1));
    final suggestion = result.single;
    expect(suggestion.placeId, 'osm:N42');
    expect(suggestion.mainText, 'Marché Gouro');
    expect(suggestion.secondaryText, 'Saint-Michel, Adjamé');
    expect(suggestion.distanceMeters, 820);
    final details = suggestion.localDetails!;
    expect(details.latitude, 5.3397);
    expect(details.longitude, -4.0267);
    expect(details.hasValidCoordinates, isTrue);
  });

  test('accepte une réponse enveloppée et écarte les éléments invalides', () {
    final result = OsmPlacesService.parse({
      'data': [
        _item(),
        _item(placeId: 'ChIJgoogle'),
        _item(mainText: ''),
        {'placeId': 'osm:N7', 'mainText': 'Sans coordonnées'},
        'pas un objet',
      ],
    });

    expect(result.map((s) => s.placeId), ['osm:N42']);
    expect(OsmPlacesService.parse(null), isEmpty);
    expect(OsmPlacesService.parse({'message': 'x'}), isEmpty);
  });

  test('envoie la saisie et la position au serveur', () async {
    final dio = _FakeDio([_item()]);

    final result = await OsmPlacesService(
      dio: dio,
    ).search('marché gouro', originLat: 5.3, originLng: -4.0);

    expect(result, hasLength(1));
    expect(dio.lastQuery, {
      'input': 'marché gouro',
      'currentLat': 5.3,
      'currentLng': -4.0,
    });
  });

  test('rend une liste vide si le serveur est injoignable', () async {
    final result = await OsmPlacesService(
      dio: _FakeDio(null, fail: true),
    ).search('marché gouro');

    expect(result, isEmpty);
  });

  test('reconnaît les identifiants OpenStreetMap', () {
    expect(isOsmPlaceId('osm:W123'), isTrue);
    expect(isOsmPlaceId('ChIJN1t_tDeuEmsRUsoyG83frY4'), isFalse);
    expect(isOsmPlaceId('manual_map_1'), isFalse);
  });
}
