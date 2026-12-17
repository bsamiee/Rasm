import process from 'node:process';
import { isSea } from 'node:sea';
import { readDocuments } from '@rasm/aftereffects/scripting/declarations';
import { readReference } from '@rasm/aftereffects/scripting/reference.node' with { type: 'macro' };
import { readDeclarations } from '@rasm/extendscript/declarations';
import { readInstalledOmv } from '@rasm/illustrator/scripting/declarations.node';
import { InDesignDeclarations } from '@rasm/indesign/scripting/declarations.node';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Cli } from '@rasm/mcp/cli.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Resource } from '@rasm/mcp/resource';
import { Server } from '@rasm/mcp/server';
import { MediaEncoderDeclarations } from '@rasm/mediaencoder/scripting/declarations';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { PhotoshopDeclarations } from '@rasm/photoshop/scripting/declarations.node';
import { PremiereDeclarations } from '@rasm/premierepro/scripting/declarations';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Cause, Context, Duration, Effect, Exit, FileSystem, Function, Match, Option, Path, Record, Result, Schema, Scope, Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UXP_TYPES = ['@adobe/cc-ext-uxp-types/uxp'] as const;
const CHECKED = {
    photoshop: { product: UxpManifest.hosts.PS.product, ...PhotoshopDeclarations, types: UXP_TYPES, preamble: "declare function require(id: 'photoshop'): typeof import('photoshop');\ndeclare function require(id: 'uxp'): typeof import('uxp');\ndeclare function resolve(specifier: string): unknown;" },
    premierepro: {
        product: UxpManifest.hosts.premierepro.product,
        ...PremiereDeclarations,
        types: UXP_TYPES,
        preamble: "declare function require(id: 'premierepro'): import('@adobe/premierepro').premierepro;\ndeclare function require(id: 'uxp'): typeof import('uxp');\ndeclare function resolve(specifier: string): unknown;",
    },
    indesign: { product: UxpManifest.hosts.ID.product, ...InDesignDeclarations, types: [...UXP_TYPES, ...InDesignDeclarations.types], preamble: "declare function require(id: 'indesign'): typeof import('indesign');\ndeclare function require(id: 'uxp'): typeof import('uxp');" },
} as const;
const AFTEREFFECTS = await readReference();
const PRODUCTS = Record.fromIterableWith(Record.toEntries(CHECKED), ([host, { product }]) => [product, host] as const);

// --- [MODELS] --------------------------------------------------------------------------

const Host = Schema.Literals([...Record.keys(CHECKED), 'illustrator', 'aftereffects', 'mediaencoder']);

// --- [SERVICES] ------------------------------------------------------------------------

