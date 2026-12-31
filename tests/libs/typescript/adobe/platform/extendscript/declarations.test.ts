import { join } from 'node:path';
import { assert, it } from '@effect/vitest';
import { extendScriptDeclarations } from '@rasm/extendscript/declarations';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Effect, Match, Option, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const CONSTRUCTORS = `<dictionary><package>
<classdef name="File" dynamic="true"><shortdesc>File handle</shortdesc><superclass>BaseFile</superclass>
    <elements type="constructor"><method name="File"><parameters><parameter name="path" optional="true"><datatype><type>String</type></datatype></parameter></parameters></method></elements>
    <elements type="class"><property name="separator" rwaccess="readonly"><datatype><type>String</type></datatype></property><method name="open"><datatype><type>File</type></datatype></method></elements>
    <elements type="instance">
        <property name="length" rwaccess="readonly"><datatype><type>Number</type><min>0</min><max>4096</max></datatype></property>
        <method name="write"><parameters><parameter name="text" optional="true"><datatype><type>String</type></datatype><datatype><type>Number</type><array size="4"/></datatype></parameter></parameters><datatype><type>Boolean</type></datatype></method>
    </elements>
</classdef>
<classdef name="Math" dynamic="true"><elements type="class"><property name="PI" rwaccess="readonly"><datatype><type>Number</type></datatype></property></elements></classdef>
<classdef name="Layer" dynamic="true"><elements type="instance"><property name="name"><datatype><type>String</type></datatype></property></elements></classdef>
</package></dictionary>`;

const NO_CONSTRUCTORS = `<dictionary><package>
<classdef name="Window"><elements type="instance"><property name="text" rwaccess="readwrite"><datatype><type>String</type></datatype></property></elements></classdef>
<classdef name="Swatch"><elements type="class"><property name="tint"><datatype><type>Number</type><array/></datatype></property></elements><elements type="event"><property name="changed"/></elements></classdef>
<classdef name="BlendMode" enumeration="true"><elements type="class"><property name="MULTIPLY"><datatype><type>number</type><value>2</value></datatype></property></elements></classdef>
</package></dictionary>`;

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(TypeScriptDeclarations.layer({ modules: join(import.meta.dirname, 'node_modules') }))('extendScriptDeclarations', (suite) => {
    suite.effect(
        'offers the classes of a dictionary beside those of the core, a class of the dictionary replacing the core class of its name',
        Effect.fnUntraced(function* () {
            const { declaration, index } = yield* extendScriptDeclarations(NO_CONSTRUCTORS);
            assert.includeMembers([...index.classes], ['CSXSEvent', 'ExternalObject', 'File', 'Folder', 'Socket', 'Swatch', 'UnitValue', 'XMPMetaInstance']);
            assert.include(index.enumerations, 'BlendMode');
            assert.lengthOf(
                index.classes.filter((name) => name === 'Window'),
                1,
            );
            const [window, file] = yield* Effect.all([declaration('Window'), declaration('File')]);
            assert(window._tag === 'Class' && file._tag === 'Class');
            assert.deepStrictEqual(window.fields.map(Struct.get('name')), ['text']);
            assert.isTrue(file.constructible);
            assert.includeMembers(
                file.methods.filter(({ static: isStatic }) => isStatic).map(({ name }) => name),
                ['decode', 'openDialog'],
            );
        }),
    );

    suite.effect(
        'reads access, range, optional parameters, union and array types, static members and inheritance of a class',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* extendScriptDeclarations(CONSTRUCTORS);
            const file = yield* declaration('File');
            assert(file._tag === 'Class');
            assert.deepStrictEqual([file.constructible, file.parents, file.description], [true, ['BaseFile'], Option.some('File handle')]);
            assert.deepStrictEqual(file.fields.map(Struct.pick(['name', 'type', 'static', 'readonly', 'minimum', 'maximum', 'optional'])), [
                { name: 'separator', type: Option.some('String'), static: true, readonly: true, minimum: Option.none(), maximum: Option.none(), optional: false },
                { name: 'length', type: Option.some('Number'), static: false, readonly: true, minimum: Option.some(0), maximum: Option.some(4096), optional: false },
            ]);
            assert.deepStrictEqual(
                file.methods.map(({ name, type, static: isStatic, parameters }) => ({ name, type, static: isStatic, parameters: parameters.map(Struct.pick(['name', 'type', 'optional'])) })),
                [
                    { name: 'open', type: Option.some('File'), static: true, parameters: [] },
                    { name: 'write', type: Option.some('Boolean'), static: false, parameters: [{ name: 'text', type: Option.some('String | Number[]'), optional: true }] },
                ],
            );
        }),
    );

    suite.effect.each([
        { dictionary: CONSTRUCTORS, names: ['Math', 'Layer'], expected: [false, false] },
        { dictionary: NO_CONSTRUCTORS, names: ['Window', 'Swatch', 'BlendMode'], expected: [false, true, [{ name: 'MULTIPLY', value: Option.some('2') }]] },
    ])(
        'reads which of $names a script can construct, and an enumeration with its member values',
        Effect.fnUntraced(function* ({ dictionary, names, expected }) {
            const { declaration } = yield* extendScriptDeclarations(dictionary);
            const declarations = yield* Effect.forEach(names, declaration);
            assert.deepStrictEqual(declarations.map(Match.typeTags<(typeof declarations)[number], unknown>()({ Class: ({ constructible }) => constructible, Enumeration: ({ members }) => members.map(Struct.pick(['name', 'value'])) })), expected);
        }),
    );

    suite.effect(
        'keeps the members of a kind of group it does not know among those of the class',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* extendScriptDeclarations(NO_CONSTRUCTORS);
            const swatch = yield* declaration('Swatch');
            assert(swatch._tag === 'Class');
            assert.deepStrictEqual(swatch.fields.map(Struct.pick(['name', 'type', 'static'])), [
                { name: 'tint', type: Option.some('Number[]'), static: false },
                { name: 'changed', type: Option.none(), static: false },
            ]);
        }),
    );
});
