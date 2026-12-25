import { assert, describe, it } from '@effect/vitest';
import { CompiledScript } from '@rasm/extendscript/compiled-script';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const SCRIPT = new CompiledScript({ label: 'Run layer.name', program: { text: '', line: Option.none }, source: { text: '', line: (at) => Option.liftPredicate(at - 4, (line) => line > 0) } });

// --- [TESTS] ---------------------------------------------------------------------------

describe(CompiledScript, () => {
    it.effect.each([
        { reply: '%7B%22_tag%22%3A%22Value%22%2C%22value%22%3A%7B%22result%22%3A%22a+b%2F%C3%A9%22%7D%7D', expected: Option.some('a+b/é') },
        { reply: '%7B%22_tag%22%3A%22Value%22%2C%22value%22%3A%7B%7D%7D', expected: Option.none() },
    ])(
        'reads $reply by URI component rules as $expected, a plus sign staying one',
        Effect.fnUntraced(function* ({ reply, expected }) {
            assert.deepStrictEqual(yield* SCRIPT.decode(Schema.String)(reply), expected);
        }),
    );

    it.effect(
        'refuses a reply no script of ours writes, naming the script',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(SCRIPT.decode(Schema.String)(undefined));
            assert.instanceOf(failure, ObjectModelError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Refused' }, 'reply to Run layer.name']);
        }),
    );

    it.each<{ readonly error: ObjectModelError; readonly reason: ObjectModelError['reason'] }>([
        { error: ObjectModelError.thrown('no such field', Option.some(6))(), reason: { _tag: 'Thrown', line: Option.some(2) } },
        { error: ObjectModelError.thrown('no such field', Option.some(3))(), reason: { _tag: 'Thrown', line: Option.none() } },
        { error: ObjectModelError.unavailable('linked plugin')(), reason: { _tag: 'Unavailable' } },
    ])('locates $error.message as $reason', ({ error, reason }) => {
        assert.deepStrictEqual(SCRIPT.locate(error).reason, reason);
    });
});
