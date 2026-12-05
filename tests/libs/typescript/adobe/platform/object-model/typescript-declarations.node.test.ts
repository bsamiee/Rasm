import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations';
import { Array, Effect, FileSystem, Option, Path, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRESS = `export declare enum SaveOptions { YES = 1, NO = 2 }
export declare class Document {
    readonly name: string;
    close(saving: SaveOptions): void;
}
export declare const app: { readonly activeDocument: Document };
`;

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer)('TypeScriptDeclarations', (methods) => {
    methods.effect(
        'refuses a member its declarations lack and names the class declaring the object read',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const modules = yield* fs.makeTempDirectoryScoped();
            yield* fs.makeDirectory(path.join(modules, 'press'));
            yield* fs.writeFileString(path.join(modules, 'press', 'package.json'), yield* Schema.encodeEffect(Json)({ name: 'press', types: 'index.d.ts' }));
            yield* fs.writeFileString(path.join(modules, 'press', 'index.d.ts'), PRESS);
            const declarations = yield* TypeScriptDeclarations.open(modules);
            const { check, catalog } = yield* declarations.load({ root: 'press', lib: ['es2024'], preamble: "declare function require(id: 'press'): typeof import('press');" });
            const [refused, accepted, { index }] = yield* Effect.all([check("const held = require('press').app.activeDocument;\nheld.margin;"), check("require('press').app.activeDocument.close(1);"), catalog]);
            assert.deepStrictEqual([Array.map(refused, Struct.pick(['code', 'line', 'declared'])), accepted, index.classes, index.enumerations], [[{ code: 2339, line: Option.some(2), declared: Option.some('Document') }], [], ['Document'], ['SaveOptions']]);
        }, Effect.scoped),
    );
});
