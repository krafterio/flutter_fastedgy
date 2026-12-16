import 'dart:async';

import 'package:flutter_fastedgy/flutter_fastedgy.dart' show AsyncEvent, Bus;
import 'package:flutter_test/flutter_test.dart';

class _Loaded extends AsyncEvent {}

void main() {
  late Bus bus;
  late bool done;

  setUp(() {
    bus = Bus();
    done = false;
    bus.on<_Loaded>().listen((event) {
      event.registerListener(() async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        done = true;
      });
    });
  });

  tearDown(() => bus.destroy());

  test('waits for the work its listeners registered', () async {
    await bus.fireAndWait(_Loaded());

    expect(done, isTrue);
  });

  test('waits for it behind events fired just before', () async {
    bus.fire('signed up');
    bus.fire('signed in');
    await bus.fireAndWait(_Loaded());

    expect(done, isTrue);
  });

  test('waits for it from the listener of another event', () async {
    final waited = Completer<bool>();
    bus.on<String>().listen((_) async {
      await bus.fireAndWait(_Loaded());
      waited.complete(done);
    });
    bus.on<String>().listen((_) {});
    bus.fire('signed up');

    expect(await waited.future, isTrue);
  });
}
