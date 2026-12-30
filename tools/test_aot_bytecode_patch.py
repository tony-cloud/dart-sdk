#!/usr/bin/env python3
# Copyright (c) 2026, the Dart project authors. Please see the AUTHORS file
# for details. All rights reserved. Use of this source code is governed by a
# BSD-style license that can be found in the LICENSE file.

"""Host AOT/interpreter regression: actual dispatch and failed-patch isolation.

Build gen_snapshot, dart_engine_aot_shared, and dart with
dart_enable_shorebird_interpreter=true and dart_dynamic_modules=false first.
This exercises a native AOT caller of an ordinary, unannotated Dart function;
the caller's library is deliberately absent from each bytecode patch.

Hardened-diversified (Open Shorebird contract v3): pass --bytecode-profile with
the profile the build was configured with (GN dart_bytecode_profile) to compile
every fixture in that profile. --foreign-bytecode-profile names a profile the
VM was not built with; a valid patch compiled with it (and, for a profiled VM,
the same patch in canonical DBC3 form) must be refused without changing any
body.
"""

import argparse
import contextlib
from pathlib import Path
import subprocess
import sys
import tempfile


HARNESS = r'''
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <iterator>
#include <vector>
#include "include/dart_api.h"
#include "include/dart_engine.h"

void Check(Dart_Handle value) {
  if (Dart_IsError(value)) {
    std::cerr << Dart_GetError(value) << std::endl;
    std::exit(1);
  }
}

int64_t Probe(const char* name = "probe") {
  auto value = Dart_Invoke(Dart_RootLibrary(),
                          Dart_NewStringFromCString(name), 0, nullptr);
  Check(value);
  int64_t result = 0;
  Check(Dart_IntegerToInt64(value, &result));
  return result;
}

int main(int argc, char** argv) {
  const bool reject_profile = argc == 4 &&
      std::strcmp(argv[2], "--reject-profile") == 0;
  const bool reject_bytecode_profile = argc >= 4 &&
      std::strcmp(argv[2], "--reject-bytecode-profile") == 0;
  const bool ffi_only = argc == 3 && std::strcmp(argv[2], "--ffi") == 0;
  if ((argc != 7 && !reject_profile && !reject_bytecode_profile &&
       !ffi_only) ||
      !Dart_IsPrecompiledRuntime()) return 2;
  char* error = nullptr;
  auto snapshot = DartEngine_AotSnapshotFromFile(argv[1], &error);
  if (error) { std::cerr << error << std::endl; return 1; }
  auto isolate = DartEngine_CreateIsolate(snapshot, &error);
  if (error) { std::cerr << error << std::endl; return 1; }
  DartEngine_AcquireIsolate(isolate);
  Dart_EnterScope();
  if (Probe() != 1) return 3;
  if (ffi_only) {
    Dart_ExitScope();
    DartEngine_ReleaseIsolate();
    DartEngine_Shutdown();
    std::cout << "Dead FFI callback discarded; live callback roundtrip passed."
              << std::endl;
    return 0;
  }
  if (reject_bytecode_profile) {
    for (int i = 3; i < argc; ++i) {
      std::ifstream input(argv[i], std::ios::binary);
      std::vector<uint8_t> patch((std::istreambuf_iterator<char>(input)), {});
      auto result = Dart_ReloadBytecodePatch(patch.data(), patch.size());
      if (!Dart_IsError(result) ||
          std::strstr(Dart_GetError(result),
                      "profile does not match this VM") == nullptr ||
          Probe() != 1 || Probe("probeArg") != 11) {
        std::cerr << "Bytecode for another profile was not refused: "
                  << argv[i] << ": "
                  << (Dart_IsError(result) ? Dart_GetError(result)
                                           : "accepted")
                  << std::endl;
        return 8;
      }
      std::cout << "Refused " << argv[i] << ": " << Dart_GetError(result)
                << std::endl;
    }
    Dart_ExitScope();
    DartEngine_ReleaseIsolate();
    DartEngine_Shutdown();
    std::cout << "Bytecode for another profile refused before any body "
                 "changed." << std::endl;
    return 0;
  }
  if (reject_profile) {
    std::ifstream input(argv[3], std::ios::binary);
    std::vector<uint8_t> patch((std::istreambuf_iterator<char>(input)), {});
    auto result = Dart_ReloadBytecodePatch(patch.data(), patch.size());
    if (!Dart_IsError(result) ||
        std::strstr(Dart_GetError(result), "no-TFA interpreter patch profile") ==
            nullptr || Probe() != 1) return 7;
    Dart_ExitScope();
    DartEngine_ReleaseIsolate();
    DartEngine_Shutdown();
    std::cout << "Unsafe TFA base rejected without changing its body." << std::endl;
    return 0;
  }
  for (int i = 2; i < argc; ++i) {
    std::cout << "Loading " << argv[i] << std::endl;
    std::ifstream input(argv[i], std::ios::binary);
    std::vector<uint8_t> patch((std::istreambuf_iterator<char>(input)), {});
    auto result = Dart_ReloadBytecodePatch(patch.data(), patch.size());
    std::cout << "Checking reload result" << std::endl;
    const bool expected_success = i == 3;
    if (Dart_IsError(result) == expected_success) {
      std::cerr << "Unexpected reload result: "
                << (Dart_IsError(result) ? Dart_GetError(result) : "success")
                << std::endl;
      return 4;
    }
    if (Dart_IsError(result)) std::cout << Dart_GetError(result) << std::endl;
    const auto actual = Probe();
    std::cout << "AOT probe result: " << actual << std::endl;
    if (actual != (i < 3 ? 1 : 2)) return 5;
    const auto expected = i < 3 ? 1 : 2;
    if (Probe("probeArg") != 10 + expected ||
        Probe("probeClosure") != 20 + expected ||
        Probe("probeMethod") != 30 + expected ||
        Probe("probeNamed") != 13 + expected ||
        Probe("probeDynamic") != 40 + expected ||
        Probe("probeObject") != expected ||
        Probe("probeTearOff") != 50 + expected ||
        Probe("probeMethodTearOff") != 60 + expected ||
        Probe("probeLicense") != expected - 1) return 6;
  }
  Dart_ExitScope();
  DartEngine_ReleaseIsolate();
  DartEngine_Shutdown();
  std::cout << "AOT caller observed ordinary function replacement; rejected "
               "patches preserved prior bodies." << std::endl;
}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build-dir', required=True, type=Path)
    parser.add_argument('--cxx', default='c++')
    parser.add_argument('--work-dir', type=Path)
    parser.add_argument('--bytecode-profile', type=Path,
                        help='profile the VM was built with (DBP3 fixtures)')
    parser.add_argument('--foreign-bytecode-profile', type=Path,
                        help='a profile the VM was not built with')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    build = args.build_dir.resolve()

    def run(*command):
        subprocess.run([str(x) for x in command], cwd=root, check=True)

    if args.work_dir:
        args.work_dir.mkdir(parents=True, exist_ok=True)
    workspace = (contextlib.nullcontext(str(args.work_dir.resolve()))
                 if args.work_dir else
                 tempfile.TemporaryDirectory(prefix='dart-aot-bytecode-patch-'))
    with workspace as tmp:
        work = Path(tmp)
        source = work / 'body.dart'
        def body(value):
            return (f'int value() => {value};\n'
                    f'int withArg(int x) => x + {value};\n'
                    f'int withClosure(int x) => (() => x + {value})();\n'
                    f'int withNamed({{required int x, int y = 3}}) => x + y + {value};\n'
                    f'class Counter {{ int method(int x) => x + {value}; '
                    f"String toString() => '{value}'; }}\n"
                    f'class OtherCounter extends Counter {{ int method(int x) => x + {value}; }}\n'
                    'enum License { free, pro }\n'
                    "License currentLicenseType() => const bool.fromEnvironment('paid') "
                    '? License.pro : License.free;\n'
                    'int unusedUnchanged() => -42;\n')
        source.write_text(body(1))
        driver = work / 'driver.dart'
        driver.write_text("import 'body.dart';\n"
                          "@pragma('vm:entry-point')\n"
                          "int probe() => value();\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeArg() => withArg(10);\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeClosure() => withClosure(20);\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeMethod() => Counter().method(30);\n"
                          "final Counter counter = DateTime.now().millisecondsSinceEpoch.isEven "
                          "? Counter() : OtherCounter();\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeDynamic() => counter.method(40);\n"
                          "String callObject(Object value) => value.toString();\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeObject() => int.parse(callObject(counter));\n"
                          "final tearOff = withArg;\n"
                          "final methodTearOff = counter.method;\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeTearOff() => tearOff(50);\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeMethodTearOff() => methodTearOff(60);\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeNamed() => withNamed(x: 10);\n"
                          "@pragma('vm:entry-point')\n"
                          "int probeLicense() => currentLicenseType().index;\n"
                          "void main() { print(probe()); }\n")
        kernel = work / 'base.dill'
        platform = build / 'vm_platform.dill'
        run(build / 'dart', root / 'pkg/vm/bin/gen_kernel.dart', '--aot', '--no-tfa',
            f'--platform={platform}', f'--output={kernel}', driver)
        snapshot = work / 'base.snapshot'
        if sys.platform == 'darwin':
            run(build / 'gen_snapshot', '--snapshot-kind=app-aot-macho-dylib',
                f'--macho={snapshot}', kernel)
            run('codesign', '--force', '--sign', '-', snapshot)
        else:
            run(build / 'gen_snapshot', '--snapshot-kind=app-aot-elf',
                f'--elf={snapshot}', kernel)

        baseline = work / 'baseline.bytecode'
        compiler = [
            build / 'dart', root / 'pkg/dart2bytecode/bin/dart2bytecode.dart',
            f'--platform={platform}',
        ]
        bytecode_command = [
            *compiler,
            *([f'--bytecode-profile={args.bytecode_profile.resolve()}']
              if args.bytecode_profile else []),
        ]
        run(*bytecode_command, '-o', baseline, driver)

        # Source-position-only changes must not become a patch containing every
        # declaration (including functions absent from the native snapshot).
        source.write_text('\n\n' + body(1))
        unchanged = work / 'unchanged.bytecode'
        result = subprocess.run(
            [str(x) for x in [*bytecode_command, f'--patch-base={baseline}',
                             '-o', unchanged, driver]], cwd=root)
        if result.returncode == 0 or unchanged.exists():
            raise AssertionError('Source-position-only delta was not rejected')

        patches = []
        for name, code in [
                ('new-function', body(99) + 'int added() => 7;\n'),
                ('valid', body(2)),
                ('signature', body(99).replace('value()',
                                              'value([int x = 0])'))]:
            source.write_text(code)
            patch = work / f'{name}.bytecode'
            if name == 'valid':
                # A full app compile includes an unchanged unused declaration
                # absent from the AOT snapshot. Delta emission must omit it.
                run(*bytecode_command, '--define=paid=true',
                    f'--patch-base={baseline}', '-o', patch,
                    driver)
            else:
                run(*bytecode_command, '-o', patch, source)
                rejected = work / f'{name}.rejected.bytecode'
                result = subprocess.run(
                    [str(x) for x in [*bytecode_command,
                     f'--patch-base={baseline}', '-o', rejected, driver]],
                    cwd=root)
                if result.returncode == 0 or rejected.exists():
                    raise AssertionError('Structural delta was not rejected')
            patches.append(patch)

        # The valid patch in a profile this VM was not built with (and, for a
        # profiled VM, in canonical form) must be refused.
        foreign = []
        if args.foreign_bytecode_profile:
            foreign_base = work / 'foreign-baseline.bytecode'
            source.write_text(body(1))
            run(*compiler,
                f'--bytecode-profile={args.foreign_bytecode_profile.resolve()}',
                '-o', foreign_base, driver)
            source.write_text(body(2))
            foreign.append(work / 'foreign-profile.bytecode')
            run(*compiler,
                f'--bytecode-profile={args.foreign_bytecode_profile.resolve()}',
                '--define=paid=true', f'--patch-base={foreign_base}',
                '-o', foreign[-1], driver)
        if args.bytecode_profile:
            canonical_base = work / 'canonical-baseline.bytecode'
            source.write_text(body(1))
            run(*compiler, '-o', canonical_base, driver)
            source.write_text(body(2))
            foreign.append(work / 'canonical.bytecode')
            run(*compiler, '--define=paid=true',
                f'--patch-base={canonical_base}', '-o', foreign[-1], driver)

        valid = patches[1].read_bytes()
        truncated = work / 'truncated.bytecode'
        truncated.write_bytes(valid[:16])
        version = work / 'unsupported-version.bytecode'
        version.write_bytes(valid[:4] + bytes([255] * 4) + valid[8:])
        patches.extend([truncated, version])

        harness = work / 'harness.cc'
        harness.write_text(HARNESS)
        executable = work / 'harness'
        run(args.cxx, '-std=c++17', f'-I{root / "runtime"}',
            f'-I{root / "runtime/engine"}', harness, f'-L{build}',
            '-ldart_engine_aot_shared', f'-Wl,-rpath,{build}', '-o', executable)

        # Without TFA, constructor precompilation creates callback cache entries
        # even for dead platform code. Their signatures must not keep dropped
        # Struct classes alive in the AOT snapshot. Exercise a live callback too
        # so removing that compiler cache cannot break callback ID lookup.
        ffi_source = work / 'ffi.dart'
        ffi_source.write_text(r'''
