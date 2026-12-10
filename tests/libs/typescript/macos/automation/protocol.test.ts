import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { assert, describe, it } from '@effect/vitest';
import { Action } from '@rasm/macos-automation/action';
import { Event } from '@rasm/macos-automation/application/event';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { SearchError } from '@rasm/search/errors';
import { Array, DateTime, Duration, Effect, Option, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRICT = { onExcessProperty: 'error' } as const;
const { instance } = Instance.fields;

// --- [MODELS] --------------------------------------------------------------------------

const Launched = Schema.TaggedUnion({
    launched: { instance, identifier: Schema.String, created: Schema.Boolean, replacedOnDisk: Schema.optionalKey(Schema.Boolean) },
    state: { state: Instance.State },
    opened: { reply: Schema.Json },
    failed: { failure: AutomationError.Stated },
});
const QuitOutcome = Schema.Struct({ state: Instance.State, released: Schema.optionalKey(AutomationError.Stated) });
const ExecuteOutcome = Schema.Struct({ reply: Schema.Json, written: Action.Written, released: Schema.optionalKey(AutomationError.Stated) });
const Scaled = Schema.Struct({ png: Schema.Uint8Array, width: Schema.Int, height: Schema.Int });

const Rpcs = RpcGroup.make(
    Rpc.make('subscribe', { success: Schema.Json, stream: true }),
    Rpc.make('installations', { payload: { name: Schema.String }, success: Installation.Listing, error: AutomationError.Thrown }),
    Rpc.make('installation', { payload: { url: Schema.URL }, success: Installation, error: AutomationError.Thrown }),
    Rpc.make('pasteboard', { payload: { content: Schema.Boolean }, success: Action.Pasteboard, error: AutomationError.Thrown }),
    Rpc.make('watch', { payload: { instance, mode: Instance.ObservationMode }, success: Instance.Watched, error: AutomationError.Thrown }),
    Rpc.make('release', { payload: { instance } }),
    Rpc.make('interface', {
        payload: { instance, scope: Element.ReadScope, known: Schema.optionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), containers: Schema.Array(Element.Locator), labels: Schema.Array(Schema.String) })) },
        success: Element.InterfaceTree,
        error: AutomationError.Thrown,
    }),
    Rpc.make('intern', { payload: { instance, locators: Schema.Array(Element.Locator) }, success: Schema.Array(Element.Ref), error: AutomationError.Thrown }),
    Rpc.make('installationsOpening', { payload: { document: Schema.URL }, success: Installation.Listing, error: AutomationError.Thrown }),
    Rpc.make('launch', {
        payload: {
            url: Schema.URL,
            documents: Schema.Array(Schema.URL).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
            arguments: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
            environment: Schema.Record(Schema.String, Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
            new: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
            opening: Schema.Record(Schema.String, Schema.Json).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
        },
        success: Launched,
        error: AutomationError.Thrown,
        stream: true,
    }),
    Rpc.make('act', { payload: { instance, steps: Schema.NonEmptyArray(Action.Step), record: Schema.optionalKey(Action.Recording) }, success: Action.Outcome, error: AutomationError.Thrown }),
    Rpc.make('activate', { payload: { instance }, success: Instance.ActivationState, error: AutomationError.Thrown }),
    Rpc.make('quit', { payload: { instance, mode: Instance.QuitMode.pipe(Schema.withConstructorDefault(Effect.succeed('asking'))) }, success: QuitOutcome, error: AutomationError.Thrown }),
    Rpc.make('dictionary', { payload: { url: Schema.URL }, success: Installation.Dictionary, error: AutomationError.Thrown }),
    Rpc.make('execute', { payload: { instance, arguments: Schema.Record(Schema.String, Schema.Json).pipe(Schema.withConstructorDefault(Effect.succeed({}))) }, success: ExecuteOutcome, error: AutomationError.Thrown }),
    Rpc.make('capture', { payload: { instance, ...Capture.fields }, success: Capture.Outcome, error: AutomationError.Thrown }),
    Rpc.make('screen', { payload: Struct.pick(Capture.fields, ['longestSide']), success: Capture.Outcome, error: AutomationError.Thrown }),
    Rpc.make('scale', { payload: { image: Schema.Uint8Array, longestSide: Capture.LongestSide }, success: Scaled, error: AutomationError.Thrown }),
    AutomationClient.Diagnostics,
);

