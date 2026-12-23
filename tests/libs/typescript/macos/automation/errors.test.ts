import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { AutomationError } from '@rasm/macos-automation/errors';
import { SearchError } from '@rasm/search/errors';
import { ErrorReporter, Result, Schema, SchemaIssue, SchemaTransformation, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const STRICT = { onExcessProperty: 'error' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const ACTIONABLE_TAG = Schema.Literals(Struct.keys(Struct.omit(AutomationError.fields.reason.cases, ['Reported'])));
const STATED_JSON = Schema.toCodecJson(AutomationError.Stated);
const FOREIGN_JSON = Schema.toCodecJson(AutomationError.Foreign);
const THROWN_JSON = Schema.toCodecJson(AutomationError.Thrown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterDefault();

// --- [FIXTURES] ------------------------------------------------------------------------

const ABSENT_JSON = { _tag: 'AutomationError', reason: 'absent', values: [], message: 'window absent' } as const;
const SEARCH_JSON = { _tag: 'SearchError', reason: { _tag: 'Ambiguous' }, subject: 'button', query: 'Save', candidates: ['Save', 'Save As'], message: 'Multiple button matching Save, nearest: Save and Save As' } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe(AutomationError, () => {
    it.prop('translates the leading letter of each actionable reason on the wire', { tag: ACTIONABLE_TAG, values: Schema.Array(Schema.String).check(Schema.isMaxLength(4)), message: Schema.String, recoverySuggestion: Schema.UndefinedOr(Schema.String) }, ({ tag, values, message, recoverySuggestion }) => {
        const suggested = recoverySuggestion !== undefined && { recoverySuggestion };
        const stated = { reason: { _tag: tag }, values, message, ...suggested };
        const wire = { _tag: 'AutomationError', reason: tag.slice(0, 1).toLowerCase() + tag.slice(1), values, message, ...suggested };
        assert.deepStrictEqual<unknown>(Schema.encodeSync(STATED_JSON)(AutomationError.make(stated)), wire);
        const decoded = Schema.decodeSync(STATED_JSON, STRICT)(wire);
        assert.deepStrictEqual({ reason: decoded.reason, values: decoded.values, message: decoded.message, recoverySuggestion: decoded.recoverySuggestion }, { ...stated, recoverySuggestion });
    });

    it.each([
        { reason: { code: 'absent', module: 'ApplicationsError' }, json: { ...ABSENT_JSON, _tag: 'ApplicationsError' } },
        { reason: { code: 'Absent' }, json: { ...ABSENT_JSON, reason: 'Absent' } },
    ] as const)('keeps $reason apart from its own reasons', ({ reason, json }) => {
        const encoded = Schema.encodeSync(STATED_JSON)(AutomationError.of({ _tag: 'Reported', ...reason }, 'window'));
        assert.deepStrictEqual<unknown>(encoded, json);
        assert.deepStrictEqual(Schema.decodeSync(STATED_JSON, STRICT)(encoded).reason, { _tag: 'Reported', ...reason });
    });

    it.each([{ code: 'absent' }, { code: 'custom', module: 'AutomationError' }] as const)('refuses to report %o, which would read back as another reason', (reason) => {
        const failure = Result.try(() => AutomationError.of({ _tag: 'Reported', ...reason }, 'window')).pipe(Result.flip, Result.getOrThrow);
        assertInstanceOf(failure, Error);
        const cause: unknown = failure.cause;
        assertTrue(SchemaIssue.isIssue(cause));
        assert.include(formatIssue(cause), 'non-colliding AutomationError reason');
    });

    it('leaves its cause out of its own codec', () => {
        assert.deepStrictEqual<unknown>(Schema.encodeSync(AutomationError)(AutomationError.of({ _tag: 'Absent' }, 'window', { cause: new Error('gone') })), { _tag: 'AutomationError', reason: { _tag: 'Absent' }, values: [], message: 'window absent' });
    });

    const deepest = new Error('third');
    const deeper = Object.assign(new Error('second', { cause: deepest }), { recoverySuggestion: 'reopen' });
    const deep = Object.assign(new Error('first', { cause: deeper }), { recoverySuggestion: 'retry' });
    const written = { name: 'Error', message: 'first', recoverySuggestion: 'retry', cause: { name: 'Error', message: 'second', recoverySuggestion: 'reopen' } };

    it.each([
        { name: 'an automation error', error: AutomationError.of({ _tag: 'Absent' }, 'window', { cause: deep }), json: { ...ABSENT_JSON, cause: written } },
        { name: 'a native error', error: AutomationError.normalize(new TypeError('top', { cause: deep })), json: { name: 'TypeError', message: 'top', cause: written } },
    ])('writes two causes beneath $name', ({ error, json }) => {
        const encoded = Schema.encodeSync(THROWN_JSON)(error);
        assert.deepStrictEqual<unknown>(encoded, json);
        assert.deepStrictEqual<unknown>(Schema.encodeSync(THROWN_JSON)(Schema.decodeSync(THROWN_JSON, STRICT)(encoded)), json);
    });

    it.each([
        { name: 'an error whose name and message are not text', cause: Object.assign(new Error('boom'), { name: 42, message: 99, recoverySuggestion: 'retry' }), json: { name: '42', message: '99', recoverySuggestion: 'retry' } },
        { name: 'an object', cause: { pid: 42 }, json: { name: 'Defect', message: '{"pid":42}' } },
        { name: 'an object posing as an automation error', cause: { _tag: 'AutomationError', reason: { _tag: 'Absent' }, values: [], message: 'spoofed' }, json: { name: 'Defect', message: '{"_tag":"AutomationError","reason":{"_tag":"Absent"},"values":[],"message":"spoofed"}' } },
        { name: 'text', cause: 'gone', json: { name: 'Defect', message: '"gone"' } },
    ])('writes $name as a cause with a name and a message', ({ cause, json }) => {
        assert.deepStrictEqual<unknown>(Schema.encodeSync(STATED_JSON)(AutomationError.of({ _tag: 'Absent' }, 'window', { cause })), { ...ABSENT_JSON, cause: json });
    });

    it('writes no cause when it is undefined', () => {
        assert.deepStrictEqual<unknown>(Schema.encodeSync(STATED_JSON)(AutomationError.of({ _tag: 'Absent' }, 'window', { cause: undefined })), ABSENT_JSON);
    });

    it('normalizes an automation error to itself', () => {
        const error = AutomationError.of({ _tag: 'Absent' }, 'window');
        assert.strictEqual(AutomationError.normalize(error), error);
    });

    it.each([
        { name: 'a third cause', schema: STATED_JSON, input: { ...ABSENT_JSON, cause: { ...ABSENT_JSON, cause: { ...SEARCH_JSON, cause: { name: 'Error', message: 'third' } } } }, expected: 'cause' },
        { name: 'a search error with a cause beneath another error', schema: STATED_JSON, input: { ...ABSENT_JSON, cause: { ...SEARCH_JSON, cause: { name: 'Error', message: 'second' } } }, expected: 'cause' },
        { name: 'a search error with a cause', schema: THROWN_JSON, input: { ...SEARCH_JSON, cause: { name: 'Error', message: 'first' } }, expected: 'cause' },
        { name: 'a search error without its candidates', schema: THROWN_JSON, input: Struct.omit(SEARCH_JSON, ['candidates']), expected: 'candidates' },
        { name: 'a native error with a tag', schema: FOREIGN_JSON, input: { _tag: 'Foreign', name: 'TestDomain', message: 'bad' }, expected: '_tag' },
        { name: 'an automation error tagged as a search error', schema: STATED_JSON, input: { ...ABSENT_JSON, _tag: 'SearchError' }, expected: 'SearchError' },
    ])('refuses $name', ({ schema, input, expected }) => {
        assert.include(Schema.decodeResult(schema, STRICT)(input).pipe(Result.flip, Result.getOrThrow).message, expected);
    });

    it('reads a search error as a search error', () => {
        const decoded = Schema.decodeSync(THROWN_JSON, STRICT)(SEARCH_JSON);
        assertInstanceOf(decoded, SearchError);
        assert.deepStrictEqual<unknown>(Schema.encodeSync(THROWN_JSON)(decoded), SEARCH_JSON);
    });

    it.each([
        { tag: 'Absent', failure: AutomationError.of({ _tag: 'Absent' }, 'window'), refused: true },
        { tag: 'NotOpen', failure: AutomationError.of({ _tag: 'Absent' }, 'window'), refused: false },
        { tag: 'Absent', failure: { _tag: 'AutomationError', reason: { _tag: 'Absent' } }, refused: false },
    ] as const)('answers $refused to whether $failure refuses with $tag', ({ tag, failure, refused }) => {
        assert.strictEqual(AutomationError.refuses(tag)(failure), refused);
    });

    it.each([
        { reason: { _tag: 'Absent' }, severity: 'Info', ignored: true },
        { reason: { _tag: 'Undelivered' }, severity: 'Warn', ignored: false },
        { reason: { _tag: 'Ended' }, severity: 'Error', ignored: false },
        { reason: { _tag: 'Reported', code: 'custom' }, severity: 'Warn', ignored: false },
    ] as const)('reports $reason at $severity', ({ reason, severity, ignored }) => {
        const error = AutomationError.of(reason, 'window');
        assert.deepStrictEqual({ severity: error[ErrorReporter.severity], ignored: error[ErrorReporter.ignore] }, { severity, ignored });
    });
});

describe('AutomationError.Result', () => {
    const unknown = Schema.toCodecJson(AutomationError.Result(Schema.Unknown));
    const renamed = Schema.Struct({ $error: Schema.String }).pipe(Schema.decodeTo(Schema.Struct({ error: Schema.String }), SchemaTransformation.transform({ decode: ({ $error }) => ({ error: $error }), encode: ({ error }) => ({ $error: error }) })));

    it('reads a lone $error as a failure', () => {
        const failure = Schema.decodeSync(unknown, STRICT)({ $error: ABSENT_JSON }).pipe(Result.flip, Result.getOrThrow);
        assertInstanceOf(failure, AutomationError);
        assert.strictEqual(failure.message, 'window absent');
    });

    it('reads $error beside other keys as a value', () => {
        const value = { $error: ['held'], DisplaySleep: ['WindowServer'] };
        assert.deepStrictEqual(Schema.decodeSync(Schema.toCodecJson(AutomationError.Result(Schema.Record(Schema.String, Schema.Array(Schema.String)))), STRICT)(value), Result.succeed(value));
    });

    it.each([
        { name: 'a malformed failure', schema: unknown, input: { $error: { message: 3 } } },
        { name: 'a value its codec writes as a lone $error', schema: Schema.toCodecJson(AutomationError.Result(renamed)), input: { $error: 'bad' } },
    ])('refuses to read $name', ({ schema, input }) => {
        assert.include(Schema.decodeResult(schema, STRICT)(input).pipe(Result.flip, Result.getOrThrow).message, '$error');
    });

    it('refuses to write a value as a lone $error', () => {
        assert.isTrue(Result.succeed({ $error: ABSENT_JSON }).pipe(Schema.encodeResult(unknown), Result.isFailure));
        assert.isTrue(Result.succeed({ error: 'bad' }).pipe(Schema.encodeResult(Schema.toCodecJson(AutomationError.Result(renamed))), Result.isFailure));
    });
});
