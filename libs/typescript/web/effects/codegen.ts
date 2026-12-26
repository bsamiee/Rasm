import { basename, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Codegen, Effect, FileSystem, Match, Predicate, Record, Schema } from 'effect';
import install from 'unplugin-typegpu/node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

const print = (value: unknown, key = ''): string =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text) => `${Codegen.literal(text)} as ${['vertex', 'fragment'].includes(key) ? 'string' : 'const'}`),
        Match.when(Array.isArray, (items) => `[${items.map((item) => print(item)).join(', ')}] as const`),
        Match.when(Predicate.isObject, (fields) => `{ ${Record.collect(Record.filter({ ...fields }, Predicate.not(Predicate.isFunction)), (name, field) => `${name}: ${print(field, name)}`).join(', ')} }`),
        Match.orElse(encodeJson),
    );

const programs = Effect.fnUntraced(function* ({ shaders }: { readonly shaders: string }) {
    yield* Effect.acquireRelease(Effect.sync(install), (hooks) => Effect.sync(() => hooks.deregister()));
    const files = yield* FileSystem.FileSystem.use((fs) => fs.readDirectory(shaders));
    const printed = yield* Effect.forEach(files, (file) =>
        Effect.promise((): Promise<Readonly<Record<string, object>>> => import(pathToFileURL(join(shaders, file)).href)).pipe(
            Effect.map((module) => [`${basename(file, '.gpu.ts')}.ts`, Record.collect(Record.filter(module, Predicate.hasProperty('params')), (name, program) => `export const ${name} = ${print(program)};\n`).join('')] as const),
        ),
    );
    return Record.fromEntries(printed.filter(([, source]) => source.length > 0));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { generated: { sources: { shaders: { file: 'shaders' } }, make: programs } };
