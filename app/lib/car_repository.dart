import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:fuel_tracker/api.dart';
import 'package:fuel_tracker/secure_storage.dart';
import 'package:fuel_tracker/storage_service.dart';
import 'package:fuel_tracker/trip_tracker.dart';

/// A change to a car made in the app. Saved on the phone first and sent to the
/// server when one is set up and can be reached, so nothing is lost offline.
class CarChange {
  CarChange._(
    this.id,
    this.userId,
    this.carId,
    this.kind, {
    this.value = 0,
    this.fields = const {},
  });

  CarChange._new(
    int? userId,
    int carId,
    String kind, {
    double value = 0,
    Map<String, dynamic> fields = const {},
  }) : this._(_newId(), userId, carId, kind, value: value, fields: fields);

  static const add = 'add';
  static const resetTrip = 'resetTrip';
  static const setTrip = 'setTrip';
  static const setOdometer = 'setOdometer';

  /// Takes [value] km off the trip after paying. Below 0 is a credit that is
  /// taken off the next km driven.
  static const pay = 'pay';

  /// Sets the fields in [fields], with the keys of [Car.toJson].
  static const edit = 'edit';

  /// Creates the car in [fields]. [carId] is a local, negative ID until the
  /// car is on the server.
  static const create = 'create';
  static const delete = 'delete';

  /// Stops sharing the car with this user.
  static const leave = 'leave';

  static int _counter = 0;
  static String _newId() =>
      '${DateTime.now().microsecondsSinceEpoch}-${_counter++}';

  final String id;

  /// Only synced while this user is logged in. Null syncs with any user, for
  /// changes made before a server was set up.
  final int? userId;
  final int carId;
  final String kind;
  final double value;
  final Map<String, dynamic> fields;

  bool get removesCar => kind == delete || kind == leave;

  /// The car a [create] change makes.
  Car get createdCar => Car.fromJson({...fields, 'id': carId});

  CarChange _copy({int? carId, Map<String, dynamic>? fields}) => CarChange._(
    id,
    userId,
    carId ?? this.carId,
    kind,
    value: value,
    fields: fields ?? this.fields,
  );

  Car applyTo(Car car) => switch (kind) {
    add => car.copyWith(
      kmDriven: car.kmDriven + value,
      totalKmDriven: car.totalKmDriven + value,
    ),
    resetTrip => car.copyWith(kmDriven: 0),
    pay => car.copyWith(kmDriven: car.kmDriven - value),
    setTrip => car.copyWith(kmDriven: value),
    setOdometer => car.copyWith(totalKmDriven: value),
    edit => car.copyWith(
      name: fields['name'] as String?,
      kmTreshold: (fields['km_treshold'] as num?)?.toDouble(),
      consumption: (fields['consumption'] as num?)?.toDouble(),
      fuelType: fields['fuel_type'] == null
          ? null
          : FuelType.fromJson(fields['fuel_type'] as String),
      countryCode: fields['country_code'] as String?,
    ),
    _ => car,
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    'user_id': userId,
    'car_id': carId,
    'kind': kind,
    'value': value,
    if (fields.isNotEmpty) 'fields': fields,
  };

  /// Also reads km changes saved by older versions of the app.
  factory CarChange.fromJson(Map<String, dynamic> json) => CarChange._(
    json['id'] as String,
    (json['user_id'] as num?)?.toInt(),
    (json['car_id'] as num).toInt(),
    json['kind'] as String,
    value: (json['value'] as num?)?.toDouble() ?? 0,
    fields: (json['fields'] as Map<String, dynamic>?) ?? const {},
  );
}

/// Keeps the account and cars on the phone and syncs them with the server.
///
/// The server is optional. Every change is saved on the phone first, shown
/// right away and queued. When a server is set up and can be reached, the
/// queue is sent to it in order.
class CarRepository extends ChangeNotifier {
  CarRepository._(this._storage, this._authStorage, this._token) {
    final json = _storage.getPendingChanges();
    if (json != null) {
      _pending.addAll(
        (jsonDecode(json) as List<dynamic>).map(
          (change) => CarChange.fromJson(change as Map<String, dynamic>),
        ),
      );
    }
    final ids = _storage.getCarIdMap();
    if (ids != null) {
      (jsonDecode(ids) as Map<String, dynamic>).forEach(
        (local, server) => _idMap[int.parse(local)] = (server as num).toInt(),
      );
    }
  }

