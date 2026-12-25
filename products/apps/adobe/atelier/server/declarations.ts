import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { AdobeProduct } from '@rasm/adobe-installation/product';
import type { CompiledScript } from '@rasm/extendscript/compiled-script';
import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Declaration } from '@rasm/object-model/declaration';
import { Array, Cause, Context, Duration, Effect, Exit, Layer, Option, Record, Schema, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const DECLARED = Record.values(products).filter((product) => 'declarations' in product);

// --- [TYPES] ---------------------------------------------------------------------------

const Host = Schema.Literals(Array.map(DECLARED, Struct.get('host')));

class Declarations extends Context.Service<Declarations>()('@rasm/atelier/declarations', {
    make: Effect.gen(function* () {
        const [{ installed }, { identify }, server] = yield* Effect.all([AutomationClient, AdobeInstallation, Server]);
        const catalogs = yield* Effect.forEach(DECLARED, ({ code, host, declarations }) =>
            Effect.gen(function* () {
                const { installations } = yield* installed.get;
                const application = Array.findFirst(yield* identify(installations), ({ product }) => product === code);
                return yield* declarations(Option.getOrUndefined(application));
            }).pipe(
                cacheSuccess,
                Effect.map((catalog) => [host, catalog] as const),
            ),
        ).pipe(Effect.map(Record.fromEntries));
        const catalogOf = (host: string) => Effect.flatten(Effect.fromOption(Record.get(catalogs, host)));
        return {
            index: (host: string) => Effect.map(catalogOf(host), Struct.get('index')),
            declaration: (host: string, name: string) => Effect.flatMap(catalogOf(host), (catalog) => catalog.declaration(name)),
            check: (application: typeof ApplicationCatalog.Application.Type, program: CompiledScript['program']) =>
                Option.match(
                    Record.get(products, application.product).pipe(
                        Option.map(Struct.get('host')),
                        Option.filter((host) => Declarations.typeCheckedHosts.includes(host)),
                    ),
                    {
                        onNone: () => Effect.void,
                        onSome: Effect.fnUntraced(function* (host) {
                            const catalog: Effect.Success<ReturnType<NonNullable<AdobeProduct['declarations']>>> = yield* catalogOf(host);
                            const { addContent } = yield* ToolCall;
                            const { errors, deprecated } = catalog.check === undefined ? { errors: [], deprecated: [] } : yield* catalog.check(program.text);
                            const describe = ({ line, text }: (typeof errors)[number]) => `${line.pipe(Option.flatMap(program.line), Option.match({ onNone: () => '', onSome: (bodyLine) => `line ${bodyLine}: ` }))}${text}`;
                            const refuse = Effect.gen(function* () {
                                const { classes, enumerations } = catalog.index;
                                const typeNames = Array.intersection(Array.dedupe(Array.getSomes(Array.map(errors, ({ typeName }) => typeName))), [...classes, ...enumerations]);
                                const resourceLinks = [...Array.map(typeNames, (name) => ({ uri: server.uri(`object-model/${host}/${name}`), name: `${host} ${name}` })), { uri: server.uri(`object-model/${host}`), name: `${host} object model` }];
                                yield* Effect.forEach(resourceLinks, (link) => addContent(McpSchema.ResourceLink.make({ ...link, mimeType: 'application/json' })), { discard: true });
                                return yield* new Cause.IllegalArgumentError([`${application.name} declarations refused the body before it ran:`, ...Array.map(errors, describe)].join('\n'));
                            });
                            yield* Array.isReadonlyArrayNonEmpty(errors) ? refuse : Effect.forEach(deprecated, (each) => addContent(McpSchema.TextContent.make({ text: describe(each) })), { discard: true });
                        }),
                    },
                ),
        } as const;
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly instruction = `Read a host object model before scripting it: atelier://object-model/{host} lists its classes and enumerations, atelier://object-model/{host}/{name} holds one with its members, for host ${Host.literals.join(', ')}.`;
    static readonly typeCheckedHosts: readonly string[] = ['photoshop', 'premierepro', 'indesign'];
    static readonly resources = Declarations.useSync(({ index, declaration }) => {
        const completeHost = () => Effect.succeed([...Host.literals]);
        const indexResource = Server.resource`object-model/${McpSchema.param('host', Host)}`({
            name: 'object-model',
            description: 'Class and enumeration names of one host. illustrator states its ExtendScript model, mediaencoder internal classes too',
            schema: Declaration,
            completion: { host: completeHost },
            content: (_, host) => index(host),
        });
        const declarationResource = Server.resource`object-model/${McpSchema.param('host', Host)}/${McpSchema.param('name', Schema.String)}`({
            name: 'object-model-declaration',
            description: 'Class with fields and methods, or enumeration with members, name in any case',
            schema: Declaration,
            completion: { host: completeHost, name: (_, { host }) => Option.fromUndefinedOr(host).pipe(Option.map(index), Effect.transposeOption, Effect.map(Option.match({ onNone: Array.empty, onSome: ({ classes, enumerations }) => [...classes, ...enumerations] }))) },
            content: (_, host, name) => declaration(host, name),
        });
        return Layer.merge(indexResource, declarationResource);
    }).pipe(Layer.unwrap);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const cacheSuccess = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Effect.context<R>(), (services) => Effect.cachedWithTTL(Effect.provideContext(effect, services), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declarations };
