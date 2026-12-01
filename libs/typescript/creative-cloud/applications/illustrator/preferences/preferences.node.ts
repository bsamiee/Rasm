import { PreferencesFolder } from '@rasm/creative-cloud-installation/preferences.node';
import type { InstalledProduct } from '@rasm/creative-cloud-installation/registry.node';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, FileSystem, Formatter, Option, Path, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { NetAddress } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = string | { readonly [name: string]: Entry };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ESCAPED = /\\(?<escaped>.)/gu;
const MCP_SERVER = { server: NetAddress.ipv4Loopback, ports: Array.range(18_412, 18_422), path: 'v1/mcp' } as const;
const TOKEN = /\/(?<name>(?:\\.|[^\s\\/{}[\]<>])*)|(?<open>\{)|(?<close>\})|\[\s*\d+(?<bytes>[\da-f\s]*)\]|<\s*\d+(?<bytes>[\da-f\s]*)>|\((?<text>(?:\\.|[^\\)])*)\)|(?<word>[^\s/{}[\]()<>]+)/giu;

// --- [MODELS] --------------------------------------------------------------------------

const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((text: string) => Effect.try({ try: () => entries(text.matchAll(TOKEN)), catch: (cause) => new SchemaIssue.InvalidValue({ expected: 'an Illustrator dictionary', message: `Expected an Illustrator dictionary: ${Formatter.format(cause)}` }, text) })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Prefs = Dictionary.pipe(
    Schema.decodeTo(
        Schema.Struct({
            plugin: Schema.Struct({
                KBSCShortcutFile: Schema.optionalKey(Schema.Struct({ IsPreset: Schema.Union([Schema.Literal('1').transform(true), Schema.Literal('0').transform(false)]), FileName: Schema.StringFromHex })),
                AIMCPServer: Schema.optionalKey(Schema.Struct({ AuthToken: Schema.StringFromHex })),
            }),
        }),
    ),
);
const RunConfig = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const entries = (tokens: Iterator<RegExpExecArray, undefined>): Readonly<Record<string, Entry>> => Object.fromEntries(Iterator.from({ next: () => pair(tokens) }));
const pair = (tokens: Iterator<RegExpExecArray, undefined>): IteratorResult<readonly [string, Entry], undefined> => {
    const head = tokens.next().value;
    const name = head?.groups?.['name'];
    const value = name === undefined ? undefined : tokens.next().value?.groups;
    if (head === undefined || head.groups?.['close'] !== undefined) {
        return { done: true, value: undefined };
    }
    if (name === undefined || value === undefined) {
        throw new SyntaxError(`${head[0]} stands where a /name and its value belong`);
    }
    return { done: false, value: [name.replaceAll(ESCAPED, '$<escaped>'), value['open'] === undefined ? (value['bytes']?.replaceAll(/\s/gu, '') ?? (value['text'] ?? value['name'])?.replaceAll(ESCAPED, '$<escaped>') ?? value['word'] ?? '') : entries(tokens)] };
};
const readPreferences = Effect.fnUntraced(function* (product: Pick<InstalledProduct, 'url' | 'channel' | 'version'>) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const configs = yield* Effect.filter(yield* PreferencesFolder.files(product, '*/.runConfig'), (file) => Effect.map(Effect.flatMap(files.readFileString(file), Schema.decodeEffect(RunConfig)), Record.has(product.version)));
    return yield* Effect.forEach(configs, (file) => Effect.map(Effect.flatMap(files.readFileString(path.join(path.dirname(file), 'Adobe Illustrator Prefs')), Schema.decodeEffect(Prefs)), ({ plugin }) => ({ folder: path.dirname(file), plugin })));
});
const mcpServer = {
    path: MCP_SERVER.path,
    read: (product: Pick<InstalledProduct, 'name' | 'url' | 'channel' | 'version'>) =>
        Effect.succeed({
            ...MCP_SERVER,
            headers: readPreferences(product).pipe(
                Effect.flatMap((held) =>
                    Effect.fromOption(
                        Array.findFirst(held, ({ plugin }) => Option.fromUndefinedOr(plugin.AIMCPServer?.AuthToken)),
                        () => Unmatched.of({ subject: `AIMCPServer AuthToken in the preferences of ${product.name}` }),
                    ),
                ),
                Effect.map((token) => ({ authorization: `Bearer ${token}` })),
            ),
        }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dictionary, mcpServer, readPreferences };
