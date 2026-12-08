import 'package:lualike/lualike.dart';
import 'package:test/test.dart';

void main() {
  Logger.setEnabled(false);

  group('Incremental step respects size', () {
    int runIncrementalCycle(int stepSize, {int objectCount = 400}) {
      final interpreter = Interpreter();
      final gc = interpreter.gc;

      gc.stop();

      final allocations = <Value>[];
      for (var i = 0; i < objectCount; i++) {
        allocations.add(Value({'index': Value(i), 'mirror': Value(i * 2)}));
      }

      allocations.clear();

      var steps = 0;
      var completed = false;
      while (!completed && steps < 2000) {
        steps++;
        completed = gc.performIncrementalStep(stepSize);
      }

      gc.start();

      return steps;
    }

    test('sweeping removes reclaimed values from the generation index', () {
      final interpreter = Interpreter();
      final gc = interpreter.gc..stop();
      final value = Value({}, interpreter: interpreter);
      expect(gc.youngGen.contains(value), isTrue);
      final excluded = Value.transientPrimitive(1)..isOld = true;
      gc.ensureTracked(excluded);
      gc.validateMemoryTracking();
      expect(gc.oldGen.contains(excluded), isTrue);
      var completed = false;
      for (var i = 0; i < 2000 && !completed; i++) {
        completed = gc.performIncrementalStep(16);
      }
      expect(completed, isTrue);
      expect(value.isFreed, isTrue);
      expect(gc.youngGen.contains(value), isFalse);
      expect(gc.oldGen.contains(value), isFalse);
      expect(excluded.isFreed, isTrue);
      expect(gc.oldGen.contains(excluded), isFalse);
    });

    test('larger step size completes in fewer iterations', () {
      final smallStepIterations = runIncrementalCycle(2);
      final largeStepIterations = runIncrementalCycle(10);

      expect(largeStepIterations, lessThan(smallStepIterations));
    });
  });
}
