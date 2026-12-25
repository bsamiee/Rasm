import { SearchError } from '@rasm/search/errors';
import { Effect, FileSystem, Option, Path, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const ServerEntry = Schema.Struct({
    type: Schema.optionalKey(Schema.String),
    url: Schema.OptionFromOptionalKey(Schema.URLFromString),
    headers: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
    command: Schema.optionalKey(Schema.String),
    args: Schema.Array(Schema.String).pipe(Schema.optionalKey),
    env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
});

class ServerConfig extends Schema.Opaque<ServerConfig>()(Schema.Struct({ mcpServers: Schema.Record(Schema.String, ServerEntry) })) {
    static readonly read = (file: URL) => Effect.flatMap(filePath(file), readAt);
    static readonly serverUrl = (file: URL, name: string) =>
        Effect.flatMap(filePath(file), (at) =>
            Effect.flatMap(readAt(at), ({ mcpServers }) =>
                Effect.fromOption(Option.flatMap(Record.get(mcpServers, name), Struct.get('url')), () => SearchError.from({ _tag: 'Missing' }, `URL for MCP server in ${at}`, { query: name, candidates: Record.keys(Record.filter(mcpServers, ({ url }) => Option.isSome(url))) })()),
            ),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = Schema.decodeEffect(Schema.fromJsonString(ServerConfig));
const filePath = (file: URL) => Path.Path.use((path) => Effect.orElseSucceed(path.fromFileUrl(file), () => file.href));
const readAt = (at: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(at)).pipe(Effect.flatMap(decodeConfig));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ServerConfig };
