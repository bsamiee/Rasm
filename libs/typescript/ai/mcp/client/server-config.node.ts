import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { SearchError } from '@rasm/search/errors';
import { Effect, FileSystem, Option, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const ServerEntry = Schema.Struct({
    type: Schema.optionalKey(Schema.String),
    url: Schema.OptionFromOptionalKey(Schema.URLFromString),
    headers: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
    command: Schema.optionalKey(Schema.String),
    args: Schema.Array(Schema.String).pipe(Schema.optionalKey),
    env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
});

class ServerConfig extends Schema.Opaque<ServerConfig>()(Schema.Struct({ mcpServers: Schema.Record(Schema.String, ServerEntry) })) {
    static readonly read = (file: URL) => FileSystem.FileSystem.use((fs) => fs.readFileString(filePath(file))).pipe(Effect.flatMap(decodeConfig), Effect.provide(layer));
    static readonly serverUrl = (file: URL, name: string) =>
        ServerConfig.read(file).pipe(
            Effect.flatMap(({ mcpServers }) => Effect.fromOption(Option.flatMap(Record.get(mcpServers, name), Struct.get('url')), () => SearchError.of({ subject: `URL for MCP server in ${filePath(file)}`, query: Option.some(name), candidates: Record.keys(Record.filter(mcpServers, ({ url }) => Option.isSome(url))) }))),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = Schema.decodeEffect(Schema.fromJsonString(ServerConfig));
const filePath = (file: URL) => Option.getOrElse(Option.liftThrowable(fileURLToPath)(file), () => file.href);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ServerConfig };
