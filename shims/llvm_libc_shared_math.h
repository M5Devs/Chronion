// Chronion shim for the pruned llvm-libc checkout.
//
// Chromium's llvm-libc provides the double-precision entry points that V8's
// //v8/src/base/ieee754.cc calls as LIBC_NAMESPACE::shared::<fn>. The pruned
// archive ships no llvm-libc sources at all, but the V8 sources still include
// "third_party/llvm-libc/src/shared/math.h" and call these 18 symbols.
//
// They are plain libm wrappers: Chromium already links against the host libm
// for every one of them, so forwarding keeps behaviour identical while
// removing the llvm-libc dependency. scripts/apply_patches.sh installs this
// file at third_party/llvm-libc/src/shared/math.h.
//
// SPDX-License-Identifier: BSD-3-Clause

#ifndef LLVM_LIBC_SRC_SHARED_MATH_H
#define LLVM_LIBC_SRC_SHARED_MATH_H

#include <math.h>

// //third_party/llvm-libc/BUILD.gn normally defines this via the target
// config. Keep the file usable when included without it.
#ifndef LIBC_NAMESPACE
#define LIBC_NAMESPACE __llvm_libc_cr
#endif

namespace LIBC_NAMESPACE {
namespace shared {

inline double acos(double x) { return ::acos(x); }
inline double asin(double x) { return ::asin(x); }
inline double atan(double x) { return ::atan(x); }
inline double atan2(double y, double x) { return ::atan2(y, x); }
inline double cos(double x) { return ::cos(x); }
inline double exp(double x) { return ::exp(x); }
inline double log(double x) { return ::log(x); }
inline double log1p(double x) { return ::log1p(x); }
inline double log2(double x) { return ::log2(x); }
inline double log10(double x) { return ::log10(x); }
inline double expm1(double x) { return ::expm1(x); }
inline double cbrt(double x) { return ::cbrt(x); }
inline double sin(double x) { return ::sin(x); }
inline double tan(double x) { return ::tan(x); }
inline double cosh(double x) { return ::cosh(x); }
inline double pow(double x, double y) { return ::pow(x, y); }
inline double sinh(double x) { return ::sinh(x); }
inline double tanh(double x) { return ::tanh(x); }

}  // namespace shared
}  // namespace LIBC_NAMESPACE

#endif  // LLVM_LIBC_SRC_SHARED_MATH_H
