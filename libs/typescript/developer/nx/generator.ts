import { createRequire } from 'node:module';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { escapeGlob } from '@nx/devkit';
import { Array, Cause, Effect, Predicate, Record, Schema } from 'effect';
import type { Runtime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

const Maker = Schema.declare((held): held is (sources: Record.ReadonlyRecord<string, string>, stage: string) => Effect.Effect<string | Uint8Array | Record.ReadonlyRecord<string, string | Uint8Array> | void, Error, Runtime['Services']> => Predicate.isFunction(held));
const Source = Schema.Union([
    Schema.Struct({ package: Schema.NonEmptyString, inputs: Schema.NonEmptyArray(Schema.NonEmptyString), system: Schema.optionalKey(Schema.NonEmptyString) }),
    Schema.Struct({ file: Schema.NonEmptyString }),
    Schema.Struct({ project: Schema.NonEmptyString, target: Schema.NonEmptyString, output: Schema.optionalKey(Schema.NonEmptyString) }),
    Schema.Struct({ project: Schema.NonEmptyString }),
]);
const Producer = Schema.Union([Schema.Struct({ source: Source, commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) }), Schema.Struct({ sources: Schema.Record(Schema.String, Source).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))), make: Maker })]);
const Module = Schema.Struct({ module: Schema.NonEmptyString, options: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.optionalKey) });
const Description = Schema.Struct({ outputs: Schema.Array(Schema.String), sources: Schema.Array(Source), binaries: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPath = (output: string) => {
    const path = output.replaceAll(/\{(?:projectName|projectRoot|workspaceRoot)\}/gv, '');
    return path.length > 0 && escapeGlob(path) === path;
};
const decodeModule = Schema.decodeUnknownEffect(Schema.Struct({ default: Schema.Union([Schema.declare((held): held is (options: object) => unknown => Predicate.isFunction(held)), Schema.Record(Schema.String, Schema.Unknown)]) }));
const decodeProducers = Schema.decodeUnknownEffect(
    Schema.Record(Schema.String, Producer).check(
        Schema.makeFilter((producers) => !Record.isEmptyRecord(producers) || 'at least one output, as a generator of none would succeed at nothing'),
        Schema.makeFilter((producers) => Record.keys(producers).every(isPath) || `outputs that name one path each, in place of ${Record.keys(producers).filter(Predicate.not(isPath)).join(', ')}`),
    ),
    { onExcessProperty: 'error' },
);

const Generator = {
    file: 'codegen.ts',
    Module,
    Source,
    Description,
    resolve: (workspaceRoot: string, module: string) => createRequire(join(workspaceRoot, 'package.json')).resolve(module),
    load: Effect.fnUntraced(function* (workspaceRoot: string, generators: readonly (typeof Module.Type)[]) {
        const loaded = yield* Effect.forEach(generators, ({ module, options = {} }) =>
            Effect.tryPromise({ try: (): Promise<unknown> => import(pathToFileURL(Generator.resolve(workspaceRoot, module)).href), catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : `${module} does not load`) }).pipe(
                Effect.flatMap(decodeModule),
                Effect.flatMap(({ default: stated }) => decodeProducers(Predicate.isFunction(stated) ? stated(options) : stated)),
            ),
        );
        return Record.fromEntries(loaded.flatMap(Record.toEntries));
    }),
    sources: (producers: Record.ReadonlyRecord<string, typeof Producer.Type>) => Array.dedupe(Record.values(producers).flatMap((producer) => ('source' in producer ? [producer.source] : Record.values(producer.sources)))),
    template: (output: string) => (output.startsWith('{') ? output : `{projectRoot}/${output}`),
} as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const handle = ({ workspaceRoot, generators }: { readonly workspaceRoot: string; readonly generators: readonly (typeof Module.Type)[] }) =>
    Effect.map(Generator.load(workspaceRoot, generators), (producers): typeof Description.Type => ({
        outputs: Record.keys(producers),
        sources: Generator.sources(producers),
        binaries: Array.dedupe(Record.values(producers).flatMap((producer) => ('source' in producer ? producer.commands.map(([binary]) => binary) : []))),
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Generator, handle };