  static late CarRepository instance;

  static Future<void> init(
    StorageService storage,
    AuthStorage authStorage,
  ) async {
    final token = await authStorage.getAuthToken();
    instance = CarRepository._(storage, authStorage, token);
    // Installs from before the account check belong to the current server.
    if (storage.getCachedUser() != null && storage.getCacheAccount() == null) {
      await storage.saveCacheAccount(instance._accountKey());
    }
    unawaited(instance.sync());
  }

  static const _retryInterval = Duration(seconds: 30);

  final StorageService _storage;
  final AuthStorage _authStorage;
  int? _token;
  final List<CarChange> _pending = [];
  final Map<int, int> _idMap = {};

  /// Cars that are being sent to the server right now.
  final Set<int> _syncing = {};
  bool _offline = false;
  String? _serverError;
  Future<void>? _sync;
  bool _changedDuringSync = false;
  Timer? _retry;

  /// True when a server URL and auth token are set. Without them the app only
  /// saves on the phone.
  bool get hasServer =>
      _token != null && (_storage.getServerUrl() ?? '').trim().isNotEmpty;

  /// True when the last request could not reach the server.
  bool get isOffline => hasServer && _offline;

  /// The error of the last sync, for example a wrong auth token.
  String? get serverError => hasServer ? _serverError : null;

  bool get isSyncing => _sync != null;

  /// Changes waiting for the server.
  int get pendingCount => _pending.length;

  Future<Api> api() async {
    final token = await _authStorage.getAuthToken();
    if (token == null) throw ApiException('No server set up');
    return Api(baseUrl: _storage.getServerUrl(), authToken: token);
  }

  /// Call after the server URL or auth token changed. The cached account is
  /// forgotten when it belongs to another server or token. Changes waiting
  /// to sync are kept and sync when that account is used again.
  Future<void> serverChanged() async {
    _token = await _authStorage.getAuthToken();
    final cached = _storage.getCacheAccount();
    if (hasServer && cached != null && cached != _accountKey()) {
      await _storage.clearCache();
    }
    _offline = false;
    _serverError = null;
    _scheduleRetry();
    notifyListeners();
    unawaited(retry());
  }

  /// The ID a car has now. Cars created on the phone get a server ID once
  /// they are synced.
  int resolveId(int carId) => _idMap[carId] ?? carId;

  /// The logged in user with cars, from the server when it can be reached,
  /// otherwise from the phone. Never fails because the server is missing.
  Future<User> me() async {
    if (hasServer) {
      try {
        final user = await (await api()).me();
        await _saveAccount(user);
        _setStatus(offline: false);
        unawaited(sync());
      } on OfflineException {
        _setStatus(offline: true);
      } on ApiException catch (error) {
        _setStatus(offline: false, error: error.message);
      }
    }
    return localUser();
  }

  /// The account and cars saved on the phone, with changes that are not on
  /// the server yet.
  User localUser() => _withPending(_cachedUser() ?? User.local);

  /// A car as saved on the phone, or null when it is not there.
  Car? localCar(int carId) {
    final id = resolveId(carId);
    final user = localUser();
    return [
      ...user.ownedCars,
      ...user.sharedCars,
    ].where((car) => car.id == id).firstOrNull;
  }

  Future<Car> getCar(int carId) async {
    final id = resolveId(carId);
    if (hasServer && id > 0) {
      try {
        final car = await (await api()).getCar(id);
        _setStatus(offline: false);
        await _updateCachedCar(car);
      } on OfflineException {
        _setStatus(offline: true);
      }
    }
    final car = localCar(id);
    if (car == null) throw ApiException('Car does not exist');
    return car;
  }

