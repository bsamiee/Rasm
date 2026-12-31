import { Declaration } from '@rasm/object-model/declaration';
import { Codegen, Effect, FileSystem, Path, Record, Schema, String } from 'effect';
import { readAfterEffectsDeclarations } from '#/declarations.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const writeClasses = Effect.fnUntraced(function* ({ pages }: { readonly pages: string }) {
    const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const root = path.join(pages, 'after-effects-api');
    const texts = yield* Effect.forEach((yield* files.readDirectory(root)).filter(String.endsWith('.md')).toSorted(), (page) => files.readFileString(path.join(root, page)), { concurrency: 'unbounded' });
    const catalog = yield* readAfterEffectsDeclarations(texts);
    const text = yield* encodeClasses(Record.collect(catalog.read().classes, (_, read) => read()));
    return { 'classes.js': `const classes = ${Codegen.literal(text)};\n\nexport { classes };\n`, 'classes.d.ts': 'declare const classes: string;\n\nexport { classes };\n' };
});

const encodeClasses = Schema.encodeEffect(Schema.fromJsonString(Schema.Array(Declaration.cases.Class)));

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { pages: { package: 'aftereffects-reference', inputs: ['aftereffectsReference'], system: 'x86_64-linux' } }, make: writeClasses } };
