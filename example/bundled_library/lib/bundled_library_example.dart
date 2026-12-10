import 'dart:ffi';

/// Adds two signed 32-bit integers using the library shipped with this package.
@Native<Int32 Function(Int32, Int32)>(symbol: 'example_add')
external int add(int left, int right);