  /// Fuel price and costs of the car. The fuel price comes from the server,
  /// or from fuel-prices.eu when the server cannot give it, or from the last
  /// saved price. The costs use the car's consumption and threshold on the
  /// phone, so changes that are not synced yet count.
  Future<CarPrice> getPrice(Car car) async {
    final id = resolveId(car.id!);
    final country = car.countryCode.toUpperCase();
    final fuel = car.fuelType.value;
    // The server prices the car as it is on the server.
    final priceChanged = _pending.any(
      (change) =>
          change.carId == id &&
          change.kind == CarChange.edit &&
          (change.fields.containsKey('country_code') ||
              change.fields.containsKey('fuel_type')),
    );

    double? fuelPrice;
    Object? error;
    if (hasServer && id > 0 && !priceChanged) {
      try {
        fuelPrice = (await (await api()).getPrice(id)).fuelPrice;
        _setStatus(offline: false);
      } on OfflineException {
        _setStatus(offline: true);
      } on ApiException catch (e) {
        error = e;
      }
    }
    if (fuelPrice == null) {
      try {
        fuelPrice = await fetchFuelPrice(country, car.fuelType);
      } on ApiException catch (e) {
        error ??= e;
      }
    }
    if (fuelPrice != null) {
      await _storage.saveCachedFuelPrice(country, fuel, fuelPrice);
    } else {
      fuelPrice = _storage.getCachedFuelPrice(country, fuel);
    }
    if (fuelPrice == null) {
      if (error is OfflineException || error == null) {
        throw ApiException('No fuel price yet. Connect to the internet.');
      }
      throw error;
    }

    final pricePerKm = fuelPrice * car.consumption / 100;
    return CarPrice(
      fuelPrice: fuelPrice,
      pricePerKm: pricePerKm,
      pricePerThreshold: pricePerKm * car.kmTreshold,
    );
  }

  Future<Car> addKm(Car car, double km) =>
      _change(car, CarChange.add, value: km);

  /// Takes [km] off the trip after paying. More than the trip leaves a
  /// credit: a negative trip. The odometer is kept.
  Future<Car> payKm(Car car, double km) =>
      _change(car, CarChange.pay, value: km);

  Future<Car> setTrip(Car car, double km) =>
      _change(car, CarChange.setTrip, value: km);

  Future<Car> setOdometer(Car car, double km) =>
      _change(car, CarChange.setOdometer, value: km);

  /// Saves the name, threshold, consumption, fuel type and country of
  /// [updated]. Km are changed with [addKm] and the like.
  Future<Car> editCar(Car car, Car updated) {
    final old = car.toJson();
    final changed = updated.toJson();
    const keys = [
      'name',
      'km_treshold',
      'consumption',
      'fuel_type',
      'country_code',
    ];
    final fields = {
      for (final key in keys)
        if (old[key] != changed[key]) key: changed[key],
    };
    if (fields.isEmpty) return Future.value(car);
    return _change(car, CarChange.edit, fields: fields);
  }

  /// Creates a car on the phone. It is created on the server when it syncs.
  Future<Car> createCar({
    required String name,
    required double kmThreshold,
    required FuelType fuelType,
    required double consumption,
    String countryCode = 'NL',
  }) async {
    var id = -DateTime.now().microsecondsSinceEpoch;
    while (_pending.any((change) => change.carId == id)) {
      id--;
    }
    final car = Car(
      id: id,
      name: name,
      kmTreshold: kmThreshold,
      fuelType: fuelType,
      consumption: consumption,
      countryCode: countryCode,
    );
    final fields = car.toJson()
      ..remove('id')
      ..remove('owner_id');
    await _change(car, CarChange.create, fields: fields);
    return localCar(id)!;
  }

  /// Deletes the car for everyone. Only for the owner.
  Future<void> deleteCar(Car car) => _change(car, CarChange.delete);

  /// Stops sharing the car with this user.
  Future<void> leaveCar(Car car) => _change(car, CarChange.leave);

  /// Saves the change on the phone, then tries to send it. Returns the car
  /// with the change applied.
  Future<Car> _change(
    Car car,
    String kind, {
    double value = 0,
    Map<String, dynamic> fields = const {},
  }) async {
    final carId = resolveId(car.id!);
    final change = CarChange._new(
      _cachedUser()?.id,
      carId,
      kind,
      value: value,
      fields: fields,
    );
    if (!_mergeIntoCreate(change)) _pending.add(change);
    if (_sync != null) _changedDuringSync = true;
    await _savePending();
    notifyListeners();
    unawaited(sync());
    return change.applyTo(car.copyWith(id: carId));
  }

  /// Folds a change to a car that is not on the server yet into the change
  /// that creates it, so the queue does not grow while there is no server.
  bool _mergeIntoCreate(CarChange change) {
    if (change.carId >= 0 || _syncing.contains(change.carId)) return false;
    final index = _pending.indexWhere(
      (pending) =>
          pending.carId == change.carId && pending.kind == CarChange.create,
    );
    if (index == -1) return false;
    if (change.removesCar) {
      // Never reaches the server.
      _pending.removeWhere((pending) => pending.carId == change.carId);
      return true;
    }
    final create = _pending[index];
    final car = change.applyTo(create.createdCar);
    _pending[index] = create._copy(
      fields: car.toJson()
        ..remove('id')
        ..remove('owner_id'),
    );
    return true;
  }

