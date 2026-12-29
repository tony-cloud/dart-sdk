// Copyright (c) 2026, the Dart project authors. Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_from_binary.dart';
import 'package:kernel/binary/ast_to_binary.dart';
import 'package:test/test.dart';
import 'package:vm/metadata/procedure_attributes.dart';

void main() {
  test('patch flags and both selector IDs survive kernel serialization', () {
    final attributes = ProcedureAttributesMetadataRepository();
    final component = Component()..addMetadataRepository(attributes);
    const maxSelector = (1 << 28) - 1;
    for (var bits = 0; bits < 8; ++bits) {
      final uri = Uri.parse('package:fixture/library$bits.dart');
      final library = Library(uri, fileUri: uri)..parent = component;
      component.libraries.add(library);
      attributes.mapping[library] = ProcedureAttributesMetadata(
        methodOrSetterCalledDynamically: false,
        hasTearOffUses: false,
        isWithoutTypeFlowAnalysis: bits & 1 != 0,
        isShorebirdStructuralPatching: bits & 2 != 0,
        isShorebirdFullReplacement: bits & 4 != 0,
        methodOrSetterSelectorId: maxSelector - bits,
        getterSelectorId: maxSelector,
      );
    }

    final sink = BytesSink();
    BinaryPrinter(sink).writeComponentFile(component);
    final restoredAttributes = ProcedureAttributesMetadataRepository();
    final restored = Component()..addMetadataRepository(restoredAttributes);
    BinaryBuilderWithMetadata(sink.builder.takeBytes()).readComponent(restored);
    expect(restoredAttributes.mapping, hasLength(8));
    for (final (bits, library) in restored.libraries.indexed) {
      final value = restoredAttributes.mapping[library]!;
      expect(value.methodOrSetterCalledDynamically, isFalse);
      expect(value.getterCalledDynamically, isTrue);
      expect(value.hasTearOffUses, isFalse);
      expect(value.isWithoutTypeFlowAnalysis, bits & 1 != 0);
      expect(value.isShorebirdStructuralPatching, bits & 2 != 0);
      expect(value.isShorebirdFullReplacement, bits & 4 != 0);
      expect(value.methodOrSetterSelectorId, maxSelector - bits);
      expect(value.getterSelectorId, maxSelector);
    }
  });
}
