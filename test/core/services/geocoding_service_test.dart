import 'package:dio/dio.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fraya_mobile/core/services/geocoding_service.dart';

class _FakeDio implements Dio {
  _FakeDio(this._payload, {this.fail = false});

  final Map<String, dynamic> _payload;
  final bool fail;
  int calls = 0;

  @override
  Future<Response<T>> get<T>(
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
    Options? options,
    ProgressCallback? onReceiveProgress,
  }) async {
    calls++;
    if (fail) throw DioException(requestOptions: RequestOptions(path: path));
    return Response<T>(
      data: _payload as T,
      statusCode: 200,
      requestOptions: RequestOptions(path: path),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() {
    dotenv.loadFromString(envString: 'GOOGLE_PLACES_API_KEY=test-key');
  });

  test(
    'promotes sublocality commune over Abidjan for reverse geocoding',
    () async {
      final dio = _FakeDio(<String, dynamic>{
        'status': 'OK',
        'results': <Map<String, dynamic>>[
          <String, dynamic>{
            'formatted_address': "Rue Konan, Cocody, Abidjan, Cote d'Ivoire",
            'address_components': <Map<String, dynamic>>[
              <String, dynamic>{
                'long_name': 'Abidjan',
                'types': <String>['locality'],
              },
              <String, dynamic>{
                'long_name': 'Cocody',
                'types': <String>['sublocality_level_1'],
              },
              <String, dynamic>{
                'long_name': 'Rue Konan',
                'types': <String>['route'],
              },
              <String, dynamic>{
                'long_name': '36',
                'types': <String>['street_number'],
              },
            ],
          },
        ],
      });

      final service = GeocodingService(dio: dio);
      final result = await service.reverseGeocode(5.3, -3.9);

      expect(result['commune'], 'Cocody');
      expect(result['formatted'], '36 Rue Konan, Cocody');
    },
  );

  test('selects a precise route instead of a plus code result', () async {
    final dio = _FakeDio(<String, dynamic>{
      'status': 'OK',
      'results': <Map<String, dynamic>>[
        <String, dynamic>{
          'types': <String>['plus_code'],
          'formatted_address': '8XJV+77P, Abidjan',
          'address_components': <Map<String, dynamic>>[
            <String, dynamic>{
              'long_name': '8XJV+77P',
              'types': <String>['plus_code'],
            },
            <String, dynamic>{
              'long_name': 'Abidjan',
              'types': <String>['locality'],
            },
          ],
        },
        <String, dynamic>{
          'types': <String>['route'],
          'formatted_address': 'Avenue Aka, Cocody, Abidjan',
          'address_components': <Map<String, dynamic>>[
            <String, dynamic>{
              'long_name': 'Avenue Aka',
              'types': <String>['route'],
            },
            <String, dynamic>{
              'long_name': 'Cocody',
              'types': <String>['sublocality_level_1'],
            },
            <String, dynamic>{
              'long_name': 'Abidjan',
              'types': <String>['locality'],
            },
          ],
        },
      ],
    });

    final result = await GeocodingService(dio: dio).reverseGeocode(5.3, -3.9);

    expect(result['formatted'], 'Avenue Aka, Cocody');
  });

  group('via le serveur (OpenStreetMap)', () {
    final googleResult = <String, dynamic>{
      'status': 'OK',
      'results': <Map<String, dynamic>>[
        <String, dynamic>{
          'types': <String>['route'],
          'formatted_address': 'Avenue Aka, Cocody, Abidjan',
          'address_components': <Map<String, dynamic>>[
            <String, dynamic>{
              'long_name': 'Avenue Aka',
              'types': <String>['route'],
            },
            <String, dynamic>{
              'long_name': 'Cocody',
              'types': <String>['sublocality_level_1'],
            },
          ],
        },
      ],
    };

    test("utilise le serveur et n'appelle pas Google", () async {
      final google = _FakeDio(googleResult);
      final backend = _FakeDio(<String, dynamic>{
        'formatted': '60 Rue Alexise Gogoua, Saint-Michel, Adjamé',
        'street': '60 Rue Alexise Gogoua',
        'quarter': 'Saint-Michel',
        'commune': 'Adjamé',
        'source': 'photon',
      });

      final result = await GeocodingService(
        dio: google,
        backendDio: backend,
      ).reverseGeocode(5.34, -4.02);

      expect(result['commune'], 'Adjamé');
      expect(result['quartier'], '60 Rue Alexise Gogoua');
      expect(result['placeId'], '');
      expect(backend.calls, 1);
      expect(google.calls, 0);
    });

    test('accepte une réponse enveloppée dans data', () async {
      final backend = _FakeDio(<String, dynamic>{
        'data': <String, dynamic>{
          'formatted': 'Rue Konan, Cocody',
          'street': 'Rue Konan',
          'commune': 'Cocody',
          'source': 'google',
        },
      });
      final google = _FakeDio(googleResult);

      final result = await GeocodingService(
        dio: google,
        backendDio: backend,
      ).reverseGeocode(5.3, -3.9);

      expect(result['commune'], 'Cocody');
      expect(google.calls, 0);
    });

    test('retombe sur Google si le serveur est injoignable', () async {
      final google = _FakeDio(googleResult);
      final backend = _FakeDio(<String, dynamic>{}, fail: true);

      final result = await GeocodingService(
        dio: google,
        backendDio: backend,
      ).reverseGeocode(5.3, -3.9);

      expect(result['formatted'], 'Avenue Aka, Cocody');
      expect(google.calls, 1);
    });

    test(
      'retombe sur Google si le serveur ne rend que des coordonnées',
      () async {
        final google = _FakeDio(googleResult);
        final backend = _FakeDio(<String, dynamic>{
          'formatted': '5.3, -3.9',
          'source': 'coordinates',
        });

        final result = await GeocodingService(
          dio: google,
          backendDio: backend,
        ).reverseGeocode(5.3, -3.9);

        expect(result['formatted'], 'Avenue Aka, Cocody');
        expect(google.calls, 1);
      },
    );
  });
}