  bool hasPending(int carId) {
    final id = resolveId(carId);
    return _pending.any((change) => change.carId == id);
  }

  /// Sends queued changes to the server, oldest first. Returns the running
  /// sync when one is busy. Does nothing without a server.
  Future<void> sync() {
    if (_pending.isEmpty || !hasServer) return Future.value();
    return _sync ??= _runSync().whenComplete(() {
      _sync = null;
      if (_changedDuringSync && !_offline) {
        _changedDuringSync = false;
        unawaited(sync());
      }
    });
  }

  Future<void> _runSync() async {
    _changedDuringSync = false;
    notifyListeners();
    try {
      final api = await this.api();
      final me = await api.me();
      await _saveAccount(me);
      bool isMine(CarChange change) =>
          change.userId == null || change.userId == me.id;

      // Create cars made on the phone first, so later changes have a server
      // ID to go to.
      final localIds = [
        for (final change in _pending)
          if (isMine(change) && change.kind == CarChange.create) change.carId,
      ];
      for (final localId in localIds) {
        await _syncCreate(api, localId);
      }

      final mine = _pending.where(isMine).toList();
      final carIds = {for (final change in mine) change.carId};
      for (final carId in carIds) {
        final changes = mine.where((change) => change.carId == carId).toList();
        _syncing.add(carId);
        try {
          await _syncCar(api, me, carId, changes);
        } on OfflineException {
          rethrow;
        } on ApiException catch (error) {
          // The car was deleted or is no longer ours. These changes can never
          // be applied, so drop them.
          debugPrint('Dropping ${changes.length} change(s): $error');
        } finally {
          _syncing.remove(carId);
        }
        _pending.removeWhere(changes.contains);
        await _savePending();
        notifyListeners();
      }
      _setStatus(offline: false);
    } on OfflineException {
      _setStatus(offline: true);
    } on ApiException catch (error) {
      _setStatus(offline: false, error: error.message);
    } catch (error) {
      debugPrint('Sync failed: $error');
    } finally {
      _scheduleRetry();
      notifyListeners();
    }
  }

  /// Creates a car made on the phone on the server. Its km are set in the
  /// next step, together with the other changes to the car.
  Future<void> _syncCreate(Api api, int localId) async {
    // Look it up again: it changes when the car is edited during the sync.
    final create = _pending
        .where((c) => c.carId == localId && c.kind == CarChange.create)
        .firstOrNull;
    if (create == null) return; // Deleted in the meantime.
    final car = create.createdCar;
    // No more changes are folded into the create change from here on.
    _syncing.add(localId);
    final Car saved;
    try {
      saved = await api.createCar(
        name: car.name,
        kmThreshold: car.kmTreshold,
        fuelType: car.fuelType,
        consumption: car.consumption,
        countryCode: car.countryCode,
      );
    } on OfflineException {
      rethrow;
    } on ApiException catch (error) {
      debugPrint('Dropping car ${car.name}: $error');
      _pending.removeWhere((change) => change.carId == localId);
      await _savePending();
      return;
    } finally {
      _syncing.remove(localId);
    }
    final serverId = saved.id!;

    // Move everything from the local ID to the server ID.
    _idMap[localId] = serverId;
    await _storage.saveCarIdMap(
      jsonEncode({for (final e in _idMap.entries) '${e.key}': e.value}),
    );
    final index = _pending.indexOf(create);
    final kmChanges = [
      if (car.kmDriven != 0)
        CarChange._new(
          create.userId,
          serverId,
          CarChange.setTrip,
          value: car.kmDriven,
        ),
      if (car.totalKmDriven != 0)
        CarChange._new(
          create.userId,
          serverId,
          CarChange.setOdometer,
          value: car.totalKmDriven,
        ),
    ];
    _pending.replaceRange(index, index + 1, kmChanges);
    for (var i = 0; i < _pending.length; i++) {
      if (_pending[i].carId == localId) {
        _pending[i] = _pending[i]._copy(carId: serverId);
      }
    }
    await _savePending();
    await _addCachedCar(saved);
    if (_storage.getCurrentCarId() == localId) {
      await _storage.saveCurrentCarId(serverId);
    }
    TripTracker.instance.carIdChanged(localId, serverId);
    notifyListeners();
  }

