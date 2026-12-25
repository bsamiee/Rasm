import { SearchError } from '@rasm/search/errors';
import { Data, Effect, FileSystem, Option, Path, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Remote = Schema.Struct({ url: Schema.URLFromString, headers: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), type: Schema.optionalKey(Schema.String) });
const Local = Schema.Struct({ command: Schema.String, args: Schema.optionalKey(Schema.Array(Schema.String)), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), type: Schema.optionalKey(Schema.String) });
const Entry = Schema.Union([Remote, Local]);

class ServerConfig extends Data.Class<{ readonly file: string; readonly servers: Record.ReadonlyRecord<string, typeof Entry.Type> }> {
    static readonly Entry = Entry;

    static readonly read = Effect.fnUntraced(function* (url: URL) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const file = yield* Effect.orElseSucceed(path.fromFileUrl(url), () => url.href);
        const { mcpServers } = yield* Effect.flatMap(fs.readFileString(file), decodeFile);
        return new ServerConfig({ file, servers: Record.getSomes(Record.map(mcpServers, (entry) => decodeEntry(entry))) });
    });

    static readonly serverUrl = (file: URL, name: string) => Effect.flatMap(ServerConfig.read(file), (config) => config.url(name));

    server(name: string): Effect.Effect<typeof Entry.Type, SearchError> {
        return Effect.fromOption(Record.get(this.servers, name), SearchError.from({ _tag: 'Missing' }, `MCP server in ${this.file}`, { query: name, candidates: Record.keys(this.servers) }));
    }

    url(name: string): Effect.Effect<URL, SearchError> {
        const remote = Record.filter(this.servers, Schema.is(Remote));
        return Effect.fromOption(Option.map(Record.get(remote, name), Struct.get('url')), SearchError.from({ _tag: 'Missing' }, `URL of an MCP server in ${this.file}`, { query: name, candidates: Record.keys(remote) }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFile = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ mcpServers: Schema.Record(Schema.String, Schema.Json) })));
const decodeEntry = Schema.decodeUnknownOption(Entry);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ServerConfig };
