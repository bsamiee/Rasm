import { assert, it } from '@effect/vitest';
import type { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { Action } from '@rasm/macos-automation/action';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Array, Deferred, Effect, Fiber, Formatter, Option, Record, Ref, Result, Schema, Struct } from 'effect';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOf = Schema.decodeUnknownEffect(Schema.Struct({ of: Schema.Struct({ anyOf: Schema.Array(Schema.Struct({ enum: Schema.optionalKey(Schema.Array(Schema.String)) })) }) }));
const decodeSteps = Schema.decodeUnknownEffect(Schema.Struct({ steps: Schema.StructWithRest(Schema.Struct({ minItems: Schema.Int }), [Schema.Record(Schema.String, Schema.Json)]) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { instance, open } = FakeApplication;
const command = { name: 'do javascript', code: 'miscdosc', parameters: [] };
const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'ultramarine' } });
const dictionary = Installation.ScriptingDictionary.make({ suite: [], command: [command], class: [], 'record-type': [], 'value-type': [], enumeration: [] });
const listed = Effect.fnUntraced(function* (toolkit?: NonNullable<Parameters<typeof AutomationToolkit.layerNoDeps>[0]>) {
    const { client } = yield* open({ toolkit });
    return Record.fromIterableBy((yield* client.listTools()).tools, Struct.get('name'));
});
const targeted = Effect.fnUntraced(function* (options: NonNullable<Parameters<typeof open>[0]>) {
    const application = yield* open(options);
    yield* application.call('applications', { action: 'open', application: instance.instance });
    return application;
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [TOOLS]

it.effect('serves only the tools named', () =>
    Effect.gen(function* () {
        const tools = yield* listed({ tools: ['applications', 'inspect'] });
        assert.deepStrictEqual(new Set(Record.keys(tools)), new Set(['probe', 'applications', 'inspect']));
    }),
);

it.effect('adds each description given to the tool it names, and loads view always but diagnostics on demand', () =>
    Effect.gen(function* () {
        const { view, execute_script, diagnostics } = yield* listed({ descriptions: { view: 'Shows the Sketchbook canvas' }, script: { description: 'Evaluates Sketchbook JavaScript', run: () => Effect.die(new Error('unexpected script')) } });
        assert.include(view?.description, 'Shows the Sketchbook canvas');
        assert.include(execute_script?.description, 'Evaluates Sketchbook JavaScript');
        assert.notInclude(diagnostics?.description, 'Sketchbook');
        assert.deepStrictEqual(
            [view, diagnostics].map((tool) => tool?._meta?.['anthropic/alwaysLoad']),
            [true, undefined],
        );
    }),
);

it.effect('states each kind of act step once in the schema a model reads', () =>
    Effect.gen(function* () {
        const { act } = yield* listed();
        const { steps } = yield* decodeSteps(act?.inputSchema.properties);
        const described = Formatter.formatJson(steps).split('Element or [x, y] point, with optional pen pressure and tilt');
        assert.deepStrictEqual([steps.minItems, described.length - 1], [1, 1]);
    }),
);

it.effect.each([
    { renderer: 'without a renderer', toolkit: {}, offered: ['front', 'all', 'document'] },
    { renderer: 'with a renderer', toolkit: { render: () => Effect.die(new Error('unexpected render')) }, offered: ['front', 'all', 'document', 'object'] },
])('offers objects among what view shows only where it can draw them: $renderer', ({ toolkit, offered }) =>
    Effect.gen(function* () {
        const { view } = yield* listed(toolkit);
        const { of } = yield* decodeOf(view?.inputSchema.properties);
        assert.deepStrictEqual(
            of.anyOf.flatMap(({ enum: values = [] }) => values),
            offered,
        );
    }),
);

it.effect('asks for as many rows, key frames, pixels and log entries as its limits state, where a call names no number', () =>
    Effect.gen(function* () {
        const requestedLimits = yield* Ref.make<Record.ReadonlyRecord<string, unknown>>({});
        const ask = (limits: Record.ReadonlyRecord<string, unknown>) => Ref.update(requestedLimits, Struct.assign(limits));
        const layers = FakeApplication.container(1, 'main', { title: 'Canvas', children: [FakeApplication.control(5, 'layers', { text: 'Layers', kind: 'collection', total: 40 })] });
        const { call } = yield* targeted({
            limits: { longestSide: 640, keyFrames: 2, rows: 7, logEntries: 11 },
            read: (scope) => Effect.as(scope._tag === 'rows' ? ask({ rows: scope.count }) : Effect.void, { sequence: 1, elements: [layers] }),
            client: {
                capture: ({ longestSide, mode }) => Effect.as(ask({ longestSide, keyFrames: mode._tag === 'recording' && mode.keyFrameLimit }), { frames: [Result.succeed(FakeApplication.frame)] }),
                diagnostics: ({ limit }) => Effect.as(ask({ logEntries: limit }), { reports: [], samples: [], logs: [], unified: Result.succeed([]), unreadable: [] }),
            },
        });
        yield* call('inspect', { in: 5 });
        yield* call('view', { duration: 300 });
        yield* call('diagnostics');
        assert.deepStrictEqual(yield* Ref.get(requestedLimits), { rows: 7, longestSide: Option.some(640), keyFrames: 2, logEntries: 11 });
    }),
);

// --- [SCRIPTS]

it.effect.each([
    { from: 'the options', options: { toolkit: { script: { description: 'Evaluates Sketchbook JavaScript', run: ({ application }, code) => Effect.succeed({ result: Option.some(`${application.name}: ${code}`), written: Result.succeed([]) }) } } }, result: 'Sketchbook: opacity("layer 3")' },
    {
        from: 'the target dictionary',
        options: { client: { dictionary: () => Effect.succeed(Installation.ScriptingDictionary.make({ ...dictionary, script: Option.some(command) })), execute: ({ arguments: parameters }) => Effect.succeed({ reply: parameters, written: Result.succeed([]) }) } },
        result: { direct: 'opacity("layer 3")' },
    },
] satisfies readonly { readonly from: string; readonly options: NonNullable<Parameters<typeof open>[0]>; readonly result: Schema.Json }[])('passes code unchanged to the script of $from', ({ options, result }) =>
    Effect.gen(function* () {
        const { call } = yield* targeted(options);
        assert.deepStrictEqual((yield* call('execute_script', { code: 'opacity("layer 3")' })).value, { result });
    }),
);

it.effect('refuses code for a target whose dictionary has no script command', () =>
    Effect.gen(function* () {
        const { call } = yield* targeted({ client: { dictionary: () => Effect.succeed(dictionary) } });
        assert.strictEqual((yield* Effect.flip(call('execute_script', { code: '1 + 1' }))).message, 'No script command in the dictionary of Sketchbook, candidates: do javascript');
    }),
);

it.effect('returns from a script still running once its application exits, naming the application', () =>
    Effect.gen(function* () {
        const entered = yield* Deferred.make<void>();
        const { call, list } = yield* targeted({ toolkit: { script: { description: 'Never ends', run: () => entered.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Effect.never)) } } });
        const stalled = yield* Effect.forkChild(call('execute_script', { code: 'loop()' }));
        yield* Deferred.await(entered);
        yield* list([]);
        assert.deepStrictEqual((yield* Fiber.join(stalled)).value['early'], { call: 2, tool: 'execute_script', reason: { application: 'Sketchbook' } });
    }),
);