class Declarations extends Context.Service<Declarations>()('@rasm/atelier/declarations', {
    make: Effect.gen(function* () {
        const [{ entries }, server, { cache }, fs, path, scope] = yield* Effect.all([ApplicationCatalog, Server, Cli, FileSystem.FileSystem, Path.Path, Effect.scope]);
        const opened = yield* Effect.gen(function* () {
            const sea = isSea();
            const root = sea ? yield* fs.makeTempDirectoryScoped({ prefix: 'atelier-declarations-' }) : import.meta.dirname;
            const sources = [
                { name: 'node_modules', from: path.join(import.meta.dirname, 'node_modules') },
                { name: 'typescript', from: path.join(import.meta.dirname, 'typescript') },
            ] as const;
            const copyTree = (from: string, to: string): ReturnType<typeof fs.makeDirectory> =>
                fs.makeDirectory(to, { recursive: true }).pipe(
                    Effect.andThen(fs.readDirectoryEntries(from)),
                    Effect.flatMap(
                        Effect.forEach(
                            ({ name, type }) => {
                                const source = path.join(from, name);
                                const target = path.join(to, name);
                                return Match.value(type).pipe(
                                    Match.when('Directory', () => copyTree(source, target)),
                                    Match.whenOr('File', 'SymbolicLink', () => fs.readFile(source).pipe(Effect.flatMap((bytes) => fs.writeFile(target, bytes)))),
                                    Match.orElse(() => Effect.void),
                                );
                            },
                            { concurrency: 16, discard: true },
                        ),
                    ),
                );
            yield* sea ? Effect.forEach(sources, ({ name, from }) => copyTree(from, path.join(root, name)), { concurrency: 'unbounded', discard: true }) : Effect.void;
            return yield* TypeScriptDeclarations.open(path.join(root, 'node_modules'), Option.liftPredicate({ executable: path.join(path.dirname(process.execPath), 'tsc'), library: path.join(root, 'typescript') }, isSea));
        }).pipe(Scope.provide(scope), cacheSuccess);
        const compiled = yield* Effect.all(Record.map(CHECKED, (row) => cacheSuccess(opened.pipe(Effect.flatMap((reader) => reader.load(Struct.omit(row, ['product'])))))));
        const illustrator = yield* cacheSuccess(readInstalledOmv.pipe(Effect.flatMap((text) => readDeclarations(text, cache('ExtendScript', 'declarations')))));
        const mediaencoder = yield* cacheSuccess(
            Effect.gen(function* () {
                const { url } = yield* Effect.fromOption(
                    Array.findFirst(yield* entries, (row) => row.product === UxpManifest.hosts.ame.product),
                    () => new Cause.NoSuchElementError(`No installed application with product code ${UxpManifest.hosts.ame.product}`),
                );
                return yield* MediaEncoderDeclarations.read(url);
            }),
        );
        const aftereffects = yield* Effect.cached(readDocuments(AFTEREFFECTS));
        const resolved: Record.ReadonlyRecord<typeof Host.Type, Effect.Effect<Effect.Success<ReturnType<typeof readDeclarations>>, Effect.Error<typeof readInstalledOmv | ReturnType<typeof readDeclarations | typeof MediaEncoderDeclarations.read | typeof readDocuments>> | Cause.NoSuchElementError>> = {
            ...Record.map(compiled, Effect.flatMap(Struct.get('catalog'))),
            illustrator,
            mediaencoder,
            aftereffects,
        };
        return {
            index: (host: typeof Host.Type) => Effect.map(resolved[host], Struct.get('index')),
            definition: (host: typeof Host.Type, name: string) => Effect.flatMap(resolved[host], (catalog) => catalog.definition(name)),
            check: (row: Effect.Success<typeof entries>[number], program: string, line: (at: number) => Option.Option<number>) =>
                Option.match(Record.get(PRODUCTS, row.product), {
                    onNone: () => Effect.void,
                    onSome: Effect.fnUntraced(function* (host) {
                        const [diagnostics, { index }, { add }] = yield* Effect.all([Effect.flatMap(compiled[host], (loaded) => loaded.check(program)), resolved[host], ToolCall]);
                        const named = Array.intersection(Array.dedupe(Array.filterMap(diagnostics, ({ declared }) => Result.fromOption(declared, Function.constVoid))), [...index.classes, ...index.enumerations]);
                        const linked = [...Array.map(named, (name) => ({ uri: server.uri(`object-model/${host}/${name}`), name: `${host} ${name}` })), { uri: server.uri(`object-model/${host}`), name: `${host} object model` }];
                        const refusal = new Cause.IllegalArgumentError(
                            [`${row.name} declarations refused the body before it ran:`, ...Array.map(diagnostics, (diagnostic) => `${diagnostic.line.pipe(Option.flatMap(line), Option.match({ onNone: () => '', onSome: (at) => `line ${at}: ` }))}${diagnostic.text}`)].join('\n'),
                        );
                        yield* Array.isReadonlyArrayNonEmpty(diagnostics) ? Effect.forEach(linked, (link) => add(McpSchema.ResourceLink.make({ ...link, mimeType: 'application/json' })), { discard: true }).pipe(Effect.andThen(refusal)) : Effect.void;
                    }),
                }),
        } as const;
    }),
}) {
    static readonly instruction = `Read a host object model before scripting it: atelier://object-model/{host} lists its classes and enumerations, atelier://object-model/{host}/{name} holds one with its members, for host ${Host.literals.join(', ')}.`;
    static readonly checked = Record.keys(CHECKED);
    static readonly resources = Effect.gen(function* () {
        const { index, definition } = yield* Declarations;
        yield* Resource.register`object-model/${McpSchema.param('host', Host)}`({
            name: 'object-model',
            description: 'Class and enumeration names of one host. illustrator states its ExtendScript model, mediaencoder internal classes too',
            schema: Declaration,
            changes: Stream.empty,
            completion: { host: () => Effect.succeed([...Host.literals]) },
            content: (_, host) => index(host),
        });
        yield* Resource.register`object-model/${McpSchema.param('host', Host)}/${McpSchema.param('name', Schema.String)}`({
            name: 'object-model-declaration',
            description: 'Class with fields and methods, or enumeration with members, name in any case',
            schema: Declaration,
            changes: Stream.empty,
            completion: { host: () => Effect.succeed([...Host.literals]), name: (_, { host }) => Option.fromUndefinedOr(host).pipe(Option.map(index), Effect.transposeOption, Effect.map(Option.match({ onNone: Array.empty, onSome: ({ classes, enumerations }) => [...classes, ...enumerations] }))) },
            content: (_, host, name) => definition(host, name),
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const cacheSuccess = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Effect.context<R>(), (services) => Effect.cachedWithTTL(Effect.provideContext(effect, services), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declarations };