  Future<void> _syncCar(
    Api api,
    User me,
    int carId,
    List<CarChange> changes,
  ) async {
    final removal = changes.where((change) => change.removesCar).lastOrNull;
    if (removal != null) {
      if (removal.kind == CarChange.delete) {
        await api.deleteCar(carId);
      } else {
        await api.unshareCar(carId, me.id);
      }
      await _removeCachedCar(carId);
      return;
    }
    // Apply on top of the latest server version, not the cached one.
    var car = await api.getCar(carId);
    for (final change in changes) {
      car = change.applyTo(car);
    }
    final saved = await api.editCar(
      id: carId,
      name: car.name,
      kmThreshold: car.kmTreshold,
      kmDriven: car.kmDriven,
      totalKmDriven: car.totalKmDriven,
      consumption: car.consumption,
      fuelType: car.fuelType,
      countryCode: car.countryCode,
    );
    await _updateCachedCar(saved);
  }

  /// Syncs queued changes, or checks if the server can be reached again.
  Future<void> retry() async {
    if (!hasServer) return;
    if (_pending.isNotEmpty) return sync();
    await me();
  }

  /// Retries every 30 seconds while the server cannot be reached or changes
  /// wait.
  void _scheduleRetry() {
    if (!hasServer || (_pending.isEmpty && !_offline)) {
      _retry?.cancel();
      _retry = null;
    } else {
      _retry ??= Timer.periodic(_retryInterval, (_) => retry());
    }
  }

  void _setStatus({required bool offline, String? error}) {
    if (_offline == offline && _serverError == error) return;
    _offline = offline;
    _serverError = error;
    _scheduleRetry();
    notifyListeners();
  }

  Future<void> _saveAccount(User user) async {
    await _storage.saveCachedUser(jsonEncode(user.toJson()));
    await _storage.saveCacheAccount(_accountKey());
  }

  /// Identifies the server and token without saving the token itself.
  String _accountKey() {
    final url = Api(baseUrl: _storage.getServerUrl()).baseUrl;
    // 32-bit FNV-1a.
    var hash = 0x811c9dc5;
    for (final unit in '$url|$_token'.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16);
  }

  User? _cachedUser() {
    final json = _storage.getCachedUser();
    if (json == null) return null;
    return User.fromJson(jsonDecode(json) as Map<String, dynamic>);
  }

  User _withPending(User user) {
    final mine = _pending
        .where((change) => change.userId == null || change.userId == user.id)
        .toList();
    final removed = {
      for (final change in mine)
        if (change.removesCar) change.carId,
    };
    final created = [
      for (final change in mine)
        if (change.kind == CarChange.create)
          change.createdCar.copyWith(ownerId: user.id),
    ];
    Car apply(Car car) {
      var result = car;
      for (final change in mine) {
        if (change.carId == car.id && change.kind != CarChange.create) {
          result = change.applyTo(result);
        }
      }
      return result;
    }

    bool kept(Car car) => !removed.contains(car.id);
    return user.copyWith(
      ownedCars: [
        ...user.ownedCars,
        ...created,
      ].where(kept).map(apply).toList(),
      sharedCars: user.sharedCars.where(kept).map(apply).toList(),
    );
  }

  Future<void> _editCachedUser(User Function(User user) edit) async {
    final cached = _cachedUser();
    if (cached == null) return;
    await _storage.saveCachedUser(jsonEncode(edit(cached).toJson()));
  }

  Future<void> _updateCachedCar(Car car) => _editCachedUser((user) {
    List<Car> replace(List<Car> cars) => [
      for (final old in cars) old.id == car.id ? car : old,
    ];
    return user.copyWith(
      ownedCars: replace(user.ownedCars),
      sharedCars: replace(user.sharedCars),
    );
  });

  Future<void> _addCachedCar(Car car) => _editCachedUser(
    (user) => user.copyWith(ownedCars: [...user.ownedCars, car]),
  );

  Future<void> _removeCachedCar(int carId) => _editCachedUser(
    (user) => user.copyWith(
      ownedCars: user.ownedCars.where((car) => car.id != carId).toList(),
      sharedCars: user.sharedCars.where((car) => car.id != carId).toList(),
    ),
  );

  Future<void> _savePending() => _storage.savePendingChanges(
    jsonEncode([for (final change in _pending) change.toJson()]),
  );
}
