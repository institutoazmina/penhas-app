import 'dart:async';

import 'package:flutter_modular/flutter_modular.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:penhas/app/core/managers/app_configuration.dart';
import 'package:penhas/app/core/managers/modules_sevices.dart';
import 'package:penhas/app/features/main_menu/domain/usecases/user_profile.dart';
import 'package:penhas/app/features/main_menu/presentation/penhas_drawer_controller.dart';

class _Configuration extends Mock implements IAppConfiguration {}

class _Modules extends Mock implements IAppModulesServices {}

class _Profile extends Mock implements UserProfile {}

class _Navigator extends Mock implements IModularNavigator {}

void main() {
  test('logout completes credential suspension/deletion before navigating',
      () async {
    final configuration = _Configuration();
    final navigator = _Navigator();
    Modular.navigatorDelegate = navigator;
    final gate = Completer<void>();
    when(() => configuration.logout()).thenAnswer((_) => gate.future);
    when(() => navigator.pushReplacementNamed('/'))
        .thenAnswer((_) async => null);
    final controller = PenhasDrawerController(
      appConfigure: configuration,
      modulesServices: _Modules(),
      userProfile: _Profile(),
    );
    final logout = controller.logoutPressed();
    await Future<void>.delayed(Duration.zero);
    verifyNever(() => navigator.pushReplacementNamed('/'));
    gate.complete();
    await logout;
    verify(() => navigator.pushReplacementNamed('/')).called(1);
  });
}
