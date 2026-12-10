import { Match, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class AtelierSessionError extends Schema.TaggedError<AtelierSessionError, { readonly brand: unique symbol }>()('AtelierSessionError', {
    reason: Schema.TaggedUnion({
        Unreachable: { url: Schema.String, detail: Schema.String },
        ToolFailed: { tool: Schema.String, detail: Schema.String },
        Protocol: { detail: Schema.String },
    }),
}) {
    override get message(): string {
        return Match.value(this.reason).pipe(
            Match.tagsExhaustive({
                Unreachable: ({ url, detail }) => `Atelier unreachable at ${url}: ${detail}`,
                ToolFailed: ({ tool, detail }) => `Atelier tool ${tool} failed: ${detail}`,
                Protocol: ({ detail }) => `Atelier protocol error: ${detail}`,
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AtelierSessionError };
