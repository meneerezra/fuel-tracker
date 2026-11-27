import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuel_tracker/api.dart';
import 'package:fuel_tracker/car_repository.dart';
import 'package:fuel_tracker/secure_storage.dart';
import 'package:fuel_tracker/storage_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _token = 1234567890123456;

/// In-memory version of the FastAPI server and fuel-prices.eu.
class FakeServer {
  bool reachable = true;
  bool fuelPricesReachable = true;
  int _nextId = 1;
  final Map<int, Map<String, dynamic>> cars = {};
  final List<String> requests = [];

  Map<String, dynamic> addCar(String name, {double km = 0}) {
    final id = _nextId++;
    return cars[id] = {
      'id': id,
      'name': name,
      'owner_id': 1,
      'km_driven': km,
      'km_treshold': 100.0,
      'total_km_driven': km,
      'consumption': 5.0,
      'fuel_type': 'e95',
      'country_code': 'NL',
    };
  }

  http.Response _json(Object? body, [int status = 200]) =>
      http.Response(jsonEncode(body), status);

  Future<http.Response> handle(http.Request request) async {
    if (request.url.host == 'www.fuel-prices.eu') {
      if (!fuelPricesReachable) throw const SocketException('offline');
      return _json({
        'labels': ['2026-11-16', '2026-11-23'],
        'e95': [2.0, 2.1],
        'diesel': [1.8, null],
      });
    }
    if (!reachable) throw const SocketException('offline');
    requests.add('${request.method} ${request.url.path}');
    final path = request.url.path;
    final body = request.body.isEmpty ? null : jsonDecode(request.body);

    if (path == '/v1/users/me') {
      return _json({
        'id': 1,
        'name': 'Me',
        'is_superuser': false,
        'owned_cars': cars.values.toList(),
        'shared_cars': [],
      });
    }
    if (path == '/v1/cars/' && request.method == 'POST') {
      final car = addCar(body['name'] as String);
      car
        ..['km_treshold'] = body['km_threshold']
        ..['consumption'] = body['consumption']
        ..['fuel_type'] = body['fuel_type']
        ..['country_code'] = body['country_code'];
      return _json(car);
    }
    if (path == '/v1/cars/' && request.method == 'PUT') {
      final car = cars[body['id']];
      if (car == null) return _json({'detail': 'Car does not exist'}, 404);
      car
        ..['name'] = body['name']
        ..['km_treshold'] = body['km_threshold']
        ..['km_driven'] = body['km_driven']
        ..['total_km_driven'] = body['total_km_driven']
        ..['consumption'] = body['consumption']
        ..['fuel_type'] = body['fuel_type']
        ..['country_code'] = body['country_code'];
      return _json(car);
    }
    if (path == '/v1/cars/' && request.method == 'DELETE') {
      cars.remove(body['id']);
      return _json(null);
    }
    final price = RegExp(r'^/v1/cars/(\d+)/price$').firstMatch(path);
    if (price != null) {
      return _json({
        'fuel_price': 2.5,
        'price_per_km': 0.13,
        'price_per_threshold': 12.5,
      });
    }
    final get = RegExp(r'^/v1/cars/(\d+)$').firstMatch(path);
    if (get != null) {
      final car = cars[int.parse(get.group(1)!)];
      if (car == null) return _json({'detail': 'Car does not exist'}, 404);
      return _json(car);
    }
    return _json({'detail': 'Not found'}, 404);
  }
}

