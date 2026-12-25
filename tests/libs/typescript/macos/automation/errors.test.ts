import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, ErrorReporter, Option, Ref, Result, Schema } from 'effect';
import messages from '#/server-messages.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const STRICT = { onExcessProperty: 'error' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const ERROR_JSON = Schema.toCodecJson(AutomationError.Json);
const THROWN_JSON = Schema.toCodecJson(AutomationError.Thrown);

// --- [FIXTURES] ------------------------------------------------------------------------

const ABSENT_JSON = { _tag: 'AutomationError', reason: 'absent', values: [], message: 'window absent' } as const;
const SEARCH_JSON = { _tag: 'SearchError', reason: { _tag: 'Ambiguous' }, subject: 'button', query: 'Save', candidates: ['Save', 'Save As'], message: 'More than one button matching Save, nearest: Save and Save As' } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe(AutomationError, () => {
    it.each([
        { name: 'a reason a caller can act on', reason: { _tag: 'absent' }, json: ABSENT_JSON },
        { name: 'the same reason of another module', reason: { _tag: 'absent' }, domain: 'ApplicationError', json: { ...ABSENT_JSON, _tag: 'ApplicationError' } },
        { name: 'any other reason under its code', reason: { _tag: 'reported', code: 'readBack' }, json: { ...ABSENT_JSON, reason: 'readBack' } },
    ] as const)('reads and writes $name', ({ reason, domain = 'AutomationError', json }) => {
        const decoded = Schema.decodeSync(ERROR_JSON, STRICT)(json);
        assert.deepStrictEqual({ domain: decoded.domain, reason: decoded.reason }, { domain, reason });
        assert.deepStrictEqual<unknown>(Schema.encodeSync(ERROR_JSON)(decoded), json);
    });

    const deepest = new Error('third');
    const deeper = Object.assign(new Error('second', { cause: deepest }), { recoverySuggestion: 'reopen' });
    const deep = Object.assign(new Error('first', { cause: deeper }), { recoverySuggestion: 'retry' });
    deepest.cause = deep;
    const written = { name: 'Error', message: 'first', recoverySuggestion: 'retry', cause: { name: 'Error', message: 'second', recoverySuggestion: 'reopen', cause: { name: 'Error', message: 'third' } } };

    it.each([
        { name: 'an automation error', error: AutomationError.of({ _tag: 'absent' }, 'window', { cause: deep }), json: { ...ABSENT_JSON, cause: written } },
        { name: 'a native error', error: AutomationError.classify(new TypeError('top', { cause: deep })), json: { name: 'TypeError', message: 'top', cause: written } },
    ])('writes every cause beneath $name down to the last, which leads back to the first', ({ error, json }) => {
        const encoded = Schema.encodeSync(THROWN_JSON)(error);
        assert.deepStrictEqual<unknown>(encoded, json);
        assert.deepStrictEqual<unknown>(Schema.encodeSync(THROWN_JSON)(Schema.decodeSync(THROWN_JSON, STRICT)(encoded)), json);
    });

    it('ends the causes of an error at the one that leads back to it', () => {
        const refused = new Error('handler refused');
        const error = AutomationError.of({ _tag: 'absent' }, 'window', { cause: refused });
        refused.cause = error;
        assert.deepStrictEqual<unknown>(Schema.encodeSync(THROWN_JSON)(error), { ...ABSENT_JSON, cause: { name: 'Error', message: 'handler refused' } });
    });

    it.each([
        { name: 'an error whose name and message are not text', cause: Object.assign(new Error('boom'), { name: 42, message: 99, recoverySuggestion: 'retry' }), json: { name: '42', message: '99', recoverySuggestion: 'retry' } },
        { name: 'an object', cause: { pid: 42 }, json: { name: 'Defect', message: '{"pid":42}' } },
        { name: 'an object posing as an automation error', cause: { _tag: 'AutomationError', reason: { _tag: 'absent' }, values: [], message: 'spoofed' }, json: { name: 'Defect', message: '{"_tag":"AutomationError","reason":{"_tag":"absent"},"values":[],"message":"spoofed"}' } },
        { name: 'text', cause: 'gone', json: { name: 'Defect', message: 'gone' } },
    ])('writes $name as a cause with a name and a message', ({ cause, json }) => {
        assert.deepStrictEqual<unknown>(Schema.encodeSync(ERROR_JSON)(AutomationError.of({ _tag: 'absent' }, 'window', { cause })), { ...ABSENT_JSON, cause: json });
    });

    it('reads a search error as a search error', () => {
        const decoded = Schema.decodeSync(THROWN_JSON, STRICT)(SEARCH_JSON);
        assertInstanceOf(decoded, SearchError);
        assert.deepStrictEqual<unknown>(Schema.encodeSync(THROWN_JSON)(decoded), SEARCH_JSON);
    });

    it.each([
        { tag: 'absent', failure: AutomationError.of({ _tag: 'absent' }, 'window'), refused: true },
        { tag: 'notOpen', failure: AutomationError.of({ _tag: 'absent' }, 'window'), refused: false },
        { tag: 'absent', failure: { _tag: 'AutomationError', reason: { _tag: 'absent' } }, refused: false },
    ] as const)('answers $refused to whether $failure refuses with $tag', ({ tag, failure, refused }) => {
        assert.strictEqual(AutomationError.hasReason(tag)(failure), refused);
    });

    it.effect.each([
        { name: 'nothing of a refusal the caller answers', reason: { _tag: 'absent' }, reports: [] },
        { name: 'a server that ended as an error', reason: { _tag: 'ended' }, reports: [{ severity: 'Error', reason: 'ended' }] },
        { name: 'a refusal under a code of its own as a warning', reason: { _tag: 'reported', code: 'readBack' }, reports: [{ severity: 'Warn', reason: 'reported' }] },
    ] as const)(
        'reports $name',
        Effect.fnUntraced(function* ({ reason, reports }) {
            const seen = yield* Ref.make<readonly unknown[]>([]);
            const reporter = ErrorReporter.make(({ severity, attributes, fiber }) => {
                Effect.runSyncWith(fiber.context)(Ref.update(seen, Array.append({ severity, reason: attributes['reason'] })));
            });
            yield* Effect.fail(AutomationError.of(reason, 'window')).pipe(Effect.withErrorReporting, Effect.flip, Effect.provide(ErrorReporter.layer([reporter])));
            assert.deepStrictEqual<readonly unknown[]>(yield* Ref.get(seen), reports);
        }),
    );
});

describe('AutomationError.Thrown', () => {
    it('leaves the error of another package to the schema beside it', () => {
        class RefusedError extends Schema.TaggedError<RefusedError, { readonly brand: unique symbol }>()('RefusedError', { subject: Schema.String }) {}
        const either = Schema.toCodecJson(Schema.Union([AutomationError.Thrown, RefusedError]));
        assertInstanceOf(Schema.decodeSync(either)({ _tag: 'RefusedError', subject: 'preferences level' }), RefusedError);
    });
});

describe('AutomationError.Result', () => {
    const unknown = Schema.toCodecJson(AutomationError.Result(Schema.Unknown));

    it('reads a lone $error as a failure', () => {
        const failure = Schema.decodeSync(unknown, STRICT)({ $error: ABSENT_JSON }).pipe(Result.flip, Result.getOrThrow);
        assertInstanceOf(failure, AutomationError);
        assert.strictEqual(failure.message, 'window absent');
    });

    it.each([
        { name: 'a session whose every field has a default', value: AutomationRpcs.LoginSession, failure: { reason: 'screenLocked' }, message: '{"reason":"screenLocked"}' },
        { name: 'text', value: Schema.String, failure: 'locked', message: 'locked' },
    ])('keeps a failure it cannot read a failure, over $name', ({ value, failure, message }) => {
        const read = Schema.decodeSync(Schema.toCodecJson(AutomationError.Result(value)))({ $error: failure }).pipe(Result.flip, Result.getOrThrow);
        assert.strictEqual(read.message, message);
    });

    it('leads from a field of the wire to the schema of the value it holds', () => {
        const holding = Schema.Struct({ result: Schema.Struct({ state: Schema.Struct({ usage: Schema.Unknown }) }) });
        const response = Option.getOrThrow(Array.findFirst(messages.responses, Schema.is(holding)));
        const codec = Schema.toCodecJson(Instance.State.cases.running.fields.usage.schema.success);
        const { cause, diskBytesWritten } = Schema.decodeUnknownSync(codec, STRICT)(response.result.state.usage);
        assert.deepStrictEqual({ cause, diskBytesWritten }, { cause: 'writing', diskBytesWritten: -4096 });
        assert.isTrue(Schema.isSchema(Action.Outcome.fields.diagnosis.schema.fields.load.success.fields.processorIdle));
    });

    it('reads $error beside other keys as a value', () => {
        const value = { $error: ['held'], DisplaySleep: ['WindowServer'] };
        assert.deepStrictEqual(Schema.decodeSync(Schema.toCodecJson(AutomationError.Result(Schema.Record(Schema.String, Schema.Array(Schema.String)))), STRICT)(value), Result.succeed(value));
    });
});
