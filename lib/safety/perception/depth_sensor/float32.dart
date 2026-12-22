/// Single-precision arithmetic helpers for the depth-sensor port.
///
/// The frozen reference detector is Kotlin and Java code that computes in
/// `Float` (IEEE-754 single precision). Dart computes in double precision. To
/// give the same answer on every frame, the port rounds the result of each
/// single-precision operation with [f32]. Rounding the double result of one
/// `+`, `-`, `*` or `/` of two single-precision values gives exactly the
/// single-precision result, because a double carries more than twice as many
/// significand bits as a float.
library;

import 'dart:math' as math;
import 'dart:typed_data';

final Float32List _scratch = Float32List(1);

/// Rounds [value] to the nearest single-precision value, like a Java `(float)`
/// cast.
double f32(double value) {
  _scratch[0] = value;
  return _scratch[0];
}

/// `kotlin.math.hypot(Float, Float)`: the double hypotenuse rounded to single
/// precision.
double hypotF(double x, double y) => f32(hypotD(x, y));

/// `Math.hypot` for arguments that are single-precision values.
///
/// Both squares are exact in double precision, so the only roundings are the
/// sum and the square root. The result can differ from Java's `Math.hypot` in
/// the last bit of a double, which disappears when [hypotF] rounds it to
/// single precision except at an exact rounding boundary.
double hypotD(double x, double y) => math.sqrt(x * x + y * y);
