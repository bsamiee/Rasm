import { homedir } from 'node:os';
import type { InstalledProduct } from '@rasm/creative-cloud-installation/registry.node';
import { Darwin } from '@rasm/darwin';
import { Array, Cause, Effect, FileSystem, Glob, Option, Order, Path, Predicate, Record, Result, Schema, Stream, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import type { Host } from 'effect/net';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROPERTIES = ['PremiereData', 'Preferences', 'Properties', '*'] as const;
const TOKEN_SERVICE = 'PremierePro.MCP';

// --- [MODELS] --------------------------------------------------------------------------

const McpPreferences = Schema.Struct({
    server: Schema.optionalKey(Schema.HostFromString),
    port: Schema.optionalKey(
        Schema.FiniteFromString.pipe(
            Schema.decodeTo(Schema.Port),
            Schema.catchDecoding(() => Effect.succeedNone),
        ),
    ),
    path: Schema.optionalKey(Schema.String),
    authenticated: Schema.optionalKey(Schema.Union([Schema.Literal('1').transform(true), Schema.Literal('0').transform(false)])),
}).pipe(Schema.encodeKeys({ server: 'HSL.Prefs.McpServer', port: 'HSL.Prefs.McpPort', path: 'HSL.Prefs.McpPath', authenticated: 'HSL.Prefs.McpAuthenticationEnabled' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readMcpServer = (stated: { readonly preferences: { readonly root: readonly string[]; readonly folder: string; readonly file: string }; readonly server: Host.Host; readonly ports: Array.NonEmptyReadonlyArray<number>; readonly path: string; readonly authenticated: boolean }) =>
    Effect.fnUntraced(function* (product: Pick<InstalledProduct, 'channel'>) {
        const [files, posix, { genericPassword }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Darwin]);
        const at = posix.join(homedir(), ...stated.preferences.root);
        const found = yield* files.glob(`${Glob.escape(product.channel === 'beta' ? `${stated.preferences.folder} (Beta)` : stated.preferences.folder)}/*/${stated.preferences.file}`, { root: at });
        const written = yield* Effect.forEach(found, (each) => Effect.map(files.stat(posix.join(at, each)), ({ mtime }) => ({ file: posix.join(at, each), mtime })), { concurrency: 'unbounded' });
        const elements = yield* Array.match(written, {
            onEmpty: () => Effect.succeed(Array.empty<Xml.Element>()),
            onNonEmpty: (listed) => files.stream(Array.max(listed, Order.Struct({ mtime: Option.makeOrder(Order.Date) })).file).pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements(PROPERTIES)), Stream.runCollect),
        });
        const { port, ...read } = yield* Schema.decodeEffect(McpPreferences)(Record.fromEntries(Array.filterMap(elements, ({ name, children: [text] }) => (Predicate.isString(text) ? Result.succeed([name, text] as const) : Result.failVoid))));
        const { server, path, authenticated } = { ...stated, ...read };
        const token = Effect.flatMap(genericPassword(TOKEN_SERVICE), (held) => Effect.fromOption(held, () => new Cause.NoSuchElementError(`No keychain password of service ${TOKEN_SERVICE}`)));
        return {
            server,
            path,
            ports: UndefinedOr.match(port, { onUndefined: () => stated.ports, onDefined: (held) => Array.dedupe(Array.prepend(stated.ports, held)) }),
            headers: authenticated ? Effect.map(token, (bytes) => ({ authorization: `Bearer ${new TextDecoder().decode(bytes)}` })) : Effect.succeed({}),
        };
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { readMcpServer };
