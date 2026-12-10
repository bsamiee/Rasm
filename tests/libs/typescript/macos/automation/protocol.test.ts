import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { assert, describe, it } from '@effect/vitest';
import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Option, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { type RpcGroup, RpcSerialization } from 'effect/rpc';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRICT = { onExcessProperty: 'error' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const RequestEnvelope = Schema.Struct({
    jsonrpc: Schema.Literal('2.0'),
    id: Schema.String,
    method: Schema.String,
    params: Schema.Json.pipe(Schema.NullOr, Schema.optionalKey),
});

const ChunkFrame = Schema.TaggedStruct('Chunk', { requestId: Schema.String, values: Schema.Array(Schema.Json) });
const WireFixture = Schema.Struct({
    requests: Schema.Array(RequestEnvelope),
    responses: Schema.Struct({
        installations: Schema.Struct({
            installations: Schema.NonEmptyArray(Schema.Json),
            unreadable: Schema.Array(Schema.Json),
        }),
        pasteboard: Schema.Array(Schema.Json),
        watch: Schema.Json,
        interface: Schema.Json,
        intern: Schema.Json,
        launch: Schema.Array(Schema.Json),
        act: Schema.Json,
        activate: Schema.Array(Schema.Json),
        quit: Schema.Json,
        dictionary: Schema.Json,
        execute: Schema.Json,
        capture: Schema.Json,
        scale: Schema.Json,
        diagnostics: Schema.Json,
    }),
    pushes: Schema.Array(Schema.Json),
    chunks: Schema.Struct({ ndjson: Schema.String }),
    errors: Schema.Struct({
        actionable: Schema.NonEmptyArray(Schema.Json),
        reported: Schema.Array(Schema.Json),
        search: Schema.NonEmptyArray(Schema.Json),
        foreign: Schema.Struct({
            name: Schema.String,
            message: Schema.String,
            recoverySuggestion: Schema.String,
            cause: Schema.Json,
        }),
    }),
});

const ACTIONABLE_TAGS = ['AlreadyRunning', 'UnansweredMayHaveRun', 'NotOpen', 'NoChangeSeen', 'Undelivered', 'FrontElsewhere', 'Absent', 'NoBackingStore', 'Cancelled'] as const;

const REPORTED_CODES = [
    'privacy',
    'outsideClaim',
    'unanswered',
    'disabled',
    'secureField',
    'readBack',
    'refused',
    'systemShortcut',
    'keyFocusElsewhere',
    'covered',
    'closedToCapture',
    'invalidValue',
    'pastReplyDeadline',
    'frontListHeld',
    'outsideWindow',
    'spansDisplays',
    'outsideDisplays',
    'noEncoder',
    'notOnConsole',
    'screenLocked',
    'displayAsleep',
    'accessibility',
    'windowServer',
    'event',
    'process',
    'attempts',
    'system',
    'foundation',
] as const;

const PUSHED_TAGS = ['installations', 'instances', 'observed', 'session', 'changed'] as const;
const PUSHED_CHANGE_TAGS = ['started', 'opened', 'closed', 'prompting', 'consenting', 'focused', 'value', 'selection', 'hidden', 'status', 'announced', 'reported', 'sampled', 'exited'] as const;
const JsonString = Schema.fromJsonString(Schema.Json);
const JsonObject = Schema.Record(Schema.String, Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const rpcByTag = <Tag extends RpcGroup.Rpcs<typeof AutomationClient.Rpcs>['_tag']>(tag: Tag) => Option.getOrThrow(Array.findFirst(AutomationClient.Rpcs.requests.values(), (rpc): rpc is Extract<RpcGroup.Rpcs<typeof AutomationClient.Rpcs>, { readonly _tag: Tag }> => rpc._tag === tag));

const roundTripStrict = <S extends Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never }>(schema: S, raw: Schema.Json) => {
    const codec = Schema.toCodecJson(schema);
    const decoded = Schema.decodeSync(codec, STRICT)(raw);
    const encoded = Schema.encodeSync(codec)(decoded);
    const redecoded = Schema.decodeSync(codec, STRICT)(encoded);
    return { decoded, encoded, redecoded };
};

const failureMessage = (attempt: Result.Result<unknown, { readonly message: string }>): string =>
    Result.match(attempt, {
        onSuccess: () => '',
        onFailure: Struct.get('message'),
    });

const reportedCode = ({ reason }: AutomationError) => (reason._tag === 'Reported' ? reason.code : reason._tag);
const reportedModule = ({ reason }: AutomationError) => (reason._tag === 'Reported' ? reason.module : undefined);
const errorCause = (cause: unknown) => (Error.isError(cause) ? cause : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('automation protocol', () => {
    const fixture = Schema.decodeSync(Schema.fromJsonString(WireFixture))(readFileSync(join(import.meta.dirname, 'protocol.json'), 'utf-8'));

    it.effect.each(fixture.requests)(
        '$method request $id preserves the Swift payload and NDJSON envelope',
        Effect.fnUntraced(
            function* (raw) {
                const serialization = yield* RpcSerialization.RpcSerialization;
                const parser = serialization.makeUnsafe();
                const rpc = yield* Effect.fromOption(Option.fromUndefinedOr(AutomationClient.Rpcs.requests.get(raw.method)));
                const request = { _tag: 'Request' as const, id: raw.id, tag: raw.method, payload: raw.params ?? null, headers: [] };
                const line = yield* Schema.encodeEffect(JsonString)(yield* Schema.encodeEffect(RequestEnvelope)(raw));
                assert.deepStrictEqual(parser.decode(`${line}\n`), [request]);
                const { decoded, encoded, redecoded } = roundTripStrict(rpc.payloadSchema, request.payload);
                assert.deepStrictEqual(redecoded, decoded);
                assert.deepStrictEqual(encoded, request.payload);
                const written = parser.encode({ ...request, payload: encoded });
                assert.deepStrictEqual(parser.decode(yield* Effect.fromOption(Option.fromUndefinedOr(written))), [request]);
            },
            Effect.provide(RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })),
        ),
    );

    it.each(Array.getSomes(fixture.requests.map(({ method, id, params }) => Schema.decodeUnknownOption(JsonObject)(params).pipe(Option.map((payload) => ({ method, id, payload }))))))('$method request $id rejects a property outside the production payload contract', ({ method, payload }) => {
        const rpc = Option.getOrThrow(Option.fromUndefinedOr(AutomationClient.Rpcs.requests.get(method)));
        const result = Schema.decodeResult(Schema.toCodecJson(rpc.payloadSchema), STRICT)(Record.set(payload, 'unexpected', true));
        assert.include(failureMessage(result), 'unexpected');
    });

    it.each([
        ['installations', rpcByTag('installations').successSchema, fixture.responses.installations],
        ['installation', rpcByTag('installation').successSchema, Array.headNonEmpty(fixture.responses.installations.installations)],
        ...fixture.responses.pasteboard.map((raw) => ['pasteboard', rpcByTag('pasteboard').successSchema, raw] as const),
        ['interface', rpcByTag('interface').successSchema, fixture.responses.interface],
        ['intern', rpcByTag('intern').successSchema, fixture.responses.intern],
        ...fixture.responses.launch.map((raw) => ['launch', rpcByTag('launch').successSchema.success, raw] as const),
        ...fixture.responses.activate.map((raw) => ['activate', rpcByTag('activate').successSchema, raw] as const),
        ['quit', rpcByTag('quit').successSchema, fixture.responses.quit],
        ['dictionary', rpcByTag('dictionary').successSchema, fixture.responses.dictionary],
        ['execute', rpcByTag('execute').successSchema, fixture.responses.execute],
        ['capture', rpcByTag('capture').successSchema, fixture.responses.capture],
        ['scale', rpcByTag('scale').successSchema, fixture.responses.scale],
        ['diagnostics', rpcByTag('diagnostics').successSchema, fixture.responses.diagnostics],
    ] as const)('%s response preserves the Swift wire fixture', (_name, schema, raw) => {
        const { decoded, encoded, redecoded } = roundTripStrict(schema, raw);
        assert.deepStrictEqual(redecoded, decoded);
        assert.deepStrictEqual(encoded, raw);
    });

    it('decodes successful watch data including a legitimate $error-named power assertion', () => {
        const { decoded, redecoded } = roundTripStrict(rpcByTag('watch').successSchema, fixture.responses.watch);
        assert.deepStrictEqual(redecoded, decoded);
        assert.strictEqual(decoded.language, 'en');
        assert.deepStrictEqual(decoded.powerAssertions, Result.succeed({ $error: ['PreventUserIdleSystemSleep'], DisplaySleep: ['WindowServer'] }));
        assert.deepStrictEqual(Instance.State.matchOrElse({ running: ({ windows }) => windows.map(({ number, minimized, prompting }) => ({ number, minimized, prompting })) }, Array.empty)(decoded.state), [{ number: 101, minimized: false, prompting: false }]);
    });

    it('accepts an explicit empty list of released action failures', () => {
        const { decoded, redecoded } = roundTripStrict(rpcByTag('act').successSchema, fixture.responses.act);
        assert.deepStrictEqual(redecoded, decoded);
        assert.deepStrictEqual(decoded.released, []);
    });

    it('rejects an unexpected scale response property', () => {
        const excessMessage = failureMessage(Schema.decodeResult(Schema.toCodecJson(rpcByTag('scale').successSchema), STRICT)({ png: 'AQIDBA==', width: 64, height: 48, extra: true }));
        assert.include(excessMessage, 'extra');
    });

    it.effect(
        'decodes all 5 pushed events, all 14 instance changes, and multi-element ndjson chunks',
        Effect.fnUntraced(
            function* () {
                const serialization = yield* RpcSerialization.RpcSerialization;
                const parser = serialization.makeUnsafe();
                const pushed = fixture.pushes.map((raw) => roundTripStrict(Event, raw));
                pushed.forEach(({ decoded, redecoded }) => assert.deepStrictEqual(redecoded, decoded));

                const events = pushed.map(Struct.get('decoded'));
                assert.deepStrictEqual(new Set(events.map(Struct.get('_tag'))), new Set(PUSHED_TAGS));
                assert.deepStrictEqual(Array.getSomes(events.filter(Event.guards.session).map(({ read }) => Result.getSuccess(read))), [{ onConsole: true, locked: false, asleep: false, secureInput: true }]);
                assert.deepStrictEqual(
                    events.filter(Event.guards.observed).map(({ observation }) => ({ modal: observation.modal, truncated: observation.truncated })),
                    [{ modal: false, truncated: false }],
                );
                const changedEvents = Array.getSomes(events.filter(Event.guards.changed).map(({ read }) => Result.getSuccess(read)));
                assert.deepStrictEqual(new Set(changedEvents.map((event) => event.change._tag)), new Set(PUSHED_CHANGE_TAGS));

                const announced = yield* Effect.fromOption(Array.findFirst(changedEvents, (event) => event.change._tag === 'announced'));
                assert.strictEqual(announced.change._tag === 'announced' ? announced.change.priority : undefined, 'high');

                const frames = parser.decode(fixture.chunks.ndjson);
                assert.strictEqual(frames.length, 1);
                const [chunk] = frames;
                assert.isTrue(Schema.is(ChunkFrame)(chunk));
                const validChunk = yield* Effect.fromOption(Option.liftPredicate(chunk, Schema.is(ChunkFrame)));
                assert.strictEqual(validChunk.values.length, 2);
                const chunkEvents = validChunk.values.map((item) => roundTripStrict(Event, item).decoded);
                assert.deepStrictEqual(chunkEvents, [
                    { _tag: 'session', read: Result.succeed({ onConsole: true, locked: false, asleep: false, secureInput: false }) },
                    { _tag: 'instances', read: Result.succeed([]) },
                ]);
            },
            Effect.provide(RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })),
        ),
    );

    it('round-trips all 38 swift automation error reasons, ended, and all 10 applications failures preserving module', () => {
        const statedCodec = Schema.toCodecJson(AutomationError.Stated);
        const actionable = fixture.errors.actionable.map((raw) => roundTripStrict(AutomationError.Stated, raw).decoded);
        assert.deepStrictEqual<readonly string[]>(
            actionable.map((error) => error.reason._tag),
            ACTIONABLE_TAGS,
        );

        const reported = fixture.errors.reported.map((raw) => roundTripStrict(AutomationError.Stated, raw).decoded);
        assert.deepStrictEqual<readonly string[]>(reported.map(reportedCode), REPORTED_CODES);

        const ended = AutomationError.of({ _tag: 'Ended' }, 'AutomationServer');
        const redecodedEnded = ended.pipe(Schema.encodeSync(statedCodec), (encoded) => Schema.decodeSync(statedCodec, STRICT)(encoded));
        assert.strictEqual(redecodedEnded.reason._tag, 'Ended');

        const searchDecoded = fixture.errors.search.map((raw) => roundTripStrict(AutomationError.Thrown, raw).decoded);
        searchDecoded.forEach((item) => assert.isTrue(Schema.is(SearchError)(item)));

        const listing = Schema.decodeSync(Schema.toCodecJson(rpcByTag('installations').successSchema), STRICT)(fixture.responses.installations);
        assert.strictEqual(listing.unreadable.length, 10);
        listing.unreadable.forEach((failure) => {
            assert.strictEqual(failure.reason._tag, 'Reported');
            assert.strictEqual(reportedModule(failure), 'ApplicationsFailure');
        });
        assert.deepStrictEqual(
            listing.unreadable.slice(0, 2).map((failure) => `${reportedModule(failure)}:${reportedCode(failure)}`),
            ['ApplicationsFailure:absent', 'ApplicationsFailure:alreadyRunning'],
        );
    });

    it('handles foreign recoverySuggestion, non-error cause coercion, multi-key $error safety, and depth-2 cause chain', () => {
        const foreignCodec = Schema.toCodecJson(AutomationError.Foreign);
        const statedCodec = Schema.toCodecJson(AutomationError.Stated);
        const foreign = roundTripStrict(AutomationError.Foreign, fixture.errors.foreign);
        const encodedForeign = Schema.encodeSync(AutomationError.Foreign)(foreign.decoded);
        assert.strictEqual(Schema.decodeUnknownSync(JsonObject)(encodedForeign)['recoverySuggestion'], 'retry after permission grant');
        assert.strictEqual(foreign.decoded.name, 'TestDomain');
        assert.isTrue(Error.isError(foreign.decoded.cause));

        const nonErrorCause = AutomationError.of({ _tag: 'Absent' }, 'window', { cause: { pid: 42 } });
        const encodedDefect = Schema.encodeSync(statedCodec)(nonErrorCause);
        const redecodedDefect = Schema.decodeSync(statedCodec, STRICT)(encodedDefect);
        assert.strictEqual(errorCause(redecodedDefect.cause)?.name, 'Defect');

        const resultCodec = Schema.toCodecJson(AutomationError.Result(Schema.Record(Schema.String, Schema.Array(Schema.String))));
        const multiKeyRaw: Record<string, unknown> = { $error: ['held'], DisplaySleep: ['WindowServer'] };
        const multiKeyOk = Schema.decodeUnknownSync(resultCodec, STRICT)(multiKeyRaw);
        assert.isTrue(Result.isSuccess(multiKeyOk));

        const singleKeyFailure = Schema.decodeSync(resultCodec, STRICT)({ $error: Array.headNonEmpty(fixture.errors.actionable) });
        assert.isTrue(Result.isFailure(singleKeyFailure));

        const depthTwoEncoded = Schema.encodeSync(AutomationError.Foreign)(Schema.decodeSync(foreignCodec, STRICT)(fixture.errors.foreign));
        assert.isDefined(Schema.decodeUnknownSync(JsonObject)(depthTwoEncoded)['cause']);
        const depthTwoJson = Schema.encodeSync(foreignCodec)(Schema.decodeSync(foreignCodec, STRICT)(fixture.errors.foreign));
        const redecodedChain = Schema.decodeSync(foreignCodec, STRICT)(depthTwoJson);
        assert.isTrue(Error.isError(errorCause(redecodedChain.cause)?.cause));

        const depth3Native = Object.assign(new Error('d3'), { recoverySuggestion: 'drop d3' });
        const depth2Native = Object.assign(new Error('d2', { cause: depth3Native }), { recoverySuggestion: 'keep d2' });
        const depth1Native = Object.assign(new Error('d1', { cause: depth2Native }), { recoverySuggestion: 'keep d1' });
        const deepStated = AutomationError.of({ _tag: 'Absent' }, 'window', { cause: depth1Native });
        const classEncoded = Schema.encodeSync(AutomationError)(deepStated);
        assert.isFalse('cause' in classEncoded);
        const wireEncoded = Schema.encodeSync(statedCodec)(deepStated);
        assert.deepStrictEqual(Schema.decodeUnknownSync(JsonObject)(wireEncoded)['cause'], {
            name: 'Error',
            message: 'd1',
            recoverySuggestion: 'keep d1',
            cause: {
                name: 'Error',
                message: 'd2',
                recoverySuggestion: 'keep d2',
            },
        });
    });

    it('normalizes spoofed and mutated causes and constructs ForeignError instances', () => {
        const statedCodec = Schema.toCodecJson(AutomationError.Stated);
        const spoofed = { _tag: 'AutomationError', reason: { _tag: 'Absent' }, subject: 's', values: [], message: 'spoofed' };
        const redecodedSpoofed = AutomationError.of({ _tag: 'Absent' }, 'window', { cause: spoofed }).pipe(Schema.encodeSync(statedCodec), (encoded) => Schema.decodeSync(statedCodec, STRICT)(encoded));
        assert.strictEqual(errorCause(redecodedSpoofed.cause)?.name, 'Defect');

        const mutatedNative = Object.assign(new Error('boom'), { name: 42, message: 99 });
        const encodedMutated = Schema.encodeSync(statedCodec)(AutomationError.of({ _tag: 'Absent' }, 'window', { cause: mutatedNative }));
        assert.deepStrictEqual(Schema.decodeUnknownSync(JsonObject)(encodedMutated)['cause'], { name: '42', message: '99' });
        const constructed = AutomationError.ForeignError.of({ name: 'TestDomain', message: 'exported' });
        assert.deepStrictEqual({ name: constructed.name, message: constructed.message }, { name: 'TestDomain', message: 'exported' });
    });

    it('enforces strict $error envelope collisions on decode, encode, and transforming codecs', () => {
        const resultCodec = Schema.toCodecJson(AutomationError.Result(Schema.Unknown));
        assert.include(failureMessage(Schema.decodeResult(resultCodec, STRICT)({ $error: { message: 3 } })), '$error');
        assert.isAbove(Result.succeed({ $error: Array.headNonEmpty(fixture.errors.actionable) }).pipe(Schema.encodeResult(resultCodec), failureMessage).length, 0);

        const singleKeyTransform = Schema.Struct({ $error: Schema.String }).pipe(
            Schema.decodeTo(
                Schema.Struct({ error: Schema.String }),
                SchemaTransformation.transform({
                    decode: ({ $error }) => ({ error: $error }),
                    encode: ({ error }) => ({ $error: error }),
                }),
            ),
        );
        const transformingResult = Schema.toCodecJson(AutomationError.Result(singleKeyTransform));
        assert.include(failureMessage(Schema.decodeResult(transformingResult, STRICT)({ $error: 'bad' })), '$error');
        assert.isAbove(Result.succeed({ error: 'bad' }).pipe(Schema.encodeResult(transformingResult), failureMessage).length, 0);

        const twoKeyTransform = Schema.Struct({ $error: Schema.String, note: Schema.String }).pipe(
            Schema.decodeTo(
                Schema.Struct({ error: Schema.String, note: Schema.String }),
                SchemaTransformation.transform({
                    decode: ({ $error, note }) => ({ error: $error, note }),
                    encode: ({ error, note }) => ({ $error: error, note }),
                }),
            ),
        );
        assert.deepStrictEqual(Schema.decodeSync(Schema.toCodecJson(AutomationError.Result(twoKeyTransform)), STRICT)({ $error: 'ok', note: 'extra' }), Result.succeed({ error: 'ok', note: 'extra' }));
    });

    it('rejects search errors exceeding cause depth limits or missing required fields', () => {
        const statedCodec = Schema.toCodecJson(AutomationError.Stated);
        const thrownCodec = Schema.toCodecJson(AutomationError.Thrown);
        const validSearch = Schema.decodeUnknownSync(Schema.Record(Schema.String, Schema.Unknown))(Array.headNonEmpty(fixture.errors.search));
        const depth3 = {
            _tag: 'AutomationError',
            subject: 'd0',
            reason: 'refused',
            values: [],
            message: 'd0 refused',
            cause: {
                _tag: 'AutomationError',
                subject: 'd1',
                reason: 'refused',
                values: [],
                message: 'd1 refused',
                cause: { ...validSearch, cause: { name: 'Error', message: 'depth-3' } },
            },
        };
        const depth1 = {
            _tag: 'AutomationError',
            subject: 'd0',
            reason: 'refused',
            values: [],
            message: 'd0 refused',
            cause: { ...validSearch, cause: { name: 'Error', message: 'depth-2' } },
        };
        const malformedSearch = { _tag: 'SearchError', name: 'SearchError', message: 'No window', cause: { name: 'Error', message: 'd2' } };

        assert.include(failureMessage(Schema.decodeResult(statedCodec, STRICT)(depth3)), 'cause');
        assert.include(failureMessage(Schema.decodeResult(AutomationError.Stated)(depth1)), 'cause');
        assert.isAbove(failureMessage(Schema.decodeResult(thrownCodec, STRICT)(malformedSearch)).length, 0);
    });

    it.each([
        { label: 'AutomationError.of with built-in actionable code', build: () => AutomationError.of({ _tag: 'Reported', code: 'absent' }, 'window') },
        { label: 'AutomationError.of with AutomationError module', build: () => AutomationError.of({ _tag: 'Reported', code: 'custom', module: 'AutomationError' }, 'window') },
        { label: 'AutomationError.make with built-in actionable code', build: () => AutomationError.make({ reason: { _tag: 'Reported', code: 'absent' }, subject: 'window', values: [], message: 'window absent' }) },
        { label: 'AutomationError.make with AutomationError module', build: () => AutomationError.make({ reason: { _tag: 'Reported', code: 'custom', module: 'AutomationError' }, subject: 'window', values: [], message: 'window custom' }) },
    ] as const)('rejects non-injective reported reason via $label', ({ build }) => {
        assert.isTrue(Result.isFailure(Result.try(build)));
    });

    it('preserves injective reported reasons with foreign module or capitalized code', () => {
        const statedCodec = Schema.toCodecJson(AutomationError.Stated);
        const foreignModuleReported = AutomationError.of({ _tag: 'Reported', code: 'absent', module: 'ApplicationsError' }, 'app');
        assert.deepStrictEqual(roundTripStrict(AutomationError.Stated, Schema.encodeSync(statedCodec)(foreignModuleReported)).decoded.reason, { _tag: 'Reported', code: 'absent', module: 'ApplicationsError' });

        const capitalizedReported = AutomationError.of({ _tag: 'Reported', code: 'Absent' }, 'app');
        assert.deepStrictEqual(roundTripStrict(AutomationError.Stated, Schema.encodeSync(statedCodec)(capitalizedReported)).decoded.reason, { _tag: 'Reported', code: 'Absent' });
    });
});
