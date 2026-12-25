import { join } from 'node:path';
import { assert, describe, it } from '@effect/vitest';
import { ExtendScriptDeclarations } from '@rasm/extendscript/declarations';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Effect, Match, Option, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const EMPTY = DeclarationCatalog.of([]);
const merged = Effect.reduce(
    [
        `<dictionary><package>
<classdef name="File" dynamic="true"><shortdesc>File handle</shortdesc><superclass>BaseFile</superclass>
    <elements type="constructor"><method name="File"><parameters><parameter name="path" optional="true"><datatype><type>String</type></datatype></parameter></parameters></method></elements>
    <elements type="class"><property name="separator" rwaccess="readonly"><datatype><type>String</type></datatype></property><method name="open"><datatype><type>File</type></datatype></method></elements>
    <elements type="instance">
        <property name="length" rwaccess="readonly"><datatype><type>Number</type><min>0</min><max>4096</max></datatype></property>
        <method name="write"><parameters><parameter name="text" optional="true"><datatype><type>String</type></datatype><datatype><type>Number</type><array size="4"/></datatype></parameter></parameters><datatype><type>Boolean</type></datatype></method>
    </elements>
</classdef>
<classdef name="Math" dynamic="true"><elements type="class"><property name="PI" rwaccess="readonly"><datatype><type>Number</type></datatype></property></elements></classdef>
<classdef name="Point" dynamic="true"><elements type="instance"><property name="left"><datatype><type>Number</type></datatype></property></elements></classdef>
<classdef name="Rectangle"><elements type="class"><property name="core"><datatype><type>Number</type></datatype></property></elements></classdef>
</package></dictionary>`,
        `<dictionary><package>
<classdef name="Window"><elements type="instance"><property name="text" rwaccess="readwrite"><datatype><type>String</type></datatype></property></elements></classdef>
<classdef name="Rectangle"><elements type="class"><property name="bounds"><datatype><type>Number</type><array/></datatype></property></elements></classdef>
</package></dictionary>`,
        `<dictionary><package>
<classdef name="Point" dynamic="true"><elements type="class"><property name="anchor"><datatype><type>Number</type><array/></datatype></property></elements></classdef>
<classdef name="Layer" dynamic="true"><elements type="instance"><property name="name"><datatype><type>String</type></datatype></property></elements></classdef>
<classdef name="BlendMode" enumeration="true"><elements type="class"><property name="MULTIPLY"><datatype><type>number</type><value>2</value></datatype></property></elements></classdef>
</package></dictionary>`,
    ],
    () => EMPTY,
    (core, dictionary) => ExtendScriptDeclarations.read(dictionary, core),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('ExtendScriptDeclarations', () => {
    it.effect(
        'indexes the classes and enumerations of the core and the dictionary once, a class of the dictionary replacing a core class of the same name',
        Effect.fnUntraced(function* () {
            const { declaration, index } = yield* merged;
            assert.deepStrictEqual(index, { _tag: 'Index', classes: ['File', 'Layer', 'Math', 'Point', 'Rectangle', 'Window'], enumerations: ['BlendMode'] });
            const replaced = yield* Effect.forEach(['Point', 'Rectangle'], declaration);
            assert.deepStrictEqual(
                replaced.map((declared) => (declared._tag === 'Class' ? declared.fields.map(({ name }) => name) : [])),
                [['anchor'], ['bounds']],
            );
        }),
    );

    it.effect(
        'reads access, range, optional parameters, union and array types, static members and inheritance of a class',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* merged;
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

    it.effect(
        'reads a class holding only static members or only instance members as not constructible, and an enumeration with its member values',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* merged;
            const declared = yield* Effect.forEach(['Math', 'Layer', 'Window', 'BlendMode'], declaration);
            assert.deepStrictEqual(declared.map(Match.typeTags<(typeof declared)[number], unknown>()({ Class: ({ constructible }) => constructible, Enumeration: ({ members }) => members.map(Struct.pick(['name', 'value'])) })), [false, false, false, [{ name: 'MULTIPLY', value: Option.some('2') }]]);
        }),
    );

    it.effect(
        'keeps a class whose dictionary holds a kind of group it does not know, the members of that group among its own',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* ExtendScriptDeclarations.read('<dictionary><package><classdef name="Swatch"><elements type="instance"><property name="tint"/></elements><elements type="event"><property name="changed"/></elements></classdef></package></dictionary>', EMPTY);
            const swatch = yield* declaration('Swatch');
            assert(swatch._tag === 'Class');
            assert.deepStrictEqual(swatch.fields.map(Struct.pick(['name', 'static'])), [
                { name: 'tint', static: false },
                { name: 'changed', static: false },
            ]);
        }),
    );

    it.effect(
        'loads the core classes ExtendScript offers beside JavaScript, ScriptUI and XMPScript among them',
        Effect.fnUntraced(function* () {
            const { load } = yield* TypeScriptDeclarations.make({ modules: join(import.meta.dirname, 'node_modules') });
            const { index, declaration } = yield* load(ExtendScriptDeclarations.core);
            assert.includeMembers([...index.classes], ['CSXSEvent', 'ExternalObject', 'File', 'Folder', 'Socket', 'UnitValue', 'Window', 'XMPMetaInstance']);
            const file = yield* declaration('File');
            assert(file._tag === 'Class');
            assert.isTrue(file.constructible);
            assert.includeMembers(
                file.methods.filter(({ static: shared }) => shared).map(({ name }) => name),
                ['decode', 'openDialog'],
            );
        }),
    );
});
