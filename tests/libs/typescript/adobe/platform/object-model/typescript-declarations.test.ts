import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { layer as platform } from '@effect/platform-node/NodeServices';
import { assert, it as test, layer } from '@effect/vitest';
import { Declaration } from '@rasm/object-model/declaration';
import { ObjectModel } from '@rasm/object-model/model';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Array, Context, Effect, FileSystem, Layer, Option, Order, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(ObjectModel);

// --- [FIXTURES] ------------------------------------------------------------------------

class Press extends Context.Service<Press>()('@rasm/test-object-model/typescript-declarations.test/Press', {
    make: Effect.gen(function* () {
        const { load } = yield* TypeScriptDeclarations.make({ modules: import.meta.dirname });
        const catalog = yield* load({ root: 'press', lib: ['es2024'], enumeration: 'Enumeration', preamble: "declare const press: typeof import('press').Press;\ndeclare const hostVersion: number;" });
        return { check: catalog.check, catalog, model: catalog.model() };
    }),
}) {
    static readonly declaration = (name: string) => Effect.flatMap(Press, ({ catalog }) => catalog.declaration(name));
    static readonly document = Press.declaration('Document').pipe(Effect.filterOrFail(Declaration.guards.Class));
}

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Press, Press.make))('TypeScriptDeclarations', (it) => {
    // --- [CATALOG]

    it.effect(
        'indexes classes, interfaces, object types, and enumerations, and leaves out variables',
        Effect.fnUntraced(function* () {
            const { catalog } = yield* Press;
            assert.deepStrictEqual(catalog.index, Declaration.cases.Index.make({ classes: ['Asset', 'Base', 'Bounds', 'Document', 'Enumeration', 'Holder', 'Page', 'Pages', 'Settings'], enumerations: ['Justification', 'Mode', 'SaveOptions'] }));
        }),
    );

    it.effect.each([
        { name: 'Document', expected: { parents: ['Base'], constructible: true, description: Option.some('Document the editor holds'), version: Option.some('18.0') } },
        { name: 'Pages', expected: { parents: [], constructible: false, description: Option.none(), version: Option.none() } },
        { name: 'Settings', expected: { parents: [], constructible: false, description: Option.none(), version: Option.none() } },
    ])(
        'reads $name as $expected',
        Effect.fnUntraced(function* ({ name, expected }) {
            const declaration = yield* Press.declaration(name);
            assert(Declaration.guards.Class(declaration));
            assert.deepStrictEqual(Struct.pick(declaration, ['parents', 'constructible', 'description', 'version']), expected);
        }),
    );

    it.effect.each([
        Declaration.Field.make({ name: 'maximum', type: Option.some('number'), readonly: true, static: true }),
        Declaration.Field.make({ name: 'ready', type: Option.some('Promise<Page>'), readonly: true, async: true }),
        Declaration.Field.make({ name: 'tint', type: Option.some('number'), readonly: false, optional: true, description: Option.some('Tint percentage (Range: 0 to 100)'), minimum: Option.some(0), maximum: Option.some(100) }),
    ])(
        'reads the type, qualifiers, and range of $name',
        Effect.fnUntraced(function* (expected) {
            const { fields } = yield* Press.document;
            assert.deepStrictEqual(
                fields.filter(({ name }) => name === expected.name),
                [expected],
            );
        }),
    );

    it.effect(
        'reads a static method that answers a promise with the version that added it',
        Effect.fnUntraced(function* () {
            const { methods } = yield* Press.document;
            assert.deepStrictEqual(
                methods.filter(({ name }) => name === 'open'),
                [Declaration.Method.make({ name: 'open', type: Option.some('Promise<Document>'), static: true, async: true, version: Option.some('19.1'), parameters: [Declaration.Parameter.make({ name: 'path', type: Option.some('string') })] })],
            );
        }),
    );

    it.effect(
        'reads each overload with its optional, ranged, and rest parameters',
        Effect.fnUntraced(function* () {
            const { methods } = yield* Press.document;
            assert.deepStrictEqual(
                methods.filter(({ name }) => name === 'place').map(({ parameters }) => parameters),
                [
                    [Declaration.Parameter.make({ name: 'page', type: Option.some('Page') }), Declaration.Parameter.make({ name: 'opacity', type: Option.some('number'), optional: true, description: Option.some('Opacity (Range: 0 to 1)'), minimum: Option.some(0), maximum: Option.some(1) })],
                    [Declaration.Parameter.make({ name: 'asset', type: Option.some('Asset') }), Declaration.Parameter.make({ name: 'target', type: Option.some('Page') }), Declaration.Parameter.make({ name: 'notes', type: Option.some('string[]'), optional: true })],
                ],
            );
        }),
    );

    it.effect.each([
        {
            name: 'SaveOptions',
            members: [
                { name: 'YES', value: Option.some(1) },
                { name: 'NO', value: Option.some(2) },
            ],
        },
        {
            name: 'Mode',
            members: [
                { name: 'SCREEN', value: Option.some('screen') },
                { name: 'PRINT', value: Option.some('print') },
            ],
        },
    ])(
        'reads $members as the members of $name',
        Effect.fnUntraced(function* ({ name, members }) {
            const declaration = yield* Press.declaration(name);
            assert(Declaration.guards.Enumeration(declaration));
            assert.deepStrictEqual(declaration.members.map(Struct.pick(['name', 'value'])), members);
        }),
    );

    // --- [MODEL]

    it.effect.each([
        { field: 'name', expected: { setter: Option.none(), array: Option.none(), collection: Option.none() } },
        { field: 'selection', expected: { setter: Option.some(['Asset', 'Page']), array: Option.none(), collection: Option.none() } },
        { field: 'caption', expected: { setter: Option.some([]), array: Option.none(), collection: Option.none() } },
        { field: 'pages', expected: { setter: Option.some([]), array: Option.some(['Page']), collection: Option.none() } },
        { field: 'holders', expected: { setter: Option.none(), array: Option.some(['Base', 'Document']), collection: Option.none() } },
        { field: 'bounds', expected: { setter: Option.some([]), array: Option.none(), collection: Option.none() } },
        { field: 'pageCollection', expected: { setter: Option.none(), array: Option.none(), collection: Option.some('Page') } },
        { field: 'focus', expected: { setter: Option.some(['Asset', 'Page']), array: Option.none(), collection: Option.none() } },
    ])(
        'models $field by the objects it holds and accepts',
        Effect.fnUntraced(function* ({ field, expected }) {
            const { model } = yield* Press;
            const { setter, ...fieldModel } = yield* Effect.fromNullishOr(model.fields['Document']?.[field]);
            assert.deepStrictEqual<object>({ ...fieldModel, setter: Option.map(setter, Array.sort(Order.String)) }, expected);
        }),
    );

    it.effect.each([
        { method: 'place', expected: [new Set(['Page', 'Asset']), new Set(['Page']), new Set<string>()] },
        { method: 'close', expected: [new Set(['SaveOptions'])] },
    ])(
        'models $method by the objects each position accepts across overloads',
        Effect.fnUntraced(function* ({ method, expected }) {
            const { model } = yield* Press;
            assert.deepStrictEqual(
                model.methods['Document']?.[method]?.map((classes) => new Set(classes)),
                expected,
            );
        }),
    );

    it.effect(
        'leaves out a member keyed by a symbol, whose name in the compiler holds a number of its session',
        Effect.fnUntraced(function* () {
            const { model } = yield* Press;
            const { methods } = yield* Effect.filterOrFail(Press.declaration('Pages'), Declaration.guards.Class);
            assert.deepStrictEqual([Struct.keys(model.methods['Pages'] ?? {}), methods.map(Struct.get('name'))], [['item'], ['item']]);
        }),
    );

    it.effect(
        'packs a member that classes share once, and unpacks the same model',
        Effect.fnUntraced(function* () {
            const { model } = yield* Press;
            const twice = { ...model, fields: { ...model.fields, Copy: model.fields['Document'] ?? {} }, methods: { ...model.methods, Copy: model.methods['Document'] ?? {} } };
            const [once, packed] = yield* Effect.forEach([model, twice], (each) => Schema.encodeEffect(Json)(each));
            assert.isBelow((packed ?? '').length - (once ?? '').length, 200);
            assert.deepStrictEqual(yield* Schema.decodeEffect(Json)(packed ?? ''), twice);
        }),
    );

    it.effect(
        'models enumerations by their own members, without those of the base enumeration',
        Effect.fnUntraced(function* () {
            const { model } = yield* Press;
            assert.deepStrictEqual(model.enumerations, { Justification: ['LEFT', 'RIGHT'], Mode: ['SCREEN', 'PRINT'], SaveOptions: ['YES', 'NO'] });
        }),
    );

    // --- [DIAGNOSTICS]

    it.effect.each([
        { code: 'const held = press.app.activeDocument;\nheld.margin;', expected: { code: 2339, line: Option.some(2), typeName: Option.some('Document') } },
        { code: 'press.settings.margin;', expected: { code: 2339, line: Option.some(1), typeName: Option.some('Settings') } },
        { code: 'press.app.margin;', expected: { code: 2339, line: Option.some(1), typeName: Option.none() } },
        { code: 'const x = ;', expected: { code: 1109, line: Option.some(1), typeName: Option.none() } },
    ])(
        'reports $code as $expected',
        Effect.fnUntraced(function* ({ code, expected }) {
            const { check } = yield* Press;
            const { errors, deprecated } = yield* check(code);
            assert.deepStrictEqual([errors.map(Struct.pick(['code', 'line', 'typeName'])), deprecated], [[expected], []]);
        }),
    );

    it.effect(
        'accepts a script that fits its declarations, and leaves out hints of the compiler that name no deprecated member',
        Effect.fnUntraced(function* () {
            const { check } = yield* Press;
            assert.deepStrictEqual(yield* check('const unread = 1;\npress.app.activeDocument.tint = hostVersion;'), { errors: [], deprecated: [] });
        }),
    );

    it.effect.each([
        { body: 'press.app.activeDocument.sheets;', code: 6385, text: "'sheets' is deprecated. Use `pages` instead" },
        { body: 'press.app.activeDocument.print();', code: 6387, text: "The signature '(): void' of 'press.app.activeDocument.print' is deprecated." },
    ])(
        'accepts $body and reports $text',
        Effect.fnUntraced(function* ({ body, code, text }) {
            const { check } = yield* Press;
            assert.deepStrictEqual(yield* check(body), { errors: [], deprecated: [{ code, text, line: Option.some(1), typeName: Option.some('Document') }] });
        }),
    );
});

