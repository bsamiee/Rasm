import { hash } from 'node:crypto';
import { env } from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { AcrobatEnvelope } from '@rasm/acrobat/envelope';
import { ExtendScript } from '@rasm/extendscript/script';
import { AlertSuppression } from '@rasm/illustrator/scripting/alert-suppression.es5';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Duration, Effect, Formatter, Number, Option, Record, Ref, Schema, String, Struct, UndefinedOr } from 'effect';
import { McpClient, McpProtocol, type McpSchema } from 'effect/ai';
import { AtelierSessionError } from '#/adobe/atelier-session-error';
import { ClockSample } from '#/adobe/clock-sample';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOSTS = {
    photoshop: { query: UxpManifest.hosts.PS.product, envelope: 'linked' },
    indesign: { query: UxpManifest.hosts.ID.product, envelope: 'uxp' },
    illustrator: { query: UxpManifest.hosts.AI.product, envelope: 'script' },
    acrobat: { query: 'com.adobe.Acrobat.Pro', envelope: 'acrobat' },
} as const;

const timedBody = (body: string, awaits: boolean) => `const start = performance.now();
const out = ${awaits ? 'await (async' : '('} () => {
${body}
})();
return { hostMs: performance.now() - start, digest: String(out.digest), value: out.value ?? null, metrics: out.metrics ?? {} };`;

