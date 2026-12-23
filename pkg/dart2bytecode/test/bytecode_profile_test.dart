// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

// Open Shorebird hardened-diversified bytecode profiles (contract v3).

import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:dart2bytecode/bytecode_generator.dart' show generateBytecode;
import 'package:dart2bytecode/bytecode_profile.dart';
import 'package:dart2bytecode/bytecode_serialization.dart';
import 'package:dart2bytecode/dart2bytecode.dart'
    show runCompilerWithCommandLineArguments;
import 'package:dart2bytecode/dbc.dart';
import 'package:dart2bytecode/declarations.dart' as dbc;
import 'package:dart2bytecode/disassembler.dart';
import 'package:dart2bytecode/options.dart';
import 'package:front_end/src/api_unstable/vm.dart'
    show computePlatformBinariesLocation;
import 'package:kernel/class_hierarchy.dart';
import 'package:kernel/core_types.dart';
import 'package:kernel/target/targets.dart';
import 'package:test/test.dart';
import 'package:vm/modular/target/vm.dart';

import 'bytecode_generator_test.dart' as support;

// The published DEVELOPMENT-ONLY seed of the workspace reference tool
// (scripts/diversification_profile.py) and the id it derives. Pinning both
// here keeps the Dart and Python derivations identical.
const developmentSeedLabel =
    'open-shorebird DEVELOPMENT-ONLY diversification seed v1';
const developmentProfileId =
    'sha256:832856d0bed27833434e3f26b65d03cedc313f9850c2577ca7565c4dc644f46d';

/// The derivation `open-shorebird.diversification.v1` (contract section 11.2).
List<int> deriveWireOpcodes(List<int> seed, int count) {
  final subkey = Hmac(sha256, seed)
      .convert(
        utf8.encode(
          'open-shorebird.diversification.v1/bytecode-opcode-permutation',
        ),
      )
      .bytes;
  final buffer = <int>[];
  var counter = 0;
  int uint32() {
    if (buffer.length < 4) {
      final block = ByteData(4)..setUint32(0, counter++);
      buffer.addAll(
        Hmac(sha256, subkey).convert(block.buffer.asUint8List()).bytes,
      );
    }
    final value =
        (buffer[0] << 24) | (buffer[1] << 16) | (buffer[2] << 8) | buffer[3];
    buffer.removeRange(0, 4);
    return value;
  }

  int below(int bound) {
    const range = 1 << 32;
    final limit = range - (range % bound);
    while (true) {
      final value = uint32();
      if (value < limit) return value % bound;
    }
  }

  final wires = [for (var i = 1; i < count; i++) i];
  for (var i = wires.length - 1; i > 0; i--) {
    final j = below(i + 1);
    final swap = wires[i];
    wires[i] = wires[j];
    wires[j] = swap;
  }
  return [0, ...wires];
}

Map<String, Object?> profileDocument(List<int> wires) => {
  'schema': 'open-shorebird.diversification-profile',
  'contract_version': 3,
  'bytecode': {
    'scheme': 'opcode-permutation-v1',
    'format_version': 3,
    'opcode_table_sha256': BytecodeProfile.opcodeTableSha256(),
    'wire_opcodes': wires,
  },
  'native_layout': null,
};

List<int> encodeDocument(Object document) =>
    utf8.encode(const JsonEncoder.withIndent('  ').convert(document));

BytecodeProfile profileForSeed(List<int> seed) => BytecodeProfile.parse(
  encodeDocument(
    profileDocument(deriveWireOpcodes(seed, BytecodeProfile.opcodeCount)),
  ),
);

List<int> seedNumber(int n) =>
    sha256.convert(utf8.encode('dart2bytecode profile test seed $n')).bytes;

final developmentSeed = sha256.convert(utf8.encode(developmentSeedLabel)).bytes;

/// One instruction of every encodable semantic opcode and width, with
/// pseudo-random operand bytes.
Uint8List everyInstruction(Random random) {
  final out = BytesBuilder();
  for (final opcode in Opcode.values) {
    int size;
    try {
      size = BytecodeProfile.instructionSizeOf(opcode);
    } on FormatException {
      continue; // Reserved opcodes never appear in files.
    }
    out.addByte(opcode.index);
    for (var i = 1; i < size; i++) {
      out.addByte(random.nextInt(256));
    }
  }
  return out.takeBytes();
}

// Platform.script is not the test file when package:test is launched with a
// relative path (CI runs it from the SDK root), so search upward from both the
// script and the working directory.
File _findSdkFile(String relative) {
  final starts = <Directory>[Directory.current];
  if (Platform.script.isScheme('file')) {
    starts.add(File(Platform.script.toFilePath()).parent);
  }
  for (final start in starts) {
    var directory = start.absolute;
    while (true) {
      final candidate = File('${directory.path}/$relative');
      if (candidate.existsSync()) return candidate;
      if (directory.parent.path == directory.path) break;
      directory = directory.parent;
    }
  }
  throw StateError('$relative not found above ${starts.map((d) => d.path)}');
}