const RequestEnvelope = Schema.Struct({
    jsonrpc: Schema.Literal('2.0'),
    id: Schema.String,
    method: Schema.String,
    params: Schema.Json.pipe(Schema.NullOr, Schema.optionalKey),
});

const RequestFrame = Schema.TaggedStruct('Request', { tag: Schema.String, payload: Schema.Unknown });
const ChunkFrame = Schema.TaggedStruct('Chunk', { requestId: Schema.String, values: Schema.Array(Schema.Json) });
const FailReason = Schema.TaggedStruct('Fail', { error: Schema.Unknown });
const FailureExit = Schema.TaggedStruct('Failure', { cause: Schema.Array(FailReason) });
const ExitFrame = Schema.TaggedStruct('Exit', { requestId: Schema.String, exit: FailureExit });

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
    truncatedCause: Schema.Struct({
        total: Schema.Int,
        retained: Schema.Int,
        envelope: Schema.Struct({
            jsonrpc: Schema.Literal('2.0'),
            id: Schema.String,
            error: Schema.TaggedStruct('Cause', {
                code: Schema.Int,
                message: Schema.String,
                causesTruncated: Schema.Boolean,
                data: Schema.Array(Schema.TaggedStruct('Fail', { error: Schema.Json })),
            }),
        }),
    }),
    errors: Schema.Struct({
        actionable: Schema.NonEmptyArray(Schema.Json),
        reported: Schema.Array(Schema.Json),
        search: Schema.Array(Schema.Json),
        foreign: Schema.Struct({
            name: Schema.String,
            message: Schema.String,
            recoverySuggestion: Schema.String,
            cause: Schema.Json,
        }),
    }),
    scalars: Schema.Struct({
        appleEventDate: Schema.String,
        logLine: Schema.Struct({ file: Schema.String, text: Schema.String }),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const roundTripStrict = <S extends Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never }>(schema: S, raw: Schema.Json) => {
    const codec = Schema.toCodecJson(schema);
    const decoded = Schema.decodeSync(codec, STRICT)(raw);
    const encoded = Schema.encodeSync(codec)(decoded);
    const redecoded = Schema.decodeSync(codec, STRICT)(encoded);
    return { decoded, encoded, redecoded };
};

const roundTripStrictEffect = Effect.fnUntraced(function* <S extends Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never }>(schema: S, raw: Schema.Json) {
    const codec = Schema.toCodecJson(schema);
    const decoded = yield* Schema.decodeEffect(codec, STRICT)(raw);
    const encoded = yield* Schema.encodeEffect(codec)(decoded);
    const redecoded = yield* Schema.decodeEffect(codec, STRICT)(encoded);
    return { decoded, encoded, redecoded };
});

