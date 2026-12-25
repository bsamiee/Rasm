import { AfterEffectsDeclarations } from '@rasm/aftereffects/declarations.node';
import type { CompiledScript } from '@rasm/extendscript/compiled-script';
import { ExtendScriptDeclarations } from '@rasm/extendscript/declarations';
import { IllustratorDeclarations } from '@rasm/illustrator/declarations.node';
import { InDesignDeclarations } from '@rasm/indesign/declarations.node';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Resource } from '@rasm/mcp/resource';
import { Server } from '@rasm/mcp/server';
import { MediaEncoderDeclarations } from '@rasm/mediaencoder/declarations.node';
import { Declaration } from '@rasm/object-model/declaration';
import type { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { PhotoshopDeclarations } from '@rasm/photoshop/declarations.node';
import { PremiereProDeclarations } from '@rasm/premierepro/declarations.node';
import { uxpDeclarations } from '@rasm/uxp/declarations.node';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Cause, Context, Duration, Effect, Exit, Option, Record, Schema, Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';

// --- [VALUES] --------------------------------------------------------------------------

const CHECKED = {
    photoshop: { product: UxpManifest.hosts.PS.product, declared: { module: 'photoshop', root: PhotoshopDeclarations.root } },
    premierepro: { product: UxpManifest.hosts.premierepro.product, declared: { module: 'premierepro', root: PremiereProDeclarations.root, type: "import('@adobe/premierepro').premierepro" } },
    indesign: { product: UxpManifest.hosts.ID.product, declared: { module: 'indesign', linked: false, ...Struct.omit(InDesignDeclarations, ['lib']) } },
} as const;
const PRODUCTS = Record.fromIterableWith(Record.toEntries(CHECKED), ([host, { product }]) => [product, host] as const);

// --- [TYPES] ---------------------------------------------------------------------------

const Host = Schema.Literals([...Record.keys(CHECKED), 'illustrator', 'aftereffects', 'mediaencoder']);

class Declarations extends Context.Service<Declarations>()('@rasm/atelier/declarations', {
    make: Effect.gen(function* () {
        const [{ entries }, server, { load }] = yield* Effect.all([ApplicationCatalog, Server, TypeScriptDeclarations]);
        const compiled = yield* Effect.all(Record.map(CHECKED, ({ declared }) => cacheSuccess(uxpDeclarations(declared))));
        const illustrator = yield* load(ExtendScriptDeclarations.core).pipe(Effect.flatMap(IllustratorDeclarations.read), cacheSuccess);
        const mediaencoder = yield* cacheSuccess(
            Effect.gen(function* () {
                const { url } = yield* Effect.fromOption(
                    Array.findFirst(yield* entries, (row) => row.product === UxpManifest.hosts.ame.product),
                    () => new Cause.NoSuchElementError(`No installed application with product code ${UxpManifest.hosts.ame.product}`),
                );
                return yield* MediaEncoderDeclarations.read(url);
            }),
        );
        const aftereffects = yield* Effect.cached(AfterEffectsDeclarations);
        const resolved: Record.ReadonlyRecord<typeof Host.Type, Effect.Effect<DeclarationCatalog, Effect.Error<ReturnType<typeof IllustratorDeclarations.read | typeof MediaEncoderDeclarations.read> | typeof AfterEffectsDeclarations> | Cause.NoSuchElementError>> = {
            ...compiled,
            illustrator,
            mediaencoder,
            aftereffects,
        };
        return {
            index: (host: typeof Host.Type) => Effect.map(resolved[host], Struct.get('index')),
            declaration: (host: typeof Host.Type, name: string) => Effect.flatMap(resolved[host], (catalog) => catalog.declaration(name)),
            check: (row: Effect.Success<typeof entries>[number], program: CompiledScript['program']) =>
                Option.match(Record.get(PRODUCTS, row.product), {
                    onNone: () => Effect.void,
                    onSome: Effect.fnUntraced(function* (host) {
                        const [diagnostics, { index }, { add }] = yield* Effect.all([Effect.flatMap(compiled[host], (loaded) => loaded.check(program.text)), resolved[host], ToolCall]);
                        const named = Array.intersection(Array.dedupe(Array.getSomes(Array.map(diagnostics, ({ declared }) => declared))), [...index.classes, ...index.enumerations]);
                        const linked = [...Array.map(named, (name) => ({ uri: server.uri(`object-model/${host}/${name}`), name: `${host} ${name}` })), { uri: server.uri(`object-model/${host}`), name: `${host} object model` }];
                        const refusal = new Cause.IllegalArgumentError(
                            [`${row.name} declarations refused the body before it ran:`, ...Array.map(diagnostics, (diagnostic) => `${diagnostic.line.pipe(Option.flatMap(program.line), Option.match({ onNone: () => '', onSome: (at) => `line ${at}: ` }))}${diagnostic.text}`)].join('\n'),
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
        const { index, declaration } = yield* Declarations;
        const completeHost = () => Effect.succeed([...Host.literals]);
        yield* Resource.register`object-model/${McpSchema.param('host', Host)}`({
            name: 'object-model',
            description: 'Class and enumeration names of one host. illustrator states its ExtendScript model, mediaencoder internal classes too',
            schema: Declaration,
            changes: Stream.empty,
            completion: { host: completeHost },
            content: (_, host) => index(host),
        });
        yield* Resource.register`object-model/${McpSchema.param('host', Host)}/${McpSchema.param('name', Schema.String)}`({
            name: 'object-model-declaration',
            description: 'Class with fields and methods, or enumeration with members, name in any case',
            schema: Declaration,
            changes: Stream.empty,
            completion: { host: completeHost, name: (_, { host }) => Option.fromUndefinedOr(host).pipe(Option.map(index), Effect.transposeOption, Effect.map(Option.match({ onNone: Array.empty, onSome: ({ classes, enumerations }) => [...classes, ...enumerations] }))) },
            content: (_, host, name) => declaration(host, name),
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const cacheSuccess = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Effect.context<R>(), (services) => Effect.cachedWithTTL(Effect.provideContext(effect, services), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declarations };
