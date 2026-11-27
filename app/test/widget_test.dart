import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuel_tracker/car_repository.dart';
import 'package:fuel_tracker/secure_storage.dart';
import 'package:fuel_tracker/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fuel_tracker/main.dart';

void main() {
  testWidgets('toggling dark mode updates the app theme', (tester) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final storage = StorageService(await SharedPreferences.getInstance());
    final authStorage = AuthStorage(const FlutterSecureStorage());
    await CarRepository.init(storage, authStorage);

    await tester.pumpWidget(
      FuelTrackerApp(storage: storage, authStorage: authStorage),
    );
    await tester.pumpAndSettle();
    // No server needed to use the app.
    expect(find.text('No cars yet'), findsOneWidget);

    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Saved on this phone only'), findsOneWidget);

    await tester.tap(find.text('Dark mode'));
    await tester.pumpAndSettle();

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.themeMode, ThemeMode.dark);
  });
}
