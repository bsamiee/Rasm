import { createRequire } from 'node:module';
import { join } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Array, type Effect, Predicate, Record, Schema, SchemaGetter } from 'effect';
import type { Runtime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

const Maker = Schema.declare((held): held is (sources: Record.ReadonlyRecord<string, string>, stage: string) => Effect.Effect<string | Uint8Array | Record.ReadonlyRecord<string, string | Uint8Array> | void, Error, Runtime['Services']> => Predicate.isFunction(held));
const Source = Schema.TaggedUnion({ Package: { attribute: Schema.String, system: Schema.optionalKey(Schema.String) }, File: { path: Schema.String }, Task: { project: Schema.String, target: Schema.String, output: Schema.optionalKey(Schema.String) }, Project: { name: Schema.String } });
const Module = Schema.Struct({ module: Schema.NonEmptyString, options: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.optionalKey) });
const Output = Schema.TaggedUnion({ Tree: { source: Source, tools: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array) }, Made: { sources: Schema.Record(Schema.String, Source), make: Maker } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const form = <From extends Schema.Top, To extends Schema.Top>(from: From, to: To, decode: (held: From['Type']) => To['Type']) => from.pipe(Schema.decodeTo(Schema.toType(to), { decode: SchemaGetter.transform(decode), encode: SchemaGetter.forbiddenEncoding }));

const Notation = Schema.Union([
    form(Schema.TemplateLiteralParser(['.#packages.', Schema.NonEmptyString, '.', Schema.NonEmptyString]), Source, ([, system, , name]) => Source.cases.Package.make({ attribute: `packages.${system}.${name}`, system })),
    form(Schema.TemplateLiteralParser(['.#', Schema.NonEmptyString]), Source, ([, attribute]) => Source.cases.Package.make({ attribute })),
    form(Schema.TemplateLiteralParser(['./', Schema.NonEmptyString]), Source, ([, path]) => Source.cases.File.make({ path })),
    form(Schema.TemplateLiteralParser([Schema.NonEmptyString, ':', Schema.NonEmptyString, '/', Schema.NonEmptyString]), Source, ([project, , target, , output]) => Source.cases.Task.make({ project, target, output })),
    form(Schema.TemplateLiteralParser([Schema.NonEmptyString, ':', Schema.NonEmptyString]), Source, ([project, , target]) => Source.cases.Task.make({ project, target })),
    form(Schema.NonEmptyString, Source, (name) => Source.cases.Project.make({ name })),
]);
const Producer = Schema.Union([
    form(Notation, Output, (source) => Output.cases.Tree.make({ source, tools: [] })),
    form(Schema.TupleWithRest(Schema.Tuple([Notation]), [Schema.NonEmptyArray(Schema.String)]), Output, ([source, ...tools]) => Output.cases.Tree.make({ source, tools })),
    form(Maker, Output, (make) => Output.cases.Made.make({ sources: {}, make })),
    form(Schema.Tuple([Schema.Record(Schema.String, Notation), Maker]), Output, ([sources, make]) => Output.cases.Made.make({ sources, make })),
]);
const decodeModule = Schema.decodeUnknownSync(Schema.Struct({ default: Schema.Union([Schema.declare((held): held is (options: object) => unknown => Predicate.isFunction(held)), Schema.Record(Schema.String, Schema.Unknown)]) }));
const isPath = (output: string) => {
    const path = output.replaceAll(/\{(?:projectName|projectRoot|workspaceRoot)\}/gv, '');
    return path.length > 0 && escapeGlob(path) === path;
};
const decodeOutputs = Schema.decodeUnknownSync(
    Schema.Record(Schema.String, Producer).check(
        Schema.makeFilter((outputs) => !Record.isEmptyRecord(outputs) || 'at least one output, as a generator of none would succeed at nothing'),
        Schema.makeFilter((outputs) => Record.keys(outputs).every(isPath) || `outputs that name one path each, in place of ${Record.keys(outputs).filter(Predicate.not(isPath)).join(', ')}`),
    ),
);

const Generator = {
    file: 'codegen.ts',
    Module,
    Source,
    Output,
    load: (workspaceRoot: string, generators: readonly (typeof Module.Type)[]) => {
        const load = createRequire(join(workspaceRoot, 'package.json'));
        return Array.reduce(generators, Record.empty<string, typeof Output.Type>(), (held, { module, options = {} }) => {
            const { default: stated } = decodeModule(load(module));
            return { ...held, ...decodeOutputs(Predicate.isFunction(stated) ? stated(options) : stated) };
        });
    },
    sources: (outputs: Record.ReadonlyRecord<string, typeof Output.Type>) => Array.dedupe(Record.values(outputs).flatMap(Output.match({ Tree: ({ source }) => [source], Made: ({ sources }) => Record.values(sources) }))),
    template: (output: string) => (output.startsWith('{') ? output : `{projectRoot}/${output}`),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Generator };
