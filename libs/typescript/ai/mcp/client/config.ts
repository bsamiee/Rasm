import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { Cause, Effect, Option, Record, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const ServerEntry = Schema.Struct({
    type: Schema.optionalKey(Schema.String),
    url: Schema.OptionFromOptionalKey(Schema.URLFromString),
    headers: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
    command: Schema.optionalKey(Schema.String),
    args: Schema.Array(Schema.String).pipe(Schema.optionalKey),
    env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
});

class McpConfig extends Schema.Opaque<McpConfig>()(Schema.Struct({ mcpServers: Schema.Record(Schema.String, ServerEntry) })) {
    static readonly read = (file: URL) => Effect.tryPromise({ try: (signal) => readFile(file, { encoding: 'utf-8', signal }), catch: (cause) => new Cause.UnknownError(cause, `${filePath(file)}: unreadable`) }).pipe(Effect.flatMap(decodeConfig));
    static readonly serverUrl = (file: URL, name: string) =>
        McpConfig.read(file).pipe(
            Effect.map(({ mcpServers }) => Option.flatMap(Record.get(mcpServers, name), Struct.get('url'))),
            Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${filePath(file)}: no URL for MCP server ${name}`))),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = Schema.decodeEffect(Schema.fromJsonString(McpConfig));
const filePath = (file: URL) => Option.getOrElse(Option.liftThrowable(fileURLToPath)(file), () => file.href);

// --- [EXPORTS] -------------------------------------------------------------------------

export { McpConfig };
