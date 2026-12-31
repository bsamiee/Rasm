import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { readJsonFile } from '@nx/devkit';
import { isRelativePath } from '@nx/devkit/internal';
import { Array, Cause, Effect, Predicate, type Record, Result, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const jsPlugins = Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey);
const Options = Schema.Struct({ ...Struct.Record(['denyWarnings', 'typeAware', 'typeCheck'], Schema.optionalKey(Schema.Boolean)), maxWarnings: Schema.optionalKey(Schema.Finite) });
const Linter = Schema.Struct({ ...Options.fields, specifiers: Schema.Array(Schema.String) });
const replies = { oxlint: Linter, stylelint: Linter, bench: Schema.Struct({ modes: Schema.Array(Schema.NonEmptyString) }) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBench = Schema.decodeUnknownEffect(replies.bench);
const decodeOxlint = Schema.decodeUnknownEffect(Schema.Struct({ jsPlugins, overrides: Schema.Struct({ jsPlugins }).pipe(Schema.Array, Schema.optionalKey), options: Schema.optionalKey(Options), extends: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey) }));
const decodeStylelint = Schema.decodeUnknownEffect(Schema.Struct({ extends: Schema.optionalKey(Schema.Unknown), plugins: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey) }));

const load = (file: string) =>
    Effect.tryPromise({ try: (): Promise<Record.ReadonlyRecord<string, unknown>> => (/\.jsonc?$/v.test(file) ? Promise.resolve({ default: readJsonFile<object>(file) }) : import(pathToFileURL(file).href)), catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : `${file} does not load`) });

const oxlint = (file: string, config: unknown, visited: ReadonlySet<string> = new Set([file])): Effect.Effect<(typeof replies.oxlint)['Type'] & { readonly loaded: readonly string[] }, Schema.SchemaError | Cause.UnknownError> =>
    Effect.gen(function* () {
        const { extends: parents = [], overrides = [], options, ...own } = yield* decodeOxlint(config);

        const bases = yield* Effect.forEach(parents, (parent) => {
            const path = Predicate.isString(parent) ? resolve(dirname(file), parent) : file;
            return Predicate.isString(parent) ? Effect.flatMap(visited.has(path) ? Effect.succeed({ default: {} }) : load(path), ({ default: base }) => oxlint(path, base, visited.union(new Set([path])))) : oxlint(file, parent, visited);
        });

        const [local, specifiers] = Array.partition(
            [own, ...overrides].flatMap(({ jsPlugins: plugins }) => plugins ?? []).map((plugin) => (Predicate.isString(plugin) ? plugin : plugin.specifier)),
            (specifier) => (isRelativePath(specifier) ? Result.succeed(resolve(dirname(file), specifier)) : Result.fail(specifier)),
        );

        return { ...Array.reduce([...bases, ...Array.fromNullishOr(options)], {}, (merged, base): typeof Options.Type => ({ ...merged, ...base })), specifiers: [...specifiers, ...bases.flatMap(Struct.get('specifiers'))], loaded: [file, ...local, ...bases.flatMap(Struct.get('loaded'))] };
    });

const readers = {
    oxlint: (module, entry) => oxlint(entry, module['default']),
    stylelint: (module) => Effect.map(decodeStylelint(module['default']), ({ extends: parents, plugins = [] }) => ({ specifiers: [...Array.ensure(parents), ...plugins].filter(Predicate.isString) })),
    bench: (module, entry) => Effect.mapError(decodeBench(module), (cause) => new Cause.UnknownError(cause, `${entry} exports no benchmark harness modes`)),
} satisfies { readonly [K in keyof typeof replies]: (module: Record.ReadonlyRecord<string, unknown>, entry: string) => Effect.Effect<(typeof replies)[K]['Type'], Schema.SchemaError | Cause.UnknownError> };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveConfig = Object.assign(({ entry, kind }: { readonly entry: string; readonly kind: keyof typeof readers }) => Effect.flatMap(load(entry), (module): Effect.Effect<object, Schema.SchemaError | Cause.UnknownError> => readers[kind](module, entry)), { replies });

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveConfig };
