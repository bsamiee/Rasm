import { Effect, Predicate } from 'effect';
import type { Prompt } from 'effect/ai';
import { Base64 } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const FILE_URL = /^(?:https?:\/\/\S+|data:[^\s,]*;base64,\S*)$/iv;
const INLINE = /^data:[^,]*;base64,/iv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const readUrl = Effect.fnUntraced(function* (url: URL) {
    return yield* url.protocol === 'data:'
        ? Effect.fromResult(Base64.decodeLenient(url.href.replace(INLINE, '')))
        : HttpClient.get(url).pipe(
              Effect.flatMap(HttpClientResponse.filterStatusOk),
              Effect.flatMap((response) => response.arrayBuffer),
              Effect.map((body) => new Uint8Array(body)),
          );
});

const toContentSource = ({ mediaType, data }: Pick<Prompt.FilePart, 'data' | 'mediaType'>) => {
    const file = Predicate.isString(data) && FILE_URL.test(data) && URL.canParse(data) ? new URL(data) : data;
    return Effect.map(file instanceof URL ? readUrl(file) : Effect.succeed(file), (content) =>
        mediaType.startsWith('text/') ? { type: 'text' as const, media_type: 'text/plain' as const, data: Predicate.isUint8Array(content) ? new TextDecoder().decode(content) : content } : { type: 'base64' as const, media_type: mediaType, data: Predicate.isUint8Array(content) ? content.toBase64() : content },
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { toContentSource };
