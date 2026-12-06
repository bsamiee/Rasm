import { dirname, join } from 'node:path';
import process from 'node:process';
import { isSea } from 'node:sea';
import { readDocuments } from '@rasm/aftereffects/scripting/declarations.node';
import { readReference } from '@rasm/aftereffects/scripting/reference.node' with { type: 'macro' };
import { readDeclarations } from '@rasm/extendscript/declarations';
import { readInstalledOmv } from '@rasm/illustrator/scripting/declarations.node';
import { source as indesign } from '@rasm/indesign/scripting/declarations.node';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { Cli } from '@rasm/mcp/cli';
import { Resource } from '@rasm/mcp/resource';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { readInstalledManifest } from '@rasm/mediaencoder/scripting/declarations.node';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations';
import { source as photoshop } from '@rasm/photoshop/scripting/declarations.node';
import { source as premierepro } from '@rasm/premierepro/scripting/declarations.node';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Cause, Context, Duration, Effect, Exit, Layer, Option, Record, Schema, Scope, Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];
type Catalog = Effect.Success<ReturnType<typeof readDeclarations>>;
type CatalogError = Effect.Error<typeof readInstalledOmv> | Effect.Error<ReturnType<typeof readDeclarations>> | Effect.Error<ReturnType<typeof readInstalledManifest>> | Effect.Error<ReturnType<typeof readDocuments>> | Cause.NoSuchElementError;
interface DeclarationsShape {
    readonly index: (host: typeof Host.Type) => Effect.Effect<Catalog['index'], CatalogError>;
    readonly definition: (host: typeof Host.Type, name: string) => Effect.Effect<Effect.Success<ReturnType<Catalog['definition']>>, CatalogError | Effect.Error<ReturnType<Catalog['definition']>>>;
    readonly check: (row: Listed, program: string, line: (at: number) => Option.Option<number>) => Effect.Effect<void, CatalogError | Cause.IllegalArgumentError, Effect.Services<typeof ToolCall>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const UXP_TYPES = ['@adobe/cc-ext-uxp-types/uxp'] as const;
const CHECKED = {
    photoshop: { product: UxpManifest.hosts.PS.product, ...photoshop, types: UXP_TYPES, preamble: "declare function require(id: 'photoshop'): typeof import('photoshop');\ndeclare function resolve(specifier: string): unknown;" },
    premierepro: { product: UxpManifest.hosts.premierepro.product, ...premierepro, types: UXP_TYPES, preamble: "declare function require(id: 'premierepro'): import('@adobe/premierepro').premierepro;\ndeclare function resolve(specifier: string): unknown;" },
    indesign: { product: UxpManifest.hosts.ID.product, ...indesign, types: [...UXP_TYPES, ...indesign.types], preamble: "declare function require(id: 'indesign'): typeof import('indesign');" },
} as const;
const AFTEREFFECTS = await readReference();
const PRODUCTS = Record.fromIterableWith(Record.toEntries(CHECKED), ([host, { product }]) => [product, host] as const);

// --- [MODELS] --------------------------------------------------------------------------

const Host = Schema.Literals([...Record.keys(CHECKED), 'illustrator', 'aftereffects', 'mediaencoder']);

// --- [SERVICES] ------------------------------------------------------------------------

class Declarations extends Context.Service<Declarations, DeclarationsShape>()('@rasm/atelier/declarations', {
    make: Effect.gen(function* () {
        const [{ entries: rows }, server, { cache }, scope] = yield* Effect.all([ApplicationCatalog, Server, Cli, Effect.scope]);
        const opened = yield* TypeScriptDeclarations.open(join(import.meta.dirname, 'node_modules'), Option.liftPredicate({ executable: join(dirname(process.execPath), 'tsc'), library: join(import.meta.dirname, 'typescript') }, isSea)).pipe(Scope.provide(scope), cacheSuccess);
        const compiled = yield* Effect.all(Record.map(CHECKED, (row) => cacheSuccess(opened.pipe(Effect.flatMap((reader) => reader.load(Struct.omit(row, ['product'])))))));
        const illustrator = yield* cacheSuccess(readInstalledOmv.pipe(Effect.flatMap((text) => readDeclarations(text, cache('ExtendScript', 'declarations')))));
        const mediaencoder = yield* cacheSuccess(
            Effect.gen(function* () {
                const { url } = yield* Effect.fromOption(
                    Array.findFirst(yield* rows, (row) => row.product === UxpManifest.hosts.ame.product),
                    () => new Cause.NoSuchElementError(`No installed application with product code ${UxpManifest.hosts.ame.product}`),
                );
                return yield* readInstalledManifest(url);
            }),
        );
        const aftereffects = yield* Effect.cached(readDocuments(AFTEREFFECTS));
        const catalogs = { illustrator, mediaencoder, aftereffects };
        const resolved: Record.ReadonlyRecord<typeof Host.Type, Effect.Effect<Effect.Success<typeof catalogs.illustrator>, Effect.Error<(typeof catalogs)[keyof typeof catalogs]>>> = { ...Record.map(compiled, Effect.flatMap(Struct.get('catalog'))), ...catalogs };
        const check = Effect.fnUntraced(function* (row: Listed, program: string, line: (at: number) => Option.Option<number>) {
            const host = Option.getOrUndefined(Record.get(PRODUCTS, row.product));
            if (host === undefined) {
                return;
            }
            const diagnostics = yield* Effect.flatMap(compiled[host], (loaded) => loaded.check(program));
            if (!Array.isReadonlyArrayNonEmpty(diagnostics)) {
                return;
            }
            const [{ index }, { add }] = yield* Effect.all([resolved[host], ToolCall]);
            const named = Array.intersection(Array.dedupe(Array.getSomes(Array.map(diagnostics, Struct.get('declared')))), [...index.classes, ...index.enumerations]);
            const linked = [...Array.map(named, (name) => ({ uri: server.uri(`object-model/${host}/${name}`), name: `${host} ${name}` })), { uri: server.uri(`object-model/${host}`), name: `${host} object model` }];
            yield* Effect.forEach(linked, (link) => add(McpSchema.ResourceLink.make({ ...link, mimeType: 'application/json' })), { discard: true });
            return yield* new Cause.IllegalArgumentError(
                [
                    `${row.name} declarations refused the body before it ran:`,
                    ...Array.map(diagnostics, (diagnostic) => diagnostic.line.pipe(Option.flatMap(line), Option.match({ onNone: () => diagnostic.text, onSome: (at) => `line ${at}: ${diagnostic.text}` }))),
                    `read: ${Array.map(linked, Struct.get('uri')).join(', ')}`,
                ].join('\n'),
            );
        });
        return { index: (host: typeof Host.Type) => Effect.map(resolved[host], Struct.get('index')), definition: (host: typeof Host.Type, name: string) => Effect.flatMap(resolved[host], (catalog) => catalog.definition(name)), check };
    }),
}) {
    static readonly layer = Layer.effect(Declarations, Declarations.make);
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
            completion: {
                host: () => Effect.succeed([...Host.literals]),
                name: (_, { host }) => Option.fromUndefinedOr(host).pipe(Option.map(index), Effect.transposeOption, Effect.map(Option.match({ onNone: Array.empty, onSome: ({ classes, enumerations }) => [...classes, ...enumerations] }))),
            },
            content: (_, host, name) => definition(host, name),
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const cacheSuccess = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Effect.context<R>(), (services) => Effect.cachedWithTTL(Effect.provideContext(effect, services), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declarations };