// --- [CLIPBOARD]

it.effect('returns the clipboard under the reference its locator takes in the target, the locator hidden', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { call } = yield* targeted({ client: { pasteboard: () => Effect.succeed(pasteboard), intern: (request) => Ref.update(requests, Array.append(request)).pipe(Effect.as([44])) } });
        assert.deepStrictEqual<unknown>((yield* call('clipboard')).value, { clipboard: { ...Struct.pick(pasteboard, ['types', 'accessBehavior', 'content']), ref: 44 } });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ instance: instance.instance, locators: ['clipboard'] }]);
    }),
);

it.effect('shows a picture on the clipboard as an image, its bytes left out of the result', () =>
    Effect.gen(function* () {
        const copied = Action.Pasteboard.make({ ...pasteboard, types: ['public.png'], content: { _tag: 'image', data: Uint8Array.of(137, 80, 78, 71) } });
        const { call } = yield* targeted({ client: { pasteboard: () => Effect.succeed(copied), intern: () => Effect.succeed([44]), scale: ({ image }) => Effect.succeed({ png: image.toReversed(), width: 117, height: 43 }) } });
        const { value, content } = yield* call('clipboard');
        assert.deepStrictEqual(value, { clipboard: { types: ['public.png'], accessBehavior: 'default', content: { _tag: 'image' }, ref: 44 } });
        assert.deepStrictEqual(
            content.flatMap((block) => (block.type === 'image' ? [block.data] : [])),
            [Uint8Array.of(71, 78, 80, 137)],
        );
    }),
);

it.effect('refuses a clipboard whose locator takes no reference in the target', () =>
    Effect.gen(function* () {
        const { call } = yield* targeted({ client: { pasteboard: () => Effect.succeed(pasteboard), intern: () => Effect.succeed([]) } });
        assert.strictEqual((yield* Effect.flip(call('clipboard'))).message, 'clipboard: not interned');
    }),
);
