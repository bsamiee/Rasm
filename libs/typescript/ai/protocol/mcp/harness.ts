import { fileURLToPath } from 'node:url';
import { Cause, Effect, Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Registrations = Schema.Struct({ default: Schema.Struct({ mcpServers: Schema.Record(Schema.String, Schema.Struct({ url: Schema.optionalKey(Schema.URLFromString) })) }) }).annotate({
    description: 'MCP server rows of an agent harness file (.mcp.json), each keyed by the server name the harness registers',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readServerUrl = (file: URL, name: string) =>
    Effect.tryPromise({ try: (): Promise<unknown> => import(file.href, { with: { type: 'json' } }), catch: (cause) => new Cause.UnknownError(cause, `${fileURLToPath(file)} unread`) }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Registrations)),
        Effect.flatMap(({ default: { mcpServers } }) => Effect.fromOption(Option.fromNullishOr(mcpServers[name]?.url), () => new Cause.NoSuchElementError(`${fileURLToPath(file)} states no url for MCP server ${name}`))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readServerUrl };