test.effect(
    'reads global declarations as classes: a constructor interface as the static side of its class, and an object of its own type as static members alone',
    Effect.fnUntraced(function* () {
        const modules = yield* temporaryFolder({
            'globals/index.d.ts': `
                interface FileConstructor {
                    readonly prototype: File;
                    readonly separator: string;
                    new (path?: string): File;
                    open(path: string): File;
                }
                declare const File: FileConstructor;
                interface BaseFile {
                    readonly exists: boolean;
                }
                interface File extends BaseFile {
                    readonly opener: FileConstructor;
                    write(text: string): boolean;
                }
                interface Math {
                    readonly PI: number;
                    abs(value: number): number;
                }
                declare const Math: Math;
            `,
        });
        const { load } = yield* TypeScriptDeclarations.make({ modules });
        const { index, declaration } = yield* load({ root: 'globals', lib: [], types: ['globals/index'] });
        assert.deepStrictEqual(index.classes, ['BaseFile', 'File', 'Math']);
        const classes = yield* Effect.forEach(['File', 'Math'], (name) => Effect.filterOrFail(declaration(name), Declaration.guards.Class));
        assert.deepStrictEqual(
            classes.map(({ parents, constructible, fields, methods }) => ({ parents, constructible, members: [...fields, ...methods].map(({ name, static: isStatic }) => [name, isStatic]) })),
            [
                {
                    parents: ['BaseFile'],
                    constructible: true,
                    members: [
                        ['opener', false],
                        ['exists', false],
                        ['separator', true],
                        ['write', false],
                        ['open', true],
                    ],
                },
                {
                    parents: [],
                    constructible: false,
                    members: [
                        ['PI', true],
                        ['abs', true],
                    ],
                },
            ],
        );
    }, Effect.provide(platform)),
);

test.effect(
    'reads declarations and libraries through this process when it starts another compiler executable',
    Effect.fnUntraced(function* () {
        const manifest = yield* Effect.fromNullishOr(findPackageJSON(`@typescript/typescript-${process.platform}-${process.arch}`, import.meta.resolve('@typescript/native/package.json')));
        const library = join(dirname(manifest), 'lib');
        const executable = join(yield* temporaryFolder({ 'lib.d.ts': '' }), 'tsc');
        yield* FileSystem.FileSystem.use((files) => files.copyFile(join(library, 'tsc.original'), executable));
        const { load } = yield* TypeScriptDeclarations.make({ modules: import.meta.dirname, compiler: { executable, library } });
        const { check, index } = yield* load({ root: 'press', lib: ['es2024'], enumeration: 'Enumeration', preamble: "declare const press: typeof import('press').Press;" });
        assert.include(index.classes, 'Document');
        const { errors } = yield* check('press.app.activeDocument.tint = [1].at(0);\npress.settings.margin;');
        assert.deepStrictEqual(errors.map(Struct.pick(['code', 'line'])), [{ code: 2339, line: Option.some(2) }]);
    }, Effect.provide(platform)),
);
