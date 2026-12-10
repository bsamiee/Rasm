import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readDocuments } from '@rasm/aftereffects/scripting/declarations';
import type { Declaration } from '@rasm/object-model/declaration';
import { Effect, FileSystem, Option, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENTED = [
    '{"name":"Layer","description":"Layer object","properties":[{"Name":"opacity","Type":"number","Access":"RW","Min Version":"25.0","Description":"Opacité de la couche ✓"},{"Name":"id","Type":"  number ","Access":"R","Min Version":" ","Description":""}],"methods":[]}',
    '{"name":"Overview","description":null,"properties":[],"methods":[]}',
    '{"name":"Comp","description":null,"properties":[],"methods":[{"name":"layer","returns":"Layer","since":"24.1","description":"Find a layer","parameters":[{"Name":"index","Type":" number ","Description":"One-based index"}]}]}',
].join('\n');

// --- [OPERATIONS] ----------------------------------------------------------------------

const methodContract = ({ parameters, ...method }: typeof Declaration.Method.Type) => ({ ...Struct.pick(method, ['name', 'type', 'version', 'description']), parameters: parameters.map(Struct.pick(['name', 'type', 'description'])) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readDocuments, () => {
    it.effect(
        'indexes only documents declaring a property or method',
        Effect.fnUntraced(function* () {
            const { index, definition } = yield* readDocuments(DOCUMENTED);
            assert.deepStrictEqual(index.classes, ['Comp', 'Layer']);
            const missing = yield* Effect.flip(definition('Overview'));
            assert.deepStrictEqual([missing.reason._tag, missing.subject, missing.candidates], ['Missing', 'class or enumeration', ['Layer', 'Comp']]);
        }),
    );

    it.effect(
        'retains access and version while omitting blank prose on properties',
        Effect.fnUntraced(function* () {
            const { definition } = yield* readDocuments(DOCUMENTED);
            const documented = yield* definition('Layer');
            assert.deepStrictEqual(documented.fields.map(Struct.pick(['name', 'type', 'readonly', 'version', 'description'])), [
                { name: 'opacity', type: Option.some('number'), readonly: false, version: Option.some('25.0'), description: Option.some('Opacité de la couche ✓') },
                { name: 'id', type: Option.some('number'), readonly: true, version: Option.none(), description: Option.none() },
            ]);
        }),
    );

    it.effect(
        'retains parameter names, types, descriptions, and method introduction version',
        Effect.fnUntraced(function* () {
            const { definition } = yield* readDocuments(DOCUMENTED);
            const comp = yield* definition('Comp');
            assert.deepStrictEqual(comp.methods.map(methodContract), [{ name: 'layer', type: Option.some('Layer'), version: Option.some('24.1'), description: Option.some('Find a layer'), parameters: [{ name: 'index', type: Option.some('number'), description: Option.some('One-based index') }] }]);
        }),
    );

    it.effect(
        'rejects a property whose access mode is not in the document contract',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(readDocuments(DOCUMENTED.replace('"Access":"RW"', '"Access":"W"')));
            assert.include(failed.message, '[0]["properties"][0]["Access"]');
            assert.include(failed.message, 'Expected "R" | "RW"');
        }),
    );
});

it.live(
    'parses the markdown reference layout into property and method declarations',
    Effect.fnUntraced(function* () {
        const [files, spawner] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
        const file = yield* files.makeTempFileScoped({ suffix: '.md' });
        yield* files.writeFileString(
            file,
            `---
description: A layer with a position
---
# SampleLayer

## Properties

| Name | Type | Access | Min Version | Description |
| --- | --- | --- | --- | --- |
| id | number | R | 24.1 | Layer identifier |

## Methods

### translate

Moves a layer.

Returns: void

Since: 25.0

| Name | Type | Description |
| --- | --- | --- |
| delta | number | Distance |
`,
        );
        const query = fileURLToPath(new URL('declarations.mq', import.meta.resolve('@rasm/aftereffects/scripting/reference.node')));
        const rows = yield* spawner.string(ChildProcess.make('mq', ['--aggregate', '--parallel-threshold', '1', '--from-file', query, '--output-format', 'jsonl', file], { stderr: 'inherit' }));
        const { definition } = yield* readDocuments(rows);
        const documented = yield* definition('SampleLayer');
        assert.deepStrictEqual(
            [documented.description, documented.fields.map(Struct.pick(['name', 'readonly', 'version', 'description'])), documented.methods.map(methodContract)],
            [
                Option.some('A layer with a position'),
                [{ name: 'id', readonly: true, version: Option.some('24.1'), description: Option.some('Layer identifier') }],
                [{ name: 'translate', type: Option.some('void'), version: Option.some('25.0'), description: Option.some('Moves a layer.'), parameters: [{ name: 'delta', type: Option.some('number'), description: Option.some('Distance') }] }],
            ],
        );
    }, Effect.provide(layer)),
);