const ENVELOPES = {
    linked: {
        engine: { targets: UxpManifest.engine },
        wrap: (body: string) => timedBody(body, true),
        program: (body: string) => UxpPeer.Evaluate.wrapBody(body, true),
    },
    uxp: {
        engine: { targets: UxpManifest.engine },
        wrap: (body: string) => timedBody(body, false),
        program: (body: string) => UxpPeer.Evaluate.wrapBody(body, false),
    },
    script: {
        engine: undefined,
        wrap: (body: string) => `var start = new Date().getTime();
$.hiresTimer;
var out = (function () {
${body}
})();
var highResolutionMs = $.hiresTimer / 1000;
var elapsed = new Date().getTime() - start;
var hostMs = highResolutionMs > 0 && Math.abs(highResolutionMs - elapsed) < Math.max(50, elapsed * 0.5) ? highResolutionMs : elapsed;
return { hostMs: hostMs, digest: String(out.digest), value: out.value !== undefined ? out.value : null, metrics: out.metrics || {} };`,
        program: (body: string) => ExtendScript.program(UxpPeer.Evaluate.wrapBody(body, false), AlertSuppression.around),
    },
    acrobat: {
        engine: { targets: AcrobatEnvelope.engine },
        wrap: (body: string) => `var start = Date.now();
var out = (function () {
${body}
}).call(this);
return { hostMs: Date.now() - start, digest: String(out.digest), value: out.value !== undefined ? out.value : null, metrics: out.metrics || {} };`,
        program: (body: string) => AcrobatEnvelope.program(UxpPeer.Evaluate.wrapBody(body, false)),
    },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const HostApp = Schema.Literals(Struct.keys(HOSTS));

const TimedPayload = Schema.Struct({
    hostMs: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    digest: Schema.NonEmptyString,
    value: Schema.optionalKey(Schema.Json),
    metrics: Schema.Record(Schema.String, Schema.Finite).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

const InstanceSummary = Schema.Struct({
    instance: Schema.String,
    usage: Schema.optionalKey(Schema.Struct({ footprint: Schema.optionalKey(Schema.Finite) })),
});

const ApplicationsReply = Schema.Struct({
    handle: Schema.optionalKey(Schema.String),
    target: Schema.optionalKey(Schema.String),
    installation: Schema.optionalKey(
        Schema.Struct({
            name: Schema.String,
            version: Schema.optionalKey(Schema.String),
            build: Schema.optionalKey(Schema.String),
        }),
    ),
    instances: Schema.Array(InstanceSummary).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});

const HandleCarrier = Schema.Struct({ handle: Schema.NonEmptyString });

const ScriptReply = Schema.Struct({
    handle: Schema.optionalKey(Schema.String),
    result: Schema.optionalKey(Schema.Json),
});

const ViewReply = Schema.Struct({
    handle: Schema.optionalKey(Schema.String),
    object: Schema.optionalKey(Schema.Struct({ title: Schema.String, width: Schema.Int, height: Schema.Int })),
});

const JsonText = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode =
    <A>(schema: Schema.Decoder<A>) =>
    (reply: unknown) =>
        Schema.decodeUnknownEffect(schema)(reply).pipe(Effect.mapError((cause) => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: cause.message } })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const AtelierSession = {
    open: Effect.fn('AtelierSession.open')(function* (host: typeof HostApp.Type, options?: { readonly url?: string }) {
        const url = options?.url ?? env['ATELIER_URL'] ?? 'http://localhost:7490/';
        const client = yield* McpClient.make({ name: '@rasm/bench-adobe', version: '0.1.0' }).pipe(
            Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url, protocol: McpProtocol.v2026_07_28 })),
            Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
            Effect.mapError((cause) => AtelierSessionError.make({ reason: { _tag: 'Unreachable', url, detail: Formatter.format(cause) } })),
        );
        const tools = yield* client.listTools().pipe(
            Effect.mapBoth({
                onSuccess: Record.fromIterableBy(Struct.get('name')),
                onFailure: (cause) => AtelierSessionError.make({ reason: { _tag: 'Unreachable', url, detail: Formatter.format(cause) } }),
            }),
        );
        const handleRef = yield* Ref.make(Option.none<string>());
        const call = Effect.fnUntraced(function* (name: string, args: Record.ReadonlyRecord<string, Schema.Json>) {
            const tool = yield* Effect.fromOption(Record.get(tools, name), () => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: `Atelier tool ${name} missing from server` } }));
            const handle = yield* Ref.get(handleRef);
            const raw: McpSchema.CallToolResult = yield* client.callTool({ tool, arguments: { ...args, ...Record.getSomes({ handle }) } }).pipe(Effect.mapError((cause) => AtelierSessionError.make({ reason: { _tag: 'ToolFailed', tool: name, detail: Formatter.format(cause) } })));
            const joined = raw.content
                .flatMap((block) => (block.type === 'text' ? [block.text] : []))
                .join('\n')
                .trim();
            const decoded: unknown = yield* raw.isError === true
                ? AtelierSessionError.make({ reason: { _tag: 'ToolFailed', tool: name, detail: joined || 'tool reported error' } })
                : UndefinedOr.match(raw.structuredContent, {
                      onDefined: Effect.succeed,
                      onUndefined: () => (String.isEmpty(joined) ? Effect.succeed({}) : Schema.decodeEffect(JsonText)(joined).pipe(Effect.mapError((cause) => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: `${name}: ${cause.message}` } })))),
                  });
            yield* Option.map(Schema.decodeUnknownOption(HandleCarrier)(decoded), ({ handle: next }) => Ref.set(handleRef, Option.some(next))).pipe(Effect.transposeOption);
            return { decoded, content: raw.content };
        });
        const opened = yield* call('applications', { action: 'open', application: HOSTS[host].query, activate: false }).pipe(Effect.flatMap(({ decoded }) => decode(ApplicationsReply)(decoded)));
        const target = Option.fromUndefinedOr(opened.target ?? opened.instances[0]?.instance);
        const execute = Effect.fnUntraced(function* (code: string) {
            const { decoded } = yield* call('execute_script', { code });
            const reply = yield* decode(ScriptReply)(decoded);
            return Option.fromUndefinedOr(reply.result);
        });
        const listApplication = () => call('applications', { action: 'list', application: HOSTS[host].query }).pipe(Effect.flatMap(({ decoded }) => decode(ApplicationsReply)(decoded)));
        return {
            host,
            url,
            target,
            execute,
            listApplication,
            executeTimed: Effect.fnUntraced(function* ({ body }: { readonly body: string }) {
                const localEnvelope = HOSTS[host].envelope;
                const spec = ENVELOPES[localEnvelope];
                const wrapped = spec.wrap(body);
                const [compileDuration] = yield* ExtendScript.lower(spec.program(wrapped), 'bench-body.ts', spec.engine).pipe(
                    Effect.mapError((cause) => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: Formatter.format(cause) } })),
                    Effect.timed,
                );
                const [outerDuration, rawResult] = yield* execute(wrapped).pipe(Effect.timed);
                const outerMs = Duration.toMillis(outerDuration);
                const payload = yield* rawResult.pipe(
                    Effect.fromOption(() => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: `execute_script on ${host} (${localEnvelope}) returned empty result` } })),
                    Effect.flatMap((json) => decode(TimedPayload)(json)),
                );
                const sample = ClockSample.Timed.make({
                    outerMs,
                    localCompileMs: Duration.toMillis(compileDuration),
                    hostMs: payload.hostMs,
                    rpcAndServerMs: Number.max(0, outerMs - payload.hostMs),
                    digest: payload.digest,
                    extras: payload.metrics,
                });
                return { sample, value: Option.fromUndefinedOr(payload.value) };
            }),
            readFootprint: () =>
                listApplication().pipe(
                    Effect.flatMap(({ instances }) =>
                        Array.findFirst(instances, ({ instance, usage }) => usage !== undefined && Option.exists(target, (id) => id === instance)).pipe(
                            Option.flatMap(({ usage }) => Option.fromUndefinedOr(usage?.footprint)),
                            Option.filter((bytes) => bytes > 0),
                            Effect.fromOption(() => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: `Physical footprint unavailable for the targeted ${host} instance` } })),
                        ),
                    ),
                ),
            renderObject: Effect.fnUntraced(function* (specifier: string) {
                const [duration, { decoded, content }] = yield* call('view', { of: 'object', id: specifier }).pipe(Effect.timed);
                const outerMs = Duration.toMillis(duration);
                const parsed = yield* decode(ViewReply)(decoded);
                const image = yield* Array.findFirst(content, (block) => block.type === 'image').pipe(Effect.fromOption(() => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: `view ${specifier} did not return image data` } })));
                const dims = yield* Option.fromUndefinedOr(parsed.object).pipe(Effect.fromOption(() => AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: `view ${specifier} did not return object dimensions` } })));
                if (image.data.byteLength === 0 || dims.width <= 0 || dims.height <= 0) {
                    return yield* AtelierSessionError.make({ reason: { _tag: 'Protocol', detail: `view ${specifier} returned empty image or invalid dimensions` } });
                }
                return {
                    sample: ClockSample.make({
                        outerMs,
                        digest: `render:${dims.width}x${dims.height}:${hash('sha256', image.data)}`,
                        extras: { render_bytes: image.data.byteLength },
                    }),
                    width: dims.width,
                    height: dims.height,
                    byteLength: image.data.byteLength,
                };
            }),
            diagnostics: (limit = 20) => call('diagnostics', { application: HOSTS[host].query, limit }).pipe(Effect.map(Struct.get('decoded'))),
        } as const;
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AtelierSession };