import 'dart:ffi';

final class UnusedStruct extends Struct {
  @IntPtr()
  external int value;
}

class UnusedConstructor {
  UnusedConstructor() {
    callback = NativeCallable<Pointer<UnusedStruct> Function(Pointer<UnusedStruct>)>
        .isolateLocal((Pointer<UnusedStruct> value) => value);
  }
  late final NativeCallable<Pointer<UnusedStruct> Function(Pointer<UnusedStruct>)>
      callback;
}

@pragma('vm:entry-point')
int probe() {
  final callback = NativeCallable<IntPtr Function(IntPtr)>.isolateLocal(
      (int value) => value + 1, exceptionalReturn: -1);
  try {
    final function = callback.nativeFunction.asFunction<int Function(int)>();
    return function(41) == 42 ? 1 : 0;
  } finally {
    callback.close();
  }
}

void main() { print(probe()); }
''')
        ffi_kernel = work / 'ffi.dill'
        run(build / 'dart', root / 'pkg/vm/bin/gen_kernel.dart', '--aot', '--no-tfa',
            f'--platform={platform}', f'--output={ffi_kernel}', ffi_source)
        ffi_snapshot = work / 'ffi.snapshot'
        if sys.platform == 'darwin':
            run(build / 'gen_snapshot', '--snapshot-kind=app-aot-macho-dylib',
                f'--macho={ffi_snapshot}', ffi_kernel)
            run('codesign', '--force', '--sign', '-', ffi_snapshot)
        else:
            run(build / 'gen_snapshot', '--snapshot-kind=app-aot-elf',
                f'--elf={ffi_snapshot}', ffi_kernel)
        run(executable, ffi_snapshot, '--ffi')

        # The native VM loader skips source coverage. Read the kernel back
        # to check its constructor references after no-TFA mixin deduplication.
        coverage_source = root / (
            'pkg/vm/testcases/transformations/mixin_deduplication/'
            'constant_coverage_helper.dart')
        coverage_kernel = work / 'coverage.dill'
        run(build / 'dart', root / 'pkg/vm/bin/gen_kernel.dart', '--aot', '--no-tfa',
            f'--platform={platform}', f'--output={coverage_kernel}', coverage_source)
        coverage_reader = work / 'read_coverage.dart'
        coverage_reader.write_text(r'''
