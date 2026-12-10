import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Array, Context, Effect, FileSystem, Layer, Option, Path, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [SERVICES] ------------------------------------------------------------------------

class PressDeclarations extends Context.Service<PressDeclarations>()('@rasm/test-object-model/typescript-declarations.test/PressDeclarations', {
    make: Effect.gen(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const modules = yield* fs.makeTempDirectoryScoped();
        yield* fs.makeDirectory(path.join(modules, 'press'));
        yield* fs.writeFileString(path.join(modules, 'press', 'package.json'), yield* Schema.encodeEffect(Json)({ name: 'press', types: 'index.ts' }));
        yield* fs.writeFileString(
            path.join(modules, 'press', 'index.ts'),
            `export declare enum SaveOptions { YES = 1, NO = 2 }
export declare enum Mode { SCREEN = "screen", PRINT = "print" }
export declare class Base { readonly id: number; }
export declare class Page { readonly number: number; }
export declare class Asset { readonly path: string; }
/** @collection Page */
export interface Pages { item(index: number): Page; }
/** Document held by the editor. @minVersion 18.0 */
export declare class Document extends Base {
    readonly name: string;
    static readonly maximum: number;
    readonly ready: Promise<Page>;
    /** Tint percentage (Range: 0 to 100) */
    tint?: number;
    selection: Page | Asset;
    caption: string | Page;
    pages: Page[];
    readonly pageCollection: Pages;
    get focus(): Page;
    set focus(value: Page | Asset);
    close(saving: SaveOptions): void;
    /** @since 19.1 */
    static open(path: string): Promise<Document>;
    /** Place an asset.
     * @param opacity Opacity (Range: 0 to 1)
     */
    place(page: Page, opacity?: number): Promise<Asset>;
    place(asset: Asset, target: Page, ...notes: string[]): Promise<Asset>;
}
export class Loader { load(page: Page, copies = 2): void {} }
export type Settings = { value: number };
export declare const settings: Settings;
export declare const app: { readonly activeDocument: Document };
export declare namespace Press { class Plate { readonly name: string; } }
`,
        );
        const declarations = yield* TypeScriptDeclarations.open(modules);
        const { check, catalog, model } = yield* declarations.load({
            root: 'press',
            lib: ['es2024'],
            preamble: `declare function require(id: 'press'): typeof import('press');
declare const hostVersion: number;
declare const hostName: string;`,
        });
        return { check, catalog: yield* catalog, model: yield* model };
    }),
}) {
    static readonly layer = this.make.pipe(Layer.effect(this), Layer.provide(layer));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(PressDeclarations.layer)('TypeScriptDeclarations', (methods) => {
    methods.effect(
        'catalog indexes exported types and namespace classes while excluding ambient value declarations',
        Effect.fnUntraced(function* () {
            const { catalog } = yield* PressDeclarations;
            assert.deepStrictEqual(catalog.index.classes, ['Asset', 'Base', 'Document', 'Loader', 'Page', 'Pages', 'Plate', 'Settings']);
            assert.deepStrictEqual(catalog.index.enumerations, ['Mode', 'SaveOptions']);
        }),
    );

    methods.effect(
        'catalog records a document class parent, constructibility, description, and minimum version',
        Effect.fnUntraced(function* () {
            const { catalog } = yield* PressDeclarations;
            const document = yield* catalog.definition('Document');
            assert(Declaration.guards.Class(document));
            assert.deepStrictEqual(Struct.pick(document, ['name', 'parents', 'constructible', 'description', 'version']), {
                name: 'Document',
                parents: ['Base'],
                constructible: true,
                description: Option.some('Document held by the editor.'),
                version: Option.some('18.0'),
            });
        }),
    );

    methods.effect(
        'catalog reports interface and type literal as nonconstructible',
        Effect.fnUntraced(function* () {
            const { catalog } = yield* PressDeclarations;
            const [pages, settings] = yield* Effect.all([catalog.definition('Pages'), catalog.definition('Settings')]);
            assert(Declaration.guards.Class(pages));
            assert(Declaration.guards.Class(settings));
            assert.deepStrictEqual([pages.constructible, settings.constructible], [false, false]);
        }),
    );

    methods.effect.each([
        { name: 'name', expected: { readonly: true, optional: false, static: false, async: false, type: Option.some('string'), minimum: Option.none(), maximum: Option.none() } },
        { name: 'maximum', expected: { readonly: true, optional: false, static: true, async: false, type: Option.some('number'), minimum: Option.none(), maximum: Option.none() } },
        { name: 'ready', expected: { readonly: true, optional: false, static: false, async: true, type: Option.some('Promise<Page>'), minimum: Option.none(), maximum: Option.none() } },
        { name: 'tint', expected: { readonly: false, optional: true, static: false, async: false, type: Option.some('number'), minimum: Option.some(0), maximum: Option.some(100) } },
    ])(
        'catalog reflects the field metadata of $name',
        Effect.fnUntraced(function* ({ name, expected }) {
            const { catalog } = yield* PressDeclarations;
            const document = yield* catalog.definition('Document');
            assert(Declaration.guards.Class(document));
            const field = yield* Effect.fromOption(Array.findFirst(document.fields, (candidate) => candidate.name === name));
            assert.deepStrictEqual(Struct.pick(field, ['readonly', 'optional', 'static', 'async', 'type', 'minimum', 'maximum']), expected);
        }),
    );

    methods.effect(
        'catalog records an async static method and version tag',
        Effect.fnUntraced(function* () {
            const { catalog } = yield* PressDeclarations;
            const document = yield* catalog.definition('Document');
            assert(Declaration.guards.Class(document));
            const open = yield* Effect.fromOption(Array.findFirst(document.methods, (method) => method.name === 'open'));
            assert.deepStrictEqual(Struct.pick(open, ['static', 'async', 'version', 'type']), { static: true, async: true, version: Option.some('19.1'), type: Option.some('Promise<Document>') });
        }),
    );

    methods.effect(
        'catalog retains overload signatures and optional and rest parameter metadata',
        Effect.fnUntraced(function* () {
            const { catalog } = yield* PressDeclarations;
            const document = yield* catalog.definition('Document');
            assert(Declaration.guards.Class(document));
            const overloads = document.methods.filter(({ name }) => name === 'place');
            assert.deepStrictEqual(
                overloads.map(({ parameters, static: isStatic, async, type }) => ({ parameters: parameters.map(Struct.pick(['name', 'optional', 'type', 'minimum', 'maximum'])), static: isStatic, async, type })),
                [
                    {
                        static: false,
                        async: true,
                        type: Option.some('Promise<Asset>'),
                        parameters: [
                            { name: 'page', optional: false, type: Option.some('Page'), minimum: Option.none(), maximum: Option.none() },
                            { name: 'opacity', optional: true, type: Option.some('number'), minimum: Option.some(0), maximum: Option.some(1) },
                        ],
                    },
                    {
                        static: false,
                        async: true,
                        type: Option.some('Promise<Asset>'),
                        parameters: [
                            { name: 'asset', optional: false, type: Option.some('Asset'), minimum: Option.none(), maximum: Option.none() },
                            { name: 'target', optional: false, type: Option.some('Page'), minimum: Option.none(), maximum: Option.none() },
                            { name: 'notes', optional: true, type: Option.some('string[]'), minimum: Option.none(), maximum: Option.none() },
                        ],
                    },
                ],
            );
        }),
    );

    methods.effect(
        'a parameter with a default value is optional even without a question mark',
        Effect.fnUntraced(function* () {
            const { catalog } = yield* PressDeclarations;
            const loader = yield* catalog.definition('Loader');
            assert(Declaration.guards.Class(loader));
            const load = yield* Effect.fromOption(Array.findFirst(loader.methods, ({ name }) => name === 'load'));
            assert.deepStrictEqual(load.parameters.map(Struct.pick(['name', 'optional', 'type'])), [
                { name: 'page', optional: false, type: Option.some('Page') },
                { name: 'copies', optional: true, type: Option.some('number') },
            ]);
        }),
    );

    methods.effect.each([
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
        'catalog reads names and constant values of $name',
        Effect.fnUntraced(function* ({ name, members }) {
            const { catalog } = yield* PressDeclarations;
            const enumeration = yield* catalog.definition(name);
            assert(Declaration.guards.Enumeration(enumeration));
            assert.deepStrictEqual(enumeration.members.map(Struct.pick(['name', 'value'])), members);
        }),
    );

    methods.effect.each([
        { field: 'name', settable: false, classes: [], array: Option.none(), collection: Option.none() },
        { field: 'selection', settable: true, classes: ['Page', 'Asset'], array: Option.none(), collection: Option.none() },
        { field: 'caption', settable: true, classes: [], array: Option.none(), collection: Option.none() },
        { field: 'pages', settable: true, classes: [], array: Option.some('Page'), collection: Option.none() },
        { field: 'pageCollection', settable: false, classes: [], array: Option.none(), collection: Option.some('Page') },
        { field: 'focus', settable: true, classes: ['Page', 'Asset'], array: Option.none(), collection: Option.none() },
    ])(
        'model identifies assignable object and collection types of $field',
        Effect.fnUntraced(function* ({ field, ...expected }) {
            const { model } = yield* PressDeclarations;
            const document = yield* Effect.fromOption(Record.get(model.classes, 'Document'));
            const actual = yield* Effect.fromOption(Record.get(document.fields, field));
            assert.strictEqual(actual.settable, expected.settable);
            assert.deepStrictEqual(actual.array, expected.array);
            assert.deepStrictEqual(actual.collection, expected.collection);
            assert.sameMembers([...actual.classes], expected.classes);
        }),
    );

    methods.effect(
        'model aligns overload parameters by ordinal position including an untyped trailing position',
        Effect.fnUntraced(function* () {
            const { model } = yield* PressDeclarations;
            const document = yield* Effect.fromOption(Record.get(model.classes, 'Document'));
            assert.deepStrictEqual(
                document.methods['place']?.map((column) => [...column].sort()),
                [['Asset', 'Page'], ['Page'], []],
            );
        }),
    );

    methods.effect(
        'model records enumerations and refers to the enumeration type in method parameters',
        Effect.fnUntraced(function* () {
            const { model } = yield* PressDeclarations;
            const document = yield* Effect.fromOption(Record.get(model.classes, 'Document'));
            assert.deepStrictEqual(document.methods['close'], [['SaveOptions']]);
            assert.deepStrictEqual(model.enumerations, { Mode: ['SCREEN', 'PRINT'], SaveOptions: ['YES', 'NO'] });
        }),
    );

    methods.effect.each([
        { code: "require('press').app.activeDocument.close(1);", expected: [] },
        { code: "const held = require('press').app.activeDocument;\nheld.margin;", expected: [{ code: 2339, line: Option.some(2), declared: Option.some('Document') }] },
        { code: "require('press').settings.margin;", expected: [{ code: 2339, line: Option.some(1), declared: Option.some('Settings') }] },
        { code: "require('press').app.margin;", expected: [{ code: 2339, line: Option.some(1), declared: Option.none() }] },
        { code: 'const x = ;', expected: [{ code: 1109, line: Option.some(1), declared: Option.none() }] },
    ])(
        'check maps compiler diagnostics relative to the script after a three-line preamble: $code',
        Effect.fnUntraced(function* ({ code, expected }) {
            const { check } = yield* PressDeclarations;
            const diagnostics = yield* check(code);
            assert.deepStrictEqual(diagnostics.map(Struct.pick(['code', 'line', 'declared'])), expected);
        }),
    );
});