const reportedCode = ({ reason }: AutomationError) => (reason._tag === 'Reported' ? reason.code : reason._tag);
const reportedModule = ({ reason }: AutomationError) => (reason._tag === 'Reported' ? reason.module : undefined);
const errorCause = (cause: unknown) => (Error.isError(cause) ? cause : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('automation protocol', () => {
    const fixture = Schema.decodeSync(Schema.fromJsonString(WireFixture))(readFileSync(join(import.meta.dirname, 'protocol.json'), 'utf-8'));

    it.effect(
        'decodes and encodes all 19 rpc request envelopes through ndjson-rpc serialization with strict schema checks',
        Effect.fnUntraced(
            function* () {
                const serialization = yield* RpcSerialization.RpcSerialization;
                const parser = serialization.makeUnsafe();
                const requestLines = yield* Effect.forEach(fixture.requests, (request) => Schema.encodeEffect(JsonString)(Schema.encodeSync(RequestEnvelope)(request)));
                const parsedRequests = Array.flatMap(requestLines, (line) => parser.decode(`${line}\n`));

                assert.strictEqual(parsedRequests.length, fixture.requests.length);
                assert.strictEqual(new Set(fixture.requests.map(Struct.get('method'))).size, 19);

                yield* Effect.forEach(Array.zip(fixture.requests, parsedRequests), ([raw, decodedMessage]) =>
                    Effect.gen(function* () {
                        assert.isTrue(Schema.is(RequestFrame)(decodedMessage));
                        const rpc = yield* Effect.fromOption(Option.fromUndefinedOr(Rpcs.requests.get(raw.method)));
                        const { decoded, redecoded } = yield* roundTripStrictEffect(rpc.payloadSchema, raw.params ?? null);
                        assert.deepStrictEqual(redecoded, decoded);
                    }),
                );

                const diagnosticsPayload = yield* Schema.encodeEffect(Schema.toCodecJson(AutomationClient.Diagnostics.payloadSchema))({
                    application: { url: new URL('file:///System/Applications/TextEdit.app'), instance: yield* Schema.decodeEffect(instance)('42@1700000000') },
                    folders: [{ url: new URL('file:///var/log/app'), glob: '*.log' }],
                    since: Duration.seconds(5),
                    limit: 25,
                    find: 'timeout',
                });
                const encodedDiagnostics = parser.encode({
                    _tag: 'Request',
                    id: 'diag-roundtrip',
                    tag: AutomationClient.Diagnostics._tag,
                    payload: diagnosticsPayload,
                    headers: [],
                });
                assert.isDefined(encodedDiagnostics);
            },
            Effect.provide(RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })),
        ),
    );

    it('round-trips rpc response models with strict excess-property rejection', () => {
        const listing = roundTripStrict(Installation.Listing, fixture.responses.installations);
        assert.deepStrictEqual(listing.redecoded, listing.decoded);
        assert.strictEqual(listing.decoded.installations.length, 1);
        assert.strictEqual(listing.decoded.unreadable.length, 10);

        const firstInstallation = Array.headNonEmpty(fixture.responses.installations.installations);
        const installation = roundTripStrict(Installation, firstInstallation);
        assert.deepStrictEqual(installation.redecoded, installation.decoded);

        fixture.responses.pasteboard.forEach((entry) => {
            const pasteboard = roundTripStrict(Action.Pasteboard, entry);
            assert.deepStrictEqual(pasteboard.redecoded, pasteboard.decoded);
        });

        const watched = roundTripStrict(Instance.Watched, fixture.responses.watch);
        assert.deepStrictEqual(watched.redecoded, watched.decoded);
        assert.strictEqual(watched.decoded.language, 'en');
        assert.isTrue(Option.isSome(Option.fromUndefinedOr(watched.decoded.powerAssertions).pipe(Option.flatMap(Result.getSuccess))));

        const tree = roundTripStrict(Element.InterfaceTree, fixture.responses.interface);
        assert.deepStrictEqual(tree.redecoded, tree.decoded);

        const interned = roundTripStrict(Schema.Array(Element.Ref), fixture.responses.intern);
        assert.deepStrictEqual(interned.redecoded, [1, 2, 7]);

        fixture.responses.launch.forEach((item) => {
            const launched = roundTripStrict(Launched, item);
            assert.deepStrictEqual(launched.redecoded, launched.decoded);
        });

        const acted = roundTripStrict(Action.Outcome, fixture.responses.act);
        assert.deepStrictEqual(acted.redecoded, acted.decoded);

        fixture.responses.activate.forEach((activation) => {
            const state = roundTripStrict(Instance.ActivationState, activation);
            assert.deepStrictEqual(state.redecoded, state.decoded);
        });

        const quit = roundTripStrict(QuitOutcome, fixture.responses.quit);
        assert.deepStrictEqual(quit.redecoded, quit.decoded);

        const dictionary = roundTripStrict(Installation.Dictionary, fixture.responses.dictionary);
        assert.deepStrictEqual(dictionary.redecoded, dictionary.decoded);

        const executed = roundTripStrict(ExecuteOutcome, fixture.responses.execute);
        assert.deepStrictEqual(executed.redecoded, executed.decoded);

        const captured = roundTripStrict(Capture.Outcome, fixture.responses.capture);
        assert.deepStrictEqual(captured.redecoded, captured.decoded);

        const scaled = roundTripStrict(Scaled, fixture.responses.scale);
        assert.deepStrictEqual(scaled.redecoded, scaled.decoded);

        const diagnostics = roundTripStrict(AutomationClient.Diagnostics.successSchema, fixture.responses.diagnostics);
        assert.deepStrictEqual(diagnostics.redecoded, diagnostics.decoded);

        const extraScaled: Record<string, unknown> = { png: 'AQIDBA==', width: 64, height: 48, extra: true };
        assert.throws(() => {
            Schema.decodeUnknownSync(Schema.toCodecJson(Scaled), STRICT)(extraScaled);
        });
    });

    it.effect(
        'decodes all 5 pushed events, all 14 instance changes, and multi-element ndjson chunks',
        Effect.fnUntraced(
            function* () {
                const serialization = yield* RpcSerialization.RpcSerialization;
                const parser = serialization.makeUnsafe();
                const pushed = yield* Effect.forEach(fixture.pushes, (raw) => roundTripStrictEffect(Event, raw));
                assert.strictEqual(pushed.length, fixture.pushes.length);
                pushed.forEach(({ decoded, redecoded }) => assert.deepStrictEqual(redecoded, decoded));

                const TagHeader = Schema.Struct({ _tag: Schema.String });
                const pushTags = yield* Effect.forEach(fixture.pushes, (raw) => Schema.decodeUnknownEffect(TagHeader)(raw));
                assert.deepStrictEqual(new Set(pushTags.map(Struct.get('_tag'))), new Set(PUSHED_TAGS));

                const ChangedRead = Schema.TaggedStruct('changed', { read: AutomationError.Result(Event.InstanceEvent) });
                const changedItems = Array.getSomes(fixture.pushes.map((raw) => Schema.decodeOption(Schema.toCodecJson(ChangedRead), STRICT)(raw)));
                const changedEvents = Array.getSomes(changedItems.map((item) => Result.getSuccess(item.read)));
                assert.deepStrictEqual(new Set(changedEvents.map((event) => event.change._tag)), new Set(PUSHED_CHANGE_TAGS));

                const announced = yield* Effect.fromOption(Array.findFirst(changedEvents, (event) => event.change._tag === 'announced'));
                assert.strictEqual(announced.change._tag === 'announced' ? announced.change.priority : undefined, 'high');

                const frames = parser.decode(fixture.chunks.ndjson);
                assert.strictEqual(frames.length, 1);
                const [chunk] = frames;
                assert.isTrue(Schema.is(ChunkFrame)(chunk));
                const validChunk = yield* Effect.fromOption(Option.liftPredicate(chunk, Schema.is(ChunkFrame)));
                assert.strictEqual(validChunk.values.length, 2);
                yield* Effect.forEach(validChunk.values, (item) => roundTripStrictEffect(Event, item));
                const chunkTags = yield* Effect.forEach(validChunk.values, (item) => Schema.decodeUnknownEffect(TagHeader)(item));
                assert.deepStrictEqual(chunkTags.map(Struct.get('_tag')), ['session', 'instances']);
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

        const listing = Schema.decodeSync(Schema.toCodecJson(Installation.Listing), STRICT)(fixture.responses.installations);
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
        assert.deepStrictEqual(encodedForeign.recoverySuggestion, 'retry after permission grant');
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
        assert.isDefined(depthTwoEncoded.cause);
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
        assert.deepStrictEqual(wireEncoded.cause, {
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

    it.effect(
        'decodes truncated >64 grouped cause envelope cleanly through ndjson-rpc serialization',
        Effect.fnUntraced(
            function* () {
                const serialization = yield* RpcSerialization.RpcSerialization;
                const parser = serialization.makeUnsafe();
                const fullEnvelope = {
                    ...fixture.truncatedCause.envelope,
                    error: {
                        ...fixture.truncatedCause.envelope.error,
                        data: Array.makeBy(fixture.truncatedCause.retained, (index) =>
                            Option.getOrElse(Option.fromUndefinedOr(fixture.truncatedCause.envelope.error.data[index]), () => ({
                                _tag: 'Fail' as const,
                                error: { _tag: 'AutomationError', subject: `item ${index}`, reason: 'refused', values: [], message: `item ${index} refused` },
                            })),
                        ),
                    },
                };
                const line = yield* Schema.encodeEffect(JsonString)(fullEnvelope);
                const decodedFrames = parser.decode(`${line}\n`);
                assert.strictEqual(decodedFrames.length, 1);
                const [frame] = decodedFrames;
                assert.isTrue(Schema.is(ExitFrame)(frame));
                const exitFrame = yield* Effect.fromOption(Option.liftPredicate(frame, Schema.is(ExitFrame)));
                assert.strictEqual(exitFrame.exit.cause.length, 64);
                const thrownCodec = Schema.toCodecJson(AutomationError.Thrown);
                yield* Effect.forEach(exitFrame.exit.cause, (reason) => Schema.decodeUnknownEffect(thrownCodec, STRICT)(reason.error).pipe(Effect.tap((failure) => Effect.sync(() => assert.isTrue(Schema.is(AutomationError)(failure))))));
            },
            Effect.provide(RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })),
        ),
    );

    it('preserves apple event date milliseconds, logLine timestamp, and finite floats', () => {
        const decodedDate = Schema.decodeSync(Schema.DateTimeUtcFromString)(fixture.scalars.appleEventDate);
        assert.strictEqual(DateTime.toEpochMillis(decodedDate) % 1000, 789);
        assert.strictEqual(Schema.encodeSync(Schema.DateTimeUtcFromString)(decodedDate), fixture.scalars.appleEventDate);

        const LogRecord = Schema.Struct({ timestamp: Schema.DateTimeUtcFromString, msg: Schema.String });
        const parsedLog = Schema.decodeSync(Schema.fromJsonString(LogRecord))(fixture.scalars.logLine.text);
        assert.strictEqual(DateTime.toEpochMillis(parsedLog.timestamp) % 1000, 789);

        const zeroLatency = Schema.decodeSync(Schema.Finite.pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis)))(0);
        assert.isTrue(Duration.isZero(zeroLatency));
        const watchLanguage = Option.liftPredicate(fixture.responses.watch, Schema.is(Schema.Struct({ language: Schema.String }))).pipe(
            Option.map(Struct.get('language')),
            Option.getOrElse(() => ''),
        );
        assert.strictEqual(watchLanguage, 'en');
    });

    it('enforces total cause normalization, strict $error envelopes, depth-3 search limits, and injective reported reasons', () => {
        const statedCodec = Schema.toCodecJson(AutomationError.Stated);
        const resultCodec = Schema.toCodecJson(AutomationError.Result(Schema.Unknown));

        const spoofed = { _tag: 'AutomationError', reason: { _tag: 'Absent' }, subject: 's', values: [], message: 'spoofed' };
        const withSpoofed = AutomationError.of({ _tag: 'Absent' }, 'window', { cause: spoofed });
        const encodedSpoofed = Schema.encodeSync(statedCodec)(withSpoofed);
        const redecodedSpoofed = Schema.decodeSync(statedCodec, STRICT)(encodedSpoofed);
        assert.strictEqual(errorCause(redecodedSpoofed.cause)?.name, 'Defect');

        const mutatedNative = Object.assign(new Error('boom'), { name: 42, message: 99 });
        const withMutated = AutomationError.of({ _tag: 'Absent' }, 'window', { cause: mutatedNative });
        const encodedMutated = Schema.encodeSync(statedCodec)(withMutated);
        assert.deepStrictEqual(encodedMutated.cause, { name: '42', message: '99' });

        assert.throws(() => {
            Schema.decodeSync(resultCodec, STRICT)({ $error: { message: 3 } });
        });
        assert.throws(() => {
            Schema.encodeSync(resultCodec)(Result.succeed({ $error: Array.headNonEmpty(fixture.errors.actionable) }));
        });

        const validSearch = Schema.decodeUnknownSync(Schema.Record(Schema.String, Schema.Unknown))(Array.headNonEmpty(fixture.errors.search));
        const searchWithDepth3Cause = {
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
                cause: {
                    ...validSearch,
                    cause: { name: 'Error', message: 'depth-3' },
                },
            },
        };
        assert.throws(() => {
            Schema.decodeSync(statedCodec, STRICT)(searchWithDepth3Cause);
        });

        assert.throws(() => {
            AutomationError.of({ _tag: 'Reported', code: 'absent' }, 'window');
        });
        assert.throws(() => {
            AutomationError.of({ _tag: 'Reported', code: 'custom', module: 'AutomationError' }, 'window');
        });
        assert.throws(() => {
            AutomationError.make({ reason: { _tag: 'Reported', code: 'absent' }, subject: 'window', values: [], message: 'window absent' });
        });
        assert.throws(() => {
            AutomationError.make({ reason: { _tag: 'Reported', code: 'custom', module: 'AutomationError' }, subject: 'window', values: [], message: 'window custom' });
        });

        const thrownCodec = Schema.toCodecJson(AutomationError.Thrown);
        const malformedSearch: unknown = {
            _tag: 'SearchError',
            name: 'SearchError',
            message: 'No window',
            cause: { name: 'Error', message: 'd2' },
        };
        assert.throws(() => {
            const decoded = Schema.decodeUnknownSync(thrownCodec, STRICT)(malformedSearch);
            assert.isString(decoded.message);
        });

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
        const envelopeCollision: unknown = { $error: 'bad' };
        assert.throws(() => {
            Schema.decodeUnknownSync(transformingResult, STRICT)(envelopeCollision);
        });
        assert.throws(() => {
            Schema.encodeSync(transformingResult)(Result.succeed({ error: 'bad' }));
        });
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

        const foreignModuleReported = AutomationError.of({ _tag: 'Reported', code: 'absent', module: 'ApplicationsError' }, 'app');
        const roundTrippedForeign = roundTripStrict(AutomationError.Stated, Schema.encodeSync(statedCodec)(foreignModuleReported)).decoded;
        assert.deepStrictEqual(roundTrippedForeign.reason, { _tag: 'Reported', code: 'absent', module: 'ApplicationsError' });

        const capitalizedReported = AutomationError.of({ _tag: 'Reported', code: 'Absent' }, 'app');
        const roundTrippedCapitalized = roundTripStrict(AutomationError.Stated, Schema.encodeSync(statedCodec)(capitalizedReported)).decoded;
        assert.deepStrictEqual(roundTrippedCapitalized.reason, { _tag: 'Reported', code: 'Absent' });

        assert.isTrue(Error.isError(AutomationError.ForeignError.of({ name: 'TestDomain', message: 'exported' })));
        const depth1SearchWithCause = {
            _tag: 'AutomationError',
            subject: 'd0',
            reason: 'refused',
            values: [],
            message: 'd0 refused',
            cause: {
                ...validSearch,
                cause: { name: 'Error', message: 'depth-2' },
            },
        };
        assert.throws(() => {
            Schema.decodeSync(AutomationError.Stated)(depth1SearchWithCause);
        });
    });
});
