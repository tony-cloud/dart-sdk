// Copyright (c) 2026, the Dart project authors. Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:ffi';

typedef Listener = Void Function(Int64);

late NativeCallable<Listener> listener;
int received = 0;

@pragma('vm:entry-point')
int prepare(String path) {
  final post = DynamicLibrary.open(path)
      .lookupFunction<
        Void Function(Pointer<NativeFunction<Listener>>, Int64),
        void Function(Pointer<NativeFunction<Listener>>, int)
      >('CallVoid');
  listener = NativeCallable<Listener>.listener((int value) {
    received += value;
  });
  post(listener.nativeFunction, 17);
  if (received != 0) throw StateError('Listener ran synchronously');
  return listener.nativeFunction.address;
}

@pragma('vm:entry-point')
void finish() {
  if (received != 17) throw StateError('Expected 17, received $received');
  listener.close();
}

void main() {}
