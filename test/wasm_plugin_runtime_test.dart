@TestOn('vm')
library;

import 'package:flutter_test/flutter_test.dart';

import 'support/wasm_execution_tests.dart';

void main() => group('native Wasm isolate', wasmExecutionTests);