void main() {
  late FakeServer server;
  late StorageService storage;
  late AuthStorage auth;

  Future<CarRepository> start({bool withServer = false}) async {
    if (withServer) {
      await storage.saveServerUrl('http://server.test');
      await auth.saveToken(_token);
    }
    await CarRepository.init(storage, auth);
    return CarRepository.instance;
  }

  Future<void> connect(CarRepository repository) async {
    await storage.saveServerUrl('http://server.test');
    await auth.saveToken(_token);
    await repository.serverChanged();
    await repository.sync();
  }

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    storage = StorageService(await SharedPreferences.getInstance());
    auth = AuthStorage(const FlutterSecureStorage());
    server = FakeServer();
    httpClient = MockClient(server.handle);
  });

  test('works without a server', () async {
    final repository = await start();
    expect(repository.hasServer, isFalse);

    var car = await repository.createCar(
      name: 'Golf',
      kmThreshold: 100,
      fuelType: FuelType.e95,
      consumption: 5,
    );
    car = await repository.addKm(car, 12);
    car = await repository.addKm(car, 3);
    car = await repository.editCar(car, car.copyWith(name: 'Polo'));

    final user = await repository.me();
    expect(user.isLocal, isTrue);
    expect(user.ownedCars.single.name, 'Polo');
    expect(user.ownedCars.single.kmDriven, 15);
    // Folded into the create change.
    expect(repository.pendingCount, 1);
    expect(server.requests, isEmpty);

    // Prices come from fuel-prices.eu.
    final price = await repository.getPrice(car);
    expect(price.fuelPrice, 2.1);
    expect(price.pricePerKm, closeTo(0.105, 1e-9));
  });

  test('syncs cars made without a server once one is added', () async {
    final repository = await start();
    var car = await repository.createCar(
      name: 'Golf',
      kmThreshold: 100,
      fuelType: FuelType.e95,
      consumption: 5,
    );
    car = await repository.addKm(car, 20);
    await repository.setTrip(car, 0);
    await repository.addKm(car, 5);
    await storage.saveCurrentCarId(car.id!);

    await connect(repository);

    expect(repository.pendingCount, 0);
    final onServer = server.cars.values.single;
    expect(onServer['name'], 'Golf');
    expect(onServer['km_driven'], 5);
    expect(onServer['total_km_driven'], 25);
    expect(repository.resolveId(car.id!), onServer['id']);
    expect(storage.getCurrentCarId(), onServer['id']);

    final user = repository.localUser();
    expect(user.id, 1);
    expect(user.ownedCars.single.id, onServer['id']);
  });

  test('a car created and deleted offline never reaches the server', () async {
    final repository = await start();
    final car = await repository.createCar(
      name: 'Temp',
      kmThreshold: 100,
      fuelType: FuelType.e95,
      consumption: 5,
    );
    await repository.deleteCar(car);
    expect(repository.pendingCount, 0);

    await connect(repository);
    expect(server.cars, isEmpty);
  });

  test('queues edits and deletes while the server is unreachable', () async {
    server.addCar('Golf', km: 10);
    server.addCar('Old');
    final repository = await start(withServer: true);
    final user = await repository.me();
    final golf = user.ownedCars.firstWhere((car) => car.name == 'Golf');
    final old = user.ownedCars.firstWhere((car) => car.name == 'Old');

    server.reachable = false;
    var car = await repository.addKm(golf, 5);
    car = await repository.editCar(car, car.copyWith(consumption: 7));
    await repository.deleteCar(old);
    await repository.sync();
    expect(repository.isOffline, isTrue);
    expect(repository.pendingCount, 3);

    // Shown right away from the phone.
    final local = await repository.me();
    expect(local.ownedCars.single.kmDriven, 15);
    expect(local.ownedCars.single.consumption, 7);

    // Someone else drove in the meantime.
    server.cars[golf.id]!['km_driven'] = 30.0;

    server.reachable = true;
    await repository.retry();
    expect(repository.pendingCount, 0);
    expect(repository.isOffline, isFalse);
    expect(server.cars.keys, [golf.id]);
    expect(server.cars[golf.id]!['km_driven'], 35);
    expect(server.cars[golf.id]!['consumption'], 7);
  });

  test('keeps working from saved data after the server is removed', () async {
    server.addCar('Golf');
    final repository = await start(withServer: true);
    await repository.me();

    await storage.saveServerUrl('');
    await auth.clearTokens();
    await repository.serverChanged();
    expect(repository.hasServer, isFalse);

    final user = await repository.me();
    final car = await repository.addKm(user.ownedCars.single, 8);
    expect(car.kmDriven, 8);
    expect(server.requests.where((r) => r.startsWith('PUT')), isEmpty);

    // Adding the same server again sends the km.
    await connect(repository);
    expect(server.cars.values.single['km_driven'], 8);
  });

  test('paying takes km off on top of the server, extra is credit', () async {
    server.addCar('Golf', km: 50);
    final repository = await start(withServer: true);
    final golf = (await repository.me()).ownedCars.single;

    server.reachable = false;
    var car = await repository.payKm(golf, 20);
    expect(car.kmDriven, 30);
    expect(car.totalKmDriven, 50);
    // Paying more than owed leaves a credit.
    car = await repository.payKm(car, 100);
    expect(car.kmDriven, -70);
    car = await repository.addKm(car, 30);
    expect(car.kmDriven, -40);
    await repository.sync();

    // Km logged elsewhere in the meantime stay owed.
    server.cars[golf.id]!['km_driven'] = 200.0;
    server.reachable = true;
    await repository.retry();
    expect(server.cars[golf.id]!['km_driven'], 110);
    expect(server.cars[golf.id]!['total_km_driven'], 80);
  });

  test('uses the saved fuel price without internet', () async {
    final repository = await start();
    final car = await repository.createCar(
      name: 'Golf',
      kmThreshold: 100,
      fuelType: FuelType.e95,
      consumption: 5,
    );
    await repository.getPrice(car);
    server.fuelPricesReachable = false;
    final price = await repository.getPrice(car);
    expect(price.fuelPrice, 2.1);
  });

  test('reads km changes saved by the previous version', () async {
    server.addCar('Golf');
    SharedPreferences.setMockInitialValues({
      'pendingKmChanges': jsonEncode([
        {'id': 'a', 'user_id': 1, 'car_id': 1, 'kind': 'add', 'value': 4.0},
      ]),
    });
    storage = StorageService(await SharedPreferences.getInstance());
    final repository = await start(withServer: true);
    await repository.sync();
    expect(server.cars[1]!['km_driven'], 4);
  });
}
