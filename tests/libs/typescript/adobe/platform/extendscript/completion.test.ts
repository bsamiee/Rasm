import { assert, describe, it } from '@effect/vitest';
import { Completion } from '@rasm/extendscript/completion';
import { Effect, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBJECT = 'layer name';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Completion.UriComponent, () => {
    it.effect(
        'decodes an escaped envelope containing a literal plus and slash, and encodes it without query semantics',
        Effect.fnUntraced(function* () {
            const encoded = '%7B%22_tag%22%3A%22Value%22%2C%22value%22%3A%22a%2Bb%2F%C3%A9%22%7D';
            const completion = yield* Schema.decodeEffect(Completion.UriComponent)(encoded);
            assert.strictEqual(yield* Completion.decode(Schema.String, SUBJECT)(completion), 'a+b/é');
            assert.strictEqual(yield* Schema.encodeEffect(Completion.UriComponent)(completion), encoded);
        }),
    );
});
