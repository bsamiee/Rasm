import type { AdobeProduct } from '@rasm/adobe-installation/product';
import type { CompiledScript } from '@rasm/extendscript/compiled-script';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { MediaEncoderProduct } from '@rasm/mediaencoder/product.node';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Declaration } from '@rasm/object-model/declaration';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Array, Cache, Cause, Context, Duration, Effect, Exit, Layer, Option, Record, Schema, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const HOSTS = Record.fromIterableBy(Record.values(products).filter((product) => 'declarations' in product), Struct.get('host'));

// --- [TYPES] ---------------------------------------------------------------------------

const Host = Schema.Literals(Record.keys(HOSTS));

class Declarations extends Context.Service<Declarations>()('@rasm/atelier/declarations', {
    make: Effect.gen(function* () {
        const server = yield* Server;
        const catalogs = yield* Cache.makeWith(
            Effect.fnUntraced(function* ({ host, href }: { readonly host: string; readonly href: string | undefined; readonly release: string | undefined }) {
                const { declarations } = yield* Effect.fromOption(Record.get(HOSTS, host));
                return yield* declarations(href === undefined ? undefined : { url: new URL(href) });
            }),
            { capacity: Record.size(HOSTS), timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
        );
        const catalogOf = (host: string, application?: typeof ApplicationCatalog.Application.Type) =>
            Cache.get(catalogs, { host, href: application?.url.href, release: application === undefined ? undefined : Option.getOrUndefined(Option.orElse(application.build, () => application.version)) });
        return {
            index: (host: string, application?: typeof ApplicationCatalog.Application.Type) => Effect.map(catalogOf(host, application), Struct.get('index')),
            declaration: (host: string, name: string, application?: typeof ApplicationCatalog.Application.Type) => Effect.flatMap(catalogOf(host, application), (catalog) => catalog.declaration(name)),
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
                            const { errors, deprecated } = yield* catalog.check?.(program.text) ?? ObjectModelError.unavailable(`${application.name} declaration checker`)();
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
    static readonly resources = Effect.gen(function* () {
        const [{ index, declaration }, { entries }] = yield* Effect.all([Declarations, ApplicationCatalog]);
        const applicationFor = (host: string) =>
            HOSTS[host]?.code === MediaEncoderProduct.code ? Effect.map(entries, (all) => all.find(({ product }) => product === MediaEncoderProduct.code)) : Effect.succeed(undefined);
        const indexFor = (host: string) => Effect.flatMap(applicationFor(host), (application) => index(host, application));
        const completeHost = () => Effect.succeed([...Host.literals]);
        const indexResource = Server.resource`object-model/${McpSchema.param('host', Host)}`({
            name: 'object-model',
            description: 'Class and enumeration names of one host. illustrator states its ExtendScript model, mediaencoder internal classes too',
            schema: Declaration,
            completion: { host: completeHost },
            content: (_, host) => indexFor(host),
        });
        const declarationResource = Server.resource`object-model/${McpSchema.param('host', Host)}/${McpSchema.param('name', Schema.String)}`({
            name: 'object-model-declaration',
            description: 'Class with fields and methods, or enumeration with members, name in any case',
            schema: Declaration,
            completion: { host: completeHost, name: (_, { host }) => Option.fromUndefinedOr(host).pipe(Option.map(indexFor), Effect.transposeOption, Effect.map(Option.match({ onNone: Array.empty, onSome: ({ classes, enumerations }) => [...classes, ...enumerations] }))) },
            content: (_, host, name) => Effect.flatMap(applicationFor(host), (application) => declaration(host, name, application)),
        });
        return Layer.merge(indexResource, declarationResource);
    }).pipe(Layer.unwrap);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declarations };