void main() {
  group('derivation and profile rules', () {
    test('the DEVELOPMENT-ONLY seed derives the reference profile id', () {
      expect(profileForSeed(developmentSeed).id, developmentProfileId);
    });

    test('the opcode table hash matches the VM opcode list', () {
      final constants = _findSdkFile(
        'runtime/vm/constants_kbc.h',
      ).readAsStringSync();
      final list = RegExp(
        r'#define PUBLIC_KERNEL_BYTECODES_LIST\(V\)(.*?)\n\n',
        dotAll: true,
      ).firstMatch(constants)!.group(1)!;
      final names = RegExp(
        r'V\((\w+),',
      ).allMatches(list).map((m) => m.group(1)!).toList();
      expect(
        names,
        Opcode.values.map((opcode) => opcode.name.substring(1)).toList(),
      );
      expect(
        BytecodeProfile.opcodeTableSha256(),
        sha256.convert(utf8.encode(names.join('\n'))).toString(),
      );
    });

    test(
      '16 seeds: bijection, Trap at 0, deterministic, mutually distinct',
      () {
        final ids = <String>{};
        for (var n = 0; n < 16; n++) {
          final profile = profileForSeed(seedNumber(n));
          expect(profileForSeed(seedNumber(n)).id, profile.id);
          ids.add(profile.id);
          expect(profile.encode(Opcode.kTrap), 0);
          final wires = <int>{};
          var moved = 0;
          for (final opcode in Opcode.values) {
            final wire = profile.encode(opcode);
            expect(wire, lessThan(BytecodeProfile.opcodeCount));
            expect(profile.decode(wire), opcode);
            wires.add(wire);
            if (wire != opcode.index) moved++;
          }
          expect(wires.length, BytecodeProfile.opcodeCount);
          expect(moved, greaterThan(BytecodeProfile.opcodeCount - 17));
        }
        expect(ids.length, 16);
      },
    );

    test('the id is independent of JSON formatting and key order', () {
      final wires = deriveWireOpcodes(
        developmentSeed,
        BytecodeProfile.opcodeCount,
      );
      final document = profileDocument(wires);
      final reordered = {
        for (final key in document.keys.toList().reversed) key: document[key],
      };
      expect(
        BytecodeProfile.parse(utf8.encode(jsonEncode(reordered))).id,
        developmentProfileId,
      );
    });

    test('invalid profiles are refused', () {
      final wires = deriveWireOpcodes(
        developmentSeed,
        BytecodeProfile.opcodeCount,
      );
      void refuse(Object? document) => expect(
        () => BytecodeProfile.parse(utf8.encode(jsonEncode(document))),
        throwsA(isA<BytecodeProfileException>()),
      );
      Map<String, Object?> edit(void Function(Map<String, Object?> d) f) {
        final document = jsonDecode(jsonEncode(profileDocument(wires)));
        f(document as Map<String, Object?>);
        return document;
      }

      Map<String, Object?> bytecode(Map<String, Object?> d) =>
          d['bytecode'] as Map<String, Object?>;
      refuse([]);
      refuse(edit((d) => d['schema'] = 'other'));
      refuse(edit((d) => d['contract_version'] = 2));
      refuse(edit((d) => d['native_layout'] = {}));
      refuse(edit((d) => d.remove('native_layout')));
      refuse(edit((d) => d['extra'] = 1));
      refuse(edit((d) => bytecode(d)['scheme'] = 'other'));
      refuse(edit((d) => bytecode(d)['format_version'] = 4));
      refuse(edit((d) => bytecode(d)['opcode_table_sha256'] = '0' * 64));
      refuse(edit((d) => bytecode(d)['extra'] = 1));
      refuse(edit((d) => bytecode(d)['wire_opcodes'] = wires.sublist(1)));
      refuse(edit((d) => bytecode(d)['wire_opcodes'] = [...wires, 176]));
      refuse(
        edit((d) => bytecode(d)['wire_opcodes'] = [...wires]..[5] = wires[6]),
      );
      refuse(edit((d) => bytecode(d)['wire_opcodes'] = [...wires]..[5] = 300));
      // Trap moved off byte 0.
      final trapMoved = [...wires];
      final zeroAt = 7;
      trapMoved[0] = trapMoved[zeroAt];
      trapMoved[zeroAt] = 0;
      refuse(edit((d) => bytecode(d)['wire_opcodes'] = trapMoved));
      // Too many fixed points (a hand-made, weak map).
      final weak = [for (var i = 0; i < wires.length; i++) i];
      final swap = weak[20];
      weak[20] = weak[21];
      weak[21] = swap;
      refuse(edit((d) => bytecode(d)['wire_opcodes'] = weak));
      expect(
        () => BytecodeProfile.load('/nonexistent/profile.json'),
        throwsA(isA<BytecodeProfileException>()),
      );
    });

    test('strict profile JSON parser rejects duplicates, floats, non-ASCII, '
        'control chars, fixed-point boundary, and >8192 bytes', () {
      final wires = deriveWireOpcodes(
        developmentSeed,
        BytecodeProfile.opcodeCount,
      );
      final validJson = jsonEncode(profileDocument(wires));

      void refuseBytes(List<int> bytes, String reason) => expect(
        () => BytecodeProfile.parse(bytes),
        throwsA(isA<BytecodeProfileException>()),
        reason: reason,
      );

      // Duplicate keys on an otherwise 100% valid profile (raw and \uXXXX escaped).
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst(
            '"schema":"open-shorebird.diversification-profile",',
            '"schema":"open-shorebird.diversification-profile",'
                '"schema":"open-shorebird.diversification-profile",',
          ),
        ),
        'duplicate root key',
      );
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst(
            '"schema":"open-shorebird.diversification-profile",',
            r'"\u0073chema":"open-shorebird.diversification-profile",'
                '"schema":"open-shorebird.diversification-profile",',
          ),
        ),
        'escaped duplicate root key',
      );
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst(
            '"scheme":"opcode-permutation-v1",',
            '"scheme":"opcode-permutation-v1","scheme":"opcode-permutation-v1",',
          ),
        ),
        'duplicate nested bytecode key',
      );
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst(
            '"wire_opcodes":[',
            r'"\u0077ire_opcodes":' + jsonEncode(wires) + ',"wire_opcodes":[',
          ),
        ),
        'escaped duplicate wire_opcodes key',
      );

      // Float-for-integer confusion (in Dart 3 == 3.0).
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst('"contract_version":3', '"contract_version":3.0'),
        ),
        'float contract_version',
      );
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst('"format_version":3', '"format_version":3.0'),
        ),
        'float format_version',
      );
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst('"format_version":3', '"format_version":3e0'),
        ),
        'exponent format_version',
      );

      // Non-ASCII bytes (BOM, UTF-8) and control characters (raw & escaped).
      refuseBytes([0xEF, 0xBB, 0xBF, ...utf8.encode(validJson)], 'UTF-8 BOM');
      refuseBytes([...utf8.encode(validJson), 0x00], 'trailing NUL byte');
      refuseBytes([...utf8.encode(validJson), 0x7F], 'trailing DEL byte');
      refuseBytes([...utf8.encode(validJson), 0x80], 'non-ASCII byte');
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst(
            '"open-shorebird.diversification-profile"',
            r'"open-shorebird.diversification-profile\u0000"',
          ),
        ),
        'escaped NUL',
      );
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst(
            '"open-shorebird.diversification-profile"',
            r'"open-shorebird.diversification-profile\n"',
          ),
        ),
        'escaped newline',
      );
      refuseBytes(
        utf8.encode(
          validJson.replaceFirst(
            '"open-shorebird.diversification-profile"',
            r'"open-shorebird.diversification-profile\u00e9"',
          ),
        ),
        'escaped non-ASCII',
      );

      // Oversized profile (> 8192 bytes) via parse() and load().
      final padNeeded = BytecodeProfile.maxProfileBytes - validJson.length;
      expect(padNeeded, greaterThan(0));
      final exactLimit = utf8.encode('$validJson${' ' * padNeeded}');
      expect(exactLimit.length, BytecodeProfile.maxProfileBytes);
      expect(BytecodeProfile.parse(exactLimit).id, developmentProfileId);

      final oversized = utf8.encode('$validJson${' ' * (padNeeded + 1)}');
      expect(oversized.length, BytecodeProfile.maxProfileBytes + 1);
      refuseBytes(oversized, 'oversized > 8192 bytes');

      final tempDir = Directory.systemTemp.createTempSync('profile-size-test-');
      try {
        final oversizedFile = File('${tempDir.path}/oversized.json')
          ..writeAsBytesSync(oversized);
        expect(
          () => BytecodeProfile.load(oversizedFile.path),
          throwsA(isA<BytecodeProfileException>()),
        );
      } finally {
        tempDir.deleteSync(recursive: true);
      }

      // Fixed-point boundary: 15 fixed points allowed, 16 refused.
      List<int> withExactFixedPoints(int fixedPoints) {
        final n = BytecodeProfile.opcodeCount;
        final map = List<int>.generate(n, (i) => i);
        // Keep indices 1..fixedPoints fixed, cyclic-shift the rest (none fixed).
        final start = fixedPoints + 1;
        final first = map[start];
        for (var i = start; i < n - 1; i++) {
          map[i] = map[i + 1];
        }
        map[n - 1] = first;
        return map;
      }

      expect(
        BytecodeProfile.parse(
          encodeDocument(profileDocument(withExactFixedPoints(15))),
        ).id,
        startsWith('sha256:'),
      );
      refuseBytes(
        encodeDocument(profileDocument(withExactFixedPoints(16))),
        '16 fixed points must be rejected',
      );
    });
  });

  group('instruction transcoding', () {
    test('every opcode and width round-trips under 16 seeds', () {
      final random = Random(1);
      for (var n = 0; n < 16; n++) {
        final profile = profileForSeed(seedNumber(n));
        final canonical = everyInstruction(random);
        final wire = profile.encodeInstructions(canonical);
        expect(wire.length, canonical.length);
        expect(wire, isNot(canonical));
        expect(profile.decodeInstructions(wire), canonical);
        // Operands are untouched: only opcode bytes differ, and the decoded
        // stream disassembles to the same instructions.
        final original = BytecodeDisassembler().decode(canonical);
        final decoded = BytecodeDisassembler().decode(
          profile.decodeInstructions(wire),
        );
        expect(decoded.length, original.length);
        for (var i = 0; i < original.length; i++) {
          expect(decoded[i].opcode, original[i].opcode);
          expect(decoded[i].isWide, original[i].isWide);
          expect(decoded[i].operands, original[i].operands);
        }
      }
    });

    test('malformed wire instructions are refused', () {
      final profile = profileForSeed(developmentSeed);
      // A VM-internal or out-of-range byte never appears in a file.
      expect(
        () => profile.decodeInstructions([BytecodeProfile.opcodeCount]),
        throwsFormatException,
      );
      expect(() => profile.decodeInstructions([255]), throwsFormatException);
      // A truncated instruction.
      final entry = profile.encode(Opcode.kEntry_Wide);
      expect(
        () => profile.decodeInstructions([entry, 0, 0]),
        throwsFormatException,
      );
      // A reserved opcode has no encoding size.
      expect(
        () => profile.decodeInstructions([profile.encode(Opcode.kUnused04)]),
        throwsFormatException,
      );
      // Out-of-byte-range ints must not wrap modulo 256 into kTrap (0).
      expect(() => profile.decodeInstructions([256]), throwsFormatException);
      expect(() => profile.decodeInstructions([-1]), throwsFormatException);
    });
  });

  group('components', () {
    late Directory directory;
    late File source;

    setUp(() {
      directory = Directory.systemTemp.createTempSync('bytecode-profile-test-');
      source = File('${directory.path}/main.dart');
    });
    tearDown(() => directory.deleteSync(recursive: true));

    Future<Uint8List> compile(String contents, BytecodeProfile? profile) async {
      source.writeAsStringSync(contents);
      final target = VmTarget(TargetFlags());
      final result = await support.compileTestCaseToKernelProgram(
        source.uri,
        target: target,
      );
      final coreTypes = result.coreTypes ?? CoreTypes(result.component);
      final sink = support.ByteSink();
      generateBytecode(
        result.component,
        sink,
        options: BytecodeOptions(bytecodeProfile: profile),
        libraries: result.component.libraries
            .where((library) => !result.loadedLibraries.contains(library))
            .toList(),
        extraLoadedLibraries: result.loadedLibraries,
        coreTypes: coreTypes,
        hierarchy:
            result.classHierarchy ??
            ClassHierarchy(result.component, coreTypes),
        target: target,
      );
      return sink.builder.takeBytes();
    }

    const program = '''
int add(int a, int b) => a + b;
class Counter {
  int value = 0;
  int bump([int by = 1]) => value += by;
}
Future<int> later(int x) async => x * 2;
Iterable<int> range(int n) sync* { for (var i = 0; i < n; i++) yield i; }
T first<T>(List<T> items) => items.isEmpty ? throw StateError('empty') : items[0];
void main() {
  final counter = Counter();
  for (final i in range(10)) {
    try { counter.bump(add(i, 1)); } catch (e) { print(e); }
  }
  print(first([counter.value]));
  later(3).then(print);
  final f = (int x) => x + counter.value;
  print(f(2));
}
''';

    dbc.Component read(List<int> bytes, [BytecodeProfile? profile]) =>
        dbc.Component.read(
          BufferedReader(LinkReader(), bytes, profile: profile),
        );

    test('a profiled component differs from the canonical one only in its '
        'header and opcode bytes', () async {
      final profile = profileForSeed(developmentSeed);
      final canonical = await compile(program, null);
      final profiled = await compile(program, profile);
      expect(profiled.length, canonical.length + BytecodeProfile.digestLength);
      // The decoded components are identical: same text, same instructions.
      expect(read(profiled, profile).toString(), read(canonical).toString());
      // And the opcode bytes really are re-encoded.
      final codes = read(canonical).codes;
      final profiledCodes = read(profiled, profile).codes;
      expect(profiledCodes.length, codes.length);
      for (var i = 0; i < codes.length; i++) {
        expect(profiledCodes[i].bytecodes, codes[i].bytecodes);
      }
      final rawCanonical = canonical.sublist(dbc.Component.headerSize);
      final rawProfiled = profiled.sublist(
        dbc.Component.headerSizeFor(profile),
      );
      expect(rawProfiled, isNot(rawCanonical));
      var differing = 0;
      for (var i = 0; i < rawCanonical.length; i++) {
        if (rawCanonical[i] != rawProfiled[i]) differing++;
      }
      // Only opcode bytes change (far fewer than all instruction bytes).
      expect(differing, greaterThan(0));
    });

    test('the DBP3 header binds the profile digest', () async {
      final profile = profileForSeed(developmentSeed);
      final profiled = await compile(program, profile);
      final data = ByteData.sublistView(profiled);
      expect(
        data.getUint32(0, Endian.little),
        BytecodeProfile.profiledMagicValue,
      );
      expect(data.getUint32(4, Endian.little), bytecodeFormatVersion);
      expect(profiled.sublist(8, 40), profile.digest);
      final canonical = await compile(program, null);
      expect(
        ByteData.sublistView(canonical).getUint32(0, Endian.little),
        dbc.Component.magicValue,
      );
    });

    test(
      'same seed and inputs reproduce identical bytes; another seed differs',
      () async {
        final a = await compile(program, profileForSeed(seedNumber(1)));
        final b = await compile(program, profileForSeed(seedNumber(1)));
        final c = await compile(program, profileForSeed(seedNumber(2)));
        expect(a, b);
        expect(a, isNot(c));
      },
    );

    test('cross-profile reads are refused', () async {
      final profile = profileForSeed(seedNumber(3));
      final other = profileForSeed(seedNumber(4));
      final profiled = await compile(program, profile);
      final canonical = await compile(program, null);
      expect(() => read(profiled), throwsFormatException);
      expect(() => read(canonical, profile), throwsFormatException);
      expect(() => read(profiled, other), throwsFormatException);
      expect(read(profiled, profile).libraries, isNotEmpty);
    });

    test(
      '--bytecode-profile: baseline and patch stay in one profile',
      () async {
        final platform = computePlatformBinariesLocation()
            .resolve('vm_platform.dill')
            .toFilePath();
        final profileFile = File('${directory.path}/profile.json')
          ..writeAsBytesSync(
            encodeDocument(
              profileDocument(
                deriveWireOpcodes(developmentSeed, BytecodeProfile.opcodeCount),
              ),
            ),
          );
        final profile = BytecodeProfile.load(profileFile.path);
        Future<int> run(List<String> extra, String output) =>
            runCompilerWithCommandLineArguments([
              '--platform=$platform',
              ...extra,
              '-o',
              output,
              source.path,
            ]);

        source.writeAsStringSync('int value() => 1;\nvoid main() {}\n');
        final baseline = '${directory.path}/baseline.bytecode';
        final canonicalBaseline = '${directory.path}/canonical.bytecode';
        expect(
          await run(['--bytecode-profile=${profileFile.path}'], baseline),
          0,
        );
        expect(await run([], canonicalBaseline), 0);
        expect(
          read(File(baseline).readAsBytesSync(), profile).libraries,
          isNotEmpty,
        );

        source.writeAsStringSync('int value() => 2;\nvoid main() {}\n');
        final patch = '${directory.path}/patch.bytecode';
        expect(
          await run([
            '--bytecode-profile=${profileFile.path}',
            '--patch-base=$baseline',
          ], patch),
          0,
        );
        final delta = File(patch).readAsBytesSync();
        expect(
          ByteData.sublistView(delta).getUint32(0, Endian.little),
          BytecodeProfile.profiledMagicValue,
        );
        expect(read(delta, profile).codes, isNotEmpty);

        // A canonical baseline under a profile, a profiled baseline without
        // one, and an invalid profile all fail without writing output.
        final refused = '${directory.path}/refused.bytecode';
        expect(
          await run([
            '--bytecode-profile=${profileFile.path}',
            '--patch-base=$canonicalBaseline',
          ], refused),
          isNot(0),
        );
        expect(File(refused).existsSync(), isFalse);
        expect(await run(['--patch-base=$baseline'], refused), isNot(0));
        expect(File(refused).existsSync(), isFalse);
        final broken = File('${directory.path}/broken.json')
          ..writeAsStringSync('{"schema": "x"}');
        expect(
          await run(['--bytecode-profile=${broken.path}'], refused),
          isNot(0),
        );
        expect(File(refused).existsSync(), isFalse);
      },
    );

    test(
      'boundary fuzzing: DBP3 header, digest, and truncation mutations fail closed',
      () async {
        final profile = profileForSeed(developmentSeed);
        final profiled = await compile(program, profile);
        final rng = Random(0x5b07e001);
        final headerEnd = dbc.Component.headerSizeFor(profile);

        // Every truncation of the entire DBP3 header (40-byte prefix + 112-byte
        // section table = 152 bytes) must fail closed with FormatException.
        for (var len = 0; len < headerEnd; len++) {
          expect(
            () => read(profiled.sublist(0, len), profile),
            throwsFormatException,
            reason: 'truncated length $len',
          );
        }

        // Flipping any single bit across the 40-byte DBP3 header (magic, version,
        // or 32-byte profile digest) must be rejected with FormatException.
        for (var byteIndex = 0; byteIndex < 40; byteIndex++) {
          final mutated = Uint8List.fromList(profiled);
          mutated[byteIndex] ^= 1 << (byteIndex % 8);
          expect(
            () => read(mutated, profile),
            throwsFormatException,
            reason: 'mutated header byte $byteIndex',
          );
        }

        // 64 randomized structural corruptions of section table bytes after
        // the 40-byte DBP3 magic/version/digest prefix must fail closed cleanly
        // without hanging or crashing the VM.
        for (var i = 0; i < 64; i++) {
          final mutated = Uint8List.fromList(profiled);
          final pos = 40 + rng.nextInt(headerEnd - 40);
          mutated[pos] ^= 1 + rng.nextInt(255);
          expect(
            () => read(mutated, profile),
            throwsA(anyOf(isA<FormatException>(), isA<RangeError>())),
            reason: 'corrupted section table iter $i at byte $pos',
          );
        }
      },
    );

    test(
      'DBP3 section-table bounds, integer overflow, overlap, version, and trailing garbage',
      () async {
        final profile = profileForSeed(developmentSeed);
        final profiled = await compile(program, profile);
        const sectionTableStart = 8 + BytecodeProfile.digestLength;

        Uint8List withU32(int offset, int value) {
          final copy = Uint8List.fromList(profiled);
          ByteData.sublistView(copy).setUint32(offset, value, Endian.little);
          return copy;
        }

        int sectionNumOffset(int section) => sectionTableStart + section * 8;
        int sectionOffOffset(int section) =>
            sectionTableStart + section * 8 + 4;

        // Wrong format versions.
        for (final badVersion in [0, 2, 4, 0xFFFFFFFF]) {
          expect(
            () => read(withU32(4, badVersion), profile),
            throwsFormatException,
            reason: 'wrong format version $badVersion',
          );
        }

        // Trailing garbage (1 byte and 64 bytes).
        expect(
          () => read(Uint8List.fromList([...profiled, 0x00]), profile),
          throwsFormatException,
          reason: '1 byte trailing garbage',
        );
        expect(
          () => read(
            Uint8List.fromList([...profiled, ...List<int>.filled(64, 0xAA)]),
            profile,
          ),
          throwsFormatException,
          reason: '64 bytes trailing garbage',
        );

        // Zero and inside-header section offsets.
        expect(
          () => read(withU32(sectionOffOffset(0), 0), profile),
          throwsFormatException,
          reason: 'zero stringTable offset',
        );
        expect(
          () => read(withU32(sectionOffOffset(0), 40), profile),
          throwsFormatException,
          reason: 'stringTable offset inside header',
        );
        expect(
          () => read(withU32(sectionOffOffset(7), 0), profile),
          throwsFormatException,
          reason: 'zero codes offset',
        );
        expect(
          () => read(withU32(sectionOffOffset(13), 0), profile),
          throwsFormatException,
          reason: 'zero annotations offset',
        );

        // Huge / out-of-bounds offsets and 32-bit overflow pairs (including on
        // an empty annotations section where numItems == 0).
        for (final badOff in [0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, profiled.length + 1]) {
          expect(
            () => read(withU32(sectionOffOffset(13), badOff), profile),
            throwsFormatException,
            reason: 'out-of-bounds annotations offset $badOff',
          );
        }
        {
          // 32-bit integer wrap: offset = 0xFFFFFFF0, count = 0x20.
          final copy = Uint8List.fromList(profiled);
          final data = ByteData.sublistView(copy);
          data.setUint32(sectionNumOffset(13), 0x20, Endian.little);
          data.setUint32(sectionOffOffset(13), 0xFFFFFFF0, Endian.little);
          expect(
            () => read(copy, profile),
            throwsFormatException,
            reason: '32-bit wraparound offset + count',
          );
        }
        {
          // Huge item count (0xFFFFFFFF) must reject without OOM.
          expect(
            () => read(withU32(sectionNumOffset(7), 0xFFFFFFFF), profile),
            throwsFormatException,
            reason: 'huge codes item count',
          );
          expect(
            () => read(withU32(sectionNumOffset(13), 0x7FFFFFFF), profile),
            throwsFormatException,
            reason: 'huge annotations item count',
          );
        }

        // Overlapping / backward section offsets.
        final data = ByteData.sublistView(profiled);
        final stringTableOff = data.getUint32(sectionOffOffset(0), Endian.little);
        final membersOff = data.getUint32(sectionOffOffset(6), Endian.little);
        final codesOff = data.getUint32(sectionOffOffset(7), Endian.little);
        expect(
          () => read(withU32(sectionOffOffset(1), stringTableOff), profile),
          throwsFormatException,
          reason: 'objectTable overlaps stringTable',
        );
        expect(
          () => read(withU32(sectionOffOffset(7), membersOff - 1), profile),
          throwsFormatException,
          reason: 'codes offset precedes members offset',
        );
        expect(
          () => read(withU32(sectionOffOffset(13), codesOff), profile),
          throwsFormatException,
          reason: 'annotations overlaps codes',
        );

        // Non-zero numItems in fixed sections or mismatched library counts.
        expect(
          () => read(withU32(sectionNumOffset(0), 1), profile),
          throwsFormatException,
          reason: 'non-zero stringTable numItems',
        );
        expect(
          () => read(withU32(sectionNumOffset(1), 1), profile),
          throwsFormatException,
          reason: 'non-zero objectTable numItems',
        );
        expect(
          () => read(withU32(sectionNumOffset(2), 1), profile),
          throwsFormatException,
          reason: 'non-zero main numItems',
        );
        expect(
          () => read(withU32(sectionNumOffset(4), 99), profile),
          throwsFormatException,
          reason: 'mismatched libraryIndex vs libraries counts',
        );
      },
    );

    test(
      'DBP3 instruction streams reject VM-internal opcodes (>= opcodeCount), '
      'reserved opcodes, and truncated instructions end-to-end',
      () async {
        final profile = profileForSeed(developmentSeed);
        final profiled = await compile(program, profile);
        final baseComponent = read(profiled, profile);
        final targetCode = baseComponent.codes.firstWhere(
          (code) => code.bytecodes.isNotEmpty,
        );
        final targetClosureCode = baseComponent.codes
            .expand((code) => code.closures)
            .first
            .code!;

        // Build a valid DBP3 component with a known kTrap placeholder in the
        // target Code or ClosureCode, then patch raw wire bytes in place.
        Uint8List patchCodeWireBytes({
          required bool inClosure,
          required List<int> rawWireBytes,
        }) {
          final component = read(profiled, profile);
          final codeIndex = baseComponent.codes.indexOf(targetCode);
          final placeholder = Uint8List.fromList(
            List<int>.filled(rawWireBytes.length, Opcode.kTrap.index),
          );
          if (!inClosure) {
            final c = component.codes[codeIndex];
            final updated = dbc.Code(
              c.constantPool,
              placeholder,
              c.exceptionsTable,
              c.sourcePositions,
              c.localVariables,
              c.recordedCoverage,
              c.nullableFields,
              c.closures,
              c.parameterFlags,
              c.forwardingStubTargetCpIndex,
              c.defaultFunctionTypeArgsCpIndex,
            );
            component.codes[codeIndex] = updated;
            for (final lib in component.libraries) {
              for (final cls in lib.classes) {
                for (var i = 0; i < cls.members.functions.length; i++) {
                  final f = cls.members.functions[i];
                  if (identical(f.code, c)) {
                    cls.members.functions[i] = dbc.FunctionDeclaration(
                      f.flags,
                      f.name,
                      f.script,
                      f.position,
                      f.endPosition,
                      f.typeParameters,
                      f.numRequiredParameters,
                      f.parameters,
                      f.parameterFlags,
                      f.returnType,
                      f.nativeName,
                      updated,
                      f.annotations,
                    );
                  }
                }
              }
            }
          } else {
            final owner = component.codes.firstWhere(
              (c) => c.closures.isNotEmpty,
            );
            final oldClosure = owner.closures.first.code!;
            owner.closures.first.code = dbc.ClosureCode(
              placeholder,
              oldClosure.exceptionsTable,
              oldClosure.sourcePositions,
              oldClosure.localVariables,
              oldClosure.recordedCoverage,
              oldClosure.capturesOnlyFinalNotLateVars,
              oldClosure.localFunctionId,
            );
          }

          final linkWriter = LinkWriter();
          final writer = BufferedWriter(
            component.stringTable,
            component.objectTable,
            linkWriter,
            profile: profile,
          );
          component.write(writer);
          final bytes = Uint8List.fromList(writer.getContents());

          // Locate the exact placeholder slice inside the serialized codes section.
          final codesOffset = ByteData.sublistView(
            bytes,
          ).getUint32(8 + BytecodeProfile.digestLength + 7 * 8 + 4, Endian.little);
          final ownerCode = !inClosure
              ? component.codes[codeIndex]
              : component.codes.firstWhere((c) => c.closures.isNotEmpty);
          final prefix = BufferedWriter(
            component.stringTable,
            component.objectTable,
            linkWriter,
            profile: profile,
          );
          prefix.writePackedUInt30(ownerCode.flags);
          if (ownerCode.parameterFlags != null) {
            prefix.writePackedUInt30(ownerCode.parameterFlags!.length);
            for (final flag in ownerCode.parameterFlags!) {
              prefix.writePackedUInt30(flag);
            }
          }
          if (ownerCode.forwardingStubTargetCpIndex != null) {
            prefix.writePackedUInt30(ownerCode.forwardingStubTargetCpIndex!);
          }
          if (ownerCode.defaultFunctionTypeArgsCpIndex != null) {
            prefix.writePackedUInt30(ownerCode.defaultFunctionTypeArgsCpIndex!);
          }
          if (ownerCode.hasClosures) {
            prefix.writePackedUInt30(ownerCode.closures.length);
            for (final closure in ownerCode.closures) {
              closure.write(prefix);
            }
          }
          ownerCode.constantPool.write(prefix);
          if (!inClosure) {
            prefix.writePackedUInt30(placeholder.length);
          } else {
            // Advance past ownerCode instructions, exceptions, links, nullableFields.
            prefix.writePackedUInt30(ownerCode.bytecodes.length);
            prefix.appendUint8List(
              profile.encodeInstructions(ownerCode.bytecodes),
            );
            if (ownerCode.hasExceptionsTable) {
              ownerCode.exceptionsTable.write(prefix);
            }
            if (ownerCode.hasSourcePositions) {
              prefix.writeLinkOffset(ownerCode.sourcePositions!);
            }
            if (ownerCode.hasLocalVariables) {
              prefix.writeLinkOffset(ownerCode.localVariables!);
            }
            if (ownerCode.hasRecordedCoverage) {
              prefix.writeLinkOffset(ownerCode.recordedCoverage!);
            }
            if (ownerCode.hasNullableFields) {
              prefix.writePackedList(ownerCode.nullableFields);
            }
            final closureCode = ownerCode.closures.first.code!;
            prefix.writePackedUInt30(closureCode.flags);
            if (closureCode.hasLocalFunctionId) {
              prefix.writePackedUInt30(closureCode.localFunctionId);
            }
            prefix.writePackedUInt30(placeholder.length);
          }
          final pos = codesOffset + linkWriter.getOffset(ownerCode) + prefix.offset;
          expect(
            bytes.sublist(pos, pos + placeholder.length),
            placeholder,
            reason: 'Trap keeps wire byte 0 so placeholder matches verbatim',
          );
          bytes.setRange(pos, pos + rawWireBytes.length, rawWireBytes);
          return bytes;
        }

        // Verify baseline placeholder component reads cleanly.
        expect(targetClosureCode.bytecodes, isNotEmpty);
        expect(
          read(patchCodeWireBytes(inClosure: false, rawWireBytes: [0, 0]), profile)
              .codes,
          isNotEmpty,
        );
        expect(
          read(patchCodeWireBytes(inClosure: true, rawWireBytes: [0, 0]), profile)
              .codes,
          isNotEmpty,
        );

        // Inject EVERY VM-internal / invalid wire byte (opcodeCount..255) into
        // a compiled DBP3 Code stream (and representative bytes into ClosureCode).
        for (var badOp = BytecodeProfile.opcodeCount; badOp < 256; badOp++) {
          final mutated = patchCodeWireBytes(
            inClosure: false,
            rawWireBytes: [0, badOp, 0, 0, 0, 0],
          );
          expect(
            () => read(mutated, profile),
            throwsFormatException,
            reason: 'VM-internal/invalid wire byte $badOp in Code',
          );
        }
        for (final badOp in [
          BytecodeProfile.opcodeCount,
          BytecodeProfile.opcodeCount + 1,
          255,
          profile.encode(Opcode.kUnused04),
        ]) {
          final mutated = patchCodeWireBytes(
            inClosure: true,
            rawWireBytes: [0, badOp, 0, 0, 0, 0],
          );
          expect(
            () => read(mutated, profile),
            throwsFormatException,
            reason: 'VM-internal/reserved wire byte $badOp in ClosureCode',
          );
        }

        // Truncated wide instruction inside a DBP3 Code stream.
        final truncatedWide = patchCodeWireBytes(
          inClosure: false,
          rawWireBytes: [profile.encode(Opcode.kEntry_Wide), 1, 2],
        );
        expect(
          () => read(truncatedWide, profile),
          throwsFormatException,
          reason: 'truncated wide instruction in DBP3 Code',
        );
      },
    );

    test(
      'multi-seed profile cross-rejection across 8 distinct seeds and canonical DBC3',
      () async {
        const seedCount = 8;
        final profiles = [
          for (var n = 0; n < seedCount; n++) profileForSeed(seedNumber(n + 100)),
        ];
        expect(profiles.map((p) => p.id).toSet().length, seedCount);

        final canonical = await compile(program, null);
        final canonicalText = read(canonical).toString();
        final components = [
          for (final profile in profiles) await compile(program, profile),
        ];

        // Every component has unique bytes and decodes identically under its own profile.
        for (var i = 0; i < seedCount; i++) {
          expect(read(components[i], profiles[i]).toString(), canonicalText);
          // Canonical DBC3 rejected under every profile.
          expect(() => read(canonical, profiles[i]), throwsFormatException);
          // Every DBP3 component rejected without a profile.
          expect(() => read(components[i]), throwsFormatException);
          // Every cross-profile read rejected (all 8 * 7 = 56 pairs).
          for (var j = 0; j < seedCount; j++) {
            if (i == j) continue;
            expect(components[i], isNot(components[j]));
            expect(
              () => read(components[i], profiles[j]),
              throwsFormatException,
              reason: 'seed $i component must be rejected by seed $j profile',
            );
          }
        }
      },
    );
  });

  group('boundary fuzzing', () {
    test('256 adversarial BytecodeProfile.parse inputs never crash or accept', () {
      final rng = Random(0x5b07e002);
      final validBytes = encodeDocument(
        profileDocument(
          deriveWireOpcodes(developmentSeed, BytecodeProfile.opcodeCount),
        ),
      );
      for (var i = 0; i < 256; i++) {
        late List<int> mutated;
        switch (i % 5) {
          case 0:
            // Random truncation.
            mutated = validBytes.sublist(0, rng.nextInt(validBytes.length));
          case 1:
            // Random multi-byte corruption (including invalid UTF-8).
            mutated = List<int>.from(validBytes);
            final flips = 1 + rng.nextInt(4);
            for (var f = 0; f < flips; f++) {
              mutated[rng.nextInt(mutated.length)] ^= 1 + rng.nextInt(255);
            }
          case 2:
            // Duplicate JSON key injection.
            mutated = utf8.encode(
              '{"schema":"open-shorebird.diversification-profile",'
              '"schema":"open-shorebird.diversification-profile",'
              '"contract_version":3,"native_layout":null,"bytecode":{}}',
            );
          case 3:
            // Corrupted wire_opcodes permutation (duplicate or out-of-range).
            final wires = deriveWireOpcodes(
              seedNumber(i),
              BytecodeProfile.opcodeCount,
            );
            final idx = 1 + rng.nextInt(wires.length - 1);
            wires[idx] = rng.nextBool() ? wires[(idx + 1) % wires.length] : 256 + rng.nextInt(100);
            mutated = encodeDocument(profileDocument(wires));
          default:
            // Pure random bytes.
            mutated = List<int>.generate(1 + rng.nextInt(128), (_) => rng.nextInt(256));
        }
        expect(
          () => BytecodeProfile.parse(mutated),
          throwsA(isA<BytecodeProfileException>()),
          reason: 'fuzz case $i',
        );
      }
    });

    test('256 adversarial wire instruction streams fail cleanly with FormatException', () {
      final rng = Random(0x5b07e003);
      final profile = profileForSeed(developmentSeed);
      final validWire = profile.encodeInstructions(everyInstruction(Random(7)));
      final reservedWire = profile.encode(Opcode.kUnused04);

      for (var i = 0; i < 256; i++) {
        late List<int> stream;
        switch (i % 4) {
          case 0:
            // Out-of-range VM-internal opcode byte (>= opcodeCount).
            stream = [BytecodeProfile.opcodeCount + rng.nextInt(256 - BytecodeProfile.opcodeCount)];
          case 1:
            // Reserved opcode byte embedded after a valid Trap prefix.
            stream = [0, 0, reservedWire, rng.nextInt(256)];
          case 2:
            // Multi-byte wide instruction truncated mid-operand.
            final wide = profile.encode(Opcode.kEntry_Wide);
            stream = [wide, for (var b = 0; b < rng.nextInt(4); b++) rng.nextInt(256)];
          default:
            // Random prefix of validWire followed by enough out-of-range bytes
            // (max instruction size is 10 bytes) that at least one lands on an
            // opcode position or truncates an instruction.
            final cut = rng.nextInt(validWire.length);
            final invalidOp =
                BytecodeProfile.opcodeCount +
                (i % (256 - BytecodeProfile.opcodeCount));
            stream = [
              ...validWire.sublist(0, cut),
              for (var k = 0; k < 12; k++) invalidOp,
            ];
        }
        expect(
          () => profile.decodeInstructions(stream),
          throwsFormatException,
          reason: 'wire fuzz case $i',
        );
      }
    });
  });
}