import 'package:kernel/kernel.dart';

class InstanceCollector extends RecursiveVisitor {
  final classes = <Class>{};

  @override
  void visitInstanceConstantReference(InstanceConstant node) {
    classes.add(node.classNode);
  }
}

void main(List<String> args) {
  final component = loadComponentFromBinary(args.single);
  final library = component.libraries.singleWhere(
      (lib) => lib.importUri.path.endsWith('constant_coverage_helper.dart'));
  final instances = InstanceCollector();
  library.accept(instances);
  final target = library.classes.singleWhere((cls) => cls.name == 'C');
  if (!instances.classes.contains(target)) {
    throw StateError('Constant instances lost after no-TFA compilation');
  }
  final coverage = component.uriToSource[library.fileUri]!
      .constantCoverageConstructors!;
  final constructors = coverage.map((ref) => ref.asMember)
      .whereType<Constructor>()
      .where((ctor) => ctor.enclosingClass.isAnonymousMixin)
      .toSet();
  if (constructors.length != 3 ||
      !constructors.containsAll(target.superclass!.constructors)) {
    throw StateError('Unexpected mixin constructor coverage: $constructors');
  }
  print('No-TFA constructor coverage and constant instance roundtrip passed.');
}
''')
        run(build / 'dart', f'--packages={root / ".dart_tool/package_config.json"}',
            coverage_reader, coverage_kernel)

        # An otherwise valid replacement must not enter an ordinary TFA base:
        # its native callers may use different boxing and argument conventions.
        tfa_source = work / 'tfa.dart'
        tfa_source.write_text("@pragma('vm:entry-point')\n"
                              'int probe() => 1;\nvoid main() {}\n')
        tfa_kernel = work / 'tfa.dill'
        run(build / 'dart', root / 'pkg/vm/bin/gen_kernel.dart', '--aot',
            f'--platform={platform}', f'--output={tfa_kernel}', tfa_source)
        tfa_snapshot = work / 'tfa.snapshot'
        if sys.platform == 'darwin':
            run(build / 'gen_snapshot', '--snapshot-kind=app-aot-macho-dylib',
                f'--macho={tfa_snapshot}', tfa_kernel)
            run('codesign', '--force', '--sign', '-', tfa_snapshot)
        else:
            run(build / 'gen_snapshot', '--snapshot-kind=app-aot-elf',
                f'--elf={tfa_snapshot}', tfa_kernel)
        tfa_source.write_text(tfa_source.read_text().replace('=> 1', '=> 2'))
        tfa_patch = work / 'tfa.bytecode'
        run(*bytecode_command, '-o', tfa_patch, tfa_source)
        run(executable, tfa_snapshot, '--reject-profile', tfa_patch)
        if foreign:
            run(executable, snapshot, '--reject-bytecode-profile', *foreign)
        run(executable, snapshot, *patches)


if __name__ == '__main__':
    main()
